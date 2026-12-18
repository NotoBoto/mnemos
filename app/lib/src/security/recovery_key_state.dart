// The banners of an unprotected storage (requirements 4.1, owner's
// decisions of 17.12.2026; CRYPTO-4.1-f, CRYPTO-4.2-e): red «Файлы можно
// потерять · Защитить» while the storage has no password, then yellow
// «Сохраните ключ… · Сохранить · Позже» while its recovery key was never
// shown. Both follow the flags of the accepted keys.bin (CRYPTO-4.3-g).
// No mockups yet: built from SeverityBanner (docs/design/DEVIATIONS.md).
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../core/core_providers.dart';
import '../core/profile_switcher.dart';
import '../core/profiles.dart';
import '../first_run/first_run.dart' show FirstRun;
import '../first_run/first_run_providers.dart' show supportDirProvider;
import '../providers.dart';
import 'key_changes.dart';

/// The clock of the banners; tests set it.
final clockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

/// What this device knows of the passwords of its storages (requirements
/// 8.5, 4.1): from the open profiles, else from the records.
@immutable
final class StoragePasswords {
  const StoragePasswords({
    this.unset = const [],
    this.unknown = false,
    this.defaultUnset = false,
  });

  /// Profiles whose storage has no password, the default one first.
  final List<ProfileRecord> unset;

  /// Something is not known: the list is not read, a profile's state was
  /// never seen, or a first run published a storage it has not listed yet
  /// ([FirstRun.publishedMarker]). Taken as «no password».
  final bool unknown;

  /// The default profile has no password, or it is not known (null). False
  /// without profiles: there is no storage to lose.
  final bool? defaultUnset;

  /// The wipe after wrong tries destroys no only key (requirements 8.5).
  bool get wipeAllowed => unset.isEmpty && !unknown;

  /// The names of [unset], for «Сначала защитите «Имя»».
  String get names => [for (final r in unset) r.name].join('», «');
}

/// [StoragePasswords] of [list] (null: not read). [openUnset] tells the
/// state of an open profile; [supportDir] is searched for published
/// storages not listed yet.
StoragePasswords storagePasswordsOf(
  ProfileList? list,
  bool? Function(String id) openUnset,
  String? supportDir,
) {
  if (list == null) {
    return const StoragePasswords(unknown: true, defaultUnset: null);
  }
  final unset = <ProfileRecord>[];
  var unknown = _publishedUnlisted(supportDir, list);
  final def = list.defaultProfile;
  bool? defaultUnset = def == null ? false : null;
  for (final r in [?def, ...list.profiles.where((p) => p.id != def?.id)]) {
    final u = openUnset(r.id) ?? r.storagePasswordUnset;
    if (r.id == def?.id) defaultUnset = u;
    if (u == null) unknown = true;
    if (u == true) unset.add(r);
  }
  return StoragePasswords(
    unset: unset,
    unknown: unknown,
    defaultUnset: defaultUnset,
  );
}

/// A profile folder of a first run that published its storage and is not
/// listed yet: its MK may be the only one (CRYPTO_SPEC.md 10).
bool _publishedUnlisted(String? supportDir, ProfileList list) {
  if (supportDir == null) return false;
  final sep = Platform.pathSeparator;
  final root = Directory('$supportDir${sep}profiles');
  try {
    if (!root.existsSync()) return false;
    for (final e in root.listSync()) {
      if (e is! Directory) continue;
      final id = e.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (list.byId(id) != null) continue;
      if (File('${e.path}$sep${FirstRun.publishedMarker}').existsSync()) {
        return true;
      }
    }
  } on FileSystemException {
    return true; // not readable: not known
  }
  return false;
}

/// The support folder, or null where it is not given (tests without it).
String? _supportDir(Ref ref) {
  try {
    return ref.read(supportDirProvider);
  } on Object {
    return null;
  }
}

/// The state now, for the lock's wipe (read when it would fire).
StoragePasswords readStoragePasswords(Ref ref) {
  final list = ref.read(profilesProvider).value;
  final keys = ref.read(keyChangesProvider);
  final sessions = ref.read(sessionsProvider).value;
  return storagePasswordsOf(
    list,
    (id) => id == list?.defaultId && keys != null
        ? keys.passwordUnset
        : sessions?[id]?.profile.passwordUnset,
    _supportDir(ref),
  );
}

final storagePasswordsProvider = Provider<StoragePasswords>((ref) {
  final list = ref.watch(profilesProvider).value;
  final keys = ref.watch(keyChangesProvider);
  final sessions = ref.watch(sessionsProvider).value;
  if (sessions != null) {
    void changed() => ref.invalidateSelf();
    sessions.addListener(changed);
    ref.onDispose(() => sessions.removeListener(changed));
  }
  return storagePasswordsOf(
    list,
    (id) => id == list?.defaultId && keys != null
        ? keys.passwordUnset
        : sessions?[id]?.profile.passwordUnset,
    _supportDir(ref),
  );
});

