/// The core host (docs/ARCHITECTURE.md, section 3): one per process, the
/// only owner of the profile databases. The app and background tasks reach
/// the core only through it: commands, queries and a stream of events.
///
/// Sync runs on events, never by polling (INVARIANTS.md #32): when a
/// profile opens, for every new channel message, after own sends and on
/// «Синхронизировать сейчас». Fresh messages are noted for the clock check
/// (SYNC-5.7-c).
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:sqlite3/common.dart';

import '../backend/account_status.dart';
import '../backend/channel_backend.dart';
import '../backend/channel_check.dart';
import '../backend/channel_errors.dart';
import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../crypto/errors.dart';
import '../crypto/key_hierarchy.dart';
import '../crypto/keys_file.dart' show KeysFile, KeysFormat, KeysService;
import '../crypto/keys_selection.dart';
import '../crypto/primitives.dart';
import '../crypto/recovery_key.dart';
import '../diag/diag_log.dart';
import '../format/cbor.dart';
import '../format/part_header.dart';
import '../mirror/mirror_copier.dart';
import '../mirror/mirror_store.dart';
import '../sync/apply.dart' show maxRulesVersion;
import '../sync/compaction.dart';
import '../sync/container_repack.dart';
import '../sync/engine.dart';
import '../sync/ids.dart';
import '../sync/integrity.dart';
import '../sync/journal_record.dart';
import '../sync/maintenance.dart';
import '../sync/names.dart';
import '../sync/object_io.dart';
import '../sync/ops.dart';
import '../testing/crash_point.dart';
import '../sync/reencrypt.dart';
import '../sync/relocation.dart';
import '../sync/snapshots.dart';
import '../transfer/file_transfers.dart';
import '../transfer/local_io.dart';
import '../transfer/scheduler.dart';
import 'account_guard.dart';
import 'storage_setup.dart';

// ================================================================ events

/// Something the UI may show. [profile] is the profile id.
sealed class HostEvent {
  const HostEvent(this.profile);
  final String profile;
}

/// The channel was read up to [appliedUpto]; nothing of ours is waiting
/// when [pendingOps] is 0.
final class SyncProgress extends HostEvent {
  const SyncProgress(super.profile, this.appliedUpto, this.pendingOps);
  final int appliedUpto;
  final int pendingOps;
}

/// Apply stopped (read-only, password needed, state hash mismatch).
final class SyncStopped extends HostEvent {
  const SyncStopped(super.profile, this.reason, this.detail);
  final StopReason reason;
  final String detail;
}

final class TransferProgress extends HostEvent {
  const TransferProgress(super.profile, this.info);
  final TransferInfo info;
}

/// Records were skipped as not authentic (CRYPTO-6).
final class IntegrityWarning extends HostEvent {
  const IntegrityWarning(super.profile, this.count);
  final int count;
}

/// CRYPTO-4.4-a (review of PR 68, second check, М2): the new `keys.bin` of
/// this device's change still reads back damaged after
/// [Profile.unverifiedMaxChecks] later checks: no new copies go out; the
/// last one is checked again once a day ([Profile.keysCopyStuck]).
final class KeysCopyStuck extends HostEvent {
  const KeysCopyStuck(super.profile, this.kind);
  final KeysCopyKind kind;
}

/// What the change of a `keys.bin` waiting to be confirmed was: the app
/// says «the old password» or «the old key», or neither after a first
/// password («Защитить»).
enum KeysCopyKind { password, recoveryKey, firstPassword }

/// The profile moved to the channel of a new epoch (INDEX_SYNC_SPEC.md
/// 12.6): [notMoved] files stayed in the old channel without a local
/// source («не перенесено в новый канал»).
final class ChannelMoved extends HostEvent {
  const ChannelMoved(super.profile, this.epoch, this.notMoved);
  final int epoch;
  final List<NotMovedFile> notMoved;
}

/// This channel belongs to an older epoch than one the device knows:
/// nothing is written here (SYNC-12.6-a); the storage lives elsewhere.
final class ChannelOutdated extends HostEvent {
  const ChannelOutdated(super.profile, this.knownEpoch);
  final int knownEpoch;
}

/// SYNC-5.5-r: part of the storage history vanished from Telegram (the
/// channel "got younger"). Local data is not rolled back; the user may send
/// the state anew or accept ([Profile.resolveRollback]).
final class RollbackSuspected extends HostEvent {
  const RollbackSuspected(super.profile);
}

/// SYNC-7.5-a: this device was retired from the storage («Это устройство
/// отключено от хранилища»): it sends nothing; reading goes on. It may
/// reconnect as a new device with the password ([Profile.prepareReconnect]).
final class DeviceRetired extends HostEvent {
  const DeviceRetired(super.profile);
}

/// CRYPTO-4.3-f: «Ключи хранилища изменены не этим приложением». The
/// `keys.bin` the device logged in with (or found) is not the one the
/// journal announces last; the profile sends nothing until the user
/// enters the password of the current file ([Profile.unlock]).
final class KeysNotAccepted extends HostEvent {
  const KeysNotAccepted(super.profile, this.decision);
  final KeysDecision decision;
}

/// CRYPTO-4.5-b: the master key was changed on another device; sync stops
/// until the user enters the new password ([Profile.unlock]).
final class PasswordNeeded extends HostEvent {
  const PasswordNeeded(super.profile);
}

/// CRYPTO-10-a: the profile's key ring changed — this device's rotation
/// was decided in its favour (CRYPTO-4.5-d) or the password of a newer
/// `keys.bin` was entered ([Profile.unlock]). An app that keeps the MK on
/// the device stores the ring now; never earlier, while the old key is
/// still the working one.
final class KeysChanged extends HostEvent {
  const KeysChanged(super.profile);
}

/// The `flags` of the accepted `keys.bin` changed (CRYPTO-4.3-g): a
/// password was set here or on another device, or the recovery key was
/// shown. The app redraws its banners ([Profile.acceptedKeysFlags]).
final class KeysFlagsChanged extends HostEvent {
  const KeysFlagsChanged(super.profile);
}

/// SYNC-5.5-g: records of these devices (hex id → count) are missing for
/// more than 10 minutes.
final class SeqGapsWarning extends HostEvent {
  const SeqGapsWarning(super.profile, this.devices);
  final Map<String, int> devices;
}

/// SYNC-13-c: the state of the Telegram account changed (restricted,
/// frozen, lifted, gone, session ended); also sent when a profile opens
/// restricted. [appealLink] (a freeze) is for the screen only, never for
/// the log. When it turns [AccountStatus.ok], held records go out by
/// themselves; the app runs held uploads ([Profile.runTransfers]).
final class AccountStateChanged extends HostEvent {
  const AccountStateChanged(super.profile, this.status, {this.appealLink});
  final AccountStatus status;
  final String? appealLink;
}

/// SYNC-13-b: the storage channel's problems changed; empty: it is fit
/// again and held writes go out. [isOwner] false: a foreign channel (the
/// interface warns that its owner can delete it).
///
/// [answered] false: not an answer of a check but the last answer of the
/// process before, told at an opening when it held writes (review A of
/// PR 125, M4). The UI shows its banner; it is no sighting of a public
/// channel and confirms nothing (SYNC-13-e) — the check of this opening
/// follows with an event of its own, whatever it finds.
final class ChannelCheckChanged extends HostEvent {
  const ChannelCheckChanged(
    super.profile,
    this.problems, {
    this.isOwner = true,
    this.answered = true,
  });
  final List<ChannelProblem> problems;
  final bool isOwner;
  final bool answered;
}

/// SYNC-13-e: the first check after opening found the storage channel fit
/// (no [ChannelCheckChanged], nothing changed): the UI may now rely on
/// «not public» (review A of PR 106).
final class ChannelConfirmed extends HostEvent {
  const ChannelConfirmed(super.profile);
}

/// An error the UI should show; [kind] is a short machine word, never
/// personal data (the details are in the diagnostic log).
final class HostError extends HostEvent {
  const HostError(super.profile, this.kind);
  final String kind;
}

// ================================================================ config

/// Everything a profile needs from the app.
final class ProfileConfig {
  ProfileConfig({
    required this.id,
    required this.db,
    required this.sqlite,
    required this.backend,
    required this.keys,
    required this.storageId,
    required this.deviceId,
    required this.deviceName,
    required this.sources,
    required this.sinks,
    this.platform = 'unknown',
    this.appVersion = '0',
    this.policy = const TransferPolicy(),
    this.log,
    this.batchDelay = const Duration(seconds: 2),
    this.schedule = const MaintenanceSchedule(),
    this.channelRef,
    this.loginKeys,
    this.restrictionRecheck = defaultRestrictionRecheck,
  });

  /// Local profile id (folder name), never shown to Telegram.
  final String id;

  /// The profile database, opened by the app (SQLCipher).
  final CommonDatabase db;

  /// For snapshot files (in-memory SQLite, SYNC-6.1-a).
  final CommonSqlite3 sqlite;
  final ChannelBackend backend;

  /// Unlocked keys; the profile owns them from now on.
  final KeyRing keys;
  final Uint8List storageId;
  final Uint8List deviceId;
  final String deviceName;
  final String platform;
  final String appVersion;
  final SourceResolver sources;
  final SinkOpener sinks;
  final TransferPolicy policy;
  final DiagLog? log;

  /// Own operations wait this long to go out in one record (4.1).
  final Duration batchDelay;
  final MaintenanceSchedule schedule;

  /// Identity of the channel [backend] talks to (its chat id). A profile
  /// opened on another channel than before moves there if it holds a
  /// newer epoch (SYNC-12.6-e). Null: not checked.
  final int? channelRef;

  /// CRYPTO-4.3-f: hash and version of the `keys.bin` the keys were just
  /// opened from ([OpenedStorage]); given on the first opening after a
  /// login only. It is checked against the journal once it is read.
  final AcceptedKeys? loginKeys;

  /// SYNC-13-c: at most one probe write per this long while the account
  /// is restricted (setting `restriction_recheck_hours`).
  final Duration restrictionRecheck;

  /// The same profile with another device id, keys or backend (a reconnect,
  /// SYNC-7.5-a), or with what the app's settings decide. [loginKeys] is
  /// not carried over: it belongs to the first opening after a login.
  ProfileConfig copyWith({
    Uint8List? deviceId,
    KeyRing? keys,
    ChannelBackend? backend,
    AcceptedKeys? loginKeys,
    TransferPolicy? policy,
    MaintenanceSchedule? schedule,
    Duration? restrictionRecheck,
    DiagLog? log,
  }) => ProfileConfig(
    id: id,
    db: db,
    sqlite: sqlite,
    backend: backend ?? this.backend,
    keys: keys ?? this.keys,
    storageId: storageId,
    deviceId: deviceId ?? this.deviceId,
    deviceName: deviceName,
    sources: sources,
    sinks: sinks,
    platform: platform,
    appVersion: appVersion,
    policy: policy ?? this.policy,
    log: log ?? this.log,
    batchDelay: batchDelay,
    schedule: schedule ?? this.schedule,
    channelRef: channelRef,
    loginKeys: loginKeys,
    restrictionRecheck: restrictionRecheck ?? this.restrictionRecheck,
  );
}

/// A reconnect prepared by [Profile.prepareReconnect]: the app stores
/// [deviceId], closes the profile and opens it again with
/// `config.copyWith(deviceId: deviceId, keys: storage.keys)`.
final class Reconnect {
  const Reconnect(this.deviceId, this.storage, this.keptOps);
  final Uint8List deviceId;
  final OpenedStorage storage;

  /// Own operations that will be sent again from the new device id.
  final int keptOps;
}

/// What [Profile.runMaintenance] runs besides the daily work (trash, GC,
/// deletions, snapshots): the settings of «Данные и обслуживание».
final class MaintenanceSchedule {
  const MaintenanceSchedule({
    this.integrityEveryDays = 7,
    this.compactEveryDays = 365,
  });

  /// Integrity check (section 10); 0 = only by hand.
  final int integrityEveryDays;

  /// «Сжать историю» (7.4, once a year by default); 0 = only by hand.
  final int compactEveryDays;
}

/// Result of [Profile.reportLostDevice].
final class LostDeviceReport {
  const LostDeviceReport({
    required this.sessions,
    required this.rotateMainKey,
    this.retirePending = false,
  });

  /// Other Mnemos sessions of the account: candidates to end.
  final List<AccountSession> sessions;

  /// SYNC-13-c: `device.retire` waits on this device (the account is
  /// restricted); it goes out once the restriction is lifted.
  final bool retirePending;

  /// Offer «сменить главный ключ»: the lost device holds the main key.
  final bool rotateMainKey;
}

/// A node as queries return it.
final class NodeInfo {
  const NodeInfo({
    required this.nodeId,
    required this.name,
    required this.isFolder,
    this.size,
    this.objectId,
    this.trashed = false,
  });
  final Uint8List nodeId;
  final String name;
  final bool isFolder;
  final int? size;
  final Uint8List? objectId;
  final bool trashed;
}

// ================================================================== host

final class CoreHost {
  /// One host per process (docs/ARCHITECTURE.md 3; review finding 54).
  CoreHost({
    required this.crypto,
    int Function()? nowMs,
    Future<void> Function(Duration)? sleep,
  }) : nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch),
       sleep = sleep ?? Future<void>.delayed {
    if (_alive) throw StateError('one CoreHost per process');
    _alive = true;
  }

  static bool _alive = false;

  final CryptoPrimitives crypto;
  final int Function() nowMs;
  final Future<void> Function(Duration) sleep;

  final Map<String, Profile> _profiles = {};
  final StreamController<HostEvent> _events = StreamController.broadcast();
  bool _disposed = false;

  Stream<HostEvent> get events => _events.stream;

  Iterable<Profile> get profiles => _profiles.values;
  Profile? profile(String id) => _profiles[id];

  /// Opens a profile and starts reading its channel.
  Future<Profile> openProfile(ProfileConfig config) async {
    if (_disposed) throw StateError('host disposed');
    if (_profiles.containsKey(config.id)) {
      throw StateError('profile ${config.id} is open');
    }
    final p = Profile._(this, config);
    _profiles[config.id] = p;
    p._start();
    return p;
  }

  /// How long a close waits for a running key change or sync by default (a
  /// switch, the app lock, the app's exit): the order of the other waits
  /// on the network (the logout's 20 s). Offline a change never ends (TDLib
  /// holds the send until the network is back), so the wait is bounded;
  /// a change cut by the close is restart-safe by its crash points (stage
  /// 3 review of PR 102, finding 1).
  static const keysCloseWait = Duration(seconds: 20);

  /// Closes profile [id]. A running key change and a running sync are
  /// waited for at most [keysWait] in all ([Duration.zero]: not at all —
  /// the local data wipe); then the profile closes anyway and its keys are
  /// wiped.
  Future<void> closeProfile(
    String id, {
    Duration keysWait = keysCloseWait,
  }) async {
    final p = _profiles.remove(id);
    await p?._close(keysWait);
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    for (final id in _profiles.keys.toList()) {
      await closeProfile(id);
    }
    await _events.close();
    _alive = false;
  }

  void _emit(HostEvent e) {
    if (!_events.isClosed) _events.add(e);
  }
}

