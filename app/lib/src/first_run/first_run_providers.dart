// Providers of the first run and of opening profiles at start
// (docs/ARCHITECTURE.md, section 10).

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mnemos_core/mnemos_core.dart';

import '../core/core_providers.dart';
import '../core/open_refusal.dart';
import '../core/profile_opener.dart';
import '../core/profiles.dart';
import '../core/strict_mode.dart';
import '../lock/app_lock.dart';
import '../lock/lock_providers.dart';
import '../lock/profile_lock.dart';
import '../providers.dart';
import '../security/recovery_key_state.dart' show publishedUnlistedProvider;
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
  // A first run killed after its keys.bin was published, with no other
  // profile: the router opens the wizard before the shell, so the profile
  // is finished here, before any search could recreate its storage over
  // the only MK (CRYPTO_SPEC.md 10). The listed profile leaves the wizard.
  final profiles = ref.read(profilesProvider.notifier);
  final made = <String>[];
  await finishInterrupted(support, await profiles.latest(), keys, crypto, (
    r,
  ) async {
    await listInterrupted(ref, r);
    made.add(r.id);
  });
  if (made.isNotEmpty && (await profiles.latest()).defaultId == null) {
    await profiles.setDefault(made.first);
  }
  // Folders it finished or removed: the screens search again.
  ref.invalidate(publishedUnlistedProvider);
  final list = await ref.read(profilesProvider.future);
  // Their Telegram sessions are logged out first (stage 3 review, В8).
  await cleanupOrphans(support, list, keys, telegram: telegram);
  final w = FirstRun(
    telegram: telegram,
    keys: keys,
    crypto: crypto,
    supportDir: support,
    existing: list,
    keysService: ref.watch(firstRunKeysServiceProvider),
    desktop: ref.read(platformProvider).isDesktop,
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
    flags: storage.flags,
  );
  if (newStorage) ref.read(newStorageIdsProvider).add(record.id);
  // A storage without a password: the wipe after wrong tries goes off
  // while it has none (requirements 8.5, 4.1).
  if (storage.passwordUnset) await _suspendWipeQuietly(ref);
  final profiles = ref.read(profilesProvider.notifier);
  // Known while it is closed too (the wipe, the banners). The keys it
  // logged in with go into its record until its first opening, which may
  // come after a restart (CRYPTO-4.3-f; review of 4d-2, review of PR 64,
  // Б1): its journal may stay empty, and nothing else tells its flags.
  await profiles.put(
    record.copyWith(passwordUnset: storage.passwordUnset, loginKeys: login),
  );
  // One added later becomes the current one too (the first one already
  // is); further storages of the same run are only listed (4d-2).
  if (!makeCurrent) return;
  final list = await ref.read(profilesProvider.future);
  if (list.defaultId != record.id) await profiles.setDefault(record.id);
}

/// Turns off the wipe after wrong tries: a storage without a password was
/// added (requirements 8.5: it stays off until «Защитить»). The reason is
/// kept ([AppLock.suspendWipe]): it comes back on after «Защитить»
/// ([resumeWipeIfAllowed]).
Future<void> suspendWipe(Ref ref) async {
  final lock = await ref.read(appLockProvider.future);
  // The confirmation first: LockGate drops one whose setting is off.
  if (lock.wipeArmed) await lock.suspendWipe();
  final store = ref.read(settingsStoreProvider);
  if (store.value('wipe_after_failures') == true) {
    await store.set('wipe_after_failures', false);
  }
}

/// [suspendWipe]; a failure is not a reason to lose the profile.
Future<void> _suspendWipeQuietly(Ref ref) async {
  try {
    await suspendWipe(ref);
  } on Object catch (e) {
    // The lock or the settings did not load: the wipe cannot fire then,
    // and it never fires while this profile has no password
    // (lock_providers.dart, `wipeOn`).
    debugPrint('wipe not turned off: ${e.runtimeType}');
  }
}

/// A profile finished by [finishInterrupted]: listed with its password
/// state, and the wipe goes off if it has none (requirements 8.5).
Future<void> listInterrupted(Ref ref, ProfileRecord r) async {
  final unset = r.loginKeys?.passwordUnset;
  if (unset != false) await _suspendWipeQuietly(ref);
  await ref
      .read(profilesProvider.notifier)
      .put(unset == null ? r : r.copyWith(passwordUnset: unset));
}

