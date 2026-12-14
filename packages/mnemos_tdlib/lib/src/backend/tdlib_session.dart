import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../client.dart';

/// One allowed development account from `test_accounts.json`
/// (INVARIANTS.md #22): a label and the Telegram user id.
final class DevAccount {
  const DevAccount({
    required this.label,
    required this.userId,
    required this.testDc,
  });

  final String label;

  /// 0 = not known yet: tools refuse to act with it.
  final int userId;

  /// The account lives on Telegram's test servers (`use_test_dc`).
  final bool testDc;

  /// Folder name of the TDLib session: the label reduced to `[a-z0-9-]`.
  String get slug {
    final s = label
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    return '${testDc ? 'test' : 'prod'}-${s.isEmpty ? 'account' : s}';
  }
}

/// Reads the whitelist (`%MNEMOS_SECRETS%\test_accounts.json`).
List<DevAccount> readDevAccounts(String json) {
  final d = jsonDecode(json) as Map<String, dynamic>;
  List<DevAccount> list(String key, {required bool testDc}) => [
    for (final a in (d[key] as List? ?? const []).cast<Map<String, dynamic>>())
      DevAccount(
        label: a['label'] as String,
        userId: (a['user_id'] ?? 0) as int,
        testDc: testDc,
      ),
  ];
  return [
    ...list('test_dc', testDc: true),
    ...list('production', testDc: false),
  ];
}

/// The account was refused: not in the whitelist, not on the test servers,
/// or logged in as someone else.
final class AccountRefused implements Exception {
  const AccountRefused(this.message);
  final String message;
  @override
  String toString() => 'AccountRefused: $message';
}

/// Answers the questions of the login flow. Codes and passwords are typed
/// by the user (INVARIANTS.md #22).
abstract interface class LoginPrompts {
  Future<String> phoneNumber();
  Future<String> code();
  Future<String> password(String hint);
}

/// Settings of a TDLib session for the development tools.
final class TdlibSessionConfig {
  const TdlibSessionConfig({
    required this.account,
    required this.dataDir,
    required this.apiId,
    required this.apiHash,
    this.deviceModel = 'Mnemos CLI',
    this.applicationVersion = '0.0.1',
  });

  final DevAccount account;

  /// `%LOCALAPPDATA%\mnemos-dev\tdlib-data\<slug>`.
  final String dataDir;
  final int apiId;
  final String apiHash;
  final String deviceModel;
  final String applicationVersion;

  TdObject parameters() => {
    '@type': 'setTdlibParameters',
    'use_test_dc': account.testDc,
    'database_directory': '$dataDir${Platform.pathSeparator}db',
    'files_directory': '$dataDir${Platform.pathSeparator}files',
    'database_encryption_key': '',
    'use_file_database': true,
    'use_chat_info_database': true,
    'use_message_database': true,
    'use_secret_chats': false,
    'api_id': apiId,
    'api_hash': apiHash,
    'system_language_code': 'en',
    'device_model': deviceModel,
    'system_version': '',
    'application_version': applicationVersion,
  };
}

/// Brings [client] to `authorizationStateReady` and checks that the
/// logged-in user is [TdlibSessionConfig.account].
///
/// Without [prompts] (normal runs) a session that is not logged in yet is
/// an error: logging in is the separate `login` command. Refuses accounts
/// whose user id is unknown, and accounts outside the test servers unless
/// [allowProduction] (INVARIANTS.md #22, plan 2d). [login] lets an account
/// with an unknown id log in to learn it; nothing else may be done then.
/// Returns the user id.
Future<int> authorize(
  TdClient client,
  TdlibSessionConfig config, {
  LoginPrompts? prompts,
  bool allowProduction = false,
  bool login = false,
}) async {
  final account = config.account;
  if (account.userId == 0 && !login) {
    throw const AccountRefused('user_id is not known yet');
  }
  if (!account.testDc && !allowProduction) {
    throw const AccountRefused('only test-server accounts are allowed');
  }
  final done = Completer<void>();
  late final StreamSubscription<TdObject> sub;

  Future<void> step(TdObject state) async {
    switch (state['@type']) {
      case 'authorizationStateWaitTdlibParameters':
        await client.send(config.parameters());
      case 'authorizationStateWaitPhoneNumber':
        if (prompts == null) throw const AccountRefused('not logged in');
        await client.send({
          '@type': 'setAuthenticationPhoneNumber',
          'phone_number': await prompts.phoneNumber(),
        });
      case 'authorizationStateWaitCode':
        if (prompts == null) throw const AccountRefused('not logged in');
        await client.send({
          '@type': 'checkAuthenticationCode',
          'code': await prompts.code(),
        });
      case 'authorizationStateWaitPassword':
        if (prompts == null) throw const AccountRefused('not logged in');
        await client.send({
          '@type': 'checkAuthenticationPassword',
          'password': await prompts.password(
            (state['password_hint'] ?? '') as String,
          ),
        });
      case 'authorizationStateReady':
        if (!done.isCompleted) done.complete();
      case 'authorizationStateClosed' || 'authorizationStateClosing':
        throw const AccountRefused('TDLib session closed');
      default:
        throw AccountRefused('unsupported login step ${state['@type']}');
    }
  }

  void onState(TdObject state) {
    step(state).catchError((Object e, StackTrace s) {
      if (!done.isCompleted) done.completeError(e, s);
    });
  }

  sub = client.updates.listen((u) {
    if (u['@type'] == 'updateAuthorizationState') {
      onState(u['authorization_state'] as TdObject);
    }
  });
  try {
    final current = client.authorizationState;
    if (current != null) onState(current);
    await done.future;
  } finally {
    await sub.cancel();
  }
  final me = await client.send({'@type': 'getMe'});
  final id = me['id'] as int;
  if (account.userId != 0 && id != account.userId) {
    await client.close();
    throw const AccountRefused('logged in as an account not in the list');
  }
  return id;
}

/// Session settings of the development account labelled [label], from
/// `%MNEMOS_SECRETS%` (`test_accounts.json`, `telegram.json`); the session
/// lives in `%LOCALAPPDATA%\mnemos-dev\tdlib-data\<slug>` (CLAUDE.md).
TdlibSessionConfig devSessionConfig(
  String label, {
  Map<String, String>? environment,
}) {
  final env = environment ?? Platform.environment;
  final secrets = env['MNEMOS_SECRETS'];
  if (secrets == null || secrets.isEmpty) {
    throw const AccountRefused('MNEMOS_SECRETS is not set');
  }
  final sep = Platform.pathSeparator;
  final accounts = readDevAccounts(
    File('$secrets${sep}test_accounts.json').readAsStringSync(),
  );
  final account = accounts.where((a) => a.label == label).firstOrNull;
  if (account == null) {
    throw const AccountRefused('no such account in test_accounts.json');
  }
  final api = jsonDecode(
    File('$secrets${sep}telegram.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  final base =
      env['LOCALAPPDATA'] ?? '${env['HOME'] ?? '.'}$sep.local${sep}share';
  return TdlibSessionConfig(
    account: account,
    dataDir: '$base${sep}mnemos-dev${sep}tdlib-data$sep${account.slug}',
    apiId: int.parse('${api['TG_API_ID']}'),
    apiHash: api['TG_API_HASH'] as String,
  );
}
