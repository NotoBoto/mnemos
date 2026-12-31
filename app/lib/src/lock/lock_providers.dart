// The app lock in the app (docs/ARCHITECTURE.md 10): one [AppLock] per
// process, its settings from the store, the wipe wired to the profiles.

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';
import 'package:mnemos_ui/mnemos_ui.dart' show SettingsStore, UiPlatform;

import '../core/core_providers.dart';
import '../diag/diag_providers.dart' show appDiagProvider;
import '../first_run/first_run_providers.dart';
import '../providers.dart';
import '../security/recovery_key_state.dart'
    show StoragePasswords, readStoragePasswords;
import 'app_lock.dart';
import 'biometric.dart';
import 'local_data_wiper.dart';

/// Argon2id of the PIN; tests use a fast stand-in.
final lockHasherProvider = FutureProvider<LockHasher>(
  (ref) async => SodiumLockHasher(await ref.watch(cryptoProvider.future)),
);

/// Biometrics: Android only (decision of the user 16.12.2026).
final biometricProvider = Provider<BiometricBackend?>(
  (ref) => ref.watch(platformProvider) == UiPlatform.android
      ? const ChannelBiometric()
      : null,
);

/// Whether biometrics may be turned on (asked again when the screen opens).
final bioStatusProvider = FutureProvider.autoDispose<BioStatus>((ref) async {
  final b = ref.watch(biometricProvider);
  return b == null ? BioStatus.unsupported : b.status();
});

/// The lock, loaded. A set lock starts locked.
final appLockProvider = FutureProvider<AppLock>((ref) async {
  final crypto = await ref.watch(cryptoProvider.future);
  final store = ref.read(settingsStoreProvider);
  final lock = AppLock(
    vault: ref.watch(keyVaultProvider),
    hasher: await ref.watch(lockHasherProvider.future),
    random: crypto.randomBytes,
    // Never while a storage of the device has no password, or that is not
    // known: the wipe would destroy its only key (requirements 8.5).
    wipeOn: () =>
        store.value('wipe_after_failures') == true &&
        readStoragePasswords(ref).wipeAllowed,
    wipe: () => ref.read(localDataWiperProvider.future).then((w) async {
      await w.wipe();
      ref.invalidate(profilesProvider);
    }),
    bio: ref.watch(biometricProvider),
  );
  await lock.load();
  ref.onDispose(lock.dispose);
  return lock;
});

final localDataWiperProvider = FutureProvider<LocalDataWiper>((ref) async {
  final keys = await ref.watch(profileKeysProvider.future);
  final support = ref.watch(supportDirProvider);
  return LocalDataWiper(
    supportDir: support,
    profiles: ref.watch(profilesFileProvider),
    keys: keys,
    closeAll: () async {
      final s = await ref.read(sessionsProvider.future);
      // A running key change is not waited for: offline it never ends,
      // and the data are wiped anyway (review of PR 102, finding 1).
      await s.closeAll(keysWait: Duration.zero);
    },
    eraseDiag: () => ref
        .read(appDiagProvider)
        .erase('$support${Platform.pathSeparator}diag'),
    logOut: (id, dir) => _logOut(ref, keys.tdlibKey, dir, id),
  );
});

/// Logs [p] out of Telegram: a client on its TDLib folder, `logOut` once
/// it is known to be logged in.
Future<void> _logOut(
  Ref ref,
  Future<Uint8List> Function(String, {bool create}) tdlibKey,
  String profileDir,
  String id,
) async {
  final sessions = ref.read(telegramSessionsProvider);
  if (sessions == null) return;
  final dir = '$profileDir${Platform.pathSeparator}tdlib';
  if (!Directory(dir).existsSync()) return;
  final s = await sessions.start(dir, await tdlibKey(id));
  try {
    if (s.step is LoginStarting) {
      await s.steps
          .firstWhere((x) => x is! LoginStarting)
          .timeout(const Duration(seconds: 10));
    }
  } on Object {
    // Not known: closed without a logout.
  } finally {
    // `close` limits the logout itself and always closes the client, so
    // the files are free for deleting.
    await s.close(logOut: s.step is LoginReady);
  }
}

/// A wipe turned off only because a storage had no password
/// ([AppLock.suspendWipe]) comes back on with its N once every storage of
/// the device has one (owner's decision 1б on the review of PR 64, В5).
/// One the user turned off is never touched. Returns whether it did.
/// [passwords] is read now, like the wipe's own decision
/// ([readStoragePasswords]): a folder published a moment ago counts.
Future<bool> resumeWipeIfAllowed(
  AppLock lock,
  SettingsStore store,
  StoragePasswords Function() passwords,
) async {
  final n = lock.wipeSuspendedLimit;
  if (n == null || !passwords().wipeAllowed) return false;
  // N changed meanwhile (an import), or the lock is gone: the confirmation
  // no longer holds (LockGate drops such a one too).
  if (!lock.enabled || store.value('wipe_attempts') != n) {
    await lock.dropSuspendedWipe();
    return false;
  }
  // The setting first: LockGate drops a confirmation whose setting is off.
  if (store.value('wipe_after_failures') != true) {
    await store.set('wipe_after_failures', true);
  }
  return lock.resumeWipe();
}
