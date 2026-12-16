// The first-run controller on a fake Telegram (docs/ARCHITECTURE.md 10).

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/profile_keys.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/first_run/first_run.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';
import 'package:sodium/sodium_sumo.dart';

import 'fakes.dart';

late CryptoPrimitives crypto;

KeysService fastKeys() => KeysService(
  crypto,
  opsLimit: KeysFormat.minOpsLimit,
  memLimitKiB: KeysFormat.minMemLimitKiB,
);

Uint8List pw(String s) => Uint8List.fromList(utf8.encode(s));

void main() {
  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
  });

  late Directory support;
  late MemoryKeyVault vault;
  late ProfileKeyStore keys;
  late FakeSession tg;
  late Map<int, InMemoryChannelBackend> channels;
  final finished = <(ProfileRecord, bool)>[];
  final current = <String>[];

  final settings = <String, Object>{};

  FirstRun wizard({
    bool desktop = false,
    ProfileList existing = const ProfileList([]),
    FakeSessions? sessions,
    Future<void> Function(ProfileRecord r)? onFinish,
  }) => FirstRun(
    telegram: sessions ?? FakeSessions(tg),
    askBackup: !desktop,
    setSetting: (k, v) async => settings[k] = v,
    desktop: desktop,
    keys: keys,
    crypto: crypto,
    supportDir: support.path,
    existing: existing,
    keysService: fastKeys(),
    signedInPause: Duration.zero,
    finish: (r, s, {required newStorage, makeCurrent = true}) async {
      // The keys are in the system store before the profile is listed.
      expect(await keys.loadMasters(r.id), isNotNull);
      await onFinish?.call(r);
      finished.add((r, newStorage));
      if (makeCurrent) current.add(r.id);
    },
  );

  setUp(() async {
    support = await Directory.systemTemp.createTemp('mnemos_first_run');
    vault = MemoryKeyVault();
    keys = ProfileKeyStore(vault, crypto);
    channels = {};
    tg = FakeSession(channels);
    finished.clear();
    current.clear();
    settings.clear();
  });
  tearDown(() => support.delete(recursive: true));

  Future<FirstRun> loggedIn() async {
    final w = wizard();
    await w.begin();
    expect(w.stage, FirstRunStage.login);
    await tg.submitPhone('+99966');
    await tg.submitCode('22222');
    // «Вход выполнен», then nothing found: a new storage at once, the
    // detailed setup here (the quick one has its own tests).
    await pumpUntil(() => w.stage == FirstRunStage.mode);
    w.chooseMode(quick: false);
    expect(w.stage, FirstRunStage.password);
    return w;
  }

  /// The storage is there: «Безопасность аккаунта», then the profile.
  Future<void> leaveSecurity(FirstRun w) async {
    expect(w.stage, FirstRunStage.security);
    expect(w.place.phase, WizardPhase.setup);
    await w.afterSecurity();
    expect(w.stage, FirstRunStage.protect);
  }

  test('a new storage: login, TTL on a tap, password, key, two words, '
      'a channel; the profile is listed last', () async {
    final w = await loggedIn();
    expect(w.place, (phase: WizardPhase.storage, step: 1, of: 4));
    await w.setPassword(pw('short'));
    expect(w.stage, FirstRunStage.password, reason: 'under 12 characters');
    await w.setPassword(pw('correct horse battery'));
    expect(w.stage, FirstRunStage.recoveryKey);
    final words = w.recoveryWords;
    expect(words, hasLength(24));
    w.toVerify();
    await w.verifyAndCreate('nope', 'nope');
    expect(w.problem, FirstRunProblem.wrongWords);
    await w.verifyAndCreate(
      words[w.checkWords[0]],
      ' ${words[w.checkWords[1]].toUpperCase()} ',
    );
    // Written at once (a killed app opens it), the session stays open
    // for the account security step (review).
    expect(finished, hasLength(1));
    expect(w.profileWritten, isTrue);
    expect(tg.closed, isFalse);
    // The account security step uses the wizard's session still.
    expect(w.security!.ttlDays, 180);
    await w.lengthenTtl();
    expect(w.security!.ttlDays, 730);
    await leaveSecurity(w);
    expect(tg.closed, isTrue, reason: 'closed when the step is left');
    expect(finished.single.$2, isTrue);
    final r = finished.single.$1;
    expect(r.chatId, -200);
    expect(r.userId, 777);
    expect(r.testDc, isTrue);
    expect(tg.closed, isTrue, reason: 'the profile opens its own client');
    expect(tg.loggedOut, isFalse);
    expect(await channels[-200]!.pinnedMessages(), isNotEmpty);
  });

  test(
    'the system «Назад» goes one step back; leaving after the login is '
    'asked; nothing while a write runs or once the storage is ready',
    () async {
      final w = wizard();
      expect(w.back(), WizardBack.exitApp);
      await w.begin();
      expect(w.back(), WizardBack.confirmLeave);
      expect(w.stage, FirstRunStage.login);
      await tg.submitPhone('+99966');
      await tg.submitCode('22222');
      await pumpUntil(() => w.stage == FirstRunStage.mode);
      // Nothing found: «Как настроить?» is the first step after the login.
      expect(w.back(), WizardBack.confirmLeave);
      w.chooseMode(quick: false);
      // The password goes back to the choice.
      expect(w.back(), WizardBack.stepped);
      expect(w.stage, FirstRunStage.mode);
      await w.findStorages();
      w.createNew();
      expect(w.stage, FirstRunStage.mode);
      expect(w.back(), WizardBack.stepped);
      expect(w.stage, FirstRunStage.storages);
      expect(w.back(), WizardBack.confirmLeave);
      w.createNew();
      w.chooseMode(quick: false);
      await w.setPassword(pw('correct horse battery'));
      final first = w.recoveryWords;
      w.toVerify();
      expect(w.back(), WizardBack.stepped);
      expect(w.stage, FirstRunStage.recoveryKey);
      // Back from the key: it is dropped, the next password makes a new one.
      expect(w.back(), WizardBack.stepped);
      expect(w.stage, FirstRunStage.password);
      await w.setPassword(pw('correct horse battery'));
      expect(w.recoveryWords, isNot(first));
      w.toVerify();
      final words = w.recoveryWords;
      // While the storage is written («Работаю…»), «Назад» does nothing.
      final creating = w.verifyAndCreate(
        words[w.checkWords[0]],
        words[w.checkWords[1]],
      );
      expect(w.busy, isTrue);
      expect(w.back(), WizardBack.ignored);
      expect(w.stage, isNot(FirstRunStage.verifyKey));
      await creating;
      expect(w.stage, FirstRunStage.security);
      expect(w.back(), WizardBack.ignored, reason: 'the storage is ready');
      await leaveSecurity(w);
      expect(w.back(), WizardBack.ignored);
      w.afterProtect(on: false);
      expect(w.stage, FirstRunStage.backup);
      w.afterBackup(on: true);
      expect(w.back(), WizardBack.stepped);
      expect(w.stage, FirstRunStage.backup);
      expect(w.back(), WizardBack.stepped);
      expect(w.stage, FirstRunStage.protect);
      w
        ..afterProtect(on: true)
        ..afterBackup(on: false)
        ..afterMirror(on: false);
      expect(w.stage, FirstRunStage.ready);
      expect((w.lockOn, w.backupOn, w.mirrorOn), (true, false, false));
      expect(w.back(), WizardBack.ignored);
      w.done();
      expect(w.stage, FirstRunStage.done);
      expect(finished, hasLength(1));
    },
  );

  test('Telegram refuses a channel: the user picks one made by hand, '
      'an unfit one is refused', () async {
    tg.restricted = true;
    final w = await loggedIn();
    await w.setPassword(pw('correct horse battery'));
    final words = w.recoveryWords;
    tg.found = [
      FoundChannel(
        chatId: -300,
        title: 'mine',
        kind: StorageChannelKind.other,
        isOwner: true,
        check: const ChannelCheck(autoDeleteSeconds: 86400),
      ),
      const FoundChannel(
        chatId: -301,
        title: 'mine too',
        kind: StorageChannelKind.other,
        isOwner: true,
        check: ChannelCheck.fine,
      ),
    ];
    await w.verifyAndCreate(words[w.checkWords[0]], words[w.checkWords[1]]);
    expect(w.stage, FirstRunStage.storages);
    expect(w.problem, FirstRunProblem.cannotCreateChannel);
    expect(w.restricted, isTrue);
    expect(finished, isEmpty);
    await w.useChannel(tg.found[0]);
    expect(w.problem, FirstRunProblem.channelUnfit);
    channels[-301] = InMemoryChannelBackend(chatId: -301);
    // The key already shown and checked stays: the storage is made at once.
    await w.useChannel(tg.found[1]);
    await leaveSecurity(w);
    expect(finished.single.$1.chatId, -301);
    final opened = await openStorage(
      crypto: crypto,
      channel: channels[-301]!,
      recoveryKey: RecoveryKey.fromWords(crypto, words),
      keysService: fastKeys(),
    );
    expect(opened.storageId, finished.single.$1.storageId);
  });

  test('an existing storage opens with the password or the 24 words', () async {
    final ch = InMemoryChannelBackend(chatId: -400);
    channels[-400] = ch;
    final made = await createStorage(
      crypto: crypto,
      channel: ch,
      password: pw('correct horse battery'),
      keysService: fastKeys(),
    );
    final words = made.recoveryKey!.toWords();
    final w = await loggedIn();
    await w.findStorages();
    const found = FoundChannel(
      chatId: -400,
      title: 'Mnemos',
      kind: StorageChannelKind.storage,
      isOwner: true,
      check: ChannelCheck.fine,
    );
    w.connect(found);
    await w.unlock(password: pw('wrong password!'));
    expect(w.problem, FirstRunProblem.wrongPassword);
    await w.unlock(words: ['abandon', 'ability']);
    expect(w.problem, FirstRunProblem.wrongRecoveryKey);
    await w.unlock(words: words);
    expect(w.createdHere, isFalse);
    await leaveSecurity(w);
    expect(finished.single.$2, isFalse);
    expect(finished.single.$1.storageId, made.storageId);
  });

  test('a failed creation never hangs and a retry reuses the channel it '
      'made', () async {
    final w = await loggedIn();
    await w.setPassword(pw('correct horse battery'));
    final words = w.recoveryWords;
    w.toVerify();
    tg.failChannel = const NetworkError('offline');
    await w.verifyAndCreate(words[w.checkWords[0]], words[w.checkWords[1]]);
    expect(w.stage, FirstRunStage.verifyKey);
    expect(w.problem, FirstRunProblem.network);
    expect(w.busy, isFalse);
    tg.failChannel = StateError('TDLib said no');
    await w.verifyAndCreate(words[w.checkWords[0]], words[w.checkWords[1]]);
    expect(w.stage, FirstRunStage.verifyKey, reason: 'not stuck on working');
    expect(w.problem, FirstRunProblem.other);
    tg.failChannel = null;
    await w.verifyAndCreate(words[w.checkWords[0]], words[w.checkWords[1]]);
    expect(w.stage, FirstRunStage.security);
    expect(w.leavesChannel, isFalse, reason: 'the profile is written');
    expect(tg.created, 1, reason: 'one channel «Mnemos», not three');
  });

  test('«Закончить позже» on account security writes the profile and '
      'shows the final screen; nothing is set', () async {
    final w = await loggedIn();
    await w.setPassword(pw('correct horse battery'));
    final words = w.recoveryWords;
    w.toVerify();
    await w.verifyAndCreate(words[w.checkWords[0]], words[w.checkWords[1]]);
    expect(w.stage, FirstRunStage.security);
    await w.finishLater();
    expect(w.stage, FirstRunStage.ready);
    expect(finished, hasLength(1));
    expect((w.lockOn, w.backupOn, w.mirrorOn), (null, null, null));
    expect(w.leavesChannel, isFalse, reason: 'finished: nothing to leave');
  });

  test('Telegram did not tell the account security at the login: asked '
      'again when the storage is there; the step works without it', () async {
    tg.failSecurity = true;
    final w = await loggedIn();
    expect(w.security, isNull);
    tg.failSecurity = false;
    await w.setPassword(pw('correct horse battery'));
    final words = w.recoveryWords;
    w.toVerify();
    await w.verifyAndCreate(words[w.checkWords[0]], words[w.checkWords[1]]);
    expect(w.stage, FirstRunStage.security);
    expect(w.security, isNotNull);
  });

  test('a written profile survives leaving the wizard: only its session '
      'is closed, nothing logged out or removed', () async {
    final w = await loggedIn();
    final id = profileDirId(support);
    await w.setPassword(pw('correct horse battery'));
    final words = w.recoveryWords;
    w.toVerify();
    await w.verifyAndCreate(words[w.checkWords[0]], words[w.checkWords[1]]);
    expect(w.profileWritten, isTrue);
    await w.abandon();
    expect(tg.closed, isTrue);
    expect(tg.loggedOut, isFalse);
    expect(Directory('${support.path}/profiles/$id').existsSync(), isTrue);
    expect(await keys.loadMasters(id!), isNotNull);
  });

  test('8.4: the login ways in their order; the number on a phone, the QR '
      'code on a PC', () {
    final phone = wizard();
    final pc = wizard(desktop: true);
    expect(phone.loginMethods, [LoginMethod.phone, LoginMethod.qr]);
    expect(pc.loginMethods, [LoginMethod.qr, LoginMethod.phone]);
    phone.dispose();
    pc.dispose();
  });

  test('8.4: Back inside the login: the number → the cards, «Изменить» → '
      'the code; then leaving is asked', () async {
    final w = wizard();
    await w.begin();
    expect(w.back(), WizardBack.confirmLeave);
    w.chooseLogin(LoginMethod.phone);
    expect(w.back(), WizardBack.stepped);
    expect(w.loginMethod, isNull);
    w.changePhone();
    expect(w.back(), WizardBack.stepped);
    expect(w.changingPhone, isFalse);
    await w.abandon();
    w.dispose();
  });

  test('8.4: the session ended in Telegram before the storage exists: back '
      'to the login screen, which starts over', () async {
    final w = await loggedIn();
    expect(w.stage, FirstRunStage.password);
    tg.emit(const LoginEnded());
    await Future<void>.delayed(Duration.zero);
    expect(w.stage, FirstRunStage.login);
    tg.step = const LoginPhone();
    await w.restart();
    expect(w.stage, FirstRunStage.login);
    expect(tg.closed, isTrue);
  });

  test(
    'review of D4: «Начать заново» tapped twice makes one new session',
    () async {
      final sessions = FakeSessions(tg);
      final w = FirstRun(
        telegram: sessions,
        keys: keys,
        crypto: crypto,
        supportDir: support.path,
        existing: const ProfileList([]),
        keysService: fastKeys(),
        signedInPause: Duration.zero,
        finish: (r, s, {required newStorage, makeCurrent = true}) async {},
      );
      await w.begin();
      tg.emit(const LoginEnded());
      await Future.wait([w.restart(), w.restart()]);
      expect(sessions.starts, 2, reason: 'the first and one restart');
      expect(w.stage, FirstRunStage.login);
      await w.abandon();
      w.dispose();
    },
  );

  test('review of D4: ended in Telegram while the storages are searched: '
      'the login screen once the request ends', () async {
    final w = wizard();
    await w.begin();
    await tg.submitPhone('+99966');
    final gate = tg.findGate = Completer<void>();
    await tg.submitCode('22222');
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(w.busy, isTrue);
    tg.emit(const LoginEnded());
    await Future<void>.delayed(Duration.zero);
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(w.stage, FirstRunStage.login);
    await w.abandon();
    w.dispose();
  });

  test('a second tap on «Connect» while connecting does nothing', () async {
    final ch = InMemoryChannelBackend(chatId: -400);
    channels[-400] = ch;
    await createStorage(
      crypto: crypto,
      channel: ch,
      password: pw('correct horse battery'),
      keysService: fastKeys(),
    );
    final w = await loggedIn();
    w.connect(
      const FoundChannel(
        chatId: -400,
        title: 'Mnemos',
        kind: StorageChannelKind.storage,
        isOwner: true,
        check: ChannelCheck.fine,
      ),
    );
    final first = w.unlock(password: pw('correct horse battery'));
    expect(w.stage, FirstRunStage.working);
    await w.unlock(password: pw('correct horse battery'));
    await first;
    await leaveSecurity(w);
    expect(finished, hasLength(1));
  });

  group('quick setup and «Проверить позже» (8.4, owner 17.12.2026)', () {
    Future<FirstRun> toMode({bool desktop = false}) async {
      final w = wizard(desktop: desktop);
      await w.begin();
      await tg.submitPhone('+99966');
      await tg.submitCode('22222');
      await pumpUntil(() => w.stage == FirstRunStage.mode);
      return w;
    }

    test('CRYPTO-4.2-e: quick: the password, then the storage at once; the '
        'key is never shown, «Настройка» skipped, its defaults written; the '
        'profile says the key is not saved', () async {
      final w = await toMode();
      expect(w.quick, isTrue, reason: 'the default');
      w.chooseMode(quick: true);
      expect(w.place, (phase: WizardPhase.storage, step: 1, of: 2));
      await w.setPassword(pw('correct horse battery'));
      expect(w.stage, FirstRunStage.ready);
      expect(() => w.recoveryWords, throwsA(anything), reason: 'wiped');
      final r = finished.single.$1;
      expect(r.recoveryKey, RecoveryKeyState.unsaved);
      expect(finished.single.$2, isTrue);
      // The storage is a normal one: keys.bin (with its wrap_rk) pinned.
      expect(await channels[-200]!.pinnedMessages(), isNotEmpty);
      expect(tg.closed, isTrue, reason: 'no account security step');
      expect(tg.loggedOut, isFalse);
      expect(settings, {
        'first_run_backup': 'yes',
        'first_run_mirror': 'later',
      });
      expect((w.backupOn, w.mirrorOn, w.lockOn), (true, false, false));
      expect(w.keyState, RecoveryKeyState.unsaved);
      expect(w.back(), WizardBack.ignored);
    });

    test('quick on a PC: no backup question to answer', () async {
      final w = await toMode(desktop: true);
      w.chooseMode(quick: true);
      await w.setPassword(pw('correct horse battery'));
      expect(w.stage, FirstRunStage.ready);
      expect(settings, {'first_run_mirror': 'later'});
      expect(w.backupOn, isNull);
    });

    test('detailed: «Проверить позже» creates the storage, the key stays '
        '«не проверен»; the two words make it «сохранён»', () async {
      final w = await toMode();
      w.chooseMode(quick: false);
      expect(w.place, (phase: WizardPhase.storage, step: 1, of: 4));
      await w.setPassword(pw('correct horse battery'));
      expect(w.stage, FirstRunStage.recoveryKey);
      await w.verifyLater();
      expect(w.stage, FirstRunStage.recoveryKey, reason: 'only from the check');
      w.toVerify();
      await w.verifyLater();
      expect(w.stage, FirstRunStage.security);
      expect(finished.single.$1.recoveryKey, RecoveryKeyState.unverified);
      // «Пропустить всё, настроить потом»: the final screen at once.
      await w.finishLater();
      expect(w.stage, FirstRunStage.ready);
      expect(tg.closed, isTrue);
    });

    test('the two words: «сохранён»', () async {
      final w = await toMode();
      w.chooseMode(quick: false);
      await w.setPassword(pw('correct horse battery'));
      final words = w.recoveryWords;
      w.toVerify();
      await w.verifyAndCreate(words[w.checkWords[0]], words[w.checkWords[1]]);
      expect(finished.single.$1.recoveryKey, RecoveryKeyState.saved);
    });
  });

  test('a profile keeps its recovery key state; an old or unknown one reads '
      'as saved', () {
    final r = ProfileRecord(
      id: 'p-00000001',
      name: 'Mnemos',
      chatId: -1,
      storageId: Uint8List(16),
      deviceId: Uint8List(16),
    );
    expect(r.toJson().containsKey('recovery_key'), isFalse);
    for (final st in RecoveryKeyState.values) {
      final j = jsonDecode(jsonEncode(r.copyWith(recoveryKey: st).toJson()));
      expect(ProfileRecord.fromJson(j)!.recoveryKey, st);
    }
    final odd = r.toJson()..['recovery_key'] = 'shown-twice';
    expect(ProfileRecord.fromJson(odd)!.recoveryKey, RecoveryKeyState.saved);
    expect(
      r
          .copyWith(recoveryKey: RecoveryKeyState.unsaved)
          .copyWith(name: 'x')
          .recoveryKey,
      RecoveryKeyState.unsaved,
    );
  });

  test('a password of 6 Cyrillic letters (12 bytes) is too short', () async {
    final w = await loggedIn();
    final p = pw('пароль');
    await w.setPassword(p);
    expect(w.stage, FirstRunStage.password);
    expect(p.every((b) => b == 0), isTrue, reason: 'wiped anyway');
  });

  test(
    'leaving the wizard logs out and removes the unfinished profile',
    () async {
      final w = await loggedIn();
      final id = profileDirId(support);
      expect(id, isNotNull);
      expect(await keys.tdlibKey(id!), hasLength(32));
      await w.abandon();
      expect(tg.loggedOut, isTrue);
      expect(Directory('${support.path}/profiles/$id').existsSync(), isFalse);
      expect(vault.values, isEmpty);
      expect(w.stage, FirstRunStage.welcome);
    },
  );

  test(
    'cleanupOrphans removes folders and keys of unlisted profiles only',
    () async {
      final root = Directory('${support.path}/profiles');
      await Directory('${root.path}/p-00000001').create(recursive: true);
      await Directory('${root.path}/p-00000002').create(recursive: true);
      await Directory('${root.path}/p-00000003').create(recursive: true);
      // Only an unfinished first run is removed: a profile whose list
      // entry was lost (no marker) is kept.
      for (final id in ['p-00000001', 'p-00000002']) {
        File('${root.path}/$id/${FirstRun.unfinishedMarker}')
            .writeAsStringSync('');
      }
      await keys.tdlibKey('p-00000001', create: true);
      await keys.tdlibKey('p-00000002', create: true);
      final list = ProfileList([
        ProfileRecord(
          id: 'p-00000001',
          name: 'a',
          chatId: -1,
          storageId: Uint8List(16),
          deviceId: Uint8List(16),
        ),
      ]);
      await cleanupOrphans(support.path, list, keys);
      expect(Directory('${root.path}/p-00000001').existsSync(), isTrue);
      expect(Directory('${root.path}/p-00000002').existsSync(), isFalse);
      expect(Directory('${root.path}/p-00000003').existsSync(), isTrue);
      expect(await keys.tdlibKey('p-00000001'), hasLength(32));
      expect(
        () => keys.tdlibKey('p-00000002'),
        throwsA(isA<ProfileKeyMissing>()),
      );
    },
  );

  group('4d-2: several storages at once', () {
    /// Storages -401 «A», -402 «B», -403 «C» in the account, each with the
    /// password «password of X!».
    Future<FirstRun> atList(
      FakeSessions sessions, {
      Future<void> Function(ProfileRecord r)? onFinish,
    }) async {
      for (final (id, t) in [(-401, 'A'), (-402, 'B'), (-403, 'C')]) {
        final ch = channels[id] = InMemoryChannelBackend(chatId: id);
        final made = await createStorage(
          crypto: crypto,
          channel: ch,
          password: pw('password of $t!'),
          keysService: fastKeys(),
        );
        made.recoveryKey?.dispose();
        made.keys.dispose();
      }
      tg.found = [
        for (final (id, t) in [(-401, 'A'), (-402, 'B'), (-403, 'C')])
          FoundChannel(
            chatId: id,
            title: t,
            kind: StorageChannelKind.storage,
            isOwner: true,
            check: ChannelCheck.fine,
          ),
      ];
      final w = wizard(sessions: sessions, onFinish: onFinish);
      await w.begin();
      await tg.submitPhone('+99966');
      await tg.submitCode('22222');
      await pumpUntil(() => w.stage == FirstRunStage.storages);
      return w;
    }

    List<String> profileDirs() =>
        Directory('${support.path}${Platform.pathSeparator}profiles')
            .listSync()
            .map((e) => e.uri.pathSegments.where((s) => s.isNotEmpty).last)
            .toList();

    test('all are checked; a password for each in turn, «Подключить '
        'позже» puts one off; each its own profile and TDLib client, '
        'logged in by its own ordinary login', () async {
      final sessions = FakeSessions(tg);
      final w = await atList(sessions);
      expect(w.chosen, {-401, -402, -403});
      w.connectChosen();
      expect((w.stage, w.target!.chatId), (FirstRunStage.unlock, -401));
      expect((w.queuePlace, w.queueTotal), (1, 3));
      await w.unlock(password: pw('password of A!'));
      // The first is written at once and becomes the current profile.
      expect(finished.single.$1.name, 'A');
      expect(current, [finished.single.$1.id]);
      expect((w.stage, w.target!.chatId), (FirstRunStage.unlock, -402));
      expect(w.queuePlace, 2);
      // Written already: Back does not undo it; «позже» is the way.
      expect(w.back(), WizardBack.ignored);
      await w.unlock(password: pw('password of A!'));
      expect(w.problem, FirstRunProblem.wrongPassword);
      expect(w.stage, FirstRunStage.unlock);
      await w.later();
      expect((w.stage, w.target!.chatId), (FirstRunStage.unlock, -403));
      await w.unlock(password: pw('password of C!'));
      expect(w.stage, FirstRunStage.extraLogin);
      final extra = sessions.extras.single;
      await extra.submitPhone('+99966');
      await extra.submitCode('22222');
      await pumpUntil(() => w.stage == FirstRunStage.security);
      expect(finished, hasLength(2));
      final c = finished.last.$1;
      expect((c.name, c.chatId, c.userId, c.testDc), ('C', -403, 777, true));
      expect(current, hasLength(1), reason: 'only the first is current');
      expect(c.id, isNot(finished.first.$1.id));
      expect(await keys.loadMasters(c.id), isNotNull);
      // Its own client in its own folder, closed (not logged out) for the
      // profile to open later.
      expect((extra.closed, extra.loggedOut), (true, false));
      final sep = Platform.pathSeparator;
      expect(
        sessions.extraDirs.single,
        endsWith('profiles$sep${c.id}${sep}tdlib'),
      );
      expect(
        File(
          '${support.path}${sep}profiles$sep${c.id}$sep'
          '${FirstRun.unfinishedMarker}',
        ).existsSync(),
        isFalse,
      );
      expect(w.connected.map((c) => c.title), ['A', 'C']);
      expect(w.deferred.map((c) => c.title), ['B']);
      expect(w.failed, isEmpty);
      await w.finishLater();
      await w.abandon();
    });

    test('a further client that fails to start leaves nothing: the storage '
        'is put off as failed', () async {
      final sessions = FakeSessions(tg)
        ..extraStartFails = const FileSystemException('no room');
      final w = await atList(sessions);
      w.toggle(w.channels.last);
      w.connectChosen();
      await w.unlock(password: pw('password of A!'));
      await w.unlock(password: pw('password of B!'));
      await pumpUntil(() => w.stage == FirstRunStage.security);
      expect(w.failed.map((c) => c.title), ['B']);
      expect(finished, hasLength(1));
      expect(profileDirs(), [finished.single.$1.id]);
      await w.abandon();
    });

    test('a further storage logs in by itself: the login screen for its '
        'own client', () async {
      final sessions = FakeSessions(tg);
      final w = await atList(sessions);
      w.toggle(w.channels.last);
      w.connectChosen();
      await w.unlock(password: pw('password of A!'));
      await w.unlock(password: pw('password of B!'));
      expect(w.stage, FirstRunStage.extraLogin);
      expect(w.extraTarget!.title, 'B');
      final extra = sessions.extras.single;
      expect(w.session, same(extra), reason: 'the login screen drives it');
      expect(w.place.phase, WizardPhase.login);
      // The phone card, then Back: the cards again, still this login.
      w.chooseLogin(LoginMethod.phone);
      expect(w.back(), WizardBack.stepped);
      expect(w.stage, FirstRunStage.extraLogin);
      await extra.submitPhone('+99966');
      await extra.submitCode('22222');
      await pumpUntil(() => w.stage == FirstRunStage.security);
      expect(finished.map((f) => f.$1.name), ['A', 'B']);
      expect(current, [finished.first.$1.id]);
      expect((extra.closed, extra.loggedOut), (true, false));
      expect(w.connected.map((c) => c.title), ['A', 'B']);
      await w.abandon();
    });

    test('another account is refused and logged out; '
        '«Подключить позже» drops the started client', () async {
      final sessions = FakeSessions(tg);
      final w = await atList(sessions);
      w.connectChosen();
      await w.unlock(password: pw('password of A!'));
      await w.unlock(password: pw('password of B!'));
      final other = sessions.extras.single;
      other.emit(const LoginReady(555));
      await pumpUntil(() => w.stage == FirstRunStage.unlock);
      expect(w.problem, FirstRunProblem.otherAccount);
      expect((other.closed, other.loggedOut), (true, true));
      expect(w.failed.map((c) => c.title), ['B']);
      await w.unlock(password: pw('password of C!'));
      expect(w.stage, FirstRunStage.extraLogin);
      await w.later();
      expect(sessions.extras.last.closed, isTrue);
      expect(w.stage, FirstRunStage.security);
      expect(w.deferred.map((c) => c.title), ['C']);
      expect(finished, hasLength(1));
      final dirs = Directory('${support.path}${Platform.pathSeparator}profiles')
          .listSync()
          .map((e) => e.uri.pathSegments.where((s) => s.isNotEmpty).last);
      expect(dirs, [finished.single.$1.id]);
      await w.abandon();
    });

    test('abandoned during a further login: its client logs out of nothing '
        'and its folder goes; the written profile stays', () async {
      final sessions = FakeSessions(tg);
      final w = await atList(sessions);
      w.connectChosen();
      await w.unlock(password: pw('password of A!'));
      await w.unlock(password: pw('password of B!'));
      expect(w.stage, FirstRunStage.extraLogin);
      await w.abandon();
      expect(sessions.extras.single.closed, isTrue);
      final dirs = Directory('${support.path}${Platform.pathSeparator}profiles')
          .listSync()
          .map((e) => e.uri.pathSegments.where((s) => s.isNotEmpty).last);
      expect(dirs, [finished.single.$1.id]);
    });

    test('a failure after the further login (the list not written) logs '
        'its client out and removes its folder and keys', () async {
      final sessions = FakeSessions(tg);
      final w = await atList(
        sessions,
        onFinish: (r) async {
          if (r.name == 'B') throw const FileSystemException('disk full');
        },
      );
      w.connectChosen();
      await w.unlock(password: pw('password of A!'));
      await w.unlock(password: pw('password of B!'));
      final extra = sessions.extras.single;
      final id = sessions.extraDirs.single.split(Platform.pathSeparator)
        ..removeLast();
      await extra.submitPhone('+99966');
      await extra.submitCode('22222');
      await pumpUntil(() => w.stage == FirstRunStage.unlock);
      expect(w.failed.map((c) => c.title), ['B']);
      expect((extra.closed, extra.loggedOut), (true, true));
      expect(profileDirs(), [finished.first.$1.id]);
      await expectLater(
        keys.tdlibKey(id.last),
        throwsA(isA<ProfileKeyMissing>()),
      );
      await w.abandon();
    });

    test('left while a further client starts: it is logged out and '
        'removed, never listed', () async {
      final sessions = FakeSessions(tg)..extraGate = Completer<void>();
      final w = await atList(sessions);
      w.connectChosen();
      await w.unlock(password: pw('password of A!'));
      final adding = w.unlock(password: pw('password of B!'));
      await pumpUntil(() => sessions.starts == 2);
      final leaving = w.abandon();
      sessions.extraGate!.complete();
      await Future.wait([adding, leaving]);
      expect(sessions.extras.single.loggedOut, isTrue);
      expect(finished, hasLength(1));
      expect(profileDirs(), [finished.single.$1.id]);
    });

    test('left while a further profile is being listed: it is finished '
        'whole, not taken apart under the list', () async {
      final sessions = FakeSessions(tg);
      final gate = Completer<void>();
      final w = await atList(
        sessions,
        onFinish: (r) async {
          if (r.name == 'B') await gate.future;
        },
      );
      w.connectChosen();
      await w.unlock(password: pw('password of A!'));
      final adding = w.unlock(password: pw('password of B!'));
      await pumpUntil(() => sessions.extras.isNotEmpty);
      final extra = sessions.extras.single;
      await extra.submitPhone('+99966');
      await extra.submitCode('22222');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final leaving = w.abandon();
      gate.complete();
      await Future.wait([adding, leaving]);
      expect(finished.map((f) => f.$1.name), ['A', 'B']);
      final b = finished.last.$1;
      expect(await keys.loadMasters(b.id), isNotNull);
      expect(profileDirs()..sort(), ([finished.first.$1.id, b.id]..sort()));
      expect(sessions.extras.single.loggedOut, isFalse);
    });

    test('the wizard\'s session ended after the first storage: the rest '
        'wait for later', () async {
      final w = await atList(FakeSessions(tg));
      w.connectChosen();
      await w.unlock(password: pw('password of A!'));
      expect(w.stage, FirstRunStage.unlock);
      tg.emit(const LoginEnded());
      await pumpUntil(() => w.stage == FirstRunStage.security);
      expect(w.deferred.map((c) => c.title), ['B', 'C']);
      await w.abandon();
    });

    test('everything put off: the list again; Back before any is written '
        'returns to it as well', () async {
      final w = await atList(FakeSessions(tg));
      w.connectChosen();
      expect(w.back(), WizardBack.stepped);
      expect(w.stage, FirstRunStage.storages);
      w.connectChosen();
      await w.later();
      await w.later();
      await w.later();
      expect(w.stage, FirstRunStage.storages);
      expect(finished, isEmpty);
      expect(w.deferred, isEmpty);
      // Nothing checked: nothing to connect.
      for (final c in w.channels) {
        w.toggle(c);
      }
      w.connectChosen();
      expect(w.stage, FirstRunStage.storages);
      await w.abandon();
    });
  });

  test('4d: adding a profile: storages already on this device (same '
      'account) are not offered again; another account\'s are', () async {
    ProfileRecord on(int chatId, {int userId = 777}) => ProfileRecord(
      id: 'p-0000000$chatId'.replaceAll('-', ''),
      name: 'x',
      chatId: chatId,
      storageId: Uint8List(16),
      deviceId: Uint8List(16),
      userId: userId,
      testDc: true,
    );
    FoundChannel storage(int chatId) => FoundChannel(
      chatId: chatId,
      title: 'Mnemos $chatId',
      kind: StorageChannelKind.storage,
      isOwner: true,
      check: const ChannelCheck(),
    );
    tg.found = [storage(-400), storage(-401), storage(-402), storage(-403)];
    final elsewhere = ProfileRecord(
      id: 'p-00000403',
      name: 'x',
      chatId: -403,
      storageId: Uint8List(16),
      deviceId: Uint8List(16),
      userId: 777,
    );
    final w = wizard(
      existing: ProfileList([
        on(-400),
        on(-401, userId: 5),
        // An old record without the account: counted as this one.
        on(-402, userId: 0),
        // The same chat and account on the real servers: another storage.
        elsewhere,
      ]),
    );
    expect(w.adding, isTrue);
    expect(wizard().adding, isFalse);
    await w.begin();
    await tg.submitPhone('+99966');
    await tg.submitCode('22222');
    await pumpUntil(() => w.stage == FirstRunStage.storages);
    expect(w.channels.map((c) => c.chatId), [-401, -403]);
    expect(w.alreadyHere, 2);
    // Only the one on this device: a new storage at once.
    await w.abandon();
    tg = FakeSession(channels)..found = [storage(-400)];
    final w2 = wizard(existing: ProfileList([on(-400)]));
    await w2.begin();
    await tg.submitPhone('+99966');
    await tg.submitCode('22222');
    // Only the one on this device: the list says so, nothing is created
    // without a word (review of 4d-1).
    await pumpUntil(() => w2.stage == FirstRunStage.storages);
    expect(w2.channels, isEmpty);
    expect(w2.alreadyHere, 1);
    // Leaving mid-way: the new session logs out, its folder and keys go.
    final id = profileDirId(support);
    expect(id, isNotNull);
    await w2.abandon();
    expect(tg.loggedOut, isTrue);
    expect(profileDirId(support), isNull);
    await expectLater(keys.tdlibKey(id!), throwsA(isA<ProfileKeyMissing>()));
    expect(w2.alreadyHere, 0);
  });
}

String? profileDirId(Directory support) {
  final d = Directory('${support.path}/profiles');
  if (!d.existsSync()) return null;
  final l = d.listSync().whereType<Directory>().toList();
  return l.length == 1
      ? l.single.uri.pathSegments.where((s) => s.isNotEmpty).last
      : null;
}

Future<void> pumpUntil(bool Function() done) async {
  for (var i = 0; i < 200 && !done(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(done(), isTrue);
}
