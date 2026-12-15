// The app lock (requirements 8.5, CRYPTO_SPEC.md 10): a gate of the
// interface. The keys stay in the system store, so background work goes on
// while the app is locked. The PIN or app password is kept only as an
// Argon2id hash (64 MiB / 3, its own salt) in the system key store; so are
// the count of wrong tries and the pause, so deleting the settings file does
// not reset them.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:sodium/sodium_sumo.dart';

import '../core/key_vault.dart';

/// How the app is unlocked.
enum LockKind { pin, password }

/// Argon2id of a secret with a salt, off the UI thread.
abstract interface class LockHasher {
  Future<Uint8List> hash(Uint8List secret, Uint8List salt);
}

/// Argon2id13 64 MiB / 3 (CRYPTO_SPEC.md 10) in a separate isolate: the
/// interface keeps drawing while it runs (about a second on a phone).
final class SodiumLockHasher implements LockHasher {
  SodiumLockHasher(
    this.crypto, {
    this.opsLimit = 3,
    this.memLimitKiB = 64 * 1024,
  });

  final CryptoPrimitives crypto;
  final int opsLimit;
  final int memLimitKiB;

  @override
  Future<Uint8List> hash(Uint8List secret, Uint8List salt) {
    final pw = Int8List.fromList(secret);
    final s = Uint8List.fromList(salt);
    final ops = opsLimit;
    final mem = memLimitKiB * 1024;
    final sodium = crypto.sodium;
    return sodium
        .runIsolated((_, _) {
          final key = sodium.crypto.pwhash.callRaw(
            outLen: 32,
            password: pw,
            salt: s,
            opsLimit: ops,
            memLimit: mem,
            alg: CryptoPwhashAlgorithm.argon2id13,
          );
          try {
            return key.extractBytes();
          } finally {
            key.dispose();
            pw.fillRange(0, pw.length, 0);
          }
        })
        .whenComplete(() => pw.fillRange(0, pw.length, 0));
  }
}

/// The answer to an unlock try.
sealed class UnlockResult {
  const UnlockResult();
}

final class Unlocked extends UnlockResult {
  const Unlocked();
}

/// Wrong secret; [failures] in a row so far.
final class WrongSecret extends UnlockResult {
  const WrongSecret(this.failures);
  final int failures;
}

/// Too many wrong tries: try again after [remaining].
final class WaitBeforeTry extends UnlockResult {
  const WaitBeforeTry(this.remaining);
  final Duration remaining;
}

/// The local data were wiped after too many wrong tries.
final class DataWiped extends UnlockResult {
  const DataWiped();
}

/// Pause after the n-th wrong try in a row (requirements 8.5): none up to
/// 4; after 5 — 30 s, then 1, 5, 15 minutes, then 1 hour.
Duration pauseAfter(int failures) => switch (failures) {
  < 5 => Duration.zero,
  5 => const Duration(seconds: 30),
  6 => const Duration(minutes: 1),
  7 => const Duration(minutes: 5),
  8 => const Duration(minutes: 15),
  _ => const Duration(hours: 1),
};

/// A secret that may be set: a PIN of 6–12 digits, an app password of at
/// least [minPasswordLength] characters.
bool validSecret(LockKind kind, String secret) => switch (kind) {
  LockKind.pin => RegExp(r'^[0-9]{6,12}$').hasMatch(secret),
  LockKind.password => secret.runes.length >= minPasswordLength,
};

const minPasswordLength = 8;

/// The lock's state and its rules. Times are measured with a monotonic
/// stopwatch, never the wall clock: changing the clock neither shortens a
/// pause nor resets the count; a restart starts the remaining pause anew,
/// in full.
final class AppLock extends ChangeNotifier {
  AppLock({
    required this.vault,
    required this.hasher,
    required this.random,
    this.wipeAfter,
    this.wipe,
    Stopwatch Function()? stopwatch,
  }) : _stopwatch = stopwatch ?? Stopwatch.new;

  static const kindName = 'lock.kind';
  static const saltName = 'lock.salt';
  static const hashName = 'lock.hash';
  static const failuresName = 'lock.failures';
  static const pauseName = 'lock.pause_ms';

