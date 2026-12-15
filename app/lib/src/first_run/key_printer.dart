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

/// The page: header, title, the 24 numbered words and the key's QR code as
/// inline SVG. Plain HTML: no script, no links, nothing to load.
Uint8List recoveryKeyPage({
  required String title,
  required String header,
  required List<String> words,
}) {
  final b = StringBuffer()
    ..write('<!DOCTYPE html><html><head><meta charset="utf-8">')
    ..write('<style>body{font-family:sans-serif;margin:24px}')
    ..write('ol{columns:3;font-size:16px;line-height:1.8}')
    ..write('svg{width:220px;height:220px}</style></head><body>')
    ..write('<h1>${_escape(title)}</h1><p>${_escape(header)}</p><ol>');
  for (final w in words) {
    b.write('<li>${_escape(w)}</li>');
  }
  b
    ..write('</ol>')
    ..write(qrSvg(words.join(' ')))
    ..write('</body></html>');
  return Uint8List.fromList(utf8.encode(b.toString()));
}

String _escape(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;');