/// SYNC-13-f, INVARIANTS.md #31: what is left of the FLOOD_WAIT pause
/// stored in the database of a profile that is not open (ms, 0 when none):
/// the app asks before it opens the profile and its Telegram client. A
/// clock set back: what is left is capped at the wait and the capped end
/// is stored at once, as on opening, so asking again counts down instead
/// of answering the whole wait every time (review А of PR 116, note A).
int floodPauseLeftMs(CommonDatabase db, {required int nowMs}) {
  Object? local(String key) {
    final r = db.select('SELECT value FROM sync_state WHERE key = ?', [key]);
    if (r.isEmpty) return null;
    return cborDecode(r.single['value']! as Uint8List);
  }

  final scheduler = TransferScheduler(nowMs: () => nowMs);
  scheduler.onFlood = () {
    db.execute(
      "INSERT OR REPLACE INTO sync_state(key, value) VALUES ('flood_wait', ?)",
      [cborEncode(scheduler.floodToMap())],
    );
  };
  scheduler.restoreFlood(_storedFlood(local));
  return scheduler.floodRemainingMs;
}

/// The stored pause, or null when it does not read (SYNC-13-f: damaged
/// data is no pause, the profile still opens).
Object? _storedFlood(Object? Function(String key) local) {
  try {
    return local('flood_wait');
  } on Object {
    return null;
  }
}

// =============================================================== profile

final class Profile {
  Profile._(CoreHost host, ProfileConfig config)
    : this._with(
        host,
        config,
        TransferScheduler(
          policy: config.policy,
          sleep: host.sleep,
          nowMs: host.nowMs,
        ),
        // SYNC-13-c: every request of the profile goes through the guard.
        AccountGuard(
          config.backend,
          nowMs: host.nowMs,
          recheck: config.restrictionRecheck,
        ),
      );

  Profile._with(this.host, this.config, this.scheduler, this.guard)
    : engine = SyncEngine(
        db: config.db,
        crypto: host.crypto,
        keys: config.keys,
        storageId: config.storageId,
        deviceId: config.deviceId,
        // Journal blocks are read through the scheduler too (#23).
        blockLoader: (ref) =>
            _loadBlock(host.crypto, _Paced(guard, scheduler), ref),
      ) {
    // Every request of maintenance and snapshots goes through the
    // scheduler: account-wide FLOOD_WAIT pause (INVARIANTS.md #23).
    final paced = _Paced(guard, scheduler);
    maintenance = Maintenance(
      engine: engine,
      channel: paced,
      partsOf: (ids) => backendParts(guard, scheduler, ids),
      mayCollect: (id) => repacker.mayCollect(id),
    );
    snapshots = SnapshotService(
      engine: engine,
      channel: paced,
      sqlite: config.sqlite,
      appVersion: config.appVersion,
    );
    transfers = FileTransfers(
      engine: engine,
      backend: guard,
      scheduler: scheduler,
      sources: config.sources,
      sinks: config.sinks,
      nowMs: host.nowMs,
      onProgress: (i) => host._emit(TransferProgress(id, i)),
      readChannel: () async {
        await sync();
        return _readToEnd;
      },
    );
  }

  final CoreHost host;
  final ProfileConfig config;
  final SyncEngine engine;
  final TransferScheduler scheduler;

  /// The backend as the profile uses it (SYNC-13-c).
  final AccountGuard guard;
  late final Maintenance maintenance;
  late final SnapshotService snapshots;
  late final ContainerRepacker repacker = ContainerRepacker(
    engine: engine,
    channel: maintenance.channel,
    nowMs: () => host.nowMs(),
    log: log,
    readToEnd: () => _readToEnd,
  );
  late final CompactionService compaction = CompactionService(
    engine: engine,
    snapshots: snapshots,
    repacker: repacker,
  );
  late final FileTransfers transfers;

  String get id => config.id;

  /// The guarded backend ([guard]); the app gives it to mirror stores.
  ChannelBackend get backend => guard;
  DiagLog? get log => config.log;

  StreamSubscription<ChannelEntry>? _live;
  Future<(Object, StackTrace)?>? _syncing;
  bool _resetSends = true;
  bool _again = false;

  /// Whether the last [sync] applied the channel up to its last message:
  /// false while it stopped (SYNC-4.4-b and the like), did not bind the
  /// channel or the profile is closed. Without it nothing is repacked,
  /// given up or deleted (SYNC-7.3-d, «Свой новый контейнер без записи»).
  bool _readToEnd = false;
  Timer? _flushTimer;
  bool _closed = false;
  int _lastWarnings = 0;

  /// Every command and task of the profile counts itself here; each end
  /// tells [whenIdle].
  int _active = 0;
  int get _activeTasks => _active;
  set _activeTasks(int n) {
    _active = n;
    if (isIdle) _wakeIdle();
  }

  int get _nowSeconds => host.nowMs() ~/ 1000;

  /// No sync, transfer or queued operation: the app may close the backend
  /// (INVARIANTS.md #31).
  /// Nothing is running: no sync, command, task or batch timer. The app
  /// may close the backend (INVARIANTS.md #31). Queued transfers that
  /// wait (failed, or held for Wi-Fi) and unsent operations do not count:
  /// see [hasPendingWork].
  bool get isIdle =>
      _syncing == null && _activeTasks == 0 && _flushTimer == null;

  Completer<void>? _idle;

  void _wakeIdle() {
    _idle?.complete();
    _idle = null;
  }

  /// Completes once the profile is [isIdle]: at once when it is already,
  /// and also when there is nothing to wait for — the profile closed, or a
  /// FLOOD_WAIT pause began and no request goes out until it ends. Never
  /// with an error; a caller that no longer waits just drops it. Only a
  /// signal: the next task may have begun meanwhile, so the caller looks
  /// at [isIdle] itself (INVARIANTS.md #31).
  Future<void> whenIdle() {
    if (isIdle || _closed) return Future.value();
    return (_idle ??= Completer<void>()).future;
  }

  /// A command that talks to the channel: a task of the profile.
  Future<T> _task<T>(Future<T> Function() body) async {
    _activeTasks++;
    try {
      return await body();
    } finally {
      _activeTasks--;
    }
  }

  /// Operations not confirmed yet or transfers still queued: the app
  /// retries them at its next chance (network back, Wi-Fi, a window).
  /// SYNC-13-c: writes held by an account restriction count only once a
  /// probe is due, so the app does not open Telegram for them in vain
  /// (INVARIANTS.md #31); nothing counts while the session is dead.
  bool get hasPendingWork {
    if (guard.status.dead) return false;
    // SYNC-13-f: during a flood pause every request would only wait.
    if (scheduler.floodRemainingMs > 0) return false;
    if (guard.mayWrite) {
      return engine.pendingOps().isNotEmpty || transfers.list().isNotEmpty;
    }
    return transfers.pendingDownloads().isNotEmpty;
  }

  /// The state of the Telegram account as this device knows it (SYNC-13-c).
  AccountStatus get accountStatus => guard.status;

  /// What is wrong with the storage channel now (SYNC-13-b); empty: fit.
  List<ChannelProblem> get channelProblems => guard.channelCheck.problems;

  /// A check of the storage channel answered since opening (SYNC-13-e).
  bool get channelChecked => guard.channelChecked;

  /// Changes the transfer settings on the fly (parallelism, speed limits,
  /// gentle mode, retries).
  void setTransferPolicy(TransferPolicy policy) => scheduler.setPolicy(policy);

  /// Changes «Данные и обслуживание» on the fly: the next maintenance run
  /// follows it.
  void setSchedule(MaintenanceSchedule schedule) => _schedule = schedule;
  late MaintenanceSchedule _schedule = config.schedule;

  /// The schedule the next maintenance run follows.
  MaintenanceSchedule get schedule => _schedule;

  /// Changes `restriction_recheck_hours` on the fly (SYNC-13-c).
  void setRestrictionRecheck(Duration recheck) => guard.recheck = recheck;

  void _saveAccount() => engine.sql.setLocal('account_state', guard.toMap());

  /// SYNC-13-b: the last answered check is kept locally (never in the
  /// channel), so a channel last seen unfit shows its banner after a
  /// restart without network too. Written only when it changed.
  void _saveCheck() {
    if (_closed || _dbGone) return;
    final map = guard.checkToMap();
    final key = map.values.join(',');
    if (key == _savedCheck) return;
    _savedCheck = key;
    engine.sql.setLocal('channel_check', map);
  }

  String? _savedCheck;

  /// SYNC-13-g: the least time between two checks by a return to the
  /// screen, from the last answered one (rule 23: a window activated again
  /// and again must not send a request each time). Short: the user who
  /// made the channel public in Telegram and came back must be told.
  static const recheckMinMs = 10000;

  /// The check by [recheckChannel] under way.
  Object? _rechecking;

  /// SYNC-13-g: checks the storage channel again. The app calls it when it
  /// is back on screen: a public name given to the channel in another app
  /// reaches an open client only with an answer of the server, so nothing
  /// tells of it by itself (live record of 20.12.2026). No timers
  /// (INVARIANTS.md #31, #32); calls while one check runs are dropped, and
  /// so are calls sooner than [recheckMinMs] after a check answered (a
  /// comparison with the clock, not a timer; a clock set back does not
  /// hold a check).
  /// A change comes as [ChannelCheckChanged], as after any check.
  void recheckChannel() {
    if (_closing || _closed || _rechecking != null || guard.status.dead) return;
    final looked = guard.lookedAtMs;
    if (looked != null) {
      final since = host.nowMs() - looked;
      if (since >= 0 && since < recheckMinMs) return;
    }
    final mine = _rechecking = Object();
    // SYNC-13-f: through the scheduler, as the check of the opening.
    _spawn(
      'channel check',
      () => scheduler.request(guard.checkChannel).whenComplete(() {
        if (identical(_rechecking, mine)) _rechecking = null;
      }),
      counts: false,
    );
  }

  /// SYNC-13-g: the backend opens a new client ([ReopeningBackend]): its
  /// channel is checked first, whatever became of a check the client before
  /// was still asked for (without network it is held until the closing).
  void _clientReopened() {
    guard.reopened();
    _rechecking = null;
    recheckChannel();
  }

  /// SYNC-13-f: the flood pause outlives the process (local only). An
  /// answer that arrives while the profile closes is stored too; only a
  /// request still running after the database is gone has nowhere to go.
  void _saveFlood() {
    _wakeIdle();
    if (_dbGone) return;
    engine.sql.setLocal('flood_wait', scheduler.floodToMap());
  }

  bool _dbGone = false;

  void _accountChanged(AccountStatus before) {
    _saveAccount();
    final now = guard.status;
    log?.warning('account state', {
      'from': SafeText(before.name),
      'to': SafeText(now.name),
    });
    host._emit(AccountStateChanged(id, now, appealLink: guard.appealLink));
    // Lifted: held records go out now (the client is online anyway).
    if (now == AccountStatus.ok && !_closed) _spawn('lifted', sync);
  }

  void _channelChanged() {
    // An answer that arrives after the profile closed tells nothing.
    if (_closed) return;
    final c = guard.channelCheck;
    log?.warning('channel check', {
      'problems': SafeText(c.problems.map((p) => p.name).join(',')),
    });
    host._emit(ChannelCheckChanged(id, c.problems, isOwner: c.isOwner));
    // Fixed: held records go out now.
    if (!guard.channelHeld && !_closed) _spawn('channel fixed', sync);
  }

  void _start() {
    // SYNC-13-f: a flood pause of the last process is waited out first.
    scheduler
      ..onFlood = _saveFlood
      ..restoreFlood(_storedFlood(engine.sql.local));
    // SYNC-13-f: re-checks the backend makes on its own are paced too.
    if (config.backend case final PacedChannelChecks p) {
      p.checkPacer = (check) => scheduler.request(check);
    }
    if (config.backend case final ReopeningBackend b) {
      b.onReopen = _clientReopened;
    }
    // SYNC-13-c: a restriction seen before is kept (locally only); the UI
    // learns it again on every opening.
    guard
      ..restore(engine.sql.local('account_state'))
      ..onChanged = _accountChanged
      ..onSaved = _saveAccount
      ..onChannelChanged = _channelChanged
      ..onChannelConfirmed = (() {
        if (!_closed) host._emit(ChannelConfirmed(id));
      })
      ..onChannelAnswered = _saveCheck
      ..listen();
    // SYNC-13-b: a channel last seen unfit is shown so until the check of
    // this opening answers — without network it may never (review A of
    // PR 125, M4). Nothing is confirmed yet: the first answer is told as
    // a [ChannelCheckChanged] of its own, even when it finds the same.
    if (guard.restoreCheck(engine.sql.local('channel_check'))) {
      _savedCheck = guard.checkToMap().values.join(',');
      final c = guard.channelCheck;
      host._emit(
        ChannelCheckChanged(
          id,
          c.problems,
          isOwner: c.isOwner,
          answered: false,
        ),
      );
    }
    // SYNC-13-b: the channel is checked on every opening and on every
    // change of its settings.
    // SYNC-13-f: through the scheduler, so a stored flood pause holds it.
    _spawn(
      'channel check',
      () => scheduler.request(guard.checkChannel),
      counts: false,
    );
    _saveAccount();
    if (guard.status != AccountStatus.ok) {
      host._emit(
        AccountStateChanged(id, guard.status, appealLink: guard.appealLink),
      );
    }
    final login = config.loginKeys;
    // Only before a file is accepted: later the login check is settled,
    // and keys a record kept too long (a process killed before it dropped
    // them) would be taken for a rollback (review of PR 64, Б1).
    if (login != null && engine.acceptedKeys == null) {
      engine.sql.setLocal('login_keys_hash', login.hash);
      engine.sql.setLocal('login_keys_version', login.keyVersion);
      engine.sql.setLocal('login_keys_flags', login.flags);
    }
    _ensureRegistered();
    _live = backend.newMessages.listen((e) {
      // SYNC-5.7-c: a message from the live stream is fresh.
      maintenance.noteFreshMessage(date: e.date, nowSeconds: _nowSeconds);
      if (_holdLive > 0) {
        _liveMissed = true;
        return;
      }
      _spawn('live', sync);
    });
    _spawn('open', sync);
  }

