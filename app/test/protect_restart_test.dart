// Review of PR 64: a storage made without a password, then a restart
// before its first opening finished (Б1), and the wipe after wrong tries
// turned off for it and back on after «Защитить» (В5, owner's decision
// 1б; after a killed process only once unlocked, decision 3б). The app's
// own path: the wizard's last step (`openNewProfile`), the start-up
// opening, the real core and «Защитить» on its screen.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/core/core_providers.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/profile_keys.dart';
import 'package:mnemos/src/core/profile_opener.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/first_run/first_run.dart' show FirstRun;
import 'package:mnemos/src/first_run/first_run_providers.dart';
import 'package:mnemos/src/first_run/telegram_session.dart' show TelegramBuild;
import 'package:mnemos/src/lock/app_lock.dart';
import 'package:mnemos/src/lock/lock_providers.dart';
import 'package:mnemos/src/providers.dart';
import 'package:mnemos/src/security/recovery_key_state.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:sqlite3/sqlite3.dart';

import 'lock/fake_hasher.dart';
import 'support.dart';

late CryptoPrimitives crypto;

KeysService fastKeys() => KeysService(
  crypto,
  opsLimit: KeysFormat.minOpsLimit,
  memLimitKiB: KeysFormat.minMemLimitKiB,
);

Uint8List b(String s) => Uint8List.fromList(utf8.encode(s));

const pin = '246810';

/// Gives the [Ref] of a container: the wizard's last step takes one.
final _refProvider = Provider<Ref>((ref) => ref);

/// `profiles.json` in memory whose writes can be held (a slow disk).
final class _HeldProfilesFile implements ProfilesFile {
  ProfileList list = ProfileList.empty;

  /// Holds every write until completed.
  Completer<void>? gate;

  @override
  Future<ProfileList> read() async => list;

  @override
  Future<void> write(ProfileList l) async {
    await gate?.future;
    list = l;
  }
}

/// A key store whose deletion of the hint's mark is held until
/// [releaseNotice] (a slow platform store; verifier of PR 64): the hint
/// must still be shown once.
final class _SlowVault implements KeyVault {
  final _inner = MemoryKeyVault();
  Map<String, Uint8List> get values => _inner.values;
  final _held = Completer<void>();

  /// Lets the held deletion go (before the test ends).
  void releaseNotice() {
    if (!_held.isCompleted) _held.complete();
  }

  @override
  Future<Uint8List?> read(String name) => _inner.read(name);
  @override
  Future<void> write(String name, Uint8List value) => _inner.write(name, value);
  @override
  Future<void> delete(String name) async {
    if (name == AppLock.wipeResumedName) await _held.future;
    return _inner.delete(name);
  }

  @override
  Future<void> deletePrefix(String prefix) => _inner.deletePrefix(prefix);
  @override
  Future<List<String>> names() => _inner.names();
}

/// What survives a restart of the app on one device: the key store, the
/// settings, `profiles.json`, the profiles' databases and the channels.
final class _Device {
  _Device() {
    dir = Directory.systemTemp.createTempSync('mnemos_b1');
    keys = ProfileKeyStore(vault, crypto);
  }

  final vault = _SlowVault();
  late final ProfileKeyStore keys;
  final file = _HeldProfilesFile();
  final channels = <int, InMemoryChannelBackend>{};
  late final Directory dir;
  late SettingsStore store;
  final _dbs = <Database>[];

  /// Opening fails this many times (no network, a TDLib error).
  int failOpens = 0;
  final opened = <String>[];

  Future<void> init({bool lock = false, bool armed = false}) async {
    store = await newStore(platform: UiPlatform.windows);
    if (!lock) return;
    final l = AppLock(vault: vault, hasher: FakeHasher(), random: rnd);
    await l.load();
    await l.setSecret(LockKind.pin, b(pin));
    if (armed) {
      await store.set('wipe_attempts', 5);
      await store.set('wipe_after_failures', true);
      expect(await l.armWipe(b(pin), 5), isTrue);
    }
    l.dispose();
  }

  Uint8List rnd(int n) => crypto.randomBytes(n);

