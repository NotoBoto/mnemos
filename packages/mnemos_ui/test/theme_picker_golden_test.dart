// Golden tests of the theme picker (plan 3a, «Критерии готовности»).
// Compared on Linux only (flutter_test_config.dart). Update on Linux:
// flutter test --update-goldens test/theme_picker_golden_test.dart, or take
// the images of the `golden-failures` CI artifact.

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import 'flutter_test_config.dart';

Future<void> _pump(
  WidgetTester tester,
  SettingsStore store,
  Brightness b,
) async {
  tester.view
    ..physicalSize = const Size(412, 1000)
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildMnemosTheme(
          MuseTheme.byId(store.value('theme')! as String)!,
          b,
          amoled: store.value('amoled') == true,
        ),
        locale: const Locale('ru'),
        supportedLocales: MnemosL10n.supportedLocales,
        localizationsDelegates: const [
          MnemosL10n.delegate,
          ...GlobalMaterialLocalizations.delegates,
        ],
        home: ThemePickerScreen(store: store),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  for (final b in Brightness.values) {
    testWidgets('theme picker, ${b.name}', (tester) async {
      final store = SettingsStore(
        MemorySettingsFile({
          'device': {'theme_mode': b.name},
          'app': {'theme': 'calliope'},
        }),
        platform: UiPlatform.android,
      );
      await store.load();
      await _pump(tester, store, b);
      await expectLater(
        find.byType(ThemePickerScreen),
        matchesGoldenFile('goldens/theme_picker_${b.name}.png'),
      );
    }, skip: skipGoldens);
  }

  testWidgets('theme picker, AMOLED', (tester) async {
    final store = SettingsStore(
      MemorySettingsFile({
        'device': {'theme_mode': 'dark', 'amoled': true},
      }),
      platform: UiPlatform.windows,
    );
    await store.load();
    await _pump(tester, store, Brightness.dark);
    await expectLater(
      find.byType(ThemePickerScreen),
      matchesGoldenFile('goldens/theme_picker_amoled.png'),
    );
  }, skip: skipGoldens);
}
