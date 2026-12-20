// Review of PR 64, В7: a support folder of a first run that published its
// storage, but whose MK is in no key store (restored from an old copy), no
// longer blocks the wipe forever; one whose marker does not read keeps
// its MK and says why the wipe stays off. Through the start-up path, which
// runs once per process: this file has one test of it.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/core/core_providers.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/profile_keys.dart';
import 'package:mnemos/src/core/profile_opener.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/first_run/first_run.dart';
import 'package:mnemos/src/first_run/first_run_providers.dart';
import 'package:mnemos/src/first_run/telegram_session.dart' show TelegramBuild;
import 'package:mnemos/src/lock/lock_providers.dart';
import 'package:mnemos/src/security/recovery_key_state.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';
import 'package:sodium/sodium_sumo.dart';

import 'lock/fake_hasher.dart';
import 'support.dart';

late CryptoPrimitives crypto;

/// Never opens anything: no profile is listed.
final class _NoOpener implements ProfileOpener {
  @override
  Future<bool> checkStrict(ProfileRecord r, Uint8List password) async => false;

  @override
  Future<ProfileConfig> config(
    ProfileRecord r, {
    required bool unattended,
    AcceptedKeys? loginKeys,
    StrictSecret? secret,
  }) => throw StateError('nothing to open');
}

void main() {
  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
  });

  final sep = Platform.pathSeparator;

  Directory folder(Directory support, String id) =>
      Directory('${support.path}${sep}profiles$sep$id')
        ..createSync(recursive: true);

  void marker(Directory dir, String text) =>
      File('${dir.path}$sep${FirstRun.publishedMarker}')
          .writeAsStringSync(text);

  String goodMarker() => jsonEncode({
    'chat_id': -1001,
    'storage_id': hexOf(Uint8List(16)),
    'user_id': 7,
    'test_dc': true,
    'keys_hash': hexOf(Uint8List(32)),
    'key_version': 1,
    'flags': 3,
  });

  /// An MK of [id] in [keys].
  Future<void> someMaster(ProfileKeyStore keys, String id) async {
    final ring = KeyRing(crypto, currentVersion: 1)
      ..addMaster(1, crypto.randomKey());
    await keys.saveMasters(id, ring, strict: false);
    ring.dispose();
  }

  test('finishInterrupted: no MK anywhere — the folder goes (its key exists '
      'nowhere); an MK partly written, an unreadable key store or marker — '
      'kept', () async {
    final support = Directory.systemTemp.createTempSync('mnemos_b7');
    addTearDown(() => support.deleteSync(recursive: true));
    final vault = MemoryKeyVault();
    final keys = ProfileKeyStore(vault, crypto);
    final gone = folder(support, 'p-00000001');
    marker(gone, goodMarker());
    final partial = folder(support, 'p-00000002');
    marker(partial, goodMarker());
    // Only one version written, «current» not yet: loadMasters says null.
    await vault.write(
      '${ProfileKeyStore.prefix('p-00000002')}mk.1',
      Uint8List(32),
    );
    final damaged = folder(support, 'p-00000003');
    marker(damaged, '{"chat_id": ');
    await someMaster(keys, 'p-00000003');
    final put = <String>[];
    final n = await finishInterrupted(
      support.path,
      ProfileList.empty,
      keys,
      crypto,
      (r) async => put.add(r.id),
    );
    expect(n, 0);
    expect(put, isEmpty);
    expect(gone.existsSync(), isFalse);
    expect(partial.existsSync(), isTrue);
    expect(damaged.existsSync(), isTrue);
    expect(await keys.loadMasters('p-00000003'), isNotNull);
    final scan = scanPublishedUnlisted(support.path, ProfileList.empty);
    expect(scan.any, isTrue);
    expect(scan.damaged, isTrue);
  });

  test('finishInterrupted: a key store that cannot be listed keeps the '
      'folder', () async {
    final support = Directory.systemTemp.createTempSync('mnemos_b7');
    addTearDown(() => support.deleteSync(recursive: true));
    final keys = ProfileKeyStore(_BrokenVault(), crypto);
    final dir = folder(support, 'p-00000001');
    marker(dir, goodMarker());
    await finishInterrupted(
      support.path,
      ProfileList.empty,
      keys,
      crypto,
      (r) async {},
    );
    expect(dir.existsSync(), isTrue);
  });

  testWidgets('at start: the folder without an MK goes and stops blocking '
      'the wipe; one whose marker does not read stays, and the settings '
      'say why the wipe is off', (tester) async {
    final support = Directory.systemTemp.createTempSync('mnemos_b7');
    addTearDown(() => support.deleteSync(recursive: true));
    final vault = MemoryKeyVault();
    final keys = ProfileKeyStore(vault, crypto);
    final gone = folder(support, 'p-00000001');
    marker(gone, goodMarker());
    final damaged = folder(support, 'p-00000003');
    marker(damaged, 'not json');
    await someMaster(keys, 'p-00000003');
    // A profile with a password, so the app opens its shell.
    final file = MemoryProfilesFile(
      ProfileList([
        ProfileRecord(
          id: 'p-0000000a',
          name: 'Личное',
          chatId: -1,
          storageId: Uint8List(16),
          deviceId: Uint8List(16),
          passwordUnset: false,
        ),
      ], defaultId: 'p-0000000a'),
    );
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    await pumpApp(
      tester,
      size: const Size(1280, 2400),
      platform: UiPlatform.windows,
      vault: vault,
      profiles: file,
      overrides: [
        cryptoProvider.overrideWith((ref) async => crypto),
        lockHasherProvider.overrideWith((ref) async => FakeHasher()),
        telegramBuildProvider.overrideWithValue(
          const TelegramBuild(apiId: 1, apiHash: 'test', testDc: true),
        ),
        supportDirProvider.overrideWithValue(support.path),
        profileOpenerProvider.overrideWith((ref) async => _NoOpener()),
      ],
    );
    for (var i = 0; i < 60 && gone.existsSync(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(gone.existsSync(), isFalse);
    expect(damaged.existsSync(), isTrue);
    final c = ProviderScope.containerOf(tester.element(find.byType(MnemosApp)));
    final p = c.read(storagePasswordsProvider);
    expect(p.damagedSetup, isTrue);
    expect(p.wipeAllowed, isFalse);
    c.read(routerProvider).go('/more/settings/security');
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('wipe-blocked')),
        matching: find.text(l.wpDamagedSetup),
      ),
      findsOneWidget,
    );
  });
}

/// A key store that cannot be listed.
final class _BrokenVault implements KeyVault {
  final _m = MemoryKeyVault();

  @override
  Future<Uint8List?> read(String name) => _m.read(name);

  @override
  Future<void> write(String name, Uint8List value) => _m.write(name, value);

  @override
  Future<void> delete(String name) => _m.delete(name);

  @override
  Future<void> deletePrefix(String prefix) => _m.deletePrefix(prefix);

  @override
  Future<List<String>> names() async => throw StateError('not listed');
}
