/// Logging in to Telegram from the app's first run (docs/ARCHITECTURE.md,
/// section 10, «Первый запуск»): a state machine over TDLib's
/// `authorizationState*`, driven by the screens. Codes and passwords are
/// typed by the user (INVARIANTS.md #22); nothing here stores or logs them.
library;

import 'dart:async';
import 'dart:io';

import 'package:mnemos_core/mnemos_core.dart' show NetworkError;

import '../backend/td_errors.dart';
import '../backend/tdlib_session.dart' show prepareTdlibFiles;
import '../client.dart';

/// Where the login is.
sealed class LoginStep {
  const LoginStep();
}

/// TDLib is starting (parameters sent, no question yet).
final class LoginStarting extends LoginStep {
  const LoginStarting();
}

/// The phone number is asked for (or a QR login can be asked for).
final class LoginPhone extends LoginStep {
  const LoginPhone();
}

/// How the code was sent.
enum CodeDelivery { telegram, sms, call, other }

/// The code is asked for.
final class LoginCode extends LoginStep {
  const LoginCode({
    required this.delivery,
    required this.length,
    this.next,
    this.timeoutSeconds = 0,
    this.phone = '',
    this.digits = true,
  });
  final CodeDelivery delivery;

  /// The code is digits; false: a word or a phrase sent by SMS (review of
  /// D4: typed as text, not sent by itself).
  final bool digits;

  /// The number the code went to, as Telegram has it: shown on the code
  /// step, so that a mistyped number is seen at once (live run 16.12.2026).
  /// Never in the diagnostic log.
  final String phone;

  /// 0: unknown.
  final int length;

  /// How [TelegramLogin.resendCode] would send it; null: no other way.
  final CodeDelivery? next;

  /// Seconds before the code can be sent the other way.
  final int timeoutSeconds;
}

/// The cloud password (2FA) is asked for.
final class LoginPassword extends LoginStep {
  const LoginPassword({this.hint = '', this.hasRecoveryEmail = false});
  final String hint;
  final bool hasRecoveryEmail;
}

/// The QR code to scan in another Telegram app ([link] is `tg://login?…`).
final class LoginQr extends LoginStep {
  const LoginQr(this.link);
  final String link;
}

/// The number has no account: Mnemos does not register accounts; the user
/// is asked to register in the official app.
final class LoginNeedsRegistration extends LoginStep {
  const LoginNeedsRegistration();
}

/// Telegram asks for an e-mail address or its code (a new login on some
/// accounts): Mnemos does not do it; the user finishes the login in the
/// official app once and tries again (review of PR 2).
final class LoginNeedsOfficialApp extends LoginStep {
  const LoginNeedsOfficialApp();
}

/// Logged in, but asking who the account is failed (no network): the
/// screen offers [TelegramLogin.retry] (review of PR 2).
final class LoginCheckFailed extends LoginStep {
  const LoginCheckFailed();
}

/// Logged in as [userId].
final class LoginReady extends LoginStep {
  const LoginReady(this.userId);
  final int userId;
}

/// Logged in as an account the build never works with
/// (`MNEMOS_NEVER_USER_IDS`): the client was closed and its local session
/// deleted at once (INVARIANTS.md #22).
final class LoginRefused extends LoginStep {
  const LoginRefused();
}

/// The session was ended in Telegram («Настройки → Устройства» on another
/// device) or the account logged out: the login starts over (8.4, «Сеанс
/// завершён в Telegram»). Not sent when the app itself logs out.
final class LoginEnded extends LoginStep {
  const LoginEnded();
}

/// TDLib closed (the app is quitting, or an unrecoverable error).
final class LoginClosed extends LoginStep {
  const LoginClosed();
}

/// What went wrong with an answer, in words the screens can show.
enum LoginProblemKind {
  phoneInvalid,
  codeInvalid,
  codeExpired,
  passwordInvalid,

  /// Too many attempts: [LoginProblem.waitSeconds].
  tooManyAttempts,
  phoneBanned,
  network,
  other,
}

final class LoginProblem implements Exception {
  const LoginProblem(this.kind, {this.waitSeconds = 0, this.code = ''});
  final LoginProblemKind kind;
  final int waitSeconds;

