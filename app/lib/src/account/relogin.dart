// «Сеанс завершён в Telegram · Войти снова» (requirements 8.4, «Сеанс
// завершён после входа»; question 4 of the product review, «а»): the
// profile whose Telegram session was ended elsewhere logs in again with
// the wizard's login screen, into the same profile — its keys and database
// stay, no storage is looked for or made. Another account is refused: its
// session ends, the profile does not change.

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';

import '../core/profile_keys.dart';
import '../core/profiles.dart';
import '../first_run/first_run.dart' show LoginFlow, LoginMethod;
import '../first_run/telegram_session.dart';

enum ReloginStage {
  /// The profile's client closes, the new one starts.
  starting,

  /// The login screen.
  login,

  /// Logged in: the session is checked and handed over.
  working,

  /// The same account: the profile opens again with this session.
  done,
}

final class Relogin extends ChangeNotifier implements LoginFlow {
  Relogin({
    required this.record,
    required this.telegram,
    required this.keys,
    required this.supportDir,
    this.desktop = false,
    this.beforeStart,
  });

  final ProfileRecord record;
  final TelegramSessions telegram;
  final ProfileKeyStore keys;

  /// `<support>`: the profile's TDLib folder is
  /// `<support>/profiles/<id>/tdlib`, the same its opener uses.
  final String supportDir;
  final bool desktop;

  /// Closes the profile first: one TDLib client per folder (rule 31).
  final Future<void> Function()? beforeStart;

  ReloginStage stage = ReloginStage.starting;

  /// The last login was another Telegram account: refused, its session
  /// ended (requirements 8.4).
  bool otherAccount = false;

  /// The login could not start (the TDLib key or client): «Повторить».
  bool failed = false;

  @override
  bool busy = false;

  @override
  LoginMethod? loginMethod;

  @override
  bool changingPhone = false;

  TelegramSession? _session;
  StreamSubscription<LoginStep>? _steps;
  bool _disposed = false;

  @override
  TelegramSession? get session => _session;

  @override
  List<LoginMethod> get loginMethods => desktop
      ? const [LoginMethod.qr, LoginMethod.phone]
      : const [LoginMethod.phone, LoginMethod.qr];

  @override
  void chooseLogin(LoginMethod? m) {
    if (busy) return;
    loginMethod = m;
    changingPhone = false;
    otherAccount = false;
    notifyListeners();
  }

  @override
  void changePhone({bool on = true}) {
    if (busy) return;
    changingPhone = on;
    notifyListeners();
  }

  String get _dir {
    final sep = Platform.pathSeparator;
    return '$supportDir${sep}profiles$sep${record.id}${sep}tdlib';
  }

  /// Closes the profile ([beforeStart]) and starts the login.
  Future<void> start() => _guarded(() async {
    await beforeStart?.call();
    await _begin();
  });

  /// «Повторить» after [failed].
  Future<void> retry() => start();

  /// The start, restart or check that runs now; [shutdown] waits for it.
  Future<void>? _work;

  Future<void> _guarded(Future<void> Function() f) {
    if (busy || _disposed) return Future.value();
    final w = _run(f);
    _work = w;
    return w;
  }

  Future<void> _run(Future<void> Function() f) async {
    busy = true;
    failed = false;
    notifyListeners();
    try {
      await f();
    } on Object catch (e) {
      debugPrint('relogin: ${e.runtimeType}');
      failed = true;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> _begin() async {
    if (_disposed) return;
    stage = ReloginStage.starting;
    loginMethod = null;
    changingPhone = false;
    final key = await keys.tdlibKey(record.id);
    final TelegramSession s;
    try {
      s = await telegram.start(_dir, key);
    } finally {
      key.fillRange(0, key.length, 0);
    }
    if (_disposed) {
      await s.close();
      return;
    }
    _session = s;
    stage = ReloginStage.login;
    _steps = s.steps.listen(_onStep);
    // A saved session that answers at once (it was not ended after all).
    // Checked inside this run, so [busy] and [shutdown] cover it (review
    // of this branch, recheck).
    if (s.step case final LoginReady ready) await _checkLogin(ready);
  }

  void _onStep(LoginStep step) {
    if (step is! LoginPhone) changingPhone = false;
    if (step is LoginReady) {
      unawaited(_loggedIn(step));
      return;
    }
    notifyListeners();
  }

  Future<void> _loggedIn(LoginReady r) {
    final w = _checkLogin(r);
    _work = w;
    return w;
  }

  Future<void> _checkLogin(LoginReady r) async {
    final s = _session;
    if (s == null || stage != ReloginStage.login) return;
    stage = ReloginStage.working;
    final nested = busy;
    busy = true;
    notifyListeners();
    await _steps?.cancel();
    _steps = null;
    _session = null;
    try {
      if (r.userId == record.userId) {
        // The session stays in the folder: the profile opens with it.
        await s.close();
        otherAccount = false;
        stage = ReloginStage.done;
      } else {
        // Requirements 8.4: «Это другой аккаунт Telegram» — its session
        // ends, the profile is not changed; the login starts again.
        try {
          await s.logOut();
        } on Object {
          // Its client never stays open (rule 31).
          await s.close().catchError((Object _) {});
          rethrow;
        }
        otherAccount = true;
        await _begin();
      }
    } on Object catch (e) {
      debugPrint('relogin: ${e.runtimeType}');
      failed = true;
    } finally {
      // Inside a start or restart ([_run]), that run ends it.
      if (!nested) busy = false;
      notifyListeners();
    }
  }

  @override
  Future<void> restart() => _guarded(() async {
    final s = _session;
    _session = null;
    await _steps?.cancel();
    _steps = null;
    await s?.close();
    await _begin();
  });

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  Future<void>? _shutdown;

  /// Leaving the screen: the work in flight ends, then an unfinished login
  /// closes without a logout (no account was logged in on it). Done once
  /// its client is closed: only then may the profile open in the folder
  /// again (rule 31; review of this branch, 1).
  Future<void> shutdown() => _shutdown ??= _close();

  Future<void> _close() async {
    _disposed = true;
    await _steps?.cancel();
    _steps = null;
    try {
      await _work;
    } on Object {
      // Said already.
    }
    final s = _session;
    _session = null;
    if (s != null) await s.close().catchError((Object _) {});
  }

  @override
  void dispose() {
    unawaited(shutdown());
    super.dispose();
  }
}
