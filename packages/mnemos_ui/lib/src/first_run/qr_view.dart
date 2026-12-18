/// A QR code drawn by Mnemos itself from the `qr` package's modules
/// (user's decision 15.12.2026: `qr` + own drawing, no `qr_flutter`).
library;

import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:qr/qr.dart';

/// Shows [data] as a QR code: dark modules on white with a quiet zone of
/// four modules, whatever the theme (scanners need the contrast).
class QrView extends StatelessWidget {
  const QrView({
    super.key,
    required this.data,
    required this.semanticLabel,
    this.size = 220,
    this.errorCorrection = QrErrorCorrectLevel.medium,
  });

  final String data;

  /// What the code holds, for screen readers (never the secret itself).
  final String semanticLabel;
  final double size;
  final QrErrorCorrectLevel errorCorrection;

  @override
  Widget build(BuildContext context) {
    final image = QrImage(
      QrCode(
        payload: QrPayload.fromString(data),
        errorCorrectLevel: errorCorrection,
      ),
    );
    return Semantics(
      label: semanticLabel,
      image: true,
      child: SizedBox.square(
        dimension: size,
        child: CustomPaint(painter: QrPainter(image)),
      ),
    );
  }
}

/// Paints the modules of [image] with a quiet zone.
class QrPainter extends CustomPainter {
  QrPainter(this.image);
  final QrImage image;

  static const quiet = 4;

  @override
  void paint(Canvas canvas, Size size) {
    final n = image.moduleCount + 2 * quiet;
    final cell = size.shortestSide / n;
    canvas.drawRect(
      Offset.zero & size,
      Paint()..color = const Color(0xFFFFFFFF),
    );
    final dark = Paint()
      ..color = const Color(0xFF000000)
      ..isAntiAlias = false;
    for (var r = 0; r < image.moduleCount; r++) {
      for (var c = 0; c < image.moduleCount; c++) {
        if (!image.isDark(r, c)) continue;
        canvas.drawRect(
          Rect.fromLTWH((c + quiet) * cell, (r + quiet) * cell, cell, cell),
          dark,
        );
      }
    }
  }

  @override
  bool shouldRepaint(QrPainter old) => !identical(old.image, image);
}

/// The same code as an SVG image (black on white, quiet zone 4), for the
/// printed recovery key page.
String qrSvg(
  String data, {
  QrErrorCorrectLevel errorCorrection = QrErrorCorrectLevel.medium,
}) {
  final image = QrImage(
    QrCode(
      payload: QrPayload.fromString(data),
      errorCorrectLevel: errorCorrection,
    ),
  );
  const quiet = 4;
  final n = image.moduleCount + 2 * quiet;
  final d = StringBuffer();
  for (var y = 0; y < image.moduleCount; y++) {
    for (var x = 0; x < image.moduleCount; x++) {
      if (image.isDark(y, x)) d.write('M${x + quiet} ${y + quiet}h1v1h-1z');
    }
  }
  // Inline in HTML: no namespace needed, so the page has no address.
  return '<svg viewBox="0 0 $n $n" '
      'shape-rendering="crispEdges"><rect width="$n" height="$n" '
      'fill="#fff"/><path d="$d" fill="#000"/></svg>';
}

/// The modules of the same code, row by row, 1 for dark, without the quiet
/// zone: the PC prints them itself (key_printer.dart). Zero [dark] after.
({int size, Uint8List dark}) qrModules(
  String data, {
  QrErrorCorrectLevel errorCorrection = QrErrorCorrectLevel.medium,
}) {
  final image = QrImage(
    QrCode(
      payload: QrPayload.fromString(data),
      errorCorrectLevel: errorCorrection,
    ),
  );
  final n = image.moduleCount;
  final dark = Uint8List(n * n);
  for (var y = 0; y < n; y++) {
    for (var x = 0; x < n; x++) {
      if (image.isDark(y, x)) dark[y * n + x] = 1;
    }
  }
  return (size: n, dark: dark);
}