  int _holdLive = 0;
  bool _liveMissed = false;

  /// Runs [body] without syncing on live messages, then catches up: the
  /// snapshot S of «Сжать историю» is checked against the state at its
  /// own position (SYNC-7.4-a), so its own parts must not be applied while
  /// it is made.
  /// A password, recovery-key or master-key change runs: from its first
  /// step (before the sync and Argon2id) to its end. [_repairKeysCopy]
  /// does not start meanwhile (review of PR 68, second check, Г).
  int _keysChanging = 0;

  /// Stage 3 review, Б3: a key change is an active task of the profile.
  /// [isIdle] is false while it runs, and [_close] waits for it to end
  /// instead of tearing it down halfway (a switch or the app lock closing
  /// a strict profile). Completed when the last running change ends.
  Completer<void>? _keysDone;

  /// Set by [_close]: no new key change starts.
  bool _closing = false;

  Future<T> _keysChange<T>(Future<T> Function() body) async {
    if (_closing || _closed) throw StateError('profile is closing');
    _keysChanging++;
    _activeTasks++;
    _keysDone ??= Completer<void>();
    try {
      return await _withoutLive(body);
    } finally {
      _activeTasks--;
      if (--_keysChanging == 0) {
        _keysDone?.complete();
        _keysDone = null;
      }
    }
  }

  Future<T> _withoutLive<T>(Future<T> Function() body) async {
    _holdLive++;
    try {
      return await body();
    } finally {
      if (--_holdLive == 0 && _liveMissed) {
        _liveMissed = false;
        _spawn('live', sync);
      }
    }
  }

  /// «Сжать историю» now (7.4, a user action): makes and checks S and
  /// sends `checkpoint` + `history.compact`. Returns false when it has to
  /// be tried again (a checkpoint was asked for first, or a record came
  /// in meanwhile).
  Future<bool> compactNow() async {
    _activeTasks++;
    try {
      await sync();
      if (_outdated || engine.behindEpoch || !_readToEnd) return false;
      if (guard.writesHeld) return false; // SYNC-13-b, SYNC-13-c
      compaction.beginWindow(); // SYNC-7.3-g: one window per run
      var ok = await _withoutLive(compaction.start);
      await flush();
      // SYNC-7.4-d: repacks of containers were queued: once they are read
      // back the compaction goes on (at most three rounds of them).
      for (var i = 0; !ok && compaction.repackPending && i < 4; i++) {
        await sync();
        if (!_readToEnd) return false;
        ok = await _withoutLive(compaction.start);
        await flush();
      }
      return ok;
    } finally {
      _activeTasks--;
    }
  }

  void _ensureRegistered() {
    final known = engine.sql.exists(
      'SELECT 1 FROM devices WHERE device_id = ?',
      [config.deviceId],
    );
    final queued = engine.pendingOps().any((o) => o.type == 'device.register');
    if (known || queued) return;
    engine.enqueue([
      KnownOp('device.register', {
        'device_id': config.deviceId,
        'name': config.deviceName,
        'platform': config.platform,
        'app_version': config.appVersion,
        'rules_max': maxRulesVersion,
      }),
    ], nowMs: host.nowMs());
  }

  /// Runs background work in a guarded zone: an uncaught error goes to the
  /// diagnostic log (scrubbed) and out as [HostError], never silently lost
  /// (MNEMOS_REQUIREMENTS.md 8.6).
  ///
  /// [counts] false: not a task [isIdle] waits for — a check of the
  /// channel, which TDLib holds for as long as the device is offline and
  /// which loses nothing when the profile closes under it (review A of
  /// PR 125, M3).
  void _spawn(String what, Future<void> Function() body, {bool counts = true}) {
    runZonedGuarded(
      () async {
        if (counts) _activeTasks++;
        try {
          await body();
        } finally {
          if (counts) _activeTasks--;
        }
      },
      (e, s) {
        // SYNC-13-c: account problems reach the UI as AccountStateChanged
        // (sent by the guard once); a held write is not an error.
        // SYNC-13-b: so is a write held by an unfit channel
        // (ChannelCheckChanged tells the UI).
        if (e is AccountProblem || e is ChannelUnfit) return;
        log?.error('task failed', e, s, {'task': SafeText(what)});
        host._emit(HostError(id, _errorKind(e)));
      },
    );
  }

  static String _errorKind(Object e) => switch (e) {
    FloodWait() => 'flood_wait',
    NetworkError() => 'network',
    ChannelNotFound() => 'not_found',
    ChannelException() => 'channel',
    MnemosCryptoException() => 'crypto',
    SourceUnavailable() => 'source',
    _ => 'internal',
  };

  // ================================================================== sync

  /// Reads the channel to the end and sends own records, one in flight
  /// (SYNC-4.1-c), until nothing is left. Concurrent calls join the
  /// running one (which then runs once more).
  Future<void> sync() async {
    if (_closed) return;
    // The shared future never completes with an error: callers may sit in
    // different error zones (tasks run under runZonedGuarded), and Dart
    // does not deliver an error across them — the other caller would hang.
    // Each caller rethrows the outcome in its own zone.
    var f = _syncing;
    if (f != null) {
      _again = true;
    } else {
      f = _syncing = _syncLoop()
          .then<(Object, StackTrace)?>(
            (_) => null,
            onError: (Object e, StackTrace s) => (e, s),
          )
          .whenComplete(() {
            _syncing = null;
            if (isIdle) _wakeIdle();
          });
    }
    final outcome = await f;
    if (outcome != null) Error.throwWithStackTrace(outcome.$1, outcome.$2);
  }

  Future<void> _syncLoop() async {
    do {
      _again = false;
      await _syncOnce();
    } while (_again && !_closed);
  }

  Future<void> _syncOnce() async {
    _readToEnd = false;
    if (!await _bindChannel()) return;
    if (engine.appliedUpto == 0 && engine.loadedSnapshotUpto == null) {
      // A new device: the newest usable snapshot first (6.4).
      try {
        await snapshots.loadBest();
      } on MnemosCryptoException {
        // No usable snapshot: the journal from the start.
      }
    }
    final probes = engine.rollbackProbe();
    for (var round = 0; round < 100000 && !_closed; round++) {
      final stop = await _pull();
      if (stop == null && round == 0) {
        await _checkKeys();
        await _repairKeysCopy();
        await _dropOrphanCopy();
      }
      if (stop == null && _resetSends) {
        // Once per opening, after the channel is read (own records that
        // did arrive are confirmed by now).
        _resetSends = false;
        engine.resetUnconfirmedSends();
      }
      if (stop != null) {
        if (stop.reason == StopReason.hashMismatch) {
          final again = await _rebuild();
          if (again != null) _stopped(again);
        } else {
          if (stop.reason == StopReason.needsPassword &&
              await _resolveRotation() &&
              !engine.needsPassword) {
            _again = true; // own rotation won: go on with the new key
            return;
          }
          _stopped(stop);
          _askPassword();
        }
        return;
      }
      if (!await _pushOne()) break;
    }
    _readToEnd = !_closed;
    // SYNC-4.3-b: a file deduplicated onto an object that a concurrent GC
    // collected is uploaded again as soon as the device applies that, not
    // only in the maintenance window (its local original may be gone).
    if (!_closed) transfers.requeueLost();
    if (!_closed) await _checkRollback(probes);
    if (!_closed) {
      try {
        await _resolveRotation();
      } on AccountProblem {
        // SYNC-13-c: the pin waits for the next probe; still remembered.
      } on ChannelUnfit {
        // SYNC-13-b: the same until the channel is fixed.
      }
    }
    _askPassword();
    if (!_retiredShown && engine.retired) {
      _retiredShown = true;
      host._emit(DeviceRetired(id));
    }
    final gaps = engine.gapWarnings(_nowSeconds);
    final gapsKey = gaps.toString();
    if (gaps.isNotEmpty && gapsKey != _lastGaps) {
      host._emit(SeqGapsWarning(id, gaps));
    }
    _lastGaps = gapsKey;
    final w = engine.integrityWarnings;
    if (w > _lastWarnings) {
      _lastWarnings = w;
      host._emit(IntegrityWarning(id, w));
    }
    host._emit(
      SyncProgress(id, engine.appliedUpto, engine.pendingOps().length),
    );
  }

  String _lastGaps = '{}';
  bool _retiredShown = false;
  bool _passwordAsked = false;

  /// CRYPTO-4.5-b: once per rotation seen, the app asks for the password
  /// (not while this device's own rotation waits to be decided).
  void _askPassword() {
    if (engine.needsPassword &&
        !_passwordAsked &&
        engine.sql.local('rot_version') == null) {
      _passwordAsked = true;
      host._emit(PasswordNeeded(id));
    }
  }

  bool _keysMissingShown = false;

  // ================================================================== keys

  void _hold(KeysDecision d, Uint8List hash) {
    engine.keysHeld = true;
    engine.sql.setLocal('held_keys_hash', hash);
    host._emit(KeysNotAccepted(id, d));
  }

  /// CRYPTO-4.3-c item 3, CRYPTO-4.3-f: once the journal is read, the file
  /// the device logged in with must be the one announced last; a change
  /// announced by another device is accepted when its file is found.
  Future<void> _checkKeys() async {
    final crypto = host.crypto;
    final latest = engine.announcedKeysHash;
    final accepted = engine.acceptedKeys;
    final loginHash = engine.sql.local('login_keys_hash');
    final loginVersion = engine.sql.local('login_keys_version');
    final loginFlags = engine.sql.local('login_keys_flags');
    if (loginHash is Uint8List && loginVersion is int) {
      final login = AcceptedKeys(
        hash: loginHash,
        keyVersion: loginVersion,
        flags: loginFlags is int ? loginFlags : 0,
      );
      final d = decideKeysAcceptanceOf(
        crypto: crypto,
        main: login,
        accepted: accepted,
        latestAnnouncedHash: latest,
      );
      // The hold is set before the login is forgotten: a crash in between
      // decides again at the next start.
      if (d == KeysDecision.accept || d == KeysDecision.unchanged) {
        _accept(login);
        engine.keysHeld = false;
      } else {
        _hold(d, loginHash);
      }
      engine.sql.setLocal('login_keys_hash', null);
      engine.sql.setLocal('login_keys_version', null);
      engine.sql.setLocal('login_keys_flags', null);
      return;
    }
    if (latest == null) return;
    if (engine.keysHeld) {
      // The file held back may be announced later (published before its
      // keys.update): then it is legitimate after all.
      final held = engine.sql.local('held_keys_hash');
      if (held is Uint8List && crypto.constantTimeEquals(held, latest)) {
        final found = await _findKeysFile(latest);
        if (found != null &&
            (accepted == null ||
                found.$3.currentKeyVersion >= accepted.keyVersion)) {
          _accept(
            AcceptedKeys(
              hash: latest,
              keyVersion: found.$3.currentKeyVersion,
              flags: found.$3.flags,
            ),
          );
          engine.keysHeld = false;
        }
      }
      return;
    }
    if (accepted != null && crypto.constantTimeEquals(latest, accepted.hash)) {
      return;
    }
    // Announced and not found: looked for again at most once an hour
    // (energy; review of PR 68, fourth check, 3), sooner for another hash.
    final missing = engine.sql.local(_missingHash);
    final missingAt = engine.sql.local(_missingTried);
    if (missing is Uint8List &&
        crypto.constantTimeEquals(missing, latest) &&
        missingAt is int &&
        missingAt <= _nowSeconds &&
        _nowSeconds - missingAt < unverifiedRetrySeconds) {
      return;
    }
    final found = await _findKeysFile(latest);
    engine.sql.setLocal(_missingHash, found == null ? latest : null);
    engine.sql.setLocal(_missingTried, found == null ? _nowSeconds : null);
    if (found == null) {
      // Announced but not (yet) visible: the integrity check reports it.
      if (!_keysMissingShown) {
        _keysMissingShown = true;
        log?.warning('keys.announced_missing');
      }
      return;
    }
    final d = decideKeysAcceptanceOf(
      crypto: crypto,
      main: AcceptedKeys(hash: latest, keyVersion: found.$3.currentKeyVersion),
      accepted: accepted,
      latestAnnouncedHash: latest,
    );
    if (d == KeysDecision.accept || d == KeysDecision.unchanged) {
      _accept(
        AcceptedKeys(
          hash: latest,
          keyVersion: found.$3.currentKeyVersion,
          flags: found.$3.flags,
        ),
      );
    } else {
      _hold(d, latest);
    }
  }

  /// Accepts [k]; a change of its flags is told to the app.
  void _accept(AcceptedKeys k) {
    final before = engine.acceptedKeys?.flags;
    engine.acceptedKeys = k;
    if (before != k.flags) host._emit(KeysFlagsChanged(id));
  }

  /// `flags` of the accepted `keys.bin` (CRYPTO-4.3-g). Until the journal
  /// is read, those of the file this device logged in with (it made or
  /// opened that file itself); null before either: not known, never «0»
  /// (review of PR 64, Б1: an unknown storage looked protected).
  int? get acceptedKeysFlags {
    final a = engine.acceptedKeys;
    if (a != null) return a.flags;
    final login = engine.sql.local('login_keys_flags');
    return login is int ? login : null;
  }

  /// A `keys.bin` is accepted (CRYPTO-4.3-c item 3): its flags are the
  /// storage's, not only those this device logged in with.
  bool get keysAccepted => engine.acceptedKeys != null;

  /// No storage password yet (CRYPTO-4.1-f): the red banner. Null: not
  /// known (the callers take it as «no password», requirements 8.5).
  bool? get passwordUnset {
    final f = acceptedKeysFlags;
    return f == null ? null : f & KeysFormat.flagPwUnset != 0;
  }

