// Open profiles and what the app connects to them (docs/ARCHITECTURE.md,
// section 10, «Хост ядра в приложении»; plan/STAGE_03.md, 3b «Подключить
// 3d»):
//   - AccountStateChanged → the account banner (SYNC-13-c); «ok» resumes
//     waiting transfers;
//   - «Передача и сеть» → TransferPolicy and the recheck period, at once;
//   - «Данные и обслуживание» → MaintenanceSchedule (when a profile opens);
//   - synced settings ↔ the default profile;
//   - KeysChanged → the profile's key ring is stored (CRYPTO-10-a);
//   - PasswordNeeded, KeysNotAccepted → the keys banner and the storage
//     password screen (CRYPTO-4.5-b, CRYPTO-4.3-f; stage 3 review, B4);
//   - ChannelCheckChanged → the channel banner (SYNC-13-b, SYNC-13-d).

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../diag/app_diag_store.dart';
import '../settings/profile_settings.dart';
import '../transfer_settings.dart';
import 'always_online.dart';
import 'parkable_backend.dart';
import 'profile_keys.dart';
import 'profiles.dart';

/// Why a profile waits for its storage password (stage 3 review, B4).
enum KeysNotice {
  /// CRYPTO-4.5-b: the master key was changed on another device.
  passwordNeeded,

  /// CRYPTO-4.3-f: «Ключи хранилища изменены не этим приложением».
  keysNotAccepted,
}

/// One open profile.
final class OpenProfile {
  OpenProfile(this.record, this.profile);
  final ProfileRecord record;
  final Profile profile;
}

/// CRYPTO-10-a: the changed key ring of [o] (a decided rotation, a newer
/// password) goes to the vault, so a restart opens without the password.
/// The record as it is now decides: never for a strict profile
/// (INVARIANTS.md #7), nothing for a profile gone from the list.
/// [ring]: the ring as it was when it changed (a copy the caller owns);
/// by default the profile's own, which must still be open.
Future<void> storeChangedKeys(
  ProfileKeyStore keys,
  ProfilesFile profiles,
  OpenProfile o, {
  KeyRing? ring,
}) async {
  final r = (await profiles.read()).byId(o.record.id);
  if (r == null || r.strict) return;
  await keys.saveMasters(r.id, ring ?? o.profile.engine.keys, strict: false);
  // Turned strict (or removed) while it was written: the key goes again
  // (INVARIANTS.md #7; review).
  final now = (await profiles.read()).byId(o.record.id);
  if (now == null || now.strict) await keys.deleteMasters(o.record.id);
}

final class ProfileSessions extends ChangeNotifier {
  ProfileSessions({
    required this.host,
    required this.settings,
    required this.onAccountState,
    this.openLog,
    this.onClosed,
    this.onKeysChanged,
    this.onKeysNotice,
    this.onCopyStuck,
    this.onFlagsChanged,
    this.onChannelCheck,
    this.onChannelLastKnown,
    this.onWakeFailed,
  });

  final CoreHost host;
  final SettingsStore settings;

  /// To the account notices of the interface.
  final void Function(AccountStateChanged e) onAccountState;

  /// The diagnostic log a profile opens with (requirements 8.6), or null.
  /// When it fails, the profile opens without one. The sessions dispose it
  /// when the profile closes.
  final Future<DiagLog?> Function(String id)? openLog;

  /// A profile closed: its notices go away with it.
  final void Function(String id)? onClosed;

  /// The key ring of an open profile changed (its own rotation won, or a
  /// newer password entered): stored where the profile keeps its keys.
  /// [ring] is a copy taken when the change was heard (the profile may be
  /// closing, its own ring wiped); disposed after the call.
  final Future<void> Function(OpenProfile o, KeyRing ring)? onKeysChanged;

  /// The profile now waits for its storage password ([KeysNotice]), or
  /// no longer does (null: the password was entered).
  final void Function(String id, KeysNotice? notice)? onKeysNotice;

  /// CRYPTO-4.4-a (review of PR 68, second check, М2): the new `keys.bin`
  /// of the profile's own change cannot be confirmed and no new copies go
  /// out ([Profile.keysCopyStuck]), or (null) no longer so.
  final void Function(String id, KeysCopyKind? kind)? onCopyStuck;

