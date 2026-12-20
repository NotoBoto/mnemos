import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:mnemos_tdlib/mnemos_tdlib.dart';

import 'td_schema.dart';

/// A tiny Telegram behind the tdjson interface: one channel, its messages
/// and files, answering the requests [TdlibChannelBackend] makes the way
/// TDLib 1.8.71 does (temporary ids, `updateMessageSendSucceeded`,
/// `getChatHistory` offsets, file parts).
///
/// Every request is first checked against the TDLib 1.8.71 schema
/// ([TdSchema], `td_api_excerpt.tl`); one TDLib would not take is answered
/// with error 400 and kept in [schemaErrors].
final class FakeTelegram implements TdJsonApi, TdEventSource {
  FakeTelegram({this.chatId = -1001});

  final int chatId;
  final _events = StreamController<Map<String, dynamic>>();
  final requests = <Map<String, dynamic>>[];

  /// Requests refused by the schema check, with the reason.
  final schemaErrors = <String>[];

  /// Messages of the channel by id; ids grow by 1 << 20 like TDLib's.
  final messages = <int, Map<String, dynamic>>{};
  final files = <int, Uint8List>{};
  final otherChats = <int, List<int>>{};
  var _nextMsg = 1 << 20;
  var _nextTemp = 1;
  var _nextFile = 1;
  var clock = 1700000000;

  /// Errors to answer instead, by request type (consumed in order).
  final faults = <String, List<Map<String, dynamic>>>{};

  /// The send of these file names fails with this error.
  final sendFailures = <String, Map<String, dynamic>>{};

  /// `getChatHistory` answers with at most this many messages.
  int historyCap = 1000;

  /// Paths of files that were uploaded (TDLib reads the file).
  final uploadedPaths = <String>[];

  /// Send outcomes come before the answer to `sendMessage`.
  var updatesFirst = false;

  /// The account has a cloud password (`getPasswordState`).
  var hasPassword = true;

  /// Member statuses by chat and user (`setChatMemberStatus`).
  final members = <int, Map<int, Map<String, dynamic>>>{};

  /// Chats made by `createNewSupergroupChat`.
  final createdChats = <int>[];
  var loggedOut = false;

  /// User id answered by `getMe`.
  var meId = 77;

  /// `setChatMemberStatus` keeps only these rights (a server that grants
  /// less than asked); null keeps everything.
  Set<String>? grantedRights;

  /// Rights `setChatMemberStatus` grants on top of those asked for.
  final extraRights = <String, bool>{};

  // Login (TelegramLogin): off unless [beginLogin] is called.
  var _login = false;
  var phone = '+99966';
  var code = '22222';
  var password = 'hunter2';
  var registered = true;
  var codeAttempts = 0;

  /// Too many wrong codes: after this many, FLOOD_WAIT.
  var codeAttemptLimit = 5;

  void _auth(Map<String, dynamic> state) => _after.add({
    '@type': 'updateAuthorizationState',
    'authorization_state': state,
  });

  /// A fresh TDLib: asks for its parameters.
  void beginLogin() {
    _login = true;
    push({
      '@type': 'updateAuthorizationState',
      'authorization_state': {'@type': 'authorizationStateWaitTdlibParameters'},
    });
  }

  Map<String, dynamic> get _waitPassword => {
    '@type': 'authorizationStateWaitPassword',
    'password_hint': 'pet',
    'has_recovery_email_address': true,
    'has_passport_data': false,
    'recovery_email_address_pattern': '',
  };

  /// The QR code was scanned in another app.
  void confirmQr() => push({
    '@type': 'updateAuthorizationState',
    'authorization_state': hasPassword
        ? _waitPassword
        : {'@type': 'authorizationStateReady'},
  });

  // Other chats of the account (StorageFinder): id → chat.
  final chats = <int, FakeChat>{};
  final deletedChats = <int>[];

  /// `deleteMessages` in [chats]: the ids deleted, in order.
  final deletedMessages = <int>[];

