// Requirements 8.5 and 4.1: the wipe after wrong tries never destroys the
// only key of a storage without a password — of any profile of the device,
// open or not, listed or only published by an interrupted first run; the
// red banner names a profile without a password, whichever is open; the
// features that need a password stay closed while it is not known.
import 'dart:convert';
import 'dart:io';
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
import 'package:mnemos/src/first_run/telegram_session.dart' show TelegramBuild;
import 'package:mnemos/src/first_run/first_run.dart';
import 'package:mnemos/src/first_run/first_run_providers.dart';
import 'package:mnemos/src/lock/app_lock.dart';
import 'package:mnemos/src/lock/lock_providers.dart';
import 'package:mnemos/src/security/security_screens.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:sqlite3/sqlite3.dart';

import 'first_run/fakes.dart';
import 'lock/fake_hasher.dart';
import 'support.dart';

late CryptoPrimitives crypto;

KeysService fastKeys() => KeysService(
  crypto,
  opsLimit: KeysFormat.minOpsLimit,
  memLimitKiB: KeysFormat.minMemLimitKiB,
);

Uint8List b(String s) => Uint8List.fromList(utf8.encode(s));

ProfileRecord rec(String id, String name, {bool? unset}) => ProfileRecord(
  id: id,
  name: name,
  chatId: -1,
  storageId: Uint8List(16),
  deviceId: Uint8List(16),
  passwordUnset: unset,
);

/// Opens a profile on its in-memory channel.
final class _Opener implements ProfileOpener {
  _Opener(this.channels);
  final Map<int, InMemoryChannelBackend> channels;
  late ProfileKeyStore keys;
  final opened = <String>[];

  @override
  Future<bool> checkStrict(ProfileRecord r, Uint8List password) async => false;

  @override
  Future<ProfileConfig> config(
    ProfileRecord r, {
    required bool unattended,
    AcceptedKeys? loginKeys,
    StrictSecret? secret,
  }) async {
    opened.add(r.id);
    final db = sqlite3.openInMemory();
    addTearDown(db.close);
    return ProfileConfig(
      id: r.id,
      db: db,
      sqlite: sqlite3,
      backend: channels[r.chatId]!,
      keys: (await keys.loadMasters(r.id))!,
      storageId: r.storageId,
      deviceId: r.deviceId,
      deviceName: 'test',
      sources: (_) => null,
      sinks: (k, {required resumeAt}) async => MemorySink(),
      batchDelay: Duration.zero,
      loginKeys: loginKeys,
    );
  }
}

