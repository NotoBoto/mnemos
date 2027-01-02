/// Account restrictions of one profile (SYNC-13-c; MNEMOS_REQUIREMENTS.md
/// 3.9; docs/ARCHITECTURE.md, section 4).
///
/// The profile talks to its backend only through [AccountGuard]. While
/// Telegram restricts the account, writes are refused on the device,
/// without a request; reads go on. One write is let through as a probe
/// at most once per [AccountGuard.recheck], and only when the profile
/// would write anyway: the guard has no timers of its own (INVARIANTS.md
/// #31, #32).
library;

import 'dart:async';
import 'dart:typed_data';

import '../backend/account_status.dart';
import '../backend/channel_backend.dart';
import '../backend/channel_check.dart';
import '../backend/channel_errors.dart';
import '../backend/storage_channel.dart';

/// Default of `restriction_recheck_hours` (requirements, section 9,
/// category 7).
const defaultRestrictionRecheck = Duration(hours: 6);

final class AccountGuard implements ChannelBackend {
  AccountGuard(
    this.inner, {
    required this.nowMs,
    this._recheck = defaultRestrictionRecheck,
  });

  final ChannelBackend inner;
  final int Function() nowMs;

  /// How long after the last probe the next one may go (setting
  /// `restriction_recheck_hours`); never less than [minRecheck].
  Duration get recheck => _recheck < minRecheck ? minRecheck : _recheck;
  set recheck(Duration d) => _recheck = d;
  Duration _recheck;

  /// Telegram is never probed more often than this, whatever is asked.
  static const minRecheck = Duration(hours: 1);

  /// Called after [status] changed (with the status before), and after a
  /// probe time was stored ([onSaved]): the profile stores [toMap] locally.
  void Function(AccountStatus before)? onChanged;
  void Function()? onSaved;

  AccountStatus _status = AccountStatus.ok;
  String? _appealLink;
  int _probeAtMs = 0;
  bool _probing = false;
  StreamSubscription<AccountSignal>? _signals;

  AccountStatus get status => _status;

  /// Link of the appeal Telegram gave with a freeze (shown, never logged).
  String? get appealLink => _appealLink;

  /// When the restriction was seen or last probed (ms), 0 when never.
  int get probeAtMs => _probeAtMs;

  /// A probe may go now: the account is restricted, nothing is probing
  /// and [recheck] has passed since the last one.
  bool get probeDue =>
      _status.restricted &&
      !_probing &&
      nowMs() - _probeAtMs >= recheck.inMilliseconds;

  /// A write may be tried now: the channel is fit (SYNC-13-b) and the
  /// account is fine, or a probe is due.
  bool get mayWrite =>
      !channelHeld && (_status == AccountStatus.ok || probeDue);

  /// Writes wait: the account is not fine or the channel is unfit.
  bool get writesHeld => _status != AccountStatus.ok || channelHeld;

  /// The error a write refused on the device gets: the account's problem
  /// first, then the channel's ([ChannelUnfit]).
  ChannelException heldError() => _status == AccountStatus.ok && channelHeld
      ? ChannelUnfit(_check.problems)
      : accountHeldError();

  /// The error of the account's own state.
  AccountProblem accountHeldError() => switch (_status) {
    AccountStatus.gone => const AccountGone('held'),
    AccountStatus.sessionEnded => const SessionEnded('held'),
    AccountStatus.frozen => const AccountRestricted(
      RestrictionKind.frozen,
      'held',
      true,
    ),
    _ => const AccountRestricted(RestrictionKind.spam, 'held', true),
  };

  // ============================================================ state

  /// The local record (`sync_state`, SYNC-13-c): never in the channel.
  Map<String, Object?> toMap() => {
    's': _status.name,
    'p': _probeAtMs,
    'l': ?_appealLink,
  };

  /// Restores [toMap]. A gone account or an ended session is not kept: a
  /// profile opened again runs on a new session (SYNC-13-c).
  /// Damaged data reads as "fine" (the next write asks Telegram once); a
  /// probe time in the future (a clock set back) counts as now.
  void restore(Object? saved) {
    if (saved is! Map) return;
    final s = AccountStatus.values
        .where((v) => v.name == saved['s'])
        .firstOrNull;
    if (s == null || !s.restricted) return;
    final p = saved['p'];
    final l = saved['l'];
    final now = nowMs();
    _status = s;
    _probeAtMs = p is int ? (p > now ? now : p) : now;
    _appealLink = s == AccountStatus.frozen && l is String ? l : null;
  }

  // ==================================================== channel (13-b)

  ChannelCheck _check = ChannelCheck.fine;
  StreamSubscription<ChannelCheck>? _checks;

