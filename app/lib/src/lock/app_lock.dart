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
import 'biometric.dart';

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
    this.wipeOn,
    this.wipe,
    this.bio,
    Stopwatch Function()? stopwatch,
    DateTime Function()? now,
  }) : _stopwatch = stopwatch ?? Stopwatch.new,
       _now = now ?? DateTime.now;

  static const kindName = 'lock.kind';
  static const saltName = 'lock.salt';
  static const hashName = 'lock.hash';
  static const failuresName = 'lock.failures';
  static const pauseName = 'lock.pause_ms';

  /// Set only by [armWipe] (after the user confirmed with the secret):
  /// the setting alone (a settings file edited or imported) never turns
  /// wiping on.
  static const wipeName = 'lock.wipe_armed';

  /// The N of a confirmed wipe that [suspendWipe] turned off because a
  /// storage of the device has no password (requirements 8.5): the reason
  /// is kept, so [resumeWipe] turns it back on after «Защитить» (owner's
  /// decision 1б on the review of PR 64, В5). A wipe the user turned off
  /// has none ([disarmWipe] drops it) and never comes back by itself.
  static const wipeSuspendedName = 'lock.wipe_suspended';

  /// The N of a wipe [resumeWipe] turned back on, until the user was told
  /// («Стирание после N ошибок снова включено», [wipeResumedSeen]).
  static const wipeResumedName = 'lock.wipe_resumed';

  /// Written before a wipe starts and deleted last, after it finished
  /// (stage 3 review, B1): a wipe cut by a killed process is finished by
  /// the next [load], and no try is taken meanwhile.
  static const wipingName = 'lock.wiping';

  /// Biometrics (Android): the encrypted bio secret and its hash
  /// (CRYPTO_SPEC.md 10). The secret itself is never stored.
  static const bioIvName = 'lock.bio_iv';
  static const bioCtName = 'lock.bio_ct';
  static const bioSaltName = 'lock.bio_salt';
  static const bioHashName = 'lock.bio_hash';

  static const _bioNames = [bioIvName, bioCtName, bioSaltName, bioHashName];

  static const _names = [
    kindName,
    saltName,
    hashName,
    failuresName,
    pauseName,
    wipeName,
    wipeSuspendedName,
    wipeResumedName,
    ..._bioNames,
    // Last: deleted only once everything else is gone.
    wipingName,
  ];

  /// What opens the lock: gone before the wipe's slow work starts, so a
  /// right PIN typed after a killed wipe opens nothing.
  static const _secretNames = [kindName, saltName, hashName, ..._bioNames];

  final KeyVault vault;
  final LockHasher hasher;
  final Uint8List Function(int length) random;

  /// The setting «стирать после N ошибок» is on. Read at every wrong try;
  /// wiping also needs [armWipe], which holds N.
  final bool Function()? wipeOn;

  /// Wipes the local data (`LocalDataWiper.wipe`).
  final Future<void> Function()? wipe;

  /// Android's biometric key; null elsewhere.
  final BiometricBackend? bio;

  final Stopwatch Function() _stopwatch;
  final DateTime Function() _now;

  LockKind? _kind;
  int _failures = 0;
  Duration _pause = Duration.zero;
  Stopwatch? _pauseClock;
  bool _locked = false;
  int? _armedLimit;
  bool _loaded = false;
  bool _checking = false;
  bool _wipePending = false;
  Stopwatch? _awayClock;
  DateTime? _awayWall;

  /// The secret is set (the lock is on).
  bool get enabled => _kind != null;
  LockKind? get kind => _kind;
  bool get locked => _locked;
  int get failures => _failures;
  bool get checking => _checking;

  /// Biometrics opens the lock too (a quick way; the PIN stays).
  bool get bioEnabled => _bioEnabled && _kind != null;
  bool _bioEnabled = false;

  /// A biometric prompt is shown.
  bool get bioPending => _bioPending;
  bool _bioPending = false;

  /// Wiping after wrong tries was confirmed (see [wipeName]).
  bool get wipeArmed => _armedLimit != null;

  /// Wrong tries left before the data are wiped, or null when wiping is
  /// off.
  int? get triesBeforeWipe {
    final limit = _wipeLimit;
    if (limit == null) return null;
    return (limit - _failures).clamp(0, limit);
  }

  /// N confirmed by [armWipe], while the setting is on too (review: an
  /// imported settings file can neither turn wiping on nor lower N).
  int? get _wipeLimit {
    final n = _armedLimit;
    if (n == null || wipeOn?.call() != true) return null;
    return n;
  }

  /// The N of the confirmed wipe, or null.
  int? get wipeArmedLimit => _armedLimit;

  /// The N of a wipe turned off for a storage without a password
  /// ([wipeSuspendedName]), or null.
  int? get wipeSuspendedLimit => _suspendedLimit;
  int? _suspendedLimit;

  /// The N of a wipe turned back on that the user was not told of yet
  /// ([wipeResumedName]), or null.
  int? get wipeResumedNotice => _resumedNotice;
  int? _resumedNotice;

  /// Set after a wipe until the user has read about it ([wipeSeen]).
  bool get wiped => _wiped;
  bool _wiped = false;

  void wipeSeen() {
    _wiped = false;
    notifyListeners();
  }

  /// Set after «Забыли PIN?» took the lock off, until the user has set a
  /// new PIN or password or said «Позже» ([resetSeen]): the app is not left
  /// without a lock silently (live run 16.12.2026).
  bool get reset => _reset;
  bool _reset = false;

  void resetSeen() {
    _reset = false;
    notifyListeners();
  }

  /// Time left before the next try may be made.
  Duration get remainingPause {
    final c = _pauseClock;
    if (c == null) return Duration.zero;
    final left = _pause - c.elapsed;
    return left.isNegative ? Duration.zero : left;
  }

  /// A wipe was started and is not finished: the lock takes no try.
  bool get wipePending => _wipePending;

  /// Reads the state; a set lock starts locked. A wipe that a killed
  /// process left unfinished is finished here, before any try is taken
  /// (B1); if it fails, this throws and the lock stays closed.
  Future<void> load() async {
    if (await vault.read(wipingName) != null) {
      _wipePending = true;
      _locked = true;
      _loaded = true;
      await _finishWipe();
      return;
    }
    final k = await vault.read(kindName);
    _kind = k == null || k.isEmpty || k.first >= LockKind.values.length
        ? null
        : LockKind.values[k.first];
    // The kind lost but a hash there: still locked (review: fail closed);
    // the password field takes any text, and «Забыли PIN?» resets it.
    if (_kind == null && await vault.read(hashName) != null) {
      _kind = LockKind.password;
    }
    _failures = _int(await vault.read(failuresName));
    final armed = await vault.read(wipeName);
    _armedLimit = armed == null || armed.isEmpty ? null : _int(armed);
    if (_armedLimit == 0) _armedLimit = null;
    _suspendedLimit = _limitOf(await vault.read(wipeSuspendedName));
    _resumedNotice = _limitOf(await vault.read(wipeResumedName));
    final pause = _int(await vault.read(pauseName));
    if (pause > 0) {
      _pause = Duration(milliseconds: pause);
      _pauseClock = _stopwatch()..start();
    }
    _bioEnabled =
        bio != null &&
        await vault.read(bioHashName) != null &&
        await vault.read(bioCtName) != null;
    _locked = _kind != null;
    _loaded = true;
    notifyListeners();
  }

  /// Turns biometrics on: [secret] (the PIN or app password) confirms it,
  /// then the prompt encrypts a new random bio secret. False: a wrong
  /// secret. Throws [BioFailure] from the prompt.
  Future<bool> enableBio(Uint8List secret, BioTexts texts) async {
    _requireOpen();
    final b = bio;
    if (b == null || _kind == null) {
      secret.fillRange(0, secret.length, 0);
      return false;
    }
    if (!await _matches(secret)) return false;
    // A new key replaces the old one: the old sealed secret would not open.
    if (_bioEnabled) await disableBio();
    final bioSecret = random(32);
    final salt = random(16);
    final forHash = Uint8List.fromList(bioSecret);
    final forKey = Uint8List.fromList(bioSecret);
    Uint8List? hash;
    try {
      hash = await hasher.hash(forHash, salt);
      final sealed = await b.enroll(forKey, texts);
      await vault.write(bioIvName, sealed.iv);
      await vault.write(bioCtName, sealed.ct);
      await vault.write(bioSaltName, salt);
      await vault.write(bioHashName, hash);
      _bioEnabled = true;
      notifyListeners();
      return true;
    } finally {
      for (final b in [bioSecret, forHash, forKey, ?hash]) {
        b.fillRange(0, b.length, 0);
      }
    }
  }

  /// Turns biometrics off and deletes its key.
  Future<void> disableBio() async {
    for (final n in _bioNames) {
      await vault.delete(n);
    }
    _bioEnabled = false;
    await bio?.forget();
    notifyListeners();
  }

  /// Opens the lock by biometrics. Not counted as a wrong try: the system
  /// limits the tries itself. Throws [BioFailure]; on
  /// [BioFailureKind.invalidated] biometrics is turned off first.
  Future<UnlockResult> unlockByBio(BioTexts texts) async {
    final b = bio;
    if (!_locked) return const Unlocked();
    if (b == null || !bioEnabled || _checking || _bioPending || _wipePending) {
      throw const BioFailure(BioFailureKind.unavailable);
    }
    final iv = await vault.read(bioIvName);
    final ct = await vault.read(bioCtName);
    final salt = await vault.read(bioSaltName);
    final stored = await vault.read(bioHashName);
    if (iv == null || ct == null || salt == null || stored == null) {
      await disableBio();
      throw const BioFailure(BioFailureKind.invalidated);
    }
    // While the prompt is up the PIN path stays open: a prompt the system
    // never answers must not block it (review). Only the hash check below
    // counts as «checking».
    final Uint8List secret;
    _bioPending = true;
    notifyListeners();
    try {
      // A copy: bytes from a platform channel are read-only and could not
      // be zeroed (found on the phone 16.12.2026).
      secret = Uint8List.fromList(await b.open(iv, ct, texts));
    } on BioFailure catch (e) {
      if (e.kind == BioFailureKind.invalidated) await disableBio();
      rethrow;
    } finally {
      _bioPending = false;
      notifyListeners();
    }
    if (!_locked) {
      // The PIN opened it meanwhile.
      secret.fillRange(0, secret.length, 0);
      return const Unlocked();
    }
    // A PIN check or a wipe began while the prompt was up: never open
    // alongside it (review of PR 65).
    if (_checking || _wipePending) {
      secret.fillRange(0, secret.length, 0);
      throw const BioFailure(BioFailureKind.unavailable);
    }
    _checking = true;
    notifyListeners();
    try {
      final Uint8List got;
      try {
        got = await hasher.hash(secret, salt);
      } finally {
        secret.fillRange(0, secret.length, 0);
      }
      final ok = _equal(got, stored);
      got.fillRange(0, got.length, 0);
      if (!ok) {
        // Not the secret we sealed: the key no longer matches.
        await disableBio();
        throw const BioFailure(BioFailureKind.invalidated);
      }
      await _resetFailures();
      _locked = false;
      return const Unlocked();
    } finally {
      _checking = false;
      notifyListeners();
    }
  }

  /// [secret] is the PIN or password now set; it is zeroed.
  Future<bool> _matches(Uint8List secret) async {
    try {
      final salt = await vault.read(saltName);
      final stored = await vault.read(hashName);
      if (salt == null || stored == null) return false;
      final got = await hasher.hash(secret, salt);
      final ok = _equal(got, stored);
      got.fillRange(0, got.length, 0);
      return ok;
    } finally {
      secret.fillRange(0, secret.length, 0);
    }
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
    _bioEnabled = false;
    await _forgetBioKey();
    _armedLimit = null;
    _suspendedLimit = null;
    _resumedNotice = null;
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

  /// «Забыли PIN?»: [check] tries the storage password of the default
  /// profile. Counted like a wrong PIN (review: no free guessing) — the
  /// same pauses, the same wipe; success opens, and the caller removes or
  /// replaces the secret next.
  Future<UnlockResult> unlockByStoragePassword(
    Future<bool> Function() check,
  ) async {
    if (_checking) return WrongSecret(_failures);
    if (_wipePending) return _finishWipe();
    if (_kind == null || !_locked) return const Unlocked();
    return _counted(check, () async {
      // The forgotten PIN goes with the lock; a new one is offered.
      for (final n in _names) {
        await vault.delete(n);
      }
      _bioEnabled = false;
      await _forgetBioKey();
      _armedLimit = null;
      _kind = null;
      _pause = Duration.zero;
      _pauseClock = null;
      _reset = true;
      _locked = false;
    });
  }

  /// The current storage password or recovery key before a key change
  /// (requirements 8.5 «Экраны безопасности профиля»): counted like a
  /// wrong PIN, with the same pauses and wipe, so the screens give no free
  /// guessing either. The lock itself does not change.
  Future<UnlockResult> checkStorageSecret(Future<bool> Function() check) =>
      _counted(check, () async {});

  /// Counts the try before [check], stored, like [unlock]; [onOk] runs
  /// after a right one, with the count reset.
  Future<UnlockResult> _counted(
    Future<bool> Function() check,
    Future<void> Function() onOk,
  ) async {
    // Busy is set before the first await (stage 3 review, V1): a second call
    // made meanwhile is turned away, never checked alongside.
    if (_checking) return WrongSecret(_failures);
    if (_wipePending) return _finishWipe();
    final left = remainingPause;
    if (left > Duration.zero) return WaitBeforeTry(left);
    _checking = true;
    notifyListeners();
    try {
      await _countTry();
      final bool ok;
      try {
        ok = await check();
      } on Object {
        // Not checked (no network): the try is not held against the user.
        await _uncountTry();
        rethrow;
      }
      if (!ok) return await _wrong();
      await _resetFailures();
      await onOk();
      return const Unlocked();
    } finally {
      _checking = false;
      notifyListeners();
    }
  }

  /// Counts a try before it is checked, with the pause it earns if it is
  /// wrong (B1): a process killed during the check, or during the wipe it
  /// starts, comes back with both.
  Future<void> _countTry() async {
    // The last pause is over (the count stays).
    _pauseClock = null;
    _pause = Duration.zero;
    _failures++;
    await vault.write(failuresName, _bytes(_failures));
    final pause = pauseAfter(_failures);
    if (pause > Duration.zero) {
      await vault.write(pauseName, _bytes(pause.inMilliseconds));
    } else {
      await vault.delete(pauseName);
    }
  }

  /// The try was not checked after all (no network).
  Future<void> _uncountTry() async {
    _failures--;
    await vault.write(failuresName, _bytes(_failures));
    await vault.delete(pauseName);
  }

  /// Checks [secret]; it is zeroed when the call returns. The wrong try is
  /// counted and stored BEFORE the hash is checked, so stopping the app in
  /// the middle of a check does not avoid the count.
  Future<UnlockResult> unlock(Uint8List secret) async {
    // Everything up to `_checking = true` is synchronous (V1): a second
    // call made while this one awaits is turned away, uncounted.
    if (_checking) {
      secret.fillRange(0, secret.length, 0);
      return WrongSecret(_failures);
    }
    if (_wipePending) {
      secret.fillRange(0, secret.length, 0);
      return _finishWipe();
    }
    if (_kind == null) {
      secret.fillRange(0, secret.length, 0);
      return const Unlocked();
    }
    final left = remainingPause;
    if (left > Duration.zero) {
      secret.fillRange(0, secret.length, 0);
      return WaitBeforeTry(left);
    }
    _checking = true;
    notifyListeners();
    try {
      await _countTry();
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
    final limit = _wipeLimit;
    if (limit != null && _failures >= limit && wipe != null) {
      // The try is counted and stored (_countTry), the mark not written: a
      // process killed here comes back with the count at the limit, so the
      // next wrong try wipes; this one was never answered.
      crashPoint('lock.wipe.counted');
      return _finishWipe();
    }
    // Stored before the check (_countTry); started now.
    final pause = pauseAfter(_failures);
    if (pause > Duration.zero) {
      _pause = pause;
      _pauseClock = _stopwatch()..start();
    }
    return WrongSecret(_failures);
  }

  /// Wipes the local data (B1): the mark first, then what opens the lock,
  /// then the slow wipe, the mark last. Throws if the wipe did not finish:
  /// the mark stays, the lock stays closed and takes no try, and the next
  /// call (or start) goes on with it. Crash points `lock.wipe.*` (here and
  /// in [LocalDataWiper.wipe]); the invariant
  /// (app/test/lock/wipe_crash_test.dart): after a kill, [load] finishes
  /// the wipe before the lock takes a try, and says it was wiped.
  Future<UnlockResult> _finishWipe() async {
    final w = wipe;
    _wipePending = true;
    _locked = true;
    final wasChecking = _checking;
    _checking = true;
    notifyListeners();
    try {
      await vault.write(wipingName, Uint8List.fromList([1]));
      crashPoint('lock.wipe.marked');
      for (final n in _secretNames) {
        await vault.delete(n);
      }
      crashPoint('lock.wipe.secrets_gone');
      _bioEnabled = false;
      await _forgetBioKey();
      // A mark with nothing to wipe by is never reported as wiped.
      if (w == null) throw StateError('no wipe');
      await w();
      crashPoint('lock.wipe.data_wiped');
      for (final n in _names) {
        await vault.delete(n);
      }
      _wipePending = false;
      _armedLimit = null;
      _suspendedLimit = null;
      _resumedNotice = null;
      _wiped = true;
      _kind = null;
      _failures = 0;
      _pause = Duration.zero;
      _pauseClock = null;
      _locked = false;
      return const DataWiped();
    } finally {
      if (!wasChecking) _checking = false;
      notifyListeners();
    }
  }

  Future<void> _resetFailures() async {
    _failures = 0;
    _pause = Duration.zero;
    _pauseClock = null;
    await vault.delete(failuresName);
    await vault.delete(pauseName);
  }

  /// Turns wiping after [limit] wrong tries on after the user typed the
  /// lock's [secret] (zeroed). False: a wrong secret (not counted: the app
  /// is open).
  Future<bool> armWipe(Uint8List secret, int limit) async {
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
      if (limit < 1) return false;
      await vault.write(wipeName, _bytes(limit));
      _armedLimit = limit;
      notifyListeners();
      return true;
    } finally {
      secret.fillRange(0, secret.length, 0);
    }
  }

  /// Turns the wipe off for good: the user's choice (or the lock removed),
  /// so a wipe suspended before does not come back either.
  Future<void> disarmWipe() async {
    await vault.delete(wipeName);
    await vault.delete(wipeSuspendedName);
    _armedLimit = null;
    _suspendedLimit = null;
    notifyListeners();
  }

  /// Turns a confirmed wipe off because a storage of the device has no
  /// password, keeping its N as the reason ([wipeSuspendedName]). Its N is
  /// written before the confirmation goes: a process killed in between
  /// keeps both, and [resumeWipe] or this call again settles it.
  Future<void> suspendWipe() async {
    final n = _armedLimit;
    if (n != null) {
      await vault.write(wipeSuspendedName, _bytes(n));
      _suspendedLimit = n;
    }
    await vault.delete(wipeName);
    _armedLimit = null;
    notifyListeners();
  }

  /// Turns a suspended wipe back on with its N, confirmed earlier with the
  /// secret ([armWipe]); the notice is written before the reason goes, so
  /// a killed process still tells it. False when none was suspended.
  Future<bool> resumeWipe() async {
    final n = _suspendedLimit;
    if (n == null) return false;
    await vault.write(wipeName, _bytes(n));
    _armedLimit = n;
    await vault.write(wipeResumedName, _bytes(n));
    _resumedNotice = n;
    await vault.delete(wipeSuspendedName);
    _suspendedLimit = null;
    notifyListeners();
    return true;
  }

  /// Forgets a suspended wipe without turning it on (its N no longer
  /// matches the setting).
  Future<void> dropSuspendedWipe() async {
    await vault.delete(wipeSuspendedName);
    _suspendedLimit = null;
    notifyListeners();
  }

  /// The user was told the wipe is back on. Forgotten in memory first: a
  /// slow store must not let the hint be shown twice meanwhile.
  Future<void> wipeResumedSeen() async {
    _resumedNotice = null;
    notifyListeners();
    await vault.delete(wipeResumedName);
  }

  /// The app went to the background.
  void wentAway() {
    if (_kind == null || _locked) return;
    _awayClock = _stopwatch()..start();
    _awayWall = _now();
  }

  /// The app came back: locks if it was away at least [after] (zero:
  /// always).
  void cameBack(Duration after) {
    final c = _awayClock;
    final wall = _awayWall;
    _awayClock = null;
    _awayWall = null;
    if (c == null) return;
    // The monotonic clock may stop in deep sleep (Android): the wall clock
    // counts too. Moving the clock can then only lock earlier (review).
    var away = c.elapsed;
    if (wall != null) {
      final w = _now().difference(wall);
      if (w > away) away = w;
    }
    if (away >= after) lock();
  }

  Future<void> _forgetBioKey() async {
    try {
      await bio?.forget();
    } on Object {
      // The Keystore key is useless without the names just deleted.
    }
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

  /// A stored N, or null when absent or not positive.
  static int? _limitOf(Uint8List? b) {
    final n = _int(b);
    return n > 0 ? n : null;
  }
}