/// [finishInterrupted] runs once per process.
bool _interruptedChecked = false;

/// Profiles whose storage this device just created (their settings start
/// from the local values, ProfileSessions.openProfile).
final newStorageIdsProvider = Provider<Set<String>>((ref) => {});

/// The app lock closes strict profiles: their keys are wiped and their
/// work stops until the password (requirements 8.5). Followed once it is
/// loaded; the opening does not wait for it. One listener on one lock.
/// Not a part of [startupProvider]: that one is built anew after every
/// change of the list, at the next frame, and would miss a lock meanwhile.
final Provider<void> _strictLockProvider = Provider((ref) {
  final profiles = ref.read(profilesProvider.notifier);
  final container = ref.container;
  AppLock? followed;
  void onLock() {
    final l = followed;
    if (l == null || !l.locked) return;
    unawaited(() async {
      final sessions = await ref.read(sessionsProvider.future);
      await sessions.exclusive(() async {
        final list = await profiles.latest();
        if (await closeStrictProfiles(sessions, list) && ref.mounted) {
          container.invalidate(startupProvider);
        }
      });
    }());
  }

  void follow(AppLock l) {
    if (identical(l, followed)) return;
    followed?.removeListener(onLock);
    followed = l;
    l.addListener(onLock);
    onLock();
  }

  ref.onDispose(() => followed?.removeListener(onLock));
  ref.listen(appLockProvider, (_, next) {
    if (next case AsyncData(:final value)) follow(value);
  }, fireImmediately: true);
  // A profile that became strict under the lock (the password check of the
  // switch takes seconds) closes too.
  ref.listen(profilesProvider, (_, _) => onLock());
});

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
  // A first run killed after its keys.bin was published: the profile is
  // listed now (CRYPTO_SPEC.md 10).
  if (!_interruptedChecked) {
    _interruptedChecked = true;
    final keys = await ref.read(profileKeysProvider.future);
    final crypto = await ref.read(cryptoProvider.future);
    final made = <String>[];
    await finishInterrupted(
      ref.read(supportDirProvider),
      await profiles.latest(),
      keys,
      crypto,
      (r) async {
        await listInterrupted(ref, r);
        made.add(r.id);
      },
    );
    // Folders it finished or removed: the screens search again.
    ref.invalidate(publishedUnlistedProvider);
    if (made.isNotEmpty) {
      final list = await profiles.latest();
      if (list.defaultId == null) await profiles.setDefault(made.first);
      ref.invalidateSelf();
      return null;
    }
  }
  final fresh = ref.read(newStorageIdsProvider);
  final strictSecrets = ref.read(strictSecretsProvider);
  if (!ref.mounted) return null;
  ref.read(_strictLockProvider);
  // Read before the profile opens, so that the shell knows at once whether
  // to ask for its lock: no empty frame between (requirements 8.5).
  final locksRead = ref.read(profileLocksProvider.future)..ignore();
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
    try {
      await (await locksRead).load(record.id);
    } on Object {
      // The profile still opens (its work goes on); the shell keeps it
      // shut and says so.
    }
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
        // Every way here is the user's: the start of the app, a switch,
        // «Повторить», a strict profile's password.
        unattended: false,
        loginKeys: record.loginKeys,
        secret: secret,
      );
    } on WrongPasswordException {
      throw ProfileLocked(record, wrong: true);
    } on WrongRecoveryKeyException {
      throw ProfileLocked(record, wrong: true);
    } on SessionLost catch (e) {
      ref.read(diagLineProvider)(openRefusalLine(e));
      rethrow;
    } on Object catch (e) {
      // The cause itself: the screen only says that it did not open.
      ref.read(diagLineProvider)(openRefusalLine(e));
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
    fresh.remove(record.id);
    // Opened once: the accepted keys are the profile's own now.
    // On the record as it is now: its password state may have been kept
    // meanwhile (ProfileSessions.onFlagsChanged).
    if (record.loginKeys != null) {
      await profiles.updateRecord(
        record.id,
        (r) => r.copyWith(dropLoginKeys: true),
      );
    }
    return record.id;
  });
});
