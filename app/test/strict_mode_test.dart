// The strict mode of a profile (requirements 8.5; CRYPTO_SPEC.md 10;
// INVARIANTS.md #7): no MK on the device, the storage password opens the
// profile, the app lock closes it, the switch in «Замок приложения».
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderOrFamily;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/core/core_providers.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/profile_keys.dart';
import 'package:mnemos/src/core/profile_opener.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/diag/diag_providers.dart';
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

  /// Profiles that do not open.
  final broken = <String>{};

  /// Set: an opening waits for it.
  Completer<void>? hold;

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
    await hold?.future;
    if (broken.contains(r.id)) throw const SocketLikeError();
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

  ProfileRecord record({
    bool strict = false,
    String id = 'p-0000000a',
    String name = 'Работа',
  }) => ProfileRecord(
    id: id,
    name: name,
    chatId: -11,
    storageId: Uint8List(16),
    deviceId: Uint8List(16),
    strict: strict,
  );

  /// Real I/O runs until no spinner is left, then the frames settle.
  /// [done]: also waited for, where no spinner shows the work (a password
  /// check takes seconds on a busy machine).
  Future<void> settle(WidgetTester tester, {bool Function()? done}) async {
    for (var i = 0; i < (done == null ? 100 : 1000); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump(const Duration(milliseconds: 30));
      if (i >= 4 &&
          find.byType(CircularProgressIndicator).evaluate().isEmpty &&
          (done == null || done())) {
        break;
      }
    }
    await tester.pumpAndSettle();
  }

  /// The app with one profile on [opener]'s storage; [pin]: a lock set.
  /// [other]: a second profile on the same storage, [otherPin] its lock.
  /// [hold]: the first opening waits for it; [broken]: it fails;
  /// [loginKeys]: the record holds them until the profile has opened.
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
    ProfileRecord? other,
    String? otherPin,
    bool crashed = false,
    void Function(ProfileList next)? onWrite,
    Completer<void>? hold,
    bool broken = false,
    bool loginKeys = false,
  }) async {
    final store = vault ?? MemoryKeyVault();
    final keys = ProfileKeyStore(store, crypto);
    final opener = StrictOpener(keys)..hold = hold;
    if (broken) opener.broken.add(record().id);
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
      if (other != null) {
        await keys.saveMasters(other.id, opener.made.keys, strict: false);
      }
      for (final (id, p) in [
        (record().id, profilePin),
        (other?.id, otherPin),
      ]) {
        if (id == null || p == null) continue;
        await ProfileLocks(
          vault: store,
          hasher: () async => FakeHasher(),
          random: (n) async => crypto.randomBytes(n),
        ).set(id, LockKind.pin, pw(p));
      }
    });
    var r = record(strict: strict);
    if (loginKeys) {
      r = r.copyWith(
        passwordUnset: false,
        loginKeys: AcceptedKeys(
          hash: opener.made.keysHash,
          keyVersion: opener.made.keys.currentVersion,
        ),
      );
    }
    final file = MemoryProfilesFile(ProfileList([r, ?other], defaultId: r.id));
    await pumpApp(
      tester,
      profiles: onWrite == null ? file : _HookedFile(file, onWrite),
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
        if (crashed) crashOfferProvider.overrideWith(_Crashed.new),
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

  // Review A of PR 165: said by Narrator too, each screen wired.
  const windows = TargetPlatformVariant({TargetPlatform.windows});
  List<String> said(WidgetTester tester) => [
    for (final a in tester.takeAnnouncements()) a.message,
  ];

  testWidgets('Windows: a wrong storage password of a strict profile is said '
      '(requirements 8.7)', (tester) async {
    await start(tester, strict: true);
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    said(tester);
    await enter(tester, 'wrong password!!');
    expect(said(tester), [l.lkWrong(1)]);
    await closeAll();
  }, variant: windows);

  testWidgets('Windows: a wrong storage password in «Забыли PIN?» is said '
      '(requirements 8.7)', (tester) async {
    final (:file, :opener, :vault, :c) = await start(
      tester,
      strict: true,
      pin: '123456',
    );
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    await tester.tap(find.byKey(const ValueKey('lock-forgot')));
    await tester.pumpAndSettle();
    said(tester);
    await tester.enterText(
      find.byKey(const ValueKey('forgot-field')),
      'wrong password!!',
    );
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('forgot-reset')));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await settle(
      tester,
      done: () => find.text(l.lkForgotWrong).evaluate().isNotEmpty,
    );
    expect(find.text(l.lkForgotWrong), findsOneWidget);
    expect(said(tester), [l.lkForgotWrong]);
    expect(c.read(appLockProvider).value!.failures, 1);
    await closeAll();
  }, variant: windows);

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

  // The start-up path is built anew after a change of the list, at the next
  // frame; a screen that went off draws none: only microtasks run here.
  for (final how in [
    'right after the list of profiles changed',
    'while the list of profiles is written',
    'right after a switch to another profile',
    'while the strict profile is opening',
  ]) {
    testWidgets('the app locked $how: the strict profile closes, without '
        'waiting for a frame', (tester) async {
      final other = record(id: 'p-0000000b', name: 'Дом');
      void Function() onWrite = () {};
      final (:file, :opener, :vault, :c) = await start(
        tester,
        strict: true,
        pin: '123456',
        other: other,
        onWrite: (_) => onWrite(),
      );
      final lock = c.read(appLockProvider).value!;
      await tester.runAsync(() => lock.unlock(pw('123456')));
      await settle(tester);
      final sessions = c.read(sessionsProvider).value!;
      final list = c.read(profilesProvider.notifier);
      Future<void> idleUntil(bool Function() done) async {
        for (var i = 0; i < 100 && !done(); i++) {
          await tester.idle();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
        }
      }

      final opening = how.endsWith('opening');
      if (opening) {
        final hold = opener.hold = Completer<void>();
        await tester.enterText(
          find.byKey(const ValueKey('profile-unlock-field')),
          'correct horse battery',
        );
        await tester.tap(find.byKey(const ValueKey('profile-unlock')));
        await tester.pump();
        await idleUntil(() => opener.given.isNotEmpty);
        await idleUntil(() => false);
        lock.lock();
        hold.complete();
        await idleUntil(() => opener.opened.isNotEmpty);
        expect(opener.opened, [record().id], reason: 'opened under the lock');
        await idleUntil(() => sessions[record().id] != null);
      } else {
        await enter(tester, 'correct horse battery');
        expect(sessions[record().id], isNotNull);
        if (how.startsWith('while')) onWrite = lock.lock;
        await tester.runAsync(
          () => how.contains('switch')
              ? list.setDefault(other.id)
              : list.updateRecord(record().id, (r) => r.copyWith(name: 'Дача')),
        );
        lock.lock();
      }
      expect(lock.locked, isTrue);
      await idleUntil(() => sessions[record().id] == null);
      expect(sessions[record().id], isNull, reason: 'closed on lock');
      await settle(tester);
      expect(sessions[record().id], isNull);
      await tester.runAsync(() => lock.unlock(pw('123456')));
      await settle(tester);
      expect(sessions[record().id], isNull);
      expect(
        find.byKey(const ValueKey('profile-locked')),
        how.contains('switch') ? findsNothing : findsOneWidget,
      );
      await closeAll();
    });
  }

  // The wipe reads the list of profiles anew; «Повторить» loads the lock
  // anew. The listener that closes strict profiles goes on with both.
  for (final (how, provider) in <(String, ProviderOrFamily)>[
    ('the list of profiles', profilesProvider),
    ('the lock', appLockProvider),
  ]) {
    testWidgets('$how read anew: the app lock still closes a strict '
        'profile', (tester) async {
      final (:file, :opener, :vault, :c) = await start(
        tester,
        strict: true,
        pin: '123456',
      );
      await tester.runAsync(
        () => c.read(appLockProvider).value!.unlock(pw('123456')),
      );
      await settle(tester);
      await enter(tester, 'correct horse battery');
      final sessions = c.read(sessionsProvider).value!;
      expect(sessions[record().id], isNotNull);
      c.invalidate(provider);
      await settle(tester);
      // A lock loaded anew is locked at once.
      c.read(appLockProvider).value!.lock();
      await settle(tester);
      expect(sessions[record().id], isNull, reason: 'closed on lock');
      await closeAll();
    });
  }

  testWidgets('strict mode on in «Замок приложения»: a warning and the '
      'storage password; the stored MK goes; off stores it again', (
    tester,
  ) async {
    final (:file, :opener, :vault, :c) = await start(tester, strict: false);
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    final keys = ProfileKeyStore(vault, crypto);
    bool isStrict() => c.read(profilesProvider).value!.profiles.single.strict;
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
    final wrong = find.text(l.lkWrong(1));
    await settle(tester, done: () => wrong.evaluate().isNotEmpty);
    expect((await file.read()).profiles.single.strict, isFalse);
    expect(wrong, findsOneWidget);
    await tester.tap(tile);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('pf-strict-password')),
      'correct horse battery',
    );
    await tester.tap(find.byKey(const ValueKey('pf-strict-ok')));
    await settle(tester, done: isStrict);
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
    await settle(tester, done: () => !isStrict());
    expect((await file.read()).profiles.single.strict, isFalse);
    final ring = await tester.runAsync(() => keys.loadMasters(record().id));
    expect(ring, isNotNull, reason: 'stored again');
    ring!.dispose();
    await closeAll();
  });

  testWidgets('the app locked while strict mode is being turned on: the '
      'profile closes once it is strict', (tester) async {
    final (:file, :opener, :vault, :c) = await start(
      tester,
      strict: false,
      pin: '123456',
    );
    final lock = c.read(appLockProvider).value!;
    await tester.runAsync(() => lock.unlock(pw('123456')));
    await settle(tester);
    c.read(routerProvider).go('/more/settings/app-lock');
    await settle(tester);
    final tile = find.byKey(const ValueKey('pf-strict'));
    await tester.scrollUntilVisible(
      tile,
      200,
      scrollable: find.byType(Scrollable).last,
    );
    // Under the bottom bar on a phone: the tile's own action.
    tester.widget<SwitchListTile>(tile).onChanged!(true);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('pf-strict-password')),
      'correct horse battery',
    );
    await tester.tap(find.byKey(const ValueKey('pf-strict-ok')));
    await tester.pump();
    // The password is being checked: not strict yet.
    bool isStrict() => c.read(profilesProvider).value!.profiles.single.strict;
    expect(isStrict(), isFalse);
    lock.lock();
    await settle(tester, done: isStrict);
    expect(isStrict(), isTrue);
    expect(lock.locked, isTrue);
    expect(c.read(sessionsProvider).value![record().id], isNull);
    await tester.runAsync(() => lock.unlock(pw('123456')));
    await settle(tester);
    expect(find.byKey(const ValueKey('profile-locked')), findsOneWidget);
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
    await settle(
      tester,
      done: () =>
          find.byKey(const ValueKey('profile-locked')).evaluate().isNotEmpty,
    );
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
    await settle(tester, done: () => !lock.locked);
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

  testWidgets('Windows: a wrong PIN of a profile is said (requirements 8.7)', (
    tester,
  ) async {
    await start(tester, strict: false, profilePin: '246813');
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    said(tester);
    await pin(tester, '111111');
    expect(said(tester), [l.lkWrong(1)]);
    await closeAll();
  }, variant: windows);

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

  // No empty frame at an opening (found in PR 129; requirements 8.5).

  final wait = find.byKey(const ValueKey('profile-locks-wait'));
  final content = find.byType(BannerHost, skipOffstage: false);
  final pinScreen = find.byKey(const ValueKey('profile-pin'));
  final lockError = find.byKey(const ValueKey('profile-locks-error'));

  /// Calls [check] after every frame until the test ends.
  void everyFrame(WidgetTester tester, void Function() check) {
    var on = true;
    addTearDown(() => on = false);
    void frame(Duration _) {
      if (!on) return;
      if (find.byType(MnemosApp).evaluate().isNotEmpty) check();
      tester.binding.addPostFrameCallback(frame);
    }

    tester.binding.addPostFrameCallback(frame);
  }

  testWidgets('no lock: the interface and its banner stay in the tree from '
      'the first frame to the open profile', (tester) async {
    final banner = find.byKey(const ValueKey('crash-offer'));
    final contents = <Element>{};
    final banners = <Element>{};
    // Whether the profile was open, frame by frame.
    final open = <bool>{};
    everyFrame(tester, () {
      expect(wait, findsNothing);
      // The app lock's state comes first (LockGate).
      if (contents.isEmpty && content.evaluate().isEmpty) return;
      contents.add(content.evaluate().single);
      banners.add(banner.evaluate().single);
      final c = ProviderScope.containerOf(
        tester.element(find.byType(MnemosApp)),
      );
      open.add(c.read(startupProvider).value != null);
    });
    final (:file, :opener, :vault, :c) = await start(
      tester,
      strict: false,
      crashed: true,
    );
    expect(c.read(sessionsProvider).value![record().id], isNotNull);
    expect(open, {false, true}, reason: 'seen before and after');
    expect(contents, hasLength(1), reason: 'never built anew');
    expect(banners, hasLength(1), reason: 'never built anew');
    await closeAll();
  });

  testWidgets('the locks read slowly: a locked profile is not opened before, '
      'and is not in the tree in any frame', (tester) async {
    final vault = _SlowLocks();
    var open = false;
    ProviderContainer? container;
    everyFrame(tester, () {
      expect(wait, findsNothing);
      container ??= ProviderScope.containerOf(
        tester.element(find.byType(MnemosApp)),
      );
      open = container!.read(sessionsProvider).value?[record().id] != null;
      if (open) {
        expect(content, findsNothing);
        expect(pinScreen, findsOneWidget);
      }
    });
    final (:file, :opener, vault: _, :c) = await start(
      tester,
      strict: false,
      vault: vault,
      profilePin: '246813',
    );
    expect(vault.asked, isTrue);
    expect(opener.opened, isEmpty, reason: 'the locks first');
    vault.gate.complete();
    await settle(tester);
    expect(open, isTrue);
    expect(pinScreen, findsOneWidget);
    await closeAll();
  });

  testWidgets('the locks cannot be read (the system store refuses): said at '
      'once, the content is not in the tree; «Повторить» keeps the screen '
      'until they are read, then the PIN', (tester) async {
    final vault = _LockReadFails()..error = const SocketLikeError();
    final (:file, :opener, vault: _, :c) = await start(
      tester,
      strict: false,
      vault: vault,
      profilePin: '246813',
    );
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    expect(c.read(sessionsProvider).value![record().id], isNotNull);
    everyFrame(tester, () {
      expect(wait, findsNothing);
      expect(content, findsNothing);
    });
    expect(lockError, findsOneWidget);
    await tester.tap(find.text(l.frRetry));
    await settle(tester);
    expect(lockError, findsOneWidget);
    vault.error = null;
    await tester.tap(find.text(l.frRetry));
    await settle(tester);
    expect(lockError, findsNothing);
    expect(pinScreen, findsOneWidget);
    await closeAll();
  });

  final other = record(id: 'p-0000000b', name: 'Личное');

  testWidgets('switching there and back: the locked profile asks each time '
      'and is in the tree in no frame before', (tester) async {
    final (:file, :opener, :vault, :c) = await start(
      tester,
      strict: false,
      other: other,
      otherPin: '246813',
    );
    expect(content, findsOneWidget);
    var unlocked = false;
    everyFrame(tester, () {
      if (c.read(profilesProvider).value?.defaultId == other.id && !unlocked) {
        expect(content, findsNothing);
      }
    });
    Future<void> to(ProfileRecord r) async {
      await tester.runAsync(
        () => c.read(profilesProvider.notifier).setDefault(r.id),
      );
      await settle(tester);
    }

    for (var i = 0; i < 2; i++) {
      await to(other);
      expect(pinScreen, findsOneWidget);
      unlocked = true;
      await pin(tester, '246813');
      expect(content, findsOneWidget);
      await to(record());
      unlocked = false;
      expect(pinScreen, findsNothing);
      expect(content, findsOneWidget);
    }
    await closeAll();
  });

  // The user's decision of 30.12.2026 (requirements 3.6).
  for (final (how, long, opens) in [
    ('long, the profile opens', true, true),
    ('long, the profile does not open', true, false),
    ('short', false, true),
  ]) {
    testWidgets('a switch ($how): the screens of the profile left go at once, '
        '«Открываем профиль…» only after half a second', (tester) async {
      final semantics = tester.ensureSemantics();
      final (:file, :opener, :vault, :c) = await start(
        tester,
        strict: false,
        other: other,
      );
      final l = await MnemosL10n.delegate.load(const Locale('ru'));
      final spinner = find.byType(CircularProgressIndicator);
      final text = find.text(l.pfOpening);
      final hold = opener.hold = Completer<void>();
      if (!opens) opener.broken.add(other.id);
      await tester.runAsync(
        () => c.read(profilesProvider.notifier).setDefault(other.id),
      );
      // The first frame of the switch starts the half second.
      await tester.pump();
      expect(wait, findsOneWidget);
      expect(content, findsNothing);
      await tester.pump(Duration(milliseconds: long ? 499 : 400));
      expect(wait, findsOneWidget);
      expect(spinner, findsNothing);
      expect(text, findsNothing);
      if (long) {
        await tester.pump(const Duration(milliseconds: 1));
        expect(content, findsNothing);
        expect(spinner, findsOneWidget);
        expect(
          tester.getSemantics(text),
          isSemantics(label: 'Открываем профиль…', isLiveRegion: true),
        );
        // Said on Windows too, where the flag alone is not.
        expect(
          tester
              .widget<LiveRegion>(
                find.ancestor(of: text, matching: find.byType(LiveRegion)),
              )
              .text,
          'Открываем профиль…',
        );
      }
      hold.complete();
      // Real I/O, the test's clock moving little: a short switch stays short.
      for (var i = 0; i < 90 && wait.evaluate().isNotEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 1));
        if (!long) expect(spinner, findsNothing);
      }
      expect(wait, findsNothing);
      // A timer left behind would fire here.
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(spinner, findsNothing);
      expect(text, findsNothing);
      expect(content, findsOneWidget);
      expect(c.read(startupProvider).hasError, !opens);
      semantics.dispose();
      // Opened in the test's fake time: closed in it too.
      unawaited(c.read(sessionsProvider).value!.closeAll());
      await settle(tester);
    });
  }

  // Review of PR 159: the two ways that showed no empty frame.
  final spinner = find.byType(CircularProgressIndicator, skipOffstage: false);
  final unlockScreen = find.byKey(
    const ValueKey('profile-locked'),
    skipOffstage: false,
  );

  /// Makes [id] the current profile; one frame.
  Future<void> switchTo(
    WidgetTester tester,
    ProviderContainer c,
    String id,
  ) async {
    await tester.runAsync(
      () => c.read(profilesProvider.notifier).setDefault(id),
    );
    await tester.pump();
  }

  /// Opened in the test's fake time: closed in it too.
  Future<void> closeFake(WidgetTester tester, ProviderContainer c) async {
    unawaited(c.read(sessionsProvider).value!.closeAll());
    await settle(tester);
  }

  testWidgets('a switch away from a locked strict profile: its password '
      'screen goes at once, then «Открываем профиль…»', (tester) async {
    final (:file, :opener, :vault, :c) = await start(
      tester,
      strict: true,
      other: other,
    );
    expect(unlockScreen, findsOneWidget);
    final hold = opener.hold = Completer<void>();
    await switchTo(tester, c, other.id);
    expect(unlockScreen, findsNothing);
    expect(wait, findsOneWidget);
    expect(content, findsNothing);
    await tester.pump(const Duration(milliseconds: 500));
    expect(spinner, findsOneWidget);
    expect(unlockScreen, findsNothing);
    hold.complete();
    await settle(tester);
    expect(wait, findsNothing);
    expect(content, findsOneWidget);
    // And back: its password is asked again.
    await switchTo(tester, c, record().id);
    await settle(tester);
    expect(unlockScreen, findsOneWidget);
    expect(content, findsNothing);
    await closeFake(tester, c);
  });

  for (final lockPin in [null, '246813']) {
    testWidgets('back to the profile open before, after a switch that failed'
        '${lockPin == null ? '' : '; with a PIN: its screen comes first'}', (
      tester,
    ) async {
      final (:file, :opener, :vault, :c) = await start(
        tester,
        strict: false,
        other: other,
        profilePin: lockPin,
      );
      if (lockPin != null) await pin(tester, lockPin);
      expect(content, findsOneWidget);
      opener.broken.add(other.id);
      await switchTo(tester, c, other.id);
      await settle(tester);
      expect(find.byKey(const ValueKey('startup-error')), findsOneWidget);
      final hold = opener.hold = Completer<void>();
      await switchTo(tester, c, record().id);
      expect(content, findsNothing);
      await tester.pump(const Duration(milliseconds: 500));
      expect(content, findsNothing);
      expect(spinner, lockPin == null ? findsOneWidget : findsNothing);
      expect(pinScreen, lockPin == null ? findsNothing : findsOneWidget);
      hold.complete();
      await settle(tester);
      expect(wait, findsNothing);
      if (lockPin != null) {
        expect(content, findsNothing);
        await pin(tester, lockPin);
      }
      expect(content, findsOneWidget);
      await closeFake(tester, c);
    });
  }

  testWidgets('the app locked during a switch: the lock, neither the '
      'indicator nor the content, also once the profile is open', (
    tester,
  ) async {
    final (:file, :opener, :vault, :c) = await start(
      tester,
      strict: false,
      other: other,
      pin: '123456',
    );
    final lock = c.read(appLockProvider).value!;
    await tester.runAsync(() => lock.unlock(pw('123456')));
    await settle(tester);
    final hold = opener.hold = Completer<void>();
    await switchTo(tester, c, other.id);
    lock.lock();
    await tester.pump(const Duration(seconds: 1));
    final lockScreen = find.byKey(const ValueKey('lock-screen'));
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    expect(lockScreen, findsOneWidget);
    expect(find.text(l.pfOpening), findsNothing);
    expect(content, findsNothing);
    hold.complete();
    await settle(tester);
    expect(c.read(sessionsProvider).value![other.id], isNotNull);
    expect(lockScreen, findsOneWidget);
    expect(find.byType(BannerHost), findsNothing, reason: 'covered');
    await tester.runAsync(() => lock.unlock(pw('123456')));
    await settle(tester);
    expect(lockScreen, findsNothing);
    expect(find.byType(BannerHost), findsOneWidget);
    await closeFake(tester, c);
  });

  // Review A of PR 159, blocking 1: the start-up path has given no value.
  for (final (how, broken) in [
    ('is still opening', false),
    ('did not open', true),
  ]) {
    testWidgets('a switch while the first profile $how: the empty frame at '
        'once, then the indicator', (tester) async {
      final first = Completer<void>();
      if (broken) first.complete();
      final (:file, :opener, :vault, :c) = await start(
        tester,
        strict: false,
        other: other,
        hold: first,
        broken: broken,
      );
      // A cold start without a switch: the interface stays.
      expect(wait, findsNothing);
      expect(content, findsOneWidget);
      expect(c.read(startupProvider).value, isNull);
      final hold = opener.hold = Completer<void>();
      await switchTo(tester, c, other.id);
      expect(wait, findsOneWidget);
      expect(content, findsNothing);
      await tester.pump(const Duration(milliseconds: 500));
      expect(spinner, findsOneWidget);
      expect(content, findsNothing);
      if (!broken) first.complete();
      hold.complete();
      await settle(tester);
      expect(wait, findsNothing);
      expect(content, findsOneWidget);
      expect(c.read(startupProvider).value, other.id);
      await closeFake(tester, c);
    });
  }

  testWidgets('a locked strict profile at start, a switch that failed, and '
      'back: the empty frame, then its password screen', (tester) async {
    final (:file, :opener, :vault, :c) = await start(
      tester,
      strict: true,
      other: other,
    );
    opener.broken.add(other.id);
    await switchTo(tester, c, other.id);
    await settle(tester);
    expect(find.byKey(const ValueKey('startup-error')), findsOneWidget);
    // From here on no frame has the sections.
    everyFrame(tester, () => expect(content, findsNothing));
    await switchTo(tester, c, record().id);
    await settle(tester);
    expect(unlockScreen, findsOneWidget);
    await closeFake(tester, c);
  });

  testWidgets('a switch away from a profile whose start-up path failed after '
      'its session opened: its screens go at once', (tester) async {
    final (:file, :opener, :vault, :c) = await start(
      tester,
      strict: false,
      other: other,
      loginKeys: true,
      onWrite: (next) {
        if (next.byId(record().id)?.loginKeys == null) {
          throw const SocketLikeError();
        }
      },
    );
    expect(c.read(startupProvider).hasError, isTrue);
    expect(c.read(startupProvider).value, isNull);
    expect(c.read(sessionsProvider).value![record().id], isNotNull);
    final gate = find.byKey(const ValueKey('sec-current'));
    c.read(routerProvider).go('/more/settings/new-recovery-key');
    await settle(tester);
    await tester.enterText(gate, 'correct horse battery');
    await tester.tap(find.byKey(const ValueKey('sec-current-check')));
    for (var i = 0; i < 100 && gate.evaluate().isNotEmpty; i++) {
      await settle(tester);
    }
    expect(gate, findsNothing, reason: 'passed');
    final hold = opener.hold = Completer<void>();
    await switchTo(tester, c, other.id);
    expect(wait, findsOneWidget);
    expect(content, findsNothing);
    await tester.pump(const Duration(milliseconds: 500));
    expect(spinner, findsOneWidget);
    expect(content, findsNothing);
    hold.complete();
    await settle(tester);
    expect(c.read(sessionsProvider).value![other.id], isNotNull);
    expect(gate, findsOneWidget, reason: 'asked for the next profile');
    await closeFake(tester, c);
  });

  // Review A of PR 159, minor 2.
  testWidgets('an open strict profile left, the app locked and unlocked '
      'meanwhile, then back: its password is asked again', (tester) async {
    final (:file, :opener, :vault, :c) = await start(
      tester,
      strict: true,
      other: other,
      pin: '123456',
    );
    final lock = c.read(appLockProvider).value!;
    await tester.runAsync(() => lock.unlock(pw('123456')));
    await settle(tester);
    await enter(tester, 'correct horse battery');
    expect(content, findsOneWidget);
    final hold = opener.hold = Completer<void>();
    await switchTo(tester, c, other.id);
    everyFrame(tester, () => expect(content, findsNothing));
    lock.lock();
    await tester.pump();
    expect(find.byKey(const ValueKey('lock-screen')), findsOneWidget);
    await tester.runAsync(() => lock.unlock(pw('123456')));
    await tester.pump();
    await switchTo(tester, c, record().id);
    await tester.pump(const Duration(milliseconds: 500));
    expect(spinner, findsOneWidget);
    hold.complete();
    await settle(tester);
    expect(unlockScreen, findsOneWidget);
    expect(c.read(sessionsProvider).value![record().id], isNull);
    await closeFake(tester, c);
  });

  testWidgets('two quick switches there and back between profiles with '
      'PINs: the PIN of the other one is refused', (tester) async {
    final (:file, :opener, :vault, :c) = await start(
      tester,
      strict: false,
      other: other,
      profilePin: '135790',
      otherPin: '246813',
    );
    await pin(tester, '135790');
    expect(content, findsOneWidget);
    final hold = opener.hold = Completer<void>();
    await switchTo(tester, c, other.id);
    await switchTo(tester, c, record().id);
    expect(content, findsNothing);
    hold.complete();
    await settle(tester);
    expect(find.byKey(ValueKey('pin-${record().id}')), findsOneWidget);
    await pin(tester, '246813');
    expect(pinScreen, findsOneWidget);
    expect(content, findsNothing);
    await pin(tester, '135790');
    expect(content, findsOneWidget);
    await closeFake(tester, c);
  });

  testWidgets('a password sent on the screen of one strict profile does not '
      'open the next one', (tester) async {
    final next = record(strict: true, id: other.id, name: other.name);
    final (:file, :opener, :vault, :c) = await start(
      tester,
      strict: true,
      other: next,
    );
    final field = find.byKey(const ValueKey('profile-unlock-field'));
    final hold = opener.hold = Completer<void>();
    // Both profiles are on one storage: the password would fit.
    await tester.enterText(field, 'correct horse battery');
    await tester.tap(find.byKey(const ValueKey('profile-unlock')));
    await tester.pump();
    await switchTo(tester, c, next.id);
    expect(unlockScreen, findsNothing);
    hold.complete();
    await settle(tester);
    expect(find.byKey(ValueKey('unlock-${next.id}')), findsOneWidget);
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    expect(content, findsNothing);
    expect(opener.opened, isNot(contains(next.id)));
    expect(c.read(sessionsProvider).value![next.id], isNull);
    await closeFake(tester, c);
  });

  final gate = find.byKey(const ValueKey('sec-current'));

  /// Two profiles; the storage password entered on a security screen of the
  /// first one, then another section opened.
  Future<ProviderContainer> passed(
    WidgetTester tester, {
    double width = 412,
  }) async {
    final (:file, :opener, :vault, :c) = await start(
      tester,
      strict: false,
      other: other,
    );
    tester.view.physicalSize = Size(width, 915);
    await settle(tester);
    c.read(routerProvider).go('/more/settings/new-recovery-key');
    await settle(tester);
    await tester.enterText(gate, 'correct horse battery');
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('sec-current-check')));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await settle(tester, done: () => gate.evaluate().isEmpty);
    expect(gate, findsNothing, reason: 'passed');
    c.read(routerProvider).go('/photos');
    await settle(tester);
    return c;
  }

  testWidgets('a switch drops the screens of the profile left: a storage '
      'password entered there does not count for the next one', (tester) async {
    final c = await passed(tester);
    await tester.runAsync(
      () => c.read(profilesProvider.notifier).setDefault(other.id),
    );
    await settle(tester);
    expect(c.read(sessionsProvider).value![other.id], isNotNull);
    c.read(routerProvider).go('/more/settings/new-recovery-key');
    await settle(tester);
    expect(gate, findsOneWidget, reason: 'asked for the next profile');
    await closeAll();
  });

  // With a change of layout too: check of PR 140, N1.
  for (final (how, from, to) in [
    ('', 412.0, 412.0),
    (', also when it turns wide meanwhile', 412.0, 1000.0),
    (', also when it turns narrow meanwhile', 1000.0, 412.0),
  ]) {
    testWidgets(
      'a switch that ends before any frame is drawn drops them too$how',
      (tester) async {
        final c = await passed(tester, width: from);
        await tester.runAsync(
          () => c.read(profilesProvider.notifier).setDefault(other.id),
        );
        // Real I/O and microtasks, but no pump: no frame.
        for (var i = 0; i < 500 && c.read(startupProvider).isLoading; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.idle();
        }
        expect(c.read(startupProvider).value, other.id);
        expect(c.read(startupProvider).isLoading, isFalse);
        tester.view.physicalSize = Size(to, 915);
        await settle(tester);
        expect(content, findsOneWidget);
        c.read(routerProvider).go('/more/settings/new-recovery-key');
        await settle(tester);
        expect(gate, findsOneWidget, reason: 'asked for the next profile');
        // Opened in the test's fake time: closed in it too.
        unawaited(c.read(sessionsProvider).value!.closeAll());
        await settle(tester);
      },
    );
  }

  testWidgets('the current profile removed: its screens are dropped', (
    tester,
  ) async {
    final c = await passed(tester);
    await tester.runAsync(
      () => c.read(profilesProvider.notifier).remove(record().id),
    );
    await settle(tester);
    expect(c.read(sessionsProvider).value![other.id], isNotNull);
    c.read(routerProvider).go('/more/settings/new-recovery-key');
    await settle(tester);
    expect(gate, findsOneWidget, reason: 'asked for the next profile');
    await closeAll();
  });

  // Review A of PR 140, B1: [leave] makes [other] the current one; its
  // record cannot be written once it is open, so the start-up path fails.
  for (final (how, leave) in [
    ('switched to', (Profiles p) => p.setDefault('p-0000000b')),
    ('current after a removal', (Profiles p) => p.remove('p-0000000a')),
  ]) {
    testWidgets('a locked profile $how whose opening fails after its session '
        'is open: its PIN, the content in no frame', (tester) async {
      var had = false;
      final (:file, :opener, :vault, :c) = await start(
        tester,
        strict: false,
        other: other,
        otherPin: '246813',
        onWrite: (next) {
          final now = next.byId(other.id)?.loginKeys != null;
          if (had && !now) throw const SocketLikeError();
          had = now;
        },
      );
      final profiles = c.read(profilesProvider.notifier);
      unawaited(
        profiles.put(
          other.copyWith(
            // Known: no other write of the record comes after the failed one.
            passwordUnset: false,
            loginKeys: AcceptedKeys(
              hash: opener.made.keysHash,
              keyVersion: opener.made.keys.currentVersion,
            ),
          ),
        ),
      );
      await settle(tester);
      everyFrame(tester, () {
        if (c.read(sessionsProvider).value?[other.id] != null) {
          expect(content, findsNothing);
        }
      });
      await tester.runAsync(() => leave(profiles));
      await settle(tester);
      expect(c.read(startupProvider).hasError, isTrue);
      expect(c.read(sessionsProvider).value![other.id], isNotNull);
      expect(pinScreen, findsOneWidget);
      await closeAll();
    });
  }

  testWidgets('a profile added later whose lock cannot be read stays shut', (
    tester,
  ) async {
    final vault = _LockReadFails()..only = other.id;
    final (:file, :opener, vault: _, :c) = await start(
      tester,
      strict: false,
      vault: vault,
    );
    expect(content, findsOneWidget);
    await tester.runAsync(
      () => ProfileKeyStore(
        vault,
        crypto,
      ).saveMasters(other.id, opener.made.keys, strict: false),
    );
    final profiles = c.read(profilesProvider.notifier);
    unawaited(profiles.put(other));
    await settle(tester);
    expect(content, findsOneWidget);
    await tester.runAsync(() => profiles.setDefault(other.id));
    await settle(tester);
    expect(c.read(sessionsProvider).value![other.id], isNotNull);
    expect(lockError, findsOneWidget);
    expect(content, findsNothing);
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    await tester.tap(find.text(l.frRetry));
    await settle(tester);
    expect(tester.takeException(), isNull);
    expect(lockError, findsOneWidget);
    vault.error = null;
    await tester.tap(find.text(l.frRetry));
    await settle(tester);
    expect(tester.takeException(), isNull);
    expect(lockError, findsNothing);
    expect(content, findsOneWidget);
    await closeAll();
  });

  testWidgets(
    'switched to a profile that does not open: its banner, not an empty '
    'window',
    (tester) async {
      final (:file, :opener, :vault, :c) = await start(
        tester,
        strict: false,
        other: other,
      );
      opener.broken.add(other.id);
      await tester.runAsync(
        () => c.read(profilesProvider.notifier).setDefault(other.id),
      );
      await settle(tester);
      expect(wait, findsNothing);
      expect(find.byKey(const ValueKey('startup-error')), findsOneWidget);
      await closeAll();
    },
  );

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
    LockKind? ownLock() =>
        c.read(profileLocksProvider).value!.kindOf(record().id);
    expect(ownLock(), isNotNull);
    await settle(tester, done: () => ownLock() == null);
    expect((await file.read()).profiles.single.strict, isTrue);
    expect(ownLock(), isNull);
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

  /// Null: they are read again.
  Object? error = StateError('vault locked');

  /// Only the lock of this profile fails.
  String? only;

  @override
  Future<Uint8List?> read(String name) async {
    if (name.startsWith('mnemos.') && name.endsWith('.lock.kind')) {
      final failing = only == null || name == ProfileLocks.kindName(only!);
      if (error case final e? when failing) throw e;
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

/// A vault whose profile-lock entries are read only once [gate] completes.
final class _SlowLocks implements KeyVault {
  final _inner = MemoryKeyVault();
  final gate = Completer<void>();
  bool asked = false;

  @override
  Future<Uint8List?> read(String name) async {
    if (name.endsWith('.lock.kind') && name.startsWith('mnemos.p')) {
      asked = true;
      await gate.future;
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

/// [inner], with [onWrite] asked before each write (it may throw).
final class _HookedFile implements ProfilesFile {
  _HookedFile(this.inner, this.onWrite);
  final MemoryProfilesFile inner;
  final void Function(ProfileList next) onWrite;

  @override
  Future<ProfileList> read() => inner.read();

  @override
  Future<void> write(ProfileList l) async {
    onWrite(l);
    await inner.write(l);
  }
}

/// The last run ended with an error: a banner from the first frame on.
final class _Crashed extends CrashOffer {
  @override
  bool build() => true;
}