  /// The next `deleteMessages` in [chats] deletes, then its answer is
  /// lost (a network error).
  bool loseDeleteMessagesAnswer = false;

  /// `deleteChat` keeps the chat known, the account's status «left» (as
  /// TDLib keeps a deleted channel); otherwise TDLib forgets it.
  bool deletedChatsStayKnown = false;

  /// `loadChats` never answers 404: the chat lists never end.
  bool endlessChats = false;

  /// `loadChats` answers `ok` (loading little or nothing) this many times
  /// before its 404: TDLib loads fewer chats than asked per call.
  int slowChatLoads = 0;

  /// A TDLib database made anew (after a session ended, TDLib wipes its
  /// own): the storage chat is unknown — `openChat` and `getChat` answer
  /// «Chat not found» — until `loadChats` loaded [chatListOfStorage].
  bool freshDatabase = false;

  /// The chat list the storage chat is in (`chatListArchive`: archived).
  String chatListOfStorage = 'chatListMain';
  var accountTtl = 180;

  /// `setAccountTtl` above this is refused (a server with a lower limit).
  var maxTtl = 730;

  // SYNC-13-b: the storage channel as `getChat` / `getSupergroup` see it.
  var supergroupId = 4242;
  var isChannel = true;
  var isForum = false;

  /// The supergroup's `usernames` (without `@type`); null: no field.
  Map<String, dynamic>? usernames;
  var autoDelete = 0;
  var protectedContent = false;

  /// The account's status in the channel; the owner by default.
  Map<String, dynamic> myStatus = {
    '@type': 'chatMemberStatusCreator',
    'is_anonymous': false,
    'is_member': true,
  };

  /// The account becomes an administrator with only [rights] (names of
  /// `chatAdministratorRights` fields).
  static Map<String, dynamic> adminWith(Set<String> rights) => {
    '@type': 'chatMemberStatusAdministrator',
    'can_be_edited': false,
    'rights': {
      '@type': 'chatAdministratorRights',
      for (final r in rights) r: true,
    },
  };

  Map<String, dynamic> _supergroup() => {
    '@type': 'supergroup',
    'id': supergroupId,
    'status': myStatus,
    'is_channel': isChannel,
    'is_forum': isForum,
    if (usernames case final u?) 'usernames': {'@type': 'usernames', ...u},
  };

  /// The owner changes auto-delete: TDLib tells the client.
  void setAutoDelete(int seconds) {
    autoDelete = seconds;
    push({
      '@type': 'updateChatMessageAutoDeleteTime',
      'chat_id': chatId,
      'message_auto_delete_time': seconds,
    });
  }

  /// The owner changes protected content.
  void setProtectedContent(bool on) {
    protectedContent = on;
    push({
      '@type': 'updateChatHasProtectedContent',
      'chat_id': chatId,
      'has_protected_content': on,
    });
  }

  /// The storage chat is open (`openChat` without `closeChat`).
  var chatOpen = false;

  /// The owner gives the channel public names or takes them away in
  /// another app (SYNC-13-d), as the live record of 20.12.2026 shows it
  /// (test servers, TDLib 1.8.71; `recordings/public_names_live.jsonl`):
  /// the server tells this session nothing, and `getChat`, `getSupergroup`
  /// and `getSupergroupFullInfo` keep answering with the old names from
  /// TDLib's memory. TDLib learns the new ones from the next server answer
  /// that carries the channel ([_channelFromServer]).
  void setUsernamesElsewhere(Map<String, dynamic>? names) {
    _namesOnServer = (names,);
  }

  /// Names changed on the server that TDLib has not loaded yet.
  (Map<String, dynamic>?,)? _namesOnServer;

  /// A server answer that carries the channel (a search without a filter,
  /// a send): TDLib takes the names from it and sends `updateSupergroup`
  /// before the answer.
  void _channelFromServer() {
    if (_namesOnServer case (final names,)) {
      _namesOnServer = null;
      _reloadNames(names);
    }
  }

