// Live check of SYNC-13-b with two accounts (docs/LIVE_TESTS.md): what a
// check of the channel says after the account lost its rights, was removed
// from the channel, or the channel was deleted — all done in another
// account, so nothing here is a request of the checking account itself.
//
// The second account (MNEMOS_LIVE_SECOND_ACCOUNT) creates two channels and
// makes the main account (MNEMOS_LIVE_ACCOUNT) an administrator with the
// rights a storage needs (let in by an invite link the first time). Then it demotes the main
// account, removes it, and deletes the other channel. After each step the
// main account's `checkChannel` must answer with the rights problem, not
// fail: the look at the server (`searchChatMessages`) is refused there,
// and the answer of the server to it is printed.
//
// Test servers only: skipped when MNEMOS_LIVE_PRODUCTION is set. Both
// accounts must be logged in before; neither is logged out. The second
// account deletes both channels, whatever happens. Prints no ids and no
// names (INVARIANTS.md #24, #25).
@TestOn('vm')
@Tags(['live'])
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';

const _title = 'Mnemos live rights';

void _say(String what) {
  // ignore: avoid_print
  print('live rights: $what');
}

/// How many chats of the main list are channels of this test.
Future<int> _channelsLeft(TdClient c) async {
  final chats = await c.send({
    '@type': 'getChats',
    'chat_list': {'@type': 'chatListMain'},
    'limit': 500,
  });
  var left = 0;
  for (final id in (chats['chat_ids'] as List).cast<int>()) {
    final chat = await c.send({'@type': 'getChat', 'chat_id': id});
    if (chat['title'] == _title) left++;
  }
  return left;
}

/// The answer of TDLib to the look of a check, as text without ids.
Future<String> _look(TdClient c, int chatId) async {
  try {
    await c.send({
      '@type': 'searchChatMessages',
      'chat_id': chatId,
      'query': '',
      'from_message_id': 0,
      'offset': 0,
      'limit': 1,
    });
    return 'answered';
  } on TdError catch (e) {
    return 'refused: ${e.code} ${e.message} '
        '(${channelErrorOf(e).runtimeType})';
  }
}

