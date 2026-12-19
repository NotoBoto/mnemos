// Recovery by captions with containers (INDEX_SYNC_SPEC.md 6.5,
// SYNC-6.5-b): the directory, read by ranges, stands for the captions of
// its files; `4 + dir_len ≤ s` is checked before more segments are read.
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

/// A file sealed as a nested object (CRYPTO-5.7-d).
final class Nested {
  Nested(this.data, this.fk, this.header, this.bytes, this.path);
  final Uint8List data;
  final Uint8List fk;
  final ObjectHeader header;
  final Uint8List bytes;
  final String? path;

  Uint8List get id => header.objectId;

  ContainerItem item() => ContainerItem(
    objectId: header.objectId,
    fk: fk,
    len: bytes.length,
    size: data.length,
    mtime: 1700000000000 + data.length,
    mime: 'text/plain',
    path: path,
  );
}

Future<Nested> nested(
  int length,
  int seed, {
  String? path,
  bool padded = false,
}) async {
  final data = patternBytes(length, seed);
  final key = crypto.randomKey();
  try {
    final (h, parts) = await encryptToParts(key, data, padded: padded);
    return Nested(data, key.extractBytes(), h, parts.single, path);
  } finally {
    key.dispose();
  }
}

/// Uploads a container of [files] with its caption (`t = 7`, CRYPTO-7-f).
Future<UploadedObject> uploadContainer(
  SimDevice d,
  List<Nested> files, {
  Uint8List? plaintext,
}) => uploadObject(
  crypto: crypto,
  keys: d.ring,
  channel: d.net,
  type: ObjectType.container,
  data:
      plaintext ??
      ContainerPlaintext.assemble(crypto, [
        for (final f in files) (f.item(), f.bytes),
      ]).bytes,
  mime: ContainerFormat.captionMime,
  mtimeMs: 0,
  padded: true,
);

/// Counts the bytes read through a [PartSource].
final class CountingSource implements PartSource {
  CountingSource(this.inner);
  final PartSource inner;
  int bytesRead = 0;

  @override
  Future<int> partLength(int partIndex) => inner.partLength(partIndex);

  @override
  Future<Uint8List> read(int partIndex, int offset, int length) {
    bytesRead += length;
    return inner.read(partIndex, offset, length);
  }
}

