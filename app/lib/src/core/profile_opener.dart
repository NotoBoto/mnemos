// Opens a listed profile with its own TDLib client and database
// (docs/ARCHITECTURE.md, section 10).

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';
import 'package:sqlite3/sqlite3.dart';

import '../first_run/telegram_session.dart';
import 'file_io.dart';
import 'parkable_backend.dart';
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

/// A strict profile (CRYPTO_SPEC.md 10; requirements 8.5): its MK is not
/// on the device, the storage password (or the recovery key) opens it.
/// [cause]: why the last try failed (no network…); null: not tried, or a
/// wrong secret ([wrong]). [byAppLock]: the app is locked, nothing was
/// tried.
final class ProfileLocked implements Exception {
  const ProfileLocked(
    this.profile, {
    this.wrong = false,
    this.cause,
    this.byAppLock = false,
  });
  final ProfileRecord profile;
  final bool wrong;
  final Object? cause;
  final bool byAppLock;
  @override
  String toString() => 'ProfileLocked(${profile.id}, wrong: $wrong, $cause)';
}

/// SYNC-13-f, INVARIANTS.md #31: an opening without the user met a stored
/// FLOOD_WAIT pause with [leftMs] to go. Nothing was opened: no TDLib
/// client, and the database is closed again.
final class FloodPaused implements Exception {
  const FloodPaused(this.leftMs);
  final int leftMs;
  @override
  String toString() => 'FloodPaused($leftMs ms)';
}

/// The storage password or the recovery key's words, for a strict
/// profile; [wipe] clears it (the opener does, on every path).
final class StrictSecret {
  StrictSecret.password(Uint8List this.password) : words = null;
  StrictSecret.words(List<String> this.words) : password = null;
  final Uint8List? password;
  final List<String>? words;

  void wipe() {
    final p = password;
    p?.fillRange(0, p.length, 0);
    words?.fillRange(0, words!.length, '');
  }
}

/// [openStorage]'s shape: [openStrict] takes another in tests, to see the
/// key ring it refuses released.
typedef StorageOpening = Future<OpenedStorage> Function({
  required CryptoPrimitives crypto,
  required ChannelBackend channel,
  Uint8List? password,
  RecoveryKey? recoveryKey,
  KeysService? keysService,
});

/// Opens the channel's `keys.bin` with [secret]; throws
/// `WrongPasswordException` / `WrongRecoveryKeyException`, or StateError
/// for another storage in the channel (its key ring released). The caller
/// owns the result.
Future<OpenedStorage> openStrict(
  CryptoPrimitives crypto,
  ChannelBackend channel,
  ProfileRecord r,
  StrictSecret secret, {
  KeysService? keysService,
  StorageOpening open = openStorage,
}) async {
  RecoveryKey? rk;
  try {
    final words = secret.words;
    if (words != null) {
      try {
        rk = RecoveryKey.fromWords(crypto, words);
      } on Object {
        throw const WrongRecoveryKeyException();
      }
    }
    final opened = await open(
      crypto: crypto,
      channel: channel,
      password: secret.password,
      recoveryKey: rk,
      keysService: keysService,
    );
    if (hexOf(opened.storageId) != hexOf(r.storageId)) {
      opened.keys.dispose();
      throw StateError('another storage in the channel');
    }
    return opened;
  } finally {
    rk?.dispose();
  }
}

/// Makes the [ProfileConfig] of a listed profile.
abstract interface class ProfileOpener {
  /// [loginKeys]: only right after the wizard opened the storage.
  /// [secret]: a strict profile's storage password or recovery key (wiped
  /// here); its `keys.bin` is read from the channel and opened with it.
  /// [unattended]: nobody asked for this opening (a background window, a
  /// retry of waiting work). While the profile's stored FLOOD_WAIT pause
  /// runs it throws [FloodPaused] before any Telegram client exists
  /// (SYNC-13-f, INVARIANTS.md #31). False when the user opens the
  /// profile: local data shows, requests wait in the scheduler.
  Future<ProfileConfig> config(
    ProfileRecord r, {
    required bool unattended,
    AcceptedKeys? loginKeys,
    StrictSecret? secret,
  });

  /// Whether [password] opens the closed strict profile [r] («Забыли
  /// PIN?» while it is locked). Not wiped here.
  Future<bool> checkStrict(ProfileRecord r, Uint8List password);
}

final class TdlibProfileOpener implements ProfileOpener {
  TdlibProfileOpener({
    required this.td,
    required this.build,
    required this.keys,
    required this.supportDir,
    this.appVersion = '0.0.1',
    int Function()? nowMs,
  }) : nowMs = nowMs ?? _deviceNowMs;

  static int _deviceNowMs() => DateTime.now().millisecondsSinceEpoch;

  final TdJson td;
  final TelegramBuild build;
  final ProfileKeyStore keys;
  final String supportDir;
  final String appVersion;

