import 'dart:convert';
import 'dart:io' show FileSystemException, OSError;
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

/// Its text cannot be had.
final class _Mute implements Exception {
  @override
  String toString() => throw StateError('no text');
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

  test('scrubText leaves real stack frames whole', () {
    for (final frame in [
      '#4      Sqlite3Db.run '
          '(package:sqlite3/src/ffi/sqlite3_implementation.dart:241:7)',
      '#12     _f (package:very_long_package_name2/src/a/profile.g.dart:9:13)',
      r'at io.github.notoboto.mnemos.MainActivity$$ExternalSyntheticLambda0:0',
      r'at a.b$$ExternalSyntheticApiModelOutline12.run:3',
    ]) {
      expect(scrubText(frame), frame);
      expect(scrubText('first\n$frame\nlast'), 'first\n$frame\nlast');
    }
  });

  test('what only looks like a frame is scrubbed as before', () {
    final token = baits.last;
    final hex = baits[baits.length - 2];
    for (final (text, bait) in [
      ('(package:$token/a.dart:1:1)', token),
      ('(package:a/$token.dart:1:1)', token),
      ('(package:a/$hex.dart:1:1)', hex),
      ('(package:a/b_$hex.dart:1:1)', hex),
      ('package:a/img_2034_secret_holiday.dart:1:1', 'secret'),
      ('(package:a/img_2034_secret_holiday.jpg)', 'secret'),
      (r'$$ExternalSynthetic' + token, token),
      (r'ExternalSyntheticLambda0' + token, token),
    ]) {
      expect(scrubText(text), isNot(contains(bait)), reason: text);
    }
  });

  test('scrubbing twice changes nothing', () {
    for (final text in [
      for (final b in baits) ...["open '$b' failed", 'open "$b" at $b'],
      "path = 'a.jpg' and 'b c.jpg', it's 'd'",
      "'${'x' * 12345}' then 'y'",
      "'' x 'b'",
    ]) {
      final once = scrubText(text);
      expect(scrubText(once), once, reason: text);
    }
    // A label next to a name does not shield the name.
    expect(scrubText("'<text 5>' 'Olga.txt'"), "'<text 5>' '<text 8>'");
    expect(scrubText("'<text 5> Olga'"), "'<text 13>'");
  });

  test('a foreign error: its first line, cut after a path or a quote', () {
    final log = newLog(MemoryDiagStore());
    log
      ..error(
        'task failed',
        Exception("Cannot open '/sdcard/John's photo.jpg' (errno 2)"),
        StackTrace.fromString('#0  f (file:///C:/Mes Docs/save.dart:7:3)'),
      )
      ..error(
        'task failed',
        StateError('constraint failed\n  INSERT INTO nodes, parameters: tax'),
      );
    final r = log.report();
    expect(r, contains('constraint failed'));
    for (final b in ['photo', 'Docs', 'INSERT', 'tax']) {
      expect(r, isNot(contains(b)));
    }
    log.dispose();
  });

  test('a file error keeps its message and the OS code, not even the length '
      'of its path', () {
    final log = newLog(MemoryDiagStore())
      ..error(
        'task failed',
        const FileSystemException(
          'Cannot open file',
          "/home/Anna's Docs/tax (OS Error: x, errno = 1).pdf",
          OSError('No space left on device', 28),
        ),
      )
      ..error('no code', const FileSystemException('Closed', '/home/Anna/tax'));
    final r = log.report();
    expect(r, contains('FileSystemException: Cannot open file (OS error 28)'));
    expect(r, contains('FileSystemException: Closed'));
    for (final b in ['Anna', 'tax', 'path', '<text']) {
      expect(r, isNot(contains(b)));
    }
    log.dispose();
  });

  test('an error whose toString throws is logged by its type', () {
    final log = newLog(MemoryDiagStore())..error('task failed', _Mute());
    expect(log.report(), contains('_Mute'));
    log.dispose();
  });

  test('a store that fails and a disposed log never break the caller', () {
    newLog(_FullDisk())
      ..info('lost')
      ..dispose();
    final store = MemoryDiagStore();
    final log = newLog(store)
      ..info('kept')
      ..dispose()
      ..dispose()
      ..info('late');
    expect(store.records, hasLength(1));
    expect(log.entries(), isEmpty);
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

final class _FullDisk implements DiagStore {
  @override
  List<Uint8List> read() => const [];
  @override
  void append(Uint8List record) => throw const FormatException('disk full');
  @override
  void dropOldest(int count) {}
}