  /// Set only by [armWipe] (after the user confirmed with the secret):
  /// the setting alone (a settings file edited or imported) never turns
  /// wiping on.
  static const wipeName = 'lock.wipe_armed';

  static const _names = [
    kindName,
    saltName,
    hashName,
    failuresName,
    pauseName,
    wipeName,
  ];

  final KeyVault vault;
  final LockHasher hasher;
  final Uint8List Function(int length) random;

  /// Wrong tries in a row after which the local data are wiped (null: off,
  /// the default). Read at every wrong try (the setting may change).
  final int? Function()? wipeAfter;

  /// Wipes the local data (`LocalDataWiper.wipe`).
  final Future<void> Function()? wipe;

  final Stopwatch Function() _stopwatch;

  LockKind? _kind;
  int _failures = 0;
  Duration _pause = Duration.zero;
  Stopwatch? _pauseClock;
  bool _locked = false;
  bool _wipeArmed = false;
  bool _loaded = false;
  bool _checking = false;
  Stopwatch? _awayClock;

  /// The secret is set (the lock is on).
  bool get enabled => _kind != null;
  LockKind? get kind => _kind;
  bool get locked => _locked;
  int get failures => _failures;
  bool get checking => _checking;

  /// Wiping after wrong tries was confirmed (see [wipeName]).
  bool get wipeArmed => _wipeArmed;

  /// Wrong tries left before the data are wiped, or null when wiping is
  /// off.
  int? get triesBeforeWipe {
    final limit = wipeAfter?.call();
    if (!_wipeArmed || limit == null) return null;
    return (limit - _failures).clamp(0, limit);
  }

  /// Time left before the next try may be made.
  Duration get remainingPause {
    final c = _pauseClock;
    if (c == null) return Duration.zero;
    final left = _pause - c.elapsed;
    return left.isNegative ? Duration.zero : left;
  }

  /// Reads the state; a set lock starts locked.
  Future<void> load() async {
    final k = await vault.read(kindName);
    _kind = k == null || k.isEmpty ? null : LockKind.values[k.first];
    _failures = _int(await vault.read(failuresName));
    _wipeArmed = (await vault.read(wipeName))?.firstOrNull == 1;
    final pause = _int(await vault.read(pauseName));
    if (pause > 0) {
      _pause = Duration(milliseconds: pause);
      _pauseClock = _stopwatch()..start();
    }
    _locked = _kind != null;
    _loaded = true;
    notifyListeners();
  }

  /// Sets (or replaces) the secret. Allowed only while unlocked.
  Future<void> setSecret(LockKind kind, Uint8List secret) async {
    _requireOpen();
    try {
      if (!validSecret(kind, utf8.decode(secret, allowMalformed: true))) {
        throw ArgumentError('not a valid ${kind.name}');
      }
      final salt = random(16);
      final hash = await hasher.hash(secret, salt);
      await vault.write(saltName, salt);
      await vault.write(hashName, hash);
      await vault.write(kindName, Uint8List.fromList([kind.index]));
      await _resetFailures();
      _kind = kind;
      hash.fillRange(0, hash.length, 0);
      notifyListeners();
    } finally {
      secret.fillRange(0, secret.length, 0);
    }
  }

  /// Turns the lock off. Allowed only while unlocked.
  Future<void> remove() async {
    _requireOpen();
    for (final n in _names) {
      await vault.delete(n);
    }
    _wipeArmed = false;
    _kind = null;
    _failures = 0;
    _pause = Duration.zero;
    _pauseClock = null;
    notifyListeners();
  }

  /// Locks now (Ctrl+L, the screen going off, auto-lock).
  void lock() {
    if (_kind == null || _locked) return;
    _locked = true;
    notifyListeners();
  }

  /// Opens after a check made elsewhere (the storage password of the
  /// default profile — «Забыли PIN?»); the caller removes or replaces the
  /// secret next.
  Future<void> unlockByStoragePassword() async {
    await _resetFailures();
    _locked = false;
    notifyListeners();
  }