  /// The recovery key was never shown (CRYPTO-4.2-e): the yellow banner.
  /// False while the flags are not known (the red banner stands then).
  bool get recoveryKeyUnseen =>
      (acceptedKeysFlags ?? 0) & KeysFormat.flagRkUnseen != 0;

  /// The `keys.bin` copies of the channel, pinned first, at most
  /// [maxKeysFileBytes] each; [history] adds the unpinned ones.
  Stream<(int, Uint8List)> _keysFiles({required bool history}) async* {
    final seen = <int>{};
    final pinned = await scheduler.request(backend.pinnedMessages);
    final entries = <ChannelEntry>[];
    for (var i = 0; i < pinned.length; i += StorageChannel.batch) {
      final ids = pinned.sublist(
        i,
        i + StorageChannel.batch < pinned.length
            ? i + StorageChannel.batch
            : pinned.length,
      );
      for (final e in await scheduler.request(() => backend.getMessages(ids))) {
        if (e != null) entries.add(e);
      }
    }
    Future<Uint8List?> load(ChannelEntry e) async {
      if (e.fileName != keysFileName || !seen.add(e.id)) return null;
      final size = await scheduler.request(() => backend.documentSize(e.id));
      if (size > maxKeysFileBytes) return null;
      return scheduler.request(() => backend.downloadDocument(e.id));
    }

    for (final e in entries) {
      final b = await load(e);
      if (b != null) yield (e.id, b);
    }
    if (!history) return;
    await for (final e in readWholeChannel(_Paced(backend, scheduler))) {
      final b = await load(e);
      if (b != null) yield (e.id, b);
    }
  }

  /// The copy of `keys.bin` whose hash is [hash], pinned copies first. The
  /// whole history is read once per hash; after that only pinned copies
  /// are looked at (a missing file would cost a full scan at every sync).
  Future<(int, Uint8List, KeysFile)?> _findKeysFile(Uint8List hash) async {
    final searched = engine.sql.local('keys_searched');
    final history =
        searched is! Uint8List ||
        !host.crypto.constantTimeEquals(searched, hash);
    await for (final (msg, bytes) in _keysFiles(history: history)) {
      if (!host.crypto.constantTimeEquals(
        keysFileHash(host.crypto, bytes),
        hash,
      )) {
        continue;
      }
      try {
        final f = KeysFile.parse(bytes);
        if (bytesEqual(f.storageId, config.storageId)) return (msg, bytes, f);
      } on MnemosCryptoException {
        continue;
      }
    }
    if (history) engine.sql.setLocal('keys_searched', hash);
    return null;
  }

  /// CRYPTO-4.3-f: the device sends nothing until the user enters the
  /// password of the current `keys.bin`.
  bool get keysHeld => engine.keysHeld;

  /// CRYPTO-4.5-d: this device's `keys.rotate` waits to be decided.
  bool get rotationPending => engine.sql.local('rot_version') != null;

  /// CRYPTO-4.5-b: a rotation won on another device; sync waits for the
  /// new password ([unlock]).
  bool get needsPassword => engine.needsPassword;

  /// Enters the password (or the recovery key; exactly one) of the
  /// `keys.bin` the journal announces last: after a rotation on another
  /// device (CRYPTO-4.5-b) or after [KeysNotAccepted]. The master keys it
  /// holds join the key ring; sync goes on. Throws
  /// [WrongPasswordException] / [WrongRecoveryKeyException].
  Future<void> unlock({
    Uint8List? password,
    RecoveryKey? recoveryKey,
    KeysService? keysService,
  }) => _task(() async {
    if ((password == null) == (recoveryKey == null)) {
      throw ArgumentError('either a password or a recovery key');
    }
    final latest = engine.announcedKeysHash ?? engine.acceptedKeys?.hash;
    if (latest == null) throw StateError('no announced keys.bin');
    engine.sql.setLocal('keys_searched', null);
    final found = await _findKeysFile(latest);
    if (found == null) throw StateError('the current keys.bin is not found');
    final (_, bytes, file) = found;
    final ks = keysService ?? KeysService(host.crypto);
    final ring = password != null
        ? ks.openWithPassword(file, password)
        : ks.openWithRecoveryKey(file, recoveryKey!);
    try {
      for (final v in ring.versions.toList()..sort()) {
        if (!engine.keys.hasVersion(v)) {
          engine.keys.addMaster(
            v,
            host.crypto.secureCopy(ring.master(v).extractBytes()),
          );
        }
      }
      engine.keys.switchCurrent(file.currentKeyVersion);
    } finally {
      ring.dispose();
    }
    _accept(
      AcceptedKeys(
        hash: keysFileHash(host.crypto, bytes),
        keyVersion: file.currentKeyVersion,
        flags: file.flags,
      ),
    );
    // The file entered is the current one: the login check is settled.
    engine.sql.setLocal('login_keys_hash', null);
    engine.sql.setLocal('login_keys_version', null);
    engine.sql.setLocal('login_keys_flags', null);
    engine.keysHeld = false;
    _passwordAsked = false;
    host._emit(KeysChanged(id));
    await sync();
  });

  /// Whether [password] is the storage password: it opens the `keys.bin`
  /// the journal announces last. Nothing changes; the app uses it to let
  /// the user reset a forgotten PIN (requirements 8.5). Argon2id runs in
  /// another isolate, so the interface keeps drawing. [password] is zeroed.
  /// [StateError] when the current `keys.bin` is not found.
  Future<bool> checkPassword(Uint8List password) =>
      _task(() => _checkPassword(password));

  // Not a closure inside [_task]: the isolate would be sent the profile.
  Future<bool> _checkPassword(Uint8List password) async {
    final pw = Uint8List.fromList(password);
    password.fillRange(0, password.length, 0);
    try {
      final latest = engine.announcedKeysHash ?? engine.acceptedKeys?.hash;
      if (latest == null) throw StateError('no announced keys.bin');
      final found = await _findKeysFile(latest);
      if (found == null) throw StateError('the current keys.bin is not found');
      final bytes = found.$2;
      final sodium = host.crypto.sodium;
      // The isolate gets its own copy of [pw] (zeroed there); this one is
      // zeroed below once the isolate is done.
      return await sodium.runIsolated((_, _) {
        try {
          KeysService(CryptoPrimitives(sodium))
              .openWithPassword(KeysFile.parse(bytes), pw)
              .dispose();
          return true;
        } on WrongPasswordException {
          return false;
        } finally {
          pw.fillRange(0, pw.length, 0);
        }
      });
    } finally {
      pw.fillRange(0, pw.length, 0);
    }
  }

  /// Whether [words] are the recovery key of the `keys.bin` the journal
  /// announces last, like [checkPassword]: nothing changes. Words that are
  /// not a recovery key (count, unknown word, checksum) are `false`.
  /// [StateError] when the current `keys.bin` is not found.
  Future<bool> checkRecoveryKey(List<String> words) => _task(() async {
    final latest = engine.announcedKeysHash ?? engine.acceptedKeys?.hash;
    if (latest == null) throw StateError('no announced keys.bin');
    final found = await _findKeysFile(latest);
    if (found == null) throw StateError('the current keys.bin is not found');
    final RecoveryKey key;
    try {
      key = RecoveryKey.fromWords(host.crypto, words);
    } on MnemosCryptoException {
      return false;
    }
    try {
      KeysService(host.crypto).openWithRecoveryKey(found.$3, key).dispose();
      return true;
    } on WrongRecoveryKeyException {
      return false;
    } finally {
      key.dispose();
    }
  });

  Future<(int, Uint8List, KeysFile)> _readyForKeys() async {
    await sync();
    if (engine.writesBlocked || engine.retired) {
      throw StateError('the profile cannot change keys now');
    }
    if (engine.sql.local('rot_version') != null) {
      throw StateError('a rotation is still being decided');
    }
    final accepted = engine.acceptedKeys;
    final current = engine.announcedKeysHash ?? accepted?.hash;
    if (current == null) throw StateError('no accepted keys.bin yet');
    final found = await _findKeysFile(current);
    if (found == null) throw StateError('the current keys.bin is not found');
    return found;
  }

  /// CRYPTO-4.4-b: a new password. The new `keys.bin` is published and
  /// pinned, then `keys.update`; once it is applied and the file read back
  /// from the channel opens with the new password, older copies are
  /// deleted (CRYPTO-4.4-a).
  Future<KeysUpdateResult> changePassword(
    Uint8List newPassword, {
    KeysService? keysService,
  }) => _keysChange(() async {
    final (oldMsg, _, file) = await _readyForKeys();
    final ks = keysService ?? KeysService(host.crypto);
    final bytes = ks.changePassword(file, engine.keys, newPassword).encode();
    return _publishUpdate(
      oldMsg,
      bytes,
      kind: file.flags & KeysFormat.flagPwUnset != 0
          ? KeysCopyKind.firstPassword
          : KeysCopyKind.password,
      (down) => ks.verifyPublished(down, bytes, newPassword),
    );
  });

  /// CRYPTO-4.4-c: a new recovery key, returned to be shown once (the
  /// caller disposes it). The old one stops working when the old copies
  /// are deleted. [beforeSend] is called right before the new `keys.bin`
  /// is sent: a failure before it left nothing in the channel.
  Future<(KeysUpdateResult, RecoveryKey)> newRecoveryKey({
    KeysService? keysService,
    void Function()? beforeSend,
  }) => _keysChange(() async {
    final (oldMsg, _, file) = await _readyForKeys();
    final ks = keysService ?? KeysService(host.crypto);
    final change = ks.newRecoveryKey(file, engine.keys);
    final bytes = change.keysFile.encode();
    final KeysUpdateResult r;
    try {
      r = await _publishUpdate(
        oldMsg,
        bytes,
        beforeSend: beforeSend,
        kind: KeysCopyKind.recoveryKey,
        (down) {
          if (!host.crypto.constantTimeEquals(down, bytes)) return false;
          try {
            ks
                .openWithRecoveryKey(KeysFile.parse(down), change.recoveryKey)
                .dispose();
            return true;
          } on MnemosCryptoException {
            return false;
          }
        },
      );
    } on Object {
      change.recoveryKey.dispose();
      rethrow;
    }
    return (r, change.recoveryKey);
  });

  Future<KeysUpdateResult> _publishUpdate(
    int oldMsg,
    Uint8List bytes,
    bool Function(Uint8List downloaded) verify, {
    required KeysCopyKind kind,
    void Function()? beforeSend,
  }) async {
    return _publishUpdateOnce(
      oldMsg,
      bytes,
      verify,
      kind: kind,
      beforeSend: beforeSend,
    );
  }

  Future<KeysUpdateResult> _publishUpdateOnce(
    int oldMsg,
    Uint8List bytes,
    bool Function(Uint8List downloaded) verify, {
    required KeysCopyKind kind,
    void Function()? beforeSend,
  }) async {
    final crypto = host.crypto;
    final hash = keysFileHash(crypto, bytes);
    await _dropUnannouncedOwnCopy();
    beforeSend?.call();
    // Written before the copy is sent: a kill before `keys.update` is
    // queued leaves a copy nobody announces; the next change deletes it
    // ([_dropUnannouncedOwnCopy]; review of PR 64, minor 3).
    engine.sql.setLocal(_keysSentKey, hash);
    // CRYPTO-4.4-a (review of PR 68, 4): the bytes kept until the change's
    // fate is known, so a copy that does not verify is published again
    // later ([_repairKeysCopy]), across a restart too.
    _beginUnverified(bytes, oldMsg, kind);
    crashPoint('keys.update.recorded');
    final sent = await _sendKeysCopy(bytes);
    crashPoint('keys.update.sent');
    await scheduler.request(() => backend.setPinned(sent.id, pinned: true));
    crashPoint('keys.update.pinned');
    _queue([
      KnownOp('keys.update', {
        'key_version': engine.keyVersion,
        'keys_hash': hash,
      }),
    ]);
    crashPoint('keys.update.queued');
    try {
      await flush();
    } on ChannelException {
      return KeysUpdateResult.pending; // sent by a later sync
    }
    final latest = engine.announcedKeysHash;
    if (latest == null || !crypto.constantTimeEquals(latest, hash)) {
      if (engine.pendingOps().any((o) => _announces(o, hash))) {
        // Not sent yet (offline): it goes out later; nothing is deleted.
        return KeysUpdateResult.pending;
      }
      // Another device's `keys.update` came after ours: the last one wins
      // (CRYPTO-4.3-f). Our file opens the same MK with the password that
      // lost: it goes (CRYPTO-4.4-a).
      await scheduler.request(() => backend.setPinned(sent.id, pinned: false));
      await scheduler.request(() => backend.deleteMessages([sent.id]));
      engine.sql.setLocal(_keysSentKey, null);
      _setUnverified(null, 0, const []);
      return KeysUpdateResult.superseded;
    }
    // `keys.update` is applied: the new file is the one announced, and the
    // new secret must reach the caller even if the channel fails below.
    // Read back from the channel: the pinned copy we published.
    // CRYPTO-4.4-a (stage 3 review, V12): a copy that does not open is
    // published again with the same bytes (the hash announced stays the
    // same), up to [_republishTries] times; the new secret stays in force
    // either way and reaches the caller.
    crashPoint('keys.update.announced');
    var copy = sent.id;
    final failed = <int>[];
    for (var attempt = 0; ; attempt++) {
      final Uint8List down;
      try {
        down = await scheduler.request(() => backend.downloadDocument(copy));
      } on ChannelException {
        // Not read back yet: the old copies stay until it is.
        return KeysUpdateResult.pending;
      }
      if (verify(down)) break;
      failed.add(copy);
      _setUnverified(bytes, oldMsg, failed);
      if (attempt >= _republishTries) return KeysUpdateResult.verifyFailed;
      try {
        final again = await _sendKeysCopy(bytes);
        await scheduler.request(
          () => backend.setPinned(again.id, pinned: true),
        );
        copy = again.id;
      } on ChannelException {
        return KeysUpdateResult.verifyFailed;
      }
      crashPoint('keys.update.republished');
    }
    // A verified copy exists: the ones that did not open go.
    try {
      for (final id in failed) {
        await scheduler.request(() => backend.setPinned(id, pinned: false));
      }
      if (failed.isNotEmpty) {
        await scheduler.request(() => backend.deleteMessages(failed));
      }
    } on ChannelException {
      // Unannounced by content they are not: the integrity check sees
      // copies that do not open.
    }
    crashPoint('keys.update.failed_deleted');
    final published = KeysFile.parse(bytes);
    _accept(
      AcceptedKeys(
        hash: hash,
        keyVersion: published.currentKeyVersion,
        flags: published.flags,
      ),
    );
    engine.sql.setLocal(_keysSentKey, null);
    crashPoint('keys.update.accepted');
    try {
      await _deleteOlderKeysCopies(oldMsg, hash);
      crashPoint('keys.update.old_deleted');
      _setUnverified(null, 0, const []);
    } on ChannelException {
      // Verified: the old copies are deleted by the next pass
      // ([_repairKeysCopy]) or the integrity check.
    }
    return KeysUpdateResult.done;
  }