void main() {
  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
  });

  late MnemosL10n l;

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pumpAndSettle();
    }
  }

  ProviderContainer containerOf(WidgetTester tester) =>
      ProviderScope.containerOf(tester.element(find.byType(MnemosApp)));

  AppLock lockOf(WidgetTester tester) =>
      containerOf(tester).read(appLockProvider).requireValue;

  void go(WidgetTester tester, String path) =>
      containerOf(tester).read(routerProvider).go(path);

  /// A PIN lock in [vault]; with [armed], the wipe after 5 wrong tries
  /// confirmed before (the setting on).
  Future<SettingsStore> lockedStore(
    MemoryKeyVault vault, {
    bool armed = false,
  }) async {
    final lock = AppLock(
      vault: vault,
      hasher: FakeHasher(),
      random: crypto.randomBytes,
    );
    await lock.load();
    await lock.setSecret(LockKind.pin, b('246810'));
    final store = await newStore(platform: UiPlatform.windows);
    if (armed) {
      await store.set('wipe_attempts', 5);
      await store.set('wipe_after_failures', true);
      expect(await lock.armWipe(b('246810'), 5), isTrue);
    }
    lock.dispose();
    return store;
  }

  Future<void> unlock(WidgetTester tester) async {
    await tester.enterText(find.byKey(const ValueKey('lock-field')), '246810');
    await tester.tap(find.byKey(const ValueKey('lock-unlock')));
    await settle(tester);
  }

  Future<void> tapWipe(WidgetTester tester) async {
    final tile = find.byKey(const ValueKey('setting-wipe_after_failures'));
    await tester.ensureVisible(tile);
    await tester.pumpAndSettle();
    await tester.tap(tile);
    await settle(tester);
  }

  Future<SettingsStore> pump(
    WidgetTester tester,
    MemoryProfilesFile profiles, {
    MemoryKeyVault? vault,
    SettingsStore? store,
    String? support,
  }) async {
    l = await MnemosL10n.delegate.load(const Locale('ru'));
    final s = await pumpApp(
      tester,
      size: const Size(1280, 2400),
      platform: UiPlatform.windows,
      store: store,
      vault: vault,
      profiles: profiles,
      overrides: [
        cryptoProvider.overrideWith((ref) async => crypto),
        lockHasherProvider.overrideWith((ref) async => FakeHasher()),
        if (support != null) supportDirProvider.overrideWithValue(support),
      ],
    );
    await settle(tester);
    return s;
  }

  testWidgets('8.5: the default profile has a password, another does not: '
      'the wipe cannot be turned on («Сначала защитите «Работа»» in the '
      'settings and in the refusal); after «Защитить» there it can', (
    tester,
  ) async {
    final vault = MemoryKeyVault();
    final store = await lockedStore(vault);
    final file = MemoryProfilesFile(
      ProfileList([
        rec('p-0000000a', 'Личное', unset: false),
        rec('p-0000000b', 'Работа', unset: true),
      ], defaultId: 'p-0000000a'),
    );
    await pump(tester, file, vault: vault, store: store);
    await unlock(tester);
    go(tester, '/more/settings/security');
    await settle(tester);
    final named = l.wpProtectFirstNamed('Работа');
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('wipe-blocked')),
        matching: find.text(named),
      ),
      findsOneWidget,
    );
    await tapWipe(tester);
    expect(find.text(named), findsNWidgets(2), reason: 'and the refusal');
    expect(find.text(l.wpTitle), findsNothing);
    expect(store.value('wipe_after_failures'), isFalse);
    expect(lockOf(tester).wipeArmed, isFalse);

    // «Защитить» in «Работа»: the sessions keep the new state in its record
    // (ProfileSessions.onFlagsChanged, sessions_test.dart).
    await rememberPasswordState(
      containerOf(tester).read(profilesProvider.notifier),
      'p-0000000b',
      unset: false,
      accepted: true,
    );
    await settle(tester);
    expect(find.byKey(const ValueKey('wipe-blocked')), findsNothing);
    await tapWipe(tester);
    expect(find.text(l.wpTitle), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('wipe-secret')), '246810');
    await tester.tap(find.byKey(const ValueKey('wipe-confirm')));
    await settle(tester);
    expect(store.value('wipe_after_failures'), isTrue);
    expect(lockOf(tester).wipeArmedLimit, 10);
    expect(lockOf(tester).triesBeforeWipe, 10);
  });

  testWidgets('8.5: a wipe confirmed earlier does not fire while another '
      'profile has no password — wrong PINs wipe nothing; it counts again '
      'once that profile has one', (tester) async {
    final vault = MemoryKeyVault();
    final store = await lockedStore(vault, armed: true);
    final file = MemoryProfilesFile(
      ProfileList([
        rec('p-0000000a', 'Личное', unset: false),
        rec('p-0000000b', 'Работа', unset: true),
      ], defaultId: 'p-0000000a'),
    );
    await pump(tester, file, vault: vault, store: store);
    final lock = lockOf(tester);
    expect(lock.locked, isTrue);
    expect(lock.wipeArmed, isTrue);
    expect(lock.triesBeforeWipe, isNull);
    for (var i = 0; i < 5; i++) {
      await tester.enterText(
        find.byKey(const ValueKey('lock-field')),
        '111111',
      );
      await tester.tap(find.byKey(const ValueKey('lock-unlock')));
      await settle(tester);
    }
    expect(lock.wiped, isFalse);
    expect(lock.wipePending, isFalse);
    expect(file.list.profiles, hasLength(2));
    expect(vault.values.keys, contains(AppLock.hashName));
    // The same armed wipe counts once every storage has a password.
    await rememberPasswordState(
      containerOf(tester).read(profilesProvider.notifier),
      'p-0000000b',
      unset: false,
      accepted: true,
    );
    expect(lock.triesBeforeWipe, isNotNull);
  });

  testWidgets('8.5, 4.1: a profile whose password state is not known (never '
      'opened since): the wipe is refused and the app lock stays behind '
      '«Защитить»', (tester) async {
    final file = MemoryProfilesFile(
      ProfileList([rec('p-0000000a', 'Личное')], defaultId: 'p-0000000a'),
    );
    final store = await pump(tester, file);
    go(tester, '/more/settings/app-lock');
    await settle(tester);
    expect(find.byKey(const ValueKey('protect-first')), findsOneWidget);
    expect(find.byKey(const ValueKey('al-set-pin')), findsNothing);
    go(tester, '/more/settings/security');
    await settle(tester);
    await tapWipe(tester);
    expect(find.text(l.protectFirstText), findsOneWidget);
    expect(store.value('wipe_after_failures'), isFalse);
  });

  testWidgets('8.5, CRYPTO_SPEC 10: a first run that published its storage '
      'and is not listed yet: an armed wipe does not count', (tester) async {
    final support = Directory.systemTemp.createTempSync('mnemos_pw');
    addTearDown(() => support.deleteSync(recursive: true));
    final sep = Platform.pathSeparator;
    final dir = Directory('${support.path}${sep}profiles${sep}p-0000000c')
      ..createSync(recursive: true);
    File('${dir.path}$sep${FirstRun.publishedMarker}').writeAsStringSync('{}');
    final vault = MemoryKeyVault();
    final store = await lockedStore(vault, armed: true);
    final file = MemoryProfilesFile(
      ProfileList([
        rec('p-0000000a', 'Личное', unset: false),
      ], defaultId: 'p-0000000a'),
    );
    await pump(tester, file, vault: vault, store: store, support: support.path);
    expect(lockOf(tester).wipeArmed, isTrue);
    expect(lockOf(tester).triesBeforeWipe, isNull);
    // Listed (finishInterrupted): known now.
    File('${dir.path}$sep${FirstRun.publishedMarker}').deleteSync();
    expect(lockOf(tester).triesBeforeWipe, 5);
  });

  testWidgets('ПР-10: another profile without a password: the red banner '
      'names it over the open one; «Защитить» switches to it first', (
    tester,
  ) async {
    final file = MemoryProfilesFile(
      ProfileList([
        rec('p-0000000a', 'Личное', unset: false),
        rec('p-0000000b', 'Работа', unset: true),
      ], defaultId: 'p-0000000a'),
    );
    await pump(tester, file);
    go(tester, '/photos');
    await settle(tester);
    final banner = tester.widget<SeverityBanner>(
      find.byKey(const ValueKey('pw-unset')),
    );
    expect(banner.severity, Severity.error);
    expect(banner.text, l.pwUnsetBannerNamed('Работа'));
    await tester.tap(find.byKey(const ValueKey('pw-protect')));
    await settle(tester);
    expect(file.list.defaultId, 'p-0000000b');
    expect(find.byType(ProtectScreen), findsOneWidget);
  });

  test(
    'review of PR 64, Б1: «no password» in a record becomes «has one» '
    'only by the flags of an accepted file; «not known» changes nothing',
    () async {
      final file = MemoryProfilesFile(
        ProfileList([rec('p-0000000a', 'Личное', unset: true)]),
      );
      final c = ProviderContainer(
        overrides: [profilesFileProvider.overrideWithValue(file)],
      );
      addTearDown(c.dispose);
      final profiles = c.read(profilesProvider.notifier);
      await c.read(profilesProvider.future);
      await rememberPasswordState(
        profiles,
        'p-0000000a',
        unset: null,
        accepted: false,
      );
      expect(file.list.byId('p-0000000a')!.passwordUnset, isTrue);
      // The login keys' flags, not an accepted file yet.
      await rememberPasswordState(
        profiles,
        'p-0000000a',
        unset: false,
        accepted: false,
      );
      expect(file.list.byId('p-0000000a')!.passwordUnset, isTrue);
      await rememberPasswordState(
        profiles,
        'p-0000000a',
        unset: false,
        accepted: true,
      );
      expect(file.list.byId('p-0000000a')!.passwordUnset, isFalse);
      // «No password» is the safe side: written from any source.
      await rememberPasswordState(
        profiles,
        'p-0000000a',
        unset: true,
        accepted: false,
      );
      expect(file.list.byId('p-0000000a')!.passwordUnset, isTrue);
    },
  );

  /// A first run killed after it published a storage without a password
  /// (marker and MK in place, not listed), with the wipe armed; [listed]
  /// adds a profile with a password that the device already had. The app
  /// starts and finishes the run.
  Future<({MemoryProfilesFile file, SettingsStore store, _Opener opener})>
  interrupted(WidgetTester tester, {required bool listed}) async {
    final support = Directory.systemTemp.createTempSync('mnemos_pw');
    addTearDown(() => support.deleteSync(recursive: true));
    final channels = <int, InMemoryChannelBackend>{};
    final vault = MemoryKeyVault();
    final keys = ProfileKeyStore(vault, crypto);
    final sep = Platform.pathSeparator;
    Future<(InMemoryChannelBackend, OpenedStorage)> storage(
      int chatId,
      String? password,
    ) async {
      final channel = InMemoryChannelBackend(chatId: chatId);
      channels[chatId] = channel;
      final s = password == null
          ? await createStorage(
              crypto: crypto,
              channel: channel,
              prepared: prepareStorage(crypto: crypto, keysService: fastKeys()),
            )
          : await createStorage(
              crypto: crypto,
              channel: channel,
              password: b(password),
              keysService: fastKeys(),
            );
      s.recoveryKey?.dispose();
      return (channel, s);
    }

    final records = <ProfileRecord>[];
    if (listed) {
      final (_, a) = await storage(-1001, 'correct horse battery staple');
      await keys.saveMasters('p-0000000a', a.keys, strict: false);
      await keys.databaseKey('p-0000000a', create: true);
      records.add(
        ProfileRecord(
          id: 'p-0000000a',
          name: 'Личное',
          chatId: -1001,
          storageId: a.storageId,
          deviceId: crypto.randomBytes(16),
          passwordUnset: false,
        ),
      );
    }
    final (channel, s) = await storage(-1002, null);
    expect(s.passwordUnset, isTrue);
    await keys.saveMasters('p-0000000d', s.keys, strict: false);
    final dir = Directory('${support.path}${sep}profiles${sep}p-0000000d')
      ..createSync(recursive: true);
    File('${dir.path}$sep${FirstRun.publishedMarker}').writeAsStringSync(
      jsonEncode({
        'chat_id': channel.chatId,
        'storage_id': hexOf(s.storageId),
        'user_id': 7,
        'test_dc': true,
        'keys_hash': hexOf(s.keysHash),
        'key_version': s.keys.currentVersion,
        'flags': s.flags,
      }),
    );
    final store = await lockedStore(vault, armed: true);
    final file = MemoryProfilesFile(
      ProfileList(records, defaultId: records.firstOrNull?.id),
    );
    final opener = _Opener(channels);
    l = await MnemosL10n.delegate.load(const Locale('ru'));
    await pumpApp(
      tester,
      size: const Size(1280, 2400),
      platform: UiPlatform.windows,
      store: store,
      vault: vault,
      profiles: file,
      overrides: [
        cryptoProvider.overrideWith((ref) async => crypto),
        lockHasherProvider.overrideWith((ref) async => FakeHasher()),
        telegramBuildProvider.overrideWithValue(
          const TelegramBuild(apiId: 1, apiHash: 'test', testDc: true),
        ),
        telegramSessionsProvider.overrideWithValue(
          FakeSessions(FakeSession(channels)),
        ),
        supportDirProvider.overrideWithValue(support.path),
        firstRunKeysServiceProvider.overrideWithValue(fastKeys()),
        profileOpenerProvider.overrideWith((ref) async {
          opener.keys = await ref.watch(profileKeysProvider.future);
          return opener;
        }),
      ],
    );
    await unlock(tester);
    for (var i = 0; i < 60 && file.list.byId('p-0000000d') == null; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    await settle(tester);
    return (file: file, store: store, opener: opener);
  }

  // The start-up path runs once per process (first_run_providers.dart):
  // this test comes before any other that gives an opener.
  testWidgets('8.5: a first run killed after publishing, finished at start '
      'next to a profile with a password: the armed wipe goes off; the red '
      'banner names the finished one', (tester) async {
    final (:file, :store, :opener) = await interrupted(tester, listed: true);
    expect(file.list.byId('p-0000000d')!.passwordUnset, isTrue);
    expect(store.value('wipe_after_failures'), isFalse);
    expect(lockOf(tester).wipeArmed, isFalse);
    // The reason is kept: «Защитить» turns it back on (decision 1б).
    expect(lockOf(tester).wipeSuspendedLimit, 5);
    for (var i = 0; i < 60 && opener.opened.isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    await settle(tester);
    expect(opener.opened, ['p-0000000a']);
    go(tester, '/photos');
    await settle(tester);
    expect(
      tester
          .widget<SeverityBanner>(find.byKey(const ValueKey('pw-unset')))
          .text,
      l.pwUnsetBannerNamed('Mnemos'),
    );
  });

  testWidgets('8.5: the same with no other profile (the wizard finishes '
      'it): the armed wipe goes off', (tester) async {
    final (:file, :store, opener: _) = await interrupted(tester, listed: false);
    expect(file.list.byId('p-0000000d')!.passwordUnset, isTrue);
    expect(file.list.defaultId, 'p-0000000d');
    expect(store.value('wipe_after_failures'), isFalse);
    expect(lockOf(tester).wipeArmed, isFalse);
    expect(lockOf(tester).wipeSuspendedLimit, 5);
  });
}