  /// The backend can check its channel, and no check has answered yet:
  /// the next write asks first (review of 3b PR 2: records left from the
  /// last session must not go out before the check).
  late var _unchecked = _source != null;

  /// Generation of checks: an answer to an older request does not
  /// overwrite a newer state (review of 3b PR 2).
  var _gen = 0;

  /// Called after the channel problems changed.
  void Function()? onChannelChanged;

  /// Called once, when the first check after opening found the channel
  /// as it was assumed (fit, owned): no change, so no [onChannelChanged],
  /// yet the state is now confirmed (SYNC-13-e, review A of PR 106).
  void Function()? onChannelConfirmed;

  /// A check has answered since opening (SYNC-13-e).
  bool get channelChecked => !_unchecked;

  /// The last check of the channel (SYNC-13-b). Every opening checks
  /// again; until that check answers, this is the last answer of the
  /// process before ([restoreCheck]) when it held writes, shown to the
  /// user, and the first write checks before it is sent.
  ChannelCheck get channelCheck => _check;
  List<ChannelProblem> get channelProblems => _check.problems;

  /// SYNC-13-b: writes wait until the channel is fixed. A check of the
  /// process before does not decide it: until a check of this opening has
  /// answered, a write asks first ([_ensureChecked]).
  bool get channelHeld => !_unchecked && _check.holdsWrites;

  /// When a check asked with [checkChannel] — one that looks at the
  /// server — last answered (ms), null before the first.
  int? get lookedAtMs => _lookedAtMs;
  int? _lookedAtMs;

  /// Called after a check answered, changed or not: the host stores it.
  void Function()? onChannelAnswered;

  /// The local record of the last check (SYNC-13-b; never in the channel):
  /// flags and the auto-delete time, no ids and no names.
  Map<String, Object?> checkToMap() => {
    'c': _check.isChannel,
    'a': _check.autoDeleteSeconds,
    'r': _check.protectedContent,
    'u': _check.isPublic,
    'p': _check.canPost,
    'e': _check.canEdit,
    'd': _check.canDelete,
    'n': _check.canPin,
    'o': _check.isOwner,
  };

  /// Restores [checkToMap] at an opening, before the first check: a
  /// channel last seen unfit is shown as unfit until a check of this
  /// opening answers (review A of PR 125, M4: without network the red
  /// banner of a public channel was gone after a restart). The channel
  /// stays unchecked: nothing is written before a check answers, and only
  /// such an answer replaces what is restored here. A record that held no
  /// writes or is damaged restores nothing. True: a problem is restored.
  bool restoreCheck(Object? saved) {
    if (_source == null || !_unchecked || saved is! Map) return false;
    bool? flag(String k) => switch (saved[k]) {
      final bool b => b,
      _ => null,
    };
    final a = saved['a'];
    final flags = [for (final k in 'crupedno'.split('')) flag(k)];
    if (a is! int || a < 0 || flags.contains(null)) return false;
    final c = ChannelCheck(
      isChannel: flags[0]!,
      protectedContent: flags[1]!,
      isPublic: flags[2]!,
      canPost: flags[3]!,
      canEdit: flags[4]!,
      canDelete: flags[5]!,
      canPin: flags[6]!,
      isOwner: flags[7]!,
      autoDeleteSeconds: a,
    );
    if (!c.holdsWrites) return false;
    _check = c;
    _restored = true;
    return true;
  }

  /// [_check] is what [restoreCheck] put there, not an answer.
  var _restored = false;

  ChannelCheckSource? get _source {
    final Object b = inner;
    return b is ChannelCheckSource ? b : null;
  }

  // =================================================== a new client (13-g)

  /// Which client of [inner] answers: grows with [reopened].
  int get client => _client;
  var _client = 0;

  /// The journal was not read to its end since [reopened] (SYNC-4.1-e).
  var _behind = false;

  /// The Telegram client of [inner] was closed and a new one opens: as at
  /// an opening, no write goes out before a check of the new client has
  /// answered (SYNC-13-b, SYNC-13-g), and no journal record before the
  /// journal is read to its end ([readToEnd]). What the last check found
  /// stays on screen until then. Called before anything asks the new client.
  void reopened() {
    _client++;
    _behind = true;
    _gen++;
    _lookedAtMs = null;
    if (_source == null) return;
    _unchecked = true;
    // Problems shown until now are told again by the first answer: a mere
    // [onChannelConfirmed] says «fit».
    _restored = _check.problems.isNotEmpty;
  }

  /// The reader of the journal got the empty page after its last message
  /// from client [from]. False: a new client opened meanwhile, read again.
  bool readToEnd(int from) {
    if (from != _client) return false;
    _behind = false;
    return true;
  }

