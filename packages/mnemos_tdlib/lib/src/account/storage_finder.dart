/// The first run's search for storages and the account's security check
/// (docs/ARCHITECTURE.md, section 10, «Первый запуск»).
library;

import 'dart:io';

import 'package:mnemos_core/mnemos_core.dart';

import '../backend/td_errors.dart';
import '../backend/tdlib_channel_backend.dart';
import '../client.dart';

/// A channel of the account where it may write: its title (shown on the
/// screen only, never logged), what it is and whether the account owns it.
final class FoundChannel {
  const FoundChannel({
    required this.chatId,
    required this.title,
    required this.kind,
    required this.isOwner,
    required this.check,
  });
  final int chatId;
  final String title;
  final StorageChannelKind kind;
  final bool isOwner;

  /// SYNC-13-b as of the search.
  final ChannelCheck check;
}

/// What [StorageFinder.checkForNewStorage] found (SYNC-13-a, SYNC-13-b).
final class NewStorageCheck {
  const NewStorageCheck({
    required this.check,
    required this.isPublic,
    required this.isEmpty,
  });

  /// SYNC-13-b now.
  final ChannelCheck check;

  /// An active public name: never a new storage (SYNC-13-d).
  final bool isPublic;

  /// Only Telegram service messages (SYNC-13-a); not read for a public one.
  final bool isEmpty;

  /// May hold a new storage: private, empty and fit for writes.
  bool get fits => !isPublic && isEmpty && !check.holdsWrites;
}

/// The chat lists were not loaded to the end: the search cannot say that
/// the account has no storage, so nothing is created (requirements 8.4,
/// finding В6 of the stage 3 review). Not a dead end: TDLib keeps what it
/// loaded, so «Повторить» goes on from there (finding В6 of the PR 64
/// review).
final class StorageSearchIncomplete implements Exception {
  const StorageSearchIncomplete();
  @override
  String toString() => 'StorageSearchIncomplete';
}

/// What [StorageFinder.deleteStorage] deleted.
enum StorageDeletion {
  /// The whole channel (`deleteChat`).
  channel,

  /// Only the messages of Mnemos: the channel holds messages of the user
  /// and stays (owner's decision 5б of 18.12.2026).
  messages,
}

/// Finds the channels of the account (main list and archive) where it is
/// the owner or an administrator, and what each of them holds.
final class StorageFinder {
  StorageFinder(
    this.client, {
    this.maxLoadCalls = 1000,
    this.maxLoadTime = const Duration(minutes: 3),
  });

  final TdClient client;

  /// `loadChats` calls per list and search at most: TDLib may load fewer
  /// chats than asked (even none) per call, so the calls are not the
  /// measure; this and [maxLoadTime] only keep a list that never ends
  /// from running forever. There is no limit on the number of chats
  /// (finding В6 of the PR 64 review: an account with many chats could
  /// never get a storage); a search cut short by these is resumed by the
  /// next one, since TDLib keeps the chats it loaded.
  final int maxLoadCalls;
  final Duration maxLoadTime;

  /// `getChat` and `getSupergroup` asked at once while sorting the chats
  /// (all local to TDLib after `loadChats`).
  static const _batch = 64;

  Future<TdObject> _call(TdObject r) async {
    try {
      return await client.send(r);
    } on TdError catch (e) {
      throw channelErrorOf(e);
    }
  }

  /// The chat ids of [list] (`chatListMain` or `chatListArchive`): chats
  /// are loaded until TDLib says there are no more (404), then all of them
  /// are read. [maxLoadCalls] calls or [maxLoadTime] spent first:
  /// [StorageSearchIncomplete].
  Future<List<int>> _chatIds(String list) async {
    final l = {'@type': list};
    final time = Stopwatch()..start();
    for (var calls = 0; ; calls++) {
      if (calls >= maxLoadCalls || time.elapsed > maxLoadTime) {
        throw const StorageSearchIncomplete();
      }
      try {
        await client.send({'@type': 'loadChats', 'chat_list': l, 'limit': 100});
      } on TdError catch (e) {
        if (e.code == 404) break; // all chats are known
        throw channelErrorOf(e);
      }
    }
    final chats = await _call({
      '@type': 'getChats',
      'chat_list': l,
      'limit': _allChats,
    });
    return (chats['chat_ids'] as List).cast<int>();
  }

