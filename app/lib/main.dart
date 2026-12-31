import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_core/mnemos_core.dart' show CryptoPrimitives;
import 'package:mnemos_ui/mnemos_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sodium/sodium_sumo.dart';

import 'src/about/licenses.dart';
import 'src/app.dart';
import 'src/core/core_providers.dart';
import 'src/core/key_vault.dart';
import 'src/core/profiles.dart';
import 'src/core/windows_key_vault.dart';
import 'src/diag/app_diag.dart';
import 'src/diag/crash_capture.dart';
import 'src/diag/crash_intake.dart';
import 'src/diag/diag_providers.dart';
import 'src/first_run/first_run_providers.dart';
import 'src/providers.dart';
import 'src/settings/settings_file.dart';
import 'src/system_ui.dart';
import 'src/testing/test_backend.dart';
import 'src/transfer_settings.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Requirements 8.6: unhandled errors go to the app's log from the first
  // moment; the log itself opens below, its entries wait in memory.
  final diag = AppDiag();
  final capture = CrashCapture(diag)..install();
  registerAppLicenses();
  if (testBackendEnabled) checkTestBackendPlatform();
  final support = await getApplicationSupportDirectory();
  // A test-backend build (debug only) keeps its data apart from the real
  // profiles of this PC (docs/ARCHITECTURE.md, section 10).
  final dir = testBackendEnabled ? testBackendDir(support.path) : support.path;
  if (testBackendEnabled) await Directory(dir).create(recursive: true);
  final diagDir = '$dir${_sep}diag';
  capture.dir = diagDir;
  final store = SettingsStore(
    JsonSettingsFile('$dir${_sep}settings.json'),
    platform: UiPlatform.of(defaultTargetPlatform),
    handset: isHandset(UiPlatform.of(defaultTargetPlatform), displaySize()),
  );
  await store.load();
  // Requirements 8.2: a phone is held upright unless «Поворот экрана».
  ScreenRotation.follow(store);
  // Windows: one DPAPI file per key, written atomically (stage 3 review,
  // B5); the plugin's single file is moved over once.
  final KeyVault vault = Platform.isWindows
      ? FileKeyVault(
          '$dir${_sep}keys',
          legacyFile: '$dir${_sep}flutter_secure_storage.dat',
          readLegacy: readPluginFile,
        )
      : SecureKeyVault();
  final container = ProviderContainer(
    overrides: [
      settingsStoreProvider.overrideWithValue(store),
      supportDirProvider.overrideWithValue(dir),
      keyVaultProvider.overrideWithValue(vault),
      profilesFileProvider.overrideWithValue(
        JsonProfilesFile('$dir${_sep}profiles.json'),
      ),
      appDiagProvider.overrideWithValue(diag),
      if (testBackendEnabled) ...testBackendOverrides(),
    ],
  );
  unawaited(
    _startDiagnostics(
      container,
      diag,
      store,
      vault,
      diagDir,
      // CrashGuard.kt knows only the app's own folder, not a test
      // backend's subfolder.
      nativeDir: Platform.isAndroid ? '${support.path}${_sep}diag' : diagDir,
    ),
  );
  runApp(
    UncontrolledProviderScope(container: container, child: const MnemosApp()),
  );
}

/// The log on disk, then what the last run left (a crash offers its
/// report). Not awaited by the start of the app; never throws.
Future<void> _startDiagnostics(
  ProviderContainer container,
  AppDiag diag,
  SettingsStore store,
  KeyVault vault,
  String diagDir, {
  required String nativeDir,
}) async {
  final intake = CrashIntake(
    dir: diagDir,
    nativeDir: nativeDir,
    diag: diag,
    android: Platform.isAndroid,
    windows: Platform.isWindows,
  );
  await intake.arm();
  try {
    await diag.open(
      vault: vault,
      crypto: CryptoPrimitives(await SodiumSumoInit.init()),
      dir: diagDir,
      limitKib: diagLimitKib(store),
    );
  } on Object {
    // libsodium did not load: the entries stay in memory, and the marks
    // of the last run stay on disk for the next start.
  }
  if (await intake.runIfLogOpen()) {
    container.read(crashOfferProvider.notifier).found();
  }
  store.addListener(() => diag.setLimitKib(diagLimitKib(store)));
}

String get _sep => defaultTargetPlatform == TargetPlatform.windows ? r'\' : '/';
