// The Windows key store (stage 3 review, B5): one file per key, atomic
// replacement with a .bak, never deleted on a read error, the plugin's
// single file moved over once. The file logic runs everywhere with a stand-in
// sealer; DPAPI itself only on Windows.
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/core/windows_key_vault.dart';
import 'package:win32/win32.dart';

/// Not encryption: XOR with a byte of the name and a checksum, so damage and
/// a file under another name are both noticed.
final class _FakeSealer implements KeySealer {
  static int _k(String name) => utf8.encode(name).fold(7, (a, b) => a ^ b);

  @override
  Uint8List seal(String name, Uint8List plain) {
    final k = _k(name);
    final out = Uint8List(plain.length + 1);
    var sum = k;
    for (var i = 0; i < plain.length; i++) {
      out[i] = plain[i] ^ 0x5a;
      sum = (sum + plain[i]) & 0xff;
    }
    out[plain.length] = sum;
    return out;
  }

  @override
  Uint8List open(String name, Uint8List sealed) {
    if (sealed.isEmpty) throw const KeyFileDamaged('empty');
    final plain = Uint8List(sealed.length - 1);
    var sum = _k(name);
    for (var i = 0; i < plain.length; i++) {
      plain[i] = sealed[i] ^ 0x5a;
      sum = (sum + plain[i]) & 0xff;
    }
    if (sum != sealed.last) throw const KeyFileDamaged('sum');
    return plain;
  }
}

Uint8List _v(int n) => Uint8List.fromList(List.generate(32, (i) => n + i));

