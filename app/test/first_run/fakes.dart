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
  Future<void> requestQr() async => emit(LoginQr('tg://login?token=$qrToken'));

  /// The token of this session's QR link.
  String qrToken = 'x';

  /// Links confirmed by this session ([confirmQr]).
  final confirmed = <String>[];

  /// Called by [confirmQr] (the sessions wire it to the other client).
  void Function(String link)? onConfirm;

  /// The next [confirmQr] is refused so.
  Object? confirmProblem;

  @override
  Future<void> confirmQr(String link) async {
    final p = confirmProblem;
    confirmProblem = null;
    if (p != null) throw p;
    confirmed.add(link);
    onConfirm?.call(link);
  }

  @override
  Future<void> retry() async {}
  @override
  int get userId => 777;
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

  @override
  Future<List<FoundChannel>> findChannels() async {
    await findGate?.future;
    return found;
  }

  @override
  Future<void> deleteUnfinished(FoundChannel c) async => deleted.add(c.chatId);
  @override
  Future<int> createChannel() async {
    if (restricted) throw const AccountRestricted(RestrictionKind.spam);
    created++;
    channels[-200] = InMemoryChannelBackend(chatId: -200);
    return -200;
  }

  @override
  Future<ChannelBackend> channel(int chatId) async {
    final f = failChannel;
    if (f != null) throw f;
    return channels[chatId]!;
  }

  /// Thrown by [channel] (after [createChannel]).
  Object? failChannel;
  @override
  Future<void> close({bool logOut = false}) async {
    closed = true;
    loggedOut = logOut;
  }
}

class FakeSessions implements TelegramSessions {
  FakeSessions(this.session) {
    session.onConfirm = _confirm;
  }
  final FakeSession session;
  String? dir;
  int starts = 0;

  /// Clients started after the first while it is logged in: one more
  /// storage's own client each (4d-2), logged in when [session] confirms
  /// its QR link.
  final extras = <FakeSession>[];

  /// The next further client's login ends so instead of [LoginReady].
  LoginStep? extraEnds;

  /// Folders of the further clients.
  final extraDirs = <String>[];

  void _confirm(String link) {
    for (final e in extras) {
      if (link.endsWith('=${e.qrToken}')) {
        final end = extraEnds;
        extraEnds = null;
        e.emit(end ?? const LoginReady(777));
      }
    }
  }

  /// Holds the start of a further client until completed.
  Completer<void>? extraGate;

  @override
  Future<TelegramSession> start(String dir, Uint8List dbKey) async {
    starts++;
    expect(dbKey, hasLength(32));
    if (session.step is LoginReady && !session.closed) {
      await extraGate?.future;
      final e = FakeSession(session.channels)
        ..qrToken = 'extra${extras.length}';
      extras.add(e);
      extraDirs.add(dir);
      return e;
    }
    this.dir = dir;
    return session;
  }
}
