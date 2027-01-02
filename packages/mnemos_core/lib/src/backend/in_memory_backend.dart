/// A channel in memory (docs/ARCHITECTURE.md, section 2): growing message
/// ids with gaps, server dates, pins, deleted messages and scripted faults
/// (`FLOOD_WAIT`, broken connections, latency). Used by every core test and
/// by the command-line demonstration without network.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import '../sync/engine.dart' show ChannelMessage;
import 'account_status.dart';
import 'channel_backend.dart';
import 'channel_check.dart';
import 'channel_errors.dart';
import 'storage_channel.dart';

/// A scripted failure: the next [times] calls of operation [op] (any
/// operation when null) fail with [error].
final class _Fault {
  _Fault(this.error, this.op, this.times);
  final ChannelException error;
  final String? op;
  int times;
}

class InMemoryChannelBackend
    implements
        ChannelBackend,
        AccountSessions,
        AccountStatusSource,
        ChannelCheckSource {
  InMemoryChannelBackend({Random? random, this.chatId = -1001})
    : rnd = random ?? Random(1);

  /// Source of id gaps (and of test data in subclasses).
  final Random rnd;

  /// Chat id of this channel (for [copyMessages] between channels).
  final int chatId;

  /// Every message, ascending by id.
  final List<ChannelMessage> messages = [];

  /// Document contents by message id.
  final Map<int, Uint8List> documents = {};
  final Set<int> pinned = {};

  /// Every message id deleted through [deleteMessages] (for assertions).
  final List<int> deleted = [];

  /// Other channels reachable by [copyMessages], by chat id.
  final Map<int, InMemoryChannelBackend> peers = {};

  /// Telegram server clock (seconds). Every message gets a later date.
  int clock = 1765700000;

  /// Simulated latency of every request; [sleep] waits it out.
  Duration latency = Duration.zero;
  Future<void> Function(Duration) sleep = Future<void>.delayed;

  /// While false, every request fails with [NetworkError] (no connection).
  bool online = true;

  /// Whether posted messages reach [newMessages] (tests: a device that
  /// misses the live stream and reads history only).
  bool liveEvents = true;

  /// Bytes sent and received through documents (for traffic tests).
  int bytesSent = 0;
  int bytesReceived = 0;

  /// Number of requests per operation name.
  final Map<String, int> calls = {};

  /// Reads of the history from its start (`history` with `afterId` 0):
  /// a whole-channel scan begins with one.
  int fullReads = 0;

  final List<_Fault> _faults = [];
  final StreamController<ChannelEntry> _new = StreamController.broadcast(
    sync: true,
  );
  bool _closed = false;

  /// The largest id ever issued (a channel kept on disk restores it, so
  /// ids are never reused after a deletion).
  int lastId = 0;

  int get top => messages.isEmpty ? 0 : messages.last.id;

  ChannelMessage? byId(int id) {
    // Binary search: ids ascend.
    var lo = 0, hi = messages.length - 1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      final m = messages[mid];
      if (m.id == id) return m;
      if (m.id < id) {
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    return null;
  }

  /// Makes the next [times] calls of [op] (`sendText`, `sendPart`,
  /// `sendDocument`, `download`, `readRange`, `history`, `getMessages`,
  /// `delete`, …; any when null) fail with [error].
  void injectFailure(ChannelException error, {String? op, int times = 1}) =>
      _faults.add(_Fault(error, op, times));

  /// Drops every failure still waiting (the network is back).
  void clearFailures() => _faults.clear();

  /// Ids of Telegram service messages ([ChannelEntry.service]).
  final Set<int> serviceMessages = {};

  /// Posts a message at once, as another device or the server would.
  /// Delivered to [newMessages] when [online]. [service]: a Telegram
  /// service message ("channel created", a pin); by default a message
  /// without text, file and caption is one. `service: false` without them
  /// is a photo, a video, a poll… of the user (review of PR 64, В2).
  int post(
    String? text, {
    int advance = 1,
    String? fileName,
    String? caption,
    Uint8List? bytes,
    bool? service,
  }) {
    clock += advance;
    // Ids grow, not always by one, and are never reused after a deletion.
    final id = (lastId > top ? lastId : top) + 1 + rnd.nextInt(3);
    lastId = id;
    final m = ChannelMessage(
      id: id,
      date: clock,
      text: text,
      fileName: fileName,
      caption: caption,
    );
    messages.add(m);
    if (bytes != null) documents[id] = bytes;
    if (service ?? (text == null && fileName == null && caption == null)) {
      serviceMessages.add(id);
    }
    if (online && liveEvents && !_closed) _new.add(_entry(m));
    return id;
  }

  /// Removes a message as if someone deleted it by hand (not in [deleted]).
  void deleteExternally(int id) {
    messages.removeWhere((m) => m.id == id);
    documents.remove(id);
    pinned.remove(id);
    serviceMessages.remove(id);
  }

  ChannelEntry _entry(ChannelMessage m) => ChannelEntry(
    id: m.id,
    date: m.date,
    text: m.text,
    fileName: m.fileName,
    caption: m.caption == '' ? null : m.caption, // as Telegram gives it
    pinned: pinned.contains(m.id),
    service: serviceMessages.contains(m.id),
  );

  // ------------------------------------------- account state (SYNC-13-c)

  /// Operations Telegram refuses to a restricted account: every write.
  static const writeOps = {
    'sendText',
    'sendPart',
    'sendDocument',
    'replaceDocument',
    'editCaption',
    'pin',
    'delete',
    'copy',
    'invite',
  };

  /// The account restriction in force (null: none). Shared by [reopen].
  RestrictionKind? restriction;

  /// The account was deleted or the session ended: every request fails.
  bool accountGone = false;
  bool sessionEnded = false;

  final StreamController<AccountSignal> _signals = StreamController.broadcast(
    sync: true,
  );

  @override
  Stream<AccountSignal> get accountSignals => _signals.stream;

  /// Telegram restricts the account: writes fail with [AccountRestricted],
  /// reads go on. With [signal] (a freeze) the client is also told so
  /// without a request, as TDLib does with `updateFreezeState`.
  void restrict(
    RestrictionKind kind, {
    bool signal = false,
    String? appealLink,
  }) {
    restriction = kind;
    if (signal) {
      _signals.add(
        AccountSignal(
          kind == RestrictionKind.frozen
              ? AccountStatus.frozen
              : AccountStatus.spam,
          appealLink: appealLink,
        ),
      );
    }
  }

  /// Telegram lifts the restriction; with [signal], says so on its own
  /// (a lifted freeze).
  void lift({bool signal = false}) {
    restriction = null;
    if (signal) _signals.add(const AccountSignal(AccountStatus.ok));
  }

  /// The session is closed or revoked (signalled, like TDLib's
  /// `authorizationStateLoggingOut`).
  void endSession() {
    sessionEnded = true;
    _signals.add(const AccountSignal(AccountStatus.sessionEnded));
  }

  /// The account is banned or deleted.
  void deleteAccount() => accountGone = true;

  // ============================================ channel checks (13-b)

  /// What Telegram says about the channel (SYNC-13-b). Shared by [reopen].
  ChannelCheck check = ChannelCheck.fine;

  final StreamController<ChannelCheck> _checks = StreamController.broadcast(
    sync: true,
  );

  @override
  Stream<ChannelCheck> get channelChecks => _checks.stream;

  /// While set, [checkChannel] answers only after it completes (tests of
  /// writes racing the first check).
  Future<void>? checkGate;

  @override
  Future<ChannelCheck> checkChannel() async {
    await _request('checkChannel');
    await checkGate;
    return check;
  }

  /// The owner changes the channel's settings or the account's rights;
  /// with [signal] the client is told (like TDLib's `updateChat…`).
  void setCheck(ChannelCheck c, {bool signal = true}) {
    check = c;
    if (signal) _checks.add(c);
  }

  /// Latency, connection and scripted faults of one request.
  Future<void> _request(String op) async {
    calls[op] = (calls[op] ?? 0) + 1;
    if (_closed) throw const ChannelError(0, 'closed');
    if (latency > Duration.zero) await sleep(latency);
    if (!online) throw const NetworkError('offline');
    if (accountGone) throw const AccountGone('USER_DEACTIVATED_BAN');
    if (sessionEnded) throw const SessionEnded('AUTH_KEY_UNREGISTERED');
    final r = restriction;
    if (r != null && writeOps.contains(op)) {
      throw AccountRestricted(
        r,
        r == RestrictionKind.spam ? 'USER_RESTRICTED' : 'FROZEN_METHOD_INVALID',
      );
    }
    for (final f in _faults) {
      if (f.op == null || f.op == op) {
        if (--f.times <= 0) _faults.remove(f);
        throw f.error;
      }
    }
  }

  // ------------------------------------------------------- StorageChannel

  @override
  Future<int> sendDocument(
    String fileName,
    Uint8List bytes, {
    String? caption,
  }) async => (await sendDocumentMessage(fileName, bytes, caption: caption)).id;

  @override
  Future<SentMessage> sendDocumentMessage(
    String fileName,
    Uint8List bytes, {
    String? caption,
  }) async {
    await _request('sendDocument');
    bytesSent += bytes.length;
    final id = post(null, fileName: fileName, caption: caption, bytes: bytes);
    return SentMessage(id, clock);
  }

  /// Test hook: changes what a download returns (a damaged transfer).
  Uint8List Function(int msgId, Uint8List bytes)? onDownload;

  Uint8List _document(int msgId) {
    final b = documents[msgId];
    if (b == null || byId(msgId) == null) {
      throw const ChannelNotFound('no document');
    }
    return b;
  }

  @override
  Future<void> forgetLocalCopy(int msgId) async {
    await _request('forget');
    forgotten.add(msgId);
  }

  /// Messages whose local copy was dropped ([forgetLocalCopy]), in order:
  /// this backend keeps no local copies, tests read the calls here.
  final List<int> forgotten = [];

  @override
  Future<Uint8List> downloadDocument(int msgId) async {
    await _request('download');
    final b = _document(msgId);
    bytesReceived += b.length;
    final hook = onDownload;
    return hook == null ? b : hook(msgId, Uint8List.fromList(b));
  }

  @override
  Future<void> editCaption(int msgId, String caption) async {
    await _request('editCaption');
    final i = messages.indexWhere((m) => m.id == msgId);
    if (i < 0) throw const ChannelNotFound('no message');
    final m = messages[i];
    messages[i] = ChannelMessage(
      id: m.id,
      date: m.date,
      text: m.text,
      fileName: m.fileName,
      caption: caption,
    );
  }

  @override
  Future<void> setPinned(int msgId, {required bool pinned}) async {
    await _request('pin');
    if (!check.canPin) throw const ChannelError(400, 'CHAT_ADMIN_REQUIRED');
    if (pinned) {
      if (byId(msgId) == null) throw const ChannelNotFound('no message');
      this.pinned.add(msgId);
    } else {
      this.pinned.remove(msgId);
    }
  }

  @override
  Future<List<int>> pinnedMessages() async {
    await _request('pinned');
    return [
      for (final m in messages)
        if (pinned.contains(m.id)) m.id,
    ];
  }

  @override
  Future<List<ChannelEntry?>> getMessages(List<int> ids) async {
    if (ids.length > StorageChannel.batch) throw StateError('batch too big');
    await _request('getMessages');
    return [
      for (final id in ids)
        if (byId(id) case final m?) _entry(m) else null,
    ];
  }

  @override
  Future<List<ChannelEntry>> history({
    int afterId = 0,
    int limit = StorageChannel.batch,
  }) async {
    await _request('history');
    if (afterId == 0) fullReads++;
    return [
      for (final m in messages.where((m) => m.id > afterId).take(limit))
        _entry(m),
    ];
  }

  @override
  Future<void> deleteMessages(List<int> ids) async {
    if (ids.length > StorageChannel.batch) throw StateError('batch too big');
    await _request('delete');
    for (final id in ids) {
      if (messages.any((m) => m.id == id)) deleted.add(id);
      deleteExternally(id);
    }
  }

  // ------------------------------------------------------- ChannelBackend

  @override
  Future<SentMessage> sendText(String text) async {
    await _request('sendText');
    final id = post(text);
    return SentMessage(id, clock);
  }

  @override
  Future<SentMessage> sendPart(
    String fileName,
    int length,
    Stream<List<int>> bytes, {
    required Future<String> Function() caption,
  }) async {
    final b = BytesBuilder(copy: false);
    await for (final piece in bytes) {
      b.add(piece);
      if (b.length > length) throw ArgumentError('part longer than $length');
    }
    if (b.length != length) throw ArgumentError('part shorter than $length');
    final text = await caption();
    await _request('sendPart');
    final data = b.takeBytes();
    bytesSent += data.length;
    final id = post(null, fileName: fileName, caption: text, bytes: data);
    return SentMessage(id, clock);
  }

  @override
  Future<void> replaceDocument(
    int msgId,
    String fileName,
    Uint8List bytes, {
    String? caption,
  }) async {
    await _request('replaceDocument');
    final i = messages.indexWhere((m) => m.id == msgId);
    if (i < 0 || !documents.containsKey(msgId)) {
      throw const ChannelNotFound('no document');
    }
    final m = messages[i];
    messages[i] = ChannelMessage(
      id: m.id,
      date: m.date,
      fileName: fileName,
      caption: caption ?? m.caption,
    );
    documents[msgId] = bytes;
    bytesSent += bytes.length;
  }

  @override
  Future<int> documentSize(int msgId) async {
    await _request('documentSize');
    return _document(msgId).length;
  }

  @override
  Future<Uint8List> readRange(int msgId, int offset, int length) async {
    await _request('readRange');
    final b = _document(msgId);
    if (offset < 0 || length < 0 || offset + length > b.length) {
      throw RangeError('range outside the document');
    }
    bytesReceived += length;
    final out = Uint8List.sublistView(b, offset, offset + length);
    final hook = onDownload;
    return hook == null ? Uint8List.fromList(out) : hook(msgId, out);
  }

  @override
  Future<List<int>> copyMessages(List<int> ids, int toChatId) async {
    await _request('copy');
    final to = peers[toChatId];
    if (to == null) throw const ChannelNotFound('no such chat');
    return [
      for (final id in ids)
        if (byId(id) case final m?)
          to.post(
            m.text,
            fileName: m.fileName,
            caption: m.caption,
            bytes: documents[id],
          )
        else
          throw const ChannelNotFound('no message'),
    ];
  }

  @override
  Future<String> createInviteLink() async {
    await _request('invite');
    return 'https://t.me/+memory${chatId.abs()}';
  }

  /// Telegram sessions of the account (7.5); [terminated] records ends.
  final List<AccountSession> sessions = [];
  final List<int> terminated = [];

  @override
  Future<List<AccountSession>> activeSessions() async {
    await _request('sessions');
    return List.of(sessions);
  }

  @override
  Future<void> terminateSession(int sessionId) async {
    await _request('terminateSession');
    final before = sessions.length;
    sessions.removeWhere((s) => s.id == sessionId);
    if (sessions.length == before) throw const ChannelNotFound('no session');
    terminated.add(sessionId);
  }

  @override
  Stream<ChannelEntry> get newMessages => _new.stream;

  @override
  Future<int> topMessageId() async {
    await _request('top');
    return top;
  }

  @override
  Future<void> close() async {
    _closed = true;
    await _new.close();
    await _signals.close();
    await _checks.close();
  }

  /// Opens the channel again after [close] (a new client in the same
  /// process: the messages stay).
  InMemoryChannelBackend reopen() {
    final b = InMemoryChannelBackend(random: rnd, chatId: chatId)
      ..clock = clock
      ..lastId = lastId
      ..restriction = restriction
      ..accountGone = accountGone
      ..check = check;
    b.messages.addAll(messages);
    b.documents.addAll(documents);
    b.pinned.addAll(pinned);
    b.serviceMessages.addAll(serviceMessages);
    return b;
  }
}