  /// The bare Telegram code for the diagnostic log (never the whole text).
  final String code;

  @override
  String toString() => 'LoginProblem(${kind.name}, $code)';
}

/// Turns a TDLib error of a login request into a [LoginProblem].
LoginProblem loginProblemOf(TdError e) {
  final m = e.message;
  final flood = floodWaitSeconds(e.code, m);
  if (flood != null) {
    return LoginProblem(
      LoginProblemKind.tooManyAttempts,
      waitSeconds: flood,
      code: 'FLOOD_WAIT',
    );
  }
  LoginProblem has(String code, LoginProblemKind kind) =>
      LoginProblem(kind, code: code);
  for (final (code, kind) in const [
    ('PHONE_NUMBER_INVALID', LoginProblemKind.phoneInvalid),
    ('PHONE_NUMBER_FLOOD', LoginProblemKind.tooManyAttempts),
    ('PHONE_NUMBER_BANNED', LoginProblemKind.phoneBanned),
    ('PHONE_CODE_INVALID', LoginProblemKind.codeInvalid),
    ('PHONE_CODE_EMPTY', LoginProblemKind.codeInvalid),
    ('PHONE_CODE_EXPIRED', LoginProblemKind.codeExpired),
    ('PASSWORD_HASH_INVALID', LoginProblemKind.passwordInvalid),
  ]) {
    if (m.contains(code)) return has(code, kind);
  }
  if (channelErrorOf(e) is NetworkError) {
    return has('NETWORK', LoginProblemKind.network);
  }
  return LoginProblem(LoginProblemKind.other, code: '${e.code}');
}

/// The login of one TDLib client. Create it right after the client, call
/// [start], then answer the steps from [steps].
final class TelegramLogin {
  TelegramLogin(
    this.client, {
    required this.parameters,
    required this.dataDir,
    this.neverUserIds = const {},
  });

  final TdClient client;

  /// `setTdlibParameters` of the profile (database key, test servers,
  /// `api_id`; docs/ARCHITECTURE.md, section 10).
  final TdObject parameters;

  /// The TDLib folder of the profile: deleted if the account is refused.
  final String dataDir;

  /// Accounts this build never works with (INVARIANTS.md #22).
  final Set<int> neverUserIds;

  final _steps = StreamController<LoginStep>.broadcast();
  StreamSubscription<TdObject>? _sub;
  LoginStep _step = const LoginStarting();
  var _readyChecked = false;

  /// The app logs out itself: not «ended in Telegram». One-shot: the
  /// session is closed right after, whether the logout worked or not.
  var _loggingOut = false;

  /// Marks the coming `authorizationStateLoggingOut` as the app's own.
  void loggingOutHere() => _loggingOut = true;

  /// The current step.
  LoginStep get step => _step;

  /// Every change of [step].
  Stream<LoginStep> get steps => _steps.stream;

  /// Follows the authorization state from now on.
  void start() {
    _sub ??= client.updates.listen((u) {
      if (u['@type'] == 'updateAuthorizationState') {
        _onState(u['authorization_state'] as TdObject);
      }
    });
    final current = client.authorizationState;
    if (current != null) _onState(current);
  }

  void _set(LoginStep s) {
    _step = s;
    if (!_steps.isClosed) _steps.add(s);
  }