  /// The announced `keys.bin` not found ([_checkKeys]): its hash and when.
  static const _missingHash = 'keys_missing_hash';
  static const _missingTried = 'keys_missing_tried_s';

  // ---- CRYPTO-4.4-a: a new keys.bin not confirmed yet (review of PR 68, 4)

  static const _unvBytes = 'keys_unv_bytes';

  static const _unvReplaced = 'keys_unv_replaced';
  static const _unvFailed = 'keys_unv_failed';
  static const _unvTried = 'keys_unv_tried_s';

  /// Messages known to hold these bytes: the copies this device sent, and
  /// one found by a search (review of PR 68, second check, М1).
  static const _unvCopies = 'keys_unv_copies';

  /// Set before a copy is sent, cleared once its message is recorded: a
  /// copy cut on the way may be in the channel unrecorded (М1).
  static const _unvSending = 'keys_unv_sending';

  /// Later checks in a row whose download differed from the bytes (М2).
  static const _unvBad = 'keys_unv_bad';

  /// [KeysCopyKind.index] of the change (for the app's banner).
  static const _unvKind = 'keys_unv_kind';

  /// Republication tries at most this often while the copy stays
  /// unconfirmed (energy: one send and one download an hour at most).
  static const unverifiedRetrySeconds = 3600;

  /// CRYPTO-4.4-a (М2): after this many failed later checks in a row no new
  /// copy is published (the three checks of the change itself are not
  /// counted): a fault that outlives 8 copies over hours is not a chance
  /// one, and more copies only litter the channel.
  static const unverifiedMaxChecks = 5;

  /// Once [unverifiedMaxChecks] is reached, the last copy is only read back
  /// and compared, this often.
  static const unverifiedStuckRetrySeconds = 24 * 3600;

  /// Keeps (or with null [bytes] forgets) the new `keys.bin` of this
  /// device's change, the copy it replaced and its own copies that did not
  /// verify. In the local database, encrypted like the rest of it.
  void _setUnverified(Uint8List? bytes, int replaced, List<int> failed) {
    final sql = engine.sql;
    sql.setLocal(_unvBytes, bytes);
    sql.setLocal(_unvReplaced, bytes == null ? null : replaced);
    sql.setLocal(_unvFailed, bytes == null ? null : failed.join(','));
    if (bytes == null) {
      for (final k in [_unvTried, _unvCopies, _unvSending, _unvBad, _unvKind]) {
        sql.setLocal(k, null);
      }
    }
  }

  /// A new record: nothing known of an earlier change's copies.
  void _beginUnverified(Uint8List bytes, int replaced, KeysCopyKind kind) {
    _setUnverified(null, 0, const []);
    _setUnverified(bytes, replaced, const []);
    engine.sql.setLocal(_unvKind, kind.index);
  }

  List<int> _idsOf(String key) => [
    for (final f in (engine.sql.local(key) as String? ?? '').split(','))
      if (f.isNotEmpty) int.parse(f),
  ];

  void _setIds(String key, Iterable<int> ids) =>
      engine.sql.setLocal(key, ids.isEmpty ? null : ids.join(','));

  /// Sends a copy of [bytes] and records its message (М1). [own]: whether
  /// the record is still this caller's (a repair yields to a new change).
  Future<SentMessage> _sendKeysCopy(
    Uint8List bytes, {
    bool Function()? own,
  }) async {
    final mine = own ?? () => true;
    if (mine()) engine.sql.setLocal(_unvSending, 1);
    final sent = await scheduler.request(
      () => backend.sendDocumentMessage(keysFileName, bytes),
    );
    if (mine()) {
      _setIds(_unvCopies, {..._idsOf(_unvCopies), sent.id});
      engine.sql.setLocal(_unvSending, null);
    }
    return sent;
  }

  /// Whether a new `keys.bin` of this device waits to be confirmed.
  bool get keysCopyUnverified => engine.sql.local(_unvBytes) is Uint8List;

  /// CRYPTO-4.4-a (М2): that copy still reads back damaged after
  /// [unverifiedMaxChecks] later checks; no new copies go out.
  bool get keysCopyStuck =>
      keysCopyUnverified &&
      (engine.sql.local(_unvBad) as int? ?? 0) >= unverifiedMaxChecks;

  /// What change [keysCopyStuck] is about; null when it is not stuck.
  KeysCopyKind? get keysCopyStuckKind {
    if (!keysCopyStuck) return null;
    final k = engine.sql.local(_unvKind);
    return k is int && k >= 0 && k < KeysCopyKind.values.length
        ? KeysCopyKind.values[k]
        : KeysCopyKind.password;
  }

  /// CRYPTO-4.4-a (review of PR 68, 4): finishes a change whose copy was
  /// not confirmed (not read back, did not verify, or the process killed
  /// on the way). Once the change is announced: a copy with its hash is
  /// looked for among the recorded messages (the whole history only when
  /// none is recorded, none is left, or a send was cut; М1); none — the
  /// same bytes are published again and pinned (not after
  /// [unverifiedMaxChecks] failed checks: then only the last copy is read
  /// back, once a day; М2); a copy whose downloaded bytes equal the kept
  /// ones is confirmed. Then the file is accepted and the replaced, older
  /// and own other copies go; a failed check deletes the own failed copies
  /// but the last. Superseded or never announced: forgotten (an
  /// unannounced copy is [_dropUnannouncedOwnCopy]'s). Every step may be
  /// cut: the record stays and the next pass goes on (a copy found
  /// unpinned is pinned).
  Future<void> _repairKeysCopy() async {
    final sql = engine.sql;
    final bytes = sql.local(_unvBytes);
    if (bytes is! Uint8List || _keysChanging > 0) return;
    final crypto = host.crypto;
    final hash = keysFileHash(crypto, bytes);
    // A change started meanwhile owns the record now: this pass leaves
    // it as that change wrote it (review of PR 68, second check, Г).
    bool still() {
      final now = sql.local(_unvBytes);
      return _keysChanging == 0 &&
          now is Uint8List &&
          crypto.constantTimeEquals(now, bytes);
    }

    final latest = engine.announcedKeysHash;
    if (latest == null || !crypto.constantTimeEquals(latest, hash)) {
      if (engine.pendingOps().any((o) => _announces(o, hash))) return;
      // Never announced, or superseded: forgotten. Its own copy, if it
      // went out, is [_dropOrphanCopy]'s (right after, in this pass).
      _setUnverified(null, 0, const []);
      return;
    }
    if (engine.keysHeld ||
        engine.needsPassword ||
        engine.behindEpoch ||
        engine.writesBlocked ||
        guard.writesHeld) {
      return;
    }
    final bad = sql.local(_unvBad) as int? ?? 0;
    final stuck = bad >= unverifiedMaxChecks;
    final every = stuck ? unverifiedStuckRetrySeconds : unverifiedRetrySeconds;
    final tried = sql.local(_unvTried);
    // A mark in the future (the clock set back) counts as expired.
    if (tried is int && tried <= _nowSeconds && _nowSeconds - tried < every) {
      return;
    }
    sql.setLocal(_unvTried, _nowSeconds);
    final replaced = sql.local(_unvReplaced);
    final failed = _idsOf(_unvFailed);
    try {
      // М1: the recorded messages first; the whole history only when none
      // is recorded, none is left, or a send was cut (it may be there
      // unrecorded, not pinned yet).
      final recorded = _idsOf(_unvCopies);
      final present = <int>[];
      for (var i = 0; i < recorded.length; i += StorageChannel.batch) {
        final ids = recorded.sublist(
          i,
          i + StorageChannel.batch < recorded.length
              ? i + StorageChannel.batch
              : recorded.length,
        );
        for (final e in await scheduler.request(
          () => backend.getMessages(ids),
        )) {
          if (e != null && e.fileName == keysFileName) present.add(e.id);
        }
      }
      present.sort();
      int? copy;
      for (final id in present.reversed) {
        if (!failed.contains(id)) {
          copy = id;
          break;
        }
      }
      if (present.isEmpty || sql.local(_unvSending) != null) {
        sql.setLocal('keys_searched', null);
        final found = (await _findKeysFile(hash))?.$1;
        if (found != null && !present.contains(found)) {
          present
            ..add(found)
            ..sort();
        }
        if (still()) {
          _setIds(_unvCopies, present);
          sql.setLocal(_unvSending, null);
        }
        copy = found ?? copy;
      } else if (still() && present.length != recorded.length) {
        _setIds(_unvCopies, present); // the deleted ones forgotten
      }
      // М2: past the limit no new copy; the last failed one is checked.
      final last = present.isEmpty ? null : present.last;
      copy ??= stuck ? last : null;
      if (copy == null) {
        copy = (await _sendKeysCopy(bytes, own: still)).id;
        crashPoint('keys.repair.sent');
      }
      final target = copy;
      await scheduler.request(() => backend.setPinned(target, pinned: true));
      crashPoint('keys.repair.pinned');
      final down = await scheduler.request(
        () => backend.downloadDocument(target),
      );
      if (!crypto.constantTimeEquals(down, bytes)) {
        // Damaged again: tried at the next due pass. The own failed copies
        // but this last one go: one pinned copy with the hash announced
        // stays (it may open on the other devices).
        if (!still()) return;
        final older = [
          for (final f in {...failed, ...present})
            if (f != target) f,
        ];
        // Kept in the record until deleted: a pass cut on the way leaves
        // them to the next one (review of PR 68, fourth check, 2).
        final keep = replaced is int ? replaced : 0;
        _setUnverified(bytes, keep, [...older, target]);
        _setIds(_unvCopies, [...older, target]);
        sql.setLocal(_unvBad, bad + 1);
        if (bad + 1 == unverifiedMaxChecks) {
          host._emit(KeysCopyStuck(id, keysCopyStuckKind!));
        }
        crashPoint('keys.repair.bad_recorded');
        for (final m in older) {
          await scheduler.request(() => backend.setPinned(m, pinned: false));
        }
        for (var i = 0; i < older.length; i += StorageChannel.batch) {
          final part = older.sublist(
            i,
            i + StorageChannel.batch < older.length
                ? i + StorageChannel.batch
                : older.length,
          );
          await scheduler.request(() => backend.deleteMessages(part));
        }
        crashPoint('keys.repair.bad_deleted');
        if (still()) {
          _setUnverified(bytes, keep, [target]);
          _setIds(_unvCopies, [target]);
        }
        return;
      }
      final file = KeysFile.parse(bytes);
      _accept(
        AcceptedKeys(
          hash: hash,
          keyVersion: file.currentKeyVersion,
          flags: file.flags,
        ),
      );
      final sent = sql.local(_keysSentKey);
      if (still() &&
          sent is Uint8List &&
          crypto.constantTimeEquals(sent, hash)) {
        sql.setLocal(_keysSentKey, null);
      }
      crashPoint('keys.repair.accepted');
      final own = [
        for (final f in {...failed, ...present})
          if (f != target) f,
      ];
      for (final m in own) {
        await scheduler.request(() => backend.setPinned(m, pinned: false));
      }
      if (own.isNotEmpty) {
        await scheduler.request(() => backend.deleteMessages(own));
      }
      crashPoint('keys.repair.own_deleted');
      if (replaced is int) await _deleteOlderKeysCopies(replaced, hash);
      crashPoint('keys.repair.old_deleted');
      if (still()) _setUnverified(null, 0, const []);
    } on ChannelException {
      // Cut on the way: the record stays, the next due pass goes on.
    }
  }

  /// When [_dropOrphanCopy] last tried (seconds).
  static const _orphanTried = 'keys_orphan_tried_s';

  /// CRYPTO-4.4-a (crash bench, `keys.update.sent`/`pinned`,
  /// `keys.rotate.sent`): a change killed after its `keys.bin` copy was
  /// sent and before its `keys.update`/`keys.rotate` was queued (or
  /// refused then: the profile went read-only) left a copy announced by
  /// nothing. Left until the next change (which may never come), a new
  /// device logs in with it (CRYPTO-4.3-f; the pinned one first, then the
  /// history) and is told the keys were changed outside the app. It goes
  /// at the next pass ([_dropUnannouncedOwnCopy]: only the copy whose hash
  /// this device recorded before the send), not while a change of this
  /// device is still being decided, at most hourly (it reads the history).
  Future<void> _dropOrphanCopy() async {
    final sql = engine.sql;
    if (sql.local(_keysSentKey) is! Uint8List ||
        _keysChanging > 0 ||
        sql.local(_unvBytes) is Uint8List ||
        sql.local('rot_version') != null) {
      return;
    }
    if (engine.writesBlocked || guard.writesHeld) return;
    final tried = sql.local(_orphanTried);
    // A mark in the future (the clock set back) counts as expired.
    if (tried is int &&
        tried <= _nowSeconds &&
        _nowSeconds - tried < unverifiedRetrySeconds) {
      return;
    }
    sql.setLocal(_orphanTried, _nowSeconds);
    try {
      await _dropUnannouncedOwnCopy();
      sql.setLocal(_orphanTried, null);
    } on ChannelException {
      // The next due pass.
    }
  }

  /// Republications of a `keys.bin` copy that did not open (V12).
  static const _republishTries = 2;

  /// The hash of the `keys.bin` copy this device is sending in
  /// [_publishUpdate], until its fate is known.
  static const _keysSentKey = 'keys_sent_hash';

