import 'dart:convert';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';

Uint8List h(String hex) => hexDecode(hex.replaceAll(' ', ''));

void main() {
  setUpAll(initCrypto);

  group('CRYPTO-7-a deterministic CBOR', () {
    test('RFC 8949 appendix A examples (shortest form)', () {
      final cases = <Object?, String>{
        0: '00',
        23: '17',
        24: '1818',
        255: '18ff',
        256: '190100',
        65536: '1a00010000',
        4294967296: '1b0000000100000000',
        -1: '20',
        -1000: '3903e7',
        '': '60',
        'a': '6161',
        'ü': '62c3bc',
        false: 'f4',
        true: 'f5',
        null: 'f6',
      };
      cases.forEach((v, hex) {
        expect(hexOf(cborEncode(v)), hex, reason: '$v');
        expect(cborDecode(h(hex)), v);
      });
      expect(hexOf(cborEncode(Uint8List.fromList([1, 2]))), '420102');
      expect(
        hexOf(
          cborEncode([
            1,
            [2, 3],
          ]),
        ),
        '8201820203',
      );
    });

    test('map keys sorted by encoded bytes', () {
      final enc = cborEncode({'pc': 1, 'o': 2, 'mi': 3, 10: 4});
      // 0a < 61 6f < 62 6d 69 < 62 70 63
      expect(hexOf(enc), 'a40a04616f02626d690362706301');
      expect(cborDecode(enc), {10: 4, 'o': 2, 'mi': 3, 'pc': 1});
    });

    test('CRYPTO-7-a integers within ±(2^53 - 1); ATTACK beyond', () {
      const max = 9007199254740991;
      expect(cborMaxInt, max);
      expect(cborDecode(cborEncode(max)), max);
      expect(cborDecode(cborEncode(-max)), -max);
      expect(hexOf(cborEncode(max)), '1b001fffffffffffff');
      for (final v in [max + 1, -max - 1, 9223372036854775807]) {
        expect(() => cborEncode(v), throwsArgumentError);
      }
      for (final hex in [
        '1b0020000000000000', // 2^53
        '3b001fffffffffffff', // -(2^53)
        '3b7fffffffffffffff',
      ]) {
        expect(
          () => cborDecode(h(hex)),
          throwsA(isA<MalformedDataException>()),
          reason: hex,
        );
      }
      expect(cborDecode(h('3b001ffffffffffffe')), -max);
    });

    final rejected = <String, String>{
      'non-shortest int': '1817',
      'non-shortest 16-bit': '190017',
      'non-shortest length': '5801ff',
      'indefinite bytes': '5fff',
      'indefinite array': '9fff',
      'tag': 'c11a514b67b0',
      'float': 'f93c00',
      'undefined': 'f7',
      'simple value': 'f0',
      'unsorted map':
          'a2616f0161610'
          '2',
      'duplicate key': 'a2616101616102',
      'trailing byte': '0000',
      'bytes longer than input': '43aabb',
      'array longer than input': '9a7fffffff',
      'map longer than input': 'ba7fffffff',
      'uint64 above 2^63-1': '1bffffffffffffffff',
      'bad utf-8': '62c328',
      'array key in map': 'a18000',
      'empty': '',
      'reserved ai': '1c',
    };
    rejected.forEach((what, hex) {
      test('rejects $what', () {
        expect(
          () => cborDecode(h(hex)),
          throwsA(isA<MalformedDataException>()),
        );
      });
    });

    test('nesting depth is bounded', () {
      final deep = Uint8List.fromList([...List.filled(100, 0x81), 0x00]);
      expect(() => cborDecode(deep), throwsA(isA<MalformedDataException>()));
    });
  });

  group('captions', () {
    final objectId = Uint8List.fromList(List.generate(16, (i) => i));
    final fk = Uint8List.fromList(List.generate(32, (i) => 200 - i));
    final cid = Uint8List.fromList(List.generate(32, (i) => i * 3));

    Caption file({String? path, Uint8List? c}) => Caption(
      partHash: Uint8List.fromList(List.filled(32, 0xab)),
      objectId: objectId,
      type: ObjectType.file,
      partIndex: 0,
      partCount: 1,
      size: 123456,
      mtime: 1765700000000,
      mime: 'image/jpeg',
      fk: fk,
      cid: c,
      path: path,
    );

    test('CRYPTO-7-a mtime is signed: a file dated before 1970', () {
      final c = Caption(
        partHash: Uint8List.fromList(List.filled(32, 0xab)),
        objectId: objectId,
        type: ObjectType.file,
        partIndex: 0,
        partCount: 1,
        size: 1,
        mtime: -86400000 * 365,
        mime: 'text/plain',
        fk: fk,
      );
      expect(Caption.decode(c.encode()).mtime, -86400000 * 365);
    });

    test('CRYPTO-7-e mtime within ±8.64e15 ms; ATTACK one more', () {
      Caption at(int m) => Caption(
        partHash: Uint8List.fromList(List.filled(32, 0xab)),
        objectId: objectId,
        type: ObjectType.file,
        partIndex: 0,
        partCount: 1,
        size: 1,
        mtime: m,
        mime: 'text/plain',
        fk: fk,
      );
      for (final m in [maxUserDateMs, -maxUserDateMs]) {
        expect(Caption.decode(at(m).encode()).mtime, m);
      }
      for (final m in [maxUserDateMs + 1, -maxUserDateMs - 1]) {
        expect(() => at(m), throwsA(isA<MalformedDataException>()));
        final forged = (cborDecode(at(0).encode())! as Map<Object, Object?>)
          ..['m'] = m;
        expect(
          () => Caption.decode(cborEncode(forged)),
          throwsA(isA<MalformedDataException>()),
        );
      }
    });

    test('CRYPTO-7-a short keys, strict round trip', () {
      final enc = file(path: 'Фото/2026/IMG_0001.jpg', c: cid).encode();
      final m = cborDecode(enc)! as Map<Object, Object?>;
      expect(m.keys.toSet(), {
        'o',
        'k',
        't',
        'pi',
        'pc',
        's',
        'c',
        'm',
        'mi',
        'p',
        'h',
      });
      final back = Caption.decode(enc);
      expect(back.path, 'Фото/2026/IMG_0001.jpg');
      expect(back.cid, cid);
      expect(back.fk, fk);
      expect(back.pathTruncated, isFalse);
    });

    test('CRYPTO-7-a unknown key or wrong type is rejected', () {
      final m = Map<Object, Object?>.from(
        cborDecode(file().encode())! as Map<Object, Object?>,
      );
      expect(
        () => Caption.decode(cborEncode({...m, 'zz': 1})),
        throwsA(isA<MalformedDataException>()),
      );
      expect(
        () => Caption.decode(cborEncode({...m, 's': 'big'})),
        throwsA(isA<MalformedDataException>()),
      );
      expect(
        () => Caption.decode(cborEncode({...m, 'pt': false})),
        throwsA(isA<MalformedDataException>()),
      );
      // Both fk and fk_wrapped.
      expect(
        () => Caption.decode(cborEncode({...m, 'kw': Uint8List(76)})),
        throwsA(isA<MalformedDataException>()),
      );
      // Snapshot must carry fk_wrapped, not fk.
      expect(
        () => Caption.decode(cborEncode({...m, 't': 2})),
        throwsA(isA<MalformedDataException>()),
      );
    });

    test('CRYPTO-7-f container caption: k, one part, no p, pt or c', () {
      final container = <Object, Object?>{
        'o': Uint8List(16),
        'k': Uint8List(32),
        't': 7,
        'pi': 0,
        'pc': 1,
        's': 5000,
        'm': 1,
        'mi': 'application/octet-stream',
        'h': Uint8List(32),
      };
      final c = Caption.decode(cborEncode(container));
      expect(c.type, ObjectType.container);
      expect(c.fk, isNotNull);
      for (final bad in <Map<Object, Object?>>[
        {...container, 'p': 'a/b.txt'},
        {...container, 'p': 'b.txt', 'pt': true},
        {...container, 'c': Uint8List(32)},
        {...container, 'pc': 2},
        {...container, 'pc': 2, 'pi': 1},
        {...container}..remove('k'),
        {...container, 'kw': Uint8List(76)}..remove('k'),
      ]) {
        expect(
          () => Caption.decode(cborEncode(bad)),
          throwsA(isA<MalformedDataException>()),
          reason: '$bad',
        );
      }
    });

    test('CRYPTO-7-b long path is cut from the start, pt set, ≤ 696 bytes '
        '(CRYPTO-7-d)', () {
      final longPath = '${'Очень длинная папка/' * 40}IMG_последний.jpg';
      final enc = file(path: longPath, c: cid).encode();
      expect(enc.length, lessThanOrEqualTo(696));
      final back = Caption.decode(enc);
      expect(back.pathTruncated, isTrue);
      expect(longPath.endsWith(back.path!), isTrue);
      expect(back.path!.endsWith('IMG_последний.jpg'), isTrue);
      // Maximal: one more code point would not fit.
      final start = longPath.length - back.path!.length;
      final longer = longPath.substring(start - 1);
      expect(
        cborEncode({...(cborDecode(enc)! as Map<Object, Object?>), 'p': longer})
            .length,
        greaterThan(696),
      );
    });

    test('CRYPTO-7-b emoji path is cut at a code point boundary', () {
      final path = '😀' * 300;
      final back = Caption.decode(file(path: path).encode());
      expect(back.pathTruncated, isTrue);
      expect(back.path!.runes.every((r) => r == 0x1F600), isTrue);
      expect(utf8.encode(back.path!).length % 4, 0);
    });

    test('CRYPTO-7-g hd costs 4 bytes of the path budget and always fits', () {
      Caption widest(String path, {required bool hidden}) => Caption(
        partHash: Uint8List(32),
        objectId: objectId,
        type: ObjectType.file,
        partIndex: ObjectFormat.maxPartCount - 1,
        partCount: ObjectFormat.maxPartCount,
        size: ObjectFormat.maxObjectSize,
        mtime: -maxUserDateMs,
        mime: 'm' * 100,
        fk: fk,
        cid: cid,
        path: path,
        hidden: hidden,
      );
      expect(
        widest('', hidden: true).encode().length,
        widest('', hidden: false).encode().length + 4,
      );
      final long = 'a' * 1000;
      final seen = Caption.decode(widest(long, hidden: false).encode());
      final hd = Caption.decode(widest(long, hidden: true).encode());
      expect((seen.hidden, hd.hidden, hd.pathTruncated), (false, true, true));
      expect(hd.path!.length, seen.path!.length - 4);
      expect(widest(long, hidden: true).encode().length, 696);
    });

    test('CRYPTO-7-c cid may be absent', () {
      final back = Caption.decode(file(path: 'a.txt').encode());
      expect(back.cid, isNull);
    });

    test('snapshot caption carries fk_wrapped (CRYPTO-9-a)', () {
      final c = Caption(
        partHash: Uint8List.fromList(List.filled(32, 0xab)),
        objectId: objectId,
        type: ObjectType.indexSnapshot,
        partIndex: 0,
        partCount: 1,
        size: 10,
        mtime: 0,
        mime: 'application/x-sqlite3',
        fkWrapped: Uint8List(76),
      );
      final back = Caption.decode(c.encode());
      expect(back.fkWrapped, Uint8List(76));
      expect(back.fk, isNull);
    });
  });
}
