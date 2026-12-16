import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';
import 'package:path_provider/path_provider.dart';

import 'src/app.dart';
import 'src/brand/brand.dart';
import 'src/core/core_providers.dart';
import 'src/core/profiles.dart';
import 'src/first_run/first_run_providers.dart';
import 'src/providers.dart';
import 'src/settings/settings_file.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  registerBrandLicenses();
  final dir = await getApplicationSupportDirectory();
  final store = SettingsStore(
    JsonSettingsFile('${dir.path}${_sep}settings.json'),
    platform: UiPlatform.of(defaultTargetPlatform),
  );
  await store.load();
  runApp(
    ProviderScope(
      overrides: [
        settingsStoreProvider.overrideWithValue(store),
        supportDirProvider.overrideWithValue(dir.path),
        profilesFileProvider.overrideWithValue(
          JsonProfilesFile('${dir.path}${_sep}profiles.json'),
        ),
      ],
      child: const MnemosApp(),
    ),
  );
}

String get _sep => defaultTargetPlatform == TargetPlatform.windows ? r'\' : '/';