  /// Asks the backend for a check now and follows its changes, if it can
  /// check its channel. Errors leave the channel unchecked: the next write
  /// asks again (no timers, INVARIANTS.md #31).
  Future<void> checkChannel() => _ask();

  /// [checkChannel]; returns the error for good the client open now gave
  /// (it is closed, INVARIANTS.md #31), null for any other outcome.
  Future<ChannelError?> _ask() async {
    final src = _source;
    if (src == null) return null;
    _checks ??= src.channelChecks.listen((c) {
      // A result by an update reads what the client remembers, without
      // asking the server: it is no answered check (SYNC-13-b; review A of
      // PR 125, N1). The check that asks reads the same memory after it.
      if (_unchecked) return;
      _gen++;
      _setCheck(c);
    }, onError: (Object _) {});
    final gen = ++_gen;
    final from = _client;
    try {
      final c = await src.checkChannel();
      if (from != _client) return null; // the client before this one
      _lookedAtMs = nowMs();
      if (gen == _gen) _setCheck(c);
    } on FloodWait {
      rethrow; // the scheduler waits and asks again (SYNC-13-f)
    } on ChannelError catch (e) {
      // Of the client before: the write may ask the new one.
      if (from == _client) return e;
    } on Object {
      // A network error: the next write or update checks again.
    }
    return null;
  }

  /// Before a write: a channel never checked is checked now; if that
  /// fails, the write fails as a network error and is sent later. A closed
  /// client is no network error: the scheduler would repeat the write, with
  /// pauses, on a client nobody opens (INVARIANTS.md #31, #32).
  Future<void> _ensureChecked() async {
    if (!_unchecked) return;
    final e = await _ask();
    if (_unchecked) {
      throw e ?? const NetworkError('channel not checked yet');
    }
  }

  void _setCheck(ChannelCheck c) {
    final first = _unchecked;
    _unchecked = false;
    final before = _check;
    _check = c;
    final restored = _restored;
    _restored = false;
    onChannelAnswered?.call();
    final was = before.problems, now = c.problems;
    // The first answer after a restored check is always told: what was
    // shown until now was not an answer.
    if (!restored &&
        before.isOwner == c.isOwner &&
        was.length == now.length &&
        was.every(now.contains)) {
      if (first) onChannelConfirmed?.call();
      return;
    }
    onChannelChanged?.call();
  }

  /// Starts following the signals of the backend, if it has them.
  void listen() {
    final b = inner;
    if (b is AccountStatusSource && _signals == null) {
      _signals = (b as AccountStatusSource).accountSignals.listen(
        _onSignal,
        onError: (Object _) {},
      );
    }
  }

  void _onSignal(AccountSignal s) {
    switch (s.status) {
      case AccountStatus.ok:
        // Only a lifted freeze is signalled; a spam restriction is lifted
        // by a probe.
        if (_status == AccountStatus.frozen) _set(AccountStatus.ok);
      case AccountStatus.frozen:
        _set(AccountStatus.frozen, link: s.appealLink);
      case AccountStatus.spam:
        if (_status != AccountStatus.frozen) _set(AccountStatus.spam);
      case final other:
        _set(other);
    }
  }

  /// An account problem met outside the guard (a write into a mirror
  /// channel through another backend).
  void observe(AccountProblem e) => _observe(e);

  void _observe(AccountProblem e) {
    switch (e) {
      case AccountRestricted(kind: RestrictionKind.frozen):
        _set(AccountStatus.frozen, link: _appealLink);
      case AccountRestricted():
        // A spam answer while frozen does not lift the freeze.
        if (_status != AccountStatus.frozen) _set(AccountStatus.spam);
      case AccountGone():
        _set(AccountStatus.gone);
      case SessionEnded():
        _set(AccountStatus.sessionEnded);
    }
  }

  void _set(AccountStatus s, {String? link}) {
    final before = _status;
    // A dead session stays dead until the profile opens again (a late
    // answer of a request in flight does not reopen it).
    if (before.dead && !s.dead) return;
    if (s.restricted && !before.restricted) {
      // The refused request counts as the first probe.
      _probeAtMs = nowMs();
    }
    final newLink = s == AccountStatus.frozen ? link : null;
    if (s == before && newLink == _appealLink) return;
    _status = s;
    _appealLink = newLink;
    onChanged?.call(before);
  }

  // ========================================================== requests

