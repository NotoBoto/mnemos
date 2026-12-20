/// The Telegram side of the first run (docs/ARCHITECTURE.md, section 10):
/// one TDLib client of the profile being created. An interface, so the
/// wizard is tested without TDLib.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';

/// Build settings of the app's TDLib (`--dart-define-from-file`; never in
/// the repository, INVARIANTS.md #24).
final class TelegramBuild {
  const TelegramBuild({
    required this.apiId,
    required this.apiHash,
    this.testDc = false,
    this.neverUserIds = const {},
  });

  /// From the defines `TG_API_ID`, `TG_API_HASH`, `MNEMOS_USE_TEST_DC` and
  /// `MNEMOS_NEVER_USER_IDS` (comma-separated); null without an api id.
  static TelegramBuild? fromEnvironment() {
    const id = int.fromEnvironment('TG_API_ID');
    const hash = String.fromEnvironment('TG_API_HASH');
    const never = String.fromEnvironment('MNEMOS_NEVER_USER_IDS');
    if (id == 0 || hash.isEmpty) return null;
    return TelegramBuild(
      apiId: id,
      apiHash: hash,
      testDc: const bool.fromEnvironment('MNEMOS_USE_TEST_DC'),
      neverUserIds: {for (final s in never.split(',')) ?int.tryParse(s.trim())},
    );
  }

  final int apiId;
  final String apiHash;
  final bool testDc;
  final Set<int> neverUserIds;
}

/// What the wizard does with Telegram.
abstract interface class TelegramSession {
  Stream<LoginStep> get steps;
  LoginStep get step;
  Future<void> submitPhone(String phone);
  Future<void> submitCode(String code);
  Future<void> submitPassword(String password);
  Future<void> resendCode();
  Future<void> requestQr();
  Future<void> retry();

  /// The logged-in account (after [LoginReady]).
  int get userId;
  bool get testDc;

  Future<AccountSecurity> security();

  /// [current]: the TTL now; the result is never shorter.
  Future<int> lengthenTtl({int current = 0});
  Future<List<FoundChannel>> findChannels();
  Future<void> deleteUnfinished(FoundChannel channel);

  /// Whether a channel the user made may hold a new storage now
  /// (SYNC-13-a: empty and private; SYNC-13-b now). Null: no longer a
  /// channel of the account.
  Future<NewStorageCheck?> checkForNewStorage(int chatId);

  /// «Начать заново» (requirements 4.1): deletes a storage channel this
  /// account owns; [StateError] when it may not ([StorageFinder]). A
  /// channel with messages of the user, or any with [keepChannel], is
  /// kept and only the messages of Mnemos go (owner's decision 5б).
  /// [beforeDelete]: awaited right before the first deletion, after every
  /// check.
  Future<StorageDeletion> deleteStorage(
    FoundChannel channel, {
    Future<void> Function()? beforeDelete,
    bool keepChannel = false,
  });

  /// The retry of a [deleteStorage] that kept the channel and was cut
  /// short ([StorageFinder.finishStorageDeletion]): false, deleting
  /// nothing, while a `keys.bin` copy is in [chatId].
  Future<bool> finishStorageDeletion(int chatId);

  /// Whether the chat [chatId] itself is gone for this account (deleted,
  /// or the account no longer in it); a message not found never says so
  /// ([StorageFinder.isChatGone]).
  Future<bool> isChatGone(int chatId);

  /// Creates the channel «Mnemos»; [AccountRestricted] when Telegram
  /// refuses (the «cannot create» branch).
  Future<int> createChannel();

  /// The storage channel [chatId] as a backend (owned by the session).
  Future<ChannelBackend> channel(int chatId);

  /// Ends the session: [logOut] when the wizard is abandoned after a
  /// login (the session must not stay on the account).
  Future<void> close({bool logOut = false});

  /// Logs out and ends the session. True once Telegram confirmed it (TDLib
  /// closed after `logOut` within [timeout]); false when that is not known
  /// (no network): the session may still be on the account (stage 3
  /// review, В8).
  Future<bool> logOut({Duration timeout = const Duration(seconds: 10)});
}

/// Starts a [TelegramSession] for a new profile.
abstract interface class TelegramSessions {
  /// [dir]: the profile's TDLib folder; [dbKey]: its database key.
  Future<TelegramSession> start(String dir, Uint8List dbKey);
}

/// `setTdlibParameters` of a profile's client in [dir]
/// (docs/ARCHITECTURE.md 10).
Map<String, Object?> tdlibParameters(
  TelegramBuild build,
  String dir,
  Uint8List dbKey,
  String appVersion,
) {
  final sep = Platform.pathSeparator;
  return {
    '@type': 'setTdlibParameters',
    'use_test_dc': build.testDc,
    'database_directory': '$dir${sep}db',
    'files_directory': '$dir${sep}files',
    // TDLib reads `bytes` fields as base64 in JSON.
    'database_encryption_key': base64Encode(dbKey),
    'use_file_database': true,
    'use_chat_info_database': true,
    'use_message_database': true,
    'use_secret_chats': false,
    'api_id': build.apiId,
    'api_hash': build.apiHash,
    'system_language_code': Platform.localeName.split('_').first,
    'device_model': 'Mnemos',
    'system_version': Platform.operatingSystem,
    'application_version': appVersion,
  };
}

