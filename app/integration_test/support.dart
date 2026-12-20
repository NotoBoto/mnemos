// Shared by the integration tests: the app runs whole, with the test
// backend (docs/ARCHITECTURE.md, section 10, «Тестовый бэкенд приложения»).
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/core/key_vault.dart';
import 'package:mnemos/src/core/profile_keys.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/testing/test_backend.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_ui/mnemos_ui.dart';
import 'package:path_provider/path_provider.dart';

/// Never a bare `flutter test` on Android: it may uninstall the real app
/// with its data (docs/ARCHITECTURE.md, section 10).
const howToRun =
    'Windows: flutter test <file> -d windows '
    '--dart-define=MNEMOS_TEST_BACKEND=inmemory; Android: only through '
    'tools/android_emulator_tests.sh, on an emulator';

final banner = find.byKey(const ValueKey('channel-notice'));

Future<String> _dataDir() async =>
    testBackendDir((await getApplicationSupportDirectory()).path);

JsonProfilesFile _profilesFile(String dir) =>
    JsonProfilesFile('$dir${Platform.pathSeparator}profiles.json');

/// Removes what earlier runs of the test backend left: its data folder
/// and, where the keys are in the system key store, its profiles' keys.
/// Only the test backend's own folder: never the app's real data. Where
/// its keys would not be its own it does nothing and throws
/// ([checkTestBackendPlatform]).
Future<void> wipeTestBackendData() async {
  checkTestBackendPlatform();
  final dir = await _dataDir();
  if (!Directory(dir).existsSync()) return;
  if (!Platform.isWindows) {
    // Windows keeps the keys in the folder itself (FileKeyVault); on
    // Android the store is the one of the test-backend app
    // (testBackendAndroidId), not the real app's.
    final vault = SecureKeyVault();
    for (final p in (await _profilesFile(dir).read()).profiles) {
      await vault.deletePrefix(ProfileKeyStore.prefix(p.id));
    }
  }
  await Directory(dir).delete(recursive: true);
}

/// The profiles an earlier run left on the disk.
Future<ProfileList> storedProfiles() async {
  final dir = await _dataDir();
  if (!Directory(dir).existsSync()) return ProfileList(const []);
  return _profilesFile(dir).read();
}

ProviderContainer containerOf(WidgetTester tester) =>
    ProviderScope.containerOf(tester.element(find.byType(MnemosApp)));

/// The channel in memory behind the running app's only profile.
InMemoryChannelBackend channelOfApp() =>
    InMemoryProfileOpener.current!.channels.values.single;

/// Pumps real frames until [done], at most [seconds] (no `pumpAndSettle`:
/// progress indicators never settle).
Future<void> until(
  WidgetTester tester,
  bool Function() done, {
  int seconds = 60,
  required String what,
}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!done()) {
    if (DateTime.now().isAfter(end)) fail('not within $seconds s: $what');
    await tester.pump(const Duration(milliseconds: 100));
  }
  await tester.pump(const Duration(milliseconds: 300));
}

/// The banner's text in the language the app runs in.
String publicBannerText(WidgetTester tester) =>
    MnemosL10n.of(tester.element(banner)).channelPublicBanner;