  Future<T> _write<T>(Future<T> Function() call, {bool journal = false}) async {
    // No await between the last look and the request: the client may be a
    // new one after any of them.
    while (_unchecked) {
      await _ensureChecked();
    }
    if (journal && _behind) {
      throw const ChannelError(0, 'channel not read yet'); // SYNC-4.1-e
    }
    // SYNC-13-b: an unfit channel holds every write, without a probe.
    if (channelHeld) throw ChannelUnfit(_check.problems);
    if (_status != AccountStatus.ok) {
      if (!probeDue) throw accountHeldError();
      // SYNC-13-c: one probe; its time is stored before the request, so a
      // crash in the middle does not allow another one sooner.
      _probing = true;
      final before = _probeAtMs;
      _probeAtMs = nowMs();
      onSaved?.call();
      try {
        final r = await call();
        _set(AccountStatus.ok);
        return r;
      } on AccountProblem catch (e) {
        _observe(e);
        rethrow;
      } on FloodWait {
        _probeAtMs = before; // Telegram did not answer the question
        onSaved?.call();
        rethrow;
      } on NetworkError {
        _probeAtMs = before;
        onSaved?.call();
        rethrow;
      } on ChannelException {
        rethrow; // Telegram answered: the probe counts
      } catch (_) {
        // Failed on the device before Telegram answered (the file changed,
        // a temporary file): no probe.
        _probeAtMs = before;
        onSaved?.call();
        rethrow;
      } finally {
        _probing = false;
      }
    }
    try {
      return await call();
    } on AccountProblem catch (e) {
      _observe(e);
      rethrow;
    }
  }

  Future<T> _read<T>(Future<T> Function() call) async {
    if (_status.dead) throw accountHeldError();
    try {
      return await call();
    } on AccountProblem catch (e) {
      _observe(e);
      rethrow;
    }
  }

  // ------------------------------------------------------------ writes

  @override
  Future<SentMessage> sendText(String text) =>
      _write(() => inner.sendText(text), journal: true);

  @override
  Future<SentMessage> sendPart(
    String fileName,
    int length,
    Stream<List<int>> bytes, {
    required Future<String> Function() caption,
  }) => _write(() => inner.sendPart(fileName, length, bytes, caption: caption));

  @override
  Future<SentMessage> sendDocumentMessage(
    String fileName,
    Uint8List bytes, {
    String? caption,
  }) => _write(
    () => inner.sendDocumentMessage(fileName, bytes, caption: caption),
  );

  @override
  Future<int> sendDocument(
    String fileName,
    Uint8List bytes, {
    String? caption,
  }) => _write(() => inner.sendDocument(fileName, bytes, caption: caption));

  @override
  Future<void> replaceDocument(
    int msgId,
    String fileName,
    Uint8List bytes, {
    String? caption,
  }) => _write(
    () => inner.replaceDocument(msgId, fileName, bytes, caption: caption),
  );

  @override
  Future<void> editCaption(int msgId, String caption) =>
      _write(() => inner.editCaption(msgId, caption));

  @override
  Future<void> setPinned(int msgId, {required bool pinned}) async {
    // SYNC-13-b: without the right to pin, pinning is skipped (the history
    // is searched instead, CRYPTO-4.3-f); the interface warns.
    await _ensureChecked();
    if (!_check.canPin && !channelHeld) return;
    return _write(() => inner.setPinned(msgId, pinned: pinned));
  }

  @override
  Future<void> deleteMessages(List<int> ids) =>
      _write(() => inner.deleteMessages(ids));

  @override
  Future<List<int>> copyMessages(List<int> ids, int toChatId) =>
      _write(() => inner.copyMessages(ids, toChatId));

  @override
  Future<String> createInviteLink() => _write(inner.createInviteLink);

  // ------------------------------------------------------------- reads

  @override
  Future<Uint8List> downloadDocument(int msgId) =>
      _read(() => inner.downloadDocument(msgId));

  @override
  Future<void> forgetLocalCopy(int msgId) =>
      _read(() => inner.forgetLocalCopy(msgId));

  @override
  Future<List<int>> pinnedMessages() => _read(inner.pinnedMessages);

  @override
  Future<List<ChannelEntry?>> getMessages(List<int> ids) =>
      _read(() => inner.getMessages(ids));

  @override
  Future<List<ChannelEntry>> history({
    int afterId = 0,
    int limit = StorageChannel.batch,
  }) => _read(() => inner.history(afterId: afterId, limit: limit));

  @override
  Future<int> documentSize(int msgId) => _read(() => inner.documentSize(msgId));

  @override
  Future<Uint8List> readRange(int msgId, int offset, int length) =>
      _read(() => inner.readRange(msgId, offset, length));

  @override
  Future<int> topMessageId() => _read(inner.topMessageId);

  @override
  Stream<ChannelEntry> get newMessages => inner.newMessages;

  @override
  Future<void> close() async {
    await _signals?.cancel();
    _signals = null;
    await _checks?.cancel();
    _checks = null;
    await inner.close();
  }
}
