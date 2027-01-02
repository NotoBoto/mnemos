import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos/src/core/always_online.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import 'support.dart';

Future<void> openSettings(WidgetTester tester) async {
  await tester.tap(find.text('Ещё').last);
  await tester.pumpAndSettle();
  await tester.tap(find.text('Настройки'));
  await tester.pumpAndSettle();
}

/// Scrolls the list of the screen on top to [f] and taps it.
Future<void> tapInList(WidgetTester tester, Finder f) async {
  await tester.dragUntilVisible(
    f,
    find.byType(ListView).hitTestable().last,
    const Offset(0, -200),
  );
  await tester.pumpAndSettle();
  await tester.tap(f);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('every category shown on Android in debug builds', (
    tester,
  ) async {
    await pumpApp(tester);
    await openSettings(tester);
    // PC-only categories (6, 15) are not shown on a phone.
    final shown = <String>[];
    for (final c in SettingCategory.values) {
      final f = find.byKey(ValueKey('category-${c.id}'), skipOffstage: false);
      if (f.evaluate().isNotEmpty) shown.add(c.id);
    }
    expect(shown, hasLength(16));
    expect(shown, isNot(contains('pcBackup')));
    expect(shown, isNot(contains('window')));
  });

  testWidgets('search finds any setting by title or description', (
    tester,
  ) async {
    await pumpApp(tester);
    await openSettings(tester);
    await tester.enterText(
      find.descendant(
        of: find.byKey(const ValueKey('settings-search')),
        matching: find.byType(EditableText),
      ),
      'корзин',
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('setting-trash_days')), findsOneWidget);
    expect(find.byKey(const ValueKey('setting-empty_trash')), findsOneWidget);
    // By description.
    await tester.enterText(find.byType(EditableText).first, 'AMOLED');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('setting-amoled')), findsOneWidget);
    await tester.enterText(find.byType(EditableText).first, 'zzzz');
    await tester.pumpAndSettle();
    expect(find.text('Ничего не найдено'), findsOneWidget);
  });

  testWidgets('every visible setting is found by its own title', (
    tester,
  ) async {
    final store = await pumpApp(tester);
    final l = lookupMnemosL10n(const Locale('ru'));
    for (final d in visibleSettings(store)) {
      expect(searchSettings(store, l, d.title(l)), contains(d), reason: d.key);
    }
    expect(visibleSettings(store, showSoon: false).every((d) => d.ready), true);
  });

  testWidgets('choice setting through its dialog; profile setting needs a '
      'storage', (tester) async {
    final store = await pumpApp(tester);
    await openSettings(tester);
    await tester.tap(find.byKey(const ValueKey('category-appearance')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('setting-density')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('option-compact')));
    await tester.pumpAndSettle();
    expect(store.value('density'), 'compact');
    expect(find.text('Компактная'), findsOneWidget);

    await tapInList(tester, find.byKey(const ValueKey('setting-animations')));
    expect(store.value('animations'), false);

    // Trash term: synced profile setting, disabled until a storage exists.
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    await tapInList(tester, find.byKey(const ValueKey('category-trash')));
    expect(
      find.textContaining('Станет доступно после подключения хранилища'),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('setting-trash_days')));
    await tester.pumpAndSettle();
    expect(find.byType(SimpleDialog), findsNothing);
  });

  group('«Энергия и трафик»', () {
    late List<String> calls;
    final toggle = find.byKey(const ValueKey('setting-always_online'));

    Future<SettingsStore> open(
      WidgetTester tester, {
      UiPlatform platform = UiPlatform.android,
      Object? permission = true,
    }) async {
      calls = [];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        alwaysOnlineChannel,
        (c) async {
          calls.add(c.method);
          return permission;
        },
      );
      final store = await pumpApp(tester, platform: platform);
      final c = ProviderScope.containerOf(
        tester.element(find.byType(MnemosApp)),
      );
      c.read(routerProvider).go('/more/settings/energy');
      await tester.pumpAndSettle();
      return store;
    }

    testWidgets('«Всегда на связи» is turned on only after the warning; off '
        'at once; the tick is taken back by the reset', (tester) async {
      final store = await open(tester);
      expect(store.value('always_online'), false);
      await tapInList(tester, toggle);
      await tester.tap(find.byKey(const ValueKey('cost-cancel')));
      await tester.pumpAndSettle();
      expect(store.value('always_online'), false);
      expect(calls, isEmpty);

      await tapInList(tester, toggle);
      expect(find.textContaining('Постоянное уведомление'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('cost-dont-ask')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('cost-confirm')));
      await tester.pumpAndSettle();
      expect(store.value('always_online'), true);
      // No profile is open: no service.
      expect(calls, ['askNotifications']);

      await tapInList(tester, toggle);
      expect(store.value('always_online'), false);
      await tapInList(tester, toggle);
      expect(find.byType(CostWarning), findsNothing);
      expect(store.value('always_online'), true);
      await tapInList(tester, toggle);

      await tapInList(
        tester,
        find.byKey(const ValueKey('setting-reset_dont_ask')),
      );
      expect(find.text('Mnemos снова будет предупреждать'), findsOneWidget);
      await tapInList(tester, toggle);
      expect(find.byType(CostWarning), findsOneWidget);
    });

    testWidgets('notifications refused: on all the same', (tester) async {
      final store = await open(tester, permission: false);
      await store.set('cost_warnings', false);
      await tapInList(tester, toggle);
      expect(store.value('always_online'), true);
    });

    testWidgets('a PC: no notification is promised or asked for; iOS has no '
        'such setting, an imported value does nothing', (tester) async {
      final store = await open(tester, platform: UiPlatform.windows);
      await tapInList(tester, toggle);
      expect(find.textContaining('Постоянное уведомление'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('cost-confirm')));
      await tester.pumpAndSettle();
      expect(store.value('always_online'), true);
      expect(alwaysOnlineOf(store), isTrue);
      expect(calls, isEmpty);

      final ios = await newStore(platform: UiPlatform.ios);
      await ios.importJson(store.exportJson());
      expect(ios.value('always_online'), true);
      expect(alwaysOnlineOf(ios), isFalse);
      expect(
        visibleSettings(ios).map((d) => d.key),
        isNot(contains('always_online')),
      );
    });
  });

  testWidgets('theme picker: cards of all ten themes, selection is saved', (
    tester,
  ) async {
    final store = await pumpApp(tester);
    await openSettings(tester);
    await tester.tap(find.byKey(const ValueKey('category-appearance')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('setting-theme')));
    await tester.pumpAndSettle();
    for (final m in MuseTheme.values) {
      expect(
        find.byKey(ValueKey('muse-${m.id}'), skipOffstage: false),
        findsOneWidget,
      );
    }
    await tester.tap(find.byKey(const ValueKey('muse-erato')));
    await tester.pumpAndSettle();
    expect(store.value('theme'), 'erato');
    await tester.tap(find.text('Тёмная'));
    await tester.pumpAndSettle();
    expect(store.value('theme_mode'), 'dark');
  });

  testWidgets('export, then import into a fresh store', (tester) async {
    String? clipboard;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    final store = await pumpApp(tester);
    await store.set('theme', 'clio');
    await store.set('text_scale', 115);
    await openSettings(tester);
    await tapInList(tester, find.byKey(const ValueKey('category-data')));
    await tapInList(
      tester,
      find.byKey(const ValueKey('setting-settings_export')),
    );
    await tester.tap(find.text('Скопировать'));
    await tester.pumpAndSettle();
    expect(clipboard, contains('"theme": "clio"'));
    await tester.tap(find.text('Закрыть'));
    await tester.pumpAndSettle();

    await store.resetAll();
    expect(store.value('theme'), 'mnemosyne');
    await tester.tap(find.byKey(const ValueKey('setting-settings_import')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('import-text')),
      clipboard!,
    );
    await tester.tap(find.byKey(const ValueKey('import-apply')));
    await tester.pumpAndSettle();
    expect(store.value('theme'), 'clio');
    expect(store.value('text_scale'), 115);
    expect(find.text('Применено: 2. Пропущено: 0'), findsOneWidget);
  });

  testWidgets('hotkeys screen shows Latin names', (tester) async {
    await pumpApp(tester, size: desktop, platform: UiPlatform.windows);
    await tester.tap(find.byKey(const ValueKey('side-settings')));
    await tester.pumpAndSettle();
    await tapInList(tester, find.byKey(const ValueKey('category-window')));
    await tester.tap(find.byKey(const ValueKey('setting-hotkeys')));
    await tester.pumpAndSettle();
    expect(find.text('Ctrl+F'), findsOneWidget);
    expect(find.text('Ctrl+C'), findsOneWidget);
    expect(find.text('Ctrl+,'), findsOneWidget);
  });
}