  /// Checks [secret]; it is zeroed when the call returns. The wrong try is
  /// counted and stored BEFORE the hash is checked, so stopping the app in
  /// the middle of a check does not avoid the count.
  Future<UnlockResult> unlock(Uint8List secret) async {
    try {
      if (_kind == null) return const Unlocked();
      if (_checking) return WrongSecret(_failures);
      final left = remainingPause;
      if (left > Duration.zero) return WaitBeforeTry(left);
      if (_pauseClock != null) {
        // The pause is over: forget it (the count stays).
        _pauseClock = null;
        _pause = Duration.zero;
        await vault.delete(pauseName);
      }
      _checking = true;
      notifyListeners();
      _failures++;
      await vault.write(failuresName, _bytes(_failures));
      final salt = await vault.read(saltName);
      final stored = await vault.read(hashName);
      if (salt == null || stored == null) {
        // The store lost the lock: never an open door — the user resets it
        // with the storage password.
        return await _wrong();
      }
      final got = await hasher.hash(secret, salt);
      final ok = _equal(got, stored);
      got.fillRange(0, got.length, 0);
      stored.fillRange(0, stored.length, 0);
      if (!ok) return await _wrong();
      await _resetFailures();
      _locked = false;
      return const Unlocked();
    } finally {
      secret.fillRange(0, secret.length, 0);
      _checking = false;
      notifyListeners();
    }
  }

  Future<UnlockResult> _wrong() async {
    final limit = wipeAfter?.call();
    if (_wipeArmed && limit != null && _failures >= limit && wipe != null) {
      await wipe!();
      for (final n in _names) {
        await vault.delete(n);
      }
      _wipeArmed = false;
      _kind = null;
      _failures = 0;
      _pause = Duration.zero;
      _pauseClock = null;
      _locked = false;
      return const DataWiped();
    }
    final pause = pauseAfter(_failures);
    if (pause > Duration.zero) {
      await vault.write(pauseName, _bytes(pause.inMilliseconds));
      _pause = pause;
      _pauseClock = _stopwatch()..start();
    }
    return WrongSecret(_failures);
  }

  Future<void> _resetFailures() async {
    _failures = 0;
    _pause = Duration.zero;
    _pauseClock = null;
    await vault.delete(failuresName);
    await vault.delete(pauseName);
  }

  /// Turns wiping on after the user typed the lock's [secret] (zeroed).
  /// False: a wrong secret (not counted: the app is open).
  Future<bool> armWipe(Uint8List secret) async {
    _requireOpen();
    try {
      if (_kind == null) return false;
      final salt = await vault.read(saltName);
      final stored = await vault.read(hashName);
      if (salt == null || stored == null) return false;
      final got = await hasher.hash(secret, salt);
      final ok = _equal(got, stored);
      got.fillRange(0, got.length, 0);
      if (!ok) return false;
      await vault.write(wipeName, Uint8List.fromList([1]));
      _wipeArmed = true;
      notifyListeners();
      return true;
    } finally {
      secret.fillRange(0, secret.length, 0);
    }
  }

  Future<void> disarmWipe() async {
    await vault.delete(wipeName);
    _wipeArmed = false;
    notifyListeners();
  }

  /// The app went to the background.
  void wentAway() {
    if (_kind == null || _locked) return;
    _awayClock = _stopwatch()..start();
  }

  /// The app came back: locks if it was away at least [after] (zero:
  /// always).
  void cameBack(Duration after) {
    final c = _awayClock;
    _awayClock = null;
    if (c == null) return;
    if (c.elapsed >= after) lock();
  }

  void _requireOpen() {
    if (!_loaded) throw StateError('load() first');
    if (_locked) throw StateError('the app is locked');
  }

  static bool _equal(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    var d = 0;
    for (var i = 0; i < a.length; i++) {
      d |= a[i] ^ b[i];
    }
    return d == 0;
  }

  static Uint8List _bytes(int v) =>
      Uint8List(8)..buffer.asByteData().setInt64(0, v);

  static int _int(Uint8List? b) => b == null || b.length != 8
      ? 0
      : b.buffer.asByteData(b.offsetInBytes).getInt64(0);
}
