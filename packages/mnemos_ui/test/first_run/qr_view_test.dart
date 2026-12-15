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

  test('the SVG for the printed page has the same modules, a quiet zone '
      'and nothing but shapes', () {
    const data = 'mnemos recovery words';
    final image = QrImage(QrCode(payload: QrPayload.fromString(data)));
    final svg = qrSvg(data);
    final n = image.moduleCount + 8;
    expect(svg, contains('viewBox="0 0 $n $n"'));
    var dark = 0;
    for (var r = 0; r < image.moduleCount; r++) {
      for (var c = 0; c < image.moduleCount; c++) {
        if (image.isDark(r, c)) {
          dark++;
          expect(svg, contains('M${c + 4} ${r + 4}h1v1h-1z'));
        }
      }
    }
    expect(RegExp('h1v1h-1z').allMatches(svg).length, dark);
    expect(svg.contains('href'), isFalse);
  });
}
