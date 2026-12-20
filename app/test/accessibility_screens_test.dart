// Accessibility of the stage 3 screens (requirements 8.7; stage 3 review,
// finding В15): the lock screen, the security screens, the storage unlock,
// the profile switcher, the profile lock and strict mode, the wizard's
// steps and its country picker — tap targets (Android and iOS), labels,
// text contrast in light and dark, and the font at 200% without overflow.
// accessibility_test.dart keeps the 3a screens.

import 'dart:async';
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
import 'package:mnemos/src/core/sessions.dart';
import 'package:mnemos/src/first_run/first_run.dart' show FirstRunStage;
import 'package:mnemos/src/first_run/first_run_providers.dart';
import 'package:mnemos/src/first_run/first_run_screen.dart';
import 'package:mnemos/src/first_run/telegram_session.dart';
import 'package:mnemos/src/lock/app_lock.dart';
import 'package:mnemos/src/lock/lock_providers.dart';
import 'package:mnemos/src/lock/profile_lock.dart';
import 'package:mnemos/src/security/key_changes.dart';
import 'package:mnemos/src/security/storage_unlock_screen.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart'
    show FoundChannel, LoginPassword;
import 'package:mnemos_ui/mnemos_ui.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:sqlite3/sqlite3.dart';

import 'first_run/fakes.dart';
import 'lock/fake_hasher.dart';
import 'support.dart';

late CryptoPrimitives crypto;

Uint8List _b(String s) => Uint8List.fromList(utf8.encode(s));

const _currentPassword = 'the current storage password';

/// The security screens' profile: every change succeeds at once.
final class _Keys implements KeyChanges {
  @override
  AccountStatus get accountStatus => AccountStatus.ok;
  @override
  bool get passwordUnset => false;
  @override
  bool get recoveryKeyUnseen => false;
  @override
  bool get keysCopyStuck => false;
  @override
  List<ChannelProblem> get channelProblems => const [];
  @override
  bool get rotationPending => false;
  @override
  int get keyVersion => 1;
  @override
  int? get wonRotation => null;
  @override
  Future<KeysUpdateResult> changePassword(Uint8List p) async =>
      KeysUpdateResult.done;
  @override
  Future<(KeysUpdateResult, RecoveryKey)> newRecoveryKey({
    void Function()? beforeSend,
  }) async {
    beforeSend?.call();
    return (KeysUpdateResult.done, RecoveryKey.generate(crypto));
  }

  @override
  Future<RotationResult> rotate(Uint8List p) async =>
      RotationResult.won(RecoveryKey.generate(crypto), verified: true);
  @override
  Future<int> reencrypt({int limit = 1 << 30}) async => 0;
  @override
  RotationStatus rotationStatus() => const RotationStatus.none();
  @override
  Future<bool> checkPassword(Uint8List p) async =>
      utf8.decode(p) == _currentPassword;
  @override
  Future<bool> checkRecoveryKey(List<String> w) async => false;
}

final class _Unlock implements KeysUnlock {
  @override
  Future<void> withPassword(Uint8List password) async =>
      throw const WrongPasswordException();
  @override
  Future<void> withWords(List<String> w) async =>
      throw const WrongRecoveryKeyException();
}

/// Opens a storage made in memory (the profile with its own PIN is open
/// behind its gate).
final class _MemoryOpener implements ProfileOpener {
  final channel = InMemoryChannelBackend(chatId: -11);
  late OpenedStorage made;
  final dbs = <Database>[];

  Future<void> make() async {
    made = await createStorage(
      crypto: crypto,
      channel: channel,
      password: _b('correct horse battery'),
      keysService: _fastKeys(),
    );
    made.recoveryKey?.dispose();
  }

