// The recovery key page and the print channel (owner's decision
// 15.12.2026: the system print dialog, no printing package).
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/first_run/key_printer.dart';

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
    for (final w in words) {
      final i = page.indexOf('<li>$w</li>', at);
      expect(i, greaterThan(at), reason: w);
      at = i;
    }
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

  test('the channel gets the page and the job name; the bytes are zeroed '
      'after the call', () async {
    MethodCall? got;
    List<int>? seen;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          got = call;
          seen = List.of((call.arguments as Map)['page'] as Uint8List);
          return true;
        });
    final page = recoveryKeyPage(title: 't', header: 'h', words: words);
    final copy = List.of(page);
    expect(await ChannelKeyPrinter().print(page), isTrue);
    expect(got!.method, 'print');
    expect((got!.arguments as Map)['job'], 'Mnemos');
    expect(seen, copy);
    expect(page.every((b) => b == 0), isTrue);
  });

  test(
    'a failure on the platform side or no handler: false, bytes zeroed',
    () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            throw PlatformException(code: 'x');
          });
      final page = recoveryKeyPage(title: 't', header: 'h', words: words);
      expect(await ChannelKeyPrinter().print(page), isFalse);
      expect(page.every((b) => b == 0), isTrue);

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      final page2 = recoveryKeyPage(title: 't', header: 'h', words: words);
      expect(await ChannelKeyPrinter().print(page2), isFalse);
      expect(page2.every((b) => b == 0), isTrue);
    },
  );
}
