import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';

import 'lab_env.dart';
import 'lab_log.dart';

/// The Lab stops a check when Telegram asks to wait longer than this
/// (plan/STAGE_01.md, risks: "FLOOD_WAIT > 60 s — stop and discuss").
const maxFloodWaitSeconds = 60;

/// Telegram asked to wait longer than [maxFloodWaitSeconds].
final class FloodStop implements Exception {
  const FloodStop(this.seconds, this.request);
  final int seconds;
  final String request;
  @override
  String toString() => 'FLOOD_WAIT $seconds s on $request: stopped';
}

/// The logged-in account is not in the whitelist (INVARIANTS.md #22).
final class NotWhitelisted implements Exception {
  const NotWhitelisted(this.userId);
  final int userId;
  @override
  String toString() =>
      'account $userId is not in test_accounts.json: the Lab refuses to act';
}

/// One FLOOD_WAIT seen by the Lab.
typedef FloodWait = ({DateTime at, int seconds, String request});

/// Login state shown by the Lab screen.
enum AuthStep { starting, phone, code, password, ready, closed, other }

/// TDLib with login and helpers for the checks of stage 1.
///
/// Mnemos Lab only (tools/lab_app). The database lives in `tdlib-data\<account>` outside the
/// worktree; its key is random and kept in secure storage (plan/STAGE_01.md).
final class LabSession {
  LabSession._(this.paths, this.log, this.account);

  final LabPaths paths;
  final LabLog log;
  final String account;

  /// Accounts named `tdc-*` live on Telegram's test servers (`use_test_dc`):
  /// numbers 99966XYYYY, code = X five times (approved by the user,
  /// 14.12.2026). The Lab logs them in by itself and only keeps accounts it
  /// registered itself, never someone else's existing test account.
  bool get testDc => account.startsWith('tdc-');

  static TdJson? _td;

  late TdClient client;
  final _auth = StreamController<AuthStep>.broadcast();
  AuthStep step = AuthStep.starting;
  final Stopwatch sinceOpen = Stopwatch();
  Duration? readyAfter;

  /// Whether this run needed the phone, code or password (check 1).
  bool askedForLogin = false;
  int? userId;
  bool? isPremium;

  /// FLOOD_WAITs that reached the Lab. TDLib itself waits out short ones
  /// (about a minute in total per request) and retries silently, so these are
  /// only the long ones; [sendTimes] shows the hidden waits.
  final List<FloodWait> floodWaits = [];

  /// Duration of every [sendAndConfirm], from sendMessage to the server's
  /// confirmation (upload included).
  final List<Duration> sendTimes = [];

  /// Median, p95, max of [sendTimes] from [from] on, and how many sends took
  /// longer than [slow] (a sign of a wait hidden inside TDLib).
  Map<String, Object?> sendStats(
    int from, {
    Duration slow = const Duration(seconds: 5),
  }) {
    final t = sendTimes.sublist(from).map((d) => d.inMilliseconds).toList()
      ..sort();
    if (t.isEmpty) return {'sends': 0};
    int at(double q) => t[((t.length - 1) * q).round()];
    return {
      'sends': t.length,
      'send_ms_median': at(0.5),
      'send_ms_p95': at(0.95),
      'send_ms_max': t.last,
      'sends_slower_than_${slow.inSeconds}s': t
          .where((ms) => ms > slow.inMilliseconds)
          .length,
    };
  }

  final Map<int, TdObject> files = {};
  final _fileUpdates = StreamController<TdObject>.broadcast();
  final _messageEvents = StreamController<TdObject>.broadcast();
  StreamSubscription<TdObject>? _sub;

  Stream<AuthStep> get authSteps => _auth.stream;
  Stream<TdObject> get fileUpdates => _fileUpdates.stream;

  /// `updateMessageSendSucceeded`, `updateMessageSendFailed`,
  /// `updateMessageContent`, `updateMessageEdited`.
  Stream<TdObject> get messageEvents => _messageEvents.stream;

