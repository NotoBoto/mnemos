import 'package:dynamic_color/dynamic_color.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_tdlib/mnemos_tdlib.dart';
import 'package:mnemos_ui/mnemos_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'diagnostics.dart';
import 'navigation_history.dart';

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
final diagnosticsProvider = FutureProvider<Diagnostics>((ref) {
  try {
    return Diagnostics.run(ref.watch(tdJsonProvider));
  } on Object catch (e) {
    return Diagnostics.run(null, e);
  }
});

/// TDLib of the process: one instance, it owns the only `td_receive` loop.
final tdJsonProvider = Provider<TdJson>((ref) {
  final td = TdJson.open();
  ref.onDispose(td.dispose);
  return td;
});

/// Opens a link outside the app (owner's decision 15.12.2026: ＠SpamBot and
/// the appeal link of a frozen account). Only `https` links to Telegram's
/// own sites: the appeal link comes from Telegram and is not trusted to be
/// anything else.
final linkOpenerProvider = Provider<LinkOpener>((ref) => openExternalLink);

Future<bool> openExternalLink(String url) async {
  final uri = Uri.tryParse(url);
  if (uri == null || uri.scheme != 'https' || !telegramHost(uri.host)) {
    return false;
  }
  return launchUrl(uri, mode: LaunchMode.externalApplication);
}

/// `t.me`, `telegram.org` and their subdomains.
bool telegramHost(String host) {
  final h = host.toLowerCase();
  return h == 't.me' ||
      h == 'telegram.org' ||
      h.endsWith('.t.me') ||
      h.endsWith('.telegram.org');
}

/// Popups of the root navigator (the side mouse buttons close them first).
final popupTrackerProvider = Provider<PopupTracker>((ref) => PopupTracker());
