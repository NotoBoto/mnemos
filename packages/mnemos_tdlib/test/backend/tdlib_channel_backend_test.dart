import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';

import 'fake_telegram.dart';

void main() {
  late FakeTelegram tg;
  late TdJson td;
  late TdClient client;
  late Directory temp;
  late TdlibChannelBackend backend;

  setUp(() async {
    tg = FakeTelegram();
    td = TdJson.custom(tg, () async => tg);
    client = await td.createClient();
    temp = await Directory.systemTemp.createTemp('mnemos-tdlib-test');
    backend = await TdlibChannelBackend.open(
      client,
      chatId: tg.chatId,
      tempDir: Directory('${temp.path}${Platform.pathSeparator}upload-tmp'),
    );
  });

  tearDown(() async {
    await backend.close();
    await td.dispose();
    await temp.delete(recursive: true);
  });

  Uint8List bytes(int n, [int seed = 1]) =>
      Uint8List.fromList([for (var i = 0; i < n; i++) (i * 31 + seed) & 0xff]);

  test('text and documents get the real id and date after '
      'updateMessageSendSucceeded', () async {
    final t = await backend.sendText('μj1:record');
    expect(t.id, 1 << 20);
    expect(t.date, tg.clock);
    final d = await backend.sendDocumentMessage(
      'keys.bin',
      bytes(10),
      caption: 'cap',
    );
    expect(d.id, 2 << 20);
    final sent = tg.requests.where((r) => r['@type'] == 'sendMessage').last;
    final content = sent['input_message_content'] as Map<String, dynamic>;
    expect(content['disable_content_type_detection'], isTrue);
    expect((content['caption'] as Map)['text'], 'cap');

    final entries = await backend.getMessages([t.id, d.id, 999]);
    expect(entries[0]!.text, 'μj1:record');
    expect(entries[1]!.fileName, 'keys.bin');
    expect(entries[1]!.caption, 'cap');
    expect(entries[2], isNull);
    expect(await backend.downloadDocument(d.id), bytes(10));
  });

  test('a send outcome that comes before the answer is not lost', () async {
    tg.updatesFirst = true;
    final t = await backend.sendText('early');
    expect(t.id, 1 << 20);
  });

  test('the temporary file of a part is removed after the send; the '
      'caption is asked for after the stream is drained', () async {
    final data = bytes(300000);
    var drained = false;
    final stream =
        Stream<List<int>>.fromIterable([
          data.sublist(0, 100000),
          data.sublist(100000),
        ]).transform(
          StreamTransformer<List<int>, List<int>>.fromHandlers(
            handleDone: (sink) {
              drained = true;
              sink.close();
            },
          ),
        );
    final sent = await backend.sendPart(
      '0123456789abcdef0123456789abcdef.0.mnm',
      data.length,
      stream,
      caption: () async {
        expect(drained, isTrue);
        return 'μ1:part';
      },
    );
    expect(
      await backend.readRange(sent.id, 1000, 5000),
      data.sublist(1000, 6000),
    );
    expect(await backend.documentSize(sent.id), data.length);
    final path = tg.uploadedPaths.single;
    expect(path, endsWith('0123456789abcdef0123456789abcdef.0.mnm'));
    expect(path, startsWith(backend.tempDir.path));
    expect(File(path).existsSync(), isFalse);
    expect(backend.tempDir.listSync(), isEmpty);
  });

  test('a stream shorter than its length fails and leaves no file', () async {
    await expectLater(
      backend.sendPart(
        'x.0.mnm',
        10,
        Stream.value([1, 2, 3]),
        caption: () async => 'c',
      ),
      throwsStateError,
    );
    expect(backend.tempDir.listSync(), isEmpty);
    expect(tg.requests.where((r) => r['@type'] == 'sendMessage'), isEmpty);
  });

  test('updateMessageSendFailed becomes a channel error; FLOOD_WAIT_N '
      'becomes FloodWait(N) (INVARIANTS #23)', () async {
    tg.sendFailures['a.bin'] = {'code': 400, 'message': 'MEDIA_EMPTY'};
    tg.sendFailures['b.bin'] = {'code': 429, 'message': 'FLOOD_WAIT_17'};
    await expectLater(
      backend.sendDocument('a.bin', bytes(3)),
      throwsA(isA<ChannelError>().having((e) => e.code, 'code', 400)),
    );
    await expectLater(
      backend.sendDocument('b.bin', bytes(3)),
      throwsA(isA<FloodWait>().having((e) => e.seconds, 'seconds', 17)),
    );
    tg.faults['getChat'] = [
      {'code': 429, 'message': 'Too Many Requests: retry after 5'},
    ];
    await expectLater(
      backend.topMessageId(),
      throwsA(isA<FloodWait>().having((e) => e.seconds, 's', 5)),
    );
    expect(backend.tempDir.listSync(), isEmpty);
  });

  test('missing messages are ChannelNotFound', () async {
    await expectLater(
      backend.documentSize(42),
      throwsA(isA<ChannelNotFound>()),
    );
    await expectLater(
      backend.editCaption(42, 'x'),
      throwsA(isA<ChannelNotFound>()),
    );
  });

  test('a read takes the file from a fresh message and retries once on '
      'FILE_REFERENCE_EXPIRED', () async {
    final id = await backend.sendDocument('f.bin', bytes(100));
    tg.faults['downloadFile'] = [
      {'code': 400, 'message': 'FILE_REFERENCE_0_EXPIRED'},
    ];
    expect(await backend.readRange(id, 10, 20), bytes(100).sublist(10, 30));
    final kinds = tg.requests.map((r) => r['@type']).toList();
    final reads = kinds.skipWhile((k) => k != 'getMessage').toList();
    expect(reads, [
      'getMessage',
      'downloadFile', // expired
      'getMessage',
      'downloadFile',
      'readFilePart',
    ]);
    final download = tg.requests.lastWhere((r) => r['@type'] == 'downloadFile');
    expect(download['offset'], 10);
    expect(download['limit'], 20);
    expect(download['synchronous'], isTrue);

    tg.faults['downloadFile'] = [
      {'code': 400, 'message': 'FILE_REFERENCE_0_EXPIRED'},
      {'code': 400, 'message': 'FILE_REFERENCE_0_EXPIRED'},
    ];
    await expectLater(
      backend.readRange(id, 0, 1),
      throwsA(isA<ChannelError>()),
    );
  });

  test('history: ascending pages after an id, from the oldest message, '
      'and short TDLib answers are retried', () async {
    final ids = [
      for (var i = 0; i < 250; i++) (await backend.sendText('m$i')).id,
    ];
    final all = <int>[];
    var after = 0;
    while (true) {
      final page = await backend.history(afterId: after);
      if (page.isEmpty) break;
      expect(page.length, lessThanOrEqualTo(StorageChannel.batch));
      all.addAll(page.map((e) => e.id));
      after = page.last.id;
    }
    expect(all, ids);
    expect(await backend.history(afterId: ids[10], limit: 3), hasLength(3));

    // TDLib may answer with only the anchor message: never «caught up»
    // while the channel has newer messages, a retryable error instead.
    tg.historyCap = 1;
    await expectLater(
      backend.history(afterId: ids[248]),
      throwsA(isA<NetworkError>()),
    );
    expect(await backend.history(afterId: ids[249]), isEmpty);
    tg.historyCap = 1000;
    expect((await backend.history(afterId: ids[248])).single.id, ids[249]);
    expect(await backend.topMessageId(), ids.last);
  });

  test('pins page through searchChatMessages; deletes revoke', () async {
    final ids = [
      for (var i = 0; i < 5; i++) await backend.sendDocument('p$i', bytes(1)),
    ];
    for (final id in ids) {
      await backend.setPinned(id, pinned: true);
    }
    await backend.setPinned(ids[2], pinned: false);
    expect(await backend.pinnedMessages(), [ids[0], ids[1], ids[3], ids[4]]);
    await backend.deleteMessages([ids[0]]);
    expect(
      tg.requests.lastWhere((r) => r['@type'] == 'deleteMessages')['revoke'],
      isTrue,
    );
    expect((await backend.getMessages([ids[0]])).single, isNull);
    expect(
      () => backend.deleteMessages(List.filled(101, 1)),
      throwsArgumentError,
    );
  });

  test('copies go as send_copy and return the ids in the other chat', () async {
    final a = await backend.sendDocument('a', bytes(4), caption: 'ca');
    final b = (await backend.sendText('t')).id;
    final copies = await backend.copyMessages([a, b], -2002);
    expect(copies, tg.otherChats[-2002]);
    final fwd = tg.requests.lastWhere((r) => r['@type'] == 'forwardMessages');
    expect(fwd['send_copy'], isTrue);
    expect(fwd['remove_caption'], isFalse);
    expect(await backend.createInviteLink(), startsWith('https://t.me/+'));
  });

  test('newMessages carries messages from other devices, not own sends in '
      'flight', () async {
    final got = <ChannelEntry>[];
    final sub = backend.newMessages.listen(got.add);
    await backend.sendText('own');
    final other = tg.postFromElsewhere('μj1:other');
    await Future<void>.delayed(Duration.zero);
    expect(got.map((e) => e.id), [other]);
    expect(got.single.text, 'μj1:other');
    await sub.cancel();
  });

  test('replaceDocument edits the media; editCaption the caption', () async {
    final id = await backend.sendDocument('s.bin', bytes(5), caption: 'old');
    await backend.editCaption(id, 'new');
    expect((await backend.getMessages([id])).single!.caption, 'new');
    await backend.replaceDocument(id, 's.bin', bytes(7, 9), caption: 'c2');
    expect(await backend.downloadDocument(id), bytes(7, 9));
    expect(backend.tempDir.listSync(), isEmpty);
  });

  test(
    'after close, calls fail with NetworkError and the client is closed',
    () async {
      await backend.close();
      expect(
        tg.requests.map((r) => r['@type']),
        containsAllInOrder(['openChat', 'closeChat']),
      );
      expect(client.isClosed, isTrue);
      await expectLater(backend.sendText('x'), throwsA(isA<NetworkError>()));
    },
  );

  test('clearTemp removes leftovers of an interrupted run', () async {
    final left = File('${backend.tempDir.path}${Platform.pathSeparator}x');
    await left.create(recursive: true);
    await TdlibChannelBackend.clearTemp(backend.tempDir);
    expect(backend.tempDir.existsSync(), isFalse);
  });

  test('account sessions are listed and ended (INDEX_SYNC_SPEC 7.5)', () async {
    final sessions = await backend.activeSessions();
    expect(sessions.map((s) => (s.id, s.isCurrent)), [
      (501, true),
      (502, false),
    ]);
    expect(sessions[1].platform, 'Android');
    await backend.terminateSession(502);
    expect(tg.requests.last['session_id'], 502);
    await expectLater(
      backend.terminateSession(9),
      throwsA(isA<ChannelError>()),
    );
  });

  group('session', () {
    const config = TdlibSessionConfig(
      account: DevAccount(label: 'Test A (dc)', userId: 77, testDc: true),
      dataDir: 'D',
      apiId: 1,
      apiHash: 'h',
    );

    test('the whitelist is read from test_accounts.json; slugs are safe', () {
      final list = readDevAccounts(
        jsonEncode({
          'version': 1,
          'production': [
            {'label': "user's test account (manual)", 'user_id': 5},
          ],
          'test_dc': [
            {'label': 'Bot 1', 'user_id': 0},
          ],
        }),
      );
      expect(list.map((a) => (a.label, a.testDc, a.userId)), [
        ('Bot 1', true, 0),
        ("user's test account (manual)", false, 5),
      ]);
      expect(list[0].slug, 'test-bot-1');
      expect(list[1].slug, 'prod-user-s-test-account-manual');
      expect(config.parameters()['use_test_dc'], isTrue);
    });

    test('production accounts and unknown ids are refused before any '
        'request (INVARIANTS #22)', () async {
      final before = tg.requests.length;
      await expectLater(
        authorize(
          client,
          const TdlibSessionConfig(
            account: DevAccount(label: 'p', userId: 5, testDc: false),
            dataDir: 'D',
            apiId: 1,
            apiHash: 'h',
          ),
        ),
        throwsA(isA<AccountRefused>()),
      );
      await expectLater(
        authorize(
          client,
          const TdlibSessionConfig(
            account: DevAccount(label: 't', userId: 0, testDc: true),
            dataDir: 'D',
            apiId: 1,
            apiHash: 'h',
          ),
        ),
        throwsA(isA<AccountRefused>()),
      );
      expect(tg.requests.length, before);
    });

    test('never_user_ids: refused before any request, and right after a '
        'login that turned out to be that account (INVARIANTS #22)', () async {
      final accounts = readDevAccounts(
        jsonEncode({
          'version': 1,
          'never_user_ids': [77],
          'production': [
            {'label': 'new', 'user_id': 0},
            {'label': 'main by mistake', 'user_id': 77},
          ],
        }),
      );
      expect(accounts.first.forbiddenUserIds, {77});
      final noList = readDevAccounts(
        jsonEncode({
          'production': [
            {'label': 'p', 'user_id': 5},
          ],
        }),
      ).single;
      TdlibSessionConfig cfg(DevAccount a) =>
          TdlibSessionConfig(account: a, dataDir: 'D', apiId: 1, apiHash: 'h');

      final before = tg.requests.length;
      await expectLater(
        authorize(client, cfg(accounts[1]), allowProduction: true),
        throwsA(isA<AccountRefused>()),
      );
      // Normal-server accounts need the list at all.
      await expectLater(
        authorize(client, cfg(noList), allowProduction: true),
        throwsA(isA<AccountRefused>()),
      );
      expect(tg.requests.length, before);

      // A login (user id still 0) that lands in the forbidden account.
      tg.push({
        '@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateReady'},
      });
      await pumpEventQueue();
      await expectLater(
        authorize(client, cfg(accounts[0]), allowProduction: true, login: true),
        throwsA(isA<AccountRefused>()),
      );
      expect(
        tg.requests.map((r) => r['@type']),
        containsAllInOrder(['getMe', 'close']),
      );
      expect(client.isClosed, isTrue);
    });

    test('normal-server accounts only by hand: MNEMOS_LIVE_PRODUCTION=1 and '
        'not in CI', () {
      expect(liveProductionAllowed({}), isFalse);
      expect(liveProductionAllowed({liveProductionVariable: '1'}), isTrue);
      expect(
        liveProductionAllowed({liveProductionVariable: '1', 'CI': 'true'}),
        isFalse,
      );
      expect(
        liveProductionAllowed({
          liveProductionVariable: '1',
          'GITHUB_ACTIONS': 'true',
        }),
        isFalse,
      );
      expect(liveProductionAllowed({liveProductionVariable: 'yes'}), isFalse);
    });
  });
}
