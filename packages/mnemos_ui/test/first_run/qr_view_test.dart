import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';
import 'package:qr/qr.dart';

void main() {
  testWidgets('a QR code with its label for screen readers, not the data', (
    tester,
  ) async {
    await tester.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: QrView(data: 'tg://login?token=abc', semanticLabel: 'QR'),
        ),
      ),
    );
    expect(find.bySemanticsLabel('QR'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('token')), findsNothing);
    expect(tester.getSize(find.byType(QrView)), const Size.square(220));
  });

  test('the modules painted are those of the code: finder patterns in '
      'three corners; repainted only for another code', () {
    final image = QrImage(
      QrCode(payload: QrPayload.fromString('mnemos recovery words')),
    );
    final n = image.moduleCount;
    for (final (r, c) in [(0, 0), (0, n - 7), (n - 7, 0)]) {
      for (var i = 0; i < 7; i++) {
        expect(image.isDark(r, c + i), isTrue); // top edge of the pattern
      }
    }
    final painter = QrPainter(image);
    final other = QrImage(QrCode(payload: QrPayload.fromString('x')));
    expect(painter.shouldRepaint(QrPainter(other)), isTrue);
    expect(painter.shouldRepaint(QrPainter(image)), isFalse);
  });
}