  /// Review of PR 64, minor 3: a change killed between sending its
  /// `keys.bin` copy and queueing `keys.update` (the pin in between) left a
  /// copy no `keys.update` names — with a password the user then forgot
  /// about («Защитить» again with another one). A device without MK would
  /// ask for that password from the history (CRYPTO-4.3-g). Before the next
  /// change such a copy of this device is unpinned and deleted: only one
  /// whose hash this device recorded (its bytes hold a fresh salt, so no
  /// other device's copy has that hash), and only while neither the
  /// journal nor the local queue announces it. Copies of other devices are
  /// never touched here (their `keys.update` may still come).
  Future<void> _dropUnannouncedOwnCopy() async {
    final h = engine.sql.local(_keysSentKey);
    if (h is! Uint8List) return;
    final crypto = host.crypto;
    final latest = engine.announcedKeysHash;
    final announced =
        (latest != null && crypto.constantTimeEquals(latest, h)) ||
        engine.pendingOps().any((o) => _announces(o, h));
    if (!announced) {
      final ids = <int>[];
      await for (final (msg, bytes) in _keysFiles(history: true)) {
        if (crypto.constantTimeEquals(keysFileHash(crypto, bytes), h)) {
          ids.add(msg);
        }
      }
      for (final m in ids) {
        await scheduler.request(() => backend.setPinned(m, pinned: false));
      }
      if (ids.isNotEmpty) {
        await scheduler.request(() => backend.deleteMessages(ids));
      }
    }
    engine.sql.setLocal(_keysSentKey, null);
  }

  static bool _announces(KnownOp o, Uint8List hash) =>
      (o.type == 'keys.update' || o.type == 'keys.rotate') &&
      bytesEqual(o.id('keys_hash'), hash);

  /// CRYPTO-4.4-a: the copy [replaced] (the file this change replaced),
  /// older copies, and later copies of that same file (republished by
  /// [_repairKeysCopy]: same hash; review of PR 68, В) are unpinned and
  /// deleted, but only while [hash] is still the one announced last, and
  /// never the copy announced. Other copies newer than [replaced] stay:
  /// they may belong to a change of another device whose `keys.update` is
  /// not applied yet (the integrity check removes those that stay
  /// unannounced).
  Future<void> _deleteOlderKeysCopies(int replaced, Uint8List hash) async {
    final crypto = host.crypto;
    final all = <(int, Uint8List)>[];
    Uint8List? replacedHash;
    await for (final (msg, bytes) in _keysFiles(history: true)) {
      final h = keysFileHash(crypto, bytes);
      if (msg == replaced) replacedHash = h;
      all.add((msg, h));
    }
    final latest = engine.announcedKeysHash;
    if (latest == null || !crypto.constantTimeEquals(latest, hash)) return;
    final ids = [
      for (final (msg, h) in all)
        if (!crypto.constantTimeEquals(h, latest) &&
            (msg <= replaced ||
                (replacedHash != null &&
                    crypto.constantTimeEquals(h, replacedHash))))
          msg,
    ];
    for (final m in ids) {
      await scheduler.request(() => backend.setPinned(m, pinned: false));
    }
    if (ids.isNotEmpty) {
      await scheduler.request(() => backend.deleteMessages(ids));
    }
  }

  /// CRYPTO-4.5-a: master-key rotation. The new `keys.bin` (new MK, new
  /// recovery key, [password] possibly new) is published unpinned, then
  /// `keys.rotate`. The new MK waits in the local (encrypted) database
  /// until the own `keys.rotate` is decided by its place in the channel,
  /// also across a restart ([_resolveRotation]). Won (CRYPTO-4.5-d): the
  /// MK joins the key ring, the file is pinned and read back, older copies
  /// are deleted; [reencrypt] follows. Lost: the own file is deleted, the
  /// MK is dropped and the user enters the winner's password ([unlock]).
  Future<RotationResult> rotate(
    Uint8List password, {
    KeysService? keysService,
  }) => _keysChange(() async {
    final (oldMsg, _, file) = await _readyForKeys();
    final crypto = host.crypto;
    final ks = keysService ?? KeysService(crypto);
    final v = engine.keyVersion;
    final change = ks.rotate(file, engine.keys, password);
    final mk = change.newMasterKey!;
    final bytes = change.keysFile.encode();
    final hash = keysFileHash(crypto, bytes);
    try {
      // Recorded before the send: a copy whose `keys.rotate` never went out
      // is dropped by a later pass ([_dropOrphanCopy]); an earlier one
      // still recorded goes first, as in [_publishUpdateOnce].
      await _dropUnannouncedOwnCopy();
      engine.sql.setLocal(_keysSentKey, hash);
      final sent = await scheduler.request(
        () => backend.sendDocumentMessage(keysFileName, bytes),
      );
      crashPoint('keys.rotate.sent');
      if (engine.readOnly) throw StateError('profile is read-only');
      // CRYPTO-10-b. One transaction: a record torn between these writes
      // (rot_version without rot_msg) would block every later key change,
      // and the MK must be kept whenever `keys.rotate` may go out.
      engine.transaction(() {
        engine.sql.setLocal('rot_mk', mk.extractBytes());
        engine.sql.setLocal('rot_version', v + 1);
        engine.sql.setLocal('rot_hash', hash);
        engine.sql.setLocal('rot_msg', sent.id);
        engine.enqueue([
          KnownOp('keys.rotate', {'new_version': v + 1, 'keys_hash': hash}),
        ], nowMs: host.nowMs());
      });
      _scheduleFlush();
      crashPoint('keys.rotate.recorded');
    } on Object {
      change.recoveryKey.dispose();
      rethrow;
    } finally {
      mk.dispose();
    }
    try {
      await flush();
      crashPoint('keys.rotate.flushed');
      await _resolveRotation();
    } on Exception {
      // Decided by a later sync; the recovery key is shown now (review: it
      // is never lost once `keys.rotate` is queued).
    }
    if (engine.sql.local('rot_version') != null) {
      // Not decided yet (not sent, or sent and not read back): decided by
      // a later sync; the recovery key is valid if it wins.
      return RotationResult.pending(change.recoveryKey);
    }
    final accepted = engine.acceptedKeys;
    final won =
        engine.keys.hasVersion(v + 1) &&
        accepted != null &&
        crypto.constantTimeEquals(accepted.hash, hash);
    if (!won) {
      change.recoveryKey.dispose();
      return const RotationResult.lost();
    }
    var verified = false;
    try {
      final msg = (await _findKeysFile(hash))?.$1;
      if (msg != null) {
        final down = await scheduler.request(
          () => backend.downloadDocument(msg),
        );
        verified = ks.verifyPublished(down, bytes, password);
        crashPoint('keys.rotate.read_back');
        if (verified) await _deleteOlderKeysCopies(oldMsg, hash);
      }
    } on ChannelException {
      // Won: the key is the one in force. Not read back (or the old copies
      // not deleted) now: they stay until a later check (CRYPTO-4.4-a).
    }
    return RotationResult.won(change.recoveryKey, verified: verified);
  });

  /// Decides this device's pending `keys.rotate` by the channel
  /// (CRYPTO-4.5-d): won when the journal moved to its version with its
  /// hash; lost when another rotation won or the own operation was applied
  /// without effect. Returns whether it decided.
  Future<bool> _resolveRotation() async {
    final v = engine.sql.local('rot_version');
    final hash = engine.sql.local('rot_hash');
    final msg = engine.sql.local('rot_msg');
    final mkBytes = engine.sql.local('rot_mk');
    if (v is! int ||
        hash is! Uint8List ||
        msg is! int ||
        mkBytes is! Uint8List) {
      return false;
    }
    final crypto = host.crypto;
    final kv = engine.keyVersion;
    final announced = engine.announcedKeysHash;
    final ownPending = engine.pendingOps().any(
      (o) => o.type == 'keys.rotate' && bytesEqual(o.id('keys_hash'), hash),
    );
    final won =
        kv == v &&
        announced != null &&
        crypto.constantTimeEquals(announced, hash);
    if (!won && kv < v && ownPending) return false;
    // CRYPTO-10-b: the record goes in one transaction, as it came; a kill
    // between the deletes would leave rot_version without rot_mk, never
    // decided, and every later key change refused.
    void forget() => engine.transaction(() {
      for (final k in const ['rot_mk', 'rot_version', 'rot_hash', 'rot_msg']) {
        engine.sql.setLocal(k, null);
      }
      // Decided: its copy is pinned (won) or deleted (lost).
      final sent = engine.sql.local(_keysSentKey);
      if (sent is Uint8List && crypto.constantTimeEquals(sent, hash)) {
        engine.sql.setLocal(_keysSentKey, null);
      }
    });

    if (won) {
      // Said once per change, not on every pass while the pin waits
      // (review): a ring loaded without v (a restart) changes again.
      final changed =
          !engine.keys.hasVersion(v) || engine.keys.currentVersion != v;
      if (!engine.keys.hasVersion(v)) {
        engine.keys.addMaster(v, crypto.secureCopy(mkBytes));
      }
      engine.keys.switchCurrent(v);
      // A rotation needs a password: its file has no flags (CRYPTO-4.3-g).
      _accept(AcceptedKeys(hash: hash, keyVersion: v));
      engine.sql.setLocal(_rotWon, v);
      _passwordAsked = false;
      if (changed) host._emit(KeysChanged(id));
      crashPoint('keys.rotate.switched');
      // SYNC-13-c: the pin is a write; the rotation stays remembered until
      // it is done (pinning again is harmless).
      if (!guard.mayWrite) return true;
      await scheduler.request(() => backend.setPinned(msg, pinned: true));
      crashPoint('keys.rotate.pinned');
      forget();
    } else {
      if (!guard.mayWrite) return false;
      await scheduler.request(() => backend.deleteMessages([msg]));
      crashPoint('keys.rotate_lost.deleted');
      forget();
      _askPassword();
    }
    return true;
  }

  /// CRYPTO-4.5-c: re-encrypts objects with the old key (resumable) and
  /// re-seals captions of own parts uploaded with the old key after the
  /// rotation (CRYPTO-4.5-f); sends the operations. Returns the number of
  /// objects done.
  Future<int> reencrypt({int limit = 1 << 30}) => _task(() async {
    await sync();
    if (engine.writesBlocked) return 0;
    final r = _reencryptor();
    final n = await r.run(limit: limit);
    await r.resealCaptions();
    await flush();
    return n;
  });

  Reencryptor _reencryptor() => Reencryptor(
    engine: engine,
    channel: _Paced(backend, scheduler),
    containers: repacker,
  );

  /// What the rotation looks like now (CRYPTO-4.5-c item 6).
  RotationStatus rotationStatus() => _reencryptor().status();

  static const _rotWon = 'rot_won';

  /// The key version of the last rotation this device won (CRYPTO-4.5-d),
  /// or null. A rotation killed before its `keys.rotate` went out, or lost
  /// (another rotation to the same version won), never sets it: the app
  /// shows the new recovery key of a rotation as unsaved only while it is
  /// being decided or once it won (review A of PR 99, minor 2).
  int? get wonRotation => engine.sql.local(_rotWon) as int?;

  /// SYNC-7.5-a: this device was retired; it sends nothing.
  bool get retired => engine.retired;

  /// SYNC-7.5-a: prepares a reconnect of a retired device as a new device.
  /// The storage password (or the recovery key; exactly one) must open the
  /// current `keys.bin` of the channel: the master key kept on the device
  /// is not enough, and after a rotation the old password does not open it
  /// ([WrongPasswordException], [WrongRecoveryKeyException]). Own
  /// operations not confirmed yet are kept for the new device id, after
  /// its `device.register`; decisions of the old device are dropped.
  Future<Reconnect> prepareReconnect({
    Uint8List? password,
    RecoveryKey? recoveryKey,
    KeysService? keysService,
  }) => _task(() async {
    if (!engine.retired) throw StateError('the device is not retired');
    final opened = await openStorage(
      crypto: host.crypto,
      channel: backend,
      password: password,
      recoveryKey: recoveryKey,
      keysService: keysService,
    );
    if (!bytesEqual(opened.storageId, config.storageId)) {
      opened.keys.dispose();
      throw StateError('the channel holds another storage');
    }
    final deviceId = host.crypto.randomBytes(16);
    final kept = engine.prepareReconnect(
      KnownOp('device.register', {
        'device_id': deviceId,
        'name': config.deviceName,
        'platform': config.platform,
        'app_version': config.appVersion,
        'rules_max': maxRulesVersion,
      }),
    );
    return Reconnect(deviceId, opened, kept);
  });

  /// SYNC-5.5-r (review C3): after the channel is read, the newest record
  /// seen before and after reading and the last own record must still be
  /// there; a rollback between two syncs is caught even when new messages
  /// came after it.
  Future<void> _checkRollback(List<int> before) async {
    if (engine.rollbackDetected) return;
    final ids = engine.rollbackProbe(also: before);
    if (ids.isEmpty) return;
    final got = await scheduler.request(() => backend.getMessages(ids));
    if (got.any((e) => e == null)) {
      engine.markRollback();
      host._emit(RollbackSuspected(id));
    }
  }

  /// Whether a rollback of the channel is waiting for the user's decision
  /// (SYNC-5.5-r).
  bool get rollbackSuspected => engine.rollbackDetected;

  /// The user's decision on a rollback: with [republish], a new snapshot
  /// of the local state goes out first (what vanished is in it); otherwise
  /// the rollback is accepted as it is. Local data is never rolled back.
  /// SYNC-4.4-b: the message whose journal block is unavailable (apply
  /// stopped on it; it is retried at each sync), if any.
  int? get unavailableRecord => engine.unavailableBlockMsg;

  /// SYNC-4.4-b, «Пропустить недоступную запись»: an explicit user action;
  /// the next checkpoint shows whether the state diverged.
  Future<void> skipUnavailableRecord() async {
    engine.skipUnavailableBlock();
    await sync();
  }

  Future<void> resolveRollback({required bool republish}) => _task(() async {
    if (republish) await snapshots.publish();
    engine.resolveRollback();
  });

  /// SYNC-6.6-a/c: after a `state_hash` mismatch the state is rebuilt like
  /// a joining device (6.4): the best snapshot not rejected yet, then the
  /// journal after it; each candidate that disagrees is rejected and the
  /// next one tried. From message 0 only while the start of history is
  /// unknown (after «Сжать историю» the journal before S is gone). Returns
  /// the final stop, if any.
  Future<Stopped?> _rebuild() async {
    for (var attempt = 0; attempt < 1000 && !_closed; attempt++) {
      snapshots.rejectLoaded(); // marks the loaded one bad, drops the state
      SnapshotCandidate? c;
      try {
        c = await snapshots.loadBest();
      } on MnemosCryptoException {
        c = null;
      }
      if (c == null) {
        if (engine.historyStartKnown) {
          return engine.stopReadOnly('state_hash mismatch: no snapshot left');
        }
        // The whole journal is still there: rebuild from the start once; a
        // second mismatch of the same checkpoint makes it read-only.
        return _pull();
      }
      final again = await _pull();
      if (again == null || again.reason != StopReason.hashMismatch) {
        return again;
      }
    }
    return null;
  }