  void _reloadNames(Map<String, dynamic>? names) {
    usernames = names;
    push({'@type': 'updateSupergroup', 'supergroup': _supergroup()});
  }

  /// The account's rights change ([status] as in [myStatus]).
  void setMyStatus(Map<String, dynamic> status) {
    myStatus = status;
    push({'@type': 'updateSupergroup', 'supergroup': _supergroup()});
  }

  @override
  int createClientId() => 1;

  @override
  String? receive(double timeout) => throw UnimplementedError();

  @override
  String? execute(String request) => jsonEncode({'@type': 'ok'});

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  @override
  Future<void> stop() => _events.close();

  /// Gives [object] to the client: an answer to [function] or an update.
  /// It too must be what TDLib 1.8.71 could send ([TdSchema.checkAnswer]).
  void push(Map<String, dynamic> object, {String? function}) {
    final wrong = TdSchema.excerpt().checkAnswer(object, function: function);
    if (wrong != null) schemaErrors.add(wrong);
    _events.add({...object, '@client_id': 1});
  }

  @override
  void send(int clientId, String request) {
    final r = jsonDecode(request) as Map<String, dynamic>;
    requests.add(r);
    final extra = r['@extra'];
    Map<String, dynamic> answer;
    final queued = faults[r['@type']];
    final wrong = TdSchema.excerpt().check(r);
    if (wrong != null) {
      schemaErrors.add(wrong);
      answer = {'@type': 'error', 'code': 400, 'message': 'schema: $wrong'};
    } else if (queued != null && queued.isNotEmpty) {
      answer = {'@type': 'error', ...queued.removeAt(0)};
    } else {
      try {
        answer = _handle(r);
      } on _Err catch (e) {
        answer = {'@type': 'error', 'code': e.code, 'message': e.message};
      }
    }
    final after = [..._after];
    _after.clear();
    void deliver() {
      final type = r['@type'] as String?;
      if (!updatesFirst) push({...answer, '@extra': extra}, function: type);
      after.forEach(push);
      if (updatesFirst) push({...answer, '@extra': extra}, function: type);
    }

    if (holdLooks &&
        r['@type'] == 'searchChatMessages' &&
        r['filter'] == null) {
      heldLooks.add(deliver);
      return;
    }
    scheduleMicrotask(deliver);
  }

  /// A search without a filter (the look of a check, SYNC-13-b) is taken
  /// by the server as the channel is at that moment, and its answer does
  /// not arrive until [releaseLooks]: a slow network, or none — TDLib
  /// holds a request while offline and answers when the network is back.
  var holdLooks = false;
  final heldLooks = <void Function()>[];

  /// The held answers arrive, and later looks are answered at once.
  void releaseLooks() {
    holdLooks = false;
    final held = [...heldLooks];
    heldLooks.clear();
    for (final deliver in held) {
      scheduleMicrotask(deliver);
    }
  }

  static bool _noAccess(Map<String, dynamic> status) =>
      status['@type'] == 'chatMemberStatusLeft' ||
      status['@type'] == 'chatMemberStatusBanned';

  final _after = <Map<String, dynamic>>[];

  Map<String, dynamic> _message(int id, Map<String, dynamic> content) => {
    '@type': 'message',
    'id': id,
    'chat_id': chatId,
    'date': clock,
    'is_pinned': false,
    'content': content,
  };

  Map<String, dynamic> _content(Map<String, dynamic> input) {
    switch (input['@type']) {
      case 'inputMessageText':
        return {'@type': 'messageText', 'text': input['text']};
      case 'inputMessageDocument':
        // inputMessageDocument → inputDocument → inputFileLocal.
        final file =
            (input['document'] as Map<String, dynamic>)['document']
                as Map<String, dynamic>;
        final path = file['path'] as String;
        uploadedPaths.add(path);
        final bytes = File(path).readAsBytesSync();
        final fileId = _nextFile++;
        files[fileId] = bytes;
        return {
          '@type': 'messageDocument',
          'document': {
            '@type': 'document',
            'file_name': path.split(Platform.pathSeparator).last,
            'document': {'@type': 'file', 'id': fileId, 'size': bytes.length},
          },
          'caption':
              input['caption'] ??
              {'@type': 'formattedText', 'text': '', 'entities': <Object>[]},
        };
    }
    throw _Err(400, 'bad content');
  }

