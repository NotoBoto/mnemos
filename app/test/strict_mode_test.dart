// The strict mode of a profile (requirements 8.5; CRYPTO_SPEC.md 10;
// INVARIANTS.md #7): no MK on the device, the storage password opens the
// profile, the app lock closes it, the switch in «Замок приложения».
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/core/core_providers.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/profile_keys.dart';
import 'package:mnemos/src/core/profile_opener.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/first_run/first_run_providers.dart';
import 'package:mnemos/src/first_run/telegram_session.dart';
import 'package:mnemos/src/lock/app_lock.dart';
import 'package:mnemos/src/lock/lock_providers.dart';
import 'package:mnemos/src/lock/profile_lock.dart';
import 'package:mnemos/src/system_ui.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:sqlite3/sqlite3.dart';

import 'lock/fake_hasher.dart';
import 'support.dart';

late CryptoPrimitives crypto;

Uint8List pw(String s) => Uint8List.fromList(utf8.encode(s));

KeysService fastKeys() => KeysService(
  crypto,
  opsLimit: KeysFormat.minOpsLimit,
  memLimitKiB: KeysFormat.minMemLimitKiB,
);

/// One storage in memory; a strict profile is opened from its keys.bin
/// with the password, like the real opener; otherwise from the vault.
final class StrictOpener implements ProfileOpener {
  StrictOpener(this.keys);
  final ProfileKeyStore keys;
  final channel = InMemoryChannelBackend(chatId: -11);
  late OpenedStorage made;
  late List<String> words;
  final dbs = <Database>[];
  final opened = <String>[];

  /// Each secret given, to see it wiped afterwards.
  final given = <StrictSecret>[];

  /// Set: the channel is not reachable.
  Object? offline;

  Future<KeyRing> _open(StrictSecret secret) async {
    given.add(secret);
    try {
      if (offline case final e?) throw e;
      final w = secret.words;
      final rk = w == null ? null : RecoveryKey.fromWords(crypto, w);
      try {
        final o = await openStorage(
          crypto: crypto,
          channel: channel,
          password: secret.password == null
              ? null
              : Uint8List.fromList(secret.password!),
          recoveryKey: rk,
          keysService: fastKeys(),
        );
        return o.keys;
      } finally {
        rk?.dispose();
      }
    } finally {
      secret.wipe();
    }
  }

  @override
  Future<bool> checkStrict(ProfileRecord r, Uint8List password) async {
    try {
      (await _open(StrictSecret.password(Uint8List.fromList(password))))
          .dispose();
      return true;
    } on WrongPasswordException {
      return false;
    }
  }

  Future<void> make() async {
    made = await createStorage(
      crypto: crypto,
      channel: channel,
      password: pw('correct horse battery'),
      keysService: fastKeys(),
    );
    words = made.recoveryKey!.toWords();
    made.recoveryKey!.dispose();
  }

  @override
  Future<ProfileConfig> config(
    ProfileRecord r, {
    required bool unattended,
    AcceptedKeys? loginKeys,
    StrictSecret? secret,
  }) async {
    if (r.strict && secret == null) throw ProfileLocked(r);
    final KeyRing ring;
    if (r.strict) {
      await keys.deleteMasters(r.id);
      ring = await _open(secret!);
    } else {
      final saved = await keys.loadMasters(r.id);
      if (saved == null) throw const ProfileKeyMissing('mk');
      ring = saved;
    }
    opened.add(r.id);
    final db = sqlite3.openInMemory();
    dbs.add(db);
    return ProfileConfig(
      id: r.id,
      db: db,
      sqlite: sqlite3,
      backend: channel,
      keys: ring,
      storageId: made.storageId,
      deviceId: r.deviceId,
      deviceName: 'test',
      sources: (_) => null,
      sinks: (k, {required resumeAt}) async => MemorySink(),
      batchDelay: Duration.zero,
      loginKeys:
          loginKeys ??
          AcceptedKeys(
            hash: made.keysHash,
            keyVersion: made.keys.currentVersion,
          ),
    );
  }
}