  /// `getChats` limit far over any real account (Telegram caps the
  /// channels and groups of an account at a few thousand; private chats
  /// are not capped, but not in the millions); not int32 max, so that
  /// nothing is sized by it.
  static const _allChats = 1 << 20;

  /// [id] if it is a channel the account owns or administers: its chat and
  /// supergroup.
  Future<(TdObject, TdObject)?> _channel(int id) async {
    final chat = await _call({'@type': 'getChat', 'chat_id': id});
    final type = chat['type'] as TdObject?;
    if (type?['@type'] != 'chatTypeSupergroup' || type?['is_channel'] != true) {
      return null;
    }
    final sg = await _call({
      '@type': 'getSupergroup',
      'supergroup_id': type!['supergroup_id'],
    });
    final status = (sg['status'] as TdObject?)?['@type'];
    if (status != 'chatMemberStatusCreator' &&
        status != 'chatMemberStatusAdministrator') {
      return null;
    }
    return (chat, sg);
  }

  /// Every channel the account owns or administers, storages first.
  /// Throws [StorageSearchIncomplete] or a channel error: never a partial
  /// list.
  Future<List<FoundChannel>> find() async {
    final ids = <int>{
      ...await _chatIds('chatListMain'),
      ...await _chatIds('chatListArchive'),
    };
    final channels = <(int, TdObject, TdObject)>[];
    final all = ids.toList();
    for (var i = 0; i < all.length; i += _batch) {
      final part = all.sublist(i, (i + _batch).clamp(0, all.length));
      final got = await Future.wait(part.map(_channel));
      for (var j = 0; j < part.length; j++) {
        if (got[j] case (final chat, final sg)) {
          channels.add((part[j], chat, sg));
        }
      }
    }
    final found = <FoundChannel>[];
    for (final (id, chat, sg) in channels) {
      final check = TdlibChannelBackend.channelCheckOf(chat, sg);
      var kind = await _kind(id);
      // Review of PR 2: keys.bin sent but not pinned (a crash between the
      // two, or unpinned by hand) is still a storage: openStorage finds it
      // in the history (CRYPTO-4.3-f).
      if (kind == StorageChannelKind.unfinished &&
          (await _whole(id)).any((e) => e.fileName == keysFileName)) {
        kind = StorageChannelKind.storage;
      }
      found.add(
        FoundChannel(
          chatId: id,
          title: (chat['title'] ?? '') as String,
          kind: kind,
          isOwner: check.isOwner,
          check: check,
        ),
      );
    }
    found.sort((a, b) => a.kind.index.compareTo(b.kind.index));
    return found;
  }

  /// What the pinned messages of [chatId] say: pages are read until
  /// `keys.bin` is found or [maxPinned] were seen.
  Future<StorageChannelKind> _kind(int chatId) async {
    final seen = <ChannelEntry>[];
    var from = 0;
    while (seen.length < maxPinned) {
      final r = await _call({
        '@type': 'searchChatMessages',
        'chat_id': chatId,
        'query': '',
        'from_message_id': from,
        'offset': 0,
        'limit': 20,
        'filter': {'@type': 'searchMessagesFilterPinned'},
      });
      final page = [
        for (final m in (r['messages'] as List).cast<TdObject>())
          TdlibChannelBackend.entryOf(m),
      ];
      seen.addAll(page);
      if (storageKindOf(page) == StorageChannelKind.storage) break;
      final next = (r['next_from_message_id'] ?? 0) as int;
      if (page.isEmpty || next == 0 || next == from) break;
      from = next;
    }
    return storageKindOf(seen);
  }

  /// Pinned messages read per channel at most.
  static const maxPinned = 100;

  /// Every message of [chatId] (an unfinished channel holds few).
  Future<List<ChannelEntry>> _whole(int chatId) async {
    final b = TdlibChannelBackend(
      client,
      chatId: chatId,
      tempDir: Directory.systemTemp,
      ownsClient: false,
    );
    try {
      return await readWholeChannel(b).toList();
    } finally {
      await b.close();
    }
  }

