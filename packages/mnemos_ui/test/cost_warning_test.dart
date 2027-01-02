// CostWarning (requirements 3.7, 8.7): when it asks, what the tick does,
// the keyboard, a screen reader, a large font.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

void main() {
  late SettingsStore store;
  bool? answer;

  /// A test with a store made inside it: futures of [setUp] never end in
  /// the fake time of [testWidgets].
  void check(String what, WidgetTesterCallback body) =>
      testWidgets(what, (tester) async {
        answer = null;
        store = SettingsStore(MemorySettingsFile());
        await body(tester);
      });

  Future<void> open(
    WidgetTester tester, {
    Brightness brightness = Brightness.light,
    double scale = 1,
  }) async {
    final l = lookupMnemosL10n(const Locale('ru'));
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: MnemosL10n.localizationsDelegates,
        supportedLocales: MnemosL10n.supportedLocales,
        theme: buildMnemosTheme(MuseTheme.mnemosyne, brightness),
        home: MediaQuery.withClampedTextScaling(
          minScaleFactor: scale,
          child: Builder(
            builder: (context) => TextButton(
              onPressed: () async => answer = await confirmCost(
                context,
                store,
                id: 'always_online',
                title: l.cwAlwaysTitle,
                body: l.cwAlwaysBody,
                costs: [
                  (Icons.battery_alert_outlined, l.cwAlwaysBattery),
                  (Icons.swap_vert, l.cwAlwaysTraffic),
                  (Icons.notifications_outlined, l.cwAlwaysNotification),
                ],
                action: l.cwTurnOn,
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  final dialog = find.byType(CostWarning);
  final tick = find.byKey(const ValueKey('cost-dont-ask'));
  final yes = find.byKey(const ValueKey('cost-confirm'));
  final no = find.byKey(const ValueKey('cost-cancel'));

  Future<void> tap(WidgetTester tester, Finder f) async {
    await tester.tap(f);
    await tester.pumpAndSettle();
  }

  check('a yes goes on and asks the next time; with the tick it does '
      'not, until the warnings are reset', (tester) async {
    await open(tester);
    await tap(tester, yes);
    expect(answer, isTrue);
    expect(store.asks('always_online'), isTrue);
    await open(tester);
    await tap(tester, tick);
    await tap(tester, yes);
    expect(answer, isTrue);
    answer = null;
    await open(tester);
    expect(dialog, findsNothing);
    expect(answer, isTrue);
    await store.askAgain();
    await open(tester);
    expect(dialog, findsOneWidget);
  });

  check('a no, also beside the dialog, stops; its tick is not kept', (
    tester,
  ) async {
    await open(tester);
    await tap(tester, tick);
    await tap(tester, no);
    expect(answer, isFalse);
    await open(tester);
    await tap(tester, tick);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(answer, isFalse);
    expect(store.asks('always_online'), isTrue);
  });

  check('the warnings are off: no dialog', (tester) async {
    await store.set('cost_warnings', false);
    await open(tester);
    expect(dialog, findsNothing);
    expect(answer, isTrue);
  });

  check('the keyboard: Tab to the tick, to «Отмена», to «Включить»; '
      'Esc says no', (tester) async {
    await open(tester);
    Future<void> key(LogicalKeyboardKey k) async {
      await tester.sendKeyEvent(k);
      await tester.pumpAndSettle();
    }

    await key(LogicalKeyboardKey.tab);
    await key(LogicalKeyboardKey.space);
    expect(tester.widget<CheckboxListTile>(tick).value, isTrue);
    await key(LogicalKeyboardKey.tab);
    await key(LogicalKeyboardKey.tab);
    await key(LogicalKeyboardKey.enter);
    expect(dialog, findsNothing);
    expect(answer, isTrue);
    expect(store.asks('always_online'), isFalse);

    await store.askAgain();
    await open(tester);
    await key(LogicalKeyboardKey.escape);
    expect(dialog, findsNothing);
    expect(answer, isFalse);
  });

  for (final b in Brightness.values) {
    check('a screen reader reads every cost, the tick and its state; '
        'targets and contrast, ${b.name}', (tester) async {
      final semantics = tester.ensureSemantics();
      await open(tester, brightness: b);
      final l = lookupMnemosL10n(const Locale('ru'));
      for (final s in [
        l.cwAlwaysTitle,
        l.cwAlwaysBody,
        l.cwAlwaysBattery,
        l.cwAlwaysTraffic,
        l.cwAlwaysNotification,
      ]) {
        expect(find.bySemanticsLabel(RegExp(RegExp.escape(s))), findsWidgets);
      }
      expect(
        tester.getSemantics(tick),
        isSemantics(
          label: l.cwDontAsk,
          hasCheckedState: true,
          isChecked: false,
          hasTapAction: true,
        ),
      );
      await tap(tester, tick);
      expect(tester.getSemantics(tick), isSemantics(isChecked: true));
      await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
      await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
      await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
      await expectLater(tester, meetsGuideline(textContrastGuideline));
      semantics.dispose();
    });
  }

  check('font 200 % on a small phone: nothing overflows, everything '
      'can be reached', (tester) async {
    tester.view
      ..physicalSize = const Size(320, 568)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await open(tester, scale: 2);
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(tick);
    await tap(tester, tick);
    await tester.ensureVisible(yes);
    await tap(tester, yes);
    expect(answer, isTrue);
    expect(store.asks('always_online'), isFalse);
  });
}
