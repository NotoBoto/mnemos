import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';

import '../client.dart';
import 'td_errors.dart';

/// Whether requests can reach the server now (INVARIANTS.md #31): TDLib
/// holds them for as long as there is no connection, so waiting for the
/// work to end would keep the client open for nothing.
abstract interface class ConnectionSource {
  /// No connection to Telegram: no network, or still connecting. False
  /// while the client has said nothing yet.
  bool get offline;

  /// [offline] after each change of the connection.
  Stream<bool> get offlineChanges;
}

/// [ChannelBackend] over one TDLib client and one channel (`chat_id` of a
/// channel supergroup), docs/ARCHITECTURE.md, section 2.
///
/// Translates interface calls into TDLib requests and nothing more: no
/// storage logic lives here. Only `(chat_id, message_id)` is kept; file ids
/// are taken from a fresh `getMessage` before every read, with one retry on
/// `FILE_REFERENCE_EXPIRED`. Parts are written to [tempDir] before sending
/// and removed afterwards (section 5).
final class TdlibChannelBackend
    implements
        ConnectionSource,
        ChannelBackend,
        AccountSessions,
        AccountStatusSource,
        ChannelCheckSource,
        PacedChannelChecks {
  TdlibChannelBackend(
    this.client, {
    required this.chatId,
    required this.tempDir,
    this.ownsClient = true,
    Random? random,
  }) : _random = random ?? Random.secure() {
    _updates = client.updates.listen(_onUpdate, onError: (_) {});
  }

  final TdClient client;
  final int chatId;

  /// `<data>/upload-tmp`: emptied by [clearTemp] when a profile opens.
  final Directory tempDir;

  /// [close] closes [client] too.
  final bool ownsClient;

  final Random _random;
  late final StreamSubscription<TdObject> _updates;
  final _new = StreamController<ChannelEntry>.broadcast();

  /// Sends waiting for their outcome, by temporary message id.
  final Map<int, Completer<TdObject>> _sending = {};

  /// Outcomes that came before the waiter (temporary id → update).
  final Map<int, TdObject> _early = {};

  var _closed = false;

  /// Creates the backend and opens the channel in TDLib (`openChat`):
  /// TDLib sends updates of a channel only while it is open, so without it
  /// [newMessages] stays silent. [close] closes it again.
  static Future<TdlibChannelBackend> open(
    TdClient client, {
    required int chatId,
    required Directory tempDir,
    bool ownsClient = true,
    int maxLoadCalls = 1000,
    Duration maxLoadTime = const Duration(minutes: 3),
  }) async {
    final b = TdlibChannelBackend(
      client,
      chatId: chatId,
      tempDir: tempDir,
      ownsClient: ownsClient,
    );
    try {
      try {
        await client.send({'@type': 'openChat', 'chat_id': chatId});
      } on TdError catch (e) {
        if (!_unknownChat(e)) throw channelErrorOf(e);
        // A TDLib database made anew does not know the chat yet: after a
        // session ended TDLib wipes its own, and the login that follows
        // starts with no chats (manual check of 20.12.2026: «Войти снова»
        // ended in a refusal). The chat lists bring it back.
        if (!await b._loadUntilKnown(maxLoadCalls, maxLoadTime)) {
          throw channelErrorOf(e);
        }
        await b._call({'@type': 'openChat', 'chat_id': chatId});
      }
    } on Object {
      // Refused: nothing of the backend stays; the client is its owner's.
      b._closed = true;
      await b._updates.cancel();
      await b._new.close();
      await b._signals.close();
      await b._offline.close();
      await b._checks.close();
      rethrow;
    }
    b._opened = true;
    return b;
  }

  static bool _unknownChat(TdError e) => e.message == 'Chat not found';

  /// Loads the chat lists (the main one, then the archive) until TDLib
  /// knows [chatId]; false: all chats are loaded and it is not among them
  /// (the channel is gone, or the account left it). Stops as soon as the
  /// chat is known: an account with many chats does not load them all.
  ///
  /// [maxCalls] `loadChats` calls per list and [maxTime] in all at most,
  /// as in `StorageFinder`: only so that a list that never ends does not
  /// run forever. Cut short by them: a [NetworkError] (not «the channel is
  /// gone»); TDLib keeps what it loaded, the next try goes on from there.
  Future<bool> _loadUntilKnown(int maxCalls, Duration maxTime) async {
    final time = Stopwatch()..start();
    for (final list in const ['chatListMain', 'chatListArchive']) {
      for (var calls = 0; ; calls++) {
        if (calls >= maxCalls || time.elapsed > maxTime) {
          throw const NetworkError('chat lists not loaded');
        }
        var ended = false;
        try {
          await client.send({
            '@type': 'loadChats',
            'chat_list': {'@type': list},
            'limit': 100,
          });
        } on TdError catch (e) {
          if (e.code != 404) throw channelErrorOf(e);
          ended = true; // all chats of the list are known
        }
        try {
          await client.send({'@type': 'getChat', 'chat_id': chatId});
          return true;
        } on TdError catch (e) {
          if (!_unknownChat(e)) throw channelErrorOf(e);
        }
        if (ended) break;
      }
    }
    return false;
  }

  var _opened = false;

  /// Removes what an interrupted run left in [tempDir]. What cannot be
  /// removed stays for the next opening: a part the client before was still
  /// writing when it closed (Windows keeps an open file) is no reason not
  /// to open; its writer removes it ([_withTempFile]).
  static Future<void> clearTemp(Directory tempDir) => _remove(tempDir);

  static Future<void> _remove(Directory dir) async {
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      // Gone already, or in use.
    }
  }

  final _offline = StreamController<bool>.broadcast();

  @override
  bool get offline => switch (client.connectionState?['@type']) {
    'connectionStateWaitingForNetwork' ||
    'connectionStateConnectingToProxy' ||
    'connectionStateConnecting' => true,
    _ => false,
  };

  @override
  Stream<bool> get offlineChanges => _offline.stream;

  final _signals = StreamController<AccountSignal>.broadcast();

  /// SYNC-13-c: account state Telegram reports without a request. A
  /// listener first gets what the client already knows (a freeze reported
  /// before, a session that is not logged in), then the changes.
  @override
  Stream<AccountSignal> get accountSignals async* {
    // A lift reported before the profile opened counts too (review): the
    // guard lifts only a freeze on it.
    final freeze = client.freezeState;
    if (freeze != null) yield freezeSignalOf(freeze);
    final auth = client.authorizationState;
    if (auth != null && sessionEndedBy(auth)) {
      yield const AccountSignal(AccountStatus.sessionEnded);
    }
    yield* _signals.stream;
  }

  /// `updateFreezeState` as a signal; the appeal link goes to the screen
  /// only (INVARIANTS.md #25).
  static AccountSignal freezeSignalOf(TdObject u) =>
      (u['is_frozen'] ?? false) as bool
      ? AccountSignal(
          AccountStatus.frozen,
          appealLink: switch (u['appeal_link']) {
            final String l when l.isNotEmpty => l,
            _ => null,
          },
        )
      : const AccountSignal(AccountStatus.ok);

  /// Authorization states that mean the session is over: logging out
  /// (revoked or ended elsewhere) or asking for a login again. Closing and
  /// closed alone are also what [close] does, so they do not count.
  static bool sessionEndedBy(TdObject state) => switch (state['@type']) {
    'authorizationStateLoggingOut' ||
    'authorizationStateWaitPhoneNumber' ||
    'authorizationStateWaitCode' ||
    'authorizationStateWaitPassword' ||
    'authorizationStateWaitOtherDeviceConfirmation' ||
    'authorizationStateWaitRegistration' ||
    'authorizationStateWaitEmailAddress' ||
    'authorizationStateWaitEmailCode' => true,
    _ => false,
  };

  // ============================================ channel checks (13-b)

  final _checks = StreamController<ChannelCheck>.broadcast();

  /// The supergroup of [chatId], known after the first `getChat`.
  int? _supergroupId;
  var _recheckGen = 0;

  @override
  Stream<ChannelCheck> get channelChecks => _checks.stream;

  /// SYNC-13-b: `getChat` (type, auto-delete, protected content) and
  /// `getSupergroup` (the account's status and rights in it, its public
  /// names), after a look at the server ([freshLook]).
  ///
  /// A look the server did not answer — no network, a `FLOOD_WAIT` — fails
  /// the check: what TDLib remembers may be out of date. A look refused
  /// for any other reason does not: an account removed from the channel
  /// or a channel deleted is refused the search (live run of 20.12.2026,
  /// test servers: `400 Can't access the chat`), and what TDLib remembers
  /// then says so — no rights (review A of PR 125, B1).
  @override
  Future<ChannelCheck> checkChannel() async {
    try {
      await freshLook();
    } on NetworkError {
      rethrow;
    } on FloodWait {
      rethrow;
    } on ChannelException {
      // Refused: the answer is in what TDLib remembers.
    }
    return _remembered();
  }

  /// The check by what TDLib remembers, without a look at the server:
  /// enough after an update, which is itself fresh (M2 of the same review).
  Future<ChannelCheck> _remembered() async {
    final chat = await _call({'@type': 'getChat', 'chat_id': chatId});
    final type = chat['type'] as TdObject?;
    if (type == null || type['@type'] != 'chatTypeSupergroup') {
      return channelCheckOf(chat, null);
    }
    final id = type['supergroup_id'] as int;
    _supergroupId = id;
    final sg = await _call({'@type': 'getSupergroup', 'supergroup_id': id});
    return channelCheckOf(chat, sg);
  }

  /// The look in flight, and the one that follows it.
  Future<void>? _looking;
  Future<void>? _nextLook;

  /// SYNC-13-b, SYNC-13-d: one request the server answers with the channel
  /// as it is now, so TDLib learns public names changed in another app.
  ///
  /// Live record of 20.12.2026 (test servers, TDLib 1.8.71, a second
  /// session of the same account sets and clears the name): the server
  /// tells the other session nothing, with the option `online` or without
  /// it, and `getChat`, `getSupergroup`, `getSupergroupFullInfo` (younger
  /// than a minute), `getChatMember` and `closeChat` + `openChat` answer
  /// with the old names from TDLib's memory; so does `getChatHistory` once
  /// the newest message is in memory. TDLib takes the names from any server
  /// answer that carries the channel and then sends `updateSupergroup`
  /// before that answer: a search without a filter always goes to the
  /// server, and so does every send.
  ///
  /// A caller that finds a look in flight does not share it — it may have
  /// been answered before the change the caller is after — but waits for
  /// it and shares one look sent after it with every caller that came
  /// meanwhile: at most one look follows (M5 of the same review).
  Future<void> freshLook() {
    final running = _looking;
    if (running == null) return _looking = _look();
    return _nextLook ??= running.then((_) {}, onError: (Object _) {}).then((_) {
      _nextLook = null;
      return _looking = _look();
    });
  }

  Future<void> _look() {
    late final Future<void> look;
    return look =
        _call({
          '@type': 'searchChatMessages',
          'chat_id': chatId,
          'query': '',
          'from_message_id': 0,
          'offset': 0,
          'limit': 1,
        }).then((_) {}).whenComplete(() {
          if (identical(_looking, look)) _looking = null;
        });
  }

  /// What the chat and its supergroup say, as a [ChannelCheck]. In a
  /// channel `can_edit_messages` also pins (td_api.tl).
  static ChannelCheck channelCheckOf(TdObject chat, TdObject? supergroup) {
    // SYNC-13-d: public while it has an active public name (the editable
    // one or a collectible one); disabled names and invite links do not
    // count. No `usernames` field: no names.
    final isChannel =
        supergroup != null &&
        (supergroup['is_channel'] ?? false) as bool &&
        !((supergroup['is_forum'] ?? false) as bool);
    final status = supergroup?['status'] as TdObject?;
    final owner = status?['@type'] == 'chatMemberStatusCreator';
    final rights = status?['@type'] == 'chatMemberStatusAdministrator'
        ? (status!['rights'] as Map?) ?? const <String, Object?>{}
        : const <String, Object?>{};
    bool right(String name) => owner || (rights[name] ?? false) == true;
    return ChannelCheck(
      isChannel: isChannel,
      autoDeleteSeconds: (chat['message_auto_delete_time'] ?? 0) as int,
      protectedContent: (chat['has_protected_content'] ?? false) as bool,
      isPublic: isPublicSupergroup(supergroup),
      canPost: right('can_post_messages'),
      canEdit: right('can_edit_messages'),
      canDelete: right('can_delete_messages'),
      canPin: right('can_edit_messages'),
      isOwner: owner,
    );
  }

  /// SYNC-13-d: [supergroup] has at least one active public name.
  static bool isPublicSupergroup(TdObject? supergroup) {
    final names = supergroup?['usernames'] as TdObject?;
    return ((names?['active_usernames'] as List?) ?? const []).isNotEmpty;
  }

  Future<ChannelCheck> Function(Future<ChannelCheck> Function())? _checkPacer;

  @override
  set checkPacer(
    Future<ChannelCheck> Function(Future<ChannelCheck> Function() check)? pacer,
  ) => _checkPacer = pacer;

  /// A change of the chat's settings or of the account's rights: checked
  /// again by what TDLib remembers (two requests it answers itself). The
  /// update is fresh, so no look at the server is needed (SYNC-13-b).
  void _recheck() {
    if (_closed) return;
    // Only the newest of overlapping re-checks is told (review of PR 2).
    final gen = ++_recheckGen;
    // SYNC-13-f: through the profile's scheduler when it gave one.
    final pacer = _checkPacer;
    (pacer == null ? _remembered() : pacer(_remembered)).then(
      (c) {
        if (gen == _recheckGen && !_checks.isClosed) _checks.add(c);
      },
      onError: (Object _) {
        // No network: the next update or opening checks again.
      },
    );
  }

  void _onUpdate(TdObject u) {
    switch (u['@type']) {
      case 'updateChatMessageAutoDeleteTime' || 'updateChatHasProtectedContent':
        if (u['chat_id'] == chatId) _recheck();
      case 'updateSupergroup':
        final id = (u['supergroup'] as TdObject?)?['id'];
        if (id != null && id == _supergroupId) _recheck();
      case 'updateConnectionState':
        if (!_offline.isClosed) _offline.add(offline);
      case 'updateFreezeState':
        if (!_signals.isClosed) _signals.add(freezeSignalOf(u));
      case 'updateAuthorizationState':
        if (sessionEndedBy(u['authorization_state'] as TdObject) &&
            !_signals.isClosed) {
          _signals.add(const AccountSignal(AccountStatus.sessionEnded));
        }
      case 'updateNewMessage':
        final m = u['message'] as TdObject;
        // Own sends in flight arrive here with a temporary id: skip them.
        if (m['chat_id'] == chatId && m['sending_state'] == null) {
          _new.add(entryOf(m));
        }
      case 'updateMessageSendSucceeded' || 'updateMessageSendFailed':
        final old = u['old_message_id'] as int;
        final waiter = _sending.remove(old);
        if (waiter != null) {
          waiter.complete(u);
        } else {
          // An outcome before its waiter; outcomes nobody waits for (a
          // message TDLib re-sent after a restart) must not pile up: the
          // host re-sends unconfirmed records itself (SYNC-4.1-d).
          if (_early.length >= 256) _early.remove(_early.keys.first);
          _early[old] = u;
        }
    }
  }

  Future<TdObject> _call(TdObject request) async {
    if (_closed) throw const NetworkError('backend closed');
    try {
      return await client.send(request);
    } on TdError catch (e) {
      throw channelErrorOf(e);
    } on StateError catch (e) {
      throw NetworkError(e.message);
    }
  }

  /// Waits for the server to confirm a message sent with temporary id
  /// [tempId]; returns the final message.
  Future<TdObject> _awaitSent(TdObject temp) async {
    if (temp['sending_state'] == null) return temp; // Already final.
    final tempId = temp['id'] as int;
    final early = _early.remove(tempId);
    final u = early ?? await (_sending[tempId] = Completer()).future;
    if (u['@type'] == 'updateMessageSendSucceeded') {
      return u['message'] as TdObject;
    }
    // 1.8.71: `error`; older builds: `error_code` / `error_message`.
    final error = u['error'] as TdObject?;
    final code = (error?['code'] ?? u['error_code'] ?? 0) as int;
    final message = (error?['message'] ?? u['error_message'] ?? '') as String;
    throw channelErrorOf(TdError(code, message, 'sendMessage'));
  }

  static TdObject _text(String text) => {
    '@type': 'formattedText',
    'text': text,
    'entities': <Object>[],
  };

  Future<SentMessage> _send(TdObject content) async {
    final temp = await _call({
      '@type': 'sendMessage',
      'chat_id': chatId,
      'input_message_content': content,
    });
    final m = await _awaitSent(temp);
    return SentMessage(m['id'] as int, m['date'] as int);
  }

  /// Runs [body] with a fresh folder in [tempDir] for one file named
  /// [fileName] (TDLib takes the document name from the file name).
  Future<T> _withTempFile<T>(
    String fileName,
    Future<T> Function(File file) body,
  ) async {
    if (fileName.contains('/') || fileName.contains(r'\')) {
      throw ArgumentError.value(fileName, 'fileName', 'must be a plain name');
    }
    final dir = Directory(
      '${tempDir.path}${Platform.pathSeparator}'
      '${_random.nextInt(1 << 32).toRadixString(16)}'
      '${_random.nextInt(1 << 32).toRadixString(16)}',
    );
    await dir.create(recursive: true);
    try {
      return await body(File('${dir.path}${Platform.pathSeparator}$fileName'));
    } finally {
      await _remove(dir);
    }
  }

  /// TDLib 1.8.71: the file and its options sit in an `inputDocument`
  /// (an `inputFileLocal` right in `document` is read as an empty
  /// `inputDocument`: «InputFile is not specified»). Checked against
  /// `td_api.tl` in the tests (test/backend/td_schema.dart).
  static TdObject _document(File file, String? caption) => {
    '@type': 'inputMessageDocument',
    'document': {
      '@type': 'inputDocument',
      'document': {'@type': 'inputFileLocal', 'path': file.path},
      'disable_content_type_detection': true,
    },
    if (caption != null) 'caption': _text(caption),
  };

  @override
  Future<SentMessage> sendText(String text) => _send({
    '@type': 'inputMessageText',
    'text': _text(text),
    'link_preview_options': {
      '@type': 'linkPreviewOptions',
      'is_disabled': true,
    },
  });

  @override
  Future<SentMessage> sendPart(
    String fileName,
    int length,
    Stream<List<int>> bytes, {
    required Future<String> Function() caption,
  }) => _withTempFile(fileName, (file) async {
    final sink = file.openWrite();
    var written = 0;
    try {
      await for (final chunk in bytes) {
        written += chunk.length;
        sink.add(chunk);
      }
    } finally {
      await sink.close();
    }
    if (written != length) {
      throw StateError('part stream gave $written bytes, expected $length');
    }
    return _send(_document(file, await caption()));
  });

  @override
  Future<SentMessage> sendDocumentMessage(
    String fileName,
    Uint8List bytes, {
    String? caption,
  }) => _withTempFile(fileName, (file) async {
    await file.writeAsBytes(bytes, flush: true);
    return _send(_document(file, caption));
  });

  @override
  Future<int> sendDocument(
    String fileName,
    Uint8List bytes, {
    String? caption,
  }) async => (await sendDocumentMessage(fileName, bytes, caption: caption)).id;

  @override
  Future<void> replaceDocument(
    int msgId,
    String fileName,
    Uint8List bytes, {
    String? caption,
  }) => _withTempFile(fileName, (file) async {
    await file.writeAsBytes(bytes, flush: true);
    await _call({
      '@type': 'editMessageMedia',
      'chat_id': chatId,
      'message_id': msgId,
      'input_message_content': _document(file, caption),
    });
  });

  @override
  Future<void> editCaption(int msgId, String caption) => _call({
    '@type': 'editMessageCaption',
    'chat_id': chatId,
    'message_id': msgId,
    'caption': _text(caption),
  });

  @override
  Future<void> setPinned(int msgId, {required bool pinned}) => _call(
    pinned
        ? {
            '@type': 'pinChatMessage',
            'chat_id': chatId,
            'message_id': msgId,
            'disable_notification': true,
            'only_for_self': false,
          }
        : {'@type': 'unpinChatMessage', 'chat_id': chatId, 'message_id': msgId},
  );

  @override
  Future<List<int>> pinnedMessages() async {
    final ids = <int>{};
    var from = 0;
    while (true) {
      final found = await _call({
        '@type': 'searchChatMessages',
        'chat_id': chatId,
        'query': '',
        'from_message_id': from,
        'offset': 0,
        'limit': StorageChannel.batch,
        'filter': {'@type': 'searchMessagesFilterPinned'},
      });
      for (final m in (found['messages'] as List).cast<TdObject>()) {
        ids.add(m['id'] as int);
      }
      final next = (found['next_from_message_id'] ?? 0) as int;
      if (next == 0 || next == from) break;
      from = next;
    }
    return ids.toList()..sort();
  }

  @override
  Future<List<ChannelEntry?>> getMessages(List<int> ids) async {
    _checkBatch(ids);
    if (ids.isEmpty) return const [];
    final r = await _call({
      '@type': 'getMessages',
      'chat_id': chatId,
      'message_ids': ids,
    });
    return [
      for (final m in (r['messages'] as List))
        m == null ? null : entryOf(m as TdObject),
    ];
  }

  @override
  Future<List<ChannelEntry>> history({
    int afterId = 0,
    int limit = StorageChannel.batch,
  }) async {
    if (limit <= 0) return const [];
    // getChatHistory reads backwards from `from_message_id`; a negative
    // offset adds newer messages. From id 1 (older than any message) it
    // gives the oldest ones. TDLib may answer with fewer messages than
    // exist, so an empty page is retried while the channel has newer ones.
    //
    // TDLib takes only a valid message id there (MessageId::is_valid,
    // «Invalid value of parameter from_message_id specified»), and
    // [afterId] may be any number: start from the server id at or below
    // it (low 20 bits cleared); the filter below drops what is not newer.
    final newer = min(limit, StorageChannel.batch - 1);
    final server = afterId & ~((1 << 20) - 1);
    for (var attempt = 0; attempt < 3; attempt++) {
      final r = await _call({
        '@type': 'getChatHistory',
        'chat_id': chatId,
        'from_message_id': server <= 0 ? 1 : server,
        'offset': -newer,
        'limit': newer + 1,
        'only_local': false,
      });
      final page = [
        for (final m in (r['messages'] as List).cast<TdObject>())
          if ((m['id'] as int) > afterId) entryOf(m),
      ]..sort((a, b) => a.id.compareTo(b.id));
      if (page.isNotEmpty) return page.take(limit).toList();
      if (await topMessageId() <= afterId) return const [];
    }
    // The channel has newer messages but TDLib gave none: an empty page
    // would read as «caught up» and let own records go out before the
    // channel is read (SYNC-4.1-e). Retryable instead.
    throw const NetworkError('history page not available yet');
  }

  @override
  Future<void> deleteMessages(List<int> ids) async {
    _checkBatch(ids);
    if (ids.isEmpty) return;
    await _call({
      '@type': 'deleteMessages',
      'chat_id': chatId,
      'message_ids': ids,
      'revoke': true,
    });
  }

  /// The document file of a fresh copy of [msgId].
  Future<TdObject> _file(int msgId) async {
    final m = await _call({
      '@type': 'getMessage',
      'chat_id': chatId,
      'message_id': msgId,
    });
    final content = m['content'] as TdObject;
    if (content['@type'] != 'messageDocument') {
      throw const ChannelNotFound('message has no document');
    }
    return (content['document'] as TdObject)['document'] as TdObject;
  }

  @override
  Future<int> documentSize(int msgId) async =>
      (await _file(msgId))['size'] as int;

  @override
  Future<Uint8List> readRange(int msgId, int offset, int length) async {
    if (length == 0) return Uint8List(0);
    for (var attempt = 0; ; attempt++) {
      final file = await _file(msgId);
      final fileId = file['id'] as int;
      try {
        await client.send({
          '@type': 'downloadFile',
          'file_id': fileId,
          'priority': 16,
          'offset': offset,
          'limit': length,
          'synchronous': true,
        });
        final part = await client.send({
          '@type': 'readFilePart',
          'file_id': fileId,
          'offset': offset,
          'count': length,
        });
        final data = base64.decode(part['data'] as String);
        if (data.length != length) {
          throw NetworkError('short read: ${data.length} of $length');
        }
        return data;
      } on TdError catch (e) {
        if (attempt == 0 && isFileReferenceExpired(e)) continue;
        throw channelErrorOf(e);
      } on StateError catch (e) {
        throw NetworkError(e.message);
      }
    }
  }

  @override
  Future<Uint8List> downloadDocument(int msgId) async =>
      readRange(msgId, 0, await documentSize(msgId));

  /// SYNC-7.3-e: after this the next `downloadFile` of the document goes
  /// to the server. `deleteFile` removes a copy TDLib downloaded. For a
  /// document this client has just uploaded TDLib keeps no copy: `local`
  /// names the upload's source in [tempDir], which [sendPart] has already
  /// deleted, `can_be_deleted` is false and `deleteFile` changes nothing;
  /// `downloadFile` then finds no file at that path and asks the server
  /// (live check 20.12.2026, docs/LIVE_TESTS.md). So the copy counts as
  /// gone only when no file is left at the path TDLib names: a file still
  /// there would be read with no request, and that is an error here.
  @override
  Future<void> forgetLocalCopy(int msgId) async {
    final file = await _file(msgId);
    try {
      await client.send({'@type': 'deleteFile', 'file_id': file['id'] as int});
    } on TdError catch (e) {
      throw channelErrorOf(e);
    } on StateError catch (e) {
      throw NetworkError(e.message);
    }
    if (localCopyLeft(await _file(msgId))) {
      throw const NetworkError('the local copy of the document is not dropped');
    }
  }

  /// Whether a file is left at the path `file.local` names (SYNC-7.3-e).
  static bool localCopyLeft(TdObject file) {
    final local = file['local'] as TdObject?;
    final path = local?['path'] as String? ?? '';
    return path.isNotEmpty && File(path).existsSync();
  }

  @override
  Future<List<int>> copyMessages(List<int> ids, int toChatId) async {
    _checkBatch(ids);
    if (ids.isEmpty) return const [];
    final r = await _call({
      '@type': 'forwardMessages',
      'chat_id': toChatId,
      'from_chat_id': chatId,
      'message_ids': ids,
      'send_copy': true,
      'remove_caption': false,
    });
    final temps = (r['messages'] as List).cast<TdObject?>();
    if (temps.any((m) => m == null)) {
      throw const ChannelNotFound('a message could not be copied');
    }
    return [for (final m in temps) (await _awaitSent(m!))['id'] as int];
  }

  @override
  Future<String> createInviteLink() async {
    final r = await _call({
      '@type': 'createChatInviteLink',
      'chat_id': chatId,
      'name': '',
      'expiration_date': 0,
      'member_limit': 0,
      'creates_join_request': false,
    });
    return r['invite_link'] as String;
  }

  @override
  Future<List<AccountSession>> activeSessions() async {
    final r = await _call({'@type': 'getActiveSessions'});
    return [
      for (final s in (r['sessions'] as List).cast<TdObject>())
        AccountSession(
          id: int.parse('${s['id']}'),
          applicationName: (s['application_name'] ?? '') as String,
          deviceModel: (s['device_model'] ?? '') as String,
          platform: (s['platform'] ?? '') as String,
          isCurrent: (s['is_current'] ?? false) as bool,
          lastActiveDate: (s['last_active_date'] ?? 0) as int,
        ),
    ];
  }

  @override
  Future<void> terminateSession(int sessionId) =>
      _call({'@type': 'terminateSession', 'session_id': sessionId});

  @override
  Stream<ChannelEntry> get newMessages => _new.stream;

  @override
  Future<int> topMessageId() async {
    final chat = await _call({'@type': 'getChat', 'chat_id': chatId});
    final last = chat['last_message'] as TdObject?;
    return last == null ? 0 : last['id'] as int;
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    if (_opened && !client.isClosed) {
      try {
        await client.send({'@type': 'closeChat', 'chat_id': chatId});
      } on Object {
        // Closing anyway.
      }
    }
    _closed = true;
    await _updates.cancel();
    for (final c in _sending.values) {
      c.completeError(const NetworkError('backend closed'));
    }
    _sending.clear();
    await _new.close();
    await _signals.close();
    await _offline.close();
    await _checks.close();
    if (ownsClient) await client.close();
  }

  static void _checkBatch(List<int> ids) {
    if (ids.length > StorageChannel.batch) {
      throw ArgumentError('at most ${StorageChannel.batch} ids at once');
    }
  }

  /// TDLib message contents that are Telegram service messages of a
  /// channel and hold nothing of the user (review of PR 64, finding В2):
  /// a new channel holds `messageSupergroupChatCreate`; a title, photo,
  /// auto-delete timer, theme or background change, and a pin, add one
  /// each. Only these set [ChannelEntry.service]; every other type (a
  /// photo, a video, a voice note, a poll, a sticker, `messageUnsupported`,
  /// a type of a newer TDLib) counts as content of the user.
  static const serviceContents = {
    'messageSupergroupChatCreate',
    'messageChatChangeTitle',
    'messageChatChangePhoto',
    'messageChatDeletePhoto',
    'messagePinMessage',
    'messageChatSetMessageAutoDeleteTime',
    'messageChatSetTheme',
    'messageChatSetBackground',
  };

  /// A TDLib `message` as a [ChannelEntry].
  static ChannelEntry entryOf(TdObject m) {
    final content = m['content'] as TdObject;
    final type = content['@type'];
    String? text, fileName, caption;
    switch (type) {
      case 'messageText':
        text = (content['text'] as TdObject)['text'] as String;
      case 'messageDocument':
        fileName = (content['document'] as TdObject)['file_name'] as String;
        final c = content['caption'] as TdObject?;
        final t = c?['text'] as String?;
        caption = (t == null || t.isEmpty) ? null : t;
    }
    return ChannelEntry(
      id: m['id'] as int,
      date: m['date'] as int,
      text: text,
      fileName: fileName,
      caption: caption,
      pinned: (m['is_pinned'] ?? false) as bool,
      service: serviceContents.contains(type),
    );
  }
}

/// Creates the storage channel (`createNewSupergroupChat`, `is_channel`),
/// used only by `init`. Returns its `chat_id`.
Future<int> createStorageChannel(TdClient client, String title) async {
  try {
    final chat = await client.send({
      '@type': 'createNewSupergroupChat',
      'title': title,
      'is_forum': false,
      'is_channel': true,
      'description': '',
      'message_auto_delete_time': 0,
      'for_import': false,
    });
    return chat['id'] as int;
  } on TdError catch (e) {
    throw channelErrorOf(e);
  }
}