  /// A message posted by another device.
  int postFromElsewhere(String text) {
    final id = _nextMsg;
    _nextMsg += 1 << 20;
    final m = _message(id, {
      '@type': 'messageText',
      'text': {'@type': 'formattedText', 'text': text, 'entities': <Object>[]},
    });
    messages[id] = m;
    push({'@type': 'updateNewMessage', 'message': m});
    return id;
  }

  Map<String, dynamic> _sendTo(int chat, Map<String, dynamic> content) {
    final temp = _nextTemp++;
    final tempMsg = {
      ..._message(temp, content),
      'chat_id': chat,
      'sending_state': {'@type': 'messageSendingStatePending'},
    };
    final fileName =
        ((content['document'] as Map<String, dynamic>?)?['file_name'])
            as String?;
    final failure = sendFailures[fileName];
    _after.add({'@type': 'updateNewMessage', 'message': tempMsg});
    if (failure != null) {
      _after.add({
        '@type': 'updateMessageSendFailed',
        'message': tempMsg,
        'old_message_id': temp,
        'error': {'@type': 'error', ...failure},
      });
      return tempMsg;
    }
    final id = _nextMsg;
    _nextMsg += 1 << 20;
    final m = {..._message(id, content), 'chat_id': chat};
    if (chat == chatId) {
      messages[id] = m;
    } else {
      (otherChats[chat] ??= []).add(id);
    }
    _after.add({
      '@type': 'updateMessageSendSucceeded',
      'message': m,
      'old_message_id': temp,
    });
    return tempMsg;
  }

  Map<String, dynamic> _existing(Map<String, dynamic> r) {
    final m = messages[r['message_id']];
    if (m == null) throw _Err(404, 'Message not found');
    return m;
  }

