// The app lock in the app (docs/ARCHITECTURE.md 10): one [AppLock] per
// process, its settings from the store, the wipe wired to the profiles.

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';

import '../core/core_providers.dart';
import '../core/profiles.dart';
import '../first_run/first_run_providers.dart';
import '../providers.dart';
import 'app_lock.dart';
import 'local_data_wiper.dart';

/// Argon2id of the PIN; tests use a fast stand-in.
final lockHasherProvider = FutureProvider<LockHasher>(
  (ref) async => SodiumLockHasher(await ref.watch(cryptoProvider.future)),
);

/// The lock, loaded. A set lock starts locked.
final appLockProvider = FutureProvider<AppLock>((ref) async {
  final crypto = await ref.watch(cryptoProvider.future);
  final store = ref.read(settingsStoreProvider);
  final lock = AppLock(
    vault: ref.watch(keyVaultProvider),
    hasher: await ref.watch(lockHasherProvider.future),
    random: crypto.randomBytes,
    wipeAfter: () => store.value('wipe_after_failures') == true
        ? store.value('wipe_attempts')! as int
        : null,
    wipe: () => ref.read(localDataWiperProvider.future).then((w) async {
      await w.wipe();
      ref.invalidate(profilesProvider);
    }),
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
      await s.closeAll();
    },
    logOut: (p) => _logOut(ref, keys.tdlibKey, support, p),
  );
});

/// Logs [p] out of Telegram: a client on its TDLib folder, `logOut` once
/// it is known to be logged in.
Future<void> _logOut(
  Ref ref,
  Future<Uint8List> Function(String, {bool create}) tdlibKey,
  String support,
  ProfileRecord p,
) async {
  final sessions = ref.read(telegramSessionsProvider);
  if (sessions == null) return;
  final sep = Platform.pathSeparator;
  final dir = '$support${sep}profiles$sep${p.id}${sep}tdlib';
  if (!Directory(dir).existsSync()) return;
  final s = await sessions.start(dir, await tdlibKey(p.id));
  try {
    await s.steps.firstWhere((x) => x is! LoginStarting);
  } finally {
    await s.close(logOut: s.step is LoginReady);
  }
}
