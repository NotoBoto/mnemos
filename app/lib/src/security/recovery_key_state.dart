// The banners of an unprotected storage (requirements 4.1, owner's
// decisions of 17.12.2026; CRYPTO-4.1-f, CRYPTO-4.2-e): red «Файлы можно
// потерять · Защитить» while the storage has no password, then yellow
// «Сохраните ключ… · Сохранить · Позже» while its recovery key was never
// shown. Both follow the flags of the accepted keys.bin (CRYPTO-4.3-g).
// No mockups yet: built from SeverityBanner (docs/design/DEVIATIONS.md).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;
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
    this.damagedSetup = false,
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

  /// A first run that published a storage left a [FirstRun.publishedMarker]
  /// that cannot be read (review of PR 64, В7): its MK may be the only
  /// one, so the wipe stays off; the settings say why.
  final bool damagedSetup;

  /// The wipe after wrong tries destroys no only key (requirements 8.5).
  bool get wipeAllowed => unset.isEmpty && !unknown;

  /// The names of [unset], for «Сначала защитите «Имя»».
  String get names => [for (final r in unset) r.name].join('», «');
}

/// [StoragePasswords] of [list] (null: not read). [openUnset] tells the
/// state of an open profile (null: not known, then the record tells);
/// [published] is what [scanPublishedUnlisted] found (null: not yet).
StoragePasswords storagePasswordsOf(
  ProfileList? list,
  bool? Function(String id) openUnset,
  PublishedUnlisted? published,
) {
  if (list == null) {
    return const StoragePasswords(unknown: true, defaultUnset: null);
  }
  final unset = <ProfileRecord>[];
  var unknown = published == null || published.any;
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
    damagedSetup: published?.damaged ?? false,
  );
}

/// Profile folders of first runs that published their storage and are not
/// listed yet: their MK may be the only one (CRYPTO_SPEC.md 10).
@immutable
final class PublishedUnlisted {
  const PublishedUnlisted({this.any = false, this.damaged = false});
  static const none = PublishedUnlisted();

  /// There is such a folder, or the folders could not be read.
  final bool any;

  /// One's marker does not read (review of PR 64, В7).
  final bool damaged;
}

/// Searches [supportDir] for [PublishedUnlisted] folders. Synchronous: for
/// the wipe's own decision ([readStoragePasswords]), read when it would
/// fire; the screens use [publishedUnlistedProvider].
PublishedUnlisted scanPublishedUnlisted(String? supportDir, ProfileList list) {
  if (supportDir == null) return PublishedUnlisted.none;
  final sep = Platform.pathSeparator;
  final root = Directory('$supportDir${sep}profiles');
  var any = false;
  var damaged = false;
  try {
    if (!root.existsSync()) return PublishedUnlisted.none;
    for (final e in root.listSync()) {
      if (e is! Directory) continue;
      final id = e.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (list.byId(id) != null) continue;
      final marker = File('${e.path}$sep${FirstRun.publishedMarker}');
      if (!marker.existsSync()) continue;
      any = true;
      if (!_readable(marker)) damaged = true;
    }
  } on FileSystemException {
    return const PublishedUnlisted(any: true); // not readable: not known
  }
  return PublishedUnlisted(any: any, damaged: damaged);
}

/// The marker is JSON with what [finishInterrupted] needs.
bool _readable(File marker) {
  try {
    final j = jsonDecode(marker.readAsStringSync());
    return j is Map &&
        j['chat_id'] is int &&
        j['storage_id'] is String &&
        j['user_id'] is int &&
        j['keys_hash'] is String &&
        j['key_version'] is int &&
        j['flags'] is int;
  } on Object {
    return false;
  }
}

/// The support folder, or null where it is not given (tests without it).
String? _supportDir(Ref ref) => _supportDirWith(ref.read);

String? _supportDirWith(ProviderReader read) {
  try {
    return read(supportDirProvider);
  } on Object {
    return null;
  }
}

/// `read` of a [Ref], a `WidgetRef` or a container.
typedef ProviderReader = T Function<T>(ProviderListenable<T> provider);

/// [scanPublishedUnlisted] for the screens, cached: searched again on a
/// change of the profile list (finishInterrupted lists a folder before its
/// marker goes), not on every event of the sessions (review of PR 64,
/// мелочь 11). Null while the list is not read.
final publishedUnlistedProvider = Provider<PublishedUnlisted?>((ref) {
  final list = ref.watch(profilesProvider).value;
  return list == null ? null : scanPublishedUnlisted(_supportDir(ref), list);
});

/// The state now, for the lock's wipe (read when it would fire): the
/// support folder is searched again, a marker written a moment ago counts.
StoragePasswords readStoragePasswords(Ref ref) =>
    readStoragePasswordsWith(ref.read);