  /// The flags of an open profile's accepted `keys.bin` changed
  /// (CRYPTO-4.3-g), or it was just opened: its record keeps them.
  final Future<void> Function(OpenProfile o)? onFlagsChanged;

  /// SYNC-13-b: the newest problems of the profile's storage channel
  /// (empty: fit again), with the version of its main key now (SYNC-13-e;
  /// null: not known).
  final void Function(
    String id,
    List<ChannelProblem> problems,
    int? keyVersion,
  )?
  onChannelCheck;

  /// SYNC-13-b: at an opening, the problems the last check of the process
  /// before found, shown until the check of this opening answers — not an
  /// answer: nothing is confirmed and no public channel is "seen" by it
  /// (SYNC-13-e).
  final void Function(String id, List<ChannelProblem> problems)?
  onChannelLastKnown;

  /// The Telegram client of an open profile did not open again when the
  /// app came back: the start-up path opens the profile anew and says why.
  final void Function(String id)? onWakeFailed;

  /// Changed while being opened: stored once it is open.
  final Set<String> _keysChanged = {};

  /// One store at a time per profile, in order (review).
  final Map<String, Future<void>> _keysStores = {};

  final Map<String, OpenProfile> _open = {};

  /// Being closed: a key change heard now is still stored (stage 3
  /// review, V11: a rotation decided by the last sync pass).
  final Map<String, OpenProfile> _closing = {};

  /// Being opened: their events (emitted while the host opens them) count.
  final Set<String> _opening = {};

  /// The synced values last given to the settings (review: refresh only on
  /// a change, not after every sync pass).
  String? _syncedSeen;
  late MaintenanceSchedule _schedule = maintenanceScheduleOf(settings);
  StreamSubscription<HostEvent>? _events;
  String? _defaultId;
  late TransferPolicy _policy = transferPolicyOf(settings);
  late Duration _recheck = restrictionRecheckOf(settings);
  bool _started = false;

  Iterable<OpenProfile> get open => _open.values;

  Future<void> _queue = Future.value();

  /// Runs [f] after every earlier one finished: opening and closing for a
  /// switch never overlap (review of 4d-1: two quick switches must not
  /// leave two profiles open).
  Future<T> exclusive<T>(Future<T> Function() f) {
    final run = _queue.then((_) => f());
    _queue = run.then((_) {}, onError: (_) {});
    return run;
  }

  OpenProfile? operator [](String id) => _open[id];

  /// A profile is open whose Telegram session has not ended.
  bool get anyAlive => _open.values.any((o) => !o.profile.accountStatus.dead);

  /// SYNC-13-g: the app is on screen again; every open profile checks its
  /// channel (a public name set in another app is not told by Telegram).
  void recheckChannels() {
    for (final o in _open.values) {
      o.profile.recheckChannel();
    }
  }

  // ======================================== the client in the background

  /// A pause longer than this is not waited out with the client open.
  static const _longPauseMs = 60000;

  bool _away = false;

  /// Profiles whose client waits for their work to end ([_park]).
  final Set<String> _parking = {};

  /// Requirements 3.7, INVARIANTS.md #31: the app has been away for a
  /// minute. The Telegram client of every open profile closes once it has
  /// nothing to do; so does one of a profile opened from now on. Not with
  /// «Всегда на связи» ([alwaysOnlineOf]).
  void wentAway() {
    _away = true;
    for (final o in _open.values) {
      unawaited(_park(o));
    }
  }

  /// The app is back: closed clients open again, before anything asks.
  void cameBack() {
    _away = false;
    for (final o in _open.values) {
      if (o.profile.config.backend case final ParkableBackend b when b.parked) {
        unawaited(_wake(o, b));
      }
    }
  }

  Future<void> _park(OpenProfile o) async {
    final p = o.profile;
    final b = p.config.backend;
    if (b is! ParkableBackend || !_parking.add(o.record.id)) return;
    try {
      while (_away &&
          !alwaysOnlineOf(settings) &&
          !b.parked &&
          identical(_open[o.record.id], o)) {
        // Work that cannot go on is not waited for: TDLib holds a request
        // for as long as there is no connection.
        if (p.isIdle ||
            b.offline ||
            p.scheduler.floodRemainingMs > _longPauseMs) {
          await b.park();
          return;
        }
        final lost = Completer<void>();
        final sub = b.offlineChanges.listen((off) {
          if (off && !lost.isCompleted) lost.complete();
        });
        await Future.any([p.whenIdle(), lost.future]);
        await sub.cancel();
      }
    } on Object catch (e) {
      // The return says it: no new client opens after it ([onWakeFailed]).
      debugPrint('client of ${o.record.id} not closed: ${e.runtimeType}');
    } finally {
      _parking.remove(o.record.id);
    }
  }