  /// Whether a channel the user made may hold a new storage (SYNC-13-a,
  /// stage 3 review В4, owner's decision of 17.12.2026), asked right
  /// before it is offered and again before it is used: its settings as
  /// they are now (SYNC-13-b; not those of the search, review of stage 3,
  /// minor of «Мастер и профили»), whether it is private (no active public
  /// name: keys.bin of a public channel is read by anyone) and empty (only
  /// Telegram service messages, [TdlibChannelBackend.serviceContents]; the
  /// history is read until the first other message). Null: not a channel
  /// the account owns or administers any more.
  ///
  /// SYNC-13-d: the server is asked first ([TdlibChannelBackend.freshLook]),
  /// as in every check of SYNC-13-b: a public name given to the channel in
  /// another app after the list was shown is otherwise not seen, and
  /// keys.bin would go into a public channel (review A of PR 125, B2). A
  /// look the server did not answer fails the check. A look refused while
  /// TDLib still remembers the account as an owner or administrator fails
  /// it too: nothing vouches for the names then.
  Future<NewStorageCheck?> checkForNewStorage(int chatId) async {
    final b = TdlibChannelBackend(
      client,
      chatId: chatId,
      tempDir: Directory.systemTemp,
      ownsClient: false,
    );
    try {
      ChannelException? refused;
      try {
        await b.freshLook();
      } on NetworkError {
        rethrow;
      } on FloodWait {
        rethrow;
      } on ChannelException catch (e) {
        refused = e;
      }
      final (TdObject, TdObject)? got;
      try {
        got = await _channel(chatId);
      } on ChannelNotFound {
        return null; // Deleted, or the account left it.
      }
      if (got == null) return null;
      if (refused != null) throw refused;
      final (chat, sg) = got;
      final public = TdlibChannelBackend.isPublicSupergroup(sg);
      var empty = true;
      if (!public) {
        await for (final e in readWholeChannel(b)) {
          if (!e.service) {
            empty = false;
            break;
          }
        }
      }
      return NewStorageCheck(
        check: TdlibChannelBackend.channelCheckOf(chat, sg),
        isPublic: public,
        isEmpty: empty,
      );
    } finally {
      await b.close();
    }
  }

  /// Deletes a channel Mnemos created with this account and left
  /// unfinished (INVARIANTS.md #38: never another chat). Checked again
  /// right before `deleteChat`, not taken from [channel] (review of PR 2:
  /// a storage whose keys.bin was unpinned, or finished meanwhile by
  /// another device, must never be deleted): the account still owns it and
  /// the only messages are the notice of Mnemos and Telegram service
  /// messages of the known kinds ([TdlibChannelBackend.serviceContents]; a
  /// photo, video or poll of the user stops it, review of PR 64, В2).
  /// Throws [StateError] otherwise.
  Future<void> deleteUnfinished(FoundChannel channel) async {
    if (channel.kind != StorageChannelKind.unfinished || !channel.isOwner) {
      throw ArgumentError('only an unfinished channel of this account');
    }
    final id = channel.chatId;
    final chat = await _call({'@type': 'getChat', 'chat_id': id});
    final type = chat['type'] as TdObject?;
    if (type?['@type'] != 'chatTypeSupergroup') {
      throw StateError('not a channel');
    }
    final sg = await _call({
      '@type': 'getSupergroup',
      'supergroup_id': type!['supergroup_id'],
    });
    if ((sg['status'] as TdObject?)?['@type'] != 'chatMemberStatusCreator') {
      throw StateError('the account does not own the channel');
    }
    var notice = false;
    for (final e in await _whole(id)) {
      if (e.text == storageNotice) {
        notice = true;
      } else if (!e.service) {
        throw StateError('the channel holds more than the notice');
      }
    }
    if (!notice) throw StateError('no notice of Mnemos');
    await _call({'@type': 'deleteChat', 'chat_id': id});
  }

