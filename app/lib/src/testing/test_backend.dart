// The app's test backend: a profile opened without Telegram, over the
// core's in-memory channel (docs/ARCHITECTURE.md, section 10, «Тестовый
// бэкенд приложения»; plan/AUTOTESTS.md, T1).
//
// Debug builds only. Everything here is reached through
// [testBackendEnabled], a constant that is false in release and profile
// builds whatever the build was given: the compiler drops this file from
// them, and CI checks the built file (tools/check_no_test_backend.sh).

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:mnemos_core/mnemos_core.dart';
import 'package:sqlite3/sqlite3.dart';

import '../core/core_providers.dart';
import '../core/parkable_backend.dart';
import '../core/profile_keys.dart';
import '../core/profile_opener.dart';
import '../core/profiles.dart';
import '../first_run/first_run_providers.dart';

/// `--dart-define=MNEMOS_TEST_BACKEND=inmemory`, and only in a debug
/// build: a release build given the definition is still the real app.
const bool testBackendEnabled =
    kDebugMode && String.fromEnvironment('MNEMOS_TEST_BACKEND') == 'inmemory';

/// The application id of a test-backend build on Android: another app
/// than the real one (`io.github.notoboto.mnemos`), so its data folder and
/// its key store (Android Keystore and the plugin's preferences belong to
/// the app) are its own. Set by `android/app/build.gradle.kts` for a debug
/// build given `MNEMOS_TEST_BACKEND=inmemory`.
const testBackendAndroidId = 'io.github.notoboto.mnemos.testbackend';

/// The name of this process: on Android, the application id.
String processName() =>
    File('/proc/self/cmdline').readAsStringSync().split('\u0000').first;

/// Stops a test-backend build where its keys would not be its own (review
/// A of PR 129, 1): a wipe of its keys would remove the real app's. Its
/// keys are its own on Windows, where they are files in its data folder
/// ([testBackendDir]), and on Android when the build runs as
/// [testBackendAndroidId]. Elsewhere the key store is the system one,
/// shared with the real app: no start.
void checkTestBackendPlatform({
  String? os,
  String Function() process = processName,
}) {
  os ??= Platform.operatingSystem;
  if (os == 'windows') return;
  if (os == 'android') {
    final name = process();
    if (name == testBackendAndroidId) return;
    throw UnsupportedError(
      'MNEMOS_TEST_BACKEND on Android runs as $testBackendAndroidId only, '
      'not as $name: its keys would share the real app\'s key store',
    );
  }
  throw UnsupportedError(
    'MNEMOS_TEST_BACKEND runs on Windows and Android only: elsewhere its '
    'keys would share the system key store with the real app',
  );
}

/// The test backend's own data folder under the app's support folder
/// [support]: profiles, `profiles.json`, settings and (Windows) the keys.
/// The developer's real profile on the same PC is never touched.
String testBackendDir(String support) =>
    '$support${Platform.pathSeparator}test-backend';

/// The overrides of `main` in a test-backend build.
List<Override> testBackendOverrides() => [
  profileOpenerProvider.overrideWith((ref) async {
    final opener = InMemoryProfileOpener(
      keys: await ref.watch(profileKeysProvider.future),
      supportDir: ref.watch(supportDirProvider),
    );
    InMemoryProfileOpener.current = opener;
    // Before the start-up path reads the list (it waits for the opener).
    final list = await ref.read(profilesProvider.notifier).latest();
    if (list.profiles.isEmpty) await opener.seed(ref, list);
    return opener;
  }),
];

/// [TdlibProfileOpener] without TDLib: the profile's keys come from the
/// real key store and its database is the real SQLCipher file; only the
/// channel is an [InMemoryChannelBackend] of this process.
final class InMemoryProfileOpener implements ProfileOpener {
  InMemoryProfileOpener({required this.keys, required this.supportDir});

  /// What the release check looks for (tools/check_no_test_backend.sh).
  static const marker = 'mnemos-inmemory-profile-opener';

  /// The opener of the running app: an integration test in the same
  /// process reaches the channel through it.
  static InMemoryProfileOpener? current;

  /// The channel id of the seeded profile.
  static const seedChatId = -1001;

  final ProfileKeyStore keys;
  final String supportDir;

  /// The channels of this process, by chat id.
  final channels = <int, InMemoryChannelBackend>{};

  static final _sep = Platform.pathSeparator;

  String dirOf(String id) => '$supportDir${_sep}profiles$_sep$id';

  /// The first start: a storage is created in a channel in memory and its
  /// profile is listed, the way the first run does (`FirstRun._persist`:
  /// keys to the key store first, `profiles.json` last).
  Future<void> seed(Ref ref, ProfileList list) async {
    final crypto = keys.crypto;
    final channel = InMemoryChannelBackend(chatId: seedChatId);
    final storage = await createStorage(
      crypto: crypto,
      channel: channel,
      password: Uint8List.fromList(utf8.encode('test backend password')),
      // The smallest Argon2id the format takes: nothing here is secret.
      keysService: KeysService(
        crypto,
        opsLimit: KeysFormat.minOpsLimit,
        memLimitKiB: KeysFormat.minMemLimitKiB,
      ),
    );
    storage.recoveryKey?.dispose();
    final id = list.newId(crypto.randomBytes);
    await Directory(dirOf(id)).create(recursive: true);
    await keys.saveMasters(id, storage.keys, strict: false);
    await keys.databaseKey(id, create: true);
    channels[seedChatId] = channel;
    await openNewProfile(
      ref,
      ProfileRecord(
        id: id,
        name: 'Test',
        chatId: seedChatId,
        storageId: storage.storageId,
        deviceId: crypto.randomBytes(16),
      ),
      storage,
      newStorage: true,
    );
    // [config] loads its own ring from the key store.
    storage.keys.dispose();
    debugPrint('$marker: seeded');
  }

  @override
  Future<ProfileConfig> config(
    ProfileRecord r, {
    required bool unattended,
    AcceptedKeys? loginKeys,
    StrictSecret? secret,
  }) async {
    secret?.wipe();
    if (r.strict) throw UnsupportedError('$marker: no strict profiles');
    final ring = await keys.loadMasters(r.id);
    if (ring == null) throw const ProfileKeyMissing('mk');
    Database? db;
    try {
      // The same opening as the real opener's (profile_opener.dart).
      db = await openProfileDatabase(keys, dirOf(r.id), r.id);
      // A listed profile without a channel in this process: the app was
      // restarted, and the channel in memory went with the old process.
      // It gets an empty one without network, so the app shows what it
      // kept locally (an empty channel with network would look rolled
      // back).
      final backend = channels.putIfAbsent(
        r.chatId,
        () => InMemoryChannelBackend(chatId: r.chatId)..online = false,
      );
      return ProfileConfig(
        id: r.id,
        db: db,
        sqlite: sqlite3,
        backend: ParkableBackend(backend, () async {
          final was = channels[r.chatId]!;
          return channels[r.chatId] = was.reopen()..online = was.online;
        }),
        keys: ring,
        storageId: r.storageId,
        deviceId: r.deviceId,
        deviceName: 'test',
        channelRef: r.chatId,
        platform: Platform.operatingSystem,
        sources: profileFileSource,
        sinks: profileFileSink,
        loginKeys: loginKeys,
      );
    } on Object {
      db?.close();
      ring.dispose();
      rethrow;
    }
  }

  @override
  Future<bool> checkStrict(ProfileRecord r, Uint8List password) async => false;
}