  void _onState(TdObject state) {
    switch (state['@type']) {
      case 'authorizationStateWaitTdlibParameters':
        prepareTdlibFiles(dataDir);
        unawaited(client.send(parameters).then((_) {}, onError: (_) {}));
        _set(const LoginStarting());
      case 'authorizationStateWaitPhoneNumber':
        _set(const LoginPhone());
      case 'authorizationStateWaitCode':
        final info = state['code_info'] as TdObject;
        final type = info['type'] as TdObject;
        final next = info['next_type'] as TdObject?;
        _set(
          LoginCode(
            delivery: _delivery(type),
            length: (type['length'] ?? 0) as int,
            next: next == null ? null : _delivery(next),
            timeoutSeconds: (info['timeout'] ?? 0) as int,
            phone: (info['phone_number'] ?? '') as String,
            digits: switch (type['@type']) {
              'authenticationCodeTypeSmsWord' ||
              'authenticationCodeTypeSmsPhrase' => false,
              _ => true,
            },
          ),
        );
      case 'authorizationStateWaitPassword':
        _set(
          LoginPassword(
            hint: (state['password_hint'] ?? '') as String,
            hasRecoveryEmail:
                (state['has_recovery_email_address'] ?? false) as bool,
          ),
        );
      case 'authorizationStateWaitOtherDeviceConfirmation':
        _set(LoginQr(state['link'] as String));
      case 'authorizationStateWaitRegistration':
        _set(const LoginNeedsRegistration());
      // A login that wants an e-mail, or a Premium purchase first (stage 3
      // review, minor of «Мастер и профили»: an unknown state was dropped
      // silently and the wizard waited forever): done in the official app.
      case 'authorizationStateWaitEmailAddress' ||
          'authorizationStateWaitEmailCode' ||
          'authorizationStateWaitPremiumPurchase':
        _set(const LoginNeedsOfficialApp());
      case 'authorizationStateReady':
        if (!_readyChecked) {
          _readyChecked = true;
          unawaited(_whoAmI());
        }
      case 'authorizationStateLoggingOut':
        if (!_loggingOut && _step is! LoginRefused) _set(const LoginEnded());
      case 'authorizationStateClosed':
        if (_step is! LoginRefused && _step is! LoginEnded) {
          _set(const LoginClosed());
        }
    }
  }

  static CodeDelivery _delivery(TdObject type) => switch (type['@type']) {
    'authenticationCodeTypeTelegramMessage' => CodeDelivery.telegram,
    'authenticationCodeTypeSms' ||
    'authenticationCodeTypeSmsWord' ||
    'authenticationCodeTypeSmsPhrase' => CodeDelivery.sms,
    'authenticationCodeTypeCall' ||
    'authenticationCodeTypeFlashCall' ||
    'authenticationCodeTypeMissedCall' => CodeDelivery.call,
    _ => CodeDelivery.other,
  };

  /// INVARIANTS.md #22: a forbidden account is refused before any other
  /// request; its local session is deleted (no request to that account).
  Future<void> _whoAmI() async {
    try {
      final me = await client.send({'@type': 'getMe'});
      final id = me['id'] as int;
      if (neverUserIds.contains(id)) {
        _set(const LoginRefused());
        await client.close();
        // A file still held (Windows) must not throw out of this unawaited
        // call (stage 3 review, minor of «Мастер и профили»): the folder
        // is the wizard's, marked unfinished, and removed at the next start
        // (cleanupOrphans) if it stays now.
        try {
          final dir = Directory(dataDir);
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        } on FileSystemException {
          // Left for cleanupOrphans.
        }
        return;
      }
      _set(LoginReady(id));
    } on TdError {
      _set(const LoginCheckFailed());
    }
  }

  /// After [LoginCheckFailed]: asks again who the account is.
  Future<void> retry() async {
    if (_step is LoginCheckFailed) await _whoAmI();
  }

  Future<void> _answer(TdObject request) async {
    try {
      await client.send(request);
    } on TdError catch (e) {
      throw loginProblemOf(e);
    }
  }

  /// The number in international format; spaces and dashes are removed.
  Future<void> submitPhone(String phone) => _answer({
    '@type': 'setAuthenticationPhoneNumber',
    'phone_number': phone.replaceAll(RegExp(r'[\s()-]'), ''),
  });

  Future<void> submitCode(String code) =>
      _answer({'@type': 'checkAuthenticationCode', 'code': code.trim()});

  Future<void> submitPassword(String password) =>
      _answer({'@type': 'checkAuthenticationPassword', 'password': password});

  /// Sends the code the next way ([LoginCode.next]).
  Future<void> resendCode() => _answer({
    '@type': 'resendAuthenticationCode',
    'reason': {'@type': 'resendCodeReasonUserRequest'},
  });

  /// Logs in by a QR code scanned in another Telegram app instead of the
  /// phone number (from [LoginPhone]).
  Future<void> requestQr() => _answer({
    '@type': 'requestQrCodeAuthentication',
    'other_user_ids': <int>[],
  });

  Future<void> dispose() async {
    await _sub?.cancel();
    await _steps.close();
  }
}
