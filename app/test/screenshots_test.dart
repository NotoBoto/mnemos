// Screenshots of the main screens with real fonts, for showing the look to
// the user. Not a check: runs only with MNEMOS_SCREENSHOTS=<folder>.
//   MNEMOS_SCREENSHOTS=C:\some\folder flutter test test/screenshots_test.dart

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import 'support.dart';

final String? _out = Platform.environment['MNEMOS_SCREENSHOTS'];

Future<void> _loadFonts() async {
  final root = Platform.environment['FLUTTER_ROOT'] ?? r'C:\dev\flutter';
  final dir = '$root/bin/cache/artifacts/material_fonts';
  Future<void> load(String family, List<String> files) async {
    final loader = FontLoader(family);
    for (final f in files) {
      final bytes = File('$dir/$f').readAsBytesSync();
      loader.addFont(Future.value(ByteData.sublistView(bytes)));
    }
    await loader.load();
  }

  await load('Roboto', [
    'roboto-regular.ttf',
    'roboto-medium.ttf',
    'roboto-bold.ttf',
    'roboto-italic.ttf',
  ]);
  await load('MaterialIcons', ['materialicons-regular.otf']);
}

Future<void> _shot(WidgetTester tester, String name) async {
  await tester.pumpAndSettle();
  final old = autoUpdateGoldenFiles;
  autoUpdateGoldenFiles = true;
  // Tests replace shadows with solid black outlines; real shadows here.
  debugDisableShadows = false;
  void repaint(RenderObject o) {
    o.markNeedsPaint();
    o.visitChildren(repaint);
  }

  tester.binding.renderViews.forEach(repaint);
  await tester.pump();
  try {
    await expectLater(
      find.byType(MnemosApp),
      matchesGoldenFile(Uri.file('$_out${Platform.pathSeparator}$name.png')),
    );
  } finally {
    debugDisableShadows = true;
    autoUpdateGoldenFiles = old;
  }
}

Future<void> _tap(WidgetTester tester, String keyOrText) async {
  final f = keyOrText.startsWith('#')
      ? find.byKey(ValueKey(keyOrText.substring(1)))
      : find.text(keyOrText).last;
  await tester.tap(f);
  await tester.pumpAndSettle();
}

void main() {
  setUpAll(() async {
    if (_out != null) await _loadFonts();
  });

  for (final mode in ['light', 'dark']) {
    testWidgets('phone screens, $mode', (tester) async {
      final store = await newStore(platform: UiPlatform.android);
      await store.set('theme_mode', mode);
      await pumpApp(tester, store: store);
      await _shot(tester, 'phone_${mode}_1_photos');
      await _tap(tester, 'Ещё');
      await _shot(tester, 'phone_${mode}_2_more');
      await _tap(tester, 'Настройки');
      await _shot(tester, 'phone_${mode}_3_settings');
      await _tap(tester, '#category-appearance');
      await _shot(tester, 'phone_${mode}_4_appearance');
      await _tap(tester, '#setting-theme');
      await _shot(tester, 'phone_${mode}_5_theme_picker');
      await _tap(tester, 'Ещё');
      await _tap(tester, 'Ещё');
      await _tap(tester, 'О\u00a0программе');
      await _shot(tester, 'phone_${mode}_6_about');
    }, skip: _out == null);

    testWidgets('PC screens, $mode', (tester) async {
      final store = await newStore(platform: UiPlatform.windows);
      await store.set('theme_mode', mode);
      await pumpApp(
        tester,
        store: store,
        size: desktop,
        platform: UiPlatform.windows,
      );
      await _tap(tester, '#side-files');
      await _shot(tester, 'pc_${mode}_1_files');
      await _tap(tester, '#side-settings');
      await _shot(tester, 'pc_${mode}_2_settings');
      await _tap(tester, '#category-security');
      await _shot(tester, 'pc_${mode}_3_security');
    }, skip: _out == null);
  }

  testWidgets('phone, English, Urania', (tester) async {
    final store = await newStore(platform: UiPlatform.android);
    await store.set('language', 'en');
    await store.set('theme', 'urania');
    await store.set('theme_mode', 'dark');
    await pumpApp(tester, store: store);
    await _tap(tester, 'More');
    await _tap(tester, 'Settings');
    await _shot(tester, 'phone_en_settings');
  }, skip: _out == null);
}