  /// «Начать заново» (requirements 4.1) and the silent recreation
  /// (CRYPTO_SPEC.md 10): deletes a storage of this account whose storage
  /// nobody can open. Right before the deletion the account is checked to
  /// own the channel, the channel to be a storage as [find] tells it
  /// (INVARIANTS.md #38: only a channel of Mnemos) — a pinned `keys.bin`,
  /// or the pinned notice with `keys.bin` sent but not pinned — and EVERY
  /// `keys.bin` copy, pinned and in the whole history, of any storage, to
  /// be readable with `pw_unset` ([allKeysCopiesUnset]; review of PR 64,
  /// В1: «Защитить» on the first device sends its copy before it pins it,
  /// and that copy must stop this too). Throws [StateError] otherwise:
  /// nothing is deleted.
  ///
  /// A channel that holds messages of the user ([holdsUserMessages]), or
  /// any channel with [keepChannel] (the screen promised to keep it), is
  /// kept: only the messages of Mnemos are deleted
  /// ([deleteStorageMessages]; owner's decision 5б of 18.12.2026). Else
  /// the whole channel goes (`deleteChat`). [beforeDelete] is awaited
  /// right before the first deletion (after every check): the caller may
  /// then take a later [isChatGone], or a channel without `keys.bin`
  /// ([finishMnemosDeletion]), as this deletion (review of PR 64, minor 2).
  Future<StorageDeletion> deleteStorage(
    FoundChannel channel, {
    Future<void> Function()? beforeDelete,
    bool keepChannel = false,
  }) async {
    if (channel.kind != StorageChannelKind.storage) {
      throw ArgumentError('only a storage channel');
    }
    final id = channel.chatId;
    final chat = await _call({'@type': 'getChat', 'chat_id': id});
    final type = chat['type'] as TdObject?;
    if (type?['@type'] != 'chatTypeSupergroup' || type?['is_channel'] != true) {
      throw StateError('not a channel');
    }
    final sg = await _call({
      '@type': 'getSupergroup',
      'supergroup_id': type!['supergroup_id'],
    });
    if ((sg['status'] as TdObject?)?['@type'] != 'chatMemberStatusCreator') {
      throw StateError('the account does not own the channel');
    }
    final b = TdlibChannelBackend(
      client,
      chatId: id,
      tempDir: Directory.systemTemp,
      ownsClient: false,
    );
    try {
      final pinned = await _pinned(id);
      if (!pinned.any((e) => e.fileName == keysFileName) &&
          storageKindOf(pinned) != StorageChannelKind.unfinished) {
        throw StateError('no keys.bin of Mnemos pinned');
      }
      final keep = keepChannel || await holdsUserMessages(b);
      final verified = await unsetKeysCopies(b);
      if (verified == null) {
        throw StateError(
          'no keys.bin, or a copy has a password or cannot be read',
        );
      }
      await beforeDelete?.call();
      if (keep) {
        await deleteStorageMessages(b, verified: verified);
        return StorageDeletion.messages;
      }
    } finally {
      await b.close();
    }
    await _call({'@type': 'deleteChat', 'chat_id': id});
    return StorageDeletion.channel;
  }

  /// The retry of a [deleteStorage] that kept the channel and was cut
  /// short (a lost answer, a killed process): [finishMnemosDeletion] in
  /// [chatId], the account checked to own it first (INVARIANTS.md #38).
  /// False while a `keys.bin` copy is there: nothing is deleted.
  Future<bool> finishStorageDeletion(int chatId) async {
    final chat = await _call({'@type': 'getChat', 'chat_id': chatId});
    final type = chat['type'] as TdObject?;
    if (type?['@type'] != 'chatTypeSupergroup' || type?['is_channel'] != true) {
      throw StateError('not a channel');
    }
    final sg = await _call({
      '@type': 'getSupergroup',
      'supergroup_id': type!['supergroup_id'],
    });
    if ((sg['status'] as TdObject?)?['@type'] != 'chatMemberStatusCreator') {
      throw StateError('the account does not own the channel');
    }
    final b = TdlibChannelBackend(
      client,
      chatId: chatId,
      tempDir: Directory.systemTemp,
      ownsClient: false,
    );
    try {
      return await finishMnemosDeletion(b);
    } finally {
      await b.close();
    }
  }