  Map<String, dynamic> _handle(Map<String, dynamic> r) {
    if (freshDatabase &&
        r['chat_id'] == chatId &&
        (r['@type'] == 'openChat' || r['@type'] == 'getChat')) {
      throw _Err(400, 'Chat not found');
    }
    switch (r['@type']) {
      case 'getOption':
        return {'@type': 'optionValueString', 'value': '1.8.71'};
      case 'setTdlibParameters':
        if (_login) _auth({'@type': 'authorizationStateWaitPhoneNumber'});
        return {'@type': 'ok'};
      case 'setAuthenticationPhoneNumber':
        if (r['phone_number'] != phone) {
          throw _Err(400, 'PHONE_NUMBER_INVALID');
        }
        _auth({
          '@type': 'authorizationStateWaitCode',
          'code_info': {
            '@type': 'authenticationCodeInfo',
            'phone_number': phone,
            'type': {
              '@type': 'authenticationCodeTypeTelegramMessage',
              'length': code.length,
            },
            'next_type': {
              '@type': 'authenticationCodeTypeSms',
              'length': code.length,
            },
            'timeout': 60,
          },
        });
        return {'@type': 'ok'};
      case 'resendAuthenticationCode':
        return {'@type': 'ok'};
      case 'requestQrCodeAuthentication':
        _auth({
          '@type': 'authorizationStateWaitOtherDeviceConfirmation',
          'link': 'tg://login?token=abc',
        });
        return {'@type': 'ok'};
      case 'checkAuthenticationCode':
        if (++codeAttempts > codeAttemptLimit) {
          throw _Err(429, 'Too Many Requests: retry after 300');
        }
        if (r['code'] != code) throw _Err(400, 'PHONE_CODE_INVALID');
        _auth(
          !registered
              ? {
                  '@type': 'authorizationStateWaitRegistration',
                  'terms_of_service': null,
                }
              : hasPassword
              ? _waitPassword
              : {'@type': 'authorizationStateReady'},
        );
        return {'@type': 'ok'};
      case 'checkAuthenticationPassword':
        if (r['password'] != password) throw _Err(400, 'PASSWORD_HASH_INVALID');
        _auth({'@type': 'authorizationStateReady'});
        return {'@type': 'ok'};
      case 'getMe':
        return {'@type': 'user', 'id': meId};
      case 'close':
        _after.add({
          '@type': 'updateAuthorizationState',
          'authorization_state': {'@type': 'authorizationStateClosed'},
        });
        return {'@type': 'ok'};
      case 'sendMessage':
        final content = _content(
          r['input_message_content'] as Map<String, dynamic>,
        );
        if (r['chat_id'] == chatId) _channelFromServer();
        return _sendTo(r['chat_id'] as int, content);
      case 'editMessageCaption':
        final m = _existing(r);
        (m['content'] as Map<String, dynamic>)['caption'] = r['caption'];
        return m;
      case 'editMessageMedia':
        final m = _existing(r);
        m['content'] = _content(
          r['input_message_content'] as Map<String, dynamic>,
        );
        return m;
      case 'pinChatMessage':
        _existing(r)['is_pinned'] = true;
        return {'@type': 'ok'};
      case 'unpinChatMessage':
        _existing(r)['is_pinned'] = false;
        return {'@type': 'ok'};
      case 'searchChatMessages'
          when chats.containsKey(r['chat_id']) && r['filter'] == null:
        // As for the storage chat below: refused without access, and the
        // answer of the server carries the channel as it is now.
        final c = chats[r['chat_id']]!;
        if (_noAccess(c.status)) throw _Err(400, "Can't access the chat");
        if (c.usernamesOnServer case (final names,)) {
          c
            ..usernamesOnServer = null
            ..usernames = names;
        }
        return {
          '@type': 'foundChatMessages',
          'messages': c.history.take(r['limit'] as int).toList(),
          'next_from_message_id': 0,
        };
      case 'searchChatMessages'
          when r['filter'] == null && r['chat_id'] != chatId:
        throw _Err(400, 'Chat not found');
      case 'searchChatMessages' when chats.containsKey(r['chat_id']):
        final c = chats[r['chat_id']]!;
        final from = r['from_message_id'] as int;
        final page = c.pinned
            .where((m) => from == 0 || (m['id'] as int) < from)
            .take(2)
            .toList();
        return {
          '@type': 'foundChatMessages',
          'messages': page,
          'next_from_message_id': page.length < 2 ? 0 : page.last['id'],
        };
      case 'deleteMessages' when chats.containsKey(r['chat_id']):
        final c = chats[r['chat_id']]!;
        final ids = (r['message_ids'] as List).cast<int>().toSet();
        c.history.removeWhere((m) => ids.contains(m['id']));
        if (c.pinned.any((m) => ids.contains(m['id']))) {
          c.pinned.removeWhere((m) => ids.contains(m['id']));
        }
        deletedMessages.addAll(ids);
        if (loseDeleteMessagesAnswer) {
          loseDeleteMessagesAnswer = false;
          throw _Err(500, 'the answer was lost');
        }
        return {'@type': 'ok'};
      case 'getMessage' when chats.containsKey(r['chat_id']):
        final m = chats[r['chat_id']]!.history
            .where((m) => m['id'] == r['message_id'])
            .firstOrNull;
        if (m == null) throw _Err(404, 'Message not found');
        return m;
      case 'getChat' when chats.containsKey(r['chat_id']):
        final c = chats[r['chat_id']]!;
        return {
          '@type': 'chat',
          'id': r['chat_id'],
          'title': c.title,
          'type': c.isChannel
              ? {
                  '@type': 'chatTypeSupergroup',
                  'supergroup_id': c.supergroupId,
                  'is_channel': true,
                }
              : {
                  '@type': 'chatTypeSupergroup',
                  'supergroup_id': c.supergroupId,
                  'is_channel': false,
                },
          'message_auto_delete_time': c.autoDelete,
          'has_protected_content': false,
        };
      case 'getSupergroup'
          when chats.values.any((c) => c.supergroupId == r['supergroup_id']):
        final c = chats.values.firstWhere(
          (c) => c.supergroupId == r['supergroup_id'],
        );
        return {
          '@type': 'supergroup',
          'id': c.supergroupId,
          'status': c.status,
          'is_channel': c.isChannel,
          'is_forum': false,
          if (c.usernames case final u?)
            'usernames': {'@type': 'usernames', ...u}
          else if (c.publicName case final n?)
            'usernames': {
              '@type': 'usernames',
              'active_usernames': [n],
              'disabled_usernames': <String>[],
              'editable_username': n,
              'collectible_usernames': <String>[],
            },
        };
      case 'loadChats':
        // [endlessChats]: the lists never end (a search cut short).
        if (endlessChats) return {'@type': 'ok'};
        if (slowChatLoads > 0) {
          slowChatLoads--;
          return {'@type': 'ok'};
        }
        if ((r['chat_list'] as Map)['@type'] == chatListOfStorage &&
            freshDatabase) {
          // This call loaded the last chats, the storage chat among them.
          freshDatabase = false;
          return {'@type': 'ok'};
        }
        throw _Err(404, 'Not Found');
      case 'getChats':
        final list = (r['chat_list'] as Map)['@type'];
        final ids = [
          if (list == 'chatListMain') chatId,
          for (final e in chats.entries)
            if (e.value.archived == (list == 'chatListArchive')) e.key,
        ];
        return {'@type': 'chats', 'total_count': ids.length, 'chat_ids': ids};
      case 'deleteChat':
        deletedChats.add(r['chat_id'] as int);
        if (deletedChatsStayKnown) {
          chats[r['chat_id']]?.status = {'@type': 'chatMemberStatusLeft'};
        } else {
          chats.remove(r['chat_id']);
        }
        return {'@type': 'ok'};
      case 'getChat' when r['chat_id'] != chatId:
        throw _Err(400, 'Chat not found');
      case 'getAccountTtl':
        return {'@type': 'accountTtl', 'days': accountTtl};
      case 'setAccountTtl':
        final days = (r['ttl'] as Map)['days'] as int;
        if (days > maxTtl) throw _Err(400, 'TTL_DAYS_INVALID');
        accountTtl = days;
        return {'@type': 'ok'};
      case 'searchChatMessages' when r['filter'] == null:
        // MessagesManager::search_dialog_messages: without a filter the
        // search always goes to the server (messages.search), whose answer
        // carries the channel. An account that left the channel or was
        // removed from it, and a deleted channel: refused by TDLib itself
        // (live run of 20.12.2026, `live_rights_test.dart`).
        if (_noAccess(myStatus)) throw _Err(400, "Can't access the chat");
        _channelFromServer();
        final newest = messages.values.toList()
          ..sort((a, b) => (b['id'] as int).compareTo(a['id'] as int));
        final found = newest.take(r['limit'] as int).toList();
        return {
          '@type': 'foundChatMessages',
          'messages': found,
          'next_from_message_id': found.isEmpty ? 0 : found.last['id'],
        };
      case 'searchChatMessages':
        final pinned =
            messages.values.where((m) => m['is_pinned'] as bool).toList()
              ..sort((a, b) => (b['id'] as int).compareTo(a['id'] as int));
        final from = r['from_message_id'] as int;
        final page = pinned
            .where((m) => from == 0 || (m['id'] as int) < from)
            .take(2) // Small pages, to test paging.
            .toList();
        return {
          '@type': 'foundChatMessages',
          'messages': page,
          'next_from_message_id': page.length < 2 ? 0 : page.last['id'],
        };
      case 'getMessages':
        return {
          '@type': 'messages',
          'messages': [
            for (final id in (r['message_ids'] as List)) messages[id],
          ],
        };
      case 'getMessage':
        return _existing(r);
      case 'getChatHistory':
        // MessagesManager::get_dialog_history: 0 (or above max) reads from
        // the newest; anything else must be a valid MessageId.
        var from = r['from_message_id'] as int;
        if (from == 0 || from > maxMessageId) from = maxMessageId;
        if (!isValidMessageId(from)) {
          throw _Err(
            400,
            'Invalid value of parameter from_message_id specified',
          );
        }
        final offset = r['offset'] as int;
        final limit = r['limit'] as int;
        final other = chats[r['chat_id']];
        final source = other == null
            ? messages
            : {for (final m in other.history) m['id'] as int: m};
        final all = source.keys.toList()..sort((a, b) => b.compareTo(a));
        // Index of the first message not newer than `from`.
        var start = all.indexWhere((id) => id <= from);
        if (start < 0) start = all.length;
        final begin = (start + offset).clamp(0, all.length);
        final end = (begin + limit).clamp(0, all.length);
        // A short answer keeps the messages nearest the anchor and older.
        var ids = all.sublist(begin, end);
        if (ids.length > historyCap) {
          ids = ids.where((id) => id <= from).take(historyCap).toList();
        }
        return {
          '@type': 'messages',
          'messages': [for (final id in ids) source[id]],
        };
      case 'deleteMessages':
        for (final id in (r['message_ids'] as List)) {
          messages.remove(id);
        }
        return {'@type': 'ok'};
      case 'downloadFile':
        final file = files[r['file_id']];
        if (file == null) throw _Err(400, 'FILE_ID_INVALID');
        return {'@type': 'file', 'id': r['file_id'], 'size': file.length};
      case 'readFilePart':
        final file = files[r['file_id']]!;
        final offset = r['offset'] as int;
        final count = r['count'] as int;
        return {
          '@type': 'data',
          'data': base64.encode(
            file.sublist(offset, (offset + count).clamp(0, file.length)),
          ),
        };
      case 'deleteFile':
        // The local copy only: the file stays on the server.
        if (!files.containsKey(r['file_id'])) {
          throw _Err(400, 'FILE_ID_INVALID');
        }
        return {'@type': 'ok'};
      case 'forwardMessages':
        final out = <Map<String, dynamic>?>[];
        for (final id in (r['message_ids'] as List)) {
          final m = messages[id];
          out.add(
            m == null
                ? null
                : _sendTo(
                    r['chat_id'] as int,
                    m['content'] as Map<String, dynamic>,
                  ),
          );
        }
        return {'@type': 'messages', 'messages': out};
      case 'createChatInviteLink':
        return {
          '@type': 'chatInviteLink',
          'invite_link': 'https://t.me/+fakeinvite',
        };
      case 'openChat' || 'closeChat':
        if (r['chat_id'] == chatId) chatOpen = r['@type'] == 'openChat';
        return {'@type': 'ok'};
      case 'getActiveSessions':
        return {
          '@type': 'sessions',
          'sessions': [
            {
              '@type': 'session',
              'id': '501',
              'is_current': true,
              'application_name': 'Mnemos',
              'device_model': 'PC',
              'platform': 'Windows',
              'last_active_date': clock,
            },
            {
              '@type': 'session',
              'id': '502',
              'is_current': false,
              'application_name': 'Mnemos',
              'device_model': 'Phone',
              'platform': 'Android',
              'last_active_date': clock - 60,
            },
          ],
        };
      case 'terminateSession':
        if (r['session_id'] != 502) throw _Err(400, 'SESSION_NOT_FOUND');
        return {'@type': 'ok'};
      case 'getPasswordState':
        return {'@type': 'passwordState', 'has_password': hasPassword};
      case 'createNewSupergroupChat':
        final id = -1000000 - createdChats.length - 1;
        createdChats.add(id);
        return {'@type': 'chat', 'id': id};
      case 'setChatMemberStatus':
        final user = (r['member_id'] as Map)['user_id'] as int;
        final status = Map<String, dynamic>.of(
          r['status'] as Map<String, dynamic>,
        );
        final keep = grantedRights;
        if (keep != null && status['rights'] is Map) {
          status['rights'] = <String, dynamic>{
            for (final e in (status['rights'] as Map).entries)
              e.key as String: e.key == '@type' || keep.contains(e.key)
                  ? e.value
                  : false,
          };
        }
        if (extraRights.isNotEmpty && status['rights'] is Map) {
          status['rights'] = <String, dynamic>{
            ...(status['rights'] as Map<String, dynamic>),
            ...extraRights,
          };
        }
        members.putIfAbsent(r['chat_id'] as int, () => {})[user] = status;
        return {'@type': 'ok'};
      case 'getChatMember':
        final user = (r['member_id'] as Map)['user_id'] as int;
        return {
          '@type': 'chatMember',
          'status':
              members[r['chat_id']]?[user] ?? {'@type': 'chatMemberStatusLeft'},
        };
      case 'logOut':
        loggedOut = true;
        return {'@type': 'ok'};
      case 'getChat':
        final ids = messages.keys.toList()..sort();
        return {
          '@type': 'chat',
          'id': chatId,
          'type': {
            '@type': 'chatTypeSupergroup',
            'supergroup_id': supergroupId,
            'is_channel': isChannel,
          },
          'last_message': ids.isEmpty ? null : messages[ids.last],
          'has_protected_content': protectedContent,
          'message_auto_delete_time': autoDelete,
        };
      case 'getSupergroup':
        if (r['supergroup_id'] != supergroupId) {
          throw _Err(400, 'Supergroup not found');
        }
        return _supergroup();
      case 'getSupergroupFullInfo':
        if (r['supergroup_id'] != supergroupId) {
          throw _Err(400, 'Supergroup not found');
        }
        return {'@type': 'supergroupFullInfo', 'can_get_members': false};
    }
    throw _Err(400, 'unknown request ${r['@type']}');
  }
}

