// Providers of the first run and of opening profiles at start
// (docs/ARCHITECTURE.md, section 10).

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mnemos_core/mnemos_core.dart';

import '../core/core_providers.dart';
import '../core/profile_opener.dart';
import '../core/profiles.dart';
import '../core/strict_mode.dart';
import '../lock/app_lock.dart';
import '../lock/lock_providers.dart';
import '../providers.dart';
import 'first_run.dart';
import 'telegram_session.dart';

/// `<support>`: overridden in `main` (application support directory).
final supportDirProvider = Provider<String>(
  (ref) => throw UnimplementedError('supportDirProvider not overridden'),
);

/// The build's Telegram keys; null in builds without them (tests, CI):
/// then there is no first run and no profile opens.
final telegramBuildProvider = Provider<TelegramBuild?>(
  (ref) => TelegramBuild.fromEnvironment(),
);

final telegramSessionsProvider = Provider<TelegramSessions?>((ref) {
  final build = ref.watch(telegramBuildProvider);
  if (build == null) return null;
  return TdlibTelegramSessions(ref.watch(tdJsonProvider), build);
});

final profileOpenerProvider = FutureProvider<ProfileOpener?>((ref) async {
  final build = ref.watch(telegramBuildProvider);
  if (build == null) return null;
  return TdlibProfileOpener(
    td: ref.watch(tdJsonProvider),
    build: build,
    keys: await ref.watch(profileKeysProvider.future),
    supportDir: ref.watch(supportDirProvider),
  );
});

final firstRunCryptoProvider = cryptoProvider;

/// Tests: fast Argon2id.
final firstRunKeysServiceProvider = Provider<KeysService?>((ref) => null);

/// The wizard: made when its screen opens, gone when it closes (an
/// unfinished profile is removed then).
final firstRunProvider = FutureProvider.autoDispose<FirstRun>((ref) async {
  final telegram = ref.watch(telegramSessionsProvider);
  if (telegram == null) throw StateError('no Telegram keys in this build');
  final keys = await ref.watch(profileKeysProvider.future);
  final crypto = await ref.watch(cryptoProvider.future);
  final support = ref.watch(supportDirProvider);
  final list = await ref.read(profilesProvider.future);
  await cleanupOrphans(support, list, keys);
  final w = FirstRun(
    telegram: telegram,
    keys: keys,
    crypto: crypto,
    supportDir: support,
    existing: list,
    keysService: ref.watch(firstRunKeysServiceProvider),
    askBackup: !ref.read(platformProvider).isDesktop,
    desktop: ref.read(platformProvider).isDesktop,
    setSetting: ref.read(settingsStoreProvider).set,
    finish: (record, storage, {required newStorage, makeCurrent = true}) =>
        openNewProfile(
          ref,
          record,
          storage,
          newStorage: newStorage,
          makeCurrent: makeCurrent,
        ),
  );
  // An unfinished profile is removed; a written one only loses the
  // wizard's session (FirstRun.abandon).
  ref.onDispose(() => unawaited(w.abandon().whenComplete(w.dispose)));
  return w;
});

/// `loginKeys` of profiles the wizard just made, for their first opening
/// (CRYPTO-4.3-f); taken once the profile opens.
final pendingLoginKeysProvider = Provider<Map<String, AcceptedKeys>>(
  (ref) => {},
);

/// The wizard's last step: the profile is listed (after its keys) and made
/// the default; the start-up path opens it, one way for every opening.
Future<void> openNewProfile(
  Ref ref,
  ProfileRecord record,
  OpenedStorage storage, {
  required bool newStorage,
  bool makeCurrent = true,
}) async {
  final login = AcceptedKeys(
    hash: storage.keysHash,
    keyVersion: storage.keys.currentVersion,
  );
  if (newStorage) ref.read(newStorageIdsProvider).add(record.id);
  final profiles = ref.read(profilesProvider.notifier);
  if (!makeCurrent) {
    // Opened on a switch, maybe after a restart: the keys it logged in
    // with go into its record until then (CRYPTO-4.3-f; review of 4d-2).
    await profiles.put(
      ProfileRecord(
        id: record.id,
        name: record.name,
        chatId: record.chatId,
        storageId: record.storageId,
        deviceId: record.deviceId,
        userId: record.userId,
        testDc: record.testDc,
        strict: record.strict,
        loginKeys: login,
      ),
    );
    return;
  }
  ref.read(pendingLoginKeysProvider)[record.id] = login;
  await profiles.put(record);
  // One added later becomes the current one too (the first one already
  // is); further storages of the same run are only listed (4d-2).
  if (!makeCurrent) return;
  final list = await ref.read(profilesProvider.future);
  if (list.defaultId != record.id) await profiles.setDefault(record.id);
}

