// Banners under the screen title and toasts that replace each other
// (requirements 8.1; the user's check of 19.12.2026).

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

void main() {
  Widget app(Widget home, {List<BannerEntry> banners = const []}) =>
      MaterialApp(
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
