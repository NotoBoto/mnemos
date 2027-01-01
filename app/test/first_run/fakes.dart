// A Telegram session for the wizard's tests: login, channels in memory.

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/first_run/telegram_session.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';

class FakeSession implements TelegramSession {
  FakeSession(this.channels);
  final Map<int, InMemoryChannelBackend> channels;
  final _steps = StreamController<LoginStep>.broadcast();
  @override
  LoginStep step = const LoginPhone();
  bool restricted = false;
  int created = 0;
  bool closed = false;
  bool loggedOut = false;
  int ttl = 180;
  final deleted = <int>[];
  List<FoundChannel> found = [];

  void emit(LoginStep s) {
    step = s;
    _steps.add(s);
  }

  @override
  Stream<LoginStep> get steps => _steps.stream;
  int phoneCalls = 0;

  /// Holds the answer to [submitPhone] until completed.
  Completer<void>? phoneGate;

  @override
  Future<void> submitPhone(String phone) async {
    phoneCalls++;
    lastPhone = phone;
    // TDLib takes a number again on the code step and after «no account».
    if (step is! LoginPhone &&
        step is! LoginCode &&
        step is! LoginNeedsRegistration) {
      throw const LoginProblem(LoginProblemKind.other, code: '400');
    }
    final p = phoneProblem;
    phoneProblem = null;
    if (p != null) throw p;
    await phoneGate?.future;
    emit(
      LoginCode(
        delivery: CodeDelivery.sms,
        length: 5,
        phone: phone,
        next: codeNext,
        timeoutSeconds: codeTimeout,
      ),
    );
  }

  String? lastPhone;

  /// The next [submitPhone] is refused so.
  LoginProblem? phoneProblem;

  /// The code step: the other way and its timeout.
  CodeDelivery? codeNext;
  int codeTimeout = 0;
  int codeCalls = 0;
  int resends = 0;

  /// The next [submitCode] is refused so.
  LoginProblem? codeProblem;

  @override
  Future<void> submitCode(String code) async {
    codeCalls++;
    final p = codeProblem;
    codeProblem = null;
    if (p != null) throw p;
    emit(const LoginReady(777));
  }

  @override
  Future<void> submitPassword(String password) async {}
  @override
  Future<void> resendCode() async => resends++;
  @override
  Future<void> requestQr() async => emit(const LoginQr('tg://login?token=x'));

  @override
  Future<void> retry() async {}

  /// As the real session: only while the login is ready (the cast of
  /// `_TdlibSession.userId`).
  @override
  int get userId =>
      step is LoginReady ? 777 : throw StateError('userId outside LoginReady');
  @override
  bool get testDc => true;

  /// [security] fails (Telegram did not answer).
  bool failSecurity = false;

  @override
  Future<AccountSecurity> security() async {
    if (failSecurity) throw const NetworkError('offline');
    return AccountSecurity(ttlDays: ttl, hasPassword: false);
  }

  @override
  Future<int> lengthenTtl({int current = 0}) async =>
      ttl = lengthenTo < current ? current : lengthenTo;

  /// What Telegram accepts (365 when it refuses 730).
  int lengthenTo = 730;

  /// Holds [findChannels] until completed.
  Completer<void>? findGate;

  /// How many searches were asked for.
  int finds = 0;

  /// The next [findChannels] fails so (a search cut short: В6).
  Object? findFails;

  @override
  Future<List<FoundChannel>> findChannels() async {
    finds++;
    await findGate?.future;
    final f = findFails;
    findFails = null;
    if (f != null) throw f;
    return found;
  }

  @override
  Future<void> deleteUnfinished(FoundChannel c) async => deleted.add(c.chatId);

  /// What [checkForNewStorage] says of a channel (SYNC-13-a); absent: an
  /// empty private one with the settings of [found].
  final newStorageChecks = <int, NewStorageCheck?>{};

  /// Channels asked by [checkForNewStorage], in order.
  final newStorageAsked = <int>[];

  @override
  Future<NewStorageCheck?> checkForNewStorage(int chatId) async {
    newStorageAsked.add(chatId);
    if (newStorageChecks.containsKey(chatId)) return newStorageChecks[chatId];
    final c = found.where((c) => c.chatId == chatId).firstOrNull;
    if (c == null) return null;
    return NewStorageCheck(check: c.check, isPublic: false, isEmpty: true);
  }

  /// Channels deleted by «Начать заново» or a silent recreation.
  final deletedStorages = <int>[];

  /// The next [deleteStorage] deletes the channel, but its answer is lost
  /// (review of PR 64, minor 2).
  bool loseDeleteAnswer = false;

  /// Chats deleted in Telegram: [channel] says [ChannelNotFound].
  final gone = <int>{};

  /// The next `deleteChat` itself fails so, the channel kept (minor 2).
  Object? deleteChatFails;

  /// As `StorageFinder.isChatGone`: the chat itself, never a message.
  @override
  Future<bool> isChatGone(int chatId) async =>
      gone.contains(chatId) && !channels.containsKey(chatId);

