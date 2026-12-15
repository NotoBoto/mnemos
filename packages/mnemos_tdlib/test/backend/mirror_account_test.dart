// The second account of a mirror (INDEX_SYNC_SPEC.md 12.4, SYNC-12.4-a,
// SYNC-12.6-c) on the fake Telegram: the setup order, posting rights only,
// logOut always, no mirror without a cloud password, the removal of the
// old main account before a switch.
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';

import 'fake_telegram.dart';

void main() {
  late FakeTelegram tg;
  late TdJson td;
  late TdClient client;
  late MirrorAccount second;
  const mainUser = 777;

  setUp(() async {
    tg = FakeTelegram();
    td = TdJson.custom(tg, () async => tg);
    client = await td.createClient();
    second = MirrorAccount(client);
  });

  tearDown(() async {
    if (!client.isClosed) await client.close();
    await td.dispose();
    // Every request, answer and update, closing included, had the shape
    // of TDLib 1.8.71 (td_schema.dart).
    expect(tg.schemaErrors, isEmpty);
  });

  List<String> steps() => [
    for (final r in tg.requests)
      if (r['@type'] != 'getOption') r['@type'] as String,
  ];

  test('setup (SYNC-12.4-a): cloud password, channel, post-only admin, '
      'checked, logOut', () async {
    final target = await second.setUp(mainUserId: mainUser);
    final chat = mirrorTargetChat(target);
    expect(chat, tg.createdChats.single);
    expect(steps(), [
      'getPasswordState',
      'createNewSupergroupChat',
      'setChatMemberStatus',
      'getChatMember',
      'logOut',
    ]);
    final status = tg.members[chat]![mainUser]!;
    expect(status['@type'], 'chatMemberStatusAdministrator');
    final rights = status['rights'] as Map;
    expect(rights.entries.where((e) => e.value == true).map((e) => e.key), [
      'can_post_messages',
    ]);
    expect(tg.loggedOut, isTrue, reason: 'no session of the second account');
    expect(cborDecode(target), {'chat': chat});
  });

  test(
    'no cloud password: no channel, still logged out (INVARIANTS #36)',
    () async {
      tg.hasPassword = false;
      await expectLater(
        second.setUp(mainUserId: mainUser),
        throwsA(isA<MirrorNeedsCloudPassword>()),
      );
      expect(tg.createdChats, isEmpty);
      expect(tg.loggedOut, isTrue);
    },
  );

  test('rights other than asked are refused; logged out anyway', () async {
    tg.grantedRights = {};
    await expectLater(
      second.setUp(mainUserId: mainUser),
      throwsA(isA<MirrorRightsMismatch>()),
    );
    expect(tg.loggedOut, isTrue);
  });

  test('a right on top of posting is refused, also one postOnlyRights '
      'does not name (SYNC-12.4-a)', () async {
    for (final extra in ['can_manage_tags', 'can_send_future_thing']) {
      tg.extraRights
        ..clear()
        ..[extra] = true;
      tg.loggedOut = false;
      await expectLater(
        second.setUp(mainUserId: mainUser),
        throwsA(isA<MirrorRightsMismatch>()),
      );
      expect(tg.loggedOut, isTrue);
    }
    // The made-up right is not in 1.8.71 on purpose (a newer TDLib).
    tg.schemaErrors.removeWhere((e) => e.contains('can_send_future_thing'));
  });

  test('before a switch the old main account is removed and that is '
      'checked (SYNC-12.6-c)', () async {
    final chat = mirrorTargetChat(await second.setUp(mainUserId: mainUser))!;
    expect(await second.isNotAdmin(chat, mainUser), isFalse);
    expect(
      await second.removeOldMain(chatId: chat, oldUserId: mainUser),
      isTrue,
    );
    expect(tg.members[chat]![mainUser]!['@type'], 'chatMemberStatusBanned');
  });

  test('a target that is not {chat: id} is ignored', () {
    expect(mirrorTargetChat(null), isNull);
    expect(mirrorTargetChat(cborEncode({'chat': 'x'})), isNull);
    expect(mirrorTargetChat(cborEncode({'chat': 1, 'x': 2})), isNull);
    expect(mirrorTargetChat(Uint8List.fromList([0xff])), isNull);
  });
}
