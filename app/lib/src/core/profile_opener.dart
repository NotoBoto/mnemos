// Opens a listed profile with its own TDLib client and database
// (docs/ARCHITECTURE.md, section 10).

import 'dart:async';
import 'dart:io';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';
import 'package:sqlite3/sqlite3.dart';

import '../first_run/telegram_session.dart';
import 'file_io.dart';
import 'profile_keys.dart';
import 'profiles.dart';

/// The Telegram session of a profile is gone (logged out elsewhere, or the
/// TDLib data lost): the profile needs a new login.
final class SessionLost implements Exception {
  const SessionLost(this.step);
  final String step;
  @override
  String toString() => 'SessionLost($step)';
}

/// Makes the [ProfileConfig] of a listed profile.
abstract interface class ProfileOpener {
  /// [loginKeys]: only right after the wizard opened the storage.
  Future<ProfileConfig> config(ProfileRecord r, {AcceptedKeys? loginKeys});
}

final class TdlibProfileOpener implements ProfileOpener {
  TdlibProfileOpener({
    required this.td,
    required this.build,
    required this.keys,
    required this.supportDir,
    this.appVersion = '0.0.1',
  });

  final TdJson td;
  final TelegramBuild build;
  final ProfileKeyStore keys;
  final String supportDir;
  final String appVersion;

  static final _sep = Platform.pathSeparator;

  String dirOf(String id) => '$supportDir${_sep}profiles$_sep$id';

  @override
  Future<ProfileConfig> config(
    ProfileRecord r, {
    AcceptedKeys? loginKeys,
  }) async {
    final dir = dirOf(r.id);
    final ring = await keys.loadMasters(r.id);
    if (ring == null) throw const ProfileKeyMissing('mk');
    Database? db;
    TdClient? client;
    try {
      final dbFile = File('$dir${_sep}profile.db');
      final dbKey = await keys.databaseKey(r.id, create: !dbFile.existsSync());
      try {
        db = sqlite3.open(dbFile.path);
        db.execute('PRAGMA key = "x\'${_hex(dbKey)}\'"');
        db.select('SELECT count(*) FROM sqlite_master'); // A wrong key fails.
      } finally {
        dbKey.fillRange(0, dbKey.length, 0);
      }
      final tdKey = await keys.tdlibKey(r.id);
      final tdDir = '$dir${_sep}tdlib';
      client = await td.createClient();
      final login = TelegramLogin(
        client,
        parameters: tdlibParameters(build, tdDir, tdKey, appVersion),
        dataDir: tdDir,
        neverUserIds: build.neverUserIds,
      )..start();
      tdKey.fillRange(0, tdKey.length, 0);
      // The saved session answers from the local database, without network.
      final step = login.step is! LoginStarting
          ? login.step
          : await login.steps
                .firstWhere((s) => s is! LoginStarting)
                .timeout(const Duration(seconds: 60));
      await login.dispose();
      if (step is! LoginReady || step.userId != r.userId) {
        throw SessionLost(step.runtimeType.toString());
      }
      final tmp = Directory('$tdDir${_sep}upload-tmp');
      await TdlibChannelBackend.clearTemp(tmp);
      final backend = await TdlibChannelBackend.open(
        client,
        chatId: r.chatId,
        tempDir: tmp,
      );
      return ProfileConfig(
        id: r.id,
        db: db,
        sqlite: sqlite3,
        backend: backend,
        keys: ring,
        storageId: r.storageId,
        deviceId: r.deviceId,
        deviceName: Platform.localHostname,
        channelRef: r.chatId,
        platform: Platform.operatingSystem,
        appVersion: appVersion,
        sources: (key) {
          final f = File(key);
          return f.existsSync() ? FileSource(f) : null;
        },
        sinks: (key, {required resumeAt}) =>
            FileSink.open(key, resumeAt: resumeAt),
        loginKeys: loginKeys,
      );
    } on Object {
      db?.close();
      if (client != null && !client.isClosed) await client.close();
      ring.dispose();
      rethrow;
    }
  }

  static String _hex(List<int> b) =>
      b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
}