void main() {
  final env = Platform.environment;
  final skip =
      [
        'MNEMOS_LIVE_ACCOUNT',
        'MNEMOS_LIVE_SECOND_ACCOUNT',
        'MNEMOS_SECRETS',
        tdjsonPathVariable,
      ].any((k) => (env[k] ?? '').isEmpty)
      ? 'live second account is not configured'
      : (env[liveProductionVariable] ?? '').isNotEmpty
      ? 'test servers only'
      : false;

  test(
    'SYNC-13-b: rights taken away, the account removed, the channel deleted '
    'in another account: a check answers with the rights problem',
    () async {
      final mainConfig = devSessionConfig(env['MNEMOS_LIVE_ACCOUNT']!);
      final secondConfig = devSessionConfig(env['MNEMOS_LIVE_SECOND_ACCOUNT']!);
      expect(mainConfig.account.testDc, isTrue, reason: 'test servers only');
      expect(secondConfig.account.testDc, isTrue, reason: 'test servers only');
      final sep = Platform.pathSeparator;
      final td = TdJson.open();
      final main = await td.createClient();
      final second = await td.createClient();
      final made = <int>[];
      final backends = <TdlibChannelBackend>[];
      try {
        final mainId = await authorize(main, mainConfig);
        final secondId = await authorize(second, secondConfig);
        expect(secondId, isNot(mainId), reason: 'two accounts');
        final member = {'@type': 'messageSenderUser', 'user_id': mainId};

        Future<void> setStatus(int chatId, TdObject status) => second.send({
          '@type': 'setChatMemberStatus',
          'chat_id': chatId,
          'member_id': member,
          'status': status,
        });

        /// A channel of the second account with the main account as an
        /// administrator of a storage, open in the main account.
        Future<TdlibChannelBackend> channel() async {
          final chatId = await createStorageChannel(second, _title);
          made.add(chatId);
          final admin = {
            '@type': 'chatMemberStatusAdministrator',
            'can_be_edited': true,
            'rights': {
              '@type': 'chatAdministratorRights',
              'can_manage_chat': true,
              'can_post_messages': true,
              'can_edit_messages': true,
              'can_delete_messages': true,
            },
          };
          try {
            // Known to the second account from a run before: promoted
            // straight away, which also adds it to the channel.
            await setStatus(chatId, admin);
          } on TdError {
            // Not known yet: let in by an invite link once, then promoted.
            final link = await second.send({
              '@type': 'createChatInviteLink',
              'chat_id': chatId,
              'name': '',
              'expiration_date': 0,
              'member_limit': 1,
              'creates_join_request': false,
            });
            // A link made a moment ago may be unknown to the other
            // account's data centre for some seconds (INVITE_HASH_EXPIRED),
            // and joins are limited (FLOOD_WAIT, INVARIANTS.md #23).
            for (var i = 0; ; i++) {
              try {
                await main.send({
                  '@type': 'joinChatByInviteLink',
                  'invite_link': link['invite_link'],
                });
                break;
              } on TdError catch (e) {
                final wait = floodWaitSeconds(e.code, e.message);
                if (wait != null && wait <= 120) {
                  await Future<void>.delayed(Duration(seconds: wait + 1));
                } else if (i < 9 && e.message.contains('INVITE_HASH_EXPIRED')) {
                  await Future<void>.delayed(const Duration(seconds: 3));
                } else {
                  rethrow;
                }
              }
            }
            // The second account learns of the user from the member list.
            final chat = await second.send({
              '@type': 'getChat',
              'chat_id': chatId,
            });
            await second.send({
              '@type': 'getSupergroupMembers',
              'supergroup_id': (chat['type'] as Map)['supergroup_id'],
              'filter': {'@type': 'supergroupMembersFilterRecent'},
              'offset': 0,
              'limit': 10,
            });
            await setStatus(chatId, admin);
          }
          final b = await TdlibChannelBackend.open(
            main,
            chatId: chatId,
            tempDir: Directory('${mainConfig.dataDir}${sep}upload-tmp'),
            ownsClient: false,
          );
          backends.add(b);
          return b;
        }

        /// Whether TDLib told of the change by itself (a re-check of the
        /// backend) within ten seconds of [change].
        Future<bool> told(
          TdlibChannelBackend b,
          Future<void> Function() change,
        ) async {
          final first = b.channelChecks.first.then((_) => true);
          await change();
          return first.timeout(
            const Duration(seconds: 10),
            onTimeout: () => false,
          );
        }

        // Every step is gone through and printed before the test fails.
        final wrong = <String>[];
        Future<String> checked(TdlibChannelBackend b, String step) async {
          try {
            final c = await b.checkChannel();
            if (!c.problems.contains(ChannelProblem.cannotPost)) {
              wrong.add('$step: no rights problem');
            }
            return c.problems.map((p) => p.name).join(', ');
          } on ChannelException catch (e) {
            wrong.add('$step: the check failed (${e.runtimeType})');
            return 'failed (${e.runtimeType})';
          }
        }

        final first = await channel();
        expect(
          (await first.checkChannel()).problems,
          isEmpty,
          reason: 'an administrator with rights',
        );
        _say('channel 1: the main account is an administrator; check: fit');

        var byItself = await told(
          first,
          () => setStatus(first.chatId, {'@type': 'chatMemberStatusMember'}),
        );
        var look = await _look(main, first.chatId);
        var check = await checked(first, 'rights taken away');
        _say(
          'rights taken away; told by itself: $byItself; look: $look; '
          'check: $check',
        );

        byItself = await told(
          first,
          () => setStatus(first.chatId, {
            '@type': 'chatMemberStatusBanned',
            'banned_until_date': 0,
          }),
        );
        look = await _look(main, first.chatId);
        check = await checked(first, 'removed');
        _say(
          'removed from the channel; told by itself: $byItself; look: $look; '
          'check: $check',
        );

        final other = await channel();
        expect((await other.checkChannel()).problems, isEmpty);
        byItself = await told(
          other,
          () => second.send({'@type': 'deleteChat', 'chat_id': other.chatId}),
        );
        made.remove(other.chatId);
        look = await _look(main, other.chatId);
        check = await checked(other, 'deleted');
        _say(
          'channel 2 deleted by its owner; told by itself: $byItself; '
          'look: $look; check: $check',
        );
        expect(wrong, isEmpty);
      } finally {
        // The run's channels are deleted afterwards (INVARIANTS.md #22): a
        // failed delete is reported loudly, and the rest is cleaned anyway.
        for (final chatId in made) {
          try {
            await second.send({'@type': 'deleteChat', 'chat_id': chatId});
            _say('channel deleted');
          } catch (e) {
            _say('!!! live channel NOT deleted ($e): delete it by hand !!!');
          }
        }
        for (final (name, c) in [('second', second), ('main', main)]) {
          try {
            _say(
              'channels of this test left on the $name account: '
              '${await _channelsLeft(c)}',
            );
          } catch (e) {
            _say('channels left on the $name account: not counted ($e)');
          }
        }
        for (final b in backends) {
          await b.close();
        }
        // Neither account is logged out: both sessions are kept.
        if (!second.isClosed) await second.close();
        if (!main.isClosed) await main.close();
        await td.dispose();
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
