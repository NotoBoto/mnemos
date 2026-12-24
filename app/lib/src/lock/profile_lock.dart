// The lock of one profile by its own PIN or password (requirements 8.5
// «Замок профиля»; the user's decision of 17.12.2026, notes question 11):
// a gate of the interface only. The profile's keys stay on the device and
// its background work goes on; the profile is asked for when it is
// switched to, at start and after the app lock. Wrong tries count with the
// app lock's (the same pauses and wipe). Forgotten: the profile's storage
// password removes it.

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/core_providers.dart';
import '../core/key_vault.dart';
import '../core/profile_keys.dart';
import 'app_lock.dart';
import '../providers.dart' show popupTrackerProvider;
import 'lock_providers.dart';

/// The profile locks of the device: their Argon2id hashes in the vault
/// under the profile's prefix (so deleting the profile deletes them), and
/// which profiles are open now (in memory only).
final class ProfileLocks extends ChangeNotifier {
  ProfileLocks({
    required this.vault,
    required this.hasher,
    required this.random,
  });

  final KeyVault vault;

  /// Needed only to set or check a lock: reading which profiles are
  /// locked needs nothing but the vault (the gate is up at once).
  final Future<LockHasher> Function() hasher;
  final Future<Uint8List> Function(int n) random;

  static String kindName(String id) => '${ProfileKeyStore.prefix(id)}lock.kind';
  static String saltName(String id) => '${ProfileKeyStore.prefix(id)}lock.salt';
  static String hashName(String id) => '${ProfileKeyStore.prefix(id)}lock.hash';

  final Map<String, LockKind?> _kinds = {};
  final Set<String> _open = {};

  /// Reads the lock of [id] (once; [set] and [remove] keep it current).
  Future<LockKind?> load(String id) async {
    if (_kinds.containsKey(id)) return _kinds[id];
    final k = await vault.read(kindName(id));
    var kind = k == null || k.isEmpty || k[0] >= LockKind.values.length
        ? null
        : LockKind.values[k[0]];
    // The kind lost but a hash there: still locked, as the app lock
    // (fail closed; stage 3 review). The password field takes any text;
    // the profile's storage password removes a forgotten lock.
    if (kind == null && await vault.read(hashName(id)) != null) {
      kind = LockKind.password;
    }
    _kinds[id] = kind;
    return kind;
  }

  /// Null: no lock (or not read yet).
  LockKind? kindOf(String id) => _kinds[id];

  /// Whether the lock of [id] was read.
  bool known(String id) => _kinds.containsKey(id);

  /// Has a lock and is not open now.
  bool locked(String id) => _kinds[id] != null && !_open.contains(id);

  /// Sets [id]'s lock to [secret] (wiped); the profile stays open.
  Future<void> set(String id, LockKind kind, Uint8List secret) async {
    try {
      if (!validSecret(kind, utf8.decode(secret, allowMalformed: true))) {
        throw ArgumentError('not a valid ${kind.name}');
      }
      final salt = await random(16);
      final hash = await (await hasher()).hash(secret, salt);
      await vault.write(saltName(id), salt);
      await vault.write(hashName(id), hash);
      await vault.write(kindName(id), Uint8List.fromList([kind.index]));
      hash.fillRange(0, hash.length, 0);
      _kinds[id] = kind;
      _open.add(id);
      notifyListeners();
    } finally {
      secret.fillRange(0, secret.length, 0);
    }
  }

  /// Turns [id]'s lock off.
  Future<void> remove(String id) async {
    await vault.delete(kindName(id));
    await vault.delete(saltName(id));
    await vault.delete(hashName(id));
    _kinds[id] = null;
    notifyListeners();
  }

  /// Whether [secret] (wiped) is [id]'s PIN or password. Nothing changes.
  Future<bool> matches(String id, Uint8List secret) async {
    Uint8List? want;
    Uint8List? got;
    try {
      final salt = await vault.read(saltName(id));
      want = await vault.read(hashName(id));
      if (salt == null || want == null) return false;
      got = await (await hasher()).hash(secret, salt);
      return _same(got, want);
    } finally {
      secret.fillRange(0, secret.length, 0);
      want?.fillRange(0, want.length, 0);
      got?.fillRange(0, got.length, 0);
    }
  }

  /// [id] was opened (its PIN, or its lock just set or removed).
  void opened(String id) {
    if (_open.add(id)) notifyListeners();
  }

  /// Every profile lock closes (the app locked, a switch). True when one
  /// that was open closed.
  bool lockAll() {
    if (_open.isEmpty) return false;
    _open.clear();
    notifyListeners();
    return true;
  }

  static bool _same(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    var d = 0;
    for (var i = 0; i < a.length; i++) {
      d |= a[i] ^ b[i];
    }
    return d == 0;
  }
}

/// The profile locks, closed again by the app lock and by every switch.
/// Only the vault is read to start: the gate does not wait for crypto.
/// Not retried by itself (the opening waits for it): «Повторить».
final profileLocksProvider = FutureProvider<ProfileLocks>(
  retry: (_, _) => null,
  (ref) async {
    final locks = ProfileLocks(
      vault: ref.watch(keyVaultProvider),
      hasher: () => ref.read(lockHasherProvider.future),
      random: (n) async =>
          (await ref.read(cryptoProvider.future)).randomBytes(n),
    );
    ref.onDispose(locks.dispose);
    // Closed: popups opened over the profile's content go too (review).
    void closeAll() {
      if (!locks.lockAll()) return;
      final popups = ref.read(popupTrackerProvider);
      while (popups.open && popups.closeTop()) {}
    }

    AppLock? followed;
    void onLock() {
      if (followed?.locked ?? false) closeAll();
    }

    // Followed before anything is awaited: nothing is missed meanwhile.
    ref.listen(appLockProvider, (_, next) {
      if (next case AsyncData(:final value)) {
        if (identical(value, followed)) return;
        followed?.removeListener(onLock);
        followed = value..addListener(onLock);
      }
    }, fireImmediately: true);
    ref.onDispose(() => followed?.removeListener(onLock));
    // Asked again at every switch (requirements 8.5).
    ref.listen(profilesProvider, (prev, next) {
      final now = next.value;
      if (now == null) return;
      if (prev?.value?.defaultId != now.defaultId) closeAll();
      for (final p in now.profiles) {
        if (locks.kindOf(p.id) == null) locks.load(p.id).ignore();
      }
    });
    final list = await ref.read(profilesFileProvider).read();
    for (final p in list.profiles) {
      await locks.load(p.id);
    }
    return locks;
  },
);
