import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

/// Megabits per second of the speed-limit settings in bytes per second.
int _mbitToBytes(Object? v) => v is int && v > 0 ? v * 125000 : 0;

/// The transfer policy of a profile from «Передача и сеть» (requirements
/// 3.9 and 9, category 7): parallel transfers (the core caps them at 4),
/// speed limits, gentle mode and retries. Given to `ProfileConfig.policy`
/// and, on a change, to `Profile.setTransferPolicy`.
TransferPolicy transferPolicyOf(SettingsReader r) => TransferPolicy(
  maxParallel: (r.value('parallel_transfers') as int?) ?? 2,
  gentle: r.value('caution_mode') == 'gentle',
  networkRetries: (r.value('retries') as int?) ?? 5,
  uploadBytesPerSecond: _mbitToBytes(r.value('upload_speed_limit')),
  downloadBytesPerSecond: _mbitToBytes(r.value('download_speed_limit')),
);

/// `restriction_recheck_hours` (SYNC-13-c) for `ProfileConfig` and
/// `Profile.setRestrictionRecheck`.
Duration restrictionRecheckOf(SettingsReader r) =>
    Duration(hours: (r.value('restriction_recheck_hours') as int?) ?? 6);

/// `diag_log_kib` («Размер журнала ошибок»), for each log on its own.
int diagLimitKib(SettingsReader r) => (r.value('diag_log_kib') as int?) ?? 1024;

/// «Данные и обслуживание» → the host's `MaintenanceSchedule`
/// (docs/ARCHITECTURE.md, section 3): the integrity check every N days
/// (0: by hand only) and «сжать историю раз в год» (off: by hand only).
MaintenanceSchedule maintenanceScheduleOf(SettingsReader r) =>
    MaintenanceSchedule(
      integrityEveryDays: (r.value('integrity_every_days') as int?) ?? 7,
      compactEveryDays: r.value('compact_yearly') == false ? 0 : 365,
    );