  @override
  Future<bool> checkStrict(ProfileRecord r, Uint8List password) async => false;
  @override
  Future<ProfileConfig> config(
    ProfileRecord r, {
    required bool unattended,
    AcceptedKeys? loginKeys,
    StrictSecret? secret,
  }) async {
    final db = sqlite3.openInMemory();
    dbs.add(db);
    return ProfileConfig(
      id: r.id,
      db: db,
      sqlite: sqlite3,
      backend: channel,
      keys: made.keys,
      storageId: made.storageId,
      deviceId: r.deviceId,
      deviceName: 'test',
      sources: (_) => null,
      sinks: (k, {required resumeAt}) async => MemorySink(),
      batchDelay: Duration.zero,
      loginKeys: AcceptedKeys(
        hash: made.keysHash,
        keyVersion: made.keys.currentVersion,
      ),
    );
  }
}

/// What a test closes at its end, while the app is still there (the
/// open profiles' work).
final _atEnd = <Future<void> Function(WidgetTester tester)>[];

Future<void> _end(WidgetTester tester) async {
  for (final f in _atEnd) {
    await f(tester);
  }
  _atEnd.clear();
}

/// A strict profile is locked without its secret; nothing else is opened
/// by these tests.
final class _LockedOpener implements ProfileOpener {
  @override
  Future<bool> checkStrict(ProfileRecord r, Uint8List password) async => false;
  @override
  Future<ProfileConfig> config(
    ProfileRecord r, {
    required bool unattended,
    AcceptedKeys? loginKeys,
    StrictSecret? secret,
  }) async {
    if (r.strict && secret == null) throw ProfileLocked(r);
    throw StateError('not opened in the accessibility tests');
  }
}

final _record = ProfileRecord(
  id: 'p-0000000a',
  name: 'Mnemos',
  chatId: -1,
  storageId: Uint8List(16),
  deviceId: Uint8List(16),
  passwordUnset: false,
);

MemoryProfilesFile _profiles([List<ProfileRecord>? list]) {
  final l = list ?? [_record];
  return MemoryProfilesFile(ProfileList(l, defaultId: l.first.id));
}

ProviderContainer _container(WidgetTester tester) =>
    ProviderScope.containerOf(tester.element(find.byType(MnemosApp)));

/// Real I/O runs, then the frames settle.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pumpAndSettle();
  }
}

/// Taps the widget with [key], scrolled into view (a large font may push
/// it down), with real time for the work it starts.
Future<void> _tap(WidgetTester tester, String key) async {
  final f = find.byKey(ValueKey(key));
  await tester.ensureVisible(f);
  await tester.pumpAndSettle();
  await tester.runAsync(() async {
    await tester.tap(f);
    await Future<void>.delayed(const Duration(milliseconds: 50));
  });
  await _settle(tester);
}

