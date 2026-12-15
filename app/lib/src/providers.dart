import 'package:dynamic_color/dynamic_color.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import 'diagnostics.dart';

/// Settings of the app. Overridden in `main` with the loaded store (and in
/// tests with one over a memory file).
final settingsStoreProvider = Provider<SettingsStore>(
  (ref) => throw UnimplementedError('settingsStoreProvider not overridden'),
);

/// The platform as the settings registry sees it.
final platformProvider = Provider<UiPlatform>(
  (ref) => UiPlatform.of(defaultTargetPlatform),
);

/// Wallpaper accent (Material You, Android 12+), or null where there is none.
final wallpaperAccentProvider = FutureProvider<Color?>((ref) async {
  if (ref.watch(platformProvider) != UiPlatform.android) return null;
  try {
    final palette = await DynamicColorPlugin.getCorePalette();
    return palette == null ? null : Color(palette.primary.get(40));
  } on Object {
    return null;
  }
});

/// Library versions and checks for «О программе → Компоненты».
final diagnosticsProvider = FutureProvider<Diagnostics>(
  (ref) => Diagnostics.run(),
);