  /// Whether the chat [chatId] itself is gone for this account: TDLib does
  /// not know it, Telegram refuses the channel (`CHANNEL_INVALID`,
  /// `CHANNEL_PRIVATE`), or the account is no longer in it (left or
  /// banned: TDLib keeps a deleted channel with that status). A message
  /// not found (404, `Message not found`, a message without its document)
  /// never says so: those are [ChannelNotFound] too, but the chat is there
  /// (review of PR 64, minor 2).
  Future<bool> isChatGone(int chatId) async {
    final TdObject chat;
    try {
      chat = await client.send({'@type': 'getChat', 'chat_id': chatId});
    } on TdError catch (e) {
      if (_chatRefused(e)) return true;
      throw channelErrorOf(e);
    }
    final type = chat['type'] as TdObject?;
    if (type?['@type'] != 'chatTypeSupergroup') return false;
    final TdObject sg;
    try {
      sg = await client.send({
        '@type': 'getSupergroup',
        'supergroup_id': type!['supergroup_id'],
      });
    } on TdError catch (e) {
      if (_chatRefused(e)) return true;
      throw channelErrorOf(e);
    }
    final status = (sg['status'] as TdObject?)?['@type'];
    return status == 'chatMemberStatusLeft' ||
        status == 'chatMemberStatusBanned';
  }

  static bool _chatRefused(TdError e) =>
      e.message == 'Chat not found' ||
      e.message.contains('CHANNEL_INVALID') ||
      e.message.contains('CHANNEL_PRIVATE');

  /// Every pinned message of [chatId] (at most [maxPinned]).
  Future<List<ChannelEntry>> _pinned(int chatId) async {
    final seen = <ChannelEntry>[];
    var from = 0;
    while (seen.length < maxPinned) {
      final r = await _call({
        '@type': 'searchChatMessages',
        'chat_id': chatId,
        'query': '',
        'from_message_id': from,
        'offset': 0,
        'limit': 20,
        'filter': {'@type': 'searchMessagesFilterPinned'},
      });
      final page = [
        for (final m in (r['messages'] as List).cast<TdObject>())
          TdlibChannelBackend.entryOf(m),
      ];
      seen.addAll(page);
      final next = (r['next_from_message_id'] ?? 0) as int;
      if (page.isEmpty || next == 0 || next == from) break;
      from = next;
    }
    return seen;
  }
}

/// Telegram's longest account TTL in days (documentation); a server that
/// refuses it gets [fallbackAccountTtlDays] (exact value: a live check).
const maxAccountTtlDays = 730;
const fallbackAccountTtlDays = 365;

/// The account's protection the first run explains (requirements, 6).
final class AccountSecurity {
  const AccountSecurity({required this.ttlDays, required this.hasPassword});

  /// The account is deleted after this many days without a login.
  final int ttlDays;

  /// A cloud password (2FA) is set.
  final bool hasPassword;

  /// Worth offering a longer TTL: under the longest Telegram allows
  /// (requirements, 6: «предлагаем выставить максимум»).
  bool get canLengthen => ttlDays < maxAccountTtlDays;

  /// Under 12 months: «Здоровье хранилища» warns (requirements, 6 and 7.6).
  bool get shortTtl => ttlDays < fallbackAccountTtlDays;

  static Future<AccountSecurity> read(TdClient client) async {
    try {
      final ttl = await client.send({'@type': 'getAccountTtl'});
      final pw = await client.send({'@type': 'getPasswordState'});
      return AccountSecurity(
        ttlDays: ttl['days'] as int,
        hasPassword: (pw['has_password'] ?? false) as bool,
      );
    } on TdError catch (e) {
      throw channelErrorOf(e);
    }
  }

  /// Sets the longest TTL Telegram accepts: [maxAccountTtlDays], else
  /// [fallbackAccountTtlDays] — but never shorter than [current] (a tap on
  /// «Увеличить» at 548 days must not leave 365; review). Only on the
  /// user's tap (INVARIANTS.md #23). Returns the days the account has.
  static Future<int> lengthenTtl(TdClient client, {int current = 0}) async {
    for (final days in const [maxAccountTtlDays, fallbackAccountTtlDays]) {
      if (days == fallbackAccountTtlDays && current >= days) return current;
      try {
        await client.send({
          '@type': 'setAccountTtl',
          'ttl': {'@type': 'accountTtl', 'days': days},
        });
        return days;
      } on TdError catch (e) {
        if (e.code != 400 || days == fallbackAccountTtlDays) {
          throw channelErrorOf(e);
        }
      }
    }
    throw StateError('unreachable');
  }
}