void main() {
  late Directory root;
  late String dir;
  final sep = Platform.pathSeparator;

  setUp(() {
    root = Directory.systemTemp.createTempSync('mnemos_kv');
    dir = '${root.path}${sep}keys';
  });
  tearDown(() => root.deleteSync(recursive: true));

  FileKeyVault make({
    void Function(String, String)? replace,
    String? legacy,
    Map<String, String> Function(String)? readLegacy,
  }) => FileKeyVault(
    dir,
    sealer: _FakeSealer(),
    replace: replace,
    legacyFile: legacy,
    readLegacy: readLegacy,
  );

  List<String> files() =>
      Directory(dir).listSync().map((e) => e.uri.pathSegments.last).toList();

  test('one file per key: write, read, names, delete, deletePrefix', () async {
    final v = make();
    await v.write('mnemos.p-0000000a.db', _v(1));
    await v.write('mnemos.p-0000000a.mk.1', _v(2));
    await v.write('lock.hash', _v(3));
    expect(await v.read('mnemos.p-0000000a.db'), _v(1));
    expect(await v.read('missing'), isNull);
    expect(
      await v.names(),
      unorderedEquals([
        'mnemos.p-0000000a.db',
        'mnemos.p-0000000a.mk.1',
        'lock.hash',
      ]),
    );
    expect(files().where((f) => f.endsWith('.key')), hasLength(3));
    await v.write('lock.hash', _v(4));
    expect(await v.read('lock.hash'), _v(4));
    await v.deletePrefix('mnemos.');
    expect(await v.names(), ['lock.hash']);
    await v.delete('lock.hash');
    expect(await v.names(), isEmpty);
    expect(files(), isEmpty, reason: 'no .bak or .tmp left behind');
  });

  test('a damaged file is never deleted: the .bak (the value before) is '
      'read instead; with no .bak the read fails and the file stays', () async {
    final v = make();
    await v.write('a', _v(1));
    await v.write('a', _v(2));
    await v.write('b', _v(3));
    final a = files().firstWhere(
      (f) => f.endsWith('.key') && f.startsWith('61'),
    );
    File('$dir$sep$a').writeAsBytesSync([1, 2, 3]);
    expect(await v.read('a'), _v(1));
    expect(File('$dir$sep$a').existsSync(), isTrue);

    final b = files().firstWhere(
      (f) => f.endsWith('.key') && f.startsWith('62'),
    );
    File('$dir$sep$b').writeAsBytesSync([9]);
    await expectLater(v.read('b'), throwsA(isA<KeyFileDamaged>()));
    expect(File('$dir$sep$b').existsSync(), isTrue);
    // The others are untouched.
    expect(await v.read('a'), _v(1));
  });

  test('a write cut at any point leaves the old or the new value, never '
      'none; a whole .tmp whose rename was lost is the newest', () async {
    final good = make();
    await good.write('k', _v(1));
    // Killed after the old file became .bak, before the new one took its
    // place.
    var calls = 0;
    final cut = make(
      replace: (from, to) {
        if (++calls == 2) throw const FileSystemException('killed');
        File(from).renameSync(to);
      },
    );
    await expectLater(
      cut.write('k', _v(2)),
      throwsA(isA<FileSystemException>()),
    );
    expect(await make().read('k'), _v(2), reason: 'the whole .tmp');
    expect(await make().names(), ['k'], reason: 'a .tmp is not a key');
    // Killed before any replace, with a main file there: the main file.
    await make().write('k', _v(3));
    final early = make(replace: (_, _) => throw const FileSystemException('x'));
    await expectLater(
      early.write('k', _v(9)),
      throwsA(isA<FileSystemException>()),
    );
    expect(await make().read('k'), _v(3));
    // The next write goes through.
    await make().write('k', _v(4));
    expect(await make().read('k'), _v(4));
  });

  test(
    'a power cut that lost the first rename: the key is read from its '
    '.tmp; a torn .tmp falls back to .bak; the wipe sees a lone .tmp',
    () async {
      final v = make();
      await v.write('db', _v(1));
      final f = '$dir$sep${_hex('db')}.key';
      File(f).renameSync('$f.tmp');
      expect(await make().read('db'), _v(1));
      expect(await make().names(), ['db']);
      await make().deletePrefix('d');
      expect(files(), isEmpty);
      // A torn .tmp next to a .bak: the .bak.
      await v.write('k', _v(1));
      await v.write('k', _v(2));
      final k = '$dir$sep${_hex('k')}.key';
      File(k).deleteSync();
      File('$k.tmp').writeAsBytesSync([1, 2]);
      expect(await make().read('k'), _v(1));
    },
  );

  test('a file held by another program is reported, never replaced by the '
      'older .bak', () async {
    final v = make();
    await v.write('k', _v(1));
    await v.write('k', _v(2));
    final held = File(
      '$dir$sep${_hex('k')}.key',
    ).openSync(mode: FileMode.append)..lockSync();
    try {
      await expectLater(make().read('k'), throwsA(isA<KeyFileBusy>()));
    } finally {
      held
        ..unlockSync()
        ..closeSync();
    }
    expect(await make().read('k'), _v(2));
  }, skip: !Platform.isWindows);

  test('deleting cut short never brings an older value back', () async {
    final v = make();
    await v.write('k', _v(1));
    await v.write('k', _v(2));
    final k = '$dir$sep${_hex('k')}.key';
    // Killed after the first deletions: only the main file is left.
    File('$k.bak').deleteSync();
    expect(await make().read('k'), _v(2));
  });

  test('a file put under another key\'s name does not open', () async {
    final v = make();
    await v.write('mnemos.p-0000000a.db', _v(1));
    await v.write('mnemos.p-0000000b.db', _v(2));
    final fa = files().firstWhere(
      (f) => f.contains(_hex('mnemos.p-0000000a.db')),
    );
    final fb = files().firstWhere(
      (f) => f.contains(_hex('mnemos.p-0000000b.db')),
    );
    File('$dir$sep$fa').copySync('$dir$sep$fb');
    await expectLater(
      v.read('mnemos.p-0000000b.db'),
      throwsA(isA<KeyFileDamaged>()),
    );
  });

  test('parallel calls are taken one at a time', () async {
    final v = make();
    await Future.wait([
      for (var i = 0; i < 50; i++) v.write('k$i', _v(i)),
      for (var i = 0; i < 50; i++) v.write('k${i % 5}', _v(100 + i)),
    ]);
    for (var i = 5; i < 50; i++) {
      expect(await v.read('k$i'), _v(i));
    }
    expect(await v.names(), hasLength(50));
  });

  group('the plugin\'s file', () {
    test('moved over once; its file goes only after every key reads back; '
        'a key written here since is kept', () async {
      final legacy = File('${root.path}${sep}flutter_secure_storage.dat')
        ..writeAsStringSync('x');
      var reads = 0;
      Map<String, String> reader(String _) {
        reads++;
        return {
          'mnemos.p-0000000a.db': base64Encode(_v(1)),
          'lock.hash': base64Encode(_v(2)),
          'bad': '%%%',
        };
      }

      // A key written here already (by a newer run).
      final first = make();
      Directory(dir).createSync(recursive: true);
      await FileKeyVault(dir, sealer: _FakeSealer()).write('lock.hash', _v(9));
      final v = make(legacy: legacy.path, readLegacy: reader);
      expect(await v.read('mnemos.p-0000000a.db'), _v(1));
      expect(await v.read('lock.hash'), _v(9));
      expect(legacy.existsSync(), isFalse);
      expect(reads, 1);
      // Another start: nothing to move.
      final again = make(legacy: legacy.path, readLegacy: reader);
      expect(await again.read('mnemos.p-0000000a.db'), _v(1));
      expect(reads, 1);
      expect(first, isNotNull);
    });

    test(
      'a plugin file left by a run cut after the move is deleted at the '
      'next start; a key that does not move keeps the plugin\'s file',
      () async {
        final legacy = File('${root.path}${sep}flutter_secure_storage.dat')
          ..writeAsStringSync('x');
        Directory(dir).createSync(recursive: true);
        File('$dir${sep}migrated').writeAsStringSync('');
        final v = make(legacy: legacy.path, readLegacy: (_) => {});
        expect(await v.read('k'), isNull);
        expect(legacy.existsSync(), isFalse);

        File('$dir${sep}migrated').deleteSync();
        legacy.writeAsStringSync('x');
        var calls = 0;
        final stuck = make(
          legacy: legacy.path,
          readLegacy: (_) => {
            'a': base64Encode(_v(1)),
            'b': base64Encode(_v(2)),
          },
          replace: (from, to) {
            if (++calls == 1) throw const FileSystemException('full');
            File(from).renameSync(to);
          },
        );
        // One key failed: the other moved, the store works, the file stays.
        expect(await stuck.read('b'), _v(2));
        expect(legacy.existsSync(), isTrue);
        expect(File('$dir${sep}migrated').existsSync(), isFalse);
      },
    );

    test('a plugin file that cannot be read is left as it is', () async {
      final legacy = File('${root.path}${sep}flutter_secure_storage.dat')
        ..writeAsStringSync('damaged');
      final v = make(
        legacy: legacy.path,
        readLegacy: (_) => throw const FormatException('x'),
      );
      await v.write('k', _v(1));
      expect(await v.read('k'), _v(1));
      expect(legacy.readAsStringSync(), 'damaged');
    });
  });

  test('the plugin\'s own file format (DPAPI without entropy, JSON of '
      'base64) is read', () async {
    final path = '${root.path}${sep}flutter_secure_storage.dat';
    File(path).writeAsBytesSync(
      _pluginSeal(utf8.encode(jsonEncode({'lock.hash': base64Encode(_v(5))}))),
    );
    expect(readPluginFile(path), {'lock.hash': base64Encode(_v(5))});
    final v = FileKeyVault(dir, legacyFile: path, readLegacy: readPluginFile);
    expect(await v.read('lock.hash'), _v(5));
    expect(File(path).existsSync(), isFalse);
  }, skip: !Platform.isWindows);

  test('DPAPI: the file holds no plain bytes, opens back, and not under '
      'another name', () async {
    final v = FileKeyVault(dir);
    final secret = Uint8List.fromList(
      utf8.encode('mnemos-secret-bytes-0123456789'),
    );
    await v.write('mnemos.p-0000000a.db', secret);
    expect(await v.read('mnemos.p-0000000a.db'), secret);
    for (final f in Directory(dir).listSync()) {
      final bytes = File(f.path).readAsBytesSync();
      expect(latin1.decode(bytes).contains('mnemos-secret'), isFalse);
    }
    const sealer = DpapiSealer();
    final sealed = sealer.seal('a', Uint8List.fromList([1, 2, 3]));
    expect(sealer.open('a', sealed), [1, 2, 3]);
    expect(() => sealer.open('b', sealed), throwsA(isA<KeyFileDamaged>()));
  }, skip: !Platform.isWindows);
}

String _hex(String s) =>
    utf8.encode(s).map((b) => b.toRadixString(16).padLeft(2, '0')).join();

/// What the plugin wrote: CryptProtectData without entropy.
Uint8List _pluginSeal(List<int> plain) => using((arena) {
  final p = arena<Uint8>(plain.length);
  p.asTypedList(plain.length).setAll(0, plain);
  final input = arena<CRYPT_INTEGER_BLOB>();
  input.ref
    ..cbData = plain.length
    ..pbData = p;
  final output = arena<CRYPT_INTEGER_BLOB>();
  final r = CryptProtectData(input, null, null, null, 0, output);
  if (!r.value) throw StateError('CryptProtectData');
  final out = Uint8List.fromList(
    output.ref.pbData.asTypedList(output.ref.cbData),
  );
  LocalFree(HLOCAL(output.ref.pbData.cast()));
  return out;
});
