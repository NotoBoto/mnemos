// Containers of small files, object type 7 (CRYPTO_SPEC.md 5.7):
// CRYPTO-5.7-b, CRYPTO-5.7-c, CRYPTO-5.7-d, CRYPTO-5.7-e, CRYPTO-5.7-f,
// CRYPTO-5.7-g.
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';

const mib = 1024 * 1024;

/// A file sealed as a one-part nested object (CRYPTO-5.7-d).
final class Sealed {
  Sealed(this.data, this.fk, this.header, this.bytes, {this.path, this.cid});
  final Uint8List data;
  final Uint8List fk;
  final ObjectHeader header;
  final Uint8List bytes;
  final String? path;
  final Uint8List? cid;

  ContainerItem item() => ContainerItem(
    objectId: header.objectId,
    fk: fk,
    len: bytes.length,
    size: data.length,
    mtime: 1700000000000,
    mime: 'application/octet-stream',
    path: path,
    cid: cid,
  );
}

Future<Sealed> seal(
  Uint8List data, {
  bool padded = false,
  ObjectType type = ObjectType.file,
  String? path,
}) async {
  final key = crypto.randomKey();
  try {
    final (h, parts) = await encryptToParts(
      key,
      data,
      padded: padded,
      type: type,
    );
    return Sealed(data, key.extractBytes(), h, parts.single, path: path);
  } finally {
    key.dispose();
  }
}

/// A container encrypted as one part, with its FK and header.
final class Sealedcontainer {
  Sealedcontainer(this.plain, this.fk, this.header, this.part);
  final ContainerPlaintext plain;
  final SecureKey fk;
  final ObjectHeader header;
  final Uint8List part;
}

Future<Sealedcontainer> sealContainer(List<Sealed> files) async {
  final plain = ContainerPlaintext.assemble(crypto, [
    for (final f in files) (f.item(), f.bytes),
  ]);
  final fk = crypto.randomKey();
  final (h, parts) = await encryptToParts(
    fk,
    plain.bytes,
    type: ObjectType.container,
    padded: true,
  );
  return Sealedcontainer(plain, fk, h, parts.single);
}

Map<Object, Object?> dirMap(ContainerPlaintext c) =>
    cborDecode(c.directory.bytes)! as Map<Object, Object?>;

/// Rebuilds a plaintext with the directory [dir] in front of the nested
/// objects of [c] (offsets kept as [dir] says).
Uint8List withDir(ContainerPlaintext c, Map<Object, Object?> dir) {
  final enc = cborEncode(dir);
  final body = Uint8List.sublistView(c.bytes, c.entries.first.off);
  return Uint8List.fromList([...u32be(enc.length), ...enc, ...body]);
}

List<int> u32be(int v) => [
  v >> 24 & 0xff,
  v >> 16 & 0xff,
  v >> 8 & 0xff,
  v & 0xff,
];

