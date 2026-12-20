import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';
import 'package:path_provider/path_provider.dart';

import 'src/app.dart';
import 'src/brand/brand.dart';
import 'src/core/core_providers.dart';
import 'src/core/profiles.dart';
import 'src/core/windows_key_vault.dart';
import 'src/first_run/first_run_providers.dart';
import 'src/providers.dart';
import 'src/settings/settings_file.dart';
import 'src/system_ui.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  registerBrandLicenses();
  final dir = await getApplicationSupportDirectory();
  final store = SettingsStore(
    JsonSettingsFile('${dir.path}${_sep}settings.json'),
    platform: UiPlatform.of(defaultTargetPlatform),
    handset: isHandset(UiPlatform.of(defaultTargetPlatform), displaySize()),
  );
  await store.load();
  // Requirements 8.2: a phone is held upright unless «Поворот экрана».
  ScreenRotation.follow(store);
  runApp(
    ProviderScope(
      overrides: [
        settingsStoreProvider.overrideWithValue(store),
        supportDirProvider.overrideWithValue(dir.path),
        // Windows: one DPAPI file per key, written atomically (stage 3
        // review, B5); the plugin's single file is moved over once.
        if (Platform.isWindows)
          keyVaultProvider.overrideWithValue(
            FileKeyVault(
              '${dir.path}${_sep}keys',
              legacyFile: '${dir.path}${_sep}flutter_secure_storage.dat',
              readLegacy: readPluginFile,
            ),
          ),
        profilesFileProvider.overrideWithValue(
          JsonProfilesFile('${dir.path}${_sep}profiles.json'),
        ),
      ],
      child: const MnemosApp(),
    ),
  );
}

String get _sep => defaultTargetPlatform == TargetPlatform.windows ? r'\' : '/';