void main() {
  setUpAll(initCrypto);

  late SimNet net;
  late SimDevice a;
  final devices = <SimDevice>[];
  SimDevice device(String name) {
    final d = SimDevice(net, name);
    devices.add(d);
    return d;
  }

  setUp(() async {
    net = SimNet(seed: 13);
    a = device('ПК');
    await a.run([register(a)]);
  });

  tearDown(() {
    for (final d in devices) {
      d.dispose();
    }
    devices.clear();
  });

  test('SYNC-6.5-b: files of containers come back by their directories; a '
      'file in two containers is taken from the newest; a container with '
      'no taken file is not registered; a damaged one is skipped', () async {
    final f1 = await nested(300, 1, path: 'Документы/a.txt');
    final f2 = await nested(5000, 2, padded: true);
    final f3 = await nested(70, 3, path: 'b.txt');
    // An older copy of f1 alone: every file of it is taken from newer ones.
    final onlyOld = await uploadContainer(a, [f1]);
    final x = await uploadContainer(a, [f1, f2]);
    // A repack of x without f2 plus f3 (x not yet collected): f1 from y.
    final y = await uploadContainer(a, [f1, f3]);
    // A damaged container: a directory that does not parse.
    final damaged = Uint8List.fromList([0, 0, 0, 2, 0xa1, 0x01, 1, 2, 3]);
    await uploadContainer(a, const [], plaintext: damaged);

    final e = device('E');
    e.enqueue([register(e)]);
    final r = Recovery(engine: e.engine, channel: net);
    expect(await r.fromCaptions(), 3);
    expect(r.damagedContainers, hasLength(1));
    await e.settle();

    final sql = e.engine.sql;
    Map<String, Object?> obj(Uint8List id) => objectRow(sql, id);
    expect(obj(f1.id)['container'], y.objectId);
    expect(obj(f3.id)['container'], y.objectId);
    expect(obj(f2.id)['container'], x.objectId);
    expect(obj(f2.id)['padded'], 1);
    expect(obj(f1.id)['padded'], 0);
    expect(obj(f1.id)['size'], 300);
    expect(
      sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [
        onlyOld.objectId,
      ]),
      isFalse,
    );
    for (final box in [x, y]) {
      final row = obj(box.objectId);
      expect(row['type'], 7);
      expect(row['state'], 0);
      expect(row['padded'], 1);
    }
    final live = liveNodes(sql);
    expect(live['a.txt']!['parent_id'], live['Документы']!['node_id']);
    expect(live['b.txt']!['parent_id'], isNull);
    expect(live['b.txt']!['modified_at'], 1700000000070);
    expect(
      live[hexOf(f2.id)]!['parent_id'],
      live[recoveredFolderName]!['node_id'],
    );

    // A file opens from the registered index by a range read.
    final row = obj(f1.id);
    final boxRow = obj(y.objectId);
    final fk = crypto.secureCopy(boxRow['fk']! as Uint8List);
    try {
      final file = await readContainedFile(
        crypto,
        source: ChannelPartSource(net, [y.parts.single.msgId]),
        containerObjectId: y.objectId,
        containerFk: fk,
        containerSize: boxRow['size']! as int,
        off: row['container_off']! as int,
        len: row['container_len']! as int,
        objectId: f1.id,
        fk: row['fk']! as Uint8List,
        size: 300,
      );
      expect(file.data, f1.data);
    } finally {
      fk.dispose();
    }

    // Another device converges through the journal; a second recovery
    // registers nothing.
    final g = device('G');
    await g.pull();
    expect(g.hash, e.hash);
    expect(await Recovery(engine: e.engine, channel: net).fromCaptions(), 0);
  });

  group('readContainerIndex (SYNC-6.5-b, CRYPTO-5.7-f)', () {
    Future<(UploadedObject, Uint8List)> upload(Uint8List plain) async {
      final o = await uploadContainer(a, const [], plaintext: plain);
      return (o, o.fk);
    }

    Future<ContainerIndex> read(
      UploadedObject o,
      PartSource source, {
      int? size,
    }) async {
      final fk = crypto.secureCopy(o.fk);
      try {
        return await readContainerIndex(
          crypto,
          source: source,
          containerObjectId: o.objectId,
          containerFk: fk,
          containerSize: size ?? o.size,
        );
      } finally {
        fk.dispose();
      }
    }

    test('reads the directory only, padding from the layout', () async {
      final big = await nested(3 * 1024 * 1024 ~/ 2, 7); // over a segment
      final small = await nested(10, 8, padded: true);
      final o = await uploadContainer(a, [big, small]);
      final src = CountingSource(
        ChannelPartSource(net, [o.parts.single.msgId]),
      );
      final idx = await read(o, src);
      expect(idx.directory.entries.map((e) => e.objectId), [big.id, small.id]);
      expect(idx.padded.values, [false, true]);
      expect(
        src.bytesRead,
        lessThanOrEqualTo(
          2 * (ObjectFormat.partHeaderSize + ObjectFormat.chunkSize + 16),
        ),
        reason: 'the first segment (twice: dir_len, dir), not the files',
      );
    });

    test('4 + dir_len > s is refused before more segments are read '
        '(adversary of PR #103, item 5)', () async {
      // dir_len claims the whole 3 MiB plaintext: past s by 4 bytes.
      final plain = Uint8List(3 * 1024 * 1024);
      final n = plain.length - 3;
      plain.setAll(0, [
        n >> 24 & 0xff,
        n >> 16 & 0xff,
        n >> 8 & 0xff,
        n & 0xff,
      ]);
      final (o, _) = await upload(plain);
      final src = CountingSource(
        ChannelPartSource(net, [o.parts.single.msgId]),
      );
      await expectLater(
        read(o, src),
        throwsA(
          isA<MalformedDataException>().having(
            (e) => e.toString(),
            'message',
            contains('dir_len'),
          ),
        ),
      );
      // The header and the first segment only (1 MiB + tag).
      expect(
        src.bytesRead,
        lessThanOrEqualTo(
          ObjectFormat.partHeaderSize + ObjectFormat.chunkSize + 16,
        ),
      );
    });

    test('dir_len 0 and a wrong s are refused', () async {
      final f = await nested(10, 9);
      final o = await uploadContainer(a, [f]);
      final src = ChannelPartSource(net, [o.parts.single.msgId]);
      await expectLater(
        read(o, src, size: o.size + 1),
        throwsA(isA<MnemosCryptoException>()),
      );
      final zero = Uint8List(200);
      final (z, _) = await upload(zero);
      await expectLater(
        read(z, ChannelPartSource(net, [z.parts.single.msgId])),
        throwsA(isA<MalformedDataException>()),
      );
    });
  });
}