void main() {
  setUpAll(initCrypto);

  late List<Sealed> files;
  late Sealedcontainer box;

  setUpAll(() async {
    await initCrypto();
    files = [
      await seal(patternBytes(1000, 1), path: 'Фото/a.jpg'),
      await seal(patternBytes(1000 * 1000, 2), padded: true, path: 'b.txt'),
      // Larger than 1 MiB and across the container's segment boundary.
      await seal(patternBytes(mib + 4321, 3)),
    ];
    box = await sealContainer(files);
  });

  group('CRYPTO-5.7-b container plaintext', () {
    test('dir_len || dir || objects, dir_len found by re-encoding', () {
      final c = box.plain;
      final dirLen = c.directory.dirLength;
      expect(c.bytes.sublist(0, 4), u32be(dirLen));
      expect(c.entries.first.off, 4 + dirLen);
      // The directory is exactly its CBOR: no zero padding (CRYPTO-7-a).
      expect(cborEncode(cborDecode(c.directory.bytes)), c.directory.bytes);
      expect(c.bytes.length, c.entries.last.off + c.entries.last.len);
      // A nested object crosses the boundary of container segment 0.
      expect(c.entries.any((e) => e.off < mib && e.off + e.len > mib), isTrue);
      final again = ContainerPlaintext.parse(c.bytes);
      expect(again.entries.length, 3);
    });

    test('dir_len re-encoding settles when offsets change the length', () {
      // Offsets around 23 and 255 change the CBOR width of `off`.
      for (final n in [1, 2, 3, 10, 40]) {
        final items = [
          for (var i = 0; i < n; i++)
            ContainerItem(
              objectId: crypto.randomBytes(16),
              fk: crypto.randomBytes(32),
              len: 112 + i * 7,
              size: 0,
              mtime: 0,
              mime: 'x',
            ),
        ];
        final d = ContainerDirectory.build(items);
        expect(d.entries.first.off, 4 + d.dirLength, reason: '$n');
        expect(
          ContainerDirectory.decode(
            d.bytes,
            plaintextLength: d.plaintextLength,
          ).entries.length,
          n,
        );
      }
    });

    test('whole container is read with its part_hash (CRYPTO-5.3-c)', () async {
      final c = await openContainer(
        crypto,
        source: MemoryPartSource([box.part]),
        containerObjectId: box.header.objectId,
        containerFk: box.fk,
        containerSize: box.plain.bytes.length,
        partHash: partHash(crypto, box.part),
      );
      for (var i = 0; i < files.length; i++) {
        expect(
          (await openContainerEntry(crypto, c, c.entries[i])).data,
          files[i].data,
        );
      }
      expect(
        () => openContainer(
          crypto,
          source: MemoryPartSource([box.part]),
          containerObjectId: box.header.objectId,
          containerFk: box.fk,
          containerSize: box.plain.bytes.length,
          partHash: Uint8List(32),
        ),
        throwsA(isA<IntegrityException>()),
      );
    });

    test('container limits: one part, 128 MiB, dir_len 1…16 MiB', () {
      expect(
        () => containerPartLength(ObjectFormat.maxContainerSize + 1),
        throwsA(isA<MalformedDataException>()),
      );
      expect(containerPartLength(0), greaterThan(96));
      final c = box.plain;
      for (final bad in <Uint8List>[
        Uint8List(3),
        Uint8List.fromList([0, 0, 0, 0, ...c.bytes.skip(4)]), // dir_len 0
        Uint8List.fromList([0xff, 0, 0, 0, ...c.bytes.skip(4)]), // past end
        Uint8List.fromList([1, 0, 0, 1, ...c.bytes.skip(4)]), // > 16 MiB
      ]) {
        expect(
          () => ContainerPlaintext.parse(bad),
          throwsA(isA<MalformedDataException>()),
        );
      }
      expect(
        () => ContainerDirectory.decode(
          c.directory.bytes,
          plaintextLength: ObjectFormat.maxContainerSize + 1,
        ),
        throwsA(isA<MalformedDataException>()),
      );
    });

    test('a directory over 16 MiB is never written', () {
      final path = 'п' * 2000; // 4000 bytes of UTF-8
      List<ContainerItem> items(int n) => [
        for (var i = 0; i < n; i++)
          ContainerItem(
            objectId: crypto.randomBytes(16),
            fk: crypto.randomBytes(32),
            len: 112,
            size: 0,
            mtime: 0,
            mime: 'application/octet-stream',
            path: path,
          ),
      ];
      final half = ContainerDirectory.build(items(2048));
      expect(half.dirLength, lessThan(ContainerFormat.maxDirLength));
      expect(
        () => ContainerDirectory.build(items(4096)),
        throwsA(isA<CryptoUsageError>()),
      );
    });
  });

  group('CRYPTO-5.7-c the writer checks with the reader\'s rules', () {
    ContainerItem item({
      String? path,
      int mtime = 0,
      int fkLen = 32,
      int idLen = 16,
      int size = 0,
      int len = 112,
      int? cidLen,
    }) => ContainerItem(
      objectId: crypto.randomBytes(idLen),
      fk: crypto.randomBytes(fkLen),
      len: len,
      size: size,
      mtime: mtime,
      mime: 'x',
      path: path,
      cid: cidLen == null ? null : crypto.randomBytes(cidLen),
    );

    test('a field the reader refuses is never written', () {
      for (final (why, bad) in [
        ('path of 4097 bytes', item(path: 'a' * 4097)),
        ('path of 2100 Cyrillic letters', item(path: 'п' * 2100)),
        ('mtime beyond the limit', item(mtime: 8640000000000001)),
        ('mtime beyond 2^53', item(mtime: 1 << 60)),
        ('k of 31 bytes', item(fkLen: 31)),
        ('o of 15 bytes', item(idLen: 15)),
        ('c of 31 bytes', item(cidLen: 31)),
        ('s beyond 2^40', item(size: (1 << 40) + 1)),
        ('len below 112', item(len: 111)),
        ('s over len − 112', item(size: 1001, len: 1112)),
      ]) {
        expect(
          () => ContainerDirectory.build([item(), bad]),
          throwsA(isA<CryptoUsageError>()),
          reason: why,
        );
      }
      // At the limits it is written and read back.
      final ok = ContainerDirectory.build([
        item(path: 'a' * 4096, mtime: -8640000000000000, cidLen: 32),
        item(mtime: 8640000000000000),
        item(size: 1000, len: 1112),
      ]);
      expect(ok.entries.first.path!.length, 4096);
    });
  });

  group('CRYPTO-5.7-c directory', () {
    void rejects(
      Map<Object, Object?> Function(Map<Object, Object?> dir) edit, {
      Matcher error = const TypeMatcher<MalformedDataException>(),
      String? why,
    }) {
      final c = box.plain;
      final d = edit(dirMap(c));
      final plain = withDir(c, d);
      expect(
        () => ContainerPlaintext.parse(plain),
        throwsA(error),
        reason: why,
      );
    }

    Map<Object, Object?> entry(Map<Object, Object?> d, int i) =>
        (d['e']! as List<Object?>)[i]! as Map<Object, Object?>;

    List<Object?> entries(Map<Object, Object?> d) => d['e']! as List<Object?>;

    /// Moves offsets after a directory edit that changed its length, so
    /// that only the edited rule is broken.
    Map<Object, Object?> fixOffsets(Map<Object, Object?> d) {
      final base = 4 + cborEncode(d).length;
      final shift = base - box.plain.entries.first.off;
      for (final e in entries(d)) {
        final m = e! as Map<Object, Object?>;
        final off = m['off'];
        if (off is int) m['off'] = off + shift;
      }
      // Lengths of offsets may change once more: settle.
      final base2 = 4 + cborEncode(d).length;
      if (base2 != base) return fixOffsets(d);
      return d;
    }

    test('v ≠ 1 is "needs a newer Mnemos", looked at first', () {
      rejects(
        (d) => {'v': 2, 'e': 'anything', 'zz': 1},
        error: isA<NeedsNewerVersionException>(),
      );
      rejects((d) => d..remove('v'));
      rejects((d) => d..['v'] = 'one');
    });

    test('unknown keys, wrong types and null are rejected', () {
      rejects((d) => fixOffsets(d..['x'] = 1), why: 'top-level key');
      rejects((d) => fixOffsets(d..['e'] = <Object?>[]), why: 'no entries');
      rejects((d) {
        entry(d, 0)['q'] = 1;
        return fixOffsets(d);
      }, why: 'unknown entry key');
      for (final (k, v) in <(String, Object?)>[
        ('o', Uint8List(15)),
        ('o', null),
        ('k', Uint8List(31)),
        ('k', 'key'),
        ('s', -1),
        ('s', (1 << 40) + 1),
        ('len', 111),
        ('s', 1 << 30), // more than len − 112 allows
        ('m', 8640000000000001),
        ('mi', 5),
        ('p', null),
        ('p', 'a' * 4097),
        ('c', Uint8List(31)),
        ('off', 'x'),
      ]) {
        rejects((d) {
          entry(d, 0)[k] = v;
          return fixOffsets(d);
        }, why: '$k = $v');
      }
      for (final k in ['o', 'k', 'off', 'len', 's', 'm', 'mi']) {
        rejects((d) {
          entry(d, 1).remove(k);
          return fixOffsets(d);
        }, why: 'without $k');
      }
    });

    test('a path of 4096 bytes is kept whole', () {
      final d = fixOffsets(
        dirMap(box.plain)
          ..['e'] = [
            ...entries(dirMap(box.plain)).take(2),
            {...entry(dirMap(box.plain), 2), 'p': 'a' * 4096},
          ],
      );
      final c = ContainerPlaintext.parse(withDir(box.plain, d));
      expect(c.entries[2].path!.length, 4096);
    });

    test('gap, overlap, repeated o, tail and 4097 entries are rejected', () {
      rejects((d) {
        entry(d, 1)['off'] = (entry(d, 1)['off']! as int) + 1;
        return d;
      }, why: 'gap');
      rejects((d) {
        entry(d, 1)['off'] = (entry(d, 1)['off']! as int) - 1;
        return d;
      }, why: 'overlap');
      rejects((d) {
        entry(d, 0)['off'] = (entry(d, 0)['off']! as int) + 1;
        return d;
      }, why: 'first entry not at 4 + dir_len');
      rejects((d) {
        entry(d, 2)['len'] = (entry(d, 2)['len']! as int) - 1;
        return d;
      }, why: 'tail after the last entry');
      rejects((d) {
        entry(d, 2)['len'] = (entry(d, 2)['len']! as int) + 1;
        return d;
      }, why: 'past the end');
      rejects((d) {
        entry(d, 1)['o'] = entry(d, 0)['o'];
        return d;
      }, why: 'repeated o');
      rejects((d) {
        final es = entries(d);
        es.insert(0, es.removeAt(1));
        return d;
      }, why: 'not by ascending off');
      final many = {
        'v': 1,
        'e': [
          for (var i = 0; i < 4097; i++)
            {
              'o': Uint8List(16)
                ..[0] = i & 0xff
                ..[1] = i >> 8,
              'k': Uint8List(32),
              'off': 0,
              'len': 112,
              's': 0,
              'm': 0,
              'mi': '',
            },
        ],
      };
      expect(
        () => ContainerDirectory.decode(
          cborEncode(many),
          plaintextLength: ObjectFormat.maxContainerSize,
        ),
        throwsA(isA<MalformedDataException>()),
      );
    });

    test('non-deterministic CBOR is rejected (CRYPTO-7-a)', () {
      final d = box.plain.directory.bytes;
      // A map head with a 1-byte length argument for 2 entries.
      final loose = Uint8List.fromList([0xb8, 0x02, ...d.skip(1)]);
      expect(
        () => ContainerDirectory.decode(
          loose,
          plaintextLength: box.plain.bytes.length,
        ),
        throwsA(isA<MalformedDataException>()),
      );
    });
  });

  group('CRYPTO-5.7-d nested objects', () {
    test('every file opens with the FK of its entry', () async {
      for (var i = 0; i < files.length; i++) {
        final e = box.plain.entries[i];
        expect(e.objectId, files[i].header.objectId);
        expect(e.path, files[i].path);
        final got = await openContainerEntry(crypto, box.plain, e);
        expect(got.data, files[i].data);
        // Cut out, it is exactly the stand-alone document (CRYPTO-11-c),
        // and it comes only with the checked file (SHARE-3-e).
        expect(got.nestedBytes, files[i].bytes);
        expect(box.plain.nestedBytes(e), files[i].bytes);
      }
    });

    test('an empty file opens, padded or not', () async {
      for (final padded in [false, true]) {
        final f = await seal(Uint8List(0), padded: padded);
        final c = await sealContainer([f, files[0]]);
        expect(
          (await openContainerEntry(crypto, c.plain, c.plain.entries[0])).data,
          isEmpty,
        );
      }
    });

    test(
      'nested object of another type, of several parts, a container '
      'inside, foreign object_id and foreign key_commit are rejected',
      () async {
        final e = box.plain.entries[0];
        final good = box.plain.nestedBytes(e);
        Future<Uint8List> open(Uint8List bytes, {Uint8List? fk, int? size}) =>
            openNestedObject(
              crypto,
              bytes: bytes,
              objectId: e.objectId,
              fk: fk ?? e.fk,
              size: size ?? e.size,
            );

        final snap = await seal(
          patternBytes(10),
          type: ObjectType.indexSnapshot,
        );
        final inner = await seal(patternBytes(10), type: ObjectType.container);
        for (final (why, other) in [('snapshot', snap), ('container', inner)]) {
          expect(
            () => openNestedObject(
              crypto,
              bytes: other.bytes,
              objectId: other.header.objectId,
              fk: other.fk,
              size: 10,
            ),
            throwsA(isA<MalformedDataException>()),
            reason: why,
          );
        }
        // part_count = 2 in an otherwise valid header.
        final twoParts = Uint8List.fromList(good)..[87] = 2;
        expect(() => open(twoParts), throwsA(isA<MalformedDataException>()));
        // Nested object of another entry under this entry's o.
        expect(
          () => open(box.plain.nestedBytes(box.plain.entries[1])),
          throwsA(isA<MalformedDataException>()),
        );
        // FK swapped in the directory: key_commit does not match.
        expect(
          () => open(good, fk: box.plain.entries[1].fk),
          throwsA(isA<WrongKeyException>()),
        );
        // Size from the directory differs from the object (unpadded).
        expect(
          () => open(good, size: e.size + 1),
          throwsA(isA<IntegrityException>()),
        );
        // Padded: the length tail differs from s (CRYPTO-5.6-c).
        final p = box.plain.entries[1];
        expect(
          () => openNestedObject(
            crypto,
            bytes: box.plain.nestedBytes(p),
            objectId: p.objectId,
            fk: p.fk,
            size: p.size - 1,
          ),
          throwsA(isA<IntegrityException>()),
        );
        // A damaged segment.
        final broken = Uint8List.fromList(good)..[200] ^= 1;
        expect(() => open(broken), throwsA(isA<AuthenticationException>()));
      },
    );

    test('swapped nested objects are rejected', () async {
      final a = await seal(patternBytes(500, 7));
      final b = await seal(patternBytes(500, 8));
      final c = await sealContainer([a, b]);
      final swapped = Uint8List.fromList(c.plain.bytes);
      final ea = c.plain.entries[0];
      final eb = c.plain.entries[1];
      swapped.setRange(ea.off, ea.off + ea.len, b.bytes);
      swapped.setRange(eb.off, eb.off + eb.len, a.bytes);
      final parsed = ContainerPlaintext.parse(swapped);
      for (final e in parsed.entries) {
        expect(
          () => openContainerEntry(crypto, parsed, e),
          throwsA(isA<MalformedDataException>()),
        );
      }
    });

    test('a writer never pairs a nested object with another FK', () {
      final f = files[0];
      final it = f.item();
      final wrong = ContainerItem(
        objectId: it.objectId,
        fk: crypto.randomBytes(32),
        len: it.len,
        size: it.size,
        mtime: it.mtime,
        mime: it.mime,
      );
      expect(
        () => ContainerPlaintext.assemble(crypto, [(wrong, f.bytes)]),
        throwsA(isA<CryptoUsageError>()),
      );
    });

    test('a writer never puts a malformed nested object in', () async {
      final snap = await seal(patternBytes(10), type: ObjectType.indexSnapshot);
      expect(
        () => ContainerPlaintext.assemble(crypto, [(snap.item(), snap.bytes)]),
        throwsA(isA<CryptoUsageError>()),
      );
      final f = files[0];
      expect(
        () => ContainerPlaintext.assemble(crypto, [(f.item(), files[1].bytes)]),
        throwsA(isA<CryptoUsageError>()),
      );
    });
  });

  group('CRYPTO-5.7-e keys', () {
    test('container and every nested object have their own random keys', () {
      final fks = {
        hexOf(box.fk.extractBytes()),
        for (final f in files) hexOf(f.fk),
      };
      final ids = {
        hexOf(box.header.objectId),
        for (final f in files) hexOf(f.header.objectId),
      };
      final nonces = {
        hexOf(box.header.noncePrefix),
        for (final f in files) hexOf(f.header.noncePrefix),
      };
      expect(fks.length, 4);
      expect(ids.length, 4);
      expect(nonces.length, 4);
    });

    test('a repeated FK or object_id is never written', () {
      final a = files[0].item();
      final b = files[1].item();
      expect(
        () => ContainerDirectory.build([
          a,
          ContainerItem(
            objectId: b.objectId,
            fk: a.fk,
            len: b.len,
            size: b.size,
            mtime: 0,
            mime: 'x',
          ),
        ]),
        throwsA(isA<CryptoUsageError>()),
      );
      expect(
        () => ContainerDirectory.build([
          a,
          ContainerItem(
            objectId: a.objectId,
            fk: b.fk,
            len: b.len,
            size: b.size,
            mtime: 0,
            mime: 'x',
          ),
        ]),
        throwsA(isA<CryptoUsageError>()),
      );
    });
  });

  group('CRYPTO-5.7-f reading one file by a range', () {
    late InMemoryChannelBackend backend;
    late int boxMsg;

    setUp(() async {
      backend = InMemoryChannelBackend();
      boxMsg = await backend.sendDocument(
        partFileName(box.header.objectId, 0),
        box.part,
      );
    });

    Future<ContainedFile> readFile(
      int msg,
      ContainerEntry e, {
      Uint8List? objectId,
      SecureKey? fk,
      int? size,
      Uint8List? fileFk,
    }) => readContainedFile(
      crypto,
      source: ChannelPartSource(backend, [msg]),
      containerObjectId: objectId ?? box.header.objectId,
      containerFk: fk ?? box.fk,
      containerSize: size ?? box.plain.bytes.length,
      off: e.off,
      len: e.len,
      objectId: e.objectId,
      fk: fileFk ?? e.fk,
      size: e.size,
    );
    Future<Uint8List> read(
      int msg,
      ContainerEntry e, {
      Uint8List? objectId,
      SecureKey? fk,
      int? size,
    }) async => (await readFile(
      msg,
      e,
      objectId: objectId,
      fk: fk,
      size: size,
    )).nestedBytes;

    test('reads only the segments over the file', () async {
      for (var i = 0; i < files.length; i++) {
        final e = box.plain.entries[i];
        final before = backend.bytesReceived;
        final file = await readFile(boxMsg, e);
        expect(file.nestedBytes, files[i].bytes);
        expect(file.data, files[i].data);
        if (i == 0) {
          // A small file: the header (read once) and one segment.
          expect(
            backend.bytesReceived - before,
            lessThanOrEqualTo(96 + mib + 16),
          );
          expect(box.part.length, greaterThan(2 * mib));
        }
      }
    });

    test(
      'the header of another container with valid segments is rejected',
      () async {
        final other = await sealContainer([files[0], files[1], files[2]]);
        // Other container's header (same length, own object_id and key
        // commit) in front of this container's segments.
        final spliced = Uint8List.fromList(box.part)
          ..setRange(0, 96, other.part);
        final msg = await backend.sendDocument('x.0.mnm', spliced);
        final e = box.plain.entries[0];
        expect(() => read(msg, e), throwsA(isA<MalformedDataException>()));
        // Even with the other container's id: its key_commit is not ours.
        expect(
          () => read(msg, e, objectId: other.header.objectId),
          throwsA(isA<WrongKeyException>()),
        );
        // With the other container's key the segments do not open.
        expect(
          () => read(msg, e, objectId: other.header.objectId, fk: other.fk),
          throwsA(isA<AuthenticationException>()),
        );
      },
    );

    test('a part of another container is rejected', () async {
      final other = await sealContainer([files[2], files[1], files[0]]);
      final msg = await backend.sendDocument('y.0.mnm', other.part);
      expect(
        () => read(msg, box.plain.entries[0]),
        throwsA(isA<MalformedDataException>()),
      );
    });

    test('a wrong document length is rejected before any download', () async {
      final before = backend.bytesReceived;
      await expectLater(
        read(
          boxMsg,
          box.plain.entries[0],
          size: box.plain.bytes.length + 200000,
        ),
        throwsA(isA<MalformedDataException>()),
      );
      expect(backend.bytesReceived, before);
    });

    test('is_final is computed from the size, not guessed', () async {
      // Segment 0 of a two-segment container re-sealed with is_final = 1:
      // a reader that guessed "last segment I read is final" would accept.
      final first = box.plain.entries[0];
      final header = box.part.sublist(0, 80);
      final padded = Uint8List(
        ObjectLayout(paddedTotalLength(box.plain.bytes.length)).totalLength,
      )..setRange(0, box.plain.bytes.length, box.plain.bytes);
      final keys = FileKeys.derive(crypto, box.fk);
      final forged = crypto.aeadEncrypt(
        key: keys.contentKey,
        nonce: segmentNonce(box.header.noncePrefix, 0),
        plaintext: Uint8List.sublistView(padded, 0, mib),
        ad: segmentAd(header, 0, true),
      );
      keys.dispose();
      final part = Uint8List.fromList(box.part)
        ..setRange(96, 96 + forged.length, forged);
      final msg = await backend.sendDocument('z.0.mnm', part);
      expect(() => read(msg, first), throwsA(isA<AuthenticationException>()));
      // A container sealed with a non-Padmé length: the size gives another
      // document length, rejected before reading.
      final odd = await (() async {
        final fk = crypto.randomKey();
        final enc = ObjectEncryptor(crypto);
        final h = enc.newHeader(
          fk: fk,
          type: ObjectType.container,
          padded: true,
        );
        final b = BytesBuilder();
        await for (final c in enc.encrypt(
          fk: fk,
          header: h,
          dataLength: box.plain.bytes.length,
          data: streamOf(box.plain.bytes),
          totalLengthOverride: paddedTotalLength(box.plain.bytes.length) + 1,
        )) {
          b.add(c.bytes);
        }
        return (fk, h, b.takeBytes());
      })();
      final oddMsg = await backend.sendDocument('w.0.mnm', odd.$3);
      expect(
        () => read(oddMsg, first, objectId: odd.$2.objectId, fk: odd.$1),
        throwsA(isA<MalformedDataException>()),
      );
    });

    test(
      'a range over the directory gives no byte of it (CRYPTO-5.7-d)',
      () async {
        // Wrong off/len in an index: the range starts in the directory, the
        // only plaintext in a container, with the FK of every file.
        final e = box.plain.entries[0];
        final wrong = ContainerEntry(
          objectId: e.objectId,
          fk: e.fk,
          off: 5,
          len: box.plain.directory.dirLength + 200,
          size: e.size,
          mtime: e.mtime,
          mime: e.mime,
        );
        await expectLater(
          readFile(boxMsg, wrong),
          throwsA(isA<MalformedDataException>()),
        );
      },
    );

    test('the nested object is always checked (CRYPTO-5.7-d)', () async {
      // The FK of another entry: the container segments open, the nested
      // object does not.
      expect(
        () => readFile(
          boxMsg,
          box.plain.entries[0],
          fileFk: box.plain.entries[1].fk,
        ),
        throwsA(isA<WrongKeyException>()),
      );
    });

    test('a range outside the container is rejected', () async {
      final e = box.plain.entries[2];
      for (final (off, len) in [
        (0, 200),
        (4, 200),
        (e.off, e.len + 1),
        (e.off, 111),
      ]) {
        expect(
          () => readContainedFile(
            crypto,
            source: ChannelPartSource(backend, [boxMsg]),
            containerObjectId: box.header.objectId,
            containerFk: box.fk,
            containerSize: box.plain.bytes.length,
            off: off,
            len: len,
            objectId: e.objectId,
            fk: e.fk,
            size: e.size,
          ),
          throwsA(isA<MalformedDataException>()),
          reason: '$off+$len',
        );
      }
    });
  });

  group('CRYPTO-5.7-g repack copies byte for byte', () {
    test('a repack of live files passes the check', () async {
      final fresh = await sealContainer([files[2], files[0]]);
      verifyRepackedCopies(crypto, sources: [box.plain], repacked: fresh.plain);
    });

    test(
      'a file must be the same in every source, and its FK must open it',
      () async {
        final again = await sealContainer([files[0], files[1]]);
        // The same files in two sources: fine.
        verifyRepackedCopies(
          crypto,
          sources: [box.plain, again.plain],
          repacked: again.plain,
        );
        // The same object_id with other bytes in a second source.
        final other = Sealed(
          files[0].data,
          files[0].fk,
          files[0].header,
          Uint8List.fromList(files[0].bytes)..[files[0].bytes.length - 1] ^= 1,
          path: files[0].path,
        );
        final bad = await sealContainer([other, files[2]]);
        expect(
          () => verifyRepackedCopies(
            crypto,
            sources: [box.plain, bad.plain],
            repacked: again.plain,
          ),
          throwsA(isA<IntegrityException>()),
        );
        // A wrong FK copied from a source as it is: still refused.
        final d = dirMap(box.plain);
        ((d['e']! as List<Object?>)[0]! as Map<Object, Object?>)['k'] = crypto
            .randomBytes(32);
        final forged = ContainerPlaintext.parse(withDir(box.plain, d));
        expect(
          () =>
              verifyRepackedCopies(crypto, sources: [forged], repacked: forged),
          throwsA(isA<IntegrityException>()),
        );
      },
    );

    test('a changed s, m, mi, p or c is rejected', () async {
      // The padded file: `s + 1` still fits its `len` (CRYPTO-5.7-c).
      final f = files[1];
      final base = f.item();
      ContainerItem changed({
        int? size,
        int? mtime,
        String? mime,
        String? path,
        Uint8List? cid,
      }) => ContainerItem(
        objectId: base.objectId,
        fk: base.fk,
        len: base.len,
        size: size ?? base.size,
        mtime: mtime ?? base.mtime,
        mime: mime ?? base.mime,
        path: path ?? base.path,
        cid: cid ?? base.cid,
      );
      // Unchanged: passes.
      verifyRepackedCopies(
        crypto,
        sources: [box.plain],
        repacked: ContainerPlaintext.assemble(crypto, [(changed(), f.bytes)]),
      );
      for (final (why, item) in [
        ('s', changed(size: base.size + 1)),
        ('m', changed(mtime: base.mtime + 1)),
        ('mi', changed(mime: 'text/plain')),
        ('p', changed(path: 'другой/путь.jpg')),
        ('c', changed(cid: crypto.randomBytes(32))),
      ]) {
        expect(
          () => verifyRepackedCopies(
            crypto,
            sources: [box.plain],
            repacked: ContainerPlaintext.assemble(crypto, [(item, f.bytes)]),
          ),
          throwsA(isA<IntegrityException>()),
          reason: why,
        );
      }
    });

    test('changed bytes, another FK or an unknown file are rejected', () async {
      // The same file re-encrypted under the same object_id: other bytes.
      final f = files[0];
      final key = crypto.secureCopy(f.fk);
      final enc = ObjectEncryptor(crypto);
      final again = BytesBuilder();
      await for (final c in enc.encrypt(
        fk: key,
        header: ObjectHeader(
          type: ObjectType.file,
          padded: true, // other padding
          objectId: f.header.objectId,
          noncePrefix: f.header.noncePrefix,
          keyCommit: f.header.keyCommit,
        ),
        dataLength: f.data.length,
        data: streamOf(f.data),
      )) {
        again.add(c.bytes);
      }
      key.dispose();
      final changed = Sealed(f.data, f.fk, f.header, again.takeBytes());
      for (final repack in [
        [changed, files[1]],
        [await seal(patternBytes(5)), files[1]],
      ]) {
        final c = await sealContainer(repack);
        expect(
          () => verifyRepackedCopies(
            crypto,
            sources: [box.plain],
            repacked: c.plain,
          ),
          throwsA(isA<IntegrityException>()),
        );
      }
      // Same bytes, but the directory gives another FK.
      final d = dirMap(box.plain);
      final e0 = (d['e']! as List<Object?>)[0]! as Map<Object, Object?>;
      e0['k'] = crypto.randomBytes(32);
      final forged = ContainerPlaintext.parse(withDir(box.plain, d));
      expect(
        () => verifyRepackedCopies(
          crypto,
          sources: [box.plain],
          repacked: forged,
        ),
        throwsA(isA<IntegrityException>()),
      );
    });

    // Review A of PR #128, finding 6: the parameter the repack of a
    // container passes (SYNC-7.3-d). `false` skips one check only, `k`
    // against the `key_commit` of the nested header (CRYPTO-5.7-d).
    test('checkKeys: false accepts a k that does not open the file and '
        'nothing else (CRYPTO-5.7-d, CRYPTO-5.7-g)', () async {
      ContainerItem itemOf(ContainerEntry e, {Uint8List? fk, int? mtime}) =>
          ContainerItem(
            objectId: e.objectId,
            fk: fk ?? e.fk,
            len: e.len,
            size: e.size,
            mtime: mtime ?? e.mtime,
            mime: e.mime,
            path: e.path,
            cid: e.cid,
          );
      // An old container whose first file has a wrong `k` in the directory.
      final d = dirMap(box.plain);
      final wrongK = crypto.randomBytes(32);
      ((d['e']! as List<Object?>)[0]! as Map<Object, Object?>)['k'] = wrongK;
      final old = ContainerPlaintext.parse(withDir(box.plain, d));
      final e0 = old.entries[0];
      final e1 = old.entries[1];
      expect(e0.fk, wrongK);
      final asIs = [
        (itemOf(e0), old.nestedBytes(e0)),
        (itemOf(e1), old.nestedBytes(e1)),
      ];

      // assemble: `true` (the default) refuses the wrong k, `false` takes it
      // and copies the bytes and the k as they are.
      expect(
        () => ContainerPlaintext.assemble(crypto, asIs),
        throwsA(isA<CryptoUsageError>()),
      );
      expect(
        () => ContainerPlaintext.assemble(crypto, asIs, checkKeys: true),
        throwsA(isA<CryptoUsageError>()),
      );
      final moved = ContainerPlaintext.assemble(crypto, asIs, checkKeys: false);
      expect(moved.entries[0].fk, wrongK);
      expect(moved.nestedBytes(moved.entries[0]), old.nestedBytes(e0));
      expect(moved.nestedBytes(moved.entries[1]), old.nestedBytes(e1));

      // assemble with `false` still checks the shape of a nested object:
      // another object_id, another type, another length.
      final asContainer = await seal(
        patternBytes(7),
        type: ObjectType.container,
      );
      for (final (why, bad) in [
        (
          'object_id',
          (
            ContainerItem(
              objectId: crypto.randomBytes(e1.objectId.length),
              fk: e1.fk,
              len: e1.len,
              size: e1.size,
              mtime: e1.mtime,
              mime: e1.mime,
            ),
            old.nestedBytes(e1),
          ),
        ),
        ('type', (asContainer.item(), asContainer.bytes)),
        (
          'length',
          (itemOf(e1), Uint8List.fromList([...old.nestedBytes(e1), 0])),
        ),
      ]) {
        expect(
          () => ContainerPlaintext.assemble(crypto, [
            asIs[0],
            bad,
          ], checkKeys: false),
          throwsA(isA<CryptoUsageError>()),
          reason: why,
        );
      }

      // verifyRepackedCopies: `true` refuses the copy with the wrong k,
      // `false` passes it.
      expect(
        () => verifyRepackedCopies(crypto, sources: [old], repacked: moved),
        throwsA(isA<IntegrityException>()),
      );
      expect(
        () => verifyRepackedCopies(
          crypto,
          sources: [old],
          repacked: moved,
          checkKeys: true,
        ),
        throwsA(isA<IntegrityException>()),
      );
      verifyRepackedCopies(
        crypto,
        sources: [old],
        repacked: moved,
        checkKeys: false,
      );

      // With `false` it still refuses other bytes, another FK, another
      // field and a file no source has.
      final otherBytes = Uint8List.fromList(old.nestedBytes(e0));
      otherBytes[otherBytes.length - 1] ^= 1;
      final unknown = await seal(patternBytes(5));
      for (final (why, first) in [
        ('bytes', (itemOf(e0), otherBytes)),
        ('k', (itemOf(e0, fk: crypto.randomBytes(32)), old.nestedBytes(e0))),
        ('m', (itemOf(e0, mtime: e0.mtime + 1), old.nestedBytes(e0))),
        ('unknown', (unknown.item(), unknown.bytes)),
      ]) {
        final c = ContainerPlaintext.assemble(crypto, [
          first,
          asIs[1],
        ], checkKeys: false);
        expect(
          () => verifyRepackedCopies(
            crypto,
            sources: [old],
            repacked: c,
            checkKeys: false,
          ),
          throwsA(isA<IntegrityException>()),
          reason: why,
        );
      }
    });
  });
}
