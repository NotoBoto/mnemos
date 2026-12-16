// Short help in a bottom sheet (requirements 8.1).
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

void main() {
  testWidgets('opens as a bottom sheet with the text and closes', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: const [
          MnemosL10n.delegate,
          ...GlobalMaterialLocalizations.delegates,
        ],
        supportedLocales: MnemosL10n.supportedLocales,
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showHelpSheet(
              context,
              title: 'Как это устроено',
              paragraphs: const ['Первый абзац.', 'Второй абзац.'],
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.text('Как это устроено'), findsOneWidget);
    expect(find.text('Второй абзац.'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('help-close')));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
  });
}
