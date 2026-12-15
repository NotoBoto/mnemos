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
import 'package:mnemos/src/first_run/telegram_session.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';
import 'package:sodium/sodium_sumo.dart';

late CryptoPrimitives crypto;

KeysService fastKeys() => KeysService(
  crypto,
  opsLimit: KeysFormat.minOpsLimit,
  memLimitKiB: KeysFormat.minMemLimitKiB,
);

Uint8List pw(String s) => Uint8List.fromList(utf8.encode(s));

class FakeSession implements TelegramSession {
  FakeSession(this.channels);
  final Map<int, InMemoryChannelBackend> channels;
  final _steps = StreamController<LoginStep>.broadcast();
  @override
  LoginStep step = const LoginPhone();
  bool restricted = false;
  bool closed = false;
  bool loggedOut = false;
  int ttl = 180;
  final deleted = <int>[];
  List<FoundChannel> found = [];

  void emit(LoginStep s) {
    step = s;
    _steps.add(s);
  }

  @override
  Stream<LoginStep> get steps => _steps.stream;
  @override
  Future<void> submitPhone(String phone) async =>
      emit(const LoginCode(delivery: CodeDelivery.sms, length: 5));
  @override
  Future<void> submitCode(String code) async => emit(const LoginReady(777));
  @override
  Future<void> submitPassword(String password) async {}
  @override
  Future<void> resendCode() async {}
  @override
  Future<void> requestQr() async {}
  @override
  Future<void> retry() async {}
  @override
  int get userId => 777;
  @override
  bool get testDc => true;
  @override
  Future<AccountSecurity> security() async =>
      AccountSecurity(ttlDays: ttl, hasPassword: false);
  @override
  Future<int> lengthenTtl() async => ttl = 730;
  @override
  Future<List<FoundChannel>> findChannels() async => found;
  @override
  Future<void> deleteUnfinished(FoundChannel c) async => deleted.add(c.chatId);
  @override
  Future<int> createChannel() async {
    if (restricted) throw const AccountRestricted(RestrictionKind.spam);
    channels[-200] = InMemoryChannelBackend(chatId: -200);
    return -200;
  }

  @override
  Future<ChannelBackend> channel(int chatId) async => channels[chatId]!;
  @override
  Future<void> close({bool logOut = false}) async {
    closed = true;
    loggedOut = logOut;
  }
}

class FakeSessions implements TelegramSessions {
  FakeSessions(this.session);
  final FakeSession session;
  String? dir;
  @override
  Future<TelegramSession> start(String dir, Uint8List dbKey) async {
    this.dir = dir;
    expect(dbKey, hasLength(32));
    return session;
  }
}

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

  FirstRun wizard() => FirstRun(
    telegram: FakeSessions(tg),
    keys: keys,
    crypto: crypto,
    supportDir: support.path,
    existing: const ProfileList([]),
    keysService: fastKeys(),
    finish: (r, s, {required newStorage}) async {
      // The keys are in the system store before the profile is listed.
      expect(await keys.loadMasters(r.id), isNotNull);
      finished.add((r, newStorage));
    },
  );

  setUp(() async {
    support = await Directory.systemTemp.createTemp('mnemos_first_run');
    vault = MemoryKeyVault();
    keys = ProfileKeyStore(vault, crypto);
    channels = {};
    tg = FakeSession(channels);
    finished.clear();
  });
  tearDown(() => support.delete(recursive: true));

  Future<FirstRun> loggedIn() async {
    final w = wizard();
    await w.begin();
    expect(w.stage, FirstRunStage.login);
    await tg.submitPhone('+99966');
    await tg.submitCode('22222');
    await pumpUntil(() => w.stage == FirstRunStage.security);
    return w;
  }

  test('a new storage: login, TTL on a tap, password, key, two words, '
      'a channel; the profile is listed last', () async {
    final w = await loggedIn();
    expect(w.security!.ttlDays, 180);
    await w.lengthenTtl();
    expect(w.security!.ttlDays, 730);
    await w.findStorages();
    w.createNew();
    w.setPassword(pw('short'));
    expect(w.stage, FirstRunStage.password, reason: 'under 12 characters');
    w.setPassword(pw('correct horse battery'));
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
    expect(w.stage, FirstRunStage.backup);
    expect(finished.single.$2, isTrue);
    final r = finished.single.$1;
    expect(r.chatId, -200);
    expect(r.userId, 777);
    expect(r.testDc, isTrue);
    expect(tg.closed, isTrue, reason: 'the profile opens its own client');
    expect(tg.loggedOut, isFalse);
    expect(await channels[-200]!.pinnedMessages(), isNotEmpty);
  });

  test('Telegram refuses a channel: the user picks one made by hand, '
      'an unfit one is refused', () async {
    tg.restricted = true;
    final w = await loggedIn();
    await w.findStorages();
    w.createNew();
    w.setPassword(pw('correct horse battery'));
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
    w.useChannel(tg.found[0]);
    expect(w.problem, FirstRunProblem.channelUnfit);
    channels[-301] = InMemoryChannelBackend(chatId: -301);
    w.useChannel(tg.found[1]);
    expect(w.stage, FirstRunStage.password);
    w.setPassword(pw('correct horse battery'));
    final again = w.recoveryWords;
    await w.verifyAndCreate(again[w.checkWords[0]], again[w.checkWords[1]]);
    expect(finished.single.$1.chatId, -301);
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
    expect(w.stage, FirstRunStage.backup);
    expect(finished.single.$2, isFalse);
    expect(finished.single.$1.storageId, made.storageId);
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
      expect(await keys.tdlibKey('p-00000001'), hasLength(32));
      expect(
        () => keys.tdlibKey('p-00000002'),
        throwsA(isA<ProfileKeyMissing>()),
      );
    },
  );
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
