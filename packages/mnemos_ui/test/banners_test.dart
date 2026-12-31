// Banners under the screen title and toasts that replace each other
// (requirements 8.1; the user's check of 19.12.2026).

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

void main() {
  Widget app(Widget home, {List<BannerEntry> banners = const []}) =>
      MaterialApp(
        localizationsDelegates: MnemosL10n.localizationsDelegates,
        supportedLocales: MnemosL10n.supportedLocales,
        locale: const Locale('ru'),
        home: BannerHost(banners: banners, child: home),
      );

  testWidgets('BannerSlot: under the app bar, clear of the side insets, '
      'without the banners of the screen they lead to', (tester) async {
    final banners = [
      const BannerEntry(BannerTopic.protect, Text('red')),
      const BannerEntry(BannerTopic.recoveryKey, Text('yellow')),
    ];
    await tester.pumpWidget(
      app(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(800, 600),
            padding: EdgeInsets.only(top: 24, right: 48),
          ),
          child: Scaffold(
            appBar: AppBar(title: const Text('Title')),
            body: const BannerSlot(
              except: {BannerTopic.recoveryKey},
              child: Text('body'),
            ),
          ),
        ),
        banners: banners,
      ),
    );
    expect(find.text('red'), findsOneWidget);
    expect(find.text('yellow'), findsNothing);
    expect(
      tester.getTopLeft(find.text('red')).dy,
      greaterThanOrEqualTo(tester.getBottomLeft(find.byType(AppBar)).dy),
    );
    expect(
      tester.getTopRight(find.text('red')).dx,
      lessThanOrEqualTo(800 - 48 - 12),
    );
    expect(
      tester.getTopLeft(find.text('body')).dy,
      greaterThanOrEqualTo(tester.getBottomLeft(find.text('red')).dy),
    );
  });

  testWidgets('BannerSlot: no banners, the body as it is', (tester) async {
    await tester.pumpWidget(app(const BannerSlot(child: Text('body'))));
    expect(find.byType(SingleChildScrollView), findsNothing);
    expect(find.text('body'), findsOneWidget);
  });

  testWidgets('BannerSlot: many banners take at most half of the height and '
      'scroll', (tester) async {
    await tester.pumpWidget(
      app(
        const Scaffold(body: BannerSlot(child: Text('body'))),
        banners: [
          for (var i = 0; i < 20; i++)
            BannerEntry(
              BannerTopic.channel,
              SizedBox(height: 100, child: Text('b$i')),
            ),
        ],
      ),
    );
    expect(tester.takeException(), isNull);
    expect(find.text('body'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('body')).dy,
      lessThanOrEqualTo(600 * BannerSlot.maxShare + 1),
    );
  });

  testWidgets('BannerSlot: what does not fit is shown by a button, which '
      "leads to each next banner and goes at the end (the user's check of "
      '31.12.2026)', (tester) async {
    final next = find.byKey(const ValueKey('banners-next'));
    Widget slot(List<double> heights) => app(
      const Scaffold(body: BannerSlot(child: Text('body'))),
      banners: [
        for (final (i, h) in heights.indexed)
          BannerEntry(
            BannerTopic.channel,
            SizedBox(key: ValueKey('b$i'), height: h, child: Text('b$i')),
          ),
      ],
    );
    final handle = tester.ensureSemantics();
    // All fit: no button.
    await tester.pumpWidget(slot([100, 100]));
    await tester.pumpAndSettle();
    expect(next, findsNothing);
    // The area is 300 high; the first is higher than it.
    await tester.pumpWidget(slot([400, 200, 250]));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Следующее сообщение'), findsOneWidget);
    expect(tester.getSize(next).height, greaterThanOrEqualTo(48));
    double top(int i) => tester.getTopLeft(find.byKey(ValueKey('b$i'))).dy;
    // In a step first, so that its lower part is seen.
    await tester.tap(next);
    await tester.pumpAndSettle();
    expect(top(0), 8 - (300 - 56), reason: 'what the fade covered is next');
    await tester.tap(next);
    await tester.pumpAndSettle();
    expect(top(1), 8);
    await tester.tap(next);
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(find.byKey(const ValueKey('b2'))).dy, 300);
    expect(next, findsNothing);
    // Scrolled back by hand: the button is there again.
    await tester.drag(find.byKey(const ValueKey('b2')), const Offset(0, 200));
    await tester.pumpAndSettle();
    expect(next, findsOneWidget);
    // Fewer banners: it goes by itself.
    await tester.pumpWidget(slot([100]));
    await tester.pumpAndSettle();
    expect(next, findsNothing);
    handle.dispose();
  });

  // Review A of PR 165: the keyboard and a low area.
  final next = find.byKey(const ValueKey('banners-next'));
  Widget risks(int n) => app(
    const Scaffold(body: BannerSlot(child: Text('body'))),
    banners: [
      for (var i = 0; i < n; i++)
        BannerEntry(
          BannerTopic.channel,
          SeverityBanner(
            severity: Severity.risk,
            text: 'Text of the banner. ' * 12,
            actions: [
              TextButton(
                key: ValueKey('do$i'),
                onPressed: () {},
                child: Text('Do $i'),
              ),
            ],
          ),
        ),
    ],
  );
  bool focused(WidgetTester tester, Finder f) =>
      Focus.of(tester.element(f)).hasPrimaryFocus;

  testWidgets('BannerSlot: a control reached by Tab is clear of the fade', (
    tester,
  ) async {
    await tester.pumpWidget(risks(4));
    await tester.pumpAndSettle();
    for (var i = 0; i < 4; i++) {
      // The arrow, too, is on the way.
      for (var t = 0; t < 2 && !focused(tester, find.text('Do $i')); t++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
      }
      expect(focused(tester, find.text('Do $i')), isTrue, reason: '$i');
      // What is seen of it, without the room for a finger.
      final r = tester.getRect(
        find.descendant(
          of: find.byKey(ValueKey('do$i')),
          matching: find.byType(Material),
        ),
      );
      expect(r.top, greaterThanOrEqualTo(0));
      expect(
        r.bottom,
        lessThanOrEqualTo(next.evaluate().isEmpty ? 300 : 300 - 56),
        reason: '$i',
      );
    }
  });

  testWidgets('BannerSlot: the arrow pressed from the keyboard to the end '
      'gives the focus to the last banner', (tester) async {
    await tester.pumpWidget(risks(4));
    await tester.pumpAndSettle();
    Focus.of(
      tester.element(
        find.descendant(of: next, matching: find.byIcon(Icons.arrow_downward)),
      ),
    ).requestFocus();
    await tester.pumpAndSettle();
    for (var i = 0; i < 20 && next.evaluate().isNotEmpty; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
    }
    expect(next, findsNothing);
    expect(focused(tester, find.text('Do 3')), isTrue);
    expect(
      tester.getRect(find.byKey(const ValueKey('do3'))).bottom,
      lessThanOrEqualTo(300),
    );
  });

  testWidgets('BannerSlot: on a low area the arrow skips nothing', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(640, 300)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(risks(2));
    await tester.pumpAndSettle();
    final p = tester
        .state<ScrollableState>(
          find.descendant(
            of: find.byType(BannerSlot),
            matching: find.byType(Scrollable),
          ),
        )
        .position;
    expect(p.viewportDimension, 150);
    // How far the content was seen clear of the fade.
    var seen = 0.0;
    var taps = 0;
    while (next.evaluate().isNotEmpty && taps++ < 30) {
      expect(p.pixels, lessThanOrEqualTo(seen), reason: 'tap $taps');
      seen = p.pixels + 150 - 56;
      await tester.tap(next);
      await tester.pumpAndSettle();
    }
    expect(p.pixels, p.maxScrollExtent);
    expect(p.pixels, lessThanOrEqualTo(seen));
  });

  testWidgets('replaceSnackBar: a new toast replaces the shown one, none '
      'queue', (tester) async {
    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (c) {
              ctx = c;
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    final m = ScaffoldMessenger.of(ctx);
    for (var i = 0; i < 5; i++) {
      m.replaceSnackBar(SnackBar(content: Text('t$i')));
    }
    await tester.pumpAndSettle();
    expect(find.text('t4'), findsOneWidget);
    for (var i = 0; i < 4; i++) {
      expect(find.text('t$i'), findsNothing);
    }
    // After it goes, nothing comes back.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('MarkDot: a dot said to a screen reader, only with a label', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(home: MarkDot(child: Icon(Icons.more_horiz))),
    );
    expect(find.byType(Badge), findsNothing);
    await tester.pumpWidget(
      const MaterialApp(
        home: MarkDot(label: 'Save the key', child: Icon(Icons.more_horiz)),
      ),
    );
    expect(find.byType(Badge), findsOneWidget);
    expect(find.bySemanticsLabel('Save the key'), findsOneWidget);
  });
}