/// Closes the profiles at the end of a test, before the app goes.
late Future<void> Function() closeAll;

void main() {
  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
  });

  ProfileRecord record({bool strict = false}) => ProfileRecord(
    id: 'p-0000000a',
    name: 'Работа',
    chatId: -11,
    storageId: Uint8List(16),
    deviceId: Uint8List(16),
    strict: strict,
  );

  /// Real I/O runs until no spinner is left, then the frames settle.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 100; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump(const Duration(milliseconds: 30));
      if (i >= 4 && find.byType(CircularProgressIndicator).evaluate().isEmpty) {
        break;
      }
    }
    await tester.pumpAndSettle();
  }

  /// The app with one profile on [opener]'s storage; [pin]: a lock set.
  Future<
    ({
      MemoryProfilesFile file,
      StrictOpener opener,
      KeyVault vault,
      ProviderContainer c,
    })
  >
  start(
    WidgetTester tester, {
    required bool strict,
    String? pin,
    KeyVault? vault,
    bool seedKeys = false,
    String? profilePin,
  }) async {
    final store = vault ?? MemoryKeyVault();
    final keys = ProfileKeyStore(store, crypto);
    final opener = StrictOpener(keys);
    await tester.runAsync(() async {
      await opener.make();
      if (!strict || seedKeys) {
        await keys.saveMasters(record().id, opener.made.keys, strict: false);
      }
      if (pin != null) {
        final lock = AppLock(
          vault: store,
          hasher: FakeHasher(),
          random: crypto.randomBytes,
        );
        await lock.load();
        await lock.setSecret(LockKind.pin, pw(pin));
      }
      if (profilePin != null) {
        await ProfileLocks(
          vault: store,
          hasher: () async => FakeHasher(),
          random: (n) async => crypto.randomBytes(n),
        ).set(record().id, LockKind.pin, pw(profilePin));
      }
    });
    final r = record(strict: strict);
    final file = MemoryProfilesFile(ProfileList([r], defaultId: r.id));
    await pumpApp(
      tester,
      profiles: file,
      vault: store,
      overrides: [
        cryptoProvider.overrideWith((ref) async => crypto),
        lockHasherProvider.overrideWith((ref) async => FakeHasher()),
        telegramBuildProvider.overrideWithValue(
          const TelegramBuild(apiId: 1, apiHash: 'test', testDc: true),
        ),
        profileOpenerProvider.overrideWith((ref) async => opener),
        // The start looks for an interrupted first run there
        // (finishInterrupted): nothing is there.
        supportDirProvider.overrideWithValue('no-support-dir'),
      ],
    );
    await settle(tester);
    final c = ProviderScope.containerOf(tester.element(find.byType(MnemosApp)));
    final sessions = await tester.runAsync(
      () => c.read(sessionsProvider.future),
    );
    // Closed while the app is still there (its providers clear notices).
    addTearDown(() {
      for (final d in opener.dbs) {
        d.close();
      }
    });
    closeAll = () => tester.runAsync(() => sessions!.closeAll());
    return (file: file, opener: opener, vault: store, c: c);
  }

  Future<void> enter(WidgetTester tester, String text) async {
    await tester.enterText(
      find.byKey(const ValueKey('profile-unlock-field')),
      text,
    );
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('profile-unlock')));
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await settle(tester);
  }

  testWidgets('a strict profile opens only with its storage password; a '
      'wrong one counts like a wrong PIN; its screen lets the splash go '
      '(review A of PR 112, В1)', (tester) async {
    SplashRelease.reset();
    final (:file, :opener, :vault, :c) = await start(tester, strict: true);
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    expect(find.byKey(const ValueKey('profile-locked')), findsOneWidget);
    expect(SplashRelease.done, isTrue);
    expect(find.text(l.pfLockedTitle('Работа')), findsOneWidget);
    expect(opener.opened, isEmpty, reason: 'nothing opens without it');
    await enter(tester, 'wrong password!!');
    expect(find.text(l.lkWrong(1)), findsOneWidget);
    expect(opener.opened, isEmpty);
    await enter(tester, 'correct horse battery');
    expect(find.byKey(const ValueKey('profile-locked')), findsNothing);
    expect(opener.opened, [record().id]);
    // Never on the device: no MK in the vault.
    final keys = ProfileKeyStore(vault, crypto);
    expect(await tester.runAsync(() => keys.loadMasters(record().id)), isNull);
    await closeAll();
  });

  testWidgets('the app lock closes a strict profile (key wiped, work '
      'stopped); after the PIN its password is asked again', (tester) async {
    final (:file, :opener, :vault, :c) = await start(
      tester,
      strict: true,
      pin: '123456',
    );
    // Locked at start: the PIN first.
    final lock = c.read(appLockProvider).value!;
    await tester.runAsync(() => lock.unlock(pw('123456')));
    await settle(tester);
    await enter(tester, 'correct horse battery');
    final sessions = c.read(sessionsProvider).value!;
    expect(sessions[record().id], isNotNull);
    lock.lock();
    await settle(tester);
    expect(sessions[record().id], isNull, reason: 'closed on lock');
    await tester.runAsync(() => lock.unlock(pw('123456')));
    await settle(tester);
    expect(find.byKey(const ValueKey('profile-locked')), findsOneWidget);
    await closeAll();
  });

  testWidgets('strict mode on in «Замок приложения»: a warning and the '
      'storage password; the stored MK goes; off stores it again', (
    tester,
  ) async {
    final (:file, :opener, :vault, :c) = await start(tester, strict: false);
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    final keys = ProfileKeyStore(vault, crypto);
    c.read(routerProvider).go('/more/settings/app-lock');
    await settle(tester);
    final tile = find.byKey(const ValueKey('pf-strict'));
    await tester.scrollUntilVisible(
      tile,
      200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(find.text(l.pfStrictOnText), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('pf-strict-password')),
      'wrong password!!',
    );
    await tester.tap(find.byKey(const ValueKey('pf-strict-ok')));
    await settle(tester);
    expect((await file.read()).profiles.single.strict, isFalse);
    expect(find.text(l.lkWrong(1)), findsOneWidget);
    await tester.tap(tile);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('pf-strict-password')),
      'correct horse battery',
    );
    await tester.tap(find.byKey(const ValueKey('pf-strict-ok')));
    await settle(tester);
    expect((await file.read()).profiles.single.strict, isTrue);
    expect(await tester.runAsync(() => keys.loadMasters(record().id)), isNull);
    // Still open until locked; «Заблокировать профиль» closes it.
    final sessions = c.read(sessionsProvider).value!;
    expect(sessions[record().id], isNotNull);
    await tester.tap(tile);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('pf-strict-password')),
      'correct horse battery',
    );
    await tester.tap(find.byKey(const ValueKey('pf-strict-ok')));
    await settle(tester);
    expect((await file.read()).profiles.single.strict, isFalse);
    final ring = await tester.runAsync(() => keys.loadMasters(record().id));
    expect(ring, isNotNull, reason: 'stored again');
    ring!.dispose();
    await closeAll();
  });

  testWidgets('«Заблокировать профиль» closes a strict profile at once', (
    tester,
  ) async {
    final (:file, :opener, :vault, :c) = await start(tester, strict: true);
    await enter(tester, 'correct horse battery');
    c.read(routerProvider).go('/more/settings/app-lock');
    await settle(tester);
    final tile = find.byKey(const ValueKey('pf-lock-now'));
    await tester.scrollUntilVisible(
      tile,
      200,
      scrollable: find.byType(Scrollable).last,
    );
    // Under the bottom bar on a phone: the tile's own action.
    await tester.runAsync(() async {
      tester.widget<ListTile>(tile).onTap!();
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await settle(tester);
    expect(c.read(sessionsProvider).value![record().id], isNull);
    expect(find.byKey(const ValueKey('profile-locked')), findsOneWidget);
    await closeAll();
  });

  testWidgets('no network: the unlock screen stays, says so, the try is '
      'not counted; every secret given is wiped', (tester) async {
    final (:file, :opener, :vault, :c) = await start(tester, strict: true);
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    opener.offline = const SocketLikeError();
    await enter(tester, 'correct horse battery');
    expect(find.byKey(const ValueKey('profile-locked')), findsOneWidget);
    expect(find.text(l.pfUnlockNetwork), findsOneWidget);
    expect(c.read(appLockProvider).value!.failures, 0);
    opener.offline = null;
    await enter(tester, 'wrong password!!');
    expect(find.text(l.lkWrong(1)), findsOneWidget);
    expect(opener.given, hasLength(2));
    for (final g in opener.given) {
      expect(g.password!.every((b) => b == 0), isTrue, reason: 'wiped');
    }
    await closeAll();
  });

  testWidgets('the recovery key opens a strict profile', (tester) async {
    final (:file, :opener, :vault, :c) = await start(tester, strict: true);
    await tester.tap(find.byKey(const ValueKey('profile-unlock-mode')));
    await tester.pumpAndSettle();
    await enter(tester, opener.words.join(' '));
    expect(find.byKey(const ValueKey('profile-locked')), findsNothing);
    expect(opener.opened, [record().id]);
    expect(opener.given.single.words!.every((w) => w.isEmpty), isTrue);
    await closeAll();
  });

  testWidgets('a key left in the vault by a crash goes at the next opening '
      'of a strict profile', (tester) async {
    final vault = MemoryKeyVault();
    final keys = ProfileKeyStore(vault, crypto);
    final (:file, :opener, vault: v, :c) = await start(
      tester,
      strict: true,
      vault: vault,
      seedKeys: true,
    );
    expect(identical(v, vault), isTrue);
    await enter(tester, 'correct horse battery');
    expect(await tester.runAsync(() => keys.loadMasters(record().id)), isNull);
    await closeAll();
  });

  testWidgets('«Забыли PIN?» with a strict default profile: its storage '
      'password, checked against the channel', (tester) async {
    final (:file, :opener, :vault, :c) = await start(
      tester,
      strict: true,
      pin: '123456',
    );
    final lock = c.read(appLockProvider).value!;
    expect(lock.locked, isTrue);
    await tester.tap(find.byKey(const ValueKey('lock-forgot')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('forgot-field')),
      'correct horse battery',
    );
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('forgot-reset')));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await settle(tester);
    expect(lock.locked, isFalse);
    // The check opened nothing: the profile itself still asks.
    expect(c.read(sessionsProvider).value![record().id], isNull);
    expect(opener.opened, isEmpty);
    await closeAll();
  });

  testWidgets('CRYPTO-4.5-h: no key rotation in strict mode: the new MK '
      'would stay in the database until decided', (tester) async {
    final (:file, :opener, :vault, :c) = await start(tester, strict: true);
    await enter(tester, 'correct horse battery');
    c.read(routerProvider).go('/more/settings/rotate-key');
    await settle(tester);
    expect(find.byKey(const ValueKey('sec-rotate-strict')), findsOneWidget);
    await closeAll();
  });

  testWidgets('CRYPTO-4.5-h: strict mode is not turned on while the '
      'device\'s own rotation is undecided (its new MK waits in rot_mk, '
      'CRYPTO-10-b): said before the password is asked (review of PR 102, '
      'minor 9), nothing changes', (tester) async {
    final (:file, :opener, :vault, :c) = await start(tester, strict: false);
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    final keys = ProfileKeyStore(vault, crypto);
    // An own keys.rotate sent and not decided yet (CBOR 2: version 2).
    opener.dbs.last.execute(
      "INSERT INTO sync_state(key, value) VALUES ('rot_version', X'02')",
    );
    c.read(routerProvider).go('/more/settings/app-lock');
    await settle(tester);
    final tile = find.byKey(const ValueKey('pf-strict'));
    await tester.scrollUntilVisible(
      tile,
      200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('pf-strict-password')),
      findsNothing,
      reason: 'no password asked',
    );
    expect(find.text(l.pfStrictRotating), findsOneWidget);
    expect((await file.read()).profiles.single.strict, isFalse);
    final ring = await tester.runAsync(() => keys.loadMasters(record().id));
    expect(ring, isNotNull, reason: 'the MK stays stored');
    ring!.dispose();
    expect(c.read(appLockProvider).value!.failures, 0, reason: 'not tried');
    await closeAll();
  });

  // The profile lock by its own PIN (notes question 11, 17.12.2026).

  Future<void> pin(WidgetTester tester, String text) async {
    await tester.enterText(
      find.byKey(const ValueKey('profile-pin-field')),
      text,
    );
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('profile-pin-open')));
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await settle(tester);
  }

  testWidgets('a profile with its own PIN: asked at start, open behind it '
      '(the work goes on); a wrong one counts; the app lock closes it '
      'again', (tester) async {
    final (:file, :opener, :vault, :c) = await start(
      tester,
      strict: false,
      pin: '123456',
      profilePin: '246813',
    );
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    final lock = c.read(appLockProvider).value!;
    await tester.runAsync(() => lock.unlock(pw('123456')));
    await settle(tester);
    expect(find.byKey(const ValueKey('profile-pin')), findsOneWidget);
    expect(
      c.read(sessionsProvider).value![record().id],
      isNotNull,
      reason: 'a gate only: the profile is open, its backup works',
    );
    await pin(tester, '111111');
    expect(find.text(l.lkWrong(1)), findsOneWidget);
    expect(lock.failures, 1, reason: 'counted with the app lock');
    await pin(tester, '246813');
    expect(find.byKey(const ValueKey('profile-pin')), findsNothing);
    expect(lock.failures, 0);
    lock.lock();
    await settle(tester);
    await tester.runAsync(() => lock.unlock(pw('123456')));
    await settle(tester);
    expect(find.byKey(const ValueKey('profile-pin')), findsOneWidget);
    await closeAll();
  });

  testWidgets('forgotten: the storage password removes the profile lock', (
    tester,
  ) async {
    final (:file, :opener, :vault, :c) = await start(
      tester,
      strict: false,
      profilePin: '246813',
    );
    await tester.tap(find.byKey(const ValueKey('profile-pin-forgot')));
    await tester.pumpAndSettle();
    await pin(tester, 'correct horse battery');
    expect(find.byKey(const ValueKey('profile-pin')), findsNothing);
    final locks = c.read(profileLocksProvider).value!;
    expect(locks.kindOf(record().id), isNull);
    expect(
      await tester.runAsync(
        () => vault.read(ProfileLocks.hashName(record().id)),
      ),
      isNull,
    );
    await closeAll();
  });

  testWidgets('set in «Замок приложения», asked after a switch back; off '
      'with the current PIN', (tester) async {
    final (:file, :opener, :vault, :c) = await start(tester, strict: false);
    c.read(routerProvider).go('/more/settings/app-lock');
    await settle(tester);
    final tile = find.byKey(const ValueKey('pf-lock'));
    await tester.scrollUntilVisible(
      tile,
      200,
      scrollable: find.byType(Scrollable).last,
    );
    tester.widget<ListTile>(tile).onTap!();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('pf-lock-pin')));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(fields.evaluate().length - 2), '246813');
    await tester.enterText(fields.last, '246813');
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('ns-ok')));
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await settle(tester);
    final locks = c.read(profileLocksProvider).value!;
    expect(locks.kindOf(record().id), LockKind.pin);
    expect(locks.locked(record().id), isFalse, reason: 'just set: open');
    // A switch closes it (the same profile again stands for a switch).
    locks.lockAll();
    await settle(tester);
    expect(find.byKey(const ValueKey('profile-pin')), findsOneWidget);
    await pin(tester, '246813');
    c.read(routerProvider).go('/more/settings/app-lock');
    await settle(tester);
    await tester.scrollUntilVisible(
      tile,
      200,
      scrollable: find.byType(Scrollable).last,
    );
    tester.widget<ListTile>(tile).onTap!();
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('pf-lock-current')),
      '246813',
    );
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('pf-lock-current-ok')));
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await settle(tester);
    expect(locks.kindOf(record().id), isNull);
    await closeAll();
  });

  testWidgets('the locks cannot be read: shut, never open by failure', (
    tester,
  ) async {
    final vault = _LockReadFails();
    await start(tester, strict: false, vault: vault);
    expect(find.byKey(const ValueKey('profile-locks-error')), findsOneWidget);
    expect(find.byKey(const ValueKey('profile-pin')), findsNothing);
    await closeAll();
  });

  testWidgets('strict mode on: the profile\'s own lock goes (one lock, the '
      'storage password)', (tester) async {
    final (:file, :opener, :vault, :c) = await start(
      tester,
      strict: false,
      profilePin: '246813',
    );
    await pin(tester, '246813');
    c.read(routerProvider).go('/more/settings/app-lock');
    await settle(tester);
    final tile = find.byKey(const ValueKey('pf-strict'));
    await tester.scrollUntilVisible(
      tile,
      200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(tile);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('pf-strict-password')),
      'correct horse battery',
    );
    await tester.tap(find.byKey(const ValueKey('pf-strict-ok')));
    await settle(tester);
    expect((await file.read()).profiles.single.strict, isTrue);
    expect(c.read(profileLocksProvider).value!.kindOf(record().id), isNull);
    expect(
      await tester.runAsync(
        () => vault.read(ProfileLocks.kindName(record().id)),
      ),
      isNull,
    );
    await closeAll();
  });

  test('deleting a profile\'s keys deletes its lock', () async {
    final vault = MemoryKeyVault();
    await ProfileLocks(
      vault: vault,
      hasher: () async => FakeHasher(),
      random: (n) async => crypto.randomBytes(n),
    ).set('p-1', LockKind.pin, pw('246813'));
    expect(vault.values.keys, hasLength(3));
    await ProfileKeyStore(vault, crypto).deleteAll('p-1');
    expect(vault.values, isEmpty);
  });

  test(
    'a profile lock whose kind was lost stays locked (fail closed)',
    () async {
      final vault = MemoryKeyVault();
      ProfileLocks locks() => ProfileLocks(
        vault: vault,
        hasher: () async => FakeHasher(),
        random: (n) async => crypto.randomBytes(n),
      );
      await locks().set('p-1', LockKind.pin, pw('246813'));
      await vault.delete(ProfileLocks.kindName('p-1'));
      final again = locks();
      expect(await again.load('p-1'), LockKind.password);
      expect(again.locked('p-1'), isTrue);
      // No hash either: no lock.
      expect(await locks().load('p-2'), isNull);
    },
  );
}

/// A network failure as the opener sees it.
final class SocketLikeError implements Exception {
  const SocketLikeError();
}

/// A vault whose profile-lock entries cannot be read.
final class _LockReadFails implements KeyVault {
  final _inner = MemoryKeyVault();

  @override
  Future<Uint8List?> read(String name) async {
    if (name.startsWith('mnemos.') && name.endsWith('.lock.kind')) {
      throw StateError('vault locked');
    }
    return _inner.read(name);
  }

  @override
  Future<void> write(String name, Uint8List value) => _inner.write(name, value);

  @override
  Future<void> delete(String name) => _inner.delete(name);

  @override
  Future<void> deletePrefix(String prefix) => _inner.deletePrefix(prefix);

  @override
  Future<List<String>> names() => _inner.names();
}