/// The real one, on [td].
final class TdlibTelegramSessions implements TelegramSessions {
  TdlibTelegramSessions(this.td, this.build, {this.appVersion = '0.0.1'});
  final TdJson td;
  final TelegramBuild build;
  final String appVersion;

  @override
  Future<TelegramSession> start(String dir, Uint8List dbKey) async {
    final client = await td.createClient();
    final login = TelegramLogin(
      client,
      parameters: tdlibParameters(build, dir, dbKey, appVersion),
      dataDir: dir,
      neverUserIds: build.neverUserIds,
    )..start();
    return _TdlibSession(client, login, dir, build.testDc);
  }
}

final class _TdlibSession implements TelegramSession {
  _TdlibSession(this.client, this.login, this.dir, this.testDc);
  final TdClient client;
  final TelegramLogin login;
  final String dir;
  @override
  final bool testDc;
  final _channels = <TdlibChannelBackend>[];

  @override
  Stream<LoginStep> get steps => login.steps;
  @override
  LoginStep get step => login.step;
  @override
  int get userId => (login.step as LoginReady).userId;

  @override
  Future<void> submitPhone(String phone) => login.submitPhone(phone);
  @override
  Future<void> submitCode(String code) => login.submitCode(code);
  @override
  Future<void> submitPassword(String password) =>
      login.submitPassword(password);
  @override
  Future<void> resendCode() => login.resendCode();
  @override
  Future<void> requestQr() => login.requestQr();

  @override
  Future<void> retry() => login.retry();

  @override
  Future<AccountSecurity> security() => AccountSecurity.read(client);
  @override
  Future<int> lengthenTtl({int current = 0}) =>
      AccountSecurity.lengthenTtl(client, current: current);
  @override
  Future<List<FoundChannel>> findChannels() => StorageFinder(client).find();
  @override
  Future<void> deleteUnfinished(FoundChannel c) =>
      StorageFinder(client).deleteUnfinished(c);
  @override
  Future<NewStorageCheck?> checkForNewStorage(int chatId) =>
      StorageFinder(client).checkForNewStorage(chatId);
  @override
  Future<StorageDeletion> deleteStorage(
    FoundChannel c, {
    Future<void> Function()? beforeDelete,
    bool keepChannel = false,
  }) => StorageFinder(client)
      .deleteStorage(c, beforeDelete: beforeDelete, keepChannel: keepChannel);

  @override
  Future<bool> finishStorageDeletion(int chatId) =>
      StorageFinder(client).finishStorageDeletion(chatId);
  @override
  Future<bool> isChatGone(int chatId) =>
      StorageFinder(client).isChatGone(chatId);
  @override
  Future<int> createChannel() => createStorageChannel(client, 'Mnemos');

  @override
  Future<ChannelBackend> channel(int chatId) async {
    final sep = Platform.pathSeparator;
    final tmp = Directory('$dir${sep}upload-tmp');
    await TdlibChannelBackend.clearTemp(tmp);
    final b = await TdlibChannelBackend.open(
      client,
      chatId: chatId,
      tempDir: tmp,
      ownsClient: false,
    );
    _channels.add(b);
    return b;
  }

  @override
  Future<bool> logOut({Duration timeout = const Duration(seconds: 10)}) async {
    for (final b in _channels) {
      await b.close();
    }
    _channels.clear();
    var done = false;
    if (!client.isClosed) {
      login.loggingOutHere();
      // Its answer may be cut by the close that ends the logout, and one
      // already running (after a restart) may refuse a second: only the
      // close tells.
      unawaited(
        client.send({'@type': 'logOut'}).then<void>((_) {}, onError: (_) {}),
      );
      try {
        // TDLib closes the client once the logout is complete: the end of
        // its updates.
        await client.updates.drain<void>().timeout(timeout);
        done = client.isClosed;
      } on Object {
        // Not known: kept for a later try.
      }
    }
    await login.dispose();
    if (!client.isClosed) await client.close();
    return done;
  }

  @override
  Future<void> close({bool logOut = false}) async {
    for (final b in _channels) {
      await b.close();
    }
    if (logOut && !client.isClosed) {
      login.loggingOutHere();
      try {
        // Without a network the logout may never answer: limited, and the
        // client is closed anyway (the wipe needs its files free).
        await client
            .send({'@type': 'logOut'})
            .timeout(const Duration(seconds: 10));
      } on Object {
        // Closing anyway.
      }
    }
    await login.dispose();
    if (!client.isClosed) await client.close();
  }
}