  /// As `StorageFinder.deleteStorage` (review of PR 64, minor 11): the
  /// owner only, and right before the deletion EVERY `keys.bin` copy of
  /// the channel, pinned and in the history, readable with `pw_unset`. A
  /// channel with messages of the user (or [keepChannel]) is kept: only
  /// the messages of Mnemos go (owner's decision 5б), with the real
  /// [deleteStorageMessages].
  @override
  Future<StorageDeletion> deleteStorage(
    FoundChannel c, {
    Future<void> Function()? beforeDelete,
    bool keepChannel = false,
  }) async {
    if (gone.contains(c.chatId) && !channels.containsKey(c.chatId)) {
      throw const ChannelNotFound('Chat not found');
    }
    if (!c.isOwner) throw StateError('not the owner');
    final ch = channels[c.chatId];
    final keep = ch != null && (keepChannel || await holdsUserMessages(ch));
    final verified = ch == null ? null : await unsetKeysCopies(ch);
    if (ch != null && verified == null) {
      throw StateError('a keys.bin copy has a password or cannot be read');
    }
    await beforeDelete?.call();
    if (keep) {
      await deleteStorageMessages(ch, verified: verified!);
      keptStorages.add(c.chatId);
      return StorageDeletion.messages;
    }
    final f = deleteChatFails;
    deleteChatFails = null;
    if (f != null) throw f;
    deletedStorages.add(c.chatId);
    channels.remove(c.chatId);
    gone.add(c.chatId);
    found = [
      for (final f in found)
        if (f.chatId != c.chatId) f,
    ];
    if (loseDeleteAnswer) {
      loseDeleteAnswer = false;
      throw const NetworkError('the answer was lost');
    }
    return StorageDeletion.channel;
  }

  /// Channels whose messages of Mnemos [deleteStorage] deleted, kept.
  final keptStorages = <int>[];

  /// Calls of [finishStorageDeletion].
  final finished = <int>[];

  @override
  Future<bool> finishStorageDeletion(int chatId) async {
    finished.add(chatId);
    if (gone.contains(chatId) && !channels.containsKey(chatId)) {
      throw const ChannelNotFound('Chat not found');
    }
    final ch = channels[chatId];
    if (ch == null) throw StateError('not the owner');
    return finishMnemosDeletion(ch);
  }

  @override
  Future<int> createChannel() async {
    if (restricted) throw const AccountRestricted(RestrictionKind.spam);
    created++;
    final id = -200 - created + 1;
    channels[id] = InMemoryChannelBackend(chatId: id);
    return id;
  }

  @override
  Future<ChannelBackend> channel(int chatId) async {
    final f = failChannel;
    if (f != null) throw f;
    if (gone.contains(chatId) && !channels.containsKey(chatId)) {
      throw const ChannelNotFound('Chat not found');
    }
    // A channel the test did not fill: an empty one.
    return channels.putIfAbsent(
      chatId,
      () => InMemoryChannelBackend(chatId: chatId),
    );
  }

  /// Thrown by [channel] (after [createChannel]).
  Object? failChannel;
  @override
  Future<void> close({bool logOut = false}) async {
    closed = true;
    loggedOut = logOut;
  }

  /// What [logOut] answers: false as Telegram unreachable.
  bool logOutWorks = true;
  int logOuts = 0;

  @override
  Future<bool> logOut({Duration timeout = const Duration(seconds: 10)}) async {
    logOuts++;
    closed = true;
    loggedOut = logOutWorks;
    return logOutWorks;
  }
}

class FakeSessions implements TelegramSessions {
  FakeSessions(this.session);
  final FakeSession session;
  String? dir;
  int starts = 0;

  /// Clients started after the first while it is logged in: one more
  /// storage's own client each (4d-2), logged in by their own login.
  final extras = <FakeSession>[];

  /// Folders of the further clients.
  final extraDirs = <String>[];

  /// The next further client fails to start so.
  Object? extraStartFails;

  /// Holds the start of a further client until completed.
  Completer<void>? extraGate;

  @override
  Future<TelegramSession> start(String dir, Uint8List dbKey) async {
    starts++;
    expect(dbKey, hasLength(32));
    if (session.step is LoginReady && !session.closed) {
      await extraGate?.future;
      final fail = extraStartFails;
      extraStartFails = null;
      if (fail != null) throw fail;
      final e = FakeSession(session.channels);
      extras.add(e);
      extraDirs.add(dir);
      return e;
    }
    this.dir = dir;
    return session;
  }
}

/// Telegram of a new process for [cleanupOrphans] (stage 3 review, В8):
/// every session it starts is at [step]; its logout answers [logOutWorks].
class OrphanSessions implements TelegramSessions {
  OrphanSessions({this.step = const LoginReady(777), this.logOutWorks = true});
  LoginStep step;
  bool logOutWorks;

  /// The TDLib folders started, in order.
  final dirs = <String>[];
  final sessions = <FakeSession>[];

  /// Sessions logged out of Telegram.
  int get loggedOut => sessions.where((s) => s.loggedOut).length;

  @override
  Future<TelegramSession> start(String dir, Uint8List dbKey) async {
    expect(dbKey, hasLength(32));
    dirs.add(dir);
    final s = FakeSession({})
      ..step = step
      ..logOutWorks = logOutWorks;
    sessions.add(s);
    return s;
  }
}
