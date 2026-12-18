import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../lock/outside_app.dart';
import '../providers.dart';

/// What goes on the printed page: the title, the header and the 24 words.
/// Each platform lays it out itself.
class KeyPage {
  const KeyPage({
    required this.title,
    required this.header,
    required this.words,
  });
  final String title;
  final String header;
  final List<String> words;
}

/// Prints the recovery key through the system print dialog (no printing
/// package, owner's decisions 15.12.2026 and 17.12.2026; ARCHITECTURE.md
/// §10). Android: an HTML page in a WebView, the dialog offers «Save as
/// PDF». Windows: drawn by GDI after `PrintDlgEx`, «Microsoft Print to
/// PDF» makes a PDF.
abstract class KeyPrinter {
  /// True once the print dialog was shown (printed or cancelled by the
  /// user); false when printing could not start. On Windows also false
  /// when the page failed to print or did not fit the paper; Android's
  /// dialog prints on its own after this returns. The buffers of the key
  /// made here are zeroed when the call returns; the platform codec's
  /// copies are not ours to wipe.
  Future<bool> print(KeyPage page);
}

const keyPrinterChannel = 'io.github.notoboto.mnemos/key_printer';

/// Android: the HTML page of [recoveryKeyPage].
class ChannelKeyPrinter implements KeyPrinter {
  ChannelKeyPrinter({MethodChannel? channel, this.zeroed})
    : _channel = channel ?? const MethodChannel(keyPrinterChannel);

  static const name = keyPrinterChannel;
  final MethodChannel _channel;

  /// Tests: the buffers sent, after they were zeroed.
  final void Function(List<Uint8List> sent)? zeroed;

  @override
  Future<bool> print(KeyPage page) async {
    final html = recoveryKeyPage(
      title: page.title,
      header: page.header,
      words: page.words,
    );
    try {
      final ok = await _channel.invokeMethod<bool>('print', {
        'page': html,
        'job': 'Mnemos',
      });
      return ok ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    } finally {
      html.fillRange(0, html.length, 0);
      zeroed?.call([html]);
    }
  }
}

/// Windows: the parts of the page, the runner draws them
/// (`key_printer.cpp`). The words go as UTF-8 bytes, one per line, and the
/// QR as its modules, so both can be zeroed here.
class GdiKeyPrinter implements KeyPrinter {
  GdiKeyPrinter({MethodChannel? channel, this.zeroed})
    : _channel = channel ?? const MethodChannel(keyPrinterChannel);

  final MethodChannel _channel;

  /// Tests: the buffers sent, after they were zeroed.
  final void Function(List<Uint8List> sent)? zeroed;

  @override
  Future<bool> print(KeyPage page) async {
    // utf8.encode gives the one buffer: no second copy to forget.
    final words = utf8.encode(page.words.join('\n'));
    final qr = qrModules(page.words.join(' '));
    try {
      final ok = await _channel.invokeMethod<bool>('printPage', {
        'title': page.title,
        'header': page.header,
        'words': words,
        'qr': qr.dark,
        'qrSize': qr.size,
        'job': 'Mnemos',
      });
      return ok ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    } finally {
      words.fillRange(0, words.length, 0);
      qr.dark.fillRange(0, qr.dark.length, 0);
      zeroed?.call([words, qr.dark]);
    }
  }
}

/// Null where the key is not printed (Linux and Apple until stage 13,
/// tests).
final keyPrinterProvider = Provider<KeyPrinter?>(
  (ref) => switch (ref.watch(platformProvider)) {
    UiPlatform.android => ChannelKeyPrinter(),
    UiPlatform.windows => GdiKeyPrinter(),
    _ => null,
  },
);

/// The page: header, title, the 24 words numbered in rows of three
/// (1 2 3 / 4 5 6 …, requirements 8.4: as on the screen, and a paste of it
/// reads back in order) and the key's QR code as inline SVG. Plain HTML: no
/// script, no links, nothing to load.
Uint8List recoveryKeyPage({
  required String title,
  required String header,
  required List<String> words,
}) {
  final b = StringBuffer()
    ..write('<!DOCTYPE html><html><head><meta charset="utf-8">')
    ..write('<style>body{font-family:sans-serif;margin:24px}')
    ..write('table{border-collapse:collapse;font-size:16px;margin:16px 0}')
    ..write('td{padding:6px 24px 6px 0}td.n{color:#555;padding-right:6px;')
    ..write('text-align:right}')
    ..write('svg{width:220px;height:220px}</style></head><body>')
    ..write('<h1>${_escape(title)}</h1><p>${_escape(header)}</p><table>');
  for (var r = 0; r * 3 < words.length; r++) {
    b.write('<tr>');
    for (var c = 0; c < 3 && r * 3 + c < words.length; c++) {
      final i = r * 3 + c;
      b.write('<td class="n">${i + 1}.</td><td>${_escape(words[i])}</td>');
    }
    b.write('</tr>');
  }
  b
    ..write('</table>')
    ..write(qrSvg(words.join(' ')))
    ..write('</body></html>');
  return utf8.encode(b.toString());
}

String _escape(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;');

/// A print of the recovery key is under way.
var _keyPrinting = false;

/// Prints [words] as the recovery key page (the wizard and «Новый ключ
/// восстановления»); a failure says so in a snack bar.
Future<void> printRecoveryKey(
  BuildContext context,
  KeyPrinter printer,
  List<String> words,
) async {
  // One job at a time: the driver's own «Save as» may leave the app
  // clickable (review).
  if (_keyPrinting) return;
  _keyPrinting = true;
  try {
    final l = MnemosL10n.of(context);
    final page = KeyPage(
      title: l.frKeyTitle,
      header: l.frKeyFileHeader,
      words: words,
    );
    final ok = await OutsideApp.run(() => printer.print(page));
    if (!ok && context.mounted) {
      // Said at once, over a «copied» still shown.
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(l.frKeyPrintFailed)));
    }
  } finally {
    _keyPrinting = false;
  }
}