/// Polls (real time and fake time) until [f] finds something.
Future<void> _waitFor(WidgetTester tester, Finder f) async {
  for (var i = 0; i < 100 && f.evaluate().isEmpty; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
  expect(f, findsWidgets);
  await tester.pumpAndSettle();
}

// ---------------------------------------------------------------- lock

Future<void> _lockScreen(
  WidgetTester tester,
  SettingsStore store,
  LockKind kind,
) async {
  final vault = MemoryKeyVault();
  final lock = AppLock(
    vault: vault,
    hasher: FakeHasher(),
    random: crypto.randomBytes,
  );
  await lock.load();
  await lock.setSecret(
    kind,
    _b(kind == LockKind.pin ? '246810' : 'пароль приложения'),
  );
  await pumpApp(
    tester,
    store: store,
    vault: vault,
    profiles: _profiles(),
    overrides: [
      cryptoProvider.overrideWith((ref) async => crypto),
      lockHasherProvider.overrideWith((ref) async => FakeHasher()),
    ],
  );
  await _settle(tester);
  expect(find.byKey(const ValueKey('lock-screen')), findsOneWidget);
}

// ------------------------------------------------------------ security

Future<void> _security(
  WidgetTester tester,
  SettingsStore store,
  String path, {
  bool pass = true,
}) async {
  await pumpApp(
    tester,
    store: store,
    size: const Size(420, 900),
    profiles: _profiles(),
    overrides: [
      lockHasherProvider.overrideWith((ref) async => FakeHasher()),
      cryptoProvider.overrideWith((ref) async => crypto),
      keyChangesProvider.overrideWith((ref) => _Keys()),
    ],
  );
  _container(tester).read(routerProvider).go(path);
  await _settle(tester);
  expect(find.byKey(const ValueKey('sec-current')), findsOneWidget);
  if (!pass) return;
  await tester.enterText(
    find.byKey(const ValueKey('sec-current')),
    _currentPassword,
  );
  await _tap(tester, 'sec-current-check');
  expect(find.byKey(const ValueKey('sec-current')), findsNothing);
}

Future<void> _storageUnlock(WidgetTester tester, SettingsStore store) async {
  await pumpApp(
    tester,
    store: store,
    profiles: _profiles(),
    overrides: [
      cryptoProvider.overrideWith((ref) async => crypto),
      keysUnlockProvider.overrideWith((ref, id) => _Unlock()),
    ],
  );
  _container(tester)
      .read(keysNoticesProvider.notifier)
      .set(_record.id, KeysNotice.passwordNeeded);
  await _settle(tester);
  await _tap(tester, 'keys-notice-enter');
  // A lazy list: with a large font the field is built once scrolled to.
  await tester.scrollUntilVisible(
    find.byKey(const ValueKey('keys-unlock-field')),
    200,
    scrollable: find.byType(Scrollable).hitTestable().last,
  );
  await tester.pumpAndSettle();
  expect(find.byKey(const ValueKey('keys-unlock-field')), findsOneWidget);
}

// ------------------------------------------------------------ profiles

Future<void> _switcher(WidgetTester tester, SettingsStore store) async {
  await pumpApp(
    tester,
    store: store,
    profiles: _profiles([
      _record,
      ProfileRecord(
        id: 'p-0000000b',
        name: 'Работа',
        chatId: -2,
        storageId: Uint8List(16),
        deviceId: Uint8List(16),
      ),
    ]),
  );
  await _tap(tester, 'profile-avatar');
  expect(find.byKey(const ValueKey('profile-p-0000000b')), findsOneWidget);
}

Future<void> _profileLock(
  WidgetTester tester,
  SettingsStore store, {
  required bool strict,
  bool pin = true,
}) async {
  final vault = MemoryKeyVault();
  final ProfileOpener opener;
  if (strict) {
    opener = _LockedOpener();
  } else {
    final m = _MemoryOpener();
    await tester.runAsync(m.make);
    opener = m;
    _atEnd.add((t) async {
      await t.runAsync(() async {
        await (await _container(t).read(sessionsProvider.future)).closeAll();
      });
      for (final d in m.dbs) {
        d.close();
      }
    });
    if (pin) {
      await ProfileLocks(
        vault: vault,
        hasher: () async => FakeHasher(),
        random: (n) async => crypto.randomBytes(n),
      ).set(_record.id, LockKind.pin, _b('246813'));
    }
  }
  final r = ProfileRecord(
    id: _record.id,
    name: 'Работа',
    chatId: -11,
    storageId: Uint8List(16),
    deviceId: Uint8List(16),
    strict: strict,
  );
  await pumpApp(
    tester,
    store: store,
    vault: vault,
    profiles: _profiles([r]),
    overrides: [
      cryptoProvider.overrideWith((ref) async => crypto),
      lockHasherProvider.overrideWith((ref) async => FakeHasher()),
      telegramBuildProvider.overrideWithValue(
        const TelegramBuild(apiId: 1, apiHash: 'test', testDc: true),
      ),
      profileOpenerProvider.overrideWith((ref) async => opener),
      supportDirProvider.overrideWithValue('no-support-dir'),
    ],
  );
  await _settle(tester);
  if (strict || pin) {
    final screen = strict ? 'profile-locked' : 'profile-pin';
    expect(find.byKey(ValueKey(screen)), findsOneWidget);
  }
}

/// «Замок приложения» of an open profile, then the tile with [key].
Future<void> _appLockTile(
  WidgetTester tester,
  SettingsStore store,
  String key,
) async {
  await _profileLock(tester, store, strict: false, pin: false);
  _container(tester).read(routerProvider).go('/more/settings/app-lock');
  await _settle(tester);
  await tester.scrollUntilVisible(
    find.byKey(ValueKey(key)),
    200,
    scrollable: find.byType(Scrollable).hitTestable().last,
  );
  await _tap(tester, key);
}

// -------------------------------------------------------------- wizard

/// Opens the profiles the wizard writes, on the channels of [channels]
/// (the further login of 4d-2 needs the first one open).
final class _WizardOpener implements ProfileOpener {
  _WizardOpener(this.channels);
  final Map<int, InMemoryChannelBackend> channels;
  late ProfileKeyStore keys;
  final dbs = <Database>[];

  @override
  Future<bool> checkStrict(ProfileRecord r, Uint8List password) async => false;
  @override
  Future<ProfileConfig> config(
    ProfileRecord r, {
    required bool unattended,
    AcceptedKeys? loginKeys,
    StrictSecret? secret,
  }) async {
    final db = sqlite3.openInMemory();
    dbs.add(db);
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

/// A list whose writes never end.
final class _HeldProfilesFile implements ProfilesFile {
  @override
  Future<ProfileList> read() async => ProfileList.empty;
  @override
  Future<void> write(ProfileList l) => Completer<void>().future;
}

/// The wizard of a build that can log in; [tg] stands for Telegram. With
/// [sessions], further clients are started for further storages (4d-2)
/// and the profiles written are opened.
Future<FakeSession> _wizard(
  WidgetTester tester,
  SettingsStore store, {
  FakeSessions Function(FakeSession tg)? sessions,
  ProfilesFile? profiles,
}) async {
  final support = Directory.systemTemp.createTempSync('mnemos_a11y');
  addTearDown(() => support.deleteSync(recursive: true));
  final tg = FakeSession(<int, InMemoryChannelBackend>{});
  final opener = sessions == null ? null : _WizardOpener(tg.channels);
  if (opener != null) {
    _atEnd.add((t) async {
      await t.runAsync(() async {
        await (await _container(t).read(coreHostProvider.future)).dispose();
      });
      for (final d in opener.dbs) {
        d.close();
      }
    });
  }
  await pumpApp(
    tester,
    store: store,
    profiles: profiles ?? MemoryProfilesFile(),
    overrides: [
      telegramBuildProvider.overrideWithValue(
        const TelegramBuild(apiId: 1, apiHash: 'test', testDc: true),
      ),
      telegramSessionsProvider.overrideWithValue(
        sessions?.call(tg) ?? FakeSessions(tg),
      ),
      supportDirProvider.overrideWithValue(support.path),
      cryptoProvider.overrideWith((ref) async => crypto),
      firstRunKeysServiceProvider.overrideWithValue(_fastKeys()),
      profileOpenerProvider.overrideWith((ref) async {
        if (opener == null) return _LockedOpener();
        opener.keys = await ref.watch(profileKeysProvider.future);
        return opener;
      }),
    ],
  );
  expect(find.byType(FirstRunScreen), findsOneWidget);
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 200)),
  );
  await tester.pumpAndSettle();
  return tg;
}

