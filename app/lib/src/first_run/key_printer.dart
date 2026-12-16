import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mnemos_ui/mnemos_ui.dart';

import '../providers.dart';

/// Prints the recovery key through the system dialog, which also offers
/// «Save as PDF» (owner's decision 15.12.2026: no printing package, the
/// size of the app stays small; ARCHITECTURE.md §10). Android only; on a
/// PC the key is saved to a file.
abstract class KeyPrinter {
  /// True once the print dialog is open. [page] is zeroed when the call
  /// returns.
  Future<bool> print(Uint8List page);
}

class ChannelKeyPrinter implements KeyPrinter {
  ChannelKeyPrinter([MethodChannel? channel])
    : _channel = channel ?? const MethodChannel(name);

  static const name = 'io.github.notoboto.mnemos/key_printer';
  final MethodChannel _channel;

  @override
  Future<bool> print(Uint8List page) async {
    try {
      final ok = await _channel.invokeMethod<bool>('print', {
        'page': page,
        'job': 'Mnemos',
      });
      return ok ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    } finally {
      page.fillRange(0, page.length, 0);
    }
  }
}

/// Null where the key is not printed (PCs, tests).
final keyPrinterProvider = Provider<KeyPrinter?>(
  (ref) => ref.watch(platformProvider) == UiPlatform.android
      ? ChannelKeyPrinter()
      : null,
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
  return Uint8List.fromList(utf8.encode(b.toString()));
}

String _escape(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;');
