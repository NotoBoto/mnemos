import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';

import '../backend/fake_telegram.dart';

void main() {
  late FakeTelegram tg;
  late TdJson td;
  late TdClient client;
  late Directory temp;
  late TdlibChannelBackend main;

  setUp(() async {
    tg = FakeTelegram();
    td = TdJson.custom(tg, () async => tg);
    client = await td.createClient();
    temp = await Directory.systemTemp.createTemp('mnemos-finder-test');
    main = await TdlibChannelBackend.open(
      client,
      chatId: tg.chatId,
      tempDir: Directory('${temp.path}${Platform.pathSeparator}upload-tmp'),
      ownsClient: false,
    );
  });

  tearDown(() async {
    await main.close();
    await client.close();
    await td.dispose();
    expect(tg.schemaErrors, isEmpty);
    await temp.delete(recursive: true);
  });

  var nextId = 1 << 20;
  Map<String, dynamic> text(String t, int chat) => {
    '@type': 'message',
    'id': nextId += 1 << 20,
    'chat_id': chat,
    'date': 1,
    'is_pinned': true,
    'content': {
      '@type': 'messageText',
      'text': {'@type': 'formattedText', 'text': t, 'entities': <Object>[]},
    },
  };

  test('storages first, then unfinished channels, then the rest; groups, '
      'channels of others and plain members are left out', () async {
    // The main chat: a whole storage (notice and keys.bin pinned), its
    // keys.bin behind more pinned messages than one page.
    final n = await main.sendText(storageNotice);
    await main.setPinned(n.id, pinned: true);
    final k = await main.sendDocumentMessage(keysFileName, Uint8List(300));
    await main.setPinned(k.id, pinned: true);
    for (var i = 0; i < 3; i++) {
      final s = await main.sendText('μj1:snapshot$i');
      await main.setPinned(s.id, pinned: true);
    }
    tg.chats[-2001] = FakeChat(
      title: 'unfinished',
      supergroupId: 2001,
      pinned: [text(storageNotice, -2001)],
    );
    tg.chats[-2002] = FakeChat(
      title: 'archived plain',
      supergroupId: 2002,
      archived: true,
      autoDelete: 86400,
      status: FakeTelegram.adminWith({'can_post_messages'}),
    );
    tg.chats[-2003] = FakeChat(
      title: 'a group',
      supergroupId: 2003,
      isChannel: false,
    );
    tg.chats[-2004] = FakeChat(
      title: 'read only',
      supergroupId: 2004,
      status: {'@type': 'chatMemberStatusMember', 'member_until_date': 0},
    );
    final found = await StorageFinder(client).find();
    expect(found.map((f) => f.chatId), [tg.chatId, -2001, -2002]);
    expect(found.map((f) => f.kind), [
      StorageChannelKind.storage,
      StorageChannelKind.unfinished,
      StorageChannelKind.other,
    ]);
    final plain = found.last;
    expect(plain.title, 'archived plain');
    expect(plain.isOwner, isFalse);
    expect(plain.check.problems, contains(ChannelProblem.autoDelete));
    expect(plain.check.problems, contains(ChannelProblem.cannotDelete));
  });

  test('INVARIANTS #38: only an unfinished channel the account owns can '
      'be deleted', () async {
    tg.chats[-2001] = FakeChat(
      title: 'unfinished',
      supergroupId: 2001,
      pinned: [text(storageNotice, -2001)],
    );
    tg.chats[-2002] = FakeChat(
      title: 'not ours',
      supergroupId: 2002,
      pinned: [text(storageNotice, -2002)],
      status: FakeTelegram.adminWith({'can_post_messages'}),
    );
    tg.chats[-2003] = FakeChat(title: 'plain', supergroupId: 2003);
    final found = {
      for (final f in await StorageFinder(client).find()) f.chatId: f,
    };
    expect(
      () => StorageFinder(client).deleteUnfinished(found[-2002]!),
      throwsArgumentError,
    );
    expect(
      () => StorageFinder(client).deleteUnfinished(found[-2003]!),
      throwsArgumentError,
    );
    expect(
      () => StorageFinder(client).deleteUnfinished(found[tg.chatId]!),
      throwsArgumentError,
    );
    await StorageFinder(client).deleteUnfinished(found[-2001]!);
    expect(tg.deletedChats, [-2001]);
  });

  group('account security', () {
    test('TTL and 2FA are read', () async {
      tg.hasPassword = false;
      final s = await AccountSecurity.read(client);
      expect(s.ttlDays, 180);
      expect(s.shortTtl, isTrue);
      expect(s.hasPassword, isFalse);
    });

    test('the longest TTL: 730 days, else 365', () async {
      expect(await AccountSecurity.lengthenTtl(client), 730);
      expect(tg.accountTtl, 730);
      tg
        ..accountTtl = 180
        ..maxTtl = 365;
      expect(await AccountSecurity.lengthenTtl(client), 365);
      expect(tg.accountTtl, 365);
      tg.maxTtl = 100;
      await expectLater(
        AccountSecurity.lengthenTtl(client),
        throwsA(isA<ChannelException>()),
      );
    });
  });
}