/// The default profile has no storage password, or it is not known yet
/// (still opening): the features that need one send to «Защитить» first
/// (requirements 4.1).
final storageUnprotectedProvider = Provider<bool>(
  (ref) => ref.watch(storagePasswordsProvider).defaultUnset != false,
);

/// «Позже» on the yellow banner of [record] was pressed within the
/// reminder period (`recovery_key_reminder_months`, 0: never again):
/// hidden on this device (requirements 4.1).
bool recoveryBannerHidden(
  ProfileRecord record,
  SettingsStore store,
  DateTime now,
) {
  final at = record.recoveryLaterAt;
  if (at == null) return false;
  final months = store.value('recovery_key_reminder_months');
  if (months is! int || months <= 0) return true;
  final until = DateTime.fromMillisecondsSinceEpoch(at * 1000)
      .add(Duration(days: 30 * months));
  return now.isBefore(until);
}

/// The details of the red banner: what can be lost and why.
Future<void> showUnprotectedDetails(
  BuildContext context, {
  VoidCallback? protect,
}) {
  final l = MnemosL10n.of(context);
  return showDialog<void>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text(l.pwUnsetDetailsTitle),
      content: Text(l.pwUnsetDetails),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c), child: Text(l.cancel)),
        FilledButton(
          onPressed: () {
            Navigator.pop(c);
            if (protect != null) {
              protect();
            } else {
              context.go('/more/settings/protect');
            }
          },
          child: Text(l.protectAction),
        ),
      ],
    ),
  );
}

/// «Защитить» for [r]: another profile is switched to first (its work
/// stops, as on any switch).
Future<void> protectProfile(
  BuildContext context,
  WidgetRef ref,
  ProfileRecord r,
) async {
  final list = ref.read(profilesProvider).value;
  final current = list?.defaultProfile;
  if (current != null && current.id != r.id) {
    if (!await confirmLeave(context, ref, current)) return;
    await ref.read(profilesProvider.notifier).setDefault(r.id);
  }
  if (context.mounted) context.go('/more/settings/protect');
}

/// The banner over the main screen, or null when there is nothing to warn
/// of. Named when the device has several profiles. Red while any storage
/// of the device has no password (ПР-10), whichever profile is open.
Widget? recoveryKeyBanner(BuildContext context, WidgetRef ref) {
  final list = ref.watch(profilesProvider).value;
  final passwords = ref.watch(storagePasswordsProvider);
  final l = MnemosL10n.of(context);
  final several = (list?.profiles.length ?? 0) > 1;
  if (passwords.unset.isNotEmpty) {
    final first = passwords.unset.first;
    void details() => showUnprotectedDetails(
      context,
      protect: () => protectProfile(context, ref, first),
    );
    // One button (ПР-10, requirements 4.1): «Защитить»; the details open
    // by a tap on the text, «Подробности» for a screen reader.
    return Semantics(
      onTap: details,
      onTapHint: l.accDetails,
      child: GestureDetector(
        key: const ValueKey('pw-details'),
        excludeFromSemantics: true,
        behavior: HitTestBehavior.opaque,
        onTap: details,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: SeverityBanner(
            key: const ValueKey('pw-unset'),
            // Red although «риск» is amber (requirements 4.1: the owner's
            // decision, «плашка обязательно должна содержать информацию о
            // рисках»).
            severity: Severity.error,
            text: several
                ? l.pwUnsetBannerNamed(passwords.names)
                : l.pwUnsetBanner,
            actions: [
              FilledButton(
                key: const ValueKey('pw-protect'),
                onPressed: () => protectProfile(context, ref, first),
                child: Text(l.protectAction),
              ),
            ],
          ),
        ),
      ),
    );
  }
  final keys = ref.watch(keyChangesProvider);
  final r = list?.defaultProfile;
  // Also a key made on this device whose words were not confirmed
  // (finding В4 of the PR 64 review): the user may never have seen it.
  if (keys == null ||
      r == null ||
      !(keys.recoveryKeyUnseen || r.recoveryKeyPending)) {
    return null;
  }
  final store = ref.watch(settingsStoreProvider);
  if (recoveryBannerHidden(r, store, ref.watch(clockProvider)())) return null;
  final name = several ? r.name : null;
  return SeverityBanner(
    key: const ValueKey('rk-unseen'),
    severity: Severity.risk,
    text: name == null ? l.rkUnseenBanner : l.rkUnseenBannerNamed(name),
    actions: [
      TextButton(
        key: const ValueKey('rk-later'),
        onPressed: () {
          final now = ref.read(clockProvider)().millisecondsSinceEpoch ~/ 1000;
          ref
              .read(profilesProvider.notifier)
              .updateRecord(r.id, (r) => r.copyWith(recoveryLaterAt: now));
        },
        child: Text(l.frLater),
      ),
      FilledButton(
        key: const ValueKey('rk-save'),
        onPressed: () => context.go('/more/settings/new-recovery-key'),
        child: Text(l.rkSaveShort),
      ),
    ],
  );
}