  static Future<LabSession> open(
    LabPaths paths,
    LabLog log, {
    String account = prodAccount,
  }) async {
    final s = LabSession._(paths, log, account);
    await s._start();
    return s;
  }

  Future<void> _start() async {
    sinceOpen.start();
    _td ??= TdJson.open();
    client = await _td!.createClient();
    _sub = client.updates.listen(_onUpdate);
  }

  void _onUpdate(TdObject u) {
    switch (u['@type']) {
      case 'updateAuthorizationState':
        unawaited(_onAuth(u['authorization_state'] as TdObject));
      case 'updateFile':
        final file = u['file'] as TdObject;
        files[file['id'] as int] = file;
        _fileUpdates.add(file);
      case 'updateMessageSendSucceeded' ||
          'updateMessageSendFailed' ||
          'updateMessageContent' ||
          'updateMessageEdited':
        _messageEvents.add(u);
    }
  }

  void _setStep(AuthStep s) {
    step = s;
    _auth.add(s);
  }

  Future<void> _onAuth(TdObject state) async {
    // State names only: never the phone, code or password.
    log('auth: ${state['@type']}');
    try {
      await _handleAuth(state);
    } on Object catch (e) {
      log('auth step failed: $e');
    }
  }

  Future<void> _handleAuth(TdObject state) async {
    switch (state['@type']) {
      case 'authorizationStateWaitTdlibParameters':
        await _sendParameters();
      case 'authorizationStateWaitPhoneNumber':
        askedForLogin = true;
        _setStep(AuthStep.phone);
        if (testDc) await _testDcPhone();
      case 'authorizationStateWaitCode':
        askedForLogin = true;
        _setStep(AuthStep.code);
        if (testDc) await _testDcCode(state);
      case 'authorizationStateWaitRegistration' when testDc:
        await client.send({
          '@type': 'registerUser',
          'first_name': 'Mnemos Lab',
          'last_name': account,
          'disable_notification': true,
        });
        await _saveTestDc({...await _loadTestDc(), 'registered': true});
        log('test DC: new account registered');
      case 'authorizationStateWaitPassword':
        askedForLogin = true;
        _setStep(AuthStep.password);
        if (testDc) await _dropForeignTestDc('it has a cloud password');
      case 'authorizationStateReady':
        readyAfter = sinceOpen.elapsed;
        await _afterLogin();
      case 'authorizationStateClosed':
        _setStep(AuthStep.closed);
      default:
        log('TDLib: ${state['@type']}');
        _setStep(AuthStep.other);
    }
  }

  Future<void> _sendParameters() async {
    final dir = paths.tdlib(account);
    await dir.create(recursive: true);
    final key = await _databaseKey();
    await client.send({
      '@type': 'setTdlibParameters',
      'use_test_dc': testDc,
      'database_directory': dir.path,
      'files_directory': '',
      'database_encryption_key': key,
      'use_file_database': true,
      'use_chat_info_database': true,
      'use_message_database': true,
      'use_secret_chats': false,
      'api_id': LabConfig.apiId,
      'api_hash': LabConfig.apiHash,
      'system_language_code': 'en',
      'device_model': 'Mnemos Lab',
      'system_version': Platform.operatingSystem,
      'application_version': '0.0.1-lab',
    });
  }

  /// Random 32-byte key of the TDLib database, kept in secure storage.
  Future<String> _databaseKey() async {
    const storage = FlutterSecureStorage();
    final name = 'mnemos_lab_tdlib_key_$account';
    var key = await storage.read(key: name);
    if (key == null) {
      final r = Random.secure();
      key = base64Encode(List.generate(32, (_) => r.nextInt(256)));
      await storage.write(key: name, value: key);
      log('secure storage: new TDLib database key written');
    } else {
      log('secure storage: TDLib database key read');
    }
    return key;
  }

  // ── Test servers ─────────────────────────────────────────────────────────

  File get _testDcFile =>
      File('${paths.lab.path}${Platform.pathSeparator}test-dc-$account.json');