  Future<void> _wake(OpenProfile o, ParkableBackend b) async {
    final p = o.profile;
    try {
      // SYNC-13-g: the core hears of the new client and checks its channel
      // first; no write goes out before the answer.
      await b.wake();
    } on Object catch (e) {
      // Away again, or closed meanwhile: nothing failed.
      if (b.parked || !identical(_open[o.record.id], o)) return;
      debugPrint('client of ${o.record.id} not opened: ${e.runtimeType}');
      onWakeFailed?.call(o.record.id);
      return;
    }
    // What came while the client was closed is not in the live stream.
    // Twice: a sync cut by the closing may still be ending with its error.
    for (var i = 0; i < 2 && !b.parked; i++) {
      try {
        await p.sync();
        if (identical(_open[o.record.id], o) && p.hasPendingWork) {
          await p.runTransfers();
        }
        return;
      } on Object catch (e) {
        debugPrint('sync after return: ${e.runtimeType}');
      }
    }
  }

  void _start() {
    if (_started) return;
    _started = true;
    _events = host.events.listen(_onEvent);
    settings.addListener(_onSettings);
  }

  /// The config a profile opens with: the base from the opener plus
  /// everything the settings decide.
  ProfileConfig configure(ProfileConfig base, {DiagLog? log}) => base.copyWith(
    loginKeys: base.loginKeys,
    policy: transferPolicyOf(settings),
    restrictionRecheck: restrictionRecheckOf(settings),
    schedule: maintenanceScheduleOf(settings),
    log: log,
  );

  /// Opens [record] with [base] (made by the opener) and connects it. The
  /// default profile carries the synced settings: a [newStorage] receives
  /// the local «app» values, an existing one replaces them
  /// (docs/ARCHITECTURE.md 10).
  Future<Profile> openProfile(
    ProfileRecord record,
    ProfileConfig base, {
    required bool isDefault,
    bool newStorage = false,
  }) async {
    _start();
    _opening.add(record.id);
    final Profile p;
    DiagLog? log;
    try {
      try {
        log = await openLog?.call(record.id);
      } on Object catch (e) {
        debugPrint('log of ${record.id} not opened: ${e.runtimeType}');
      }
      p = await host.openProfile(configure(base, log: log));
    } on Object {
      log?.dispose();
      _keysChanged.remove(record.id);
      // Stage 3 review, В9: nothing owns the config now. Its TDLib client,
      // database and keys are let go here, or «Повторить» would start a
      // second client on the same folder (INVARIANTS.md #31).
      await _release(base);
      rethrow;
    } finally {
      _opening.remove(record.id);
    }
    final o = _open[record.id] = OpenProfile(record, p);
    if (_keysChanged.remove(record.id)) _storeKeys(o);
    // Asked before this run (the core says it once per run): asked again.
    if (p.keysHeld) {
      onKeysNotice?.call(record.id, KeysNotice.keysNotAccepted);
    } else if (p.needsPassword) {
      onKeysNotice?.call(record.id, KeysNotice.passwordNeeded);
    }
    _flagsChanged(o);
    onCopyStuck?.call(record.id, p.keysCopyStuckKind);
    if (isDefault) {
      _defaultId = record.id;
      await settings.attachStorage(
        ProfileSyncedSettings(p),
        newStorage: newStorage,
      );
      _syncedSeen = _syncedOf(p);
    }
    notifyListeners();
    if (_away) unawaited(_park(o));
    return p;
  }

  /// What [openProfile] was given and no profile took: the backend (and
  /// its TDLib client), the database and the keys. Each part is let go
  /// even if another one fails.
  static Future<void> _release(ProfileConfig c) async {
    try {
      await c.backend.close();
    } on Object catch (e) {
      debugPrint('release backend: ${e.runtimeType}');
    }
    try {
      c.db.close();
    } on Object catch (e) {
      debugPrint('release db: ${e.runtimeType}');
    }
    c.keys.dispose();
  }