  /// A storage made on this device without a password, as the wizard
  /// leaves it before its last step: the MK and the database key stored.
  /// With [password], one made with a password.
  Future<(ProfileRecord, OpenedStorage)> newStorage(
    String id,
    int chat, {
    String? password,
  }) async {
    final channel = InMemoryChannelBackend(chatId: chat);
    channels[chat] = channel;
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
    expect(s.passwordUnset, password == null);
    await keys.saveMasters(id, s.keys, strict: false);
    await keys.databaseKey(id, create: true);
    return (
      ProfileRecord(
        id: id,
        name: id,
        chatId: chat,
        storageId: s.storageId,
        deviceId: rnd(16),
      ),
      s,
    );
  }

  String dbPath(String id) => '${dir.path}${Platform.pathSeparator}$id.db';

  Future<ProfileConfig> config(
    ProfileRecord r, {
    AcceptedKeys? loginKeys,
  }) async {
    if (failOpens > 0) {
      failOpens--;
      throw const NetworkError('no network');
    }
    opened.add(r.id);
    final db = sqlite3.open(dbPath(r.id));
    _dbs.add(db);
    return ProfileConfig(
      id: r.id,
      db: db,
      sqlite: sqlite3,
      // A new client on the same channel: it carries on from the last one
      // (InMemoryChannelBackend.reopen copies the messages).
      backend: channels[r.chatId] = channels[r.chatId]!.reopen(),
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

  void dispose() {
    for (final db in _dbs) {
      db.close();
    }
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows: a database file still held a moment; a temporary folder.
    }
  }

  List<Override> overrides() => [
    settingsStoreProvider.overrideWithValue(store),
    platformProvider.overrideWithValue(UiPlatform.windows),
    diagnosticsProvider.overrideWith((ref) async => fakeDiagnostics),
    profilesFileProvider.overrideWithValue(file),
    keyVaultProvider.overrideWithValue(vault),
    cryptoProvider.overrideWith((ref) async => crypto),
    lockHasherProvider.overrideWith((ref) async => FakeHasher()),
    telegramBuildProvider.overrideWithValue(
      const TelegramBuild(apiId: 1, apiHash: 'test', testDc: true),
    ),
    profileOpenerProvider.overrideWith((ref) async => _Opener(this)),
    supportDirProvider.overrideWithValue(dir.path),
  ];

  /// The wizard's last step for [r] (`FirstRun.finish`), in a process
  /// that is then killed: nothing opens the profile.
  Future<void> finishWizard(ProfileRecord r, OpenedStorage s) async {
    final c = ProviderContainer(overrides: overrides());
    try {
      await openNewProfile(c.read(_refProvider), r, s, newStorage: true);
    } finally {
      c.dispose();
    }
  }
}

final class _Opener implements ProfileOpener {
  _Opener(this.device);
  final _Device device;

  @override
  Future<bool> checkStrict(ProfileRecord r, Uint8List password) async => false;

