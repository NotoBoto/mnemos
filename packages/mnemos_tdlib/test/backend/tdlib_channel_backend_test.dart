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
    // Every request, answer and update, closing included, had the shape
    // of TDLib 1.8.71 (td_schema.dart).
    expect(tg.schemaErrors, isEmpty);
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
    // TDLib 1.8.71: inputMessageDocument → inputDocument → inputFileLocal.
    final document = content['document'] as Map<String, dynamic>;
    expect(document['@type'], 'inputDocument');
    expect(document['disable_content_type_detection'], isTrue);
    expect((document['document'] as Map)['@type'], 'inputFileLocal');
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

  test('SYNC-13-f: FLOOD_WAIT has no ceiling (a day stays a day); a 429 '
      'without a number is marked inexact', () {
    ChannelException of(int code, String m) =>
        channelErrorOf(TdError(code, m, 'sendMessage'));
    expect(
      of(429, 'FLOOD_WAIT_86400'),
      isA<FloodWait>()
          .having((e) => e.seconds, 'seconds', 86400)
          .having((e) => e.exact, 'exact', isTrue),
    );
    expect(
      of(429, 'Too Many Requests: retry after 86400'),
      isA<FloodWait>().having((e) => e.seconds, 'seconds', 86400),
    );
    expect(
      of(429, 'Too Many Requests'),
      isA<FloodWait>().having((e) => e.exact, 'exact', isFalse),
    );
  });

  test('INVARIANTS.md #31: no connection is told; one lost before the '
      'backend opened is known at once', () async {
    Future<void> state(String name) async {
      tg.push({
        '@type': 'updateConnectionState',
        'state': {'@type': 'connectionState$name'},
      });
      await Future<void>.delayed(Duration.zero);
    }

    expect(backend.offline, isFalse);
    final got = <bool>[];
    final sub = backend.offlineChanges.listen(got.add);
    for (final s in [
      'WaitingForNetwork',
      'ConnectingToProxy',
      'Connecting',
      'Updating',
      'Ready',
    ]) {
      await state(s);
    }
    expect(got, [true, true, true, false, false]);
    await sub.cancel();

    await state('WaitingForNetwork');
    final second = TdlibChannelBackend(
      client,
      chatId: tg.chatId,
      tempDir: backend.tempDir,
      ownsClient: false,
    );
    expect(second.offline, isTrue);
    await second.close();
  });

  group('SYNC-13-c: account problems (MNEMOS_REQUIREMENTS.md 3.9)', () {
    test('errors: spam restriction, freeze, gone account, ended session; '
        'checked before FLOOD_WAIT; the message keeps only the code', () {
      ChannelException of(int code, String m) =>
          channelErrorOf(TdError(code, m, 'sendMessage'));
      expect(
        of(403, 'USER_RESTRICTED'),
        isA<AccountRestricted>()
            .having((e) => e.kind, 'kind', RestrictionKind.spam)
            .having((e) => e.retryable, 'retryable', false),
      );
      expect(
        of(400, 'PEER_FLOOD'),
        isA<AccountRestricted>().having(
          (e) => e.kind,
          'kind',
          RestrictionKind.spam,
        ),
      );
      for (final m in [
        'FROZEN_METHOD_INVALID',
        'FROZEN_PARTICIPANT_MISSING',
        'Some FROZEN_NEW_THING happened',
      ]) {
        expect(
          of(420, m),
          isA<AccountRestricted>().having(
            (e) => e.kind,
            'kind',
            RestrictionKind.frozen,
          ),
          reason: m,
        );
      }
      expect(of(401, 'USER_DEACTIVATED_BAN'), isA<AccountGone>());
      expect(of(401, 'USER_DEACTIVATED'), isA<AccountGone>());
      expect(of(400, 'PHONE_NUMBER_BANNED'), isA<AccountGone>());
      expect(of(401, 'AUTH_KEY_UNREGISTERED'), isA<SessionEnded>());
      expect(of(401, 'SESSION_REVOKED'), isA<SessionEnded>());
      expect(of(401, 'Unauthorized'), isA<SessionEnded>());
      // Another user deactivated, a lowercase word, a file name: no.
      expect(of(400, 'INPUT_USER_DEACTIVATED'), isA<ChannelError>());
      expect(of(400, 'path /tmp/frozen_pizza.jpg'), isA<ChannelError>());
      // Not account problems.
      expect(of(429, 'FLOOD_WAIT_7'), isA<FloodWait>());
      expect(of(400, 'MEDIA_EMPTY'), isA<ChannelError>());
      // Only the code goes into the exception, not the rest of the text.
      final e = of(403, r'USER_RESTRICTED for C:\Users\alice\a.jpg');
      expect(e.message, isNot(contains('alice')));
    });

    test(
      'a refused send and a refused request become account problems',
      () async {
        tg.sendFailures['a.bin'] = {'code': 403, 'message': 'USER_RESTRICTED'};
        await expectLater(
          backend.sendDocument('a.bin', bytes(3)),
          throwsA(isA<AccountRestricted>()),
        );
        tg.faults['getChat'] = [
          {'code': 401, 'message': 'SESSION_REVOKED'},
        ];
        await expectLater(backend.topMessageId(), throwsA(isA<SessionEnded>()));
        expect(backend.tempDir.listSync(), isEmpty);
      },
    );

    test('updateFreezeState: frozen with the appeal link, then lifted; one '
        'reported before the backend opened is not missed', () async {
      final got = <AccountSignal>[];
      final sub = backend.accountSignals.listen(got.add);
      await Future<void>.delayed(Duration.zero);
      tg.push({
        '@type': 'updateFreezeState',
        'is_frozen': true,
        'freezing_date': 1,
        'deletion_date': 2,
        'appeal_link': 'https://t.me/spambot?start=appeal',
      });
      await Future<void>.delayed(Duration.zero);
      tg.push({
        '@type': 'updateFreezeState',
        'is_frozen': false,
        'freezing_date': 0,
        'deletion_date': 0,
        'appeal_link': '',
      });
      await Future<void>.delayed(Duration.zero);
      expect(got.map((s) => s.status), [
        AccountStatus.frozen,
        AccountStatus.ok,
      ]);
      expect(got.first.appealLink, 'https://t.me/spambot?start=appeal');
      expect(got.last.appealLink, isNull);
      await sub.cancel();

      // Frozen again, before a second backend on the same client exists.
      tg.push({'@type': 'updateFreezeState', 'is_frozen': true});
      await Future<void>.delayed(Duration.zero);
      final second = TdlibChannelBackend(
        client,
        chatId: tg.chatId,
        tempDir: backend.tempDir,
        ownsClient: false,
      );
      final early = await second.accountSignals.first;
      expect(early.status, AccountStatus.frozen);
      expect(early.appealLink, isNull);
      await second.close();
      // A lift before a backend opened is passed on as well.
      tg.push({'@type': 'updateFreezeState', 'is_frozen': false});
      await Future<void>.delayed(Duration.zero);
      final third = TdlibChannelBackend(
        client,
        chatId: tg.chatId,
        tempDir: backend.tempDir,
        ownsClient: false,
      );
      expect((await third.accountSignals.first).status, AccountStatus.ok);
      await third.close();
    });

    test(
      'a session that logs out is reported; closing the backend is not',
      () async {
        final got = <AccountSignal>[];
        final sub = backend.accountSignals.listen(got.add);
        await Future<void>.delayed(Duration.zero);
        tg.push({
          '@type': 'updateAuthorizationState',
          'authorization_state': {'@type': 'authorizationStateLoggingOut'},
        });
        await Future<void>.delayed(Duration.zero);
        expect(got.single.status, AccountStatus.sessionEnded);
        await sub.cancel();
        expect(
          TdlibChannelBackend.sessionEndedBy({
            '@type': 'authorizationStateClosed',
          }),
          isFalse,
        );
        expect(
          TdlibChannelBackend.sessionEndedBy({
            '@type': 'authorizationStateReady',
          }),
          isFalse,
        );
      },
    );
  });

  group('SYNC-13-b: channel checks', () {
    test('the owner of a plain channel: fine', () async {
      final c = await backend.checkChannel();
      expect(c.problems, isEmpty);
      expect(c.isOwner, isTrue);
      expect(
        tg.requests.where((r) => r['@type'] == 'getSupergroup').single,
        containsPair('supergroup_id', tg.supergroupId),
      );
    });

    test('auto-delete, protected content, a group or a forum', () async {
      tg
        ..autoDelete = 86400
        ..protectedContent = true;
      expect((await backend.checkChannel()).problems, [
        ChannelProblem.autoDelete,
        ChannelProblem.protectedContent,
      ]);
      tg
        ..autoDelete = 0
        ..protectedContent = false
        ..isChannel = false;
      expect((await backend.checkChannel()).problems, [
        ChannelProblem.notChannel,
      ]);
      tg
        ..isChannel = true
        ..isForum = true;
      expect((await backend.checkChannel()).problems, [
        ChannelProblem.notChannel,
      ]);
    });

    test('SYNC-13-b, SYNC-13-d: an active public name holds writes; a '
        'disabled one or none does not', () async {
      Map<String, dynamic> names({
        List<String> active = const [],
        List<String> disabled = const [],
        List<String> collectible = const [],
      }) => {
        'active_usernames': active,
        'disabled_usernames': disabled,
        'editable_username': active.isEmpty ? '' : active.first,
        'collectible_usernames': collectible,
      };
      tg.usernames = names(active: ['open']);
      final c = await backend.checkChannel();
      expect(c.problems, [ChannelProblem.public]);
      expect(c.holdsWrites, isTrue);
      // A collectible name (Fragment) counts while it is active.
      tg.usernames = names(active: ['rare'], collectible: ['rare']);
      expect((await backend.checkChannel()).problems, [ChannelProblem.public]);
      // Disabled names: nobody finds the channel by them.
      tg.usernames = names(disabled: ['old']);
      expect((await backend.checkChannel()).problems, isEmpty);
      tg.usernames = names();
      expect((await backend.checkChannel()).problems, isEmpty);
      tg.usernames = null;
      expect((await backend.checkChannel()).problems, isEmpty);
      // Together with other problems, in the fixed order.
      tg
        ..usernames = names(active: ['open'])
        ..autoDelete = 60;
      expect((await backend.checkChannel()).problems, [
        ChannelProblem.autoDelete,
        ChannelProblem.public,
      ]);
    });

    test('an administrator: every missing right; in a channel editing '
        'also pins', () async {
      tg.myStatus = FakeTelegram.adminWith({
        'can_post_messages',
        'can_edit_messages',
        'can_delete_messages',
      });
      var c = await backend.checkChannel();
      expect(c.problems, isEmpty);
      expect(c.isOwner, isFalse);
      tg.myStatus = FakeTelegram.adminWith({
        'can_post_messages',
        'can_delete_messages',
        'can_pin_messages', // groups only: does not count in a channel
      });
      c = await backend.checkChannel();
      expect(c.problems, [ChannelProblem.cannotEdit, ChannelProblem.cannotPin]);
      tg.myStatus = {'@type': 'chatMemberStatusLeft'};
      c = await backend.checkChannel();
      expect(c.problems, [
        ChannelProblem.cannotPost,
        ChannelProblem.cannotEdit,
        ChannelProblem.cannotDelete,
        ChannelProblem.cannotPin,
      ]);
      expect(c.holdsWrites, isTrue);
    });

    test('SYNC-13-f (review А #116, 5): re-checks on updates go through the '
        'pacer the profile gives (its scheduler)', () async {
      await backend.checkChannel(); // learns the supergroup id
      var paced = 0;
      backend.checkPacer = (check) {
        paced++;
        return check();
      };
      final seen = <ChannelCheck>[];
      final sub = backend.channelChecks.listen(seen.add);
      tg.setProtectedContent(true);
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(paced, 1);
      expect(seen.last.problems, [ChannelProblem.protectedContent]);
      await sub.cancel();
    });

    test('updates of this chat check again; other chats do not', () async {
      final seen = <ChannelCheck>[];
      final sub = backend.channelChecks.listen(seen.add);
      await backend.checkChannel(); // learns the supergroup id
      Future<void> settle() async {
        for (var i = 0; i < 10; i++) {
          await Future<void>.delayed(Duration.zero);
        }
      }

      tg.setAutoDelete(3600);
      await settle();
      expect(seen.last.problems, [ChannelProblem.autoDelete]);
      tg.setAutoDelete(0);
      tg.setProtectedContent(true);
      await settle();
      expect(seen.last.problems, [ChannelProblem.protectedContent]);
      tg.setProtectedContent(false);
      tg.setMyStatus(FakeTelegram.adminWith({'can_post_messages'}));
      await settle();
      expect(seen.last.problems, contains(ChannelProblem.cannotDelete));
      // SYNC-13-b, SYNC-13-d: a public name comes with updateSupergroup;
      // made private again, the next check has no problem left.
      tg.setMyStatus(
        FakeTelegram.adminWith({
          'can_post_messages',
          'can_edit_messages',
          'can_delete_messages',
        }),
      );
      await settle();
      expect(seen.last.problems, isEmpty);
      tg.setUsernamesElsewhere({
        'active_usernames': ['open'],
        'disabled_usernames': <String>[],
        'editable_username': 'open',
        'collectible_usernames': <String>[],
      });
      expect((await backend.checkChannel()).problems, [ChannelProblem.public]);
      await settle();
      expect(seen.last.problems, [ChannelProblem.public]);
      tg.setUsernamesElsewhere({
        'active_usernames': <String>[],
        'disabled_usernames': ['open'],
        'editable_username': '',
        'collectible_usernames': <String>[],
      });
      expect((await backend.checkChannel()).problems, isEmpty);
      await settle();
      expect(seen.last.problems, isEmpty);
      final n = seen.length;
      tg.push({
        '@type': 'updateChatMessageAutoDeleteTime',
        'chat_id': tg.chatId - 1,
        'message_auto_delete_time': 60,
      });
      tg.push({
        '@type': 'updateSupergroup',
        'supergroup': {'@type': 'supergroup', 'id': tg.supergroupId + 1},
      });
      await settle();
      expect(seen, hasLength(n));
      await sub.cancel();
    });

    group('SYNC-13-b, SYNC-13-d: public names changed in another app '
        '(user check 19.12.2026)', () {
      Map<String, dynamic> names(List<String> active) => {
        'active_usernames': active,
        'disabled_usernames': <String>[],
        'editable_username': active.isEmpty ? '' : active.first,
        'collectible_usernames': <String>[],
      };
      Future<void> settle() async {
        for (var i = 0; i < 10; i++) {
          await Future<void>.delayed(Duration.zero);
        }
      }

      List<Map<String, dynamic>> looks() => [
        for (final r in tg.requests)
          if (r['@type'] == 'searchChatMessages' && r['filter'] == null) r,
      ];

      test('nothing tells of the change by itself; a check looks at the '
          'server first and then sees it', () async {
        final seen = <ChannelCheck>[];
        final sub = backend.channelChecks.listen(seen.add);
        expect((await backend.checkChannel()).problems, isEmpty);
        expect(looks(), hasLength(1));
        expect(looks().single['limit'], 1);
        expect(looks().single['chat_id'], tg.chatId);
        // How Telegram behaves (the fake follows the live record): no
        // update, and TDLib's memory keeps the old names.
        tg.setUsernamesElsewhere(names(['open']));
        await settle();
        expect(seen, isEmpty);
        expect(tg.usernames, isNull);
        // The check of the app back on screen.
        expect((await backend.checkChannel()).problems, [
          ChannelProblem.public,
        ]);
        expect(looks(), hasLength(2));
        await settle();
        // The update that came with the answer is told too, and its own
        // check finds the same.
        expect(seen, isNotEmpty);
        expect(seen.every((c) => c.isPublic), isTrue);
        tg.setUsernamesElsewhere(names([]));
        expect((await backend.checkChannel()).problems, isEmpty);
        await sub.cancel();
      });

      test('a look that fails fails the check: the names in memory may be '
          'out of date', () async {
        await backend.checkChannel();
        tg.setUsernamesElsewhere(names(['open']));
        tg.faults['searchChatMessages'] = [
          {'code': 500, 'message': 'Internal'},
        ];
        await expectLater(
          backend.checkChannel(),
          throwsA(isA<ChannelException>()),
        );
        expect((await backend.checkChannel()).problems, [
          ChannelProblem.public,
        ]);
      });

      test('review A of PR 125, M5: a check that finds a look in flight '
          'waits for it and shares one look sent after it', () async {
        final n = looks().length;
        final three = await Future.wait([
          backend.checkChannel(),
          backend.checkChannel(),
          backend.checkChannel(),
        ]);
        expect(three.map((c) => c.problems), everyElement(isEmpty));
        expect(looks(), hasLength(n + 2));
      });

      test('review A of PR 125, M5: a look sent before the change is not '
          'the answer of a check asked after it', () async {
        await backend.checkChannel();
        tg.holdLooks = true;
        final before = backend.checkChannel();
        await settle();
        expect(tg.heldLooks, hasLength(1));
        // The server has answered the first look; the name comes after.
        tg.setUsernamesElsewhere(names(['open']));
        final after = backend.checkChannel();
        await settle();
        tg.releaseLooks();
        await before;
        expect((await after).problems, [ChannelProblem.public]);
        expect(looks(), hasLength(3));
      });

      test('review A of PR 125, M3: a look held while offline holds the '
          'check and no more; it answers when the network is back', () async {
        await backend.checkChannel();
        tg
          ..holdLooks = true
          ..setUsernamesElsewhere(names(['open']));
        ChannelCheck? got;
        final check = backend.checkChannel().then((c) => got = c);
        await settle();
        expect(got, isNull);
        // Other requests of the backend are not held by it.
        expect(await backend.getMessages([1 << 20]), [null]);
        tg.releaseLooks();
        await check;
        expect(got!.problems, [ChannelProblem.public]);
      });

      test('review A of PR 125, B1: removed from the channel, the search is '
          'refused (live run of 20.12.2026: 400 «Can\'t access the chat»); '
          'the check answers with the rights problem, by the update and '
          'when asked', () async {
        final seen = <ChannelCheck>[];
        final sub = backend.channelChecks.listen(seen.add);
        await backend.checkChannel();
        for (final status in [
          {'@type': 'chatMemberStatusBanned', 'banned_until_date': 0},
          {'@type': 'chatMemberStatusLeft'},
        ]) {
          seen.clear();
          tg.setMyStatus(status);
          await settle();
          expect(seen.single.problems, contains(ChannelProblem.cannotPost));
          final asked = await backend.checkChannel();
          expect(asked.problems, contains(ChannelProblem.cannotPost));
          expect(asked.holdsWrites, isTrue);
          expect(asked.isOwner, isFalse);
        }
        await sub.cancel();
      });

      test('review A of PR 125, B1: only a look the server did not answer '
          'fails the check — no network or FLOOD_WAIT; a look refused for '
          'another reason leaves the answer to what TDLib remembers', () async {
        await backend.checkChannel();
        tg.faults['searchChatMessages'] = [
          {'code': 400, 'message': 'CHANNEL_PRIVATE'},
          {'code': 400, 'message': 'SOMETHING_NEW'},
          {'code': 429, 'message': 'Too Many Requests: retry after 7'},
          {'code': 500, 'message': 'Internal'},
        ];
        expect((await backend.checkChannel()).problems, isEmpty);
        expect((await backend.checkChannel()).problems, isEmpty);
        await expectLater(
          backend.checkChannel(),
          throwsA(isA<FloodWait>().having((e) => e.seconds, 'seconds', 7)),
        );
        await expectLater(backend.checkChannel(), throwsA(isA<NetworkError>()));
      });

      test('review A of PR 125, M2: a re-check caused by an update reads '
          'what TDLib remembers, without a look', () async {
        final seen = <ChannelCheck>[];
        final sub = backend.channelChecks.listen(seen.add);
        await backend.checkChannel();
        final n = looks().length;
        tg.setAutoDelete(3600);
        await settle();
        tg.setProtectedContent(true);
        await settle();
        tg.setMyStatus(FakeTelegram.adminWith({'can_post_messages'}));
        await settle();
        expect(seen, hasLength(3));
        expect(looks(), hasLength(n));
        // The update a look brings is told without a second look.
        tg.setUsernamesElsewhere(names(['open']));
        await backend.checkChannel();
        await settle();
        expect(seen.last.isPublic, isTrue);
        expect(looks(), hasLength(n + 1));
        await sub.cancel();
      });

      test('a send brings the change too: writes stop after the first '
          'record at the latest', () async {
        final guard = AccountGuard(backend, nowMs: () => 0);
        await guard.checkChannel();
        tg.setUsernamesElsewhere(names(['open']));
        await guard.sendText('one');
        await settle();
        expect(guard.channelProblems, [ChannelProblem.public]);
        await expectLater(guard.sendText('two'), throwsA(isA<ChannelUnfit>()));
      });

      test(
        'the live record of 20.12.2026 (test servers, TDLib 1.8.71; ids '
        'and names scrubbed): no update after the change elsewhere, '
        '`getChatHistory` stays stale, the search brings `updateSupergroup` '
        'before its answer; the backend follows the recorded update',
        () async {
          final rows = [
            for (final l in File(
              'test/backend/recordings/public_names_live.jsonl',
            ).readAsLinesSync())
              if (l.isNotEmpty) jsonDecode(l) as Map<String, dynamic>,
          ];
          int at(String what, [int from = 0]) => rows.indexWhere(
            (r) => (r['what'] as String).startsWith(what),
            from,
          );
          bool isUpdate(Map<String, dynamic> r) =>
              r['who'] == 'A' && r['what'] == 'update updateSupergroup';
          // The other session clears the name; six seconds on the first
          // session knows nothing, and a history request changes nothing.
          final cleared = at('toggle to public=false');
          final stale = at('RESULT getChatHistory: stale', cleared);
          expect(stale, greaterThan(cleared));
          expect(rows.sublist(cleared, stale).where(isUpdate), isEmpty);
          expect(
            (rows[stale]['t'] as int) - (rows[cleared]['t'] as int),
            greaterThan(10000),
          );
          // The search: the update, then the answer.
          final asked = at('candidate searchChatMessages', stale);
          expect(rows.sublist(stale, asked).where(isUpdate), isEmpty);
          expect(isUpdate(rows[asked + 1]), isTrue);
          expect(rows[asked + 2]['what'], 'ok searchChatMessages');
          expect(
            rows[at('RESULT searchChatMessages')]['what'],
            endsWith('FRESH'),
          );

          // The recorded updates, as TDLib sent them, through the backend.
          final seen = <ChannelCheck>[];
          final sub = backend.channelChecks.listen(seen.add);
          await backend.checkChannel();
          for (final r in rows.where(isUpdate)) {
            final u = jsonDecode(jsonEncode(r['data'])) as Map<String, dynamic>;
            final sg = u['supergroup'] as Map<String, dynamic>;
            sg['id'] = tg.supergroupId;
            expect(
              TdlibChannelBackend.isPublicSupergroup(sg),
              rows.indexOf(r) < cleared,
            );
            // What TDLib remembers once it has sent the update: the
            // update's own check reads that, without a look.
            final names = sg['usernames'] as Map<String, dynamic>?;
            tg.usernames = names == null ? null : ({...names}..remove('@type'));
            seen.clear();
            tg.push(u);
            await settle();
            expect(seen.last.isPublic, rows.indexOf(r) < cleared);
          }
          await sub.cancel();
        },
      );

      test('the open profile stops writes when a check sees the public '
          'name and lifts them when private again', () async {
        // The host's own guard (CoreHost wraps every backend in it): it is
        // what turns a check into ChannelCheckChanged, and an empty list
        // after a public one into the advice of SYNC-13-e in the app.
        final guard = AccountGuard(backend, nowMs: () => 0);
        final changed = <List<ChannelProblem>>[];
        guard.onChannelChanged = () => changed.add(guard.channelProblems);
        await guard.checkChannel(); // the opening
        expect(guard.channelHeld, isFalse);
        tg.setUsernamesElsewhere(names(['open']));
        await settle();
        expect(changed, isEmpty);
        await guard.checkChannel(); // the app is back on screen
        await settle();
        expect(changed, [
          [ChannelProblem.public],
        ]);
        expect(guard.channelHeld, isTrue);
        tg.setUsernamesElsewhere(names([]));
        await guard.checkChannel();
        await settle();
        expect(changed.last, isEmpty);
        expect(changed, hasLength(2));
        expect(guard.channelHeld, isFalse);
      });
    });

    test('a check that fails is an error of the call; an update whose '
        'check fails is skipped', () async {
      tg.faults['getChat'] = [
        {'code': 500, 'message': 'Internal'},
      ];
      await expectLater(
        backend.checkChannel(),
        throwsA(isA<ChannelException>()),
      );
      await backend.checkChannel();
      final seen = <ChannelCheck>[];
      final sub = backend.channelChecks.listen(seen.add);
      tg.faults['getChat'] = [
        {'code': 500, 'message': 'Internal'},
      ];
      tg.setAutoDelete(60);
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(seen, isEmpty);
      await sub.cancel();
    });
  });

  test('review of PR 64, В2: only the listed Telegram service messages are '
      'service; a photo, video, voice note, poll, sticker or an unknown '
      'type is content of the user', () {
    ChannelEntry of(Map<String, dynamic> content) =>
        TdlibChannelBackend.entryOf({
          '@type': 'message',
          'id': 1 << 20,
          'date': 1,
          'content': content,
        });
    for (final t in TdlibChannelBackend.serviceContents) {
      final e = of({'@type': t});
      expect(e.service, isTrue, reason: t);
      expect((e.text, e.fileName, e.caption), (null, null, null));
    }
    for (final t in const [
      'messagePhoto',
      'messageVideo',
      'messageVoiceNote',
      'messageVideoNote',
      'messageAudio',
      'messageAnimation',
      'messagePoll',
      'messageSticker',
      'messageLocation',
      'messageContact',
      'messageUnsupported',
      'messageSomethingNew',
    ]) {
      final e = of({
        '@type': t,
        'caption': {'@type': 'formattedText', 'text': 'my holiday'},
      });
      expect(e.service, isFalse, reason: t);
    }
    expect(
      of({
        '@type': 'messageText',
        'text': {'@type': 'formattedText', 'text': 'a post'},
      }).service,
      isFalse,
    );
    // The fresh channel itself: TDLib's "channel created".
    expect(
      TdlibChannelBackend.serviceContents,
      contains('messageSupergroupChatCreate'),
    );
  });

  test('SYNC-13-a: the closed list of Telegram service messages in the '
      'spec is exactly TdlibChannelBackend.serviceContents', () {
    final spec = File('../../docs/INDEX_SYNC_SPEC.md').readAsLinesSync();
    final rule = spec.singleWhere(
      (l) => l.startsWith('- **«Пустой» канал** (`SYNC-13-a`'),
    );
    final listed = {
      for (final m in RegExp('`(message[A-Z][A-Za-z]*)`').allMatches(rule))
        m.group(1)!,
    };
    expect(listed, TdlibChannelBackend.serviceContents);
  });

  group('a TDLib database made anew (after a session ended TDLib wipes its '
      'own; manual check of 20.12.2026, «Войти снова»)', () {
    late TdClient fresh;
    Future<TdlibChannelBackend> openFresh(
      FakeTelegram tg2, {
      int maxLoadCalls = 1000,
    }) async {
      final td2 = TdJson.custom(tg2, () async => tg2);
      addTearDown(() async {
        await td2.dispose();
        expect(tg2.schemaErrors, isEmpty);
      });
      final c = fresh = await td2.createClient();
      // A refused open leaves the client to its owner.
      addTearDown(() async {
        if (!c.isClosed) await c.close();
      });
      final b = await TdlibChannelBackend.open(
        c,
        chatId: tg2.chatId,
        maxLoadCalls: maxLoadCalls,
        tempDir: Directory('${temp.path}${Platform.pathSeparator}fresh-tmp'),
      );
      addTearDown(b.close);
      return b;
    }

    List<String> lists(FakeTelegram tg2) => [
      for (final r in tg2.requests)
        if (r['@type'] == 'loadChats')
          (r['chat_list'] as Map)['@type'] as String,
    ];

    test('the channel is not known until the chat lists are loaded: open '
        'loads them and opens it', () async {
      final tg2 = FakeTelegram()
        ..freshDatabase = true
        ..slowChatLoads = 2;
      await openFresh(tg2);
      expect(tg2.chatOpen, isTrue);
      // Stopped as soon as the chat was known: the archive was not read.
      expect(lists(tg2), ['chatListMain', 'chatListMain', 'chatListMain']);
    });

    test('an archived channel is found in the archive', () async {
      final tg2 = FakeTelegram()
        ..freshDatabase = true
        ..chatListOfStorage = 'chatListArchive';
      await openFresh(tg2);
      expect(tg2.chatOpen, isTrue);
      expect(lists(tg2).last, 'chatListArchive');
    });

    test('a channel in no list stays ChannelNotFound, and a known one '
        'loads no lists', () async {
      final tg2 = FakeTelegram()
        ..freshDatabase = true
        ..chatListOfStorage = 'none';
      await expectLater(openFresh(tg2), throwsA(isA<ChannelNotFound>()));
      expect(tg2.chatOpen, isFalse);
      expect(lists(tg2), contains('chatListArchive'));
      // setUp opened a known chat.
      expect(lists(tg), isEmpty);
    });

    test('a flood wait while loading is told as it is', () async {
      final tg2 = FakeTelegram()
        ..freshDatabase = true
        ..faults['loadChats'] = [
          {'code': 429, 'message': 'FLOOD_WAIT_7'},
        ];
      await expectLater(openFresh(tg2), throwsA(isA<FloodWait>()));
    });

    test('a session that ended and a broken connection while loading are '
        'told as they are; the refused backend listens no more', () async {
      for (final (fault, matcher) in [
        (
          {'code': 401, 'message': 'AUTH_KEY_UNREGISTERED'},
          isA<SessionEnded>(),
        ),
        ({'code': 500, 'message': 'Connection lost'}, isA<NetworkError>()),
      ]) {
        final tg2 = FakeTelegram()
          ..freshDatabase = true
          ..faults['loadChats'] = [fault];
        await expectLater(openFresh(tg2), throwsA(matcher));
        expect(tg2.chatOpen, isFalse);
        // (review) The subscription of the refused backend is cancelled:
        // the client's updates have no listener left.
        expect(fresh.hasUpdateListeners, isFalse);
      }
    });

    test('(review) lists that never end: cut short after the calls allowed '
        'per list, told as a network error, not as a channel that is '
        'gone', () async {
      final tg2 = FakeTelegram()
        ..freshDatabase = true
        ..endlessChats = true;
      await expectLater(
        openFresh(tg2, maxLoadCalls: 3),
        throwsA(
          isA<NetworkError>().having((e) => e.retryable, 'retryable', isTrue),
        ),
      );
      expect(lists(tg2), ['chatListMain', 'chatListMain', 'chatListMain']);
    });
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

  test('SYNC-7.3-e: forgetLocalCopy deletes the file of a fresh message '
      'from the TDLib cache and leaves the message', () async {
    final id = await backend.sendDocument('f.bin', bytes(100));
    tg.requests.clear();
    await backend.forgetLocalCopy(id);
    expect(tg.requests.map((r) => r['@type']), [
      'getMessage',
      'deleteFile',
      'getMessage',
    ]);
    expect(await backend.downloadDocument(id), bytes(100));
    await expectLater(
      backend.forgetLocalCopy(4242),
      throwsA(isA<ChannelNotFound>()),
    );
  });

  test(
    'SYNC-7.3-e: a local copy is left only while a file is at the path '
    'TDLib names (the source of an upload, already deleted, is not one)',
    () async {
      final dir = await Directory.systemTemp.createTemp('mnemos-forget');
      addTearDown(() => dir.delete(recursive: true));
      final left = File('${dir.path}${Platform.pathSeparator}f.bin');
      await left.writeAsBytes(bytes(100));
      // What TDLib answers after an upload: deleteFile changes nothing.
      final file = <String, dynamic>{
        '@type': 'file',
        'id': 1,
        'local': <String, dynamic>{
          '@type': 'localFile',
          'path': left.path,
          'can_be_deleted': false,
          'is_downloading_completed': true,
          'downloaded_size': 100,
        },
      };
      expect(TdlibChannelBackend.localCopyLeft(file), isTrue);
      await left.delete();
      expect(TdlibChannelBackend.localCopyLeft(file), isFalse);
      expect(
        TdlibChannelBackend.localCopyLeft({
          '@type': 'file',
          'local': <String, dynamic>{'@type': 'localFile', 'path': ''},
        }),
        isFalse,
      );
      expect(TdlibChannelBackend.localCopyLeft({'@type': 'file'}), isFalse);
    },
  );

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

  test('history after an id that is no message id (live run 15.12.2026: '
      'TDLib refuses it as from_message_id)', () async {
    final a = await backend.sendText('a');
    final b = await backend.sendText('b');
    for (final after in [a.id - 1, a.id + 3, b.id - 2]) {
      expect(isValidMessageId(after), isFalse);
      final page = await backend.history(afterId: after);
      expect(page.map((e) => e.id), [
        for (final id in [a.id, b.id])
          if (id > after) id,
      ], reason: 'after $after');
    }
    final from = [
      for (final r in tg.requests)
        if (r['@type'] == 'getChatHistory') r['from_message_id'] as int,
    ];
    expect(from.every(isValidMessageId), isTrue);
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

  test('a part still being written by the client before does not fail the '
      'next opening; its folder gone does not fail the writer', () async {
    final gate = Completer<void>(), begun = Completer<void>();
    Stream<List<int>> bytes() async* {
      yield [1, 2, 3];
      begun.complete();
      await gate.future;
    }

    final sent = backend.sendPart(
      '0123456789abcdef0123456789abcdef.0.mnm',
      3,
      bytes(),
      caption: () async => 'μ1:part',
    );
    final ended = expectLater(sent, throwsA(isA<ChannelException>()));
    await begun.future;
    await backend.close();
    await TdlibChannelBackend.clearTemp(backend.tempDir);
    gate.complete();
    await ended;
    // The writer took its file away, where the clearing could not.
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

    test('files/temp is a folder before TDLib starts: TDLib 1.8.71 on '
        'Windows writes the first temporary file of a fresh database to '
        'files/temp itself, and every later download fails (live run '
        '15.12.2026)', () async {
      final sep = Platform.pathSeparator;
      final data = '${temp.path}${sep}acct';
      final tempPath = '$data${sep}files${sep}temp';
      // A fresh data folder: nothing there yet.
      prepareTdlibFiles(data);
      expect(FileSystemEntity.isDirectorySync(tempPath), isTrue);
      // A folder that hit the TDLib bug: a file where the folder goes.
      Directory(tempPath).deleteSync();
      File(tempPath).writeAsBytesSync(List.filled(64, 1));
      prepareTdlibFiles(data);
      expect(FileSystemEntity.isDirectorySync(tempPath), isTrue);
      // A good folder keeps its content.
      File('$tempPath${sep}5').writeAsBytesSync([1]);
      prepareTdlibFiles(data);
      expect(File('$tempPath${sep}5').existsSync(), isTrue);

      // authorize prepares it before setTdlibParameters.
      File(tempPath).parent.deleteSync(recursive: true);
      File(tempPath).createSync(recursive: true);
      final login = authorize(
        client,
        TdlibSessionConfig(
          account: config.account,
          dataDir: data,
          apiId: 1,
          apiHash: 'h',
        ),
      );
      tg.push({
        '@type': 'updateAuthorizationState',
        'authorization_state': {
          '@type': 'authorizationStateWaitTdlibParameters',
        },
      });
      await pumpEventQueue();
      expect(tg.requests.last['@type'], 'setTdlibParameters');
      expect(FileSystemEntity.isDirectorySync(tempPath), isTrue);
      tg.push({
        '@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateReady'},
      });
      expect(await login, 77);
    });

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