  /// Closes a profile (and its TDLib client, rule 31). A running key
  /// change is waited for at most [keysWait] (`CoreHost.closeProfile`).
  Future<void> closeProfile(
    String id, {
    Duration keysWait = CoreHost.keysCloseWait,
  }) async {
    final was = _open.remove(id);
    if (was == null) return;
    if (_defaultId == id) {
      _defaultId = null;
      _syncedSeen = null;
      settings.detachStorage();
    }
    _closing[id] = was;
    try {
      await host.closeProfile(id, keysWait: keysWait);
      // The keys are wiped by now; a client that was still opening is
      // closed before another one may start on its folder.
      if (was.profile.config.backend case final ParkableBackend b) {
        await b.closed;
      }
      // Events the closing pass emitted are delivered first; then the
      // stores they started are waited for.
      await Future<void>.delayed(Duration.zero);
      await _keysStores[id];
    } finally {
      _closing.remove(id);
      // What the core still says of a closed profile is not written: its
      // folder may be deleted next.
      was.profile.log?.dispose();
    }
    onClosed?.call(id);
    notifyListeners();
  }

  void _onEvent(HostEvent e) {
    switch (e) {
      case AccountStateChanged(:final profile, :final status):
        // A late event of a closed profile is not shown (review).
        if (!_open.containsKey(profile) && !_opening.contains(profile)) {
          return;
        }
        onAccountState(e);
        notifyListeners(); // [anyAlive]
        // SYNC-13-c: lifted — the host syncs the held records itself;
        // queued transfers (uploads waiting in the queue) start here.
        // Their own failures stay in the queue for the next chance.
        if (status == AccountStatus.ok) {
          final p = _open[profile]?.profile;
          if (p != null) unawaited(p.runTransfers().catchError((_) => 0));
        }
      // CRYPTO-4.5-b: a rotation won on another device; the banner asks
      // for its password.
      case PasswordNeeded(:final profile)
          when _open.containsKey(profile) || _opening.contains(profile):
        onKeysNotice?.call(profile, KeysNotice.passwordNeeded);
      // CRYPTO-4.3-f: keys changed outside the app: the warning banner.
      case KeysNotAccepted(:final profile)
          when _open.containsKey(profile) || _opening.contains(profile):
        onKeysNotice?.call(profile, KeysNotice.keysNotAccepted);
      // CRYPTO-10-a: the new key ring goes to the system key store.
      case KeysChanged(:final profile):
        // A password was entered (or a rotation decided): the core asks
        // again by itself if it is still not enough.
        onKeysNotice?.call(profile, null);
        final o = _open[profile] ?? _closing[profile];
        if (o != null) {
          _storeKeys(o);
        } else if (_opening.contains(profile)) {
          _keysChanged.add(profile);
        }
      // CRYPTO-4.3-g: a password set or the recovery key shown, here or
      // on another device — the banners follow (requirements 4.1).
      case KeysFlagsChanged(:final profile) when _open.containsKey(profile):
        _flagsChanged(_open[profile]!);
        notifyListeners();
      // CRYPTO-4.4-a (М2): the copy given up on, in the keys banner.
      case KeysCopyStuck(:final profile, :final kind)
          when _open.containsKey(profile):
        onCopyStuck?.call(profile, kind);
      // SYNC-13-b, SYNC-13-d: the channel became unfit (or fit again).
      case ChannelCheckChanged(:final profile, :final problems, answered: false)
          when _open.containsKey(profile) || _opening.contains(profile):
        onChannelLastKnown?.call(profile, problems);
      case ChannelCheckChanged(:final profile, :final problems)
          when _open.containsKey(profile) || _opening.contains(profile):
        onChannelCheck?.call(
          profile,
          problems,
          host.profile(profile)?.engine.keyVersion,
        );
      // SYNC-13-e: the first check found the channel fit (no change, so no
      // ChannelCheckChanged): confirmed not public.
      case ChannelConfirmed(:final profile)
          when _open.containsKey(profile) || _opening.contains(profile):
        onChannelCheck?.call(
          profile,
          const [],
          host.profile(profile)?.engine.keyVersion,
        );
      case SyncProgress(:final profile):
        final p = _open[profile]?.profile;
        if (p == null) return;
        // М2: the banner goes once a later pass confirmed the copy.
        onCopyStuck?.call(profile, p.keysCopyStuckKind);
        if (profile != _defaultId) return;
        final now = _syncedOf(p);
        if (now != _syncedSeen) {
          _syncedSeen = now;
          unawaited(settings.refreshFromStorage());
        }
      default:
        break;
    }
  }