  @override
  Future<ProfileConfig> config(
    ProfileRecord r, {
    required bool unattended,
    AcceptedKeys? loginKeys,
    StrictSecret? secret,
  }) => device.config(r, loginKeys: loginKeys);
}

void main() {
  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
  });

  late MnemosL10n l;

  Future<void> settle(WidgetTester tester, [int rounds = 5]) async {
    for (var i = 0; i < rounds; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pumpAndSettle();
    }
  }

  ProviderContainer containerOf(WidgetTester tester) =>
      ProviderScope.containerOf(tester.element(find.byType(MnemosApp)));

  Future<void> waitFor(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(done(), isTrue);
    await settle(tester);
  }

  /// Starts the app on [d] (a new process); unlocks it with [lock].
  Future<void> start(
    WidgetTester tester,
    _Device d, {
    bool lock = false,
  }) async {
    l = await MnemosL10n.delegate.load(const Locale('ru'));
    // A previous run of the app ends first (the process was killed).
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
    tester.view
      ..physicalSize = const Size(1280, 2400)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.localesTestValue = const [Locale('ru', 'RU')];
    addTearDown(tester.platformDispatcher.clearLocalesTestValue);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ...d.overrides(),
          wallpaperAccentProvider.overrideWith((ref) async => null),
          linkOpenerProvider.overrideWithValue((_) async => true),
        ],
        child: const MnemosApp(),
      ),
    );
    await settle(tester);
    if (lock) {
      await tester.enterText(find.byKey(const ValueKey('lock-field')), pin);
      await tester.tap(find.byKey(const ValueKey('lock-unlock')));
      await settle(tester);
    }
  }

  /// Waits for the start-up path to open the default profile.
  Future<void> opened(WidgetTester tester, _Device d, String id) async {
    await waitFor(
      tester,
      () => containerOf(tester).read(sessionsProvider).value?[id] != null,
    );
    // Its journal read: what it knows of its keys settles.
    await tester.runAsync(
      () =>
          containerOf(tester)
              .read(sessionsProvider)
              .value![id]!
              .profile
              .flush(),
    );
    await settle(tester);
  }

  StoragePasswords passwords(WidgetTester tester) =>
      containerOf(tester).read(storagePasswordsProvider);

  /// The red banner names a storage without a password; the wipe after
  /// wrong tries cannot be turned on.
  Future<void> looksUnprotected(WidgetTester tester, _Device d) async {
    containerOf(tester).read(routerProvider).go('/photos');
    await settle(tester);
    expect(find.byKey(const ValueKey('pw-unset')), findsOneWidget);
    expect(passwords(tester).wipeAllowed, isFalse);
    expect(d.file.list.profiles.first.passwordUnset, isTrue);
  }

  /// «Защитить» on its screen, with the app lock's [pin] if it is on.
  Future<void> protect(WidgetTester tester, {bool lock = false}) async {
    containerOf(tester).read(routerProvider).go('/photos');
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('pw-protect')));
    await settle(tester);
    if (lock) {
      await tester.enterText(find.byKey(const ValueKey('protect-lock')), pin);
      await tester.tap(find.byKey(const ValueKey('protect-lock-check')));
      await settle(tester);
    }
    const p = 'a brand new long storage password';
    await tester.enterText(find.byKey(const ValueKey('sec-pw')), p);
    await tester.enterText(find.byKey(const ValueKey('sec-pw2')), p);
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('protect-go')));
    await waitFor(
      tester,
      () => find.byKey(const ValueKey('protect-done')).evaluate().isNotEmpty,
    );
  }

  testWidgets('Б1: made without a password, the process killed before the '
      'first opening, then at every step of it — the red banner stays, the '
      'wipe stays refused, the login keys go only once opened; «Защитить» '
      'works and its new state reaches the record through the app', (
    tester,
  ) async {
    final d = _Device();
    addTearDown(d.dispose);
    await d.init();
    final (r, s) = await d.newStorage('p-0000000a', -1001);
    await d.finishWizard(r, s);
    // Killed before the first opening: the record carries what it knows.
    final made = d.file.list.byId(r.id)!;
    expect(made.passwordUnset, isTrue);
    expect(made.loginKeys, isNotNull, reason: 'kept until the first opening');
    expect(made.loginKeys!.passwordUnset, isTrue);
    expect(d.file.list.defaultId, r.id);
    final afterWizard = d.file.list;

    // 1. The first opening fails (no network); the app is closed.
    d.failOpens = 1;
    await start(tester, d);
    await waitFor(tester, () => d.failOpens == 0);
    expect(d.opened, isEmpty);
    expect(d.file.list.byId(r.id)!.loginKeys, isNotNull);
    expect(passwords(tester).wipeAllowed, isFalse);

    // 2. A new start opens it: the login keys go into its database, then
    //    out of its record.
    await start(tester, d);
    await opened(tester, d, r.id);
    await looksUnprotected(tester, d);
    expect(d.file.list.byId(r.id)!.loginKeys, isNull);

    // 3. Killed after the opening, before the record lost its login keys
    //    (or profiles.json restored from that moment): the same again.
    d.file.list = afterWizard;
    await start(tester, d);
    await opened(tester, d, r.id);
    await looksUnprotected(tester, d);

    // 4. A plain restart: its database knows the accepted file.
    await start(tester, d);
    await opened(tester, d, r.id);
    await looksUnprotected(tester, d);
    final open = containerOf(tester).read(sessionsProvider).value![r.id]!;
    expect(open.profile.keysAccepted, isTrue);
    expect(open.profile.passwordUnset, isTrue);

    // «Защитить»: KeysFlagsChanged → onFlagsChanged → the record.
    await protect(tester);
    await waitFor(tester, () => d.file.list.byId(r.id)!.passwordUnset == false);
    containerOf(tester).read(routerProvider).go('/photos');
    await settle(tester);
    expect(find.byKey(const ValueKey('pw-unset')), findsNothing);
    expect(passwords(tester).wipeAllowed, isTrue);

    // And after a restart.
    await start(tester, d);
    await opened(tester, d, r.id);
    expect(passwords(tester).wipeAllowed, isTrue);
    expect(d.file.list.byId(r.id)!.passwordUnset, isFalse);
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
  });

  testWidgets('Б1: the profile\'s database lost and its record without login '
      'keys (the journal empty): its state is not known — the record\'s «no '
      'password» stands, the wipe stays refused, «Защитить» shows its form '
      'and fails without harm', (tester) async {
    final d = _Device();
    addTearDown(d.dispose);
    await d.init();
    final (r, s) = await d.newStorage('p-0000000a', -1001);
    await d.finishWizard(r, s);
    d.file.list = d.file.list.put(
      d.file.list.byId(r.id)!.copyWith(dropLoginKeys: true),
    );
    await start(tester, d);
    await opened(tester, d, r.id);
    final open = containerOf(tester).read(sessionsProvider).value![r.id]!;
    expect(open.profile.passwordUnset, isNull);
    await looksUnprotected(tester, d);
    await tester.tap(find.byKey(const ValueKey('pw-protect')));
    await settle(tester);
    const p = 'a brand new long storage password';
    await tester.enterText(find.byKey(const ValueKey('sec-pw')), p);
    await tester.enterText(find.byKey(const ValueKey('sec-pw2')), p);
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('protect-go')));
    await settle(tester, 10);
    expect(find.byKey(const ValueKey('protect-done')), findsNothing);
    expect(find.byKey(const ValueKey('protect-go')), findsOneWidget);
    expect(d.file.list.byId(r.id)!.passwordUnset, isTrue);
    expect(passwords(tester).wipeAllowed, isFalse);
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
  });

  group('В5, decision 1б: the wipe turned off for a storage without a '
      'password', () {
    /// The hint is shown, and only once, while the key store still holds
    /// its mark (a slow store): dismissed, no second one follows.
    Future<void> toldOnce(WidgetTester tester, _Device d, AppLock lock) async {
      expect(find.text(l.wpResumed(5)), findsOneWidget);
      expect(lock.wipeResumedNotice, isNull, reason: 'told once');
      // The gate is built again while the store is slow.
      await tester.runAsync(() => d.store.set('lock_on_screen_off', true));
      await settle(tester);
      tester
          .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger).first)
          .hideCurrentSnackBar();
      await settle(tester);
      expect(find.text(l.wpResumed(5)), findsNothing, reason: 'queued once');
      expect(d.vault.values.keys, contains(AppLock.wipeResumedName));
      d.vault.releaseNotice();
      await settle(tester);
      expect(d.vault.values.keys, isNot(contains(AppLock.wipeResumedName)));
    }

    Future<AppLock> lockOf(WidgetTester tester) =>
        containerOf(tester).read(appLockProvider.future);

    testWidgets('comes back on after «Защитить», with the hint; and stays on '
        'after a restart', (tester) async {
      final d = _Device();
      addTearDown(d.dispose);
      await d.init(lock: true, armed: true);
      final (r, s) = await d.newStorage('p-0000000a', -1001);
      await d.finishWizard(r, s);
      expect(d.store.value('wipe_after_failures'), isFalse);
      expect(d.vault.values.keys, isNot(contains(AppLock.wipeName)));
      expect(d.vault.values.keys, contains(AppLock.wipeSuspendedName));
      await start(tester, d, lock: true);
      await opened(tester, d, r.id);
      final lock = await lockOf(tester);
      expect(lock.wipeArmed, isFalse);
      expect(lock.wipeSuspendedLimit, 5);
      await protect(tester, lock: true);
      await waitFor(tester, () => lock.wipeArmed);
      expect(d.store.value('wipe_after_failures'), isTrue);
      expect(lock.wipeArmedLimit, 5);
      expect(lock.triesBeforeWipe, 5);
      await toldOnce(tester, d, lock);
      expect(d.vault.values.keys, isNot(contains(AppLock.wipeSuspendedName)));
      await start(tester, d, lock: true);
      expect((await lockOf(tester)).triesBeforeWipe, 5);
      expect(find.text(l.wpResumed(5)), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await settle(tester);
    });

    testWidgets('not turned back on while «Добавить профиль» has published a '
        'storage without a password (its folder not listed yet): decided by '
        'a fresh search, not the cached one (verifier of PR 64)', (
      tester,
    ) async {
      final d = _Device();
      addTearDown(d.dispose);
      await d.init(lock: true, armed: true);
      final (r, s) = await d.newStorage('p-0000000a', -1001);
      await d.finishWizard(r, s);
      await start(tester, d, lock: true);
      await opened(tester, d, r.id);
      // The cache of published folders is made now, before the folder.
      expect(passwords(tester).wipeAllowed, isFalse);
      final sep = Platform.pathSeparator;
      final folder = Directory('${d.dir.path}${sep}profiles${sep}p-0000000c')
        ..createSync(recursive: true);
      File('${folder.path}$sep${FirstRun.publishedMarker}').writeAsStringSync(
        jsonEncode({
          'chat_id': -1003,
          'storage_id': hexOf(Uint8List(16)),
          'user_id': 7,
          'test_dc': true,
          'keys_hash': hexOf(Uint8List(32)),
          'key_version': 1,
          'flags': 3,
        }),
      );
      final lock = await lockOf(tester);
      // The record follows the keys a moment later (a slow disk): until
      // then the profile list, and with it the cache, do not change.
      final gate = d.file.gate = Completer<void>();
      await protect(tester, lock: true);
      await settle(tester);
      expect(lock.wipeArmed, isFalse);
      expect(d.store.value('wipe_after_failures'), isFalse);
      expect(find.text(l.wpResumed(5)), findsNothing);
      gate.complete();
      d.file.gate = null;
      await waitFor(
        tester,
        () => d.file.list.byId(r.id)!.passwordUnset == false,
      );
      await settle(tester);
      expect(lock.wipeArmed, isFalse);
      expect(lock.wipeSuspendedLimit, 5);
      expect(d.store.value('wipe_after_failures'), isFalse);
      expect(find.text(l.wpResumed(5)), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await settle(tester);
    });

    testWidgets('turned off by the user: never turned on by «Защитить»', (
      tester,
    ) async {
      final d = _Device();
      addTearDown(d.dispose);
      await d.init(lock: true, armed: true);
      final (r0, s0) = await d.newStorage(
        'p-00000009',
        -1000,
        password: 'an older long storage password',
      );
      await d.finishWizard(r0, s0);
      // The user turns it off in the settings.
      await start(tester, d, lock: true);
      containerOf(tester).read(routerProvider).go('/more/settings/security');
      await settle(tester);
      final tile = find.byKey(const ValueKey('setting-wipe_after_failures'));
      await tester.ensureVisible(tile);
      await tester.pumpAndSettle();
      await tester.tap(tile);
      await settle(tester);
      expect(d.store.value('wipe_after_failures'), isFalse);
      expect((await lockOf(tester)).wipeArmed, isFalse);
      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      final (r, s) = await d.newStorage('p-0000000a', -1001);
      await d.finishWizard(r, s);
      expect(d.vault.values.keys, isNot(contains(AppLock.wipeSuspendedName)));
      await start(tester, d, lock: true);
      await opened(tester, d, r.id);
      await protect(tester, lock: true);
      await waitFor(
        tester,
        () => d.file.list.byId(r.id)!.passwordUnset == false,
      );
      await settle(tester);
      expect(d.store.value('wipe_after_failures'), isFalse);
      expect((await lockOf(tester)).wipeArmed, isFalse);
      expect(find.text(l.wpResumed(5)), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await settle(tester);
    });

    testWidgets('two storages without a password: «Защитить» in one leaves '
        'it off; it comes back once the other has one', (tester) async {
      final d = _Device();
      addTearDown(d.dispose);
      await d.init(lock: true, armed: true);
      final (r1, s1) = await d.newStorage('p-0000000a', -1001);
      await d.finishWizard(r1, s1);
      final (r2, s2) = await d.newStorage('p-0000000b', -1002);
      final c = ProviderContainer(overrides: d.overrides());
      await openNewProfile(
        c.read(_refProvider),
        r2,
        s2,
        newStorage: true,
        makeCurrent: false,
      );
      c.dispose();
      expect(d.file.list.defaultId, r1.id);
      await start(tester, d, lock: true);
      await opened(tester, d, r1.id);
      await protect(tester, lock: true);
      await waitFor(
        tester,
        () => d.file.list.byId(r1.id)!.passwordUnset == false,
      );
      final lock = await lockOf(tester);
      expect(lock.wipeArmed, isFalse);
      expect(lock.wipeSuspendedLimit, 5);
      expect(d.store.value('wipe_after_failures'), isFalse);
      expect(find.text(l.wpResumed(5)), findsNothing);
      // The other one gets its password (here, as its sessions keep it).
      await rememberPasswordState(
        containerOf(tester).read(profilesProvider.notifier),
        r2.id,
        unset: false,
        accepted: true,
      );
      await waitFor(tester, () => lock.wipeArmed);
      expect(d.store.value('wipe_after_failures'), isTrue);
      expect(find.text(l.wpResumed(5)), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await settle(tester);
    });

    testWidgets('the process killed after «Защитить» published the password, '
        'before the record and the wipe followed: the record follows at the '
        'next start, the wipe and its hint only once the user unlocks '
        '(decision 3б); killed again before that, still off', (tester) async {
      final d = _Device();
      addTearDown(d.dispose);
      await d.init(lock: true, armed: true);
      final (r, s) = await d.newStorage('p-0000000a', -1001);
      await d.finishWizard(r, s);
      // «Защитить» went out in a process that was then killed.
      final host = CoreHost(crypto: crypto);
      final p = await tester.runAsync(() async {
        final p = await host.openProfile(
          await d.config(
            d.file.list.byId(r.id)!,
            loginKeys: d.file.list.byId(r.id)!.loginKeys,
          ),
        );
        await p.flush();
        final res = await p.changePassword(
          b('a brand new long storage password'),
          keysService: fastKeys(),
        );
        expect(res, KeysUpdateResult.done);
        await host.dispose();
        return p;
      });
      expect(p!.passwordUnset, isFalse);
      expect(d.file.list.byId(r.id)!.passwordUnset, isTrue);
      expect(d.store.value('wipe_after_failures'), isFalse);

      /// Still locked: the record is known, the wipe stays off.
      Future<AppLock> stillOff() async {
        final lock = await lockOf(tester);
        await opened(tester, d, r.id);
        await waitFor(
          tester,
          () => d.file.list.byId(r.id)!.passwordUnset == false,
        );
        await settle(tester);
        expect(passwords(tester).wipeAllowed, isTrue);
        expect(lock.locked, isTrue);
        expect(lock.wipeArmed, isFalse);
        expect(lock.triesBeforeWipe, isNull);
        expect(lock.wipeSuspendedLimit, 5);
        expect(lock.wipeResumedNotice, isNull);
        expect(d.store.value('wipe_after_failures'), isFalse);
        expect(d.vault.values.keys, contains(AppLock.wipeSuspendedName));
        expect(d.vault.values.keys, isNot(contains(AppLock.wipeName)));
        return lock;
      }

      await start(tester, d);
      await stillOff();
      // Killed again before an unlock.
      await start(tester, d);
      final off = await stillOff();
      // N wrong PINs wipe nothing.
      for (var i = 0; i < 5; i++) {
        await tester.enterText(
          find.byKey(const ValueKey('lock-field')),
          '135799',
        );
        await tester.tap(find.byKey(const ValueKey('lock-unlock')));
        await settle(tester);
      }
      expect(off.wiped, isFalse);
      expect(off.locked, isTrue);
      expect(await d.keys.loadMasters(r.id), isNotNull);
      expect(d.file.list.byId(r.id), isNotNull);
      expect(off.wipeArmed, isFalse);
      // The pause after them waited out (the lock's stopwatch is real; a
      // restart starts a pause anew), then a start and a correct unlock.
      await d.vault.delete(AppLock.failuresName);
      await d.vault.delete(AppLock.pauseName);
      await start(tester, d);
      final lock = await stillOff();
      await tester.enterText(find.byKey(const ValueKey('lock-field')), pin);
      await tester.tap(find.byKey(const ValueKey('lock-unlock')));
      await waitFor(tester, () => lock.wipeArmed);
      expect(d.store.value('wipe_after_failures'), isTrue);
      expect(lock.wipeArmedLimit, 5);
      expect(lock.triesBeforeWipe, 5);
      await toldOnce(tester, d, lock);
      expect(d.vault.values.keys, isNot(contains(AppLock.wipeSuspendedName)));
      await tester.pumpWidget(const SizedBox());
      await settle(tester);
    });
  });
}