KeysService _fastKeys() => KeysService(
  crypto,
  opsLimit: KeysFormat.minOpsLimit,
  memLimitKiB: KeysFormat.minMemLimitKiB,
);

/// Welcome → «По номеру телефона».
Future<FakeSession> _toPhone(WidgetTester tester, SettingsStore store) async {
  final tg = await _wizard(tester, store);
  await _tap(tester, 'fr-next');
  await _tap(tester, 'fr-method-phone');
  expect(find.byKey(const ValueKey('fr-country')), findsOneWidget);
  return tg;
}

/// The number and the code: the search runs after it.
Future<void> _logIn(WidgetTester tester, FakeSession tg) async {
  await _tap(tester, 'fr-next');
  await _tap(tester, 'fr-method-phone');
  await tester.enterText(find.byKey(const ValueKey('fr-field')), '+99966');
  await tester.pump();
  await _tap(tester, 'fr-next');
  await tester.runAsync(() async {
    await tester.enterText(find.byKey(const ValueKey('fr-field')), '22222');
    await Future<void>.delayed(const Duration(milliseconds: 100));
  });
}

/// A spinner keeps the frames busy: time goes on without settling.
Future<void> _spin(WidgetTester tester, Finder f) async {
  for (var i = 0; i < 100 && f.evaluate().isEmpty; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
  expect(f, findsWidgets);
  for (var i = 0; i < 3; i++) {
    // Real time too: the files the work wrote are closed.
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void _stageIs(WidgetTester tester, FirstRunStage stage) =>
    expect(_container(tester).read(firstRunProvider).value!.stage, stage);

/// A tap that starts work under a spinner: never settled.
Future<void> _tapGo(WidgetTester tester, String key) async {
  final f = find.byKey(ValueKey(key));
  await tester.ensureVisible(f);
  await tester.pump();
  await tester.runAsync(() async {
    await tester.tap(f);
    await Future<void>.delayed(const Duration(milliseconds: 50));
  });
  await tester.pump(const Duration(milliseconds: 50));
}

/// A storage made in [id] by another device, with [password] or without.
Future<void> _storageIn(
  WidgetTester tester,
  FakeSession tg,
  int id, {
  String? password,
}) => tester.runAsync(() async {
  final ch = tg.channels[id] = InMemoryChannelBackend(chatId: id);
  if (password == null) {
    await createStorage(
      crypto: crypto,
      channel: ch,
      prepared: prepareStorage(crypto: crypto, keysService: _fastKeys()),
    );
    return;
  }
  final made = await createStorage(
    crypto: crypto,
    channel: ch,
    password: _b(password),
    keysService: _fastKeys(),
  );
  made.recoveryKey?.dispose();
  made.keys.dispose();
});

FoundChannel _channel(int id, String title) => FoundChannel(
  chatId: id,
  title: title,
  kind: StorageChannelKind.storage,
  isOwner: true,
  check: const ChannelCheck(),
);

// --------------------------------------------------------------- cases

typedef _Open = Future<void> Function(WidgetTester tester, SettingsStore s);

final Map<String, _Open> _screens = {
  'lock screen, PIN': (t, s) => _lockScreen(t, s, LockKind.pin),
  'lock screen, password': (t, s) => _lockScreen(t, s, LockKind.password),
  'security: the current-secret gate': (t, s) =>
      _security(t, s, '/more/settings/change-password', pass: false),
  'security: the current-secret gate, recovery key': (t, s) async {
    await _security(t, s, '/more/settings/new-recovery-key', pass: false);
    await _tap(t, 'sec-current-mode');
  },
  'security: change password': (t, s) =>
      _security(t, s, '/more/settings/change-password'),
  'security: new recovery key': (t, s) =>
      _security(t, s, '/more/settings/new-recovery-key'),
  'security: new recovery key, the words shown': (t, s) async {
    await _security(t, s, '/more/settings/new-recovery-key');
    await _tap(t, 'sec-new-key');
    await _tap(t, 'sec-new-key-confirm');
    expect(find.byType(RecoveryWordsGrid), findsOneWidget);
  },
  'security: rotate main key': (t, s) =>
      _security(t, s, '/more/settings/rotate-key'),
  'storage unlock': _storageUnlock,
  'profile switcher sheet': _switcher,
  'profile lock (own PIN)': (t, s) => _profileLock(t, s, strict: false),
  'strict mode: profile locked': (t, s) => _profileLock(t, s, strict: true),
  'profile lock: the choice': (t, s) async {
    await _appLockTile(t, s, 'pf-lock');
    expect(find.byKey(const ValueKey('pf-lock-pin')), findsOneWidget);
  },
  'strict mode: turning it on': (t, s) async {
    await _appLockTile(t, s, 'pf-strict');
    expect(find.byKey(const ValueKey('pf-strict-password')), findsOneWidget);
  },
  'wizard: welcome': (t, s) => _wizard(t, s),
  'wizard: phone': (t, s) => _toPhone(t, s),
  'wizard: country picker sheet': (t, s) async {
    await _toPhone(t, s);
    await _tap(t, 'fr-country');
    expect(find.byKey(const ValueKey('fr-country-search')), findsOneWidget);
  },
  'wizard: code': (t, s) async {
    await _toPhone(t, s);
    await t.enterText(find.byKey(const ValueKey('fr-field')), '+99966');
    await t.pump();
    await _tap(t, 'fr-next');
    expect(find.byKey(const ValueKey('fr-code-phone')), findsOneWidget);
  },
  'wizard: 2FA password': (t, s) async {
    final tg = await _toPhone(t, s);
    tg.emit(const LoginPassword(hint: 'pet', hasRecoveryEmail: false));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('fr-forgot')), findsOneWidget);
  },
  'wizard: storages list': (t, s) async {
    final tg = await _wizard(t, s);
    await _storageIn(t, tg, -401, password: 'password of -401!');
    await _storageIn(t, tg, -402, password: 'password of -402!');
    tg.found = [_channel(-401, 'Личное'), _channel(-402, 'Работа')];
    await _logIn(t, tg);
    await _waitFor(t, find.byKey(const ValueKey('fr-connect')));
  },
  'wizard: second device': (t, s) async {
    final tg = await _wizard(t, s);
    await _storageIn(t, tg, -300);
    tg.found = [_channel(-300, 'Mnemos')];
    await _logIn(t, tg);
    await _waitFor(t, find.byKey(const ValueKey('fr-second-device')));
  },
  // Review of PR 102, minor 7: the wizard steps В15 had not covered.
  'wizard: unlock (the password of a found storage)': (t, s) async {
    final tg = await _wizard(t, s);
    await _storageIn(t, tg, -401, password: 'password of -401!');
    tg.found = [_channel(-401, 'Личное')];
    await _logIn(t, tg);
    await _waitFor(t, find.byKey(const ValueKey('fr-unlock')));
  },
  'wizard: first device gone': (t, s) async {
    final tg = await _wizard(t, s);
    await _storageIn(t, tg, -300);
    tg.found = [_channel(-300, 'Mnemos')];
    await _logIn(t, tg);
    await _waitFor(t, find.byKey(const ValueKey('fr-second-device')));
    await _tap(t, 'fr-first-gone');
    expect(find.byKey(const ValueKey('fr-first-gone-text')), findsOneWidget);
  },
  'wizard: start over, the word typed': (t, s) async {
    final tg = await _wizard(t, s);
    await _storageIn(t, tg, -300);
    tg.found = [_channel(-300, 'Mnemos')];
    await _logIn(t, tg);
    await _waitFor(t, find.byKey(const ValueKey('fr-second-device')));
    await _tap(t, 'fr-first-gone');
    await _tap(t, 'fr-to-start-over');
    expect(find.byKey(const ValueKey('fr-start-over-text')), findsOneWidget);
    final word = find.byKey(const ValueKey('fr-start-over-word'));
    await t.ensureVisible(word);
    await t.enterText(word, 'удалить');
    await t.pumpAndSettle();
  },
  'wizard: «cannot create», channels of the user': (t, s) async {
    final tg = await _wizard(t, s);
    tg
      ..restricted = true
      ..found = [
        FoundChannel(
          chatId: -301,
          title: 'Мой канал',
          kind: StorageChannelKind.other,
          isOwner: true,
          check: const ChannelCheck(),
        ),
      ];
    await _logIn(t, tg);
    await _waitFor(t, find.byKey(const ValueKey('fr-problem')));
  },
  // «Работаю…»: a new storage published, its profile never written (the
  // list's write does not end). The stage «done» draws the same widget for
  // one frame before the app opens.
  'wizard: working (a new storage)': (t, s) async {
    final tg = await _wizard(t, s, profiles: _HeldProfilesFile());
    await _logIn(t, tg);
    await _spin(t, find.byType(CircularProgressIndicator));
    _stageIs(t, FirstRunStage.working);
  },
  // «Подключаю «Работа»…»: the second of two checked storages opening.
  'wizard: working (connecting one of several)': (t, s) async {
    final tg = await _wizard(t, s, sessions: FakeSessions.new);
    await _storageIn(t, tg, -401, password: 'password of -401!');
    await _storageIn(t, tg, -402, password: 'password of -402!');
    tg.found = [_channel(-401, 'Личное'), _channel(-402, 'Работа')];
    await _logIn(t, tg);
    await _waitFor(t, find.byKey(const ValueKey('fr-connect')));
    await _tap(t, 'fr-connect');
    await t.enterText(
      find.byKey(const ValueKey('fr-unlock')),
      'password of -401!',
    );
    await _tapGo(t, 'fr-next');
    await _waitFor(t, find.byKey(const ValueKey('fr-unlock')));
    // The second one's channel never answers: «Подключаю…» stays.
    tg.channels[-402]!
      ..latency = const Duration(milliseconds: 1)
      ..sleep = (_) => Completer<void>().future;
    await t.enterText(
      find.byKey(const ValueKey('fr-unlock')),
      'password of -402!',
    );
    await _tapGo(t, 'fr-next');
    await _spin(t, find.byType(CircularProgressIndicator));
    _stageIs(t, FirstRunStage.working);
    expect(_container(t).read(firstRunProvider).value!.queueTotal, 2);
  },
  'wizard: extra login of a second storage': (t, s) async {
    final tg = await _wizard(t, s, sessions: FakeSessions.new);
    await _storageIn(t, tg, -401, password: 'password of -401!');
    await _storageIn(t, tg, -402, password: 'password of -402!');
    tg.found = [_channel(-401, 'Личное'), _channel(-402, 'Работа')];
    await _logIn(t, tg);
    await _waitFor(t, find.byKey(const ValueKey('fr-connect')));
    await _tap(t, 'fr-connect');
    await t.enterText(
      find.byKey(const ValueKey('fr-unlock')),
      'password of -401!',
    );
    await _tapGo(t, 'fr-next');
    await _waitFor(t, find.byKey(const ValueKey('fr-unlock')));
    await t.enterText(
      find.byKey(const ValueKey('fr-unlock')),
      'password of -402!',
    );
    await _tapGo(t, 'fr-next');
    await _waitFor(t, find.byKey(const ValueKey('fr-later')));
    expect(find.byKey(const ValueKey('fr-method-phone')), findsOneWidget);
  },
  'wizard: search failed': (t, s) async {
    final tg = await _wizard(t, s);
    tg.findFails = const NetworkError('offline');
    await _logIn(t, tg);
    await _waitFor(t, find.byKey(const ValueKey('fr-search-failed')));
  },
};

void main() {
  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
  });

  for (final dark in [false, true]) {
    for (final e in _screens.entries) {
      testWidgets('В15, requirements 8.7: guidelines: ${e.key} '
          '(${dark ? 'dark' : 'light'})', (tester) async {
        final store = await newStore(platform: UiPlatform.android);
        await store.set('theme_mode', dark ? 'dark' : 'light');
        final handle = tester.ensureSemantics();
        await e.value(tester, store);
        expect(tester.takeException(), isNull);
        await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
        await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
        await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
        await expectLater(tester, meetsGuideline(textContrastGuideline));
        await _end(tester);
        handle.dispose();
      });
    }
  }

  for (final e in _screens.entries) {
    testWidgets('В15, requirements 8.7: font 200% without overflow: '
        '${e.key}', (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final store = await newStore(platform: UiPlatform.android);
      await e.value(tester, store);
      expect(tester.takeException(), isNull);
      await _end(tester);
    });
  }
}
