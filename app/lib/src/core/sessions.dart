// Open profiles and what the app connects to them (docs/ARCHITECTURE.md,
// section 10, «Хост ядра в приложении»; plan/STAGE_03.md, 3b «Подключить
// 3d»):
//   - AccountStateChanged → the account banner (SYNC-13-c); «ok» resumes
//     waiting transfers;
//   - «Передача и сеть» → TransferPolicy and the recheck period, at once;
//   - «Данные и обслуживание» → MaintenanceSchedule (when a profile opens);
//   - synced settings ↔ the default profile.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../settings/profile_settings.dart';
import '../transfer_settings.dart';
import 'profiles.dart';

/// One open profile.
final class OpenProfile {
  OpenProfile(this.record, this.profile);
  final ProfileRecord record;
  final Profile profile;
}

final class ProfileSessions extends ChangeNotifier {
  ProfileSessions({
    required this.host,
    required this.settings,
    required this.onAccountState,
  });

  final CoreHost host;
  final SettingsStore settings;

  /// To the account notices of the interface.
  final void Function(AccountStateChanged e) onAccountState;

  final Map<String, OpenProfile> _open = {};
  final Set<String> _loggingOut = {};
  StreamSubscription<HostEvent>? _events;
  String? _defaultId;
  late TransferPolicy _policy = transferPolicyOf(settings);
  late Duration _recheck = restrictionRecheckOf(settings);
  bool _started = false;

  Iterable<OpenProfile> get open => _open.values;
  OpenProfile? operator [](String id) => _open[id];

  void _start() {
    if (_started) return;
    _started = true;
    _events = host.events.listen(_onEvent);
    settings.addListener(_onSettings);
  }

  /// The config a profile opens with: the base from the opener plus
  /// everything the settings decide.
  ProfileConfig configure(ProfileConfig base) => ProfileConfig(
    id: base.id,
    db: base.db,
    sqlite: base.sqlite,
    backend: base.backend,
    keys: base.keys,
    storageId: base.storageId,
    deviceId: base.deviceId,
    deviceName: base.deviceName,
    sources: base.sources,
    sinks: base.sinks,
    platform: base.platform,
    appVersion: base.appVersion,
    log: base.log,
    batchDelay: base.batchDelay,
    channelRef: base.channelRef,
    loginKeys: base.loginKeys,
    policy: transferPolicyOf(settings),
    restrictionRecheck: restrictionRecheckOf(settings),
    schedule: maintenanceScheduleOf(settings),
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
    final p = await host.openProfile(configure(base));
    _open[record.id] = OpenProfile(record, p);
    if (isDefault) {
      _defaultId = record.id;
      await settings.attachStorage(
        ProfileSyncedSettings(p),
        newStorage: newStorage,
      );
    }
    notifyListeners();
    return p;
  }

  /// Closes a profile (and its TDLib client, rule 31).
  Future<void> closeProfile(String id) async {
    final was = _open.remove(id);
    if (was == null) return;
    if (_defaultId == id) {
      _defaultId = null;
      settings.detachStorage();
    }
    await host.closeProfile(id);
    _loggingOut.remove(id);
    notifyListeners();
  }

  /// The user logs out of Telegram in [id]: the session end that follows is
  /// not an account problem (review of 3d).
  void expectLogout(String id) => _loggingOut.add(id);

  void _onEvent(HostEvent e) {
    switch (e) {
      case AccountStateChanged(:final profile, :final status):
        if (status == AccountStatus.sessionEnded &&
            _loggingOut.contains(profile)) {
          return;
        }
        onAccountState(e);
        // SYNC-13-c: lifted — what waited goes out now.
        if (status == AccountStatus.ok) {
          final p = _open[profile]?.profile;
          if (p != null) unawaited(p.runTransfers().catchError((_) => 0));
        }
      case SyncProgress(:final profile) when profile == _defaultId:
        unawaited(settings.refreshFromStorage());
      default:
        break;
    }
  }

  void _onSettings() {
    final policy = transferPolicyOf(settings);
    if (!_samePolicy(policy, _policy)) {
      _policy = policy;
      for (final o in _open.values) {
        o.profile.setTransferPolicy(policy);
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

  static bool _samePolicy(TransferPolicy a, TransferPolicy b) =>
      a.maxParallel == b.maxParallel &&
      a.gentle == b.gentle &&
      a.networkRetries == b.networkRetries &&
      a.uploadBytesPerSecond == b.uploadBytesPerSecond &&
      a.downloadBytesPerSecond == b.downloadBytesPerSecond &&
      a.backupWifiOnly == b.backupWifiOnly &&
      a.maintenanceWifiOnly == b.maintenanceWifiOnly;

  /// Closes every profile.
  Future<void> closeAll() async {
    for (final id in _open.keys.toList()) {
      await closeProfile(id);
    }
  }

  @override
  void dispose() {
    unawaited(_events?.cancel());
    if (_started) settings.removeListener(_onSettings);
    super.dispose();
  }
}
