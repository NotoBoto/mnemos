// The key's three columns on the narrowest phone (requirements 8.4, the
// designer: «узкий экран 360 dp проверим»). The golden is compared on Linux
// only (flutter_test_config.dart).

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import 'flutter_test_config.dart';

// Eight-letter BIP39 words, the longest there are.
const _longest = [
  'abstract',
  'category',
  'champion',
  'disagree',
  'document',
  'electric',
  'exchange',
  'frequent',
  'hospital',
  'industry',
  'mountain',
  'multiply',
  'question',
  'remember',
  'shoulder',
  'strategy',
  'mushroom',
  'umbrella',
  'universe',
  'broccoli',
  'kangaroo',
  'business',
  'mosquito',
  'congress',
];

Future<void> _pump(WidgetTester tester, double width, double scale) async {
  tester.view
    ..physicalSize = Size(width, 700)
    ..devicePixelRatio = 1;
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildMnemosTheme(MuseTheme.byId('mnemosyne')!, Brightness.light),
      home: const Scaffold(
        body: Padding(
          padding: EdgeInsets.all(24),
          child: RecoveryWordsGrid(words: _longest),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  test('the sample is 24 of the longest words', () {
    expect(_longest, hasLength(24));
    expect(_longest.toSet(), hasLength(24));
  });

  testWidgets('numbered in rows: 1 2 3, then 4', (tester) async {
    await _pump(tester, 412, 1);
    final one = tester.getTopLeft(find.text('abstract'));
    final two = tester.getTopLeft(find.text('category'));
    final four = tester.getTopLeft(find.text('disagree'));
    expect(two.dy, one.dy);
    expect(two.dx, greaterThan(one.dx));
    expect(four.dy, greaterThan(one.dy));
    expect(four.dx, one.dx);
  });

  for (final scale in [1.0, 2.0]) {
    testWidgets('360 dp at ${scale}x: no overflow, every word whole', (
      tester,
    ) async {
      await _pump(tester, 360, scale);
      expect(tester.takeException(), isNull);
      for (final w in _longest) {
        expect(find.text(w), findsOneWidget);
      }
    });
  }

  testWidgets('golden: 360 dp', (tester) async {
    await _pump(tester, 360, 1);
    await expectLater(
      find.byType(RecoveryWordsGrid),
      matchesGoldenFile('goldens/recovery_words_360.png'),
    );
  }, skip: skipGoldens);
}
