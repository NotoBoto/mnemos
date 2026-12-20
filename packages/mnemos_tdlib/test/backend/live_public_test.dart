// Live check of SYNC-13-b and SYNC-13-c with two sessions of one account
// (docs/LIVE_TESTS.md). Session A is the logged-in session of
// MNEMOS_LIVE_ACCOUNT; session B is a second session of the same account,
// logged in by QR here (A confirms it; no code is typed) in a folder of its
// own beside A's.
//
// B gives the run's channel a public name and takes it away:
// `checkChannel` of A sees both (Telegram tells A nothing by itself, live
// record of 20.12.2026). Then A ends B's session: `accountSignals` of B
// gives `sessionEnded`.
//
// Test servers only: skipped when MNEMOS_LIVE_PRODUCTION is set. An account
// with a cloud password cannot log in by QR alone: the test fails and says
// so. Creates one channel and deletes it; B is logged out and its folder is
// deleted, whatever happens. Prints no ids and no names (INVARIANTS.md #24,
// #25).
@TestOn('vm')
@Tags(['live'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';

const _title = 'Mnemos live public';

void _say(String what) {
  // ignore: avoid_print
  print('live public: $what');
}

/// Logs [b] in by QR, confirmed by [a]. False: a cloud password is asked.
Future<bool> _qrLogin(TdClient a, TdClient b, TdObject params) async {
  final done = Completer<bool>();
  var asked = false;
  Future<void> on(TdObject s) async {
    switch (s['@type']) {
      case 'authorizationStateWaitTdlibParameters':
        await b.send(params);
      case 'authorizationStateWaitPhoneNumber':
        if (asked) return;
        asked = true;
        await b.send({
          '@type': 'requestQrCodeAuthentication',
          'other_user_ids': <int>[],
        });
      case 'authorizationStateWaitOtherDeviceConfirmation':
        await a.send({
          '@type': 'confirmQrCodeAuthentication',
          'link': s['link'],
        });
      case 'authorizationStateWaitPassword':
        if (!done.isCompleted) done.complete(false);
      case 'authorizationStateReady':
        if (!done.isCompleted) done.complete(true);
    }
  }

  void step(TdObject s) {
    on(s).catchError((Object e, StackTrace st) {
      if (!done.isCompleted) done.completeError(e, st);
    });
  }

  final sub = b.updates.listen((u) {
    if (u['@type'] == 'updateAuthorizationState') {
      step(u['authorization_state'] as TdObject);
    }
  });
  final current = b.authorizationState;
  if (current != null) step(current);
  try {
    return await done.future.timeout(const Duration(seconds: 90));
  } finally {
    await sub.cancel();
  }
}

/// How many chats of the main list are channels of this test.
Future<int> _channelsLeft(TdClient a) async {
  final chats = await a.send({
    '@type': 'getChats',
    'chat_list': {'@type': 'chatListMain'},
    'limit': 500,
  });
  var left = 0;
  for (final id in (chats['chat_ids'] as List).cast<int>()) {
    final chat = await a.send({'@type': 'getChat', 'chat_id': id});
    if (chat['title'] == _title) left++;
  }
  return left;
}

void main() {
  final env = Platform.environment;
  final account = env['MNEMOS_LIVE_ACCOUNT'];
  final skip =
      [
        'MNEMOS_LIVE_ACCOUNT',
        'MNEMOS_SECRETS',
        tdjsonPathVariable,
      ].any((k) => (env[k] ?? '').isEmpty)
      ? 'live account is not configured'
      : (env[liveProductionVariable] ?? '').isNotEmpty
      ? 'test servers only'
      : false;

  test(
    'SYNC-13-b, SYNC-13-c: a public name set and cleared by another session '
    'is seen by a check; an ended session is signalled',
    () async {
      final config = devSessionConfig(account!);
      expect(config.account.testDc, isTrue, reason: 'test servers only');
      final sep = Platform.pathSeparator;
      final bDir = '${config.dataDir}-live-second';
      final bConfig = TdlibSessionConfig(
        account: config.account,
        dataDir: bDir,
        apiId: config.apiId,
        apiHash: config.apiHash,
        deviceModel: 'Mnemos live test',
      );
      final td = TdJson.open();
      final a = await td.createClient();
      TdClient? b;
      int? chatId;
      TdlibChannelBackend? backendA;
      TdlibChannelBackend? backendB;
      try {
        final myId = await authorize(a, config);
        if (Directory(bDir).existsSync()) {
          Directory(bDir).deleteSync(recursive: true);
        }
        prepareTdlibFiles(bDir);
        b = await td.createClient();
        if (!await _qrLogin(a, b, bConfig.parameters())) {
          fail('the account has a cloud password: B cannot log in by QR');
        }
        final bMe = await b.send({'@type': 'getMe'});
        expect(bMe['id'], myId, reason: 'B is a session of the same account');
        _say('B logged in by QR');

        chatId = await createStorageChannel(a, _title);
        backendA = await TdlibChannelBackend.open(
          a,
          chatId: chatId,
          tempDir: Directory('${config.dataDir}${sep}upload-tmp'),
          ownsClient: false,
        );
        expect((await backendA.checkChannel()).isPublic, isFalse);
        _say('channel created; A: private');

        // A TDLib database made anew: the chat lists bring the channel.
        backendB = await TdlibChannelBackend.open(
          b,
          chatId: chatId,
          tempDir: Directory('$bDir${sep}upload-tmp'),
          ownsClient: false,
        );
        final chat = await b.send({'@type': 'getChat', 'chat_id': chatId});
        final supergroupId = (chat['type'] as Map)['supergroup_id'] as int;
        final random = Random.secure();
        final name =
            'mnl${List.generate(14, (_) => String.fromCharCode(97 + random.nextInt(26))).join()}';

        Future<void> setName(String username) => b!.send({
          '@type': 'setSupergroupUsername',
          'supergroup_id': supergroupId,
          'username': username,
        });

        await setName(name);
        final watch = Stopwatch()..start();
        var check = await backendA.checkChannel();
        expect(check.isPublic, isTrue, reason: 'B made the channel public');
        _say(
          'B set a public name; A check: public '
          '(${watch.elapsedMilliseconds} ms)',
        );

        await setName('');
        watch.reset();
        check = await backendA.checkChannel();
        expect(check.isPublic, isFalse, reason: 'B made the channel private');
        _say(
          'B cleared the name; A check: private '
          '(${watch.elapsedMilliseconds} ms)',
        );

        // SYNC-13-c: A ends B's session; B is told without a request.
        // B's own list shows its session with id 0: A's list has the id.
        final sessions = await a.send({'@type': 'getActiveSessions'});
        final current =
            (sessions['sessions'] as List)
                .cast<TdObject>()
                .where(
                  (s) =>
                      s['is_current'] != true &&
                      s['device_model'] == bConfig.deviceModel,
                )
                .toList()
              ..sort(
                (x, y) => (y['log_in_date'] as int).compareTo(
                  x['log_in_date'] as int,
                ),
              );
        expect(current, isNotEmpty, reason: 'A sees the session of B');
        final ended = backendB.accountSignals
            .firstWhere((s) => s.status == AccountStatus.sessionEnded)
            .timeout(const Duration(seconds: 60));
        watch.reset();
        await a.send({
          '@type': 'terminateSession',
          'session_id': current.first['id'],
        });
        await ended;
        _say(
          'A ended B\'s session; B: sessionEnded '
          '(${watch.elapsedMilliseconds} ms)',
        );
      } finally {
        // The run's channel is deleted afterwards (INVARIANTS.md #22): a
        // failed delete is reported loudly, and the rest is cleaned anyway.
        if (chatId != null) {
          try {
            await a.send({'@type': 'deleteChat', 'chat_id': chatId});
            _say('channel deleted');
          } catch (e) {
            _say('!!! live channel NOT deleted ($e): delete it by hand !!!');
          }
        }
        try {
          _say(
            'channels of this test left on the account: '
            '${await _channelsLeft(a)}',
          );
        } catch (e) {
          _say('channels left: not counted ($e)');
        }
        if (b != null && !b.isClosed) {
          try {
            if (b.authorizationState?['@type'] == 'authorizationStateReady') {
              await b.send({'@type': 'logOut'});
              _say('B logged out');
            }
          } catch (e) {
            _say('!!! B NOT logged out ($e): end the session by hand !!!');
          }
        }
        await backendB?.close();
        await backendA?.close();
        if (b != null && !b.isClosed) await b.close();
        if (!a.isClosed) await a.close();
        await td.dispose();
        try {
          if (Directory(bDir).existsSync()) {
            Directory(bDir).deleteSync(recursive: true);
          }
          _say('B folder deleted');
        } catch (e) {
          _say('!!! B folder NOT deleted ($e) !!!');
        }
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
