// «Мнемосина» (requirements 9; plan 3a): 6 taps do not open the window,
// 7 do, a pause longer than a second starts over.

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos/src/about/easter_egg.dart';

import 'support.dart';

void main() {
  group('counter', () {
    final t0 = DateTime(2026, 12, 15, 12);
    DateTime at(int ms) => t0.add(Duration(milliseconds: ms));

    test('7 taps open, hints from the 4th', () {
      final c = EasterEggCounter();
      final out = [for (var i = 0; i < 7; i++) c.tap(at(i * 500))];
      expect(out.take(3).every((o) => o is TapNothing), isTrue);
      expect(
        [for (final o in out.skip(3).take(3)) (o as TapHint).left],
        [3, 2, 1],
      );
      expect(out.last, isA<TapOpen>());
      // Starts over after opening.
      expect(c.tap(at(3600)), isA<TapNothing>());
    });

    test('a pause longer than 1 second resets the count', () {
      final c = EasterEggCounter();
      for (var i = 0; i < 6; i++) {
        c.tap(at(i * 900));
      }
      expect(c.tap(at(5 * 900 + 1001)), isA<TapNothing>());
      expect(c.count, 1);
    });

    test('exactly 1 second still counts', () {
      final c = EasterEggCounter();
      for (var i = 0; i < 6; i++) {
        c.tap(at(i * 1000));
      }
      expect(c.tap(at(6000)), isA<TapOpen>());
    });
  });

  group('widget', () {
    Future<void> openAbout(WidgetTester tester) async {
      await pumpApp(tester);
      await tester.tap(find.text('Ещё').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('О\u00a0программе'));
      await tester.pumpAndSettle();
    }

    Future<void> taps(WidgetTester tester, int n, {int gapMs = 200}) async {
      for (var i = 0; i < n; i++) {
        await tester.tap(find.byKey(const ValueKey('about-version')));
        await tester.pump(Duration(milliseconds: gapMs));
      }
      await tester.pumpAndSettle();
    }

    testWidgets('6 taps do not open, 7 open the verse', (tester) async {
      await openAbout(tester);
      expect(find.text('Mnemos использует Telegram API'), findsOneWidget);
      await taps(tester, 6);
      expect(find.byKey(const ValueKey('mnemosyne-poem')), findsNothing);
      await tester.pump(const Duration(seconds: 2)); // pause: start over
      await taps(tester, 6);
      expect(find.byKey(const ValueKey('mnemosyne-poem')), findsNothing);
      await taps(tester, 1);
      expect(find.byKey(const ValueKey('mnemosyne-poem')), findsOneWidget);
      expect(find.text('Мнемосина'), findsOneWidget);
      expect(find.text(poemSignature), findsOneWidget);
      expect(
        find.textContaining('Манит дней прошедших, забытое нынче окружение'),
        findsOneWidget,
      );
      await tester.tap(find.text('Закрыть'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('mnemosyne-poem')), findsNothing);
    });

    testWidgets('the hint «Ещё N…» from the 4th tap', (tester) async {
      await openAbout(tester);
      for (var i = 0; i < 4; i++) {
        await tester.tap(find.byKey(const ValueKey('about-version')));
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('Ещё 3…'), findsOneWidget);
    });
  });
}
