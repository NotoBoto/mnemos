import 'dart:convert';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/baits.dart';
import '../support/crypto_env.dart';

DiagLog newLog(DiagStore store, {int limit = defaultDiagLimitBytes}) {
  var t = 1765700000000;
  return DiagLog(
    crypto: crypto,
    key: crypto.randomKey(),
    store: store,
    nowMs: () => t++,
    limitBytes: limit,
  );
}

void main() {
  setUpAll(initCrypto);

  test('scrubText removes paths, ids, numbers, links and long tokens', () {
    for (final b in baits.where((b) => b != 'Отпуск в Сочи')) {
      final s = scrubText('failed at $b today');
      expectNoBaits(s);
    }
    // A Dart stack frame stays readable.
    const frame =
        '#0      SyncEngine.ingest (package:mnemos_core/src/sync/engine.dart:241:7)';
    expect(scrubText(frame), frame);
  });

  test('wrappers write labels, never values; plain strings are refused', () {
    final store = MemoryDiagStore();
    final log = newLog(store);
    log.info('upload queued', {
      'file': Redact.name('IMG_2034_secret_holiday.jpg'),
      'folder': Redact.name('Отпуск в Сочи'),
      'again': Redact.name('IMG_2034_secret_holiday.jpg'),
      'path': Redact.path(r'C:\Users\alice\Pictures\x.jpg'),
      'phone': Redact.phone('9996621234'),
      'chat': Redact.chat(-1001234567890),
      'key': Redact.secret(Uint8List(32)),
      'link': Redact.link('https://t.me/+AbCdEfGhIjKl12'),
      'size': 12345678,
      'level': DiagLevel.info,
    });
    expect(
      () => log.info('x', {'name': 'IMG_2034_secret_holiday.jpg'}),
      throwsArgumentError,
    );
    final e = log.entries().single;
    expect(e.fields['file'], e.fields['again']); // same name, same label
    expect(e.fields['file'], matches(RegExp(r'^name#[0-9a-f]{4}$')));
    expect(e.fields['path'], '<path len 29>');
    expect(e.fields['key'], '<secret len 32>');
    expect(e.fields['size'], 12345678);
    expectNoBaits(log.report());
    log.dispose();
  });

  test('an exception with a path and a file name is scrubbed', () {
    final store = MemoryDiagStore();
    final log = newLog(store);
    try {
      throw StateError(
        "Cannot open file, path = 'C:\\Users\\alice\\Pictures\\"
        "IMG_2034_secret_holiday.jpg' (OS Error: 2) chat -1001234567890",
      );
    } on StateError catch (e, s) {
      log.error('open failed', e, s);
    }
    final r = log.report();
    expect(r, contains('StateError'));
    expect(r, contains('open failed'));
    expectNoBaits(r);
    log.dispose();
  });

  test('records are encrypted; the store never holds plaintext', () {
    final store = MemoryDiagStore();
    final log = newLog(store);
    log.info('visible event marker', {'n': 1});
    final raw = latin1.decode(store.records.expand((r) => r).toList());
    expect(raw.contains('visible event marker'), isFalse);
    expect(log.entries().single.event, 'visible event marker');
    // Another key reads nothing.
    final other = newLog(store);
    expect(other.entries(), isEmpty);
    log.dispose();
    other.dispose();
  });

  test('ring: the oldest records go when the size limit is passed', () {
    final store = MemoryDiagStore();
    final log = newLog(store, limit: 2000);
    for (var i = 0; i < 100; i++) {
      log.info('entry', {'i': i});
    }
    final total = store.records.fold(0, (n, r) => n + r.length);
    expect(total, lessThanOrEqualTo(2000));
    final es = log.entries();
    expect(es.last.fields['i'], 99);
    expect(es.first.fields['i'], greaterThan(0));
    log.dispose();
  });
}