  /// In the move's transaction: files with a local source are queued for
  /// upload into the new channel, the rest is kept for [ChannelMoved].
  void _queueMovedFiles(RelocationReport report) {
    final notMoved = [...report.notMoved];
    for (final f in report.files) {
      final asset = f.assetKey;
      if (asset == null) continue;
      if (config.sources(asset) == null) {
        notMoved.add(f); // the local file is gone
        continue;
      }
      transfers.enqueueUpload(
        assetKey: asset,
        name: f.name ?? '',
        parentId: f.parentId,
        nodeId: f.isVersion ? null : f.nodeId,
        replaceNodeId: f.isVersion ? f.nodeId : null,
        baseObjectId: f.baseObjectId,
        mtimeMs: f.modifiedAt,
        then: f.after,
      );
    }
    engine.sql.setLocal('moved_report', {
      'epoch': report.epoch,
      'files': [for (final f in notMoved) f.encode()],
    });
  }

  /// SYNC-12.6-a/e: the first channel is remembered; another one is a new
  /// home only with a newer epoch. Returns whether sync may go on.
  Future<bool> _bindChannel() async {
    final ref = config.channelRef;
    if (ref != null) {
      final stored = engine.channelRef;
      if (stored == null) {
        engine.channelRef = ref;
      } else if (stored != ref) {
        final RelocationReport report;
        try {
          report = await relocate(
            engine: engine,
            channel: _Paced(backend, scheduler),
            sqlite: config.sqlite,
            channelRef: ref,
            nowSeconds: _nowSeconds,
            inTransaction: _queueMovedFiles,
          );
        } on NoNewerEpoch {
          // Not a newer home of this storage (an old channel, or another
          // one): nothing is read into this profile or written there.
          _outdated = true;
          host._emit(ChannelOutdated(id, engine.knownEpoch));
          return false;
        }
        _resetSends = false;
        log?.info('channel moved', {'epoch': report.epoch});
      }
    }
    // The list of a move is kept until it is shown (a crash right after
    // the move loses nothing).
    final moved = engine.sql.local('moved_report') as Map?;
    if (moved != null) {
      host._emit(
        ChannelMoved(id, moved['epoch']! as int, [
          for (final f in moved['files']! as List)
            NotMovedFile.decode(f as Map),
        ]),
      );
      engine.sql.setLocal('moved_report', null);
    }
    _outdated = engine.behindEpoch;
    if (_outdated) {
      host._emit(ChannelOutdated(id, engine.knownEpoch));
      return false;
    }
    return true;
  }

  /// The channel of this profile is not the storage's current one
  /// (SYNC-12.6-a): set by the last binding check.
  bool _outdated = false;

  void _stopped(Stopped s) {
    log?.warning('apply stopped', {'reason': s.reason});
    host._emit(SyncStopped(id, s.reason, s.detail));
  }

  /// Ingests every new message; returns the stop, if apply stopped.
  Future<Stopped?> _pull() async {
    while (!_closed) {
      final client = guard.client;
      final page = await scheduler.request(
        () => backend.history(afterId: engine.appliedUpto),
      );
      if (page.isEmpty) {
        if (guard.readToEnd(client)) return null;
        continue;
      }
      for (final e in page) {
        final r = await engine.ingest(ChannelMessage.of(e));
        if (r is Stopped) return r;
      }
    }
    return null;
  }

  /// Sends at most one record. Returns whether one was sent.
  /// SYNC-13-c: nothing is prepared while the account holds writes and no
  /// probe is due; a refused record stays queued with its seq (SYNC-4.1-d)
  /// and is not repeated now.
  Future<bool> _pushOne() async {
    if (!guard.mayWrite) return false;
    try {
      return await _pushOneNow();
    } on AccountProblem {
      return false;
    } on ChannelUnfit {
      return false; // SYNC-13-b
    }
  }

  Future<bool> _pushOneNow() async {
    var out = engine.nextOutgoing(caughtUp: true, nowMs: host.nowMs());
    if (out == null) return false;
    final block = out.blockPlaintext;
    if (block != null) {
      final up = await uploadObject(
        crypto: host.crypto,
        keys: engine.keys,
        channel: _Paced(backend, scheduler),
        type: ObjectType.journalBlock,
        data: block,
        mime: 'application/octet-stream',
        mtimeMs: 0,
      );
      engine.attachBlock(
        out.seq,
        JournalBlockRef(
          objectId: up.objectId,
          fk: up.fk,
          partMsgIds: [for (final p in up.parts) p.msgId],
          partHashes: [for (final p in up.parts) p.partHash],
          size: block.length,
        ),
      );
      // Our own block documents are not news: still caught up.
      out = engine.nextOutgoing(caughtUp: true, nowMs: host.nowMs());
      if (out == null) return false;
    }
    final text = out.text!;
    try {
      final sent = await scheduler.request(() => backend.sendText(text));
      engine.onSendSucceeded(out.seq, sent.id);
      // SYNC-5.7-c: the server date of our confirmed send is fresh.
      maintenance.noteFreshMessage(date: sent.date, nowSeconds: _nowSeconds);
      return true;
    } on ChannelException {
      // SYNC-4.1-d: the send failed for good (the TDLib backend reports
      // only final failures; its own retries happen inside TDLib): the
      // same seq goes again on the next sync. A duplicate, if the message
      // did arrive, is skipped (5.5).
      engine.onSendFailed(out.seq);
      rethrow;
    }
  }

  // ============================================================= commands

  /// Queues operations and sends them after [ProfileConfig.batchDelay]
  /// (one record for a burst of commands, 4.1).
  void _queue(List<KnownOp> ops) {
    if (engine.readOnly) throw StateError('profile is read-only');
    engine.enqueue(ops, nowMs: host.nowMs());
    _scheduleFlush();
  }

  void _scheduleFlush() {
    if (config.batchDelay == Duration.zero) {
      _spawn('flush', sync);
      return;
    }
    // A one-shot timer inside an active command, not a background wake-up.
    _flushTimer ??= Timer(config.batchDelay, () {
      _flushTimer = null;
      _spawn('flush', sync);
    });
  }

