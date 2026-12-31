// Live regions a screen reader says on every platform (requirements 8.7;
// the user's check of 31.12.2026: Narrator was silent).

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

void main() {
  const windows = TargetPlatformVariant({TargetPlatform.windows});
  Widget app(List<Widget> children, {bool shown = true}) => MaterialApp(
    home: TickerMode(
      enabled: shown,
      child: Scaffold(body: Column(children: children)),
    ),
  );
  Widget region(String? text) =>
      LiveRegion(text: text, child: Text(text ?? '-'));
  List<String> said(WidgetTester tester) => [
    for (final a in tester.takeAnnouncements()) a.message,
  ];

  testWidgets('Windows: said when it appears and when it changes, once', (
    tester,
  ) async {
    await tester.pumpWidget(app([region(null)]));
    expect(said(tester), isEmpty);
    await tester.pumpWidget(app([region('wrong')]));
    expect(said(tester), ['wrong']);
    await tester.pumpWidget(app([region('wrong')]));
    expect(said(tester), isEmpty);
    // The same error after another try.
    await tester.pumpWidget(app([region(null)]));
    await tester.pumpWidget(app([region('wrong')]));
    expect(said(tester), ['wrong']);
  }, variant: windows);

  testWidgets('Windows: those of one frame are said together', (tester) async {
    await tester.pumpWidget(
      app([
        const SeverityBanner(severity: Severity.risk, title: 'T', text: 'a'),
        const SeverityBanner(severity: Severity.info, text: 'not said'),
        region('b'),
      ]),
    );
    expect(said(tester), ['T\na\nb']);
  }, variant: windows);

  testWidgets('Windows: silent while hidden (another section, the app lock), '
      'said once shown', (tester) async {
    await tester.pumpWidget(app([region('secret')], shown: false));
    expect(said(tester), isEmpty);
    await tester.pumpWidget(app([region('secret')]));
    expect(said(tester), ['secret']);
  }, variant: windows);

  testWidgets('Windows: a countdown is said once, the next one again', (
    tester,
  ) async {
    Widget pause(String text, {bool countdown = true}) => app([
      SeverityBanner(
        severity: Severity.waiting,
        text: text,
        countdown: countdown,
      ),
    ]);
    await tester.pumpWidget(pause('1:01'));
    await tester.pumpWidget(pause('1:00'));
    await tester.pumpWidget(pause('59 s'));
    expect(said(tester), ['1:01']);
    await tester.pumpWidget(pause('tries left', countdown: false));
    await tester.pumpWidget(pause('5:00'));
    expect(said(tester), ['tries left', '5:00']);
  }, variant: windows);

  testWidgets('elsewhere: a live region, no announcement on top', (
    tester,
  ) async {
    await tester.pumpWidget(app([region('text')]));
    expect(said(tester), isEmpty);
    expect(
      tester.getSemantics(find.text('text')),
      isSemantics(label: 'text', isLiveRegion: true),
    );
  }, variant: TargetPlatformVariant.all(excluding: windows.values));
}