/// TDLib's `MessageId::max()`: the largest server message id.
const maxMessageId = 0x7fffffff << 20;

/// TDLib's `MessageId::is_valid()` (td/telegram/MessageId.cpp at the pinned
/// commit): a server id (low 20 bits zero), or a yet-unsent (type 1) or
/// local (type 2) one.
bool isValidMessageId(int id) {
  if (id <= 0 || id > maxMessageId) return false;
  if (id & ((1 << 20) - 1) == 0) return true;
  final type = id & 7;
  return type == 1 || type == 2;
}

final class _Err implements Exception {
  _Err(this.code, this.message);
  final int code;
  final String message;
}

/// Another chat of the account (StorageFinder tests).
final class FakeChat {
  FakeChat({
    required this.title,
    required this.supergroupId,
    this.isChannel = true,
    this.archived = false,
    this.autoDelete = 0,
    this.publicName,
    this.usernames,
    Map<String, dynamic>? status,
    this.pinned = const [],
    List<Map<String, dynamic>> unpinned = const [],
  }) : history = [...pinned, ...unpinned],
       status =
           status ??
           {
             '@type': 'chatMemberStatusCreator',
             'is_anonymous': false,
             'is_member': true,
           };
  final String title;
  final int supergroupId;
  final bool isChannel;
  final bool archived;
  final int autoDelete;

  /// An active public name (`supergroup.usernames`): a public channel.
  final String? publicName;

  /// `supergroup.usernames` as given (all its lists); wins over
  /// [publicName].
  Map<String, dynamic>? usernames;

  /// Names changed in another app that TDLib has not loaded yet: the next
  /// search without a filter brings them (`(null,)`: no names any more).
  (Map<String, dynamic>?,)? usernamesOnServer;
  Map<String, dynamic> status;

  /// Pinned messages, newest first (TDLib `message` objects).
  final List<Map<String, dynamic>> pinned;

  /// Every message: [pinned] and the unpinned ones.
  final List<Map<String, dynamic>> history;
}
