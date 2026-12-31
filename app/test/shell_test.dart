import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/shell/shell.dart';
import 'package:mnemos/src/version.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import 'support.dart';

void main() {
  testWidgets('phone: five bottom tabs with titles and empty states', (
    tester,
  ) async {
    await pumpApp(tester);
    expect(find.byType(NavigationBar), findsOneWidget);
    expect(find.byType(SidePanel), findsNothing);
    for (final t in ['Фото', 'Файлы', 'Загрузки', 'Общие', 'Ещё']) {
      expect(
        find.descendant(of: find.byType(NavigationBar), matching: find.text(t)),
        findsOneWidget,
      );
    }
    // Start section: «Фото» with its tabs.
    expect(find.text('Лента'), findsOneWidget);
    expect(find.text('Воспоминания'), findsOneWidget);

    await tester.tap(find.text('Файлы').last);
    await tester.pumpAndSettle();
    expect(find.text('Здесь появятся ваши файлы и\u00a0папки'), findsOneWidget);

    await tester.tap(find.text('Общие').last);
    await tester.pumpAndSettle();
    expect(find.text('Я поделился'), findsOneWidget);
    expect(find.text('Доступные мне'), findsOneWidget);

    await tester.tap(find.text('Ещё').last);
    await tester.pumpAndSettle();
    for (final t in [
      'Бэкап устройства',
      'Освободить место',
      'Скрытая папка',
      'Корзина',
      'Экспорт',
      'Настройки',
      'О\u00a0программе',
    ]) {
      expect(find.text(t), findsOneWidget, reason: t);
    }
    await tester.tap(find.text('Корзина'));
    await tester.pumpAndSettle();
    expect(find.text('Этот раздел появится позже'), findsOneWidget);
    // The tab bar stays.
    expect(find.byType(NavigationBar), findsOneWidget);
  });

  testWidgets('a section left while its tabs still settle after a swipe: no '
      'setState during build, the tab keeps settling after the return (the '
      "user's check of 31.12.2026)", (tester) async {
    await pumpApp(tester);
    final view = find.byType(TabBarView);
    await tester.drag(view, const Offset(-250, 0));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    // Not from [view]: asking would subscribe it to the scope.
    final controller = DefaultTabController.of(
      tester.element(find.byType(TabBar)),
    );
    expect(controller.offset, isNot(0), reason: 'must still be settling');
    await tester.tap(find.text('Файлы').last);
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Фото').last);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(controller.index, 1);
    expect(controller.offset, 0);
    expect(find.text('Этот раздел появится позже'), findsOneWidget);
  });

  testWidgets('PC: side panel with quick access and settings at the bottom', (
    tester,
  ) async {
    await pumpApp(tester, size: desktop, platform: UiPlatform.windows);
    expect(find.byType(NavigationBar), findsNothing);
    expect(find.byType(SidePanel), findsOneWidget);
    for (final k in [
      'side-photos',
      'side-files',
      'side-transfers',
      'side-shared',
      'side-favorites',
      'side-recent',
      'side-pc-backup',
      'side-hidden',
      'side-trash',
      'side-settings',
    ]) {
      expect(find.byKey(ValueKey(k)), findsOneWidget, reason: k);
    }
    await tester.tap(find.byKey(const ValueKey('side-settings')));
    await tester.pumpAndSettle();
    expect(find.text('Внешний вид'), findsOneWidget);
    expect(find.byType(SidePanel), findsOneWidget);
  });

  testWidgets('the start section setting opens that section', (tester) async {
    final store = await newStore(
      platform: UiPlatform.android,
      data: {
        'device': {'start_section': 'files'},
      },
    );
    await pumpApp(tester, store: store);
    expect(find.text('Здесь появятся ваши файлы и\u00a0папки'), findsOneWidget);
  });

  testWidgets('INVARIANTS #37: Ctrl+2 and Ctrl+, work with a Cyrillic layout', (
    tester,
  ) async {
    await pumpApp(tester, size: desktop, platform: UiPlatform.windows);
    Future<void> ctrl(LogicalKeyboardKey logical, PhysicalKeyboardKey p) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(logical, physicalKey: p, platform: 'ios');
      await tester.sendKeyUpEvent(logical, physicalKey: p, platform: 'ios');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
    }

    await ctrl(LogicalKeyboardKey.digit2, PhysicalKeyboardKey.digit2);
    expect(find.text('Здесь появятся ваши файлы и\u00a0папки'), findsOneWidget);
    // «б» sits on the comma key in the Russian layout.
    await ctrl(const LogicalKeyboardKey(0x0431), PhysicalKeyboardKey.comma);
    expect(find.text('Внешний вид'), findsOneWidget);
    // Ctrl+F («а») focuses the settings search.
    await ctrl(const LogicalKeyboardKey(0x0430), PhysicalKeyboardKey.keyF);
    final field = tester.widget<EditableText>(
      find.descendant(
        of: find.byKey(const ValueKey('settings-search')),
        matching: find.byType(EditableText),
      ),
    );
    expect(field.focusNode.hasFocus, isTrue);

    // A hidden settings page keeps its search field mounted: Ctrl+F must not
    // focus it (another branch, or a category page on top).
    field.focusNode.unfocus();
    await ctrl(LogicalKeyboardKey.digit1, PhysicalKeyboardKey.digit1);
    await ctrl(const LogicalKeyboardKey(0x0430), PhysicalKeyboardKey.keyF);
    expect(field.focusNode.hasFocus, isFalse);
    await ctrl(const LogicalKeyboardKey(0x0431), PhysicalKeyboardKey.comma);
    await tester.tap(find.byKey(const ValueKey('category-appearance')));
    await tester.pumpAndSettle();
    await ctrl(const LogicalKeyboardKey(0x0430), PhysicalKeyboardKey.keyF);
    expect(field.focusNode.hasFocus, isFalse);
  });

  test('appVersion matches pubspec.yaml', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final v = RegExp(
      r'^version:\s*([^+\s]+)',
      multiLine: true,
    ).firstMatch(pubspec)![1];
    expect(appVersion, v);
  });

  testWidgets('English interface by the language setting', (tester) async {
    final store = await pumpApp(tester);
    await store.set('language', 'en');
    await tester.pumpAndSettle();
    expect(find.text('Files'), findsOneWidget);
    expect(find.text('Feed'), findsOneWidget);
  });

  testWidgets('theme follows the settings', (tester) async {
    final store = await pumpApp(tester);
    await store.set('theme_mode', 'light');
    await store.set('theme', 'urania');
    await tester.pumpAndSettle();
    final ctx = tester.element(find.byType(NavigationBar));
    final scheme = Theme.of(ctx).colorScheme;
    expect(scheme.brightness, Brightness.light);
    expect(scheme.surface, MuseTheme.urania.lightBackground);
    await store.set('theme_mode', 'dark');
    await store.set('amoled', true);
    await tester.pumpAndSettle();
    expect(Theme.of(ctx).colorScheme.surface, amoledBlack);
  });

  testWidgets('text size multiplies the system scale', (tester) async {
    final store = await pumpApp(tester);
    await store.set('text_scale', 150);
    await tester.pumpAndSettle();
    final ctx = tester.element(find.byType(NavigationBar));
    expect(MediaQuery.textScalerOf(ctx).scale(10), closeTo(15, 0.001));
  });
}
