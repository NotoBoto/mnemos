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
  var nextFile = 100000;

  /// A `keys.bin` (CRYPTO-4.3): with `pw_unset` unless [unset] is false;
  /// [bytes] replace it (an unreadable copy).
  Uint8List keysBin({bool unset = true}) => KeysFile(
    storageId: Uint8List(16)..[0] = 7,
    currentKeyVersion: 1,
    opsLimit: KeysFormat.minOpsLimit,
    memLimitKiB: KeysFormat.minMemLimitKiB,
    salt: Uint8List(16),
    wrapPw: Uint8List(KeysFormat.wrapSize),
    wrapRk: Uint8List(KeysFormat.wrapSize),
    oldKeys: const [],
    keysMac: Uint8List(KeysFormat.macSize),
    flags: unset ? KeysFormat.flagPwUnset : 0,
  ).encode();

  Map<String, dynamic> keysDoc(
    int chat, {
    bool unset = true,
    bool pinned = false,
    Uint8List? bytes,
  }) {
    final file = nextFile++;
    final b = bytes ?? keysBin(unset: unset);
    tg.files[file] = b;
    return {
      '@type': 'message',
      'id': nextId += 1 << 20,
      'chat_id': chat,
      'date': 1,
      'is_pinned': pinned,
      'content': {
        '@type': 'messageDocument',
        'document': {
          '@type': 'document',
          'file_name': keysFileName,
          'mime_type': 'application/octet-stream',
          'document': {'@type': 'file', 'id': file, 'size': b.length},
        },
        'caption': {
          '@type': 'formattedText',
          'text': '',
          'entities': <Object>[],
        },
      },
    };
  }

  Map<String, dynamic> text(String t, int chat, {bool pinned = true}) => {
    '@type': 'message',
    'id': nextId += 1 << 20,
    'chat_id': chat,
    'date': 1,
    'is_pinned': pinned,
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

  test('finding В6: chat lists not loaded to the end are '
      'StorageSearchIncomplete, never a partial list', () async {
    tg.endlessChats = true;
    await expectLater(
      StorageFinder(client, maxLoadCalls: 300).find(),
      throwsA(isA<StorageSearchIncomplete>()),
    );
  });

  test('finding В6 (review of PR 64): an account with more than 5000 '
      'chats is searched to the end, its storage found among them', () async {
    for (var i = 0; i < 6000; i++) {
      tg.chats[-100000 - i] = FakeChat(
        title: 'chat $i',
        supergroupId: 100000 + i,
        isChannel: i.isEven ? false : true,
        archived: i % 3 == 0,
        status: {'@type': 'chatMemberStatusMember', 'member_until_date': 0},
      );
    }
    tg.chats[-2014] = FakeChat(
      title: 'storage of ours',
      supergroupId: 2014,
      archived: true,
      pinned: [keysDoc(-2014, pinned: true)],
    );
    final found = await StorageFinder(client).find();
    expect(found.map((f) => f.chatId), contains(-2014));
    expect(found.first.chatId, anyOf(tg.chatId, -2014));
  });

  test('finding В6 (review of PR 64): a search cut short by its budget is '
      'not a dead end — «Повторить» goes on where TDLib stopped', () async {
    tg.slowChatLoads = 30;
    tg.chats[-2015] = FakeChat(
      title: 'storage of ours',
      supergroupId: 2015,
      pinned: [keysDoc(-2015, pinned: true)],
    );
    // The first try runs out of calls on the way…
    await expectLater(
      StorageFinder(client, maxLoadCalls: 20).find(),
      throwsA(isA<StorageSearchIncomplete>()),
    );
    // …the retry starts where the first one stopped and reaches the end
    // with the same budget.
    final found = await StorageFinder(client, maxLoadCalls: 20).find();
    expect(found.map((f) => f.chatId), contains(-2015));
  });

  test('«Начать заново» (requirements 4.1): only a storage channel the '
      'account owns, with keys.bin pinned, is deleted', () async {
    tg.chats[-2005] = FakeChat(
      title: 'storage of ours',
      supergroupId: 2005,
      pinned: [text(storageNotice, -2005), keysDoc(-2005, pinned: true)],
    );
    tg.chats[-2006] = FakeChat(
      title: 'storage, admin only',
      supergroupId: 2006,
      pinned: [text(storageNotice, -2006), keysDoc(-2006)],
      status: FakeTelegram.adminWith({'can_post_messages'}),
    );
    tg.chats[-2007] = FakeChat(
      title: 'unfinished',
      supergroupId: 2007,
      pinned: [text(storageNotice, -2007)],
    );
    final found = {
      for (final f in await StorageFinder(client).find()) f.chatId: f,
    };
    expect(
      () => StorageFinder(client).deleteStorage(found[-2007]!),
      throwsArgumentError,
    );
    await expectLater(
      StorageFinder(client).deleteStorage(found[-2006]!),
      throwsStateError,
    );
    // A stale «storage» whose keys.bin is gone is checked again.
    await expectLater(
      StorageFinder(client).deleteStorage(
        FoundChannel(
          chatId: -2007,
          title: '',
          kind: StorageChannelKind.storage,
          isOwner: true,
          check: ChannelCheck.fine,
        ),
      ),
      throwsStateError,
    );
    expect(tg.deletedChats, isEmpty);
    await StorageFinder(client).deleteStorage(found[-2005]!);
    expect(tg.deletedChats, [-2005]);
  });

  test('CRYPTO-4.3-g, requirements 4.1: «Начать заново» re-reads the '
      'pinned keys.bin right before deleteChat — a password set meanwhile, '
      'or a copy it cannot read (a newer format), stops it', () async {
    final chat = FakeChat(
      title: 'storage of ours',
      supergroupId: 2010,
      pinned: [text(storageNotice, -2010), keysDoc(-2010, pinned: true)],
    );
    tg.chats[-2010] = chat;
    final f = (await StorageFinder(
      client,
    ).find()).where((f) => f.chatId == -2010).single;
    // The first device taps «Защитить» meanwhile.
    chat.pinned.insert(0, keysDoc(-2010, unset: false, pinned: true));
    chat.history.insert(0, chat.pinned.first);
    await expectLater(StorageFinder(client).deleteStorage(f), throwsStateError);
    // A newer keys.bin format the app cannot read.
    final newer = Uint8List.fromList(keysBin())..[9] += 1;
    chat.pinned[0] = keysDoc(-2010, pinned: true, bytes: newer);
    chat.history[0] = chat.pinned[0];
    await expectLater(StorageFinder(client).deleteStorage(f), throwsStateError);
    expect(tg.deletedChats, isEmpty);
  });

  test('review of PR 64, В1: «Защитить» on the first device sent its new '
      'keys.bin, not pinned yet — «Начать заново» on the second device, '
      'whose pinned copy still has pw_unset, deletes nothing', () async {
    final chat = FakeChat(
      title: 'storage of ours',
      supergroupId: 2014,
      pinned: [text(storageNotice, -2014), keysDoc(-2014, pinned: true)],
      unpinned: [keysDoc(-2014, unset: false)],
    );
    tg.chats[-2014] = chat;
    final f = (await StorageFinder(
      client,
    ).find()).where((f) => f.chatId == -2014).single;
    expect(f.kind, StorageChannelKind.storage);
    await expectLater(StorageFinder(client).deleteStorage(f), throwsStateError);
    // A copy of the history it cannot read stops it too.
    chat.history[chat.history.length - 1] = keysDoc(
      -2014,
      bytes: Uint8List.fromList(keysBin())..[9] += 1,
    );
    await expectLater(StorageFinder(client).deleteStorage(f), throwsStateError);
    expect(tg.deletedChats, isEmpty);
    // Only copies with pw_unset: deleted.
    chat.history[chat.history.length - 1] = keysDoc(-2014);
    await StorageFinder(client).deleteStorage(f);
    expect(tg.deletedChats, [-2014]);
  });

  test('review of PR 64, minor 2: beforeDelete is called only right before '
      'deleteChat; isChatGone is true only for the chat itself gone, never '
      'for a message not found', () async {
    final chat = FakeChat(
      title: 'storage of ours',
      supergroupId: 2020,
      pinned: [text(storageNotice, -2020), keysDoc(-2020, pinned: true)],
      unpinned: [keysDoc(-2020, unset: false)],
    );
    tg.chats[-2020] = chat;
    final finder = StorageFinder(client);
    final f = (await finder.find()).where((f) => f.chatId == -2020).single;
    var asked = 0;
    // A check stops it: deleteChat never asked.
    await expectLater(
      finder.deleteStorage(f, beforeDelete: () async => asked++),
      throwsStateError,
    );
    expect(asked, 0);
    // The chat is there: a message not found does not make it gone.
    await expectLater(
      main.downloadDocument(-2020 << 20 | 1),
      throwsA(isA<ChannelNotFound>()),
    );
    expect(await finder.isChatGone(-2020), isFalse);
    chat.history.removeLast();
    tg.deletedChatsStayKnown = true;
    await finder.deleteStorage(f, beforeDelete: () async => asked++);
    expect(asked, 1);
    // TDLib keeps the deleted channel, the account «left»: gone.
    expect(await finder.isChatGone(-2020), isTrue);
    // TDLib forgets it: gone too.
    tg.chats.remove(-2020);
    expect(await finder.isChatGone(-2020), isTrue);
  });

  /// A file the user posted (not one of Mnemos).
  Map<String, dynamic> userFile(int chat) {
    final file = nextFile++;
    tg.files[file] = Uint8List(10);
    return {
      '@type': 'message',
      'id': nextId += 1 << 20,
      'chat_id': chat,
      'date': 1,
      'is_pinned': false,
      'content': {
        '@type': 'messageDocument',
        'document': {
          '@type': 'document',
          'file_name': 'holiday.pdf',
          'mime_type': 'application/pdf',
          'document': {'@type': 'file', 'id': file, 'size': 10},
        },
        'caption': {
          '@type': 'formattedText',
          'text': '',
          'entities': <Object>[],
        },
      },
    };
  }

  /// A storage of Mnemos in a channel of the user: the notice and keys.bin
  /// pinned, a journal record, the user's text post and file.
  FakeChat userChannel(int chat, {bool unset = true}) => FakeChat(
    title: 'my channel',
    supergroupId: -chat,
    pinned: [text(storageNotice, chat), keysDoc(chat, pinned: true)],
    unpinned: [
      text('μj1:record', chat, pinned: false),
      text('my own post', chat, pinned: false),
      userFile(chat),
      keysDoc(chat, unset: unset),
    ],
  );

  List<String?> left(FakeChat c) => [
    for (final m in c.history)
      TdlibChannelBackend.entryOf(m).text ??
          TdlibChannelBackend.entryOf(m).fileName,
  ];

  test(
    'owner\'s decision 5б: a channel with messages of the user is kept — '
    'only the messages of Mnemos go, keys.bin and the notice first',
    () async {
      final chat = userChannel(-2030);
      tg.chats[-2030] = chat;
      final record = chat.history[2]['id'] as int;
      final finder = StorageFinder(client);
      final f = (await finder.find()).where((f) => f.chatId == -2030).single;
      var asked = 0;
      expect(
        await finder.deleteStorage(f, beforeDelete: () async => asked++),
        StorageDeletion.messages,
      );
      expect(asked, 1);
      expect(tg.deletedChats, isEmpty);
      expect(left(chat), ['my own post', 'holiday.pdf']);
      expect(chat.pinned, isEmpty);
      // The storage is gone first: the journal record after keys.bin.
      expect(tg.deletedMessages, hasLength(4));
      expect(tg.deletedMessages.last, record);
    },
  );

  test('owner\'s decision 5б: a password copy among the messages of the user '
      'deletes nothing', () async {
    final chat = userChannel(-2031, unset: false);
    tg.chats[-2031] = chat;
    final finder = StorageFinder(client);
    final f = (await finder.find()).where((f) => f.chatId == -2031).single;
    var asked = 0;
    await expectLater(
      finder.deleteStorage(f, beforeDelete: () async => asked++),
      throwsStateError,
    );
    expect(asked, 0);
    expect(tg.deletedMessages, isEmpty);
    expect(tg.deletedChats, isEmpty);
    expect(chat.history, hasLength(6));
  });

  test('owner\'s decision 5б, ПР-14: the answer of a deletion lost midway — '
      'finishStorageDeletion completes it; while a keys.bin copy is there it '
      'deletes nothing', () async {
    final chat = userChannel(-2032);
    tg.chats[-2032] = chat;
    final finder = StorageFinder(client);
    final f = (await finder.find()).where((f) => f.chatId == -2032).single;
    // Not started yet: a keys.bin copy is there.
    expect(await finder.finishStorageDeletion(-2032), isFalse);
    expect(tg.deletedMessages, isEmpty);
    tg.loseDeleteMessagesAnswer = true;
    await expectLater(finder.deleteStorage(f), throwsA(isA<NetworkError>()));
    // keys.bin and the notice went; the journal record is left.
    expect(left(chat), ['μj1:record', 'my own post', 'holiday.pdf']);
    expect(await finder.finishStorageDeletion(-2032), isTrue);
    expect(left(chat), ['my own post', 'holiday.pdf']);
    expect(await finder.finishStorageDeletion(-2032), isTrue);
    expect(tg.deletedChats, isEmpty);
  });

  test(
    'owner\'s decision 5б: keepChannel keeps even a channel of Mnemos '
    'only (the screen promised it); without it such a channel goes whole',
    () async {
      tg.chats[-2033] = FakeChat(
        title: 'storage of ours',
        supergroupId: 2033,
        pinned: [text(storageNotice, -2033), keysDoc(-2033, pinned: true)],
        unpinned: [text('μj1:record', -2033, pinned: false)],
      );
      tg.chats[-2034] = FakeChat(
        title: 'storage of ours too',
        supergroupId: 2034,
        pinned: [text(storageNotice, -2034), keysDoc(-2034, pinned: true)],
        unpinned: [text('μj1:record', -2034, pinned: false)],
      );
      final finder = StorageFinder(client);
      final found = {for (final f in await finder.find()) f.chatId: f};
      expect(
        await finder.deleteStorage(found[-2033]!, keepChannel: true),
        StorageDeletion.messages,
      );
      expect(tg.chats[-2033]!.history, isEmpty);
      expect(
        await finder.deleteStorage(found[-2034]!),
        StorageDeletion.channel,
      );
      expect(tg.deletedChats, [-2034]);
    },
  );

  test('CRYPTO_SPEC.md 10: keys.bin sent but not pinned (a crash between '
      'the two) with pw_unset is deleted like a pinned one — the silent '
      'recreation and «Начать заново» do not loop', () async {
    tg.chats[-2011] = FakeChat(
      title: 'storage, keys unpinned',
      supergroupId: 2011,
      pinned: [text(storageNotice, -2011)],
      unpinned: [keysDoc(-2011)],
    );
    tg.chats[-2012] = FakeChat(
      title: 'storage with a password, keys unpinned',
      supergroupId: 2012,
      pinned: [text(storageNotice, -2012)],
      unpinned: [keysDoc(-2012, unset: false)],
    );
    final found = {
      for (final f in await StorageFinder(client).find()) f.chatId: f,
    };
    expect(found[-2011]!.kind, StorageChannelKind.storage);
    await expectLater(
      StorageFinder(client).deleteStorage(found[-2012]!),
      throwsStateError,
    );
    await StorageFinder(client).deleteStorage(found[-2011]!);
    expect(tg.deletedChats, [-2011]);
  });

  test(
    'finding В6 (review of PR 64): TDLib loading fewer chats per call '
    'than asked still reaches the end — counted by chats, not calls',
    () async {
      tg.slowChatLoads = 120; // more calls than chats / 100
      tg.chats[-2013] = FakeChat(
        title: 'storage of ours',
        supergroupId: 2013,
        pinned: [keysDoc(-2013, pinned: true)],
      );
      final found = await StorageFinder(client).find();
      expect(found.map((f) => f.chatId), contains(-2013));
    },
  );

  test(
    'review of PR 2: keys.bin sent but not pinned (a crash, or '
    'unpinned by hand) still counts as a storage and is never deleted',
    () async {
      tg.chats[-2001] = FakeChat(
        title: 'storage, keys unpinned',
        supergroupId: 2001,
        pinned: [text(storageNotice, -2001)],
        unpinned: [keysDoc(-2001)],
      );
      final found = (await StorageFinder(
        client,
      ).find()).where((f) => f.chatId == -2001).single;
      expect(found.kind, StorageChannelKind.storage);
      expect(
        () => StorageFinder(client).deleteUnfinished(found),
        throwsArgumentError,
      );
      // Even a stale «unfinished» from an earlier search is checked again.
      final stale = FoundChannel(
        chatId: -2001,
        title: '',
        kind: StorageChannelKind.unfinished,
        isOwner: true,
        check: ChannelCheck.fine,
      );
      await expectLater(
        StorageFinder(client).deleteUnfinished(stale),
        throwsStateError,
      );
      tg.chats[-2002] = FakeChat(
        title: 'notice and a post of the user',
        supergroupId: 2002,
        pinned: [text(storageNotice, -2002)],
        unpinned: [text('my notes', -2002, pinned: false)],
      );
      await expectLater(
        StorageFinder(client).deleteUnfinished(
          FoundChannel(
            chatId: -2002,
            title: '',
            kind: StorageChannelKind.unfinished,
            isOwner: true,
            check: ChannelCheck.fine,
          ),
        ),
        throwsStateError,
      );
      expect(tg.deletedChats, isEmpty);
    },
  );

  test('SYNC-13-a, SYNC-13-d (stage 3 review, В4): a channel of the user '
      'fits a new storage only when private and holding Telegram service '
      'messages alone; its settings are read now (SYNC-13-b)', () async {
    Map<String, dynamic> msg(String type, int chat) => {
      '@type': 'message',
      'id': nextId += 1 << 20,
      'chat_id': chat,
      'date': 1,
      'is_pinned': false,
      'content': {'@type': type},
    };
    tg.chats[-2201] = FakeChat(
      title: 'empty, service only',
      supergroupId: 2201,
      unpinned: [
        msg('messageSupergroupChatCreate', -2201),
        msg('messageChatChangeTitle', -2201),
      ],
    );
    tg.chats[-2202] = FakeChat(
      title: 'a photo of the user',
      supergroupId: 2202,
      unpinned: [
        msg('messageSupergroupChatCreate', -2202),
        msg('messagePhoto', -2202),
      ],
    );
    tg.chats[-2203] = FakeChat(
      title: 'a post of the user',
      supergroupId: 2203,
      unpinned: [text('my notes', -2203, pinned: false)],
    );
    tg.chats[-2204] = FakeChat(
      title: 'public, empty',
      supergroupId: 2204,
      publicName: 'somename',
    );
    tg.chats[-2205] = FakeChat(
      title: 'empty, auto-delete on',
      supergroupId: 2205,
      autoDelete: 86400,
    );
    Map<String, dynamic> names({
      List<String> active = const [],
      List<String> disabled = const [],
      String editable = '',
      List<String> collectible = const [],
    }) => {
      'active_usernames': active,
      'disabled_usernames': disabled,
      'editable_username': editable,
      'collectible_usernames': collectible,
    };
    // SYNC-13-d: only an active name makes it public; a collectible one
    // (Fragment) is listed among the active ones while active.
    tg.chats[-2206] = FakeChat(
      title: 'a disabled name only',
      supergroupId: 2206,
      usernames: names(disabled: ['oldname']),
    );
    tg.chats[-2207] = FakeChat(
      title: 'a collectible name, active',
      supergroupId: 2207,
      usernames: names(active: ['rare'], collectible: ['rare']),
    );
    tg.chats[-2208] = FakeChat(
      title: 'no names at all',
      supergroupId: 2208,
      usernames: names(),
    );
    final f = StorageFinder(client);
    final empty = (await f.checkForNewStorage(-2201))!;
    expect((empty.isEmpty, empty.isPublic, empty.fits), (true, false, true));
    final photo = (await f.checkForNewStorage(-2202))!;
    expect((photo.isEmpty, photo.fits), (false, false));
    final post = (await f.checkForNewStorage(-2203))!;
    expect((post.isEmpty, post.fits), (false, false));
    final public = (await f.checkForNewStorage(-2204))!;
    expect((public.isPublic, public.fits), (true, false));
    final disabled = (await f.checkForNewStorage(-2206))!;
    expect((disabled.isPublic, disabled.fits), (false, true));
    final collectible = (await f.checkForNewStorage(-2207))!;
    expect((collectible.isPublic, collectible.fits), (true, false));
    final none = (await f.checkForNewStorage(-2208))!;
    expect((none.isPublic, none.fits), (false, true));
    final unfit = (await f.checkForNewStorage(-2205))!;
    expect(
      (unfit.isEmpty, unfit.check.holdsWrites, unfit.fits),
      (true, true, false),
    );
    expect(await f.checkForNewStorage(-9999), isNull);
    // The excerpt holds only what Mnemos reads; these contents are built
    // bare here, only their type matters.
    tg.schemaErrors.removeWhere((e) => e.contains('unknown constructor'));
  });

  test(
    'SYNC-13-d (review A of PR 125, B2): a public name given in another '
    'app after the list was shown is seen by the check before creation — '
    'the server is asked first; a look not answered or refused fails the '
    'check, an account removed from the channel is told as «not usable»',
    () async {
      Map<String, dynamic> names(List<String> active) => {
        'active_usernames': active,
        'disabled_usernames': <String>[],
        'editable_username': active.isEmpty ? '' : active.first,
        'collectible_usernames': <String>[],
      };
      final chat = tg.chats[-2301] = FakeChat(
        title: 'empty',
        supergroupId: 2301,
      );
      final f = StorageFinder(client);
      // The list is shown: private and empty; its history is in memory now.
      expect((await f.checkForNewStorage(-2301))!.fits, isTrue);
      // Telegram tells nothing of the change and TDLib remembers no name.
      chat.usernamesOnServer = (names(['open']),);
      expect(chat.usernames, isNull);
      final now = (await f.checkForNewStorage(-2301))!;
      expect((now.isPublic, now.fits), (true, false));
      final looks = tg.requests.where(
        (r) => r['@type'] == 'searchChatMessages' && r['filter'] == null,
      );
      expect(looks, hasLength(2));
      expect(looks.last, containsPair('chat_id', -2301));
      expect(looks.last, containsPair('limit', 1));
      // Private again elsewhere: fits again.
      chat.usernamesOnServer = (null,);
      expect((await f.checkForNewStorage(-2301))!.fits, isTrue);

      // Not answered: the names in memory may be out of date.
      chat.usernamesOnServer = (names(['open']),);
      tg.faults['searchChatMessages'] = [
        {'code': 500, 'message': 'Internal'},
        {'code': 429, 'message': 'Too Many Requests: retry after 5'},
        {'code': 400, 'message': 'SOMETHING_NEW'},
      ];
      await expectLater(
        f.checkForNewStorage(-2301),
        throwsA(isA<NetworkError>()),
      );
      await expectLater(f.checkForNewStorage(-2301), throwsA(isA<FloodWait>()));
      // Refused, yet still an owner by what TDLib remembers: no answer.
      await expectLater(
        f.checkForNewStorage(-2301),
        throwsA(isA<ChannelError>()),
      );
      expect(chat.usernames, isNull, reason: 'no look has been answered');
      // Removed from the channel: the look is refused, and that is the
      // answer.
      chat.status = {'@type': 'chatMemberStatusBanned', 'banned_until_date': 0};
      expect(await f.checkForNewStorage(-2301), isNull);
    },
  );

  test('stage 3 review, Б2, INVARIANTS #38: «Удалить» refuses a channel '
      'with the notice and a photo, video, voice note or poll of the user '
      '(no text, file name or caption), while Telegram service messages '
      'alone do not stop it', () async {
    Map<String, dynamic> media(String type, int chat) => {
      '@type': 'message',
      'id': nextId += 1 << 20,
      'chat_id': chat,
      'date': 1,
      'is_pinned': false,
      'content': {'@type': type},
    };
    FoundChannel unfinished(int id) => FoundChannel(
      chatId: id,
      title: '',
      kind: StorageChannelKind.unfinished,
      isOwner: true,
      check: ChannelCheck.fine,
    );
    var id = -2100;
    for (final type in [
      'messagePhoto',
      'messageVideo',
      'messageVoiceNote',
      'messagePoll',
      'messageAnimation',
      'messageUnsupported',
    ]) {
      id--;
      tg.chats[id] = FakeChat(
        title: 'notice and a $type of the user',
        supergroupId: -id,
        pinned: [text(storageNotice, id)],
        unpinned: [media(type, id)],
      );
      await expectLater(
        StorageFinder(client).deleteUnfinished(unfinished(id)),
        throwsStateError,
        reason: type,
      );
    }
    expect(tg.deletedChats, isEmpty);
    tg.chats[-2199] = FakeChat(
      title: 'notice and service messages only',
      supergroupId: 2199,
      pinned: [text(storageNotice, -2199)],
      unpinned: [
        media('messageSupergroupChatCreate', -2199),
        media('messageChatChangeTitle', -2199),
        media('messagePinMessage', -2199),
      ],
    );
    await StorageFinder(client).deleteUnfinished(unfinished(-2199));
    expect(tg.deletedChats, [-2199]);
    // The schema excerpt holds only what Mnemos reads; these contents are
    // built bare here, only their type matters.
    tg.schemaErrors.removeWhere((e) => e.contains('unknown constructor'));
  });

  group('account security', () {
    test('TTL and 2FA are read', () async {
      tg.hasPassword = false;
      final s = await AccountSecurity.read(client);
      expect(s.ttlDays, 180);
      expect(s.shortTtl, isTrue);
      // 365 is not the longest: 730 is still offered; under 12 months is
      // «short» (the warning of «Здоровье хранилища»).
      AccountSecurity a(int d) =>
          AccountSecurity(ttlDays: d, hasPassword: true);
      expect((a(180).canLengthen, a(180).shortTtl), (true, true));
      expect((a(365).canLengthen, a(365).shortTtl), (true, false));
      expect((a(730).canLengthen, a(730).shortTtl), (false, false));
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
      // 548 days and 730 refused: never shortened to 365 (review).
      tg
        ..accountTtl = 548
        ..maxTtl = 600;
      expect(await AccountSecurity.lengthenTtl(client, current: 548), 548);
      expect(tg.accountTtl, 548);
      tg.maxTtl = 100;
      await expectLater(
        AccountSecurity.lengthenTtl(client),
        throwsA(isA<ChannelException>()),
      );
    });
  });
}