  Future<Map<String, dynamic>> _loadTestDc() async => await _testDcFile.exists()
      ? jsonDecode(await _testDcFile.readAsString()) as Map<String, dynamic>
      : <String, dynamic>{};

  Future<void> _saveTestDc(Map<String, dynamic> data) =>
      _testDcFile.writeAsString(jsonEncode(data));

  Future<void> _testDcPhone() async {
    var data = await _loadTestDc();
    if (data['phone'] == null) {
      final r = Random.secure();
      // DC 2: test numbers of DC 1 and 3 did not accept their codes (stage 1a).
      const dc = 2;
      final tail = r.nextInt(10000).toString().padLeft(4, '0');
      data = {'phone': '99966$dc$tail', 'dc': dc, 'registered': false};
      await _saveTestDc(data);
    }
    await client.send({
      '@type': 'setAuthenticationPhoneNumber',
      'phone_number': data['phone'],
      'settings': null,
    });
  }

  /// The code of a test number is its DC digit repeated; the length comes
  /// from the sent code type (5 by default).
  Future<void> _testDcCode(TdObject state) async {
    final dc = (await _loadTestDc())['dc'] as int;
    final type = (state['code_info'] as TdObject?)?['type'] as TdObject?;
    final length = (type?['length'] as int?) ?? 5;
    log('test DC: code type ${type?['@type']}, length $length');
    // Telegram has changed the length of these codes before: if the stated
    // length is refused, the other usual length is tried once.
    for (final n in {length, 6, 5}) {
      try {
        await client.send({
          '@type': 'checkAuthenticationCode',
          'code': '$dc' * n,
        });
        log('test DC: code of length $n accepted');
        return;
      } on TdError catch (e) {
        log('test DC: code of length $n refused: ${e.message}');
      }
    }
  }

  /// The random number belongs to someone else's test account: forget it and
  /// log out (the next run picks another number).
  Future<void> _dropForeignTestDc(String why) async {
    log('test DC: number taken ($why); logging out, rerun picks a new one');
    await _testDcFile.delete();
    await client.send({'@type': 'logOut'});
  }

  Future<void> _afterLogin() async {
    if (testDc && (await _loadTestDc())['registered'] != true) {
      await _dropForeignTestDc('existing account');
      return;
    }
    final me = await client.send({'@type': 'getMe'});
    userId = me['id'] as int;
    isPremium = me['is_premium'] as bool? ?? false;
    log(
      'ready in ${readyAfter!.inMilliseconds} ms, '
      'login asked: $askedForLogin, premium: $isPremium',
    );
    if (!whitelisted) {
      // The id is shown so that it can be put into test_accounts.json; it is
      // written only to the local Lab log, never to the repository.
      log('user_id $userId is NOT whitelisted: checks are refused');
    }
    _setStep(AuthStep.ready);
  }

  bool get whitelisted =>
      userId != null &&
      (testDc ? LabConfig.testDcUsers : LabConfig.allowedUsers).contains(
        userId,
      );

  /// Throws unless the account is in the whitelist. Every check calls it
  /// before acting (plan/STAGE_01.md, preparation).
  void requireWhitelisted() {
    if (step != AuthStep.ready) throw StateError('not logged in');
    if (!whitelisted) throw NotWhitelisted(userId ?? 0);
  }

  Future<AuthStep> waitStep(bool Function(AuthStep) test) async {
    if (test(step)) return step;
    return authSteps.firstWhere(test);
  }

  // ── Login (the user types phone, code and password in the Lab) ─────────

  Future<void> submitPhone(String phone) => client.send({
    '@type': 'setAuthenticationPhoneNumber',
    'phone_number': phone,
  });

  Future<void> submitCode(String code) =>
      client.send({'@type': 'checkAuthenticationCode', 'code': code});

  Future<void> submitPassword(String password) => client.send({
    '@type': 'checkAuthenticationPassword',
    'password': password,
  });

