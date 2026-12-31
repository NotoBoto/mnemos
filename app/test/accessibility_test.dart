// Accessibility of the new screens (requirements 8.7; plan, stage 3):
// tap targets, labels, text contrast, and font at 200% without overflow.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import 'support.dart';

typedef _Open = Future<void> Function(WidgetTester tester);

Future<void> _go(WidgetTester tester, List<String> taps) async {
  for (final t in taps) {
    Finder f() =>
        t.startsWith('#') ? find.byKey(ValueKey(t.substring(1))) : find.text(t);
    // With a very large font the item may be below the visible part.
    if (f().hitTestable().evaluate().isEmpty) {
      await tester.scrollUntilVisible(
        f(),
        200,
        scrollable: find.byType(Scrollable).hitTestable().last,
      );
    }
    await tester.tap(f().hitTestable().last);
    await tester.pumpAndSettle();
  }
}

final Map<String, _Open> _screens = {
  'photos': (t) async {},
  'files': (t) => _go(t, ['Файлы']),
  'transfers': (t) => _go(t, ['Загрузки']),
  'shared': (t) => _go(t, ['Общие']),
  'more': (t) => _go(t, ['Ещё']),
  'settings': (t) => _go(t, ['Ещё', 'Настройки']),
  'appearance': (t) => _go(t, ['Ещё', 'Настройки', '#category-appearance']),
  'theme picker': (t) =>
      _go(t, ['Ещё', 'Настройки', '#category-appearance', '#setting-theme']),
  'about': (t) => _go(t, ['Ещё', 'О\u00a0программе']),
};

void main() {
  test('the error of every text field is said (requirements 8.7): each is in '
      'LiveRegion.field', () {
    final missed = [
      for (final f in Directory('lib').listSync(recursive: true))
        if (f is File && f.path.endsWith('.dart'))
          if (f.readAsStringSync() case final s
              when 'errorText:'.allMatches(s).length !=
                  'LiveRegion.field('.allMatches(s).length)
            f.path,
    ];
    expect(missed, isEmpty);
  });

  for (final dark in [false, true]) {
    for (final e in _screens.entries) {
      testWidgets('guidelines: ${e.key} (${dark ? 'dark' : 'light'})', (
        tester,
      ) async {
        final store = await newStore(platform: UiPlatform.android);
        await store.set('theme_mode', dark ? 'dark' : 'light');
        final handle = tester.ensureSemantics();
        await pumpApp(tester, store: store);
        await e.value(tester);
        await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
        await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
        await expectLater(tester, meetsGuideline(textContrastGuideline));
        handle.dispose();
      });
    }
  }

  for (final dark in [false, true]) {
    testWidgets('guidelines: PC side panel and settings '
        '(${dark ? 'dark' : 'light'})', (tester) async {
      final store = await newStore();
      await store.set('theme_mode', dark ? 'dark' : 'light');
      final handle = tester.ensureSemantics();
      await pumpApp(
        tester,
        store: store,
        size: desktop,
        platform: UiPlatform.windows,
      );
      await _go(tester, ['#side-settings']);
      await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
      await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
      await expectLater(tester, meetsGuideline(textContrastGuideline));
      handle.dispose();
    });
  }

  // The in-app text size multiplies the system one: the largest pair.
  for (final e in _screens.entries) {
    testWidgets('font 150% in the app x 200% system: ${e.key}', (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final store = await newStore(platform: UiPlatform.android);
      await store.set('text_scale', 150);
      await pumpApp(tester, store: store);
      await e.value(tester);
      expect(tester.takeException(), isNull);
    });
  }

  for (final size in [phone, desktop]) {
    for (final e in _screens.entries) {
      if (size == desktop && e.key != 'settings' && e.key != 'theme picker') {
        continue;
      }
      testWidgets('font 200% without overflow: ${e.key} '
          '(${size == phone ? 'phone' : 'PC'})', (tester) async {
        tester.platformDispatcher.textScaleFactorTestValue = 2;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await pumpApp(
          tester,
          size: size,
          platform: size == phone ? UiPlatform.android : UiPlatform.windows,
        );
        if (size == phone) {
          await e.value(tester);
        } else {
          await _go(tester, [
            '#side-settings',
            if (e.key == 'theme picker') ...[
              '#category-appearance',
              '#setting-theme',
            ],
          ]);
        }
        expect(tester.takeException(), isNull);
      });
    }
  }
}
