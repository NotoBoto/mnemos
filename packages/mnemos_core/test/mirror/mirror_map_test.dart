// The mirror map (INDEX_SYNC_SPEC.md 12.2, SYNC-12.2-a): batch format,
// strict decoding, safe paths, sealing as an object of type 8 whose key is
// wrapped by IK with AD "mmap", and rejection of anything forged.
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';

void main() {
  setUpAll(initCrypto);

  MirrorMapBatch batch({int n = 0}) => MirrorMapBatch(
    mirrorId: Uint8List.fromList(List.filled(16, 7)),
    n: n,
    epoch: 0,
    entries: const [
      MirrorEntry(
        origMsg: 1,
        origDate: 100,
        kind: MirrorKind.service,
        loc: 'meta/1.txt',
      ),
      MirrorEntry(origMsg: 2, origDate: 100, kind: MirrorKind.part, loc: 77),
      MirrorEntry(
        origMsg: 5,
        origDate: 101,
        kind: MirrorKind.journal,
        loc: null,
      ),
    ],
  );

  group('batch format (SYNC-12.2-a)', () {
    test('round trip', () {
      final b = MirrorMapBatch.decode(batch(n: 3).encode());
      expect(b.n, 3);
      expect(b.epoch, 0);
      expect(
        [for (final e in b.entries) e.toCbor()],
        [
          [1, 100, 3, 'meta/1.txt'],
          [2, 100, 1, 77],
          [5, 101, 2, null],
        ],
      );
    });

    test('strict: extra or missing keys, wrong version, order, kinds, '
        'locations', () {
      Uint8List enc(Map<String, Object?> m) => cborEncode(m);
      final good = {
        'v': 1,
        'mirror': Uint8List(16),
        'n': 0,
        'epoch': 0,
        'e': <Object?>[],
      };
      expect(MirrorMapBatch.decode(enc(good)).entries, isEmpty);
      for (final bad in <Map<String, Object?>>[
        {...good, 'x': 1},
        {...good}..remove('epoch'),
        {...good, 'v': 2},
        {...good, 'n': -1},
        {
          ...good,
          'e': [
            [2, 0, 1, 1],
            [2, 0, 1, 2],
          ],
        },
        {
          ...good,
          'e': [
            [1, 0, 4, 1],
          ],
        },
        {
          ...good,
          'e': [
            [0, 0, 1, 1],
          ],
        },
        {
          ...good,
          'e': [
            [1, 0, 1, Uint8List(1)],
          ],
        },
        for (final p in ['/etc/x', '../x', 'a/../b', r'a\b', 'C:x', 'a//b', ''])
          {
            ...good,
            'e': [
              [1, 0, 1, p],
            ],
          },
      ]) {
        expect(
          () => MirrorMapBatch.decode(enc(bad)),
          throwsA(isA<MalformedDataException>()),
          reason: '$bad',
        );
      }
    });
  });

  group('sealed map objects (SYNC-12.2-a, CRYPTO type 8)', () {
    late KeyRing keys;
    setUp(() => keys = fastKeys().create(pw('a long password')).keyRing);

    List<(String, String, Future<Uint8List> Function())> asParts(
      List<PartFile> files,
    ) => [for (final f in files) (f.fileName, f.caption, () async => f.bytes)];

    test('sealed and opened again; neutral part names', () async {
      final files = await sealMapBatch(
        crypto: crypto,
        keys: keys,
        batch: batch(),
      );
      for (final f in files) {
        expect(parsePartFileName(f.fileName), isNotNull);
      }
      final b = await openMapObject(
        crypto: crypto,
        keys: keys,
        parts: asParts(files),
      );
      expect(b!.entries, hasLength(3));
    });

    test('another storage, damaged bytes, a swapped caption or a missing '
        'part give nothing', () async {
      final files = await sealMapBatch(
        crypto: crypto,
        keys: keys,
        batch: batch(),
      );
      final other = fastKeys().create(pw('another password')).keyRing;
      expect(
        await openMapObject(crypto: crypto, keys: other, parts: asParts(files)),
        isNull,
      );
      final damaged = [
        for (final f in files)
          PartFile(
            f.fileName,
            Uint8List.fromList(f.bytes)..[f.bytes.length - 1] ^= 1,
            f.caption,
          ),
      ];
      expect(
        await openMapObject(
          crypto: crypto,
          keys: keys,
          parts: asParts(damaged),
        ),
        isNull,
      );
      final another = await sealMapBatch(
        crypto: crypto,
        keys: keys,
        batch: batch(n: 1),
      );
      final swapped = [
        PartFile(
          files.first.fileName,
          files.first.bytes,
          another.first.caption,
        ),
      ];
      expect(
        await openMapObject(
          crypto: crypto,
          keys: keys,
          parts: asParts(swapped),
        ),
        isNull,
      );
      expect(
        await openMapObject(crypto: crypto, keys: keys, parts: const []),
        isNull,
      );
    });

    test('two batches with the same number (a crash before the position '
        'moved): readMirror merges both, no hole (SYNC-12.2-a)', () async {
      final id = Uint8List.fromList(List.filled(16, 7));
      MirrorEntry e(int m) =>
          MirrorEntry(origMsg: m, origDate: 100, kind: MirrorKind.part, loc: m);
      final store = DiskMirrorStore(MemoryMirrorFileSystem());
      for (final b in [
        MirrorMapBatch(mirrorId: id, n: 0, epoch: 0, entries: [e(1), e(2)]),
        MirrorMapBatch(
          mirrorId: id,
          n: 0,
          epoch: 0,
          entries: [e(1), e(2), e(3), e(4)],
        ),
        MirrorMapBatch(mirrorId: id, n: 1, epoch: 0, entries: [e(5)]),
      ]) {
        await store.putMap(
          await sealMapBatch(crypto: crypto, keys: keys, batch: b),
        );
      }
      // Both orders of reading: the result is the same.
      for (var k = 0; k < 2; k++) {
        final c = await readMirror(crypto: crypto, keys: keys, store: store);
        expect(c.emergency, isFalse);
        expect([for (final x in c.entries) x.id], [1, 2, 3, 4, 5]);
      }
    });

    test('an object of another type is not a map', () async {
      final sink = <PartFile>[];
      final up = await uploadObject(
        crypto: crypto,
        keys: keys,
        channel: _Sink(sink),
        type: ObjectType.file,
        data: batch().encode(),
        mime: 'application/octet-stream',
        mtimeMs: 0,
      );
      wipe(up.fk);
      expect(
        await openMapObject(crypto: crypto, keys: keys, parts: asParts(sink)),
        isNull,
      );
    });
  });
}

final class _Sink implements StorageChannel {
  _Sink(this.files);
  final List<PartFile> files;

  @override
  Future<int> sendDocument(String n, Uint8List b, {String? caption}) async {
    files.add(PartFile(n, b, caption ?? ''));
    return files.length;
  }

  @override
  dynamic noSuchMethod(Invocation i) => throw UnsupportedError('$i');
}
