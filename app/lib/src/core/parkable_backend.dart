// The Telegram client of an open profile, closed while the app is in the
// background and opened again on return (requirements 3.7; INVARIANTS.md
// #31; docs/ARCHITECTURE.md, section 10, «Клиент TDLib в фоне»). The
// profile stays open over it: its database, keys and screens do not notice.

import 'dart:async';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';

/// Forwards a stream of the backend open now, as long as someone listens:
/// its first listener hears what the backend already knows (a freeze).
final class _Relay<T> {
  Stream<T>? _from;
  // ignore: cancel_subscriptions, cancelled in [_leave]
  StreamSubscription<T>? _sub;
  // ignore: close_sinks, lives as long as its backend
  late final _out = StreamController<T>.broadcast(
    onListen: _join,
    onCancel: _leave,
  );

  Stream<T> get stream => _out.stream;

  void _join() => _sub ??= _from?.listen(_out.add, onError: _out.addError);

  Future<void> _leave() async {
    final s = _sub;
    _sub = null;
    await s?.cancel();
  }

  void attach(Stream<T> from) {
    _from = from;
    if (_out.hasListener) _join();
  }

  Future<void> detach() {
    _from = null;
    return _leave();
  }
}

/// The backend the core gets. [park] closes the client, [wake] opens a new
/// one; one at a time, a new client never starts before the last one is
/// closed (one client per TDLib folder). [close] ends it in any state.
/// The profile hears of every new client ([ReopeningBackend]).
final class ParkableBackend
    implements
        ChannelBackend,
        AccountSessions,
        AccountStatusSource,
        ChannelCheckSource,
        PacedChannelChecks,
        ReopeningBackend {
  /// [first] is open; [reopen] opens another one on the same channel.
  ParkableBackend(
    ChannelBackend first,
    Future<ChannelBackend> Function() reopen,
  ) : _reopen = reopen,
      _open = Future.value(first) {
    _attach(first);
  }

  final Future<ChannelBackend> Function() _reopen;

  /// The backend of the last opening, null if it failed; asked only while
  /// not [parked]. Never an error: requests come from other error zones
  /// (the profile's tasks), where it would not arrive and they would hang.
  Future<ChannelBackend?> _open;

  /// The closing under way, or done.
  Future<void> _shut = Future.value();

  ChannelBackend? _now;
  bool _closed = false;

  /// [_reopen] runs.
  bool _opening = false;

  /// The client is closed, or closing.
  bool get parked => _parked;
  bool _parked = false;

  final _messages = _Relay<ChannelEntry>();
  final _signals = _Relay<AccountSignal>();
  final _checks = _Relay<ChannelCheck>();
  final _offline = _Relay<bool>();
  Future<ChannelCheck> Function(Future<ChannelCheck> Function() check)? _pacer;

  @override
  set onReopen(void Function()? heard) => _onReopen = heard;
  void Function()? _onReopen;

  void _attach(ChannelBackend b) {
    _now = b;
    if (b case final PacedChannelChecks p) p.checkPacer = _pacer;
    _messages.attach(b.newMessages);
    if (b case final AccountStatusSource s) _signals.attach(s.accountSignals);
    if (b case final ChannelCheckSource s) _checks.attach(s.channelChecks);
    if (b case final ConnectionSource s) _offline.attach(s.offlineChanges);
  }

  /// No connection: what runs now cannot go on (INVARIANTS.md #31).
  bool get offline => switch (_now) {
    final ConnectionSource s => s.offline,
    _ => false,
  };

  /// [offline] after each change of the connection.
  Stream<bool> get offlineChanges => _offline.stream;

  /// Closes the client. A request still running then, or made while it is
  /// closed, fails with a [ChannelError]: for good, the scheduler does not
  /// repeat it. What was not sent stays queued with its seq and goes out
  /// after the channel is read (SYNC-4.1-d, SYNC-4.1-e).
  Future<void> park() {
    if (_parked || _closed) return _shut;
    _parked = true;
    return _shutDown();
  }

  /// Opens a client again. Throws what the opening throws.
  Future<void> wake() {
    if (!_parked || _closed) return Future.value();
    _parked = false;
    final shut = _shut;
    final opened = shut.then((_) async {
      if (_parked || _closed) throw const ChannelError(0, 'parked again');
      _opening = true;
      try {
        // Once more on a passing failure (a busy file): the return should
        // not end in an error for it.
        final b = await _reopen().onError<Object>((e, s) {
          if (_parked || _closed) Error.throwWithStackTrace(e, s);
          return _reopen();
        });
        // Parked or closed meanwhile: that closing waits for this opening.
        _attach(b);
        return b;
      } finally {
        _opening = false;
      }
    });
    _open = opened.then<ChannelBackend?>((b) => b, onError: (_) => null);
    _onReopen?.call();
    return opened..ignore();
  }

  Future<void> _shutDown() {
    final before = _shut;
    final open = _open;
    return _shut = () async {
      await before;
      final b = await open;
      if (b == null) return; // It did not open: nothing to close.
      _now = null;
      await _messages.detach();
      await _signals.detach();
      await _checks.detach();
      await _offline.detach();
      await b.close();
    }();
  }

  /// Does not wait for an opening under way, [closed] does: no request runs
  /// on a client then, and the keys of a profile being locked are wiped
  /// after this (CRYPTO_SPEC.md, section 10), not a login later.
  @override
  Future<void> close() {
    if (!_closed) {
      _closed = true;
      if (!_parked) _shutDown();
    }
    if (!_opening) return _shut;
    _shut.ignore(); // told by [closed]
    return Future.value();
  }

  /// After [close]: no client is left, another one may open on the folder.
  Future<void> get closed => _shut;

  Future<T> _run<T>(Future<T> Function(ChannelBackend b) request) async {
    if (_parked || _closed) throw const ChannelError(0, 'client closed');
    final open = _open;
    final b = await open;
    if (b == null) throw const ChannelError(0, 'client not opened');
    if (_parked || _closed || !identical(open, _open)) {
      throw const ChannelError(0, 'client closed');
    }
    try {
      return await request(b);
    } on NetworkError {
      // Cut by the closing: not a connection to wait for.
      if (_parked || _closed || !identical(open, _open)) {
        throw const ChannelError(0, 'client closed');
      }
      rethrow;
    }
  }

  // ------------------------------------------------------ the same backend

  @override
  Stream<ChannelEntry> get newMessages => _messages.stream;
  @override
  Stream<AccountSignal> get accountSignals => _signals.stream;
  @override
  Stream<ChannelCheck> get channelChecks => _checks.stream;

  @override
  set checkPacer(
    Future<ChannelCheck> Function(Future<ChannelCheck> Function() check)? pacer,
  ) {
    _pacer = pacer;
    if (_now case final PacedChannelChecks p) p.checkPacer = pacer;
  }

  @override
  Future<ChannelCheck> checkChannel() =>
      _run((b) => (b as ChannelCheckSource).checkChannel());
  @override
  Future<List<AccountSession>> activeSessions() =>
      _run((b) => (b as AccountSessions).activeSessions());
  @override
  Future<void> terminateSession(int sessionId) =>
      _run((b) => (b as AccountSessions).terminateSession(sessionId));
  @override
  Future<SentMessage> sendText(String text) => _run((b) => b.sendText(text));
  @override
  Future<SentMessage> sendPart(
    String fileName,
    int length,
    Stream<List<int>> bytes, {
    required Future<String> Function() caption,
  }) => _run((b) => b.sendPart(fileName, length, bytes, caption: caption));
  @override
  Future<SentMessage> sendDocumentMessage(
    String fileName,
    Uint8List bytes, {
    String? caption,
  }) => _run((b) => b.sendDocumentMessage(fileName, bytes, caption: caption));
  @override
  Future<int> sendDocument(
    String fileName,
    Uint8List bytes, {
    String? caption,
  }) => _run((b) => b.sendDocument(fileName, bytes, caption: caption));
  @override
  Future<void> replaceDocument(
    int msgId,
    String fileName,
    Uint8List bytes, {
    String? caption,
  }) => _run(
    (inner) => inner.replaceDocument(msgId, fileName, bytes, caption: caption),
  );
  @override
  Future<Uint8List> downloadDocument(int msgId) =>
      _run((b) => b.downloadDocument(msgId));
  @override
  Future<void> forgetLocalCopy(int msgId) =>
      _run((b) => b.forgetLocalCopy(msgId));
  @override
  Future<int> documentSize(int msgId) => _run((b) => b.documentSize(msgId));
  @override
  Future<Uint8List> readRange(int msgId, int offset, int length) =>
      _run((b) => b.readRange(msgId, offset, length));
  @override
  Future<void> editCaption(int msgId, String caption) =>
      _run((b) => b.editCaption(msgId, caption));
  @override
  Future<void> setPinned(int msgId, {required bool pinned}) =>
      _run((b) => b.setPinned(msgId, pinned: pinned));
  @override
  Future<List<int>> pinnedMessages() => _run((b) => b.pinnedMessages());
  @override
  Future<List<ChannelEntry?>> getMessages(List<int> ids) =>
      _run((b) => b.getMessages(ids));
  @override
  Future<List<ChannelEntry>> history({
    int afterId = 0,
    int limit = StorageChannel.batch,
  }) => _run((b) => b.history(afterId: afterId, limit: limit));
  @override
  Future<void> deleteMessages(List<int> ids) =>
      _run((b) => b.deleteMessages(ids));
  @override
  Future<List<int>> copyMessages(List<int> ids, int toChatId) =>
      _run((b) => b.copyMessages(ids, toChatId));
  @override
  Future<String> createInviteLink() => _run((b) => b.createInviteLink());
  @override
  Future<int> topMessageId() => _run((b) => b.topMessageId());
}