  /// Sends queued operations now and waits until they are confirmed.
  /// SYNC-13-c: throws [AccountProblem] when the account holds them (they
  /// stay queued and go out after the restriction is lifted).
  Future<void> flush() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    await sync();
    if (guard.writesHeld && engine.pendingOps().isNotEmpty) {
      throw guard.heldError();
    }
  }

  Uint8List _newId() => newUuidV7(host.crypto, host.nowMs());

  /// Creates the folders of [path] that are missing; returns the last one
  /// (null for the root).
  Uint8List? mkdirs(String path) {
    Uint8List? parent;
    for (final name in _split(path)) {
      final existing = _child(parent, name);
      if (existing != null) {
        if (!existing.isFolder) throw StateError('not a folder');
        parent = existing.nodeId;
        continue;
      }
      final id = _newId();
      _queue([
        KnownOp('node.create', {
          'node_id': id,
          'parent_id': parent,
          'kind': 1,
          'name': sanitizeName(name, isFile: false),
          'modified_at': host.nowMs(),
        }),
      ]);
      parent = id;
    }
    return parent;
  }

  /// SYNC-4.5-f: a new queue batch for [putFile]: the files of one user
  /// action (a folder, several selected files) or one backup run; their
  /// small files may share a container.
  int newUploadBatch() => transfers.newBatch();

  /// Queues an upload of local file [assetKey] to [path] (folders are
  /// created). Returns the queue id; [runTransfers] or the scheduler runs it.
  /// [batch]: from [newUploadBatch] (SYNC-4.5-f); without it the file is
  /// uploaded on its own.
  int putFile(
    String assetKey,
    String path, {
    int mtimeMs = 0,
    String mime = 'application/octet-stream',
    TransferPriority priority = TransferPriority.interactive,
    int? batch,
  }) {
    final parts = _split(path);
    if (parts.isEmpty) throw ArgumentError('empty path');
    final parent = mkdirs(parts.sublist(0, parts.length - 1).join('/'));
    final name = sanitizeName(parts.last, isFile: true);
    final existing = _child(parent, name);
    log?.info('upload queued', {'name': Redact.name(name)});
    if (existing != null && !existing.isFolder) {
      return transfers.enqueueUpload(
        assetKey: assetKey,
        name: name,
        replaceNodeId: existing.nodeId,
        baseObjectId: existing.objectId,
        mtimeMs: mtimeMs,
        mime: mime,
        path: parts.join('/'),
        priority: priority,
        batch: batch,
      );
    }
    return transfers.enqueueUpload(
      assetKey: assetKey,
      name: name,
      parentId: parent,
      mtimeMs: mtimeMs,
      mime: mime,
      path: parts.join('/'),
      priority: priority,
      batch: batch,
    );
  }

  /// Runs queued transfers, then sends the resulting operations.
  /// SYNC-13-c: while the account holds writes, only downloads run; when a
  /// probe is due, one upload goes first as the probe and the rest follow
  /// only if it passed. Uploads that were refused stay queued.
  Future<int> runTransfers() async {
    // CRYPTO-4.3-f: parts are not uploaded while the keys are not accepted.
    if (engine.keysHeld) return 0;
    if (guard.status.dead) return 0;
    _activeTasks++;
    try {
      var n = 0;
      if (guard.status.restricted && guard.probeDue && !guard.channelHeld) {
        if (await transfers.runProbeUpload()) n++;
      }
      n += await transfers.runAll(uploads: guard.mayWrite);
      try {
        await flush();
      } on AccountProblem {
        // Held records wait for the next probe (SYNC-13-c).
      } on ChannelUnfit {
        // ...or for the channel to be fixed (SYNC-13-b).
      }
      return n;
    } finally {
      _activeTasks--;
    }
  }

  /// Queues a download of the file at [path] to the host's [destKey].
  int download(String path, String destKey) {
    final n = stat(path);
    if (n == null || n.isFolder) throw ArgumentError('no such file');
    return transfers.enqueueDownload(nodeId: n.nodeId, destKey: destKey);
  }

  void rename(String path, String newName) {
    final n = _require(path);
    _queue([
      KnownOp('node.rename', {
        'node_id': n.nodeId,
        'name': sanitizeName(newName, isFile: !n.isFolder),
      }),
    ]);
  }

  void move(String path, String toFolder) {
    final n = _require(path);
    _queue([
      KnownOp('node.move', {
        'node_id': n.nodeId,
        'parent_id': mkdirs(toFolder),
      }),
    ]);
  }

  void trash(String path) => _queue([
    KnownOp('node.trash', {'node_id': _require(path).nodeId}),
  ]);

  void purge(String path) => _queue([
    KnownOp('node.purge', {'node_id': _require(path, trashed: true).nodeId}),
  ]);

  NodeInfo _require(String path, {bool trashed = false}) {
    final n = stat(path, includeTrashed: trashed);
    if (n == null) throw ArgumentError('no such node');
    return n;
  }

  // ============================================================= settings

  /// Synchronised settings of [scope] (`app` or `profile`) as applied plus
  /// own pending changes, with CBOR-decoded values (`INDEX_SYNC_SPEC.md` 8,
  /// SYNC-8-a). Values are returned as stored; the interface validates them.
  Map<String, Object?> settings(String scope) {
    if (!SyncedSettings.scopes.contains(scope)) {
      throw ArgumentError.value(scope, 'scope');
    }
    // Own unsent `setting.set` on top, so a change is not reverted while it
    // waits for the channel (optimistic view, section 5.1).
    return engine.optimistic(
      (sql) => {
        for (final r in sql.select(
          'SELECT key, value FROM synced_settings WHERE scope = ?',
          [scope],
        ))
          r['key'] as String: cborDecode(r['value'] as Uint8List),
      },
      nowSeconds: _nowSeconds,
    );
  }

  /// Sends `setting.set` with the next record; a null [value] removes the
  /// setting (default again). Seen after it is applied, like any operation.
  void setSetting(String scope, String key, Object? value) {
    if (!SyncedSettings.scopes.contains(scope)) {
      throw ArgumentError.value(scope, 'scope');
    }
    _queue([maintenance.settings.setOp(scope, key, value)]);
  }

  // ============================================================== queries

  static List<String> _split(String path) => [
    for (final p in path.replaceAll('\\', '/').split('/'))
      if (p.isNotEmpty && p != '.') p,
  ];

  /// Children of folder [parent] (null = root), with own pending
  /// operations on top (optimistic view).
  List<NodeInfo> children(Uint8List? parent, {bool includeTrashed = false}) =>
      engine.optimistic(
        (sql) => [
          for (final r in sql.select(
            'SELECT n.node_id, n.name, n.kind, n.object_id, n.trashed_at, '
            'o.size FROM nodes n LEFT JOIN objects o '
            'ON o.object_id = n.object_id WHERE n.purged = 0 AND '
            '${parent == null ? 'n.parent_id IS NULL' : 'n.parent_id = ?'} '
            'ORDER BY n.name_key, n.node_id',
            [?parent],
          ))
            if (includeTrashed || r['trashed_at'] == null)
              NodeInfo(
                nodeId: r['node_id']! as Uint8List,
                name: r['name']! as String,
                isFolder: r['kind'] == 1,
                size: r['size'] as int?,
                objectId: r['object_id'] as Uint8List?,
                trashed: r['trashed_at'] != null,
              ),
        ],
        nowSeconds: _nowSeconds,
      );

  NodeInfo? _child(Uint8List? parent, String name, {bool trashed = false}) {
    final key = nameKey(name);
    for (final c in children(parent, includeTrashed: trashed)) {
      if (nameKey(c.name) == key) return c;
    }
    return null;
  }

  /// The node at [path], or null.
  NodeInfo? stat(String path, {bool includeTrashed = false}) {
    final parts = _split(path);
    if (parts.isEmpty) return null;
    Uint8List? parent;
    NodeInfo? n;
    for (final name in parts) {
      n = _child(parent, name, trashed: includeTrashed);
      if (n == null) return null;
      parent = n.nodeId;
    }
    return n;
  }

  /// Contents of the folder at [path] ('' or '/' = root).
  List<NodeInfo> list(String path) {
    if (_split(path).isEmpty) return children(null);
    final n = stat(path);
    if (n == null || !n.isFolder) throw ArgumentError('no such folder');
    return children(n.nodeId);
  }

  // ========================================================== maintenance

  /// Maintenance window (INVARIANTS.md #33): the app calls this only in
  /// the window or on a user action. Automatic operations, deletions after
  /// own `object.gc`, snapshot by 6.2, retention, re-upload of lost files.
  Future<List<String>> runMaintenance({required bool unmeteredOrPc}) async {
    _activeTasks++;
    try {
      await sync();
      // SYNC-12.6-a: nothing is deleted or written in an older epoch.
      // SYNC-13-c: nor while the account is restricted.
      if (_outdated ||
          engine.behindEpoch ||
          engine.writesBlocked ||
          guard.writesHeld ||
          !_readToEnd) {
        return const [];
      }
      repacker.beginWindow();
      // SYNC-10-e, «Последняя копия»: before anything is collected.
      if (await repacker.rescue(_nowSeconds) > 0) await flush();
      final ops = await maintenance.run(_nowSeconds);
      await flush();
      // SYNC-4.3-g: what this device uploaded under the old key past a
      // rotation; no other device knows that it is old.
      if (await _reencryptor().runHidden() > 0) await flush();
      // SYNC-4.1-e, item 4: captions and, below, snapshots of this device
      // that readers reject after a rotation.
      await _reencryptor().resealCaptions();
      // SYNC-7.3-d: containers are repacked only here, in the maintenance
      // window, and before «Сжать историю» (SYNC-7.4-d).
      if (await repacker.run(_nowSeconds) > 0) await flush();
      await maintenance.runDeletions();
      final schedule = _schedule;
      if (_due('last_fsck_s', schedule.integrityEveryDays)) {
        await fsck();
        engine.sql.setLocal('last_fsck_s', _nowSeconds);
      }
      // «Сжать историю» (7.4): step 5 whenever every device caught up;
      // a new compaction once a year (setting), never on the first run.
      if (await compaction.finish() > 0) await flush();
      if (_due(
        'compact_from_s',
        schedule.compactEveryDays,
        firstRunDue: false,
      )) {
        compaction.beginWindow();
        if (await _withoutLive(compaction.start)) {
          engine.sql.setLocal('compact_from_s', _nowSeconds);
        }
        await flush();
      }
      if (unmeteredOrPc && await snapshots.rebuildAfterRotation()) {
        await flush();
      }
      if (snapshots.shouldCreate(
        unmeteredOrPc: unmeteredOrPc,
        dueForSeconds: 0,
      )) {
        await snapshotNow();
      }
      transfers.requeueLost();
      return [for (final o in ops) o.type];
    } finally {
      _activeTasks--;
    }
  }

  /// Whether a task last run at local [key] is due after [days] (0 = off).
  bool _due(String key, int days, {bool firstRunDue = true}) {
    if (days <= 0) return false;
    final last = engine.sql.local(key) as int?;
    if (last == null) {
      if (firstRunDue) return true;
      engine.sql.setLocal(key, _nowSeconds);
      return false;
    }
    return _nowSeconds - last >= days * 24 * 3600;
  }

  // ======================================================== lost device

  /// «Потеряно или украдено» (INDEX_SYNC_SPEC.md 7.5): sends
  /// `device.retire` for [deviceId] and returns the Telegram sessions
  /// that may be that device (other Mnemos sessions of the account) for
  /// the user to end with [terminateSession], and the advice to rotate
  /// the main key (`CRYPTO_SPEC.md` 4.5). The interface is stages 3–4.
  Future<LostDeviceReport> reportLostDevice(Uint8List deviceId) =>
      _task(() async {
        if (bytesEqual(deviceId, config.deviceId)) {
          throw ArgumentError('this device cannot retire itself');
        }
        _queue([maintenance.retireOp(deviceId)]);
        var retirePending = false;
        try {
          await flush();
        } on AccountRestricted {
          retirePending = true; // SYNC-13-c: sessions may still be ended
        }
        log?.info(
          retirePending ? 'device retire held' : 'device retired',
          const {},
        );
        final b = config.backend;
        final sessions = b is AccountSessions
            ? [
                for (final s in await scheduler.request(
                  (b as AccountSessions).activeSessions,
                ))
                  if (!s.isCurrent &&
                      s.applicationName.toLowerCase().contains('mnemos'))
                    s,
              ]
            : const <AccountSession>[];
        return LostDeviceReport(
          sessions: sessions,
          rotateMainKey: true,
          retirePending: retirePending,
        );
      });

  /// Ends a Telegram session chosen by the user (7.5, step 1).
  Future<void> terminateSession(int sessionId) => _task(() async {
    final b = config.backend;
    if (b is! AccountSessions) {
      throw StateError('this backend has no account sessions');
    }
    await scheduler.request(
      () => (b as AccountSessions).terminateSession(sessionId),
    );
  });

  /// SYNC-12.6-f: before the user confirms a move to [newBackend] (a
  /// channel of a newer epoch): the files that would stay behind — no
  /// local file to upload again. Nothing is written. Throws
  /// [NoNewerEpoch] when [newBackend] is not a newer home of the storage.
  Future<List<NotMovedFile>> previewChannelMove(ChannelBackend newBackend) =>
      _task(() async {
        final report = await previewRelocation(
          engine: engine,
          channel: _Paced(newBackend, scheduler),
          sqlite: config.sqlite,
          nowSeconds: _nowSeconds,
        );
        return [
          for (final f in report.files)
            if (f.assetKey == null || config.sources(f.assetKey!) == null) f,
        ];
      });

  // ============================================================= mirrors

  /// Enables, changes or disables a mirror led by this device (12.1):
  /// sends `mirror.set`. A new mirror gets a random id.
  Future<Uint8List> setMirror({
    Uint8List? mirrorId,
    required int kind,
    required bool enabled,
    MirrorFilter filter = MirrorFilter.all,
    Uint8List? target,
  }) async {
    final mid = mirrorId ?? host.crypto.randomBytes(16);
    _queue([
      MirrorCopier.setOp(
        mirrorId: mid,
        kind: kind,
        enabled: enabled,
        filter: filter,
        target: target,
      ),
    ]);
    await flush();
    return mid;
  }

  /// Copies the channel into the mirror [mirrorId] (in the maintenance
  /// window or on a user action, INVARIANTS.md #32, #33) and sends
  /// `mirror.seen` when due ([forceSeen]: the user asked). Only the
  /// leading device of an enabled mirror copies.
  Future<MirrorRun> runMirror(
    Uint8List mirrorId,
    MirrorStore store, {
    bool forceSeen = false,
    int maxBlocks = 1 << 30,
  }) async {
    _activeTasks++;
    try {
      await sync();
      final m = engine.sql.one(
        'SELECT owner_device, enabled FROM mirrors WHERE mirror_id = ?',
        [mirrorId],
      );
      if (m == null ||
          m['enabled'] != 1 ||
          !bytesEqual(m['owner_device']! as Uint8List, config.deviceId)) {
        throw StateError('this device does not lead an enabled mirror');
      }
      if (_outdated || engine.behindEpoch) {
        throw StateError('the channel is outdated');
      }
      if (engine.writesBlocked) {
        throw StateError('the profile cannot write now');
      }
      // SYNC-13-c: copies into a mirror channel are posts of this account;
      // a disk mirror only reads the channel and goes on.
      if (store is ChannelMirrorStore && guard.status != AccountStatus.ok) {
        throw guard.heldError();
      }
      final copier = MirrorCopier(
        engine: engine,
        source: _Paced(backend, scheduler),
        store: store,
        mirrorId: mirrorId,
      );
      final MirrorRun run;
      try {
        run = await copier.run(maxBlocks: maxBlocks);
      } on AccountProblem catch (e) {
        guard.observe(e); // a write into the mirror channel was refused
        rethrow;
      }
      // SYNC-12.1-c: `mirror.seen` says the mirror holds the channel up to
      // there and nothing more; sent only when every removal it allows is
      // done (a rotation completes on it).
      if (!run.caughtUp || run.removeFailed > 0) return run;
      final seen = copier.seenOp(
        nowSeconds: _nowSeconds,
        force: forceSeen || (run.caughtUp && _rotationWaits()),
      );
      if (seen != null) {
        _queue([seen]);
        try {
          await flush();
        } on AccountRestricted {
          // SYNC-13-c: `mirror.seen` waits with the other held records.
        }
      }
      return run;
    } finally {
      _activeTasks--;
    }
  }

  bool _rotationWaits() {
    final status = Reencryptor(
      engine: engine,
      channel: _Paced(backend, scheduler),
    ).status();
    return status.mirrorsWaiting.isNotEmpty;
  }

  /// Builds, uploads and pins a snapshot now (SYNC-6.1-a); queues its
  /// checkpoint and sends it.
  Future<void> snapshotNow() => _task(() async {
    await sync();
    if (engine.writesBlocked) throw StateError('the profile cannot write now');
    if (guard.writesHeld) throw guard.heldError(); // SYNC-13-b, 13-c
    await snapshots.publish();
    await flush();
  });

  /// Integrity check (section 10).
  Future<IntegrityReport> fsck() => _task(() async {
    await sync();
    final r =
        await IntegrityChecker(
          engine: engine,
          channel: _Paced(backend, scheduler),
          readToEnd: _readToEnd,
        ).scan(
          nowSeconds: _nowSeconds,
          channelTopMsgId: await scheduler.request(backend.topMessageId),
        );
    return r;
  });

  Future<void> _close(Duration keysWait) async {
    // Stage 3 review, Б3: a running key change ends first, with the
    // profile still working (its syncs decide a rotation); only then does
    // the closing stop the rest. The wait is bounded by [keysWait] (review
    // of PR 102, finding 1): offline the change never ends, and the lock
    // must still wipe the keys.
    _closing = true;
    final waited = Stopwatch()..start();
    var cut = false;
    while (_keysDone != null) {
      final left = keysWait - waited.elapsed;
      if (left <= Duration.zero) {
        cut = true;
        break;
      }
      try {
        await _keysDone!.future.timeout(left);
      } on TimeoutException {
        cut = true;
        break;
      }
    }
    _closed = true;
    _wakeIdle();
    _flushTimer?.cancel();
    // A running sync ends within the same bound (review of PR 102, the
    // ordinary sync): offline its push never ends either, and the lock and
    // the wipe must still wipe the keys. A cut change may hang in a sync on
    // the same send: not waited for. A sync cut here fails later on the
    // closed backend or the disposed database and keys; its error is caught
    // like any (it never completes `_syncing` with an error).
    final syncing = _syncing;
    if (!cut && syncing != null) {
      final left = keysWait - waited.elapsed;
      if (left > Duration.zero) {
        try {
          await syncing.timeout(left);
        } on TimeoutException {
          // Closing anyway.
        }
      }
    }
    await _live?.cancel();
    // The profile owns its backend (INVARIANTS.md #31: closing the profile
    // closes the TDLib client).
    try {
      await backend.close();
    } finally {
      _dbGone = true;
      engine.dispose();
      config.keys.dispose();
    }
  }
}

/// Loads a journal block (type-4 object): parts checked against their
/// `part_hash`, decrypted with `fk` (SYNC-4.4-a).
Future<Uint8List> _loadBlock(
  CryptoPrimitives crypto,
  StorageChannel backend,
  JournalBlockRef ref,
) => downloadObjectWithRawKey(
  crypto: crypto,
  channel: backend,
  fk: ref.fk,
  objectId: ref.objectId,
  type: ObjectType.journalBlock,
  size: ref.size,
  msgIds: ref.partMsgIds,
  partHashes: ref.partHashes,
);

/// A [StorageChannel] whose requests go through the scheduler (flood
/// pauses, retries) — for the 2c services that talk to the channel.
final class _Paced implements StorageChannel {
  _Paced(this.b, this.s);
  final ChannelBackend b;
  final TransferScheduler s;

  @override
  Future<int> sendDocument(String n, Uint8List bytes, {String? caption}) =>
      s.request(() => b.sendDocument(n, bytes, caption: caption));
  @override
  Future<Uint8List> downloadDocument(int id) =>
      s.request(() => b.downloadDocument(id));
  @override
  Future<void> forgetLocalCopy(int id) =>
      s.request(() => b.forgetLocalCopy(id));
  @override
  Future<void> editCaption(int id, String c) =>
      s.request(() => b.editCaption(id, c));
  @override
  Future<void> setPinned(int id, {required bool pinned}) =>
      s.request(() => b.setPinned(id, pinned: pinned));
  @override
  Future<List<int>> pinnedMessages() => s.request(b.pinnedMessages);
  @override
  Future<List<ChannelEntry?>> getMessages(List<int> ids) =>
      s.request(() => b.getMessages(ids));
  @override
  Future<List<ChannelEntry>> history({
    int afterId = 0,
    int limit = StorageChannel.batch,
  }) => s.request(() => b.history(afterId: afterId, limit: limit));
  @override
  Future<void> deleteMessages(List<int> ids) =>
      s.request(() => b.deleteMessages(ids));
}

/// Outcome of [Profile.changePassword] and [Profile.newRecoveryKey].
enum KeysUpdateResult {
  /// Applied, read back and older copies deleted (CRYPTO-4.4-a).
  done,

  /// Another device's `keys.update` came later and wins (CRYPTO-4.3-f).
  superseded,

  /// The file read back from the channel did not open, even published
  /// again: old copies stay and the user sees an error (CRYPTO-4.4-a).
  /// `keys.update` is applied, so the new password or recovery key IS in
  /// force: it is shown and kept, never dropped (stage 3 review, V12).
  verifyFailed,

  /// `keys.update` is queued but not sent yet (offline); old copies stay.
  pending,
}

/// Outcome of [Profile.rotate].
final class RotationResult {
  const RotationResult.won(this.recoveryKey, {required this.verified})
    : won = true,
      pending = false;
  const RotationResult.lost()
    : won = false,
      pending = false,
      recoveryKey = null,
      verified = false;

  /// Not decided yet: a later sync decides ([Profile.rotationPending]); the
  /// recovery key is valid if it wins.
  const RotationResult.pending(this.recoveryKey)
    : won = false,
      pending = true,
      verified = false;

  final bool won;
  final bool pending;

  /// The new recovery key: shown once, then disposed by the caller.
  final RecoveryKey? recoveryKey;

  /// The published file was read back and opened (old copies deleted).
  final bool verified;
}