  /// The device clock, as the core's scheduler reads it (the stored pause
  /// is in its time).
  final int Function() nowMs;

  static final _sep = Platform.pathSeparator;

  String dirOf(String id) => '$supportDir${_sep}profiles$_sep$id';

  @override
  Future<ProfileConfig> config(
    ProfileRecord r, {
    required bool unattended,
    AcceptedKeys? loginKeys,
    StrictSecret? secret,
  }) async {
    final dir = dirOf(r.id);
    if (r.strict && secret == null) throw ProfileLocked(r);
    KeyRing? ring;
    if (r.strict) {
      // Never on the device: a key left by a crash between the record and
      // the deletion goes now (INVARIANTS.md #7; review of 4d-3).
      await keys.deleteMasters(r.id);
    } else {
      ring = await keys.loadMasters(r.id);
      if (ring == null) {
        secret?.wipe();
        throw const ProfileKeyMissing('mk');
      }
    }
    Database? db;
    TdClient? client;
    try {
      db = await openProfileDatabase(keys, dir, r.id);
      if (unattended) {
        // SYNC-13-f, rule 31: asked before the TDLib client is made.
        final left = floodPauseLeftMs(db, nowMs: nowMs());
        if (left > 0) throw FloodPaused(left);
      }
      final (c, backend) = await _channel(r);
      client = c;
      if (ring == null) {
        // Strict: the MK only in memory, from the channel's keys.bin; the
        // file opened is the one checked against the journal
        // (CRYPTO-4.3-f), whatever was pending (review of 4d-3).
        final OpenedStorage opened;
        try {
          opened = await openStrict(keys.crypto, backend, r, secret!);
        } on Object {
          await backend.close();
          rethrow;
        }
        ring = opened.keys;
        loginKeys = AcceptedKeys(
          hash: opened.keysHash,
          keyVersion: opened.keys.currentVersion,
          flags: opened.flags,
        );
      }
      return ProfileConfig(
        id: r.id,
        db: db,
        sqlite: sqlite3,
        // Its client closes in the background (INVARIANTS.md #31).
        backend: ParkableBackend(backend, () async => (await _channel(r)).$2),
        keys: ring,
        storageId: r.storageId,
        deviceId: r.deviceId,
        deviceName: Platform.localHostname,
        channelRef: r.chatId,
        platform: Platform.operatingSystem,
        appVersion: appVersion,
        sources: profileFileSource,
        sinks: profileFileSink,
        loginKeys: loginKeys,
      );
    } on Object {
      db?.close();
      if (client != null && !client.isClosed) await client.close();
      ring?.dispose();
      rethrow;
    } finally {
      secret?.wipe();
    }
  }

  /// The profile's own TDLib client (its saved session) and its channel.
  Future<(TdClient, TdlibChannelBackend)> _channel(ProfileRecord r) async {
    final tdKey = await keys.tdlibKey(r.id);
    final tdDir = '${dirOf(r.id)}${_sep}tdlib';
    final client = await td.createClient();
    try {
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
      return (client, backend);
    } on Object {
      tdKey.fillRange(0, tdKey.length, 0);
      if (!client.isClosed) await client.close();
      rethrow;
    }
  }

  @override
  Future<bool> checkStrict(ProfileRecord r, Uint8List password) async {
    final secret = StrictSecret.password(Uint8List.fromList(password));
    try {
      final (_, backend) = await _channel(r);
      try {
        final opened = await openStrict(keys.crypto, backend, r, secret);
        opened.keys.dispose();
        return true;
      } on WrongPasswordException {
        return false;
      } finally {
        await backend.close();
      }
    } finally {
      secret.wipe();
    }
  }
}

/// The SQLCipher database of profile [id] in its folder [dir], opened with
/// its key from the key store (made on the first opening); a wrong key
/// fails here. Shared with the test backend's opener
/// (`testing/test_backend.dart`), so both open a profile the same way.
Future<Database> openProfileDatabase(
  ProfileKeyStore keys,
  String dir,
  String id,
) async {
  final dbFile = File('$dir${Platform.pathSeparator}profile.db');
  final dbKey = await keys.databaseKey(id, create: !dbFile.existsSync());
  Database? db;
  try {
    db = sqlite3.open(dbFile.path);
    db.execute('PRAGMA key = "x\'${hexOf(dbKey)}\'"');
    db.select('SELECT count(*) FROM sqlite_master'); // A wrong key fails.
    return db;
  } on Object {
    db?.close();
    rethrow;
  } finally {
    dbKey.fillRange(0, dbKey.length, 0);
  }
}

/// The profile's local files as the core reads them ([ProfileConfig.sources]).
FileSource? profileFileSource(String key) {
  final f = File(key);
  return f.existsSync() ? FileSource(f) : null;
}

/// The profile's local files as the core writes them ([ProfileConfig.sinks]).
Future<FileSink> profileFileSink(String key, {required int resumeAt}) =>
    FileSink.open(key, resumeAt: resumeAt);
