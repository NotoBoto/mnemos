// The recovery key page and the print channel (owner's decision
// 15.12.2026: the system print dialog, no printing package).
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/first_run/key_printer.dart';
import 'package:mnemos/src/providers.dart';
import 'package:mnemos_core/mnemos_core.dart' show normalizeRecoveryWords;
import 'package:mnemos_ui/mnemos_ui.dart' show UiPlatform, qrModules, qrSvg;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(ChannelKeyPrinter.name);
  final words = [for (var i = 0; i < 24; i++) 'word$i'];

  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null),
  );

  test('the page: title, header, the 24 words in order, the QR as SVG; '
      'no script, nothing to load, text escaped', () {
    final page = utf8.decode(
      recoveryKeyPage(
        title: 'Ключ <восстановления>',
        header: 'Храните & в тайне',
        words: words,
      ),
    );
    expect(page, contains('<h1>Ключ &lt;восстановления&gt;</h1>'));
    expect(page, contains('Храните &amp; в тайне'));
    var at = 0;
    for (var n = 0; n < words.length; n++) {
      final cell = '<td class="n">${n + 1}.</td><td>${words[n]}</td>';
      final i = page.indexOf(cell, at);
      expect(i, greaterThan(at), reason: words[n]);
      at = i;
    }
    // Rows of three (requirements 8.4): 1 2 3, then 4.
    final rows = RegExp('<tr>(.*?)</tr>').allMatches(page).toList();
    expect(rows, hasLength(8));
    expect(rows.first.group(1), contains('>word2<'));
    expect(rows.first.group(1), isNot(contains('>word3<')));
    // A paste of the printed list reads back as the words (8.4).
    final text = page.replaceAll(RegExp('<[^>]+>'), ' ');
    expect(
      normalizeRecoveryWords(text.substring(text.indexOf('1.'))),
      containsAllInOrder(['word', 'word']),
    );
    expect(page, contains('<svg'));
    for (final bad in [
      '<script',
      'src=',
      'href=',
      'http:',
      'https:',
      '@import',
      'url(',
    ]) {
      expect(page.contains(bad), isFalse, reason: bad);
    }
  });

  final page = KeyPage(title: 't', header: 'h', words: words);

  test('Android: the channel gets the HTML page and the job name; the bytes '
      'are zeroed after the call', () async {
    MethodCall? got;
    List<int>? seen;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          got = call;
          seen = List.of((call.arguments as Map)['page'] as Uint8List);
          return true;
        });
    List<Uint8List>? sent;
    final printer = ChannelKeyPrinter(zeroed: (b) => sent = b);
    expect(await printer.print(page), isTrue);
    expect(got!.method, 'print');
    expect((got!.arguments as Map)['job'], 'Mnemos');
    expect(seen, recoveryKeyPage(title: 't', header: 'h', words: words));
    expect(sent!.single.every((b) => b == 0), isTrue);
  });

  test('Windows: the parts of the page, the words one per line and the QR '
      'modules of the key; all zeroed after the call', () async {
    MethodCall? got;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          got = call;
          return true;
        });
    List<Uint8List>? sent;
    final printer = GdiKeyPrinter(zeroed: (b) => sent = b);
    expect(await printer.print(page), isTrue);
    expect(got!.method, 'printPage');
    final args = got!.arguments as Map;
    expect(args['title'], 't');
    expect(args['header'], 'h');
    expect(args['job'], 'Mnemos');
    expect(utf8.decode(args['words'] as Uint8List).split('\n'), words);
    final qr = qrModules(words.join(' '));
    expect(args['qrSize'], qr.size);
    expect(args['qr'], qr.dark);
    expect(sent, hasLength(2));
    for (final b in sent!) {
      expect(b.every((x) => x == 0), isTrue);
    }
  });

  test(
    'a failure on the platform side or no handler: false, bytes zeroed',
    () async {
      for (final make in <KeyPrinter Function(void Function(List<Uint8List>))>[
        (z) => ChannelKeyPrinter(zeroed: z),
        (z) => GdiKeyPrinter(zeroed: z),
      ]) {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              throw PlatformException(code: 'x');
            });
        List<Uint8List>? sent;
        expect(await make((b) => sent = b).print(page), isFalse);
        expect(sent!.every((b) => b.every((x) => x == 0)), isTrue);

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        sent = null;
        expect(await make((b) => sent = b).print(page), isFalse);
        expect(sent!.every((b) => b.every((x) => x == 0)), isTrue);
      }
    },
  );

  test('who prints: Android through the WebView, Windows through GDI; '
      'elsewhere nothing until stage 13', () {
    KeyPrinter? on(UiPlatform p) {
      final c = ProviderContainer(
        overrides: [platformProvider.overrideWithValue(p)],
      );
      addTearDown(c.dispose);
      return c.read(keyPrinterProvider);
    }

    expect(on(UiPlatform.android), isA<ChannelKeyPrinter>());
    expect(on(UiPlatform.windows), isA<GdiKeyPrinter>());
    for (final p in [UiPlatform.linux, UiPlatform.macos, UiPlatform.ios]) {
      expect(on(p), isNull, reason: p.name);
    }
  });

  test('the PC prints the same QR as the screen and the Android page: the '
      'modules of the words joined by spaces', () {
    final text = words.join(' ');
    final m = qrModules(text);
    // The SVG's dark modules sit at (x + 4, y + 4): the quiet zone.
    final svg = {
      for (final d in RegExp(r'M(\d+) (\d+)h1').allMatches(qrSvg(text)))
        (int.parse(d.group(1)!) - 4, int.parse(d.group(2)!) - 4),
    };
    final gdi = {
      for (var y = 0; y < m.size; y++)
        for (var x = 0; x < m.size; x++)
          if (m.dark[y * m.size + x] == 1) (x, y),
    };
    expect(gdi, isNotEmpty);
    expect(gdi, svg);
  });
}