  void _flagsChanged(OpenProfile o) {
    final f = onFlagsChanged;
    if (f == null) return;
    unawaited(
      f(o).catchError((Object e) {
        debugPrint('flags of ${o.record.id} not kept: ${e.runtimeType}');
      }),
    );
  }

  void _storeKeys(OpenProfile o) {
    final store = onKeysChanged;
    if (store == null) return;
    // Copied now, synchronously: a profile being closed wipes its ring
    // once its last pass ends (V11).
    final KeyRing ring;
    try {
      ring = _copyRing(o.profile.engine.keys);
    } on Object catch (e) {
      debugPrint('keys of ${o.record.id} not copied: ${e.runtimeType}');
      return;
    }
    // Not stored (the vault failed): the next change stores it; until
    // then a restart asks for the password, the key is not lost. Said in
    // the debug log only (no key material).
    final id = o.record.id;
    final next = (_keysStores[id] ?? Future<void>.value()).then(
      (_) => store(o, ring)
          .catchError((Object e) {
            debugPrint('keys of $id not stored: ${e.runtimeType}');
          })
          .whenComplete(ring.dispose),
    );
    _keysStores[id] = next;
    unawaited(
      next.whenComplete(() {
        if (identical(_keysStores[id], next)) _keysStores.remove(id);
      }),
    );
  }

  KeyRing _copyRing(KeyRing from) {
    final c = host.crypto;
    final copy = KeyRing(c, currentVersion: from.currentVersion);
    try {
      for (final v in from.versions.toList()) {
        final b = from.master(v).extractBytes();
        try {
          copy.addMaster(v, c.secureCopy(b));
        } finally {
          b.fillRange(0, b.length, 0);
        }
      }
      return copy;
    } on Object {
      copy.dispose();
      rethrow;
    }
  }

  void _onSettings() {
    for (final o in _open.values) {
      if (o.profile.log case final log?) {
        setDiagLimit(log, diagLimitKib(settings));
      }
    }
    final policy = transferPolicyOf(settings);
    if (!_samePolicy(policy, _policy)) {
      _policy = policy;
      for (final o in _open.values) {
        o.profile.setTransferPolicy(policy);
      }
    }
    final schedule = maintenanceScheduleOf(settings);
    if (schedule.integrityEveryDays != _schedule.integrityEveryDays ||
        schedule.compactEveryDays != _schedule.compactEveryDays) {
      _schedule = schedule;
      for (final o in _open.values) {
        o.profile.setSchedule(schedule);
      }
    }
    final recheck = restrictionRecheckOf(settings);
    if (recheck != _recheck) {
      _recheck = recheck;
      for (final o in _open.values) {
        o.profile.setRestrictionRecheck(recheck);
      }
    }
  }

  static String _syncedOf(Profile p) =>
      jsonEncode([p.settings('app'), p.settings('profile')]);

  static bool _samePolicy(TransferPolicy a, TransferPolicy b) =>
      a.maxParallel == b.maxParallel &&
      a.gentle == b.gentle &&
      a.networkRetries == b.networkRetries &&
      a.uploadBytesPerSecond == b.uploadBytesPerSecond &&
      a.downloadBytesPerSecond == b.downloadBytesPerSecond &&
      a.backupWifiOnly == b.backupWifiOnly &&
      a.maintenanceWifiOnly == b.maintenanceWifiOnly;

  /// Closes every profile; [keysWait] as in [closeProfile].
  Future<void> closeAll({Duration keysWait = CoreHost.keysCloseWait}) async {
    for (final id in _open.keys.toList()) {
      await closeProfile(id, keysWait: keysWait);
    }
  }

  @override
  void dispose() {
    unawaited(_events?.cancel());
    if (_defaultId != null) settings.detachStorage();
    if (_started) settings.removeListener(_onSettings);
    super.dispose();
  }
}
