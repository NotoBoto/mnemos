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
    this.forbiddenUserIds = const {},
  });

  final String label;

  /// 0 = not known yet: tools refuse to act with it.
  final int userId;

  /// The account lives on Telegram's test servers (`use_test_dc`).
  final bool testDc;

  /// User ids no tool may ever act as: the user's main account
  /// (`never_user_ids` of `test_accounts.json`). Checked again after login,
  /// so a wrong account typed at the login prompt is refused at once.
  final Set<int> forbiddenUserIds;

  /// Folder name of the TDLib session: the label reduced to `[a-z0-9-]`.
  String get slug {
    final s = label
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    return '${testDc ? 'test' : 'prod'}-${s.isEmpty ? 'account' : s}';
  }
}

/// Reads the whitelist (`%MNEMOS_SECRETS%\test_accounts.json`): test
/// accounts on the normal servers (`production`), on the test servers
/// (`test_dc`), and the ids that are never allowed (`never_user_ids`).
List<DevAccount> readDevAccounts(String json) {
  final d = jsonDecode(json) as Map<String, dynamic>;
  final never = {...(d['never_user_ids'] as List? ?? const []).cast<int>()};
  List<DevAccount> list(String key, {required bool testDc}) => [
    for (final a in (d[key] as List? ?? const []).cast<Map<String, dynamic>>())
      DevAccount(
        label: a['label'] as String,
        userId: (a['user_id'] ?? 0) as int,
        testDc: testDc,
        forbiddenUserIds: never,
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

/// Name of the variable that lets the development tools and live tests use
/// test accounts on the normal servers (`production` of `test_accounts.json`).
const liveProductionVariable = 'MNEMOS_LIVE_PRODUCTION';

/// Whether accounts on the normal servers may be used: only when
/// [liveProductionVariable] is `1` and not in CI (`CI`, `GITHUB_ACTIONS`).
/// Live checks are run by hand, never in CI (owner's decision 15.12.2026,
/// INVARIANTS.md #22, docs/LIVE_TESTS.md).
bool liveProductionAllowed([Map<String, String>? environment]) {
  final env = environment ?? Platform.environment;
  bool set(String k) => (env[k] ?? '').isNotEmpty;
  return env[liveProductionVariable] == '1' &&
      !set('CI') &&
      !set('GITHUB_ACTIONS');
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
/// whose user id is unknown or forbidden (the user's main account), and
/// accounts outside the test servers unless [allowProduction]
/// (see [liveProductionAllowed]; INVARIANTS.md #22). [login] lets an account
/// with an unknown id log in to learn it; nothing else may be done then.
/// After login, a forbidden or unexpected user id closes the client before
/// any other request. Returns the user id.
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
  if (account.forbiddenUserIds.contains(account.userId)) {
    throw const AccountRefused('this account is never allowed');
  }
  if (!account.testDc && !allowProduction) {
    throw const AccountRefused('only test-server accounts are allowed');
  }
  if (!account.testDc && account.forbiddenUserIds.isEmpty) {
    // Without it a mistyped login number could land in the main account.
    throw const AccountRefused(
      'never_user_ids is empty: write the id of the main account there first',
    );
  }
  final done = Completer<void>();
  late final StreamSubscription<TdObject> sub;

  Future<void> step(TdObject state) async {
    switch (state['@type']) {
      case 'authorizationStateWaitTdlibParameters':
        prepareTdlibFiles(config.dataDir);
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
  if (account.forbiddenUserIds.contains(id)) {
    await client.close();
    // The session files are the tool's own local data: never keep a session
    // of the main account on disk. The session itself stays in the account's
    // device list until the user ends it there (no request to that account).
    final dir = Directory(config.dataDir);
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    throw const AccountRefused(
      'logged in as an account that is never allowed: its local session was '
      'deleted; end the session in that account\'s Devices list',
    );
  }
  if (account.userId != 0 && id != account.userId) {
    await client.close();
    throw const AccountRefused('logged in as an account not in the list');
  }
  return id;
}

/// Makes `<dataDir>/files/temp` a folder before TDLib starts.
///
/// TDLib 1.8.71 names its temporary files by the counter `tmp_file_id`,
/// which a fresh database does not have yet: the first name is empty, and
/// on Windows `files\temp\` + "" opens as a file `files\temp`. The first
/// download goes there; every later one fails with «File download has
/// failed or was canceled», as the folder can no longer be made (live run
/// 15.12.2026; td/telegram/files/FileLoaderUtils.cpp, `open_temp_file`).
/// Such a file is only that first partial download: TDLib downloads it
/// again when it is gone.
void prepareTdlibFiles(String dataDir) {
  final sep = Platform.pathSeparator;
  final temp = '$dataDir${sep}files${sep}temp';
  if (FileSystemEntity.typeSync(temp, followLinks: false) ==
      FileSystemEntityType.file) {
    File(temp).deleteSync();
  }
  Directory(temp).createSync(recursive: true);
}

/// Session settings of the development account labelled [label], from
/// `%MNEMOS_SECRETS%` (`test_accounts.json`, `telegram.json`); the session
/// lives in `%LOCALAPPDATA%\mnemos-dev\tdlib-data\<slug>` (CLAUDE.md,
/// «Безопасность разработки»; plan/README.md, section 4).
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
