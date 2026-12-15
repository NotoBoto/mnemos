// Layout found on the live phone (Android 16, system font 110%): the theme
// mode label in two lines and «Воспоминания» cut at the right edge.

import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/app.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import 'support.dart';

void main() {
  for (final scale in [1.0, 1.1, 1.5, 2.0]) {
    testWidgets('theme mode labels stay on one line at font $scale', (
      tester,
    ) async {
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final store = await pumpApp(tester);
      final l = await MnemosL10n.delegate.load(const Locale('ru'));
      final mode = store.definition('theme_mode')!;
      ProviderScope.containerOf(tester.element(find.byType(MnemosApp)))
          .read(routerProvider)
          .go('/more/settings/theme');
      await tester.pumpAndSettle();
      // One line, nothing cut: the whole text fits the width it got and
      // is as tall as one line of «Тёмная».
      void whole(String text) {
        final p = tester.renderObject<RenderParagraph>(find.text(text).first);
        final need = p.getMaxIntrinsicWidth(double.infinity);
        expect(need, lessThanOrEqualTo(p.size.width + 0.5), reason: text);
      }

      final system = mode.labelOf(l, 'system');
      // The test font is about twice as wide as the phone's: at 200% a
      // label alone is wider than the screen here, so only «no overflow».
      if (scale >= 2) {
        expect(tester.takeException(), isNull);
        return;
      }
      final dark = mode.labelOf(l, 'dark');
      whole(system);
      whole(dark);
      expect(
        tester.getSize(find.text(system).first).height,
        closeTo(tester.getSize(find.text(dark).first).height, 0.5),
      );
      expect(tester.takeException(), isNull);
    });
  }

  // The test font is wider than the phone's: whether the tabs fit without
  // scrolling is checked on the phone; here — that the last one is
  // reachable at any size.
  testWidgets('the last photo tab is reachable at 200% font', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await pumpApp(tester);
    final l = await MnemosL10n.delegate.load(const Locale('ru'));
    await tester.ensureVisible(find.text(l.photosMemories));
    await tester.pumpAndSettle();
    final right = tester.getRect(find.text(l.photosMemories)).right;
    expect(right, lessThanOrEqualTo(phone.width));
    expect(
      tester.getRect(find.text(l.photosMemories)).left,
      greaterThanOrEqualTo(0),
    );
  });
}