/// Profiles whose storage this device just created (their settings start
/// from the local values, ProfileSessions.openProfile).
final newStorageIdsProvider = Provider<Set<String>>((ref) => {});

/// Opens the default profile at start; null: nothing to open. Not retried
/// by itself (a lost session or key does not come back): «Повторить».
final startupProvider = FutureProvider<String?>(retry: (_, _) => null, (
  ref,
) async {
  final opener = await ref.watch(profileOpenerProvider.future);
  if (opener == null) return null;
  // Rebuilt on every change of the list (a switch, a rename).
  await ref.watch(profilesProvider.future);
  final profiles = ref.read(profilesProvider.notifier);
  final sessions = await ref.read(sessionsProvider.future);
  final pending = ref.read(pendingLoginKeysProvider);
  final fresh = ref.read(newStorageIdsProvider);
  final strictSecrets = ref.read(strictSecretsProvider);
  // The app lock closes strict profiles: their keys are wiped and their
  // work stops until the password (requirements 8.5). Followed once it is
  // loaded; the opening does not wait for it. One listener on one lock.
  AppLock? followed;
  void onLock() {
    final l = followed;
    if (l == null || !l.locked) return;
    unawaited(
      sessions.exclusive(() async {
        if (!ref.mounted) return;
        final list = await profiles.latest();
        if (await closeStrictProfiles(sessions, list) && ref.mounted) {
          ref.invalidateSelf();
        }
      }),
    );
  }

  void follow(AppLock l) {
    if (identical(l, followed)) return;
    followed?.removeListener(onLock);
    followed = l;
    l.addListener(onLock);
  }

  ref.onDispose(() => followed?.removeListener(onLock));
  if (!ref.mounted) return null;
  ref.listen(appLockProvider, (_, next) {
    if (next case AsyncData(:final value)) follow(value);
  }, fireImmediately: true);
  // One switch at a time, each with the list as it is when its turn
  // comes: the last switch wins (review of 4d-1).
  return sessions.exclusive(() async {
    final list = await profiles.latest();
    final id = list.defaultId;
    final record = id == null ? null : list.byId(id);
    // Until stage 7 one profile works: the one switched away from closes
    // with its TDLib client (rule 31; requirements 3.6).
    for (final o in sessions.open.toList()) {
      if (o.record.id != record?.id) await sessions.closeProfile(o.record.id);
    }
    if (record == null) return null;
    if (sessions[record.id] != null) return record.id;
    final secret = strictSecrets.remove(record.id);
    final locked = ref.read(appLockProvider).value?.locked ?? false;
    if (record.strict && (secret == null || locked)) {
      secret?.wipe();
      // Locked meanwhile: the secret was not tried, not a wrong one.
      throw ProfileLocked(record, byAppLock: secret != null);
    }
    final ProfileConfig config;
    try {
      config = await opener.config(
        record,
        loginKeys: pending[record.id] ?? record.loginKeys,
        secret: secret,
      );
    } on WrongPasswordException {
      throw ProfileLocked(record, wrong: true);
    } on WrongRecoveryKeyException {
      throw ProfileLocked(record, wrong: true);
    } on SessionLost {
      rethrow;
    } on Object catch (e) {
      if (!record.strict) rethrow;
      // Strict: still locked; its screen says why (no network…).
      throw ProfileLocked(record, cause: e);
    }
    await sessions.openProfile(
      record,
      config,
      isDefault: true,
      newStorage: fresh.contains(record.id),
    );
    pending.remove(record.id);
    fresh.remove(record.id);
    // Opened once: the accepted keys are the profile's own now.
    if (record.loginKeys != null) {
      await profiles.put(record.copyWith(dropLoginKeys: true));
    }
    return record.id;
  });
});