  // ── Requests with FLOOD_WAIT handling ───────────────────────────────────

  /// Sends [request]; on `429 Too Many Requests: retry after N` waits N
  /// seconds and retries, stopping with [FloodStop] above the limit.
  Future<TdObject> call(TdObject request) async {
    while (true) {
      try {
        return await client.send(request);
      } on TdError catch (e) {
        final wait = floodSeconds(e.code, e.message);
        if (wait == null) rethrow;
        await _floodWait(wait, e.request);
      }
    }
  }

  Future<void> _floodWait(int seconds, String request) async {
    floodWaits.add((at: DateTime.now(), seconds: seconds, request: request));
    log('FLOOD_WAIT $seconds s on $request');
    if (seconds > maxFloodWaitSeconds) throw FloodStop(seconds, request);
    await Future<void>.delayed(Duration(seconds: seconds));
  }

  static int? floodSeconds(int code, String message) {
    if (code != 429) return null;
    final m = RegExp(r'retry after (\d+)').firstMatch(message);
    return m == null ? 1 : int.parse(m.group(1)!);
  }

  /// Sends a message and waits until the server has it. Returns the final
  /// message (with its permanent id). Resends after FLOOD_WAIT.
  Future<TdObject> sendAndConfirm(
    int chatId,
    TdObject content, {
    void Function(TdObject file)? onFile,
  }) async {
    final sw = Stopwatch()..start();
    var temp = await call({
      '@type': 'sendMessage',
      'chat_id': chatId,
      'input_message_content': content,
    });
    StreamSubscription<TdObject>? fileSub;
    final fileId = documentFileId(temp);
    if (onFile != null && fileId != null) {
      fileSub = fileUpdates.where((f) => f['id'] == fileId).listen(onFile);
    }
    try {
      while (true) {
        final event = await messageEvents.firstWhere(
          (u) =>
              (u['@type'] == 'updateMessageSendSucceeded' ||
                  u['@type'] == 'updateMessageSendFailed') &&
              u['old_message_id'] == temp['id'],
        );
        if (event['@type'] == 'updateMessageSendSucceeded') {
          sendTimes.add(sw.elapsed);
          return event['message'] as TdObject;
        }
        final error = event['error'] as TdObject;
        final message = event['message'] as TdObject;
        final state = message['sending_state'] as TdObject?;
        final retryAfter = (state?['retry_after'] as num?)?.ceil() ?? 0;
        final wait =
            floodSeconds(error['code'] as int, error['message'] as String) ??
            (retryAfter > 0 ? retryAfter : null);
        if (wait == null || state?['can_retry'] != true) {
          throw TdError(
            error['code'] as int,
            error['message'] as String,
            'sendMessage',
          );
        }
        await _floodWait(wait, 'sendMessage');
        final resent = await call({
          '@type': 'resendMessages',
          'chat_id': chatId,
          'message_ids': [message['id']],
          'quote': null,
        });
        temp = (resent['messages'] as List).first as TdObject;
      }
    } finally {
      await fileSub?.cancel();
    }
  }

  static TdObject document(String path, {String caption = ''}) => {
    '@type': 'inputMessageDocument',
    // TDLib 1.8.71: the file and its options sit in an inputDocument.
    'document': {
      '@type': 'inputDocument',
      'document': {'@type': 'inputFileLocal', 'path': path},
      'disable_content_type_detection': true,
    },
    'caption': {'@type': 'formattedText', 'text': caption},
  };

  static int? documentFileId(TdObject message) {
    final content = message['content'] as TdObject?;
    final doc = content?['document'] as TdObject?;
    final file = doc?['document'] as TdObject?;
    return file?['id'] as int?;
  }

  /// Total size of the TDLib database folder (check 14).
  Future<int> databaseSize() async {
    var total = 0;
    await for (final e in paths.tdlib(account).list(recursive: true)) {
      if (e is File) total += await e.length();
    }
    return total;
  }

  Future<void> close() async {
    await client.close();
    await _sub?.cancel();
  }
}
