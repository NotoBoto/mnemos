// The app lock (requirements 8.5, CRYPTO_SPEC.md 10, CRYPTO-10-a).
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/lock/app_lock.dart';
import 'package:mnemos/src/lock/biometric.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:sodium/sodium_sumo.dart';

import 'fake_bio.dart';
import 'fake_hasher.dart';

/// A stopwatch the test moves by hand (the lock never reads the clock).
final class _Clock {
  Duration now = Duration.zero;
  Stopwatch make() => _FakeStopwatch(this);
}

final class _FakeStopwatch implements Stopwatch {
  _FakeStopwatch(this.clock);
  final _Clock clock;
  Duration? _start;
  @override
  void start() => _start ??= clock.now;
  @override
  Duration get elapsed => _start == null ? Duration.zero : clock.now - _start!;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

Uint8List _b(String s) => Uint8List.fromList(utf8.encode(s));

void main() {
  late MemoryKeyVault vault;
  late FakeHasher hasher;
  late _Clock clock;
  var r = 0;

  var wall = DateTime(2026, 12, 16);
  AppLock make({
    bool wipeOn = false,
    Future<void> Function()? wipe,
    BiometricBackend? bio,
  }) => AppLock(
    vault: vault,
    hasher: hasher,
    random: (n) => Uint8List.fromList(List.filled(n, ++r)),
    wipeOn: () => wipeOn,
    wipe: wipe,
    bio: bio,
    stopwatch: clock.make,
    now: () => wall,
  );

  setUp(() {
    vault = MemoryKeyVault();
    hasher = FakeHasher();
    clock = _Clock();
  });

  test('only a hash with its own salt is stored, never the PIN '
      '(CRYPTO-10-a)', () async {
    final lock = make();
    await lock.load();
    expect(lock.enabled, isFalse);
    final pin = _b('246810');
    await lock.setSecret(LockKind.pin, pin);
    expect(pin.every((b) => b == 0), isTrue, reason: 'zeroed');
    expect(lock.enabled, isTrue);
    expect(
      vault.values.keys,
      containsAll([AppLock.hashName, AppLock.saltName]),
    );
    for (final v in vault.values.values) {
      expect(utf8.decode(v, allowMalformed: true), isNot(contains('246810')));
    }
    // A new secret gets a new salt.
    final salt = vault.values[AppLock.saltName]!;
    await lock.setSecret(LockKind.pin, _b('135790'));
    expect(vault.values[AppLock.saltName], isNot(salt));
  });

  test('a PIN is 6–12 digits; an app password at least 8 characters', () {
    expect(validSecret(LockKind.pin, '12345'), isFalse);
    expect(validSecret(LockKind.pin, '123456'), isTrue);
    expect(validSecret(LockKind.pin, '123456789012'), isTrue);
    expect(validSecret(LockKind.pin, '1234567890123'), isFalse);
    expect(validSecret(LockKind.pin, '12345a'), isFalse);
    expect(validSecret(LockKind.password, 'пароль1'), isFalse);
    expect(validSecret(LockKind.password, 'пароль12'), isTrue);
  });

  test('a set lock starts locked; the right PIN opens; a wrong one is '
      'counted', () async {
    final first = make();
    await first.load();
    await first.setSecret(LockKind.pin, _b('246810'));
    final lock = make();
    await lock.load();
    expect(lock.locked, isTrue);
    expect(await lock.unlock(_b('000000')), isA<WrongSecret>());
    expect(lock.failures, 1);
    expect(lock.locked, isTrue);
    expect(await lock.unlock(_b('246810')), isA<Unlocked>());
    expect(lock.locked, isFalse);
    expect(lock.failures, 0);
    expect(vault.values.containsKey(AppLock.failuresName), isFalse);
  });

  test('pauses after 5 wrong tries: 30 s, 1, 5, 15 min, then 1 h; no '
      'check at all during a pause', () {
    expect(pauseAfter(4), Duration.zero);
    expect(pauseAfter(5), const Duration(seconds: 30));
    expect(pauseAfter(6), const Duration(minutes: 1));
    expect(pauseAfter(7), const Duration(minutes: 5));
    expect(pauseAfter(8), const Duration(minutes: 15));
    expect(pauseAfter(9), const Duration(hours: 1));
    expect(pauseAfter(30), const Duration(hours: 1));
  });

  test('the count and the pause survive a restart and ignore the clock; '
      'a restart starts the pause anew in full', () async {
    final a = make();
    await a.load();
    await a.setSecret(LockKind.pin, _b('246810'));
    a.lock();
    for (var i = 0; i < 5; i++) {
      await a.unlock(_b('111111'));
    }
    expect(a.failures, 5);
    final calls = hasher.calls;
    final w = await a.unlock(_b('246810'));
    expect(w, isA<WaitBeforeTry>());
    expect(hasher.calls, calls, reason: 'nothing is checked in a pause');

    clock.now += const Duration(seconds: 20);
    // Restart: the stored state is read again, with a new stopwatch.
    final b = make();
    await b.load();
    expect(b.failures, 5);
    expect(b.remainingPause, const Duration(seconds: 30));
    clock.now += const Duration(seconds: 29);
    expect(await b.unlock(_b('246810')), isA<WaitBeforeTry>());
    clock.now += const Duration(seconds: 1);
    expect(await b.unlock(_b('111111')), isA<WrongSecret>());
    expect(b.failures, 6);
    expect(b.remainingPause, const Duration(minutes: 1));
  });

  test('a wrong try is stored before the check: stopping the app during '
      'it does not avoid the count', () async {
    final lock = make();
    await lock.load();
    await lock.setSecret(LockKind.pin, _b('246810'));
    lock.lock();
    final slow = _BlockingHasher(hasher);
    final l2 = AppLock(
      vault: vault,
      hasher: slow,
      random: (n) => Uint8List(n),
      stopwatch: clock.make,
    );
    await l2.load();
    final pending = l2.unlock(_b('111111'));
    await slow.started.future;
    expect(AppLockTestPeek.failures(vault), 1, reason: 'before the hash');
    slow.release();
    await pending;
  });

  test(
    'review of PR 64, В5 (decision 1б): a wipe suspended for a storage '
    'without a password keeps its N across a restart and comes back with a '
    'notice; one the user turned off, or a removed lock, keeps nothing',
    () async {
      final lock = make(wipeOn: true);
      await lock.load();
      await lock.setSecret(LockKind.pin, _b('246810'));
      expect(await lock.resumeWipe(), isFalse, reason: 'nothing suspended');
      expect(await lock.armWipe(_b('246810'), 7), isTrue);
      await lock.suspendWipe();
      expect(lock.wipeArmed, isFalse);
      expect(lock.triesBeforeWipe, isNull);
      expect(lock.wipeSuspendedLimit, 7);
      // A restart.
      final again = make(wipeOn: true);
      await again.load();
      expect(again.wipeArmed, isFalse);
      expect(again.wipeSuspendedLimit, 7);
      expect(await again.resumeWipe(), isTrue);
      expect(again.wipeArmedLimit, 7);
      expect(again.triesBeforeWipe, 7);
      expect(again.wipeSuspendedLimit, isNull);
      expect(again.wipeResumedNotice, 7);
      final third = make(wipeOn: true);
      await third.load();
      expect(third.wipeResumedNotice, 7, reason: 'told after a restart too');
      await third.wipeResumedSeen();
      expect(third.wipeResumedNotice, isNull);
      expect(vault.values.keys, isNot(contains(AppLock.wipeResumedName)));
      // The user turns it off: no reason is left to bring it back.
      await third.suspendWipe();
      expect(third.wipeSuspendedLimit, 7);
      await third.disarmWipe();
      expect(third.wipeSuspendedLimit, isNull);
      expect(await third.resumeWipe(), isFalse);
      // Removing the lock forgets a suspended one too.
      expect(await third.unlock(_b('246810')), isA<Unlocked>());
      expect(await third.armWipe(_b('246810'), 7), isTrue);
      await third.suspendWipe();
      await third.remove();
      expect(third.wipeSuspendedLimit, isNull);
      expect(vault.values, isEmpty);
    },
  );

  test('wipe after N wrong tries in a row: only when on, only at N; a right '
      'PIN in between starts the count again', () async {
    var wiped = 0;
    final lock = make(wipeOn: true, wipe: () async => wiped++);
    await lock.load();
    await lock.setSecret(LockKind.pin, _b('246810'));
    expect(await lock.armWipe(_b('000000'), 5), isFalse);
    expect(lock.wipeArmed, isFalse);
    expect(await lock.armWipe(_b('246810'), 5), isTrue);
    expect(lock.triesBeforeWipe, 5);
    lock.lock();
    for (var i = 0; i < 4; i++) {
      await lock.unlock(_b('111111'));
    }
    expect(await lock.unlock(_b('246810')), isA<Unlocked>());
    lock.lock();
    for (var i = 0; i < 4; i++) {
      expect(await lock.unlock(_b('111111')), isA<WrongSecret>());
    }
    expect(wiped, 0);
    expect(await lock.unlock(_b('111111')), isA<DataWiped>());
    expect(wiped, 1);
    expect(lock.enabled, isFalse);
    expect(lock.wiped, isTrue, reason: 'the user is told');
    expect(vault.values, isEmpty);

    // Off: never wiped, however many tries.
    final off = make(wipe: () async => wiped++);
    await off.load();
    await off.setSecret(LockKind.pin, _b('246810'));
    off.lock();
    for (var i = 0; i < 25; i++) {
      clock.now += const Duration(hours: 2);
      await off.unlock(_b('111111'));
    }
    expect(wiped, 1);
  });

  test('the setting alone (an edited or imported settings file) never '
      'wipes: only a confirmation with the secret arms it', () async {
    var wiped = 0;
    final lock = make(wipeOn: true, wipe: () async => wiped++);
    await lock.load();
    await lock.setSecret(LockKind.pin, _b('246810'));
    lock.lock();
    for (var i = 0; i < 12; i++) {
      clock.now += const Duration(hours: 2);
      expect(await lock.unlock(_b('111111')), isA<WrongSecret>());
    }
    expect(wiped, 0);
    expect(lock.triesBeforeWipe, isNull);
  });

  test('the wipe counts with the confirmed N and needs the setting on; '
      '«Забыли PIN?» tries count too', () async {
    var wiped = 0;
    var on = true;
    final lock = AppLock(
      vault: vault,
      hasher: hasher,
      random: (n) => Uint8List.fromList(List.filled(n, ++r)),
      wipeOn: () => on,
      wipe: () async => wiped++,
      stopwatch: clock.make,
    );
    await lock.load();
    await lock.setSecret(LockKind.pin, _b('246810'));
    expect(await lock.armWipe(_b('246810'), 6), isTrue);
    expect(lock.wipeArmedLimit, 6);
    lock.lock();
    on = false;
    for (var i = 0; i < 8; i++) {
      clock.now += const Duration(hours: 2);
      await lock.unlock(_b('111111'));
    }
    expect(wiped, 0, reason: 'the setting is off');
    on = true;
    expect(lock.triesBeforeWipe, 0);
    clock.now += const Duration(hours: 2);
    expect(
      await lock.unlockByStoragePassword(() async => false),
      isA<DataWiped>(),
    );
    expect(wiped, 1);
  });

  test('«Забыли PIN?»: counted before the check, paused like a PIN; a '
      'check that fails (no network) is not held against the user', () async {
    final lock = make();
    await lock.load();
    await lock.setSecret(LockKind.pin, _b('246810'));
    lock.lock();
    for (var i = 0; i < 5; i++) {
      expect(
        await lock.unlockByStoragePassword(() async => false),
        isA<WrongSecret>(),
      );
    }
    expect(
      await lock.unlockByStoragePassword(() async => true),
      isA<WaitBeforeTry>(),
    );
    clock.now += const Duration(seconds: 30);
    await expectLater(
      lock.unlockByStoragePassword(() async => throw TimeoutException('x')),
      throwsA(isA<TimeoutException>()),
    );
    expect(lock.failures, 5);
    expect(
      await lock.unlockByStoragePassword(() async => true),
      isA<Unlocked>(),
    );
    expect(lock.locked, isFalse);
    expect(lock.failures, 0);
    expect(lock.enabled, isFalse, reason: 'the forgotten PIN is gone');
    expect(lock.reset, isTrue, reason: 'a new PIN is offered');
    final again = make();
    await again.load();
    expect(again.enabled, isFalse, reason: 'gone from the vault too');
    lock.resetSeen();
    expect(lock.reset, isFalse);
  });

  test(
    'a lost kind with the hash still there stays locked (fail closed)',
    () async {
      final lock = make();
      await lock.load();
      await lock.setSecret(LockKind.pin, _b('246810'));
      await vault.delete(AppLock.kindName);
      final again = make();
      await again.load();
      expect(again.locked, isTrue);
      expect(await again.unlock(_b('246810')), isA<Unlocked>());
    },
  );

  test('auto-lock counts deep sleep: the wall clock when the monotonic one '
      'stood still', () async {
    final lock = make();
    await lock.load();
    await lock.setSecret(LockKind.pin, _b('246810'));
    lock.wentAway();
    wall = wall.add(const Duration(hours: 2));
    clock.now += const Duration(seconds: 3);
    lock.cameBack(const Duration(minutes: 5));
    expect(lock.locked, isTrue);
  });

  test('auto-lock: after the chosen time away; zero — at once', () async {
    final lock = make();
    await lock.load();
    await lock.setSecret(LockKind.pin, _b('246810'));
    lock
      ..wentAway()
      ..cameBack(const Duration(minutes: 5));
    expect(lock.locked, isFalse);
    lock.wentAway();
    clock.now += const Duration(minutes: 5);
    lock.cameBack(const Duration(minutes: 5));
    expect(lock.locked, isTrue);
    expect(await lock.unlock(_b('246810')), isA<Unlocked>());
    lock
      ..wentAway()
      ..cameBack(Duration.zero);
    expect(lock.locked, isTrue);
  });

  test('settings of the lock change only while it is open', () async {
    final lock = make();
    await lock.load();
    await lock.setSecret(LockKind.pin, _b('246810'));
    lock.lock();
    expect(() => lock.remove(), throwsStateError);
    expect(() => lock.setSecret(LockKind.pin, _b('135790')), throwsStateError);
  });

  test('B1: a wipe cut by a killed process is finished at the next start '
      'before any try; the right PIN no longer opens', () async {
    // The first run: the wipe hangs (the process is killed in the logout).
    final hung = Completer<void>();
    final a = make(wipeOn: true, wipe: () => hung.future);
    await a.load();
    await a.setSecret(LockKind.pin, _b('246810'));
    expect(await a.armWipe(_b('246810'), 5), isTrue);
    a.lock();
    for (var i = 0; i < 4; i++) {
      clock.now += const Duration(hours: 2);
      await a.unlock(_b('111111'));
    }
    clock.now += const Duration(hours: 2);
    unawaited(a.unlock(_b('111111')));
    await pumpEventQueue();
    expect(a.wipePending, isTrue);
    // Already gone: what opens the lock; still there: the mark and the
    // count.
    expect(vault.values.containsKey(AppLock.wipingName), isTrue);
    expect(vault.values.containsKey(AppLock.hashName), isFalse);
    expect(vault.values.containsKey(AppLock.kindName), isFalse);
    // A try meanwhile is not checked.
    final calls = hasher.calls;
    expect(await a.unlock(_b('246810')), isA<WrongSecret>());
    expect(hasher.calls, calls);

    // Restart: load finishes the wipe first.
    var wiped = 0;
    final b = make(wipeOn: true, wipe: () async => wiped++);
    await b.load();
    expect(wiped, 1);
    expect(b.wiped, isTrue, reason: 'the user is told');
    expect(b.wipePending, isFalse);
    expect(b.locked, isFalse);
    expect(b.enabled, isFalse);
    expect(vault.values, isEmpty);
  });

  test('B1: a wipe that fails leaves the mark: the lock stays closed, takes '
      'no try, and the next start tries again', () async {
    vault.values[AppLock.wipingName] = Uint8List.fromList([1]);
    vault.values[AppLock.failuresName] = Uint8List(8);
    final a = make(wipeOn: true, wipe: () async => throw StateError('x'));
    await expectLater(a.load(), throwsStateError);
    expect(a.locked, isTrue);
    expect(a.wipePending, isTrue);
    expect(vault.values.containsKey(AppLock.wipingName), isTrue);
    await expectLater(
      a.unlockByStoragePassword(() async => true),
      throwsStateError,
    );
    expect(a.locked, isTrue);
    var wiped = 0;
    final b = make(wipeOn: true, wipe: () async => wiped++);
    await b.load();
    expect(wiped, 1);
    expect(vault.values, isEmpty);
  });

  test(
    'B1: a mark with no wipe to finish it is never reported as wiped',
    () async {
      vault.values[AppLock.wipingName] = Uint8List.fromList([1]);
      final a = make();
      await expectLater(a.load(), throwsStateError);
      expect(a.locked, isTrue);
      expect(a.wiped, isFalse);
      expect(vault.values.containsKey(AppLock.wipingName), isTrue);
    },
  );

  test('B1: the pause a try earns is stored before the check', () async {
    final a = make();
    await a.load();
    await a.setSecret(LockKind.pin, _b('246810'));
    a.lock();
    for (var i = 0; i < 4; i++) {
      await a.unlock(_b('111111'));
    }
    expect(vault.values.containsKey(AppLock.pauseName), isFalse);
    final slow = _BlockingHasher(hasher);
    final b = AppLock(
      vault: vault,
      hasher: slow,
      random: (n) => Uint8List(n),
      stopwatch: clock.make,
    );
    await b.load();
    final pending = b.unlock(_b('111111'));
    await slow.started.future;
    // Killed here: the next start waits 30 s.
    final c = make();
    await c.load();
    expect(c.failures, 5);
    expect(c.remainingPause, const Duration(seconds: 30));
    slow.release();
    expect(await pending, isA<WrongSecret>());
    // A right one removes it.
    clock.now += const Duration(seconds: 30);
    final d = make();
    await d.load();
    clock.now += const Duration(seconds: 30);
    expect(await d.unlock(_b('246810')), isA<Unlocked>());
    expect(vault.values.containsKey(AppLock.pauseName), isFalse);
  });

  test('V1: tries made while one is checked are turned away uncounted, '
      'also right after a pause', () async {
    final a = make();
    await a.load();
    await a.setSecret(LockKind.pin, _b('246810'));
    a.lock();
    for (var i = 0; i < 5; i++) {
      await a.unlock(_b('111111'));
    }
    expect(a.failures, 5);
    clock.now += const Duration(seconds: 30);
    final slow = _CountingGate(hasher);
    final b = AppLock(
      vault: vault,
      hasher: slow,
      random: (n) => Uint8List(n),
      stopwatch: clock.make,
    );
    await b.load();
    clock.now += const Duration(seconds: 30);
    // Three quick tries in a row (a USB keyboard), not awaited.
    final first = b.unlock(_b('111111'));
    final second = b.unlock(_b('222222'));
    final third = b.unlock(_b('333333'));
    expect(await second, isA<WrongSecret>());
    expect(await third, isA<WrongSecret>());
    await pumpEventQueue();
    expect(slow.calls, 1, reason: 'one check at a time');
    slow.release();
    expect(await first, isA<WrongSecret>());
    expect(b.failures, 6);
    expect(b.remainingPause, const Duration(minutes: 1));
    // The same for «Забыли PIN?».
    clock.now += const Duration(minutes: 1);
    final gate = Completer<bool>();
    var checks = 0;
    final x = b.unlockByStoragePassword(() {
      checks++;
      return gate.future;
    });
    final y = b.unlockByStoragePassword(() async {
      checks++;
      return true;
    });
    expect(await y, isA<WrongSecret>());
    gate.complete(false);
    expect(await x, isA<WrongSecret>());
    expect(checks, 1);
  });

  test('Argon2id 64 MiB / 3 runs in another isolate and gives the same '
      'hash for the same secret and salt', () async {
    final crypto = CryptoPrimitives(await SodiumSumoInit.init());
    final h = SodiumLockHasher(crypto, opsLimit: 1, memLimitKiB: 8);
    final salt = Uint8List(16)..[0] = 1;
    final a = await h.hash(_b('246810'), salt);
    final b = await h.hash(_b('246810'), salt);
    final c = await h.hash(_b('246811'), salt);
    expect(a, hasLength(32));
    expect(a, b);
    expect(a, isNot(c));
    expect(SodiumLockHasher(crypto).memLimitKiB, 64 * 1024);
    expect(SodiumLockHasher(crypto).opsLimit, 3);
  });
  const texts = (title: 'Mnemos', cancel: 'PIN');

  group('biometrics (Android, CRYPTO_SPEC.md 10)', () {
    test('turned on only with the right PIN; opens by decrypting the bio '
        'secret; not counted as a wrong PIN', () async {
      final bio = FakeBio();
      final lock = make(bio: bio);
      await lock.load();
      await lock.setSecret(LockKind.pin, _b('246810'));
      expect(await lock.enableBio(_b('111111'), texts), isFalse);
      expect(lock.bioEnabled, isFalse);
      expect(bio.prompts, 0, reason: 'no prompt without the PIN');
      expect(await lock.enableBio(_b('246810'), texts), isTrue);
      expect(lock.bioEnabled, isTrue);
      // The secret itself is never stored, only sealed and hashed.
      expect(
        vault.values.keys,
        containsAll(<String>[AppLock.bioCtName, AppLock.bioHashName]),
      );
      lock.lock();
      await lock.unlock(_b('111111'));
      expect(lock.failures, 1);
      expect(await lock.unlockByBio(texts), isA<Unlocked>());
      expect(lock.locked, isFalse);
      expect(lock.failures, 0);
      final again = make(bio: bio);
      await again.load();
      expect(again.bioEnabled, isTrue, reason: 'kept across starts');
    });

    test('«Отмена» or a locked sensor: still locked, biometrics stays on, '
        'nothing counted', () async {
      final bio = FakeBio();
      final lock = make(bio: bio);
      await lock.load();
      await lock.setSecret(LockKind.pin, _b('246810'));
      await lock.enableBio(_b('246810'), texts);
      lock.lock();
      for (final kind in [BioFailureKind.cancel, BioFailureKind.lockout]) {
        bio.next = kind;
        await expectLater(
          lock.unlockByBio(texts),
          throwsA(isA<BioFailure>().having((e) => e.kind, 'kind', kind)),
        );
        expect(lock.locked, isTrue);
        expect(lock.bioEnabled, isTrue);
        expect(lock.failures, 0);
      }
    });

    test('a new fingerprint in the system (the key is invalidated): '
        'biometrics turns off and its data go; the PIN still opens', () async {
      final bio = FakeBio();
      final lock = make(bio: bio);
      await lock.load();
      await lock.setSecret(LockKind.pin, _b('246810'));
      await lock.enableBio(_b('246810'), texts);
      lock.lock();
      bio.key = null; // KeyPermanentlyInvalidatedException
      await expectLater(
        lock.unlockByBio(texts),
        throwsA(
          isA<BioFailure>().having(
            (e) => e.kind,
            'kind',
            BioFailureKind.invalidated,
          ),
        ),
      );
      expect(lock.bioEnabled, isFalse);
      expect(vault.values.keys, isNot(contains(AppLock.bioCtName)));
      expect(lock.locked, isTrue);
      expect(await lock.unlock(_b('246810')), isA<Unlocked>());
    });

    test('a prompt the system never answers does not block the PIN '
        '(review)', () async {
      final bio = FakeBio();
      final lock = make(bio: bio);
      await lock.load();
      await lock.setSecret(LockKind.pin, _b('246810'));
      await lock.enableBio(_b('246810'), texts);
      lock.lock();
      bio.hold = Completer();
      final pending = lock.unlockByBio(texts);
      await Future<void>.delayed(Duration.zero);
      expect(lock.bioPending, isTrue);
      expect(lock.checking, isFalse);
      expect(await lock.unlock(_b('246810')), isA<Unlocked>());
      bio.hold!.complete();
      expect(await pending, isA<Unlocked>());
      expect(lock.bioPending, isFalse);
    });

    test('a finger that answers after a PIN check or a wipe began does not '
        'open (review of PR 65)', () async {
      final bio = FakeBio();
      final hung = Completer<void>();
      final lock = make(wipeOn: true, wipe: () => hung.future, bio: bio);
      await lock.load();
      await lock.setSecret(LockKind.pin, _b('246810'));
      await lock.enableBio(_b('246810'), texts);
      expect(await lock.armWipe(_b('246810'), 5), isTrue);
      lock.lock();
      for (var i = 0; i < 4; i++) {
        clock.now += const Duration(hours: 2);
        await lock.unlock(_b('111111'));
      }
      clock.now += const Duration(hours: 2);
      bio.hold = Completer();
      final byBio = lock.unlockByBio(texts);
      await pumpEventQueue();
      // The last wrong PIN starts the wipe while the prompt is up.
      unawaited(lock.unlock(_b('111111')));
      await pumpEventQueue();
      expect(lock.wipePending, isTrue);
      bio.hold!.complete();
      await expectLater(byBio, throwsA(isA<BioFailure>()));
      expect(lock.locked, isTrue);
      expect(lock.checking, isTrue, reason: 'the wipe still holds it');
      // «Забыли PIN?» meanwhile does not start a second wipe.
      expect(
        await lock.unlockByStoragePassword(() async => true),
        isA<WrongSecret>(),
      );
      expect(lock.locked, isTrue);
    });

    test('turning biometrics on again replaces the old key and data', () async {
      final bio = FakeBio();
      final lock = make(bio: bio);
      await lock.load();
      await lock.setSecret(LockKind.pin, _b('246810'));
      await lock.enableBio(_b('246810'), texts);
      bio.next = BioFailureKind.cancel;
      await expectLater(
        lock.enableBio(_b('246810'), texts),
        throwsA(isA<BioFailure>()),
      );
      expect(lock.bioEnabled, isFalse);
      expect(vault.values.keys, isNot(contains(AppLock.bioCtName)));
    });

    test('a key that opens to another secret does not unlock', () async {
      final bio = FakeBio();
      final lock = make(bio: bio);
      await lock.load();
      await lock.setSecret(LockKind.pin, _b('246810'));
      await lock.enableBio(_b('246810'), texts);
      lock.lock();
      bio.key = Uint8List(32); // a different key: another «secret» comes out
      await expectLater(lock.unlockByBio(texts), throwsA(isA<BioFailure>()));
      expect(lock.locked, isTrue);
      expect(lock.bioEnabled, isFalse);
    });

    test('turning the lock off, «Забыли PIN?» and the wipe delete the '
        'Keystore key too', () async {
      final bio = FakeBio();
      var lock = make(bio: bio);
      await lock.load();
      await lock.setSecret(LockKind.pin, _b('246810'));
      await lock.enableBio(_b('246810'), texts);
      await lock.remove();
      expect(bio.forgotten, 1);
      expect(lock.bioEnabled, isFalse);

      await lock.setSecret(LockKind.pin, _b('246810'));
      await lock.enableBio(_b('246810'), texts);
      lock.lock();
      await lock.unlockByStoragePassword(() async => true);
      expect(bio.forgotten, 2);
      expect(vault.values.keys, isNot(contains(AppLock.bioHashName)));

      lock.resetSeen();
      lock = make(bio: bio, wipeOn: true, wipe: () async {});
      await lock.load();
      await lock.setSecret(LockKind.pin, _b('246810'));
      await lock.enableBio(_b('246810'), texts);
      expect(await lock.armWipe(_b('246810'), 5), isTrue);
      lock.lock();
      for (var i = 0; i < 5; i++) {
        clock.now += const Duration(hours: 2);
        await lock.unlock(_b('000000'));
      }
      expect(lock.wiped, isTrue);
      expect(bio.forgotten, 3);
    });
  });
}

final class _BlockingHasher implements LockHasher {
  _BlockingHasher(this.inner);
  final LockHasher inner;
  final started = Completer<void>();
  final _gate = Completer<void>();
  void release() => _gate.complete();

  @override
  Future<Uint8List> hash(Uint8List secret, Uint8List salt) async {
    final copy = Uint8List.fromList(secret);
    started.complete();
    await _gate.future;
    return inner.hash(copy, salt);
  }
}

abstract final class AppLockTestPeek {
  static int failures(MemoryKeyVault v) {
    final b = v.values[AppLock.failuresName];
    return b == null ? 0 : b.buffer.asByteData().getInt64(0);
  }
}

/// Holds every hash until [release]; counts the calls.
final class _CountingGate implements LockHasher {
  _CountingGate(this.inner);
  final LockHasher inner;
  int calls = 0;
  final _gate = Completer<void>();
  void release() => _gate.complete();

  @override
  Future<Uint8List> hash(Uint8List secret, Uint8List salt) async {
    calls++;
    final copy = Uint8List.fromList(secret);
    await _gate.future;
    return inner.hash(copy, salt);
  }
}
