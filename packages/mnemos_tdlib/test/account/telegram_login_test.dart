import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';

import '../backend/fake_telegram.dart';

void main() {
  late FakeTelegram tg;
  late TdJson td;
  late TdClient client;
  late Directory dir;
  late TelegramLogin login;
  final seen = <LoginStep>[];

  Future<void> settle() async {
    for (var i = 0; i < 10; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  Future<void> begin({Set<int> never = const {}}) async {
    login = TelegramLogin(
      client,
      parameters: {
        '@type': 'setTdlibParameters',
        'use_test_dc': true,
        'database_directory': '${dir.path}/db',
        'files_directory': '${dir.path}/files',
        'database_encryption_key': '',
        'use_file_database': true,
        'use_chat_info_database': true,
        'use_message_database': true,
        'use_secret_chats': false,
        'api_id': 1,
        'api_hash': 'x',
        'system_language_code': 'en',
        'device_model': 'test',
        'system_version': '',
        'application_version': '0',
      },
      dataDir: dir.path,
      neverUserIds: never,
    );
    login.steps.listen(seen.add);
    login.start();
    tg.beginLogin();
    await settle();
  }

  setUp(() async {
    seen.clear();
    tg = FakeTelegram();
    td = TdJson.custom(tg, () async => tg);
    client = await td.createClient();
    dir = await Directory.systemTemp.createTemp('mnemos-login-test');
  });

  tearDown(() async {
    await login.dispose();
    if (!client.isClosed) await client.close();
    await td.dispose();
    expect(tg.schemaErrors, isEmpty);
    if (dir.existsSync()) await dir.delete(recursive: true);
  });

  test('phone → code → cloud password → ready; files/temp is a folder '
      'before TDLib starts', () async {
    await begin();
    expect(login.step, isA<LoginPhone>());
    expect(
      Directory(
        '${dir.path}${Platform.pathSeparator}files'
        '${Platform.pathSeparator}temp',
      ).existsSync(),
      isTrue,
    );
    await login.submitPhone('+999 66');
    await settle();
    final code = login.step as LoginCode;
    expect(code.delivery, CodeDelivery.telegram);
    expect(code.next, CodeDelivery.sms);
    expect(code.length, 5);
    expect(code.phone, '+99966', reason: 'shown on the code step');
    await login.submitCode(' 22222 ');
    await settle();
    final pw = login.step as LoginPassword;
    expect(pw.hint, 'pet');
    expect(pw.hasRecoveryEmail, isTrue);
    await login.submitPassword('hunter2');
    await settle();
    expect((login.step as LoginReady).userId, tg.meId);
    expect(seen.map((s) => s.runtimeType), [
      LoginStarting,
      LoginPhone,
      LoginCode,
      LoginPassword,
      LoginReady,
    ]);
  });

  test('without a cloud password the code is the last step', () async {
    tg.hasPassword = false;
    await begin();
    await login.submitPhone('+99966');
    await settle();
    await login.submitCode('22222');
    await settle();
    expect(login.step, isA<LoginReady>());
  });

  test(
    'wrong answers are problems the screen can name; the step stays',
    () async {
      await begin();
      await expectLater(
        login.submitPhone('+1'),
        throwsA(
          isA<LoginProblem>().having(
            (p) => p.kind,
            'kind',
            LoginProblemKind.phoneInvalid,
          ),
        ),
      );
      expect(login.step, isA<LoginPhone>());
      await login.submitPhone('+99966');
      await settle();
      await expectLater(
        login.submitCode('11111'),
        throwsA(
          isA<LoginProblem>().having(
            (p) => p.kind,
            'kind',
            LoginProblemKind.codeInvalid,
          ),
        ),
      );
      expect(login.step, isA<LoginCode>());
      tg.codeAttemptLimit = 1;
      await expectLater(
        login.submitCode('22222'),
        throwsA(
          isA<LoginProblem>()
              .having((p) => p.kind, 'kind', LoginProblemKind.tooManyAttempts)
              .having((p) => p.waitSeconds, 'wait', 300),
        ),
      );
      tg.codeAttemptLimit = 99;
      await login.submitCode('22222');
      await settle();
      await expectLater(
        login.submitPassword('wrong'),
        throwsA(
          isA<LoginProblem>().having(
            (p) => p.kind,
            'kind',
            LoginProblemKind.passwordInvalid,
          ),
        ),
      );
    },
  );

  test('the TDLib errors behind each problem', () {
    LoginProblemKind k(int code, String m) =>
        loginProblemOf(TdError(code, m, 'x')).kind;
    expect(k(400, 'PHONE_NUMBER_INVALID'), LoginProblemKind.phoneInvalid);
    expect(k(400, 'PHONE_NUMBER_BANNED'), LoginProblemKind.phoneBanned);
    expect(k(400, 'PHONE_CODE_EXPIRED'), LoginProblemKind.codeExpired);
    expect(k(400, 'PHONE_CODE_EMPTY'), LoginProblemKind.codeInvalid);
    expect(k(400, 'PASSWORD_HASH_INVALID'), LoginProblemKind.passwordInvalid);
    expect(k(429, 'FLOOD_WAIT_60'), LoginProblemKind.tooManyAttempts);
    expect(k(400, 'PHONE_NUMBER_FLOOD'), LoginProblemKind.tooManyAttempts);
    expect(k(500, 'Connection closed'), LoginProblemKind.network);
    expect(k(400, 'SOMETHING_ELSE'), LoginProblemKind.other);
    // The log gets the bare code, never the text.
    expect(loginProblemOf(const TdError(400, 'odd text', 'x')).code, '400');
  });

  test('a QR login instead of the phone number', () async {
    await begin();
    await login.requestQr();
    await settle();
    expect((login.step as LoginQr).link, startsWith('tg://login?'));
    tg.confirmQr();
    await settle();
    expect(login.step, isA<LoginPassword>());
  });

  test('8.4: the session ended in Telegram is its own step; the app\'s own '
      'logout is not', () async {
    await begin();
    tg.push({
      '@type': 'updateAuthorizationState',
      'authorization_state': {'@type': 'authorizationStateLoggingOut'},
    });
    await settle();
    expect(login.step, isA<LoginEnded>());
    tg.push({
      '@type': 'updateAuthorizationState',
      'authorization_state': {'@type': 'authorizationStateClosed'},
    });
    await settle();
    expect(login.step, isA<LoginEnded>(), reason: 'not hidden by «closed»');
  });

  test('a logout the app asked for is not «ended in Telegram»', () async {
    await begin();
    login.loggingOutHere();
    tg.push({
      '@type': 'updateAuthorizationState',
      'authorization_state': {'@type': 'authorizationStateLoggingOut'},
    });
    await settle();
    expect(login.step, isNot(isA<LoginEnded>()));
  });

  test('review of D4: a code sent as an SMS word is not digits', () async {
    await begin();
    tg.push({
      '@type': 'updateAuthorizationState',
      'authorization_state': {
        '@type': 'authorizationStateWaitCode',
        'code_info': {
          '@type': 'authenticationCodeInfo',
          'phone_number': '99966',
          'type': {'@type': 'authenticationCodeTypeSmsWord'},
          'timeout': 0,
        },
      },
    });
    await settle();
    final step = login.step as LoginCode;
    expect(step.delivery, CodeDelivery.sms);
    expect(step.digits, isFalse);
  });

  test('a number without an account: Mnemos does not register', () async {
    tg.registered = false;
    await begin();
    await login.submitPhone('+99966');
    await settle();
    await login.submitCode('22222');
    await settle();
    expect(login.step, isA<LoginNeedsRegistration>());
  });

  test(
    'review of PR 2: an e-mail step sends the user to the official app',
    () async {
      await begin();
      tg.push({
        '@type': 'updateAuthorizationState',
        'authorization_state': {
          '@type': 'authorizationStateWaitEmailAddress',
          'allow_apple_id': false,
          'allow_google_id': false,
        },
      });
      await settle();
      expect(login.step, isA<LoginNeedsOfficialApp>());
    },
  );

  test('stage 3 review, minor of «Мастер и профили»: a login that wants a '
      'Premium purchase sends the user to the official app, not waits '
      'forever', () async {
    await begin();
    tg.push({
      '@type': 'updateAuthorizationState',
      'authorization_state': {
        '@type': 'authorizationStateWaitPremiumPurchase',
        'store_product_id': 'x',
        'support_email_address': '',
        'support_email_subject': '',
      },
    });
    await settle();
    expect(login.step, isA<LoginNeedsOfficialApp>());
    // Not in the schema excerpt (only what Mnemos sends and reads).
    tg.schemaErrors.removeWhere((e) => e.contains('unknown constructor'));
  });

  test('review of PR 2: getMe failing after login is a step with retry, '
      'not a hang', () async {
    tg.hasPassword = false;
    await begin();
    await login.submitPhone('+99966');
    await settle();
    tg.faults['getMe'] = [
      {'code': 500, 'message': 'Connection closed'},
    ];
    await login.submitCode('22222');
    await settle();
    expect(login.step, isA<LoginCheckFailed>());
    await login.retry();
    expect((login.step as LoginReady).userId, tg.meId);
  });

  test('the code can be sent the other way', () async {
    await begin();
    await login.submitPhone('+99966');
    await settle();
    await login.resendCode();
    expect(
      tg.requests.where((r) => r['@type'] == 'resendAuthenticationCode'),
      hasLength(1),
    );
  });

  test('INVARIANTS #22: a forbidden account is refused at once; its local '
      'session is deleted and no request goes to it after getMe', () async {
    tg.hasPassword = false;
    await begin(never: {tg.meId});
    File('${dir.path}/marker').writeAsStringSync('x');
    await login.submitPhone('+99966');
    await settle();
    await login.submitCode('22222');
    await settle();
    expect(login.step, isA<LoginRefused>());
    expect(dir.existsSync(), isFalse);
    final after = tg.requests
        .skipWhile((r) => r['@type'] != 'getMe')
        .skip(1)
        .map((r) => r['@type']);
    expect(after, everyElement('close'));
  });

  test('stage 3 review, minor of «Мастер и профили»: a refused account whose '
      'folder cannot be deleted (a file held open, Windows) is still '
      'refused, without an error thrown out of the login', () async {
    tg.hasPassword = false;
    await begin(never: {tg.meId});
    final held = File('${dir.path}/held').openSync(mode: FileMode.write)
      ..lockSync();
    try {
      await login.submitPhone('+99966');
      await settle();
      await login.submitCode('22222');
      await settle();
      expect(login.step, isA<LoginRefused>());
    } finally {
      held
        ..unlockSync()
        ..closeSync();
    }
  });
}