/// [readStoragePasswords] through any [read]: also what turns the wipe
/// back on decides by it, never by the cached [storagePasswordsProvider]
/// (its published folders are searched again only when the profile list
/// changes; the verifier of PR 64).
StoragePasswords readStoragePasswordsWith(ProviderReader read) {
  final list = read(profilesProvider).value;
  final keys = read(keyChangesProvider);
  final sessions = read(sessionsProvider).value;
  return storagePasswordsOf(
    list,
    (id) => id == list?.defaultId && keys != null
        ? keys.passwordUnset
        : sessions?[id]?.profile.passwordUnset,
    list == null ? null : scanPublishedUnlisted(_supportDirWith(read), list),
  );
}

final storagePasswordsProvider = Provider<StoragePasswords>((ref) {
  final list = ref.watch(profilesProvider).value;
  final keys = ref.watch(keyChangesProvider);
  final sessions = ref.watch(sessionsProvider).value;
  final published = ref.watch(publishedUnlistedProvider);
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
    published,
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
              context.push('/more/settings/protect');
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
) => _openFor(context, ref, r.id, '/more/settings/protect');

/// «Сменить главный ключ» of the SYNC-13-e advice for profile [id]: another
/// profile is switched to first, as with «Защитить».
Future<void> openRotateKey(BuildContext context, WidgetRef ref, String id) =>
    _openFor(context, ref, id, '/more/settings/rotate-key', push: false);

Future<void> _openFor(
  BuildContext context,
  WidgetRef ref,
  String id,
  String path, {
  bool push = true,
}) async {
  final list = ref.read(profilesProvider).value;
  final current = list?.defaultProfile;
  if (current != null && current.id != id) {
    if (!await confirmLeave(context, ref, current)) return;
    await ref.read(profilesProvider.notifier).setDefault(id);
  }
  if (!context.mounted) return;
  // A page over the current one, or the screen in its place in «Ещё»
  // (as «Сохранить» of the recovery key banner).
  if (push) {
    unawaited(context.push(path));
  } else {
    context.go(path);
  }
}

/// Whether the recovery key of the open profile is still to be saved
/// (or its words were never confirmed, finding В4 of the PR 64 review);
/// «Позже» does not change it (requirements 4.1).
bool recoveryKeyUnsaved(WidgetRef ref) {
  final keys = ref.watch(keyChangesProvider);
  final r = ref.watch(profilesProvider).value?.defaultProfile;
  if (keys == null || r == null) return false;
  return keys.recoveryKeyUnseen ||
      r.recoveryKeyPendingAt(
        wonRotation: keys.wonRotation,
        rotationPending: keys.rotationPending,
      );
}

/// What a screen reader says of the dot of [recoveryKeyDot], or null when
/// there is none: the words of the banner it stands for.
String? recoveryKeyDotLabel(BuildContext context, WidgetRef ref) =>
    recoveryKeyDot(ref) ? MnemosL10n.of(context).rkUnseenBanner : null;

/// The dot at «Ещё», «Настройки» and «Безопасность»: the yellow banner was
/// put off with «Позже» and the key is still not saved (decision of
/// 19.12.2026, requirements 4.1).
bool recoveryKeyDot(WidgetRef ref) {
  if (ref.watch(storagePasswordsProvider).unset.isNotEmpty) return false;
  final r = ref.watch(profilesProvider).value?.defaultProfile;
  if (r == null || !recoveryKeyUnsaved(ref)) return false;
  return recoveryBannerHidden(
    r,
    ref.watch(settingsStoreProvider),
    ref.watch(clockProvider)(),
  );
}

/// The banner over the main screen, or null when there is nothing to warn
/// of. Named when the device has several profiles. Red while any storage
/// of the device has no password (ПР-10), whichever profile is open.
(BannerTopic, Widget)? recoveryKeyBanner(BuildContext context, WidgetRef ref) {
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
    return (
      BannerTopic.protect,
      Semantics(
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
      ),
    );
  }
  final r = list?.defaultProfile;
  if (r == null || !recoveryKeyUnsaved(ref)) return null;
  final store = ref.watch(settingsStoreProvider);
  if (recoveryBannerHidden(r, store, ref.watch(clockProvider)())) return null;
  final name = several ? r.name : null;
  return (
    BannerTopic.recoveryKey,
    SeverityBanner(
      key: const ValueKey('rk-unseen'),
      severity: Severity.risk,
      text: name == null ? l.rkUnseenBanner : l.rkUnseenBannerNamed(name),
      actions: [
        TextButton(
          key: const ValueKey('rk-later'),
          onPressed: () {
            final now =
                ref.read(clockProvider)().millisecondsSinceEpoch ~/ 1000;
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
    ),
  );
}
