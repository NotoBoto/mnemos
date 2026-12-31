// Repacking of small-file containers by a device (INDEX_SYNC_SPEC.md 7.3:
// SYNC-7.3-d … SYNC-7.3-g), the check of a nested file for «Освободить
// место» (SYNC-7.3-c) and containers before «Сжать историю» (SYNC-7.4-d).
// The apply of `container.repack` itself: containers_apply_test.dart and
// containers_convergence_test.dart.
import 'dart:io';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_core/testing.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

const day = 24 * 3600;

void main() {
  setUpAll(initCrypto);

  late SimNet net;
  late SimDevice a, b;
  late Map<String, LocalSource> files;
  var clockMs = 0;

  Future<void> world() async {
    net = SimNet(seed: 11);
    clockMs = net.clock * 1000;
    a = SimDevice(net, 'A', nowMs: () => clockMs);
    b = SimDevice(net, 'B', nowMs: () => clockMs);
    await a.run([register(a)]);
    await b.run([register(b)]);
    await a.pull();
    files = {};
  }

  setUp(world);

  tearDown(() {
    a.dispose();
    b.dispose();
  });

  FileTransfers transfers(SimDevice d) => FileTransfers(
    engine: d.engine,
    backend: net,
    scheduler: TransferScheduler(
      policy: const TransferPolicy(),
      nowMs: () => clockMs,
      sleep: (d) async => clockMs += d.inMilliseconds,
    ),
    sources: (k) => files[k],
    sinks: (k, {required resumeAt}) async => MemorySink(),
    nowMs: () => clockMs,
  );

  ContainerRepacker repacker(SimDevice d, {DiagLog? log}) => ContainerRepacker(
    engine: d.engine,
    channel: net,
    nowMs: () => clockMs,
    log: log,
  );

  Maintenance m(SimDevice d) => Maintenance(
    engine: d.engine,
    channel: net,
    mayCollect: repacker(d).mayCollect,
  );

  int now() => clockMs ~/ 1000;

  void advance(int seconds) {
    clockMs += seconds * 1000;
    net.clock += seconds;
  }

  void fresh(SimDevice d) =>
      d.engine.noteFreshMessage(date: net.clock, nowSeconds: now());

  /// Device [d] uploads [n] files `f0.bin`… of [size] bytes as one
  /// container; returns the container's `object_id`.
  Future<Uint8List> pack(
    SimDevice d,
    int n, {
    int size = 1000,
    String Function(int i)? path,
  }) async {
    final t = transfers(d);
    final batch = t.newBatch();
    for (var i = 0; i < n; i++) {
      files['f$i'] = MemorySource(patternBytes(size, 1 + i));
      t.enqueueUpload(
        assetKey: 'f$i',
        name: 'f$i.bin',
        path: path?.call(i),
        batch: batch,
      );
    }
    await t.runAll();
    await d.settle();
    return d.engine.sql.one(
          'SELECT object_id FROM objects WHERE type = 7 ORDER BY created_at '
          'DESC, object_id LIMIT 1',
        )!['object_id']!
        as Uint8List;
  }

  Map<String, Object?> node(SimDevice d, String name) =>
      d.engine.sql.one('SELECT * FROM nodes WHERE name = ?', [name])!;

  Map<String, Object?> object(SimDevice d, Uint8List id) =>
      d.engine.sql.one('SELECT * FROM objects WHERE object_id = ?', [id])!;

  Map<String, Object?> fileObject(SimDevice d, String name) =>
      object(d, node(d, name)['object_id']! as Uint8List);

  /// The file is deleted for good and collected (`state = 3`).
  Future<void> kill(SimDevice d, String name) async {
    final n = node(d, name);
    await d.run([
      op('node.purge', {'node_id': n['node_id']}),
    ]);
    await d.run([
      op('object.gc', {'object_id': n['object_id']}),
    ]);
  }

  int partOf(SimDevice d, Uint8List id) =>
      (cborDecode(object(d, id)['part_msg_ids']! as Uint8List)! as List).single
          as int;

  Future<ContainerPlaintext> open(SimDevice d, Uint8List id) async {
    final o = object(d, id);
    final fk = crypto.secureCopy(Uint8List.fromList(o['fk']! as Uint8List));
    try {
      return await openContainer(
        crypto,
        source: MemoryPartSource([net.documents[partOf(d, id)]!]),
        containerObjectId: id,
        containerFk: fk,
        containerSize: o['size']! as int,
        partHash:
            (cborDecode(o['part_hashes']! as Uint8List)! as List).single
                as Uint8List,
      );
    } finally {
      fk.dispose();
    }
  }

  List<Uint8List> liveContainers(SimDevice d) => [
    for (final r in d.engine.sql.select(
      'SELECT object_id FROM objects WHERE type = 7 AND state = 0 '
      'ORDER BY object_id',
    ))
      r['object_id']! as Uint8List,
  ];

  /// Channel documents that are not a part of any object of the index.
  List<int> strayDocuments(SimDevice d) {
    final parts = <int>{
      for (final r in d.engine.sql.select('SELECT part_msg_ids FROM objects'))
        ...(cborDecode(r['part_msg_ids']! as Uint8List)! as List).cast<int>(),
    };
    return [
      for (final id in net.documents.keys)
        if (!parts.contains(id)) id,
    ]..sort();
  }

  DiagLog newLog(MemoryDiagStore store) => DiagLog(
    crypto: crypto,
    key: crypto.randomKey(),
    store: store,
    nowMs: () => clockMs,
  );

  group('which containers (SYNC-7.3-d)', () {
    test('a quarter of the plaintext collected makes a candidate; a '
        'collected hidden file does without the threshold; before «Сжать '
        'историю» any collected file does (SYNC-7.4-d)', () async {
      final box = await pack(a, 5);
      final r = repacker(a);
      expect(r.candidates(now()), isEmpty, reason: 'nothing collected');
      await kill(a, 'f0.bin');
      expect(r.candidates(now()), isEmpty, reason: 'a fifth');
      expect(r.candidates(now(), beforeCompaction: true), [box]);
      await kill(a, 'f1.bin');
      expect(r.candidates(now()), [box], reason: 'two fifths');
    });

    test('a collected file that was hidden: no threshold', () async {
      final box = await pack(a, 5);
      await a.run([
        op('node.set', {
          'node_id': node(a, 'f0.bin')['node_id'],
          'hidden': true,
        }),
      ]);
      await kill(a, 'f0.bin');
      expect(repacker(a).candidates(now()), [box]);
    });

    test('a container not in state 0 is no candidate', () async {
      await pack(a, 2);
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      expect(liveContainers(a), isEmpty);
      expect(repacker(a).candidates(now(), beforeCompaction: true), isEmpty);
    });
  });

  group('who repacks (SYNC-7.3-f)', () {
    test('the creator; another device only when the creator was not seen '
        'for 7 days by a trusted clock (SYNC-5.7-b), before its own '
        'compaction, or when the creator is retired', () async {
      final box = await pack(a, 4);
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      await b.settle();
      expect(repacker(a).candidates(now()), [box]);
      fresh(b);
      expect(repacker(b).candidates(now()), isEmpty, reason: 'owner active');
      expect(repacker(b).candidates(now(), beforeCompaction: true), [box]);

      advance(7 * day + 60);
      expect(repacker(b).candidates(now()), isEmpty, reason: 'clock unsure');
      fresh(b);
      expect(repacker(b).candidates(now()), [box], reason: 'owner absent');

      // The owner shows up: not absent any more.
      await m(a).run(now(), forceSeen: true);
      await a.settle();
      await b.settle();
      fresh(b);
      expect(repacker(b).candidates(now()), isEmpty);

      // Retired owner: the active device with the least device_id.
      final c = SimDevice(net, 'C', nowMs: () => clockMs);
      addTearDown(c.dispose);
      await c.run([register(c)]);
      await b.run([
        op('device.retire', {'device_id': a.deviceId}),
      ]);
      await c.settle();
      await b.settle();
      final least = hexOf(b.deviceId).compareTo(hexOf(c.deviceId)) < 0 ? b : c;
      final other = identical(least, b) ? c : b;
      expect(repacker(least).candidates(now()), [box]);
      expect(repacker(other).candidates(now()), isEmpty);
    });
  });

  group('how (SYNC-7.3-d, SYNC-7.3-e)', () {
    test('the live files move byte for byte into a new container that was '
        'read back from the server; one record; the old one loses its '
        'holders; the check is recorded for the new container '
        '(SYNC-7.3-c, CRYPTO-5.7-g)', () async {
      final box = await pack(a, 5, path: (i) => 'Docs/f$i.bin');
      // A rename must not reach the new directory (`p` stays).
      await a.run([
        op('node.rename', {
          'node_id': node(a, 'f3.bin')['node_id'],
          'name': 'renamed.bin',
        }),
      ]);
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      final before = {
        for (final n in ['f2.bin', 'renamed.bin', 'f4.bin'])
          n: fileObject(a, n),
      };
      final oldPlain = await open(a, box);
      final records = net.messages.length;

      final r = repacker(a);
      final downloads = <int>[];
      net.onDownload = (id, bytes) {
        downloads.add(id);
        return bytes;
      };
      expect(await r.run(now()), 1);
      net.onDownload = null;
      // SYNC-7.3-e: the local copy is dropped, then the new container is
      // downloaded again.
      final sentMsg = net.documents.keys.reduce((x, y) => x > y ? x : y);
      expect(net.forgotten, [sentMsg]);
      expect(downloads, [partOf(a, box), sentMsg]);
      expect(r.hasJobs, isTrue);

      await a.settle();
      expect(net.messages.length, records + 2, reason: 'container + 1 record');
      r.settle();
      expect(r.hasJobs, isFalse);
      await b.settle();
      expect(a.hash, b.hash);

      final fresh = liveContainers(b).single;
      expect(fresh, isNot(box));
      expect(object(b, box)['state'], 2);
      expect(partOf(b, fresh), sentMsg);
      final plain = await open(b, fresh);
      expect(plain.entries, hasLength(3));
      for (final (i, n) in [(2, 'f2.bin'), (3, 'renamed.bin'), (4, 'f4.bin')]) {
        final f = fileObject(b, n);
        // CRYPTO-4.5-g: the same FK and created_at, so an unfinished
        // rotation finds the file in the new container.
        expect(f['fk'], before[n]!['fk']);
        expect(f['created_at'], before[n]!['created_at']);
        expect(f['state'], 0);
        expect(f['container'], fresh);
        final e = plain.entries.singleWhere(
          (e) => hexOf(e.objectId) == hexOf(f['object_id']! as Uint8List),
        );
        expect(e.off, f['container_off']);
        expect(e.path, 'Docs/f$i.bin', reason: 'p of the old directory');
        final was = oldPlain.entries.singleWhere(
          (o) => hexOf(o.objectId) == hexOf(e.objectId),
        );
        expect(plain.nestedBytes(e), oldPlain.nestedBytes(was));
        expect(
          (await openContainerEntry(crypto, plain, e)).data,
          patternBytes(1000, 1 + i),
        );
        final v = a.engine.sql.one(
          'SELECT * FROM verified_objects WHERE object_id = ?',
          [f['object_id']],
        )!;
        expect(v['container'], fresh);
        expect(v['cid_ok'], 1);
      }
      expect(repacker(a).candidates(now(), beforeCompaction: true), isEmpty);
      expect(a.engine.readOnly, isFalse);
    });

    test('the new container differs on the server: no record, it goes to '
        'own deletions, the old one stays; three attempts a window '
        '(SYNC-7.3-e, SYNC-7.3-g)', () async {
      final box = await pack(a, 4);
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      final oldMsg = partOf(a, box);
      net.onDownload = (id, bytes) => id == oldMsg
          ? bytes
          : (Uint8List.fromList(bytes)..[bytes.length ~/ 2] ^= 1);
      final r = repacker(a)..beginWindow();
      final sent = <int>[];
      for (var i = 0; i < 3; i++) {
        expect(await r.repack(box), RepackResult.failed, reason: 'attempt $i');
        sent.add(net.documents.keys.reduce((x, y) => x > y ? x : y));
      }
      expect(sent.toSet(), hasLength(3));
      expect(await r.repack(box), RepackResult.skipped, reason: 'SYNC-7.3-g');
      expect(await r.run(now()), 0);
      expect(a.engine.pendingOps(), isEmpty);
      expect(r.hasJobs, isFalse);
      expect(a.engine.pendingPartDeletions(), sent);
      await m(a).runDeletions();
      await a.settle();
      expect(strayDocuments(a), isEmpty);
      expect(liveContainers(a), [box]);
      expect(fileObject(a, 'f2.bin')['container'], box);

      // The next window tries again.
      net.onDownload = null;
      r.beginWindow();
      expect(await r.run(now()), 1);
      await a.settle();
      expect(liveContainers(a).single, isNot(box));
    });

    test('the local copy cannot be dropped: not verified, no record '
        '(SYNC-7.3-e)', () async {
      final box = await pack(a, 3);
      await kill(a, 'f0.bin');
      net.injectFailure(const NetworkError(), op: 'forget');
      expect(await repacker(a).repack(box), RepackResult.failed);
      expect(net.forgotten, isEmpty);
      expect(a.engine.pendingOps(), isEmpty);
      expect(a.engine.pendingPartDeletions(), hasLength(1));
      // The same for the check of a nested file (SYNC-7.3-c).
      final f1 = fileObject(a, 'f1.bin')['object_id']! as Uint8List;
      net.injectFailure(const NetworkError(), op: 'forget');
      expect(await m(a).verifyForFreeSpace(f1), isFalse);
      expect(a.engine.sql.select('SELECT 1 FROM verified_objects'), isEmpty);
    });

    test('the new container is gone from the server: the same', () async {
      final box = await pack(a, 3);
      await kill(a, 'f0.bin');
      final oldMsg = partOf(a, box);
      net.onDownload = (id, bytes) {
        if (id != oldMsg) throw const ChannelNotFound();
        return bytes;
      };
      expect(await repacker(a).repack(box), RepackResult.failed);
      expect(a.engine.pendingOps(), isEmpty);
      expect(a.engine.pendingPartDeletions(), hasLength(1));
    });

    test('the old container does not pass its part_hash: an attempt is '
        'spent, nothing is sent (CRYPTO-5.3-c)', () async {
      final box = await pack(a, 3);
      await kill(a, 'f0.bin');
      final docs = net.documents.length;
      net.documents[partOf(a, box)]![300] ^= 1;
      expect(await repacker(a).repack(box), RepackResult.failed);
      expect(net.documents.length, docs);
    });
  });

  group('directory and index (SYNC-7.3-d, SYNC-7.3-g)', () {
    /// The directory entry of file [name] in container [box].
    Future<ContainerEntry> entryOf(
      SimDevice d,
      Uint8List box,
      String name,
    ) async {
      final id = fileObject(d, name)['object_id']! as Uint8List;
      return (await open(
        d,
        box,
      )).entries.singleWhere((e) => hexOf(e.objectId) == hexOf(id));
    }

    /// Replaces container [box] of [d] (document and index) by one whose
    /// directory is made by [tweak] from the old entries: the nested bytes
    /// stay, so a changed `k` or a dropped `c` is a file the old writer
    /// made wrongly. Only the index of [d] follows; returns the new id.
    Future<Uint8List> forge(
      SimDevice d,
      Uint8List box,
      ContainerItem Function(ContainerEntry e) tweak, {
      void Function(ContainerPlaintext plain, Uint8List bytes)? spoil,
    }) async {
      final was = await open(d, box);
      var forged = ContainerPlaintext.assemble(crypto, [
        for (final e in was.entries) (tweak(e), was.nestedBytes(e)),
      ], checkKeys: false);
      if (spoil != null) {
        // Bytes a writer would refuse: changed after the assembly.
        final bytes = Uint8List.fromList(forged.bytes);
        spoil(forged, bytes);
        forged = ContainerPlaintext.parse(bytes);
      }
      final fk = crypto.randomKey();
      final enc = ObjectEncryptor(crypto);
      final header = enc.newHeader(
        fk: fk,
        type: ObjectType.container,
        padded: true,
      );
      final b = BytesBuilder(copy: false);
      await for (final piece in enc.encrypt(
        fk: fk,
        header: header,
        dataLength: forged.bytes.length,
        data: Stream.value(forged.bytes),
      )) {
        b.add(piece.bytes);
      }
      final part = b.takeBytes();
      final rawFk = fk.extractBytes();
      fk.dispose();
      net.documents[partOf(d, box)] = part;
      final sql = d.engine.sql;
      sql.exec('PRAGMA foreign_keys = OFF');
      sql.exec(
        'UPDATE objects SET object_id = ?, fk = ?, size = ?, part_hashes = ? '
        'WHERE object_id = ?',
        [
          header.objectId,
          rawFk,
          forged.bytes.length,
          cborEncode([partHash(crypto, part)]),
          box,
        ],
      );
      sql.exec('UPDATE objects SET container = ? WHERE container = ?', [
        header.objectId,
        box,
      ]);
      for (final e in forged.entries) {
        sql.exec('UPDATE objects SET container_off = ? WHERE object_id = ?', [
          e.off,
          e.objectId,
        ]);
      }
      return header.objectId;
    }

    ContainerItem same(ContainerEntry e, {Uint8List? fk, bool noCid = false}) =>
        ContainerItem(
          objectId: e.objectId,
          fk: fk ?? e.fk,
          len: e.len,
          size: e.size,
          mtime: e.mtime,
          mime: e.mime,
          path: e.path,
          cid: noCid ? null : e.cid,
        );

    /// A container with f0, f1 (collected), f2, f3, known to both devices.
    Future<Uint8List> packed() async {
      await pack(a, 4, path: (i) => 'Docs/f$i.bin');
      await b.settle();
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      await b.settle();
      return fileObject(a, 'f3.bin')['container']! as Uint8List;
    }

    /// Another container (files g0, g1) uploaded first.
    Future<Uint8List> packOther() async {
      await pack(a, 2, size: 900);
      for (var i = 0; i < 2; i++) {
        await a.run([
          op('node.rename', {
            'node_id': node(a, 'f$i.bin')['node_id'],
            'name': 'g$i.bin',
          }),
        ]);
      }
      await b.settle();
      return fileObject(a, 'g0.bin')['container']! as Uint8List;
    }

    test('a directory entry without a row in the index is carried over as '
        'it is (same bytes, same record, new offset), is not in entries '
        'and not opened; a late registration into the old container makes '
        'the file readable there (SYNC-7.3-d item 5, SYNC-4.5-h)', () async {
      final box = await pack(a, 4, path: (i) => 'Docs/f$i.bin');
      await b.settle();
      final f3 = fileObject(a, 'f3.bin');
      final f3id = f3['object_id']! as Uint8List;
      final was3 = await entryOf(a, box, 'f3.bin');
      for (final d in [a, b]) {
        d.engine.sql.exec('DELETE FROM objects WHERE object_id = ?', [f3id]);
      }
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      await b.settle();
      final oldPlain = await open(a, box);
      final dead = [
        for (final n in ['f0.bin', 'f1.bin']) fileObject(a, n)['object_id'],
      ];

      final r = repacker(a);
      expect(await r.repack(box), RepackResult.queued);
      final repack = a.engine.pendingOps().last.fields;
      expect(
        [for (final e in repack['entries']! as List) (e as Map)['object_id']],
        [fileObject(a, 'f2.bin')['object_id']],
        reason: 'the carried file is not in entries',
      );
      await a.settle();
      r.settle();
      await b.settle();
      expect(a.hash, b.hash);
      final fresh = liveContainers(b).single;
      final plain = await open(b, fresh);
      expect(plain.entries, hasLength(2), reason: 'f2 and f3, not f0, f1');
      final e3 = plain.entries.singleWhere(
        (e) => hexOf(e.objectId) == hexOf(f3id),
      );
      expect(plain.nestedBytes(e3), oldPlain.nestedBytes(was3));
      expect(e3.fk, was3.fk);
      expect(e3.path, was3.path);
      expect(e3.size, was3.size);
      expect(e3.mtime, was3.mtime);
      expect(e3.cid, was3.cid);
      expect(e3.off, isNot(was3.off));
      expect(
        plain.entries.any(
          (e) => dead.any((o) => hexOf(e.objectId) == hexOf(o! as Uint8List)),
        ),
        isFalse,
      );
      expect(
        b.engine.sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [
          f3id,
        ]),
        isFalse,
        reason: 'the repack registers nothing',
      );
      expect(
        a.engine.sql.select(
          'SELECT object_id FROM verified_objects WHERE container = ?',
          [fresh],
        ),
        hasLength(1),
        reason: 'only f2 was opened',
      );

      // The late write into the old container (its second registration
      // record): the old container is held again and the file reads there.
      expect(object(b, box)['state'], 2);
      await b.run([
        op('object.add', {
          'object_id': f3id,
          'type': 1,
          'fk': f3['fk'],
          'size': f3['size'],
          'mime': f3['mime'],
          'padded': false,
          'parts': const <Object?>[],
          'in': {'o': box, 'off': was3.off, 'len': was3.len},
        }),
      ]);
      await a.settle();
      expect(a.hash, b.hash);
      for (final d in [a, b]) {
        expect(object(d, box)['state'], 0, reason: 'SYNC-7.1-r');
        expect(object(d, f3id)['container'], box);
        final again = (await open(
          d,
          box,
        )).entries.singleWhere((e) => hexOf(e.objectId) == hexOf(f3id));
        expect(
          (await openContainerEntry(crypto, await open(d, box), again)).data,
          patternBytes(1000, 4),
        );
        expect(d.engine.readOnly, isFalse);
      }

      // SYNC-7.3-d: marked and live again; the next repack leaves only the
      // late file and does not come round again.
      expect([for (final c in r.candidates(now())) hexOf(c)], [hexOf(box)]);
      expect(await r.repack(box), RepackResult.queued);
      await a.settle();
      r.settle();
      await b.settle();
      expect(a.hash, b.hash);
      expect(object(a, box)['state'], 2);
      final last = object(a, f3id)['container']! as Uint8List;
      expect((await open(a, last)).entries, hasLength(1));
      expect(r.candidates(now()), isEmpty, reason: 'not again and again');
    });

    test('a marked container that is live again is a candidate without a '
        'collected row and below the threshold, for its owner in the '
        'window and for anyone before «Сжать историю» (SYNC-7.3-d, '
        'SYNC-7.3-f, SYNC-7.4-d); its bytes leave with it', () async {
      final box = await pack(a, 20);
      await b.settle();
      final late = fileObject(a, 'f19.bin');
      final lateId = late['object_id']! as Uint8List;
      for (final d in [a, b]) {
        d.engine.sql.exec('DELETE FROM objects WHERE object_id = ?', [lateId]);
      }
      // Every registered file moves (as after a collection elsewhere).
      final to = net.id();
      final live = a.engine.sql.select(
        'SELECT object_id, container_off, container_len FROM objects '
        'WHERE container = ?',
        [box],
      );
      await a.run([
        containerAdd(
          net,
          to,
          size: object(a, box)['size']! as int,
          msg: net.postDocument(),
        ),
        containerRepack(box, to, [
          for (final f in live)
            (
              f['object_id']! as Uint8List,
              f['container_off']! as int,
              f['container_len']! as int,
            ),
        ]),
      ]);
      await b.pull();
      expect(repacker(a).candidates(now()), isEmpty, reason: 'state 2');
      await b.run([
        op('object.add', {
          'object_id': lateId,
          'type': 1,
          'fk': late['fk'],
          'size': late['size'],
          'mime': late['mime'],
          'padded': late['padded'] == 1,
          'parts': const <Object?>[],
          'in': {
            'o': box,
            'off': late['container_off'],
            'len': late['container_len'],
          },
        }),
      ]);
      await a.settle();
      expect(object(a, box)['state'], 0);
      expect(
        a.engine.sql.exists(
          'SELECT 1 FROM objects WHERE container = ? AND state = 3',
          [box],
        ),
        isFalse,
      );
      expect(
        [for (final c in repacker(a).candidates(now())) hexOf(c)],
        [hexOf(box)],
      );
      expect(repacker(b).candidates(now()), isEmpty, reason: 'not the owner');
      final rb = repacker(b);
      expect(
        [
          for (final c in rb.candidates(now(), beforeCompaction: true))
            hexOf(c),
        ],
        [hexOf(box)],
      );
      expect(await rb.run(now(), beforeCompaction: true), 1);
      await b.settle();
      await a.settle();
      expect(a.hash, b.hash);
      final fresh = object(a, lateId)['container']! as Uint8List;
      expect(fresh, isNot(box));
      expect((await open(a, fresh)).entries, hasLength(1));
      expect(object(a, box)['state'], 2);
      expect(rb.candidates(now(), beforeCompaction: true), isEmpty);
    });

    test('an entry whose object is registered in another container is '
        'dropped (SYNC-7.3-d item 2, INVARIANTS.md rule 20)', () async {
      final other = await packOther();
      final box = await packed();
      // f3 was moved to the other container by an applied repack.
      final f3 = fileObject(a, 'f3.bin')['object_id']! as Uint8List;
      for (final d in [a, b]) {
        d.engine.sql.exec(
          'UPDATE objects SET container = ?, container_off = 0 '
          'WHERE object_id = ?',
          [other, f3],
        );
      }
      final r = repacker(a);
      expect(await r.repack(box), RepackResult.queued);
      await a.settle();
      r.settle();
      await b.settle();
      expect(a.hash, b.hash);
      final fresh = liveContainers(b)
          .where((c) => hexOf(c) != hexOf(other))
          .single;
      final plain = await open(b, fresh);
      expect(plain.entries, hasLength(1), reason: 'f2 only');
      expect(plain.entries.any((e) => hexOf(e.objectId) == hexOf(f3)), isFalse);
      expect(object(b, f3)['container'], other);
    });

    for (final (state, history) in [(3, false), (3, true), (4, false)]) {
      test('a file registered in another container that has no bytes any '
          'more (state $state) but is named by a live node'
          '${history ? "'s history" : ''} is carried as it is, from a marked '
          'container that has nothing to drop too; a purged one is dropped '
          '(SYNC-7.3-d item 2, INVARIANTS.md rules 14, 17)', () async {
        final other = await packOther();
        final box = await pack(a, 4);
        await b.settle();
        final f3 = fileObject(a, 'f3.bin')['object_id']! as Uint8List;
        final was = await entryOf(a, box, 'f3.bin');
        for (final d in [a, b]) {
          final sql = d.engine.sql;
          sql.exec(
            'UPDATE objects SET container = ?, container_off = 0, state = ? '
            'WHERE object_id = ?',
            [other, state, f3],
          );
          sql.exec('UPDATE objects SET repacked = 1 WHERE object_id = ?', [
            box,
          ]);
          if (history) {
            sql.exec(
              'UPDATE nodes SET object_id = (SELECT object_id FROM nodes '
              "WHERE name = 'f2.bin') WHERE object_id = ?",
              [f3],
            );
          }
        }
        expect(
          a.engine.sql.exists('SELECT 1 FROM versions WHERE object_id = ?', [
            f3,
          ]),
          isTrue,
        );
        Future<ContainerPlaintext> again(Uint8List from) async {
          final r = repacker(a);
          expect(await r.repack(from), RepackResult.queued);
          await a.settle();
          r.settle();
          await b.settle();
          expect(a.hash, b.hash);
          expect(object(a, from)['state'], 2);
          expect([
            for (final c in r.candidates(now())) hexOf(c),
          ], isNot(contains(hexOf(from))));
          return open(b, fileObject(b, 'f0.bin')['container']! as Uint8List);
        }

        final old = await open(a, box);
        final plain = await again(box);
        expect(plain.entries, hasLength(4));
        final e3 = plain.entries.singleWhere(
          (e) => hexOf(e.objectId) == hexOf(f3),
        );
        expect(plain.nestedBytes(e3), old.nestedBytes(was));
        expect(object(b, f3)['container'], other, reason: 'not in entries');

        // Deleted for good: nothing names the file, its copy is dropped.
        for (final d in [a, b]) {
          d.engine.sql.exec(
            'UPDATE nodes SET purged = 1 WHERE node_id IN '
            '(SELECT node_id FROM versions WHERE object_id = ?)',
            [f3],
          );
        }
        final last = await again(
          fileObject(a, 'f0.bin')['container']! as Uint8List,
        );
        expect(
          last.entries.map((e) => hexOf(e.objectId)),
          isNot(contains(hexOf(f3))),
        );
      });
    }

    test('the index contradicts the directory: not repacked, a line in the '
        'log without names, paths or ids; the attempt is spent '
        '(SYNC-7.3-d item 3, SYNC-7.3-g)', () async {
      final box = await packed();
      final f3 = fileObject(a, 'f3.bin')['object_id'];
      a.engine.sql.exec(
        'UPDATE objects SET container_off = container_off + 1 '
        'WHERE object_id = ?',
        [f3],
      );
      final store = MemoryDiagStore();
      final log = newLog(store);
      final r = repacker(a, log: log)..beginWindow();
      final docs = net.documents.length;
      expect(await r.repack(box), RepackResult.skipped);
      expect(net.documents.length, docs);
      expect(a.engine.pendingOps(), isEmpty);
      final line = log.entries().single;
      expect(line.event, 'repack.refused');
      expect(line.fields, {'reason': 'offLen'});
      expect(line.toString(), isNot(contains('f3')));
      expect(line.toString(), isNot(contains('Docs')));
      for (var i = 0; i < 2; i++) {
        expect(await r.repack(box), RepackResult.skipped);
      }
      expect(r.hasJobs, isFalse);
      // Three attempts are spent: a fourth does not even look.
      final lines = log.entries().length;
      expect(await r.repack(box), RepackResult.skipped);
      expect(log.entries(), hasLength(lines));
    });

    // Adversary of PR #128, finding 6: before, the attempt ended silently
    // when the new container was assembled.
    test('a nested object of a wrong shape (another object_id than its '
        'entry): not repacked, a line in the log with the reason only, '
        'whether the entry moves or is carried over '
        '(SYNC-7.3-d item 6, CRYPTO-5.7-d)', () async {
      for (final registered in [true, false]) {
        if (!registered) {
          a.dispose();
          b.dispose();
          await world();
        }
        final box = await packed();
        final f3 = fileObject(a, 'f3.bin')['object_id']! as Uint8List;
        // One byte of the object_id inside the nested header of f3.
        final forged = await forge(
          a,
          box,
          (e) => same(e),
          spoil: (plain, bytes) {
            final e = plain.entries.singleWhere(
              (e) => hexOf(e.objectId) == hexOf(f3),
            );
            var at = -1;
            for (var i = e.off; at < 0 && i + f3.length <= e.off + e.len; i++) {
              if (hexOf(Uint8List.sublistView(bytes, i, i + f3.length)) ==
                  hexOf(f3)) {
                at = i;
              }
            }
            expect(at, isNonNegative, reason: 'object_id in the header');
            bytes[at] ^= 1;
          },
        );
        final plain = await open(a, forged);
        final e3 = plain.entries.singleWhere(
          (e) => hexOf(e.objectId) == hexOf(f3),
        );
        expect(nestedShapeOk(plain, e3), isFalse);
        expect(plain.entries.where((e) => nestedShapeOk(plain, e)), isNotEmpty);
        if (!registered) {
          // Item 5: the entry has no row, it would be carried over.
          final sql = a.engine.sql;
          sql.exec('PRAGMA foreign_keys = OFF');
          sql.exec('DELETE FROM objects WHERE object_id = ?', [f3]);
        }
        final log = newLog(MemoryDiagStore());
        final r = repacker(a, log: log)..beginWindow();
        final docs = net.documents.length;
        expect(await r.repack(forged), RepackResult.skipped);
        expect(net.documents.length, docs);
        expect(a.engine.pendingOps(), isEmpty);
        expect(r.hasJobs, isFalse);
        final line = log.entries().single;
        expect(line.event, 'repack.refused');
        expect(line.fields, {'reason': 'shape'}, reason: '$registered');
        expect(line.toString(), isNot(contains('f3')));
      }
    });

    test(
      'a live row of the index with this container that the directory '
      'does not list, or another size, mime or cid: not repacked, a line '
      'in the log each time (SYNC-7.3-d item 3, «Поля оглавления»)',
      () async {
        final other = await packOther();
        final box = await packed();
        final log = newLog(MemoryDiagStore());
        final r = repacker(a, log: log);
        final f2 = fileObject(a, 'f2.bin')['object_id']! as Uint8List;
        void update(String set, List<Object?> args) => a.engine.sql.exec(
          'UPDATE objects SET $set WHERE object_id = ?',
          args,
        );

        // A file of the other container claims this one: unlisted.
        final extra = fileObject(a, 'g0.bin')['object_id'];
        update('container = ?', [box, extra]);
        expect(await r.repack(box), RepackResult.skipped);
        update('container = ?', [other, extra]);

        final was = object(a, f2);
        for (final (set, args) in <(String, List<Object?>)>[
          ('size = size + 1', []),
          ("mime = 'text/plain'", []),
          ('cid = ?', [Uint8List(32)]),
        ]) {
          update(set, [...args, f2]);
          r.beginWindow();
          expect(await r.repack(box), RepackResult.skipped, reason: set);
          update('size = ?, mime = ?, cid = ?', [
            was['size'],
            was['mime'],
            was['cid'],
            f2,
          ]);
        }
        expect(
          [for (final e in log.entries()) e.fields['reason']],
          ['unlisted', 'fields', 'fields', 'fields'],
        );
        r.beginWindow();
        expect(
          await r.repack(box),
          RepackResult.queued,
          reason: 'all in order',
        );
      },
    );

    test('a row for an object of the directory that is not in a container: '
        'not repacked, a line in the log (SYNC-7.3-d item 4)', () async {
      final box = await packed();
      final f3 = fileObject(a, 'f3.bin')['object_id'];
      a.engine.sql.exec(
        'UPDATE objects SET container = NULL, container_off = NULL, '
        'container_len = NULL WHERE object_id = ?',
        [f3],
      );
      final log = newLog(MemoryDiagStore());
      final docs = net.documents.length;
      expect(await repacker(a, log: log).repack(box), RepackResult.skipped);
      expect(net.documents.length, docs);
      expect(log.entries().single.fields, {'reason': 'notInContainer'});
    });

    test('c missing in the directory while the index has a cid, and a cid '
        'missing in the index while the directory has c: the file moves '
        'all the same (SYNC-7.3-d «Поля оглавления»)', () async {
      final box = await packed();
      final f2 = fileObject(a, 'f2.bin')['object_id'];
      final f3 = fileObject(a, 'f3.bin')['object_id'];
      expect(fileObject(a, 'f2.bin')['cid'], isNotNull);
      // f2: the directory has no `c`. f3: the index has no `cid`.
      final forged = await forge(
        a,
        box,
        (e) => same(e, noCid: hexOf(e.objectId) == hexOf(f2! as Uint8List)),
      );
      a.engine.sql.exec('UPDATE objects SET cid = NULL WHERE object_id = ?', [
        f3,
      ]);
      final r = repacker(a);
      expect(await r.repack(forged), RepackResult.queued);
      await a.settle();
      r.settle();
      final fresh = liveContainers(a).single;
      expect(fresh, isNot(forged));
      final plain = await open(a, fresh);
      expect(plain.entries, hasLength(2));
      expect(
        plain.entries
            .singleWhere((e) => hexOf(e.objectId) == hexOf(f2! as Uint8List))
            .cid,
        isNull,
        reason: 'moved as it was: without c',
      );
      expect(object(a, f2! as Uint8List)['container'], fresh);
      expect(object(a, f3! as Uint8List)['container'], fresh);
    });

    test('a file that does not open with its k (key_commit) moves all the '
        'same, without a record of the check; the others are verified '
        '(SYNC-7.3-d «Открытие вложенных объектов», SYNC-7.3-c)', () async {
      final box = await packed();
      final f2 = fileObject(a, 'f2.bin')['object_id']! as Uint8List;
      final f3 = fileObject(a, 'f3.bin')['object_id']! as Uint8List;
      final forged = await forge(
        a,
        box,
        (e) =>
            same(e, fk: hexOf(e.objectId) == hexOf(f3) ? net.bytes(32) : null),
      );
      final old = await open(a, forged);
      final r = repacker(a);
      expect(await r.repack(forged), RepackResult.queued);
      await a.settle();
      r.settle();
      final fresh = liveContainers(a).single;
      expect(object(a, f3)['container'], fresh, reason: 'moved, not dropped');
      expect(object(a, f2)['container'], fresh);
      expect(
        [
          for (final v in a.engine.sql.select(
            'SELECT object_id FROM verified_objects WHERE container = ?',
            [fresh],
          ))
            hexOf(v['object_id']! as Uint8List),
        ],
        [hexOf(f2)],
      );
      final plain = await open(a, fresh);
      final e3 = plain.entries.singleWhere(
        (e) => hexOf(e.objectId) == hexOf(f3),
      );
      final was3 = old.entries.singleWhere(
        (e) => hexOf(e.objectId) == hexOf(f3),
      );
      expect(
        plain.nestedBytes(e3),
        old.nestedBytes(was3),
        reason: 'same bytes',
      );
    });
    test('a file whose k opens it but is not the FK of the index moves all '
        'the same, without a record of the check: a reader opens it with '
        'objects.fk (SYNC-7.3-d «Открытие вложенных объектов», SYNC-7.3-c, '
        'INVARIANTS rule 17)', () async {
      final box = await packed();
      final f2 = fileObject(a, 'f2.bin')['object_id']! as Uint8List;
      final f3 = fileObject(a, 'f3.bin')['object_id']! as Uint8List;
      // The index of this device names another key for f3; the directory
      // and the bytes are untouched and open with their own k.
      a.engine.sql.exec('UPDATE objects SET fk = ? WHERE object_id = ?', [
        net.bytes(32),
        f3,
      ]);
      final r = repacker(a);
      expect(await r.repack(box), RepackResult.queued);
      await a.settle();
      r.settle();
      final fresh = liveContainers(a).single;
      expect(fresh, isNot(box));
      expect(object(a, f3)['container'], fresh, reason: 'moved, not dropped');
      expect(
        [
          for (final v in a.engine.sql.select(
            'SELECT object_id FROM verified_objects WHERE container = ?',
            [fresh],
          ))
            hexOf(v['object_id']! as Uint8List),
        ],
        [hexOf(f2)],
      );
    });
  });

  group('races (SYNC-7.3-d, apply)', () {
    test('a file collected after the repack was built: the operation is '
        'empty, its container goes to GC, the sender repacks again by the '
        'new state (SYNC-7.3-g)', () async {
      final box = await pack(a, 5);
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      await b.settle();
      final r = repacker(a)..beginWindow();
      expect(await r.repack(box), RepackResult.queued);
      await kill(b, 'f2.bin'); // reaches the channel first
      await a.settle();
      await b.settle();
      expect(a.hash, b.hash);
      expect(liveContainers(a), [box], reason: 'empty repack');
      expect(fileObject(a, 'f3.bin')['container'], box);
      final empty = a.engine.sql.one(
        'SELECT object_id, state FROM objects WHERE type = 7 '
        'AND object_id != ?',
        [box],
      )!;
      expect(empty['state'], 2);
      expect(
        a.engine.sql.select('SELECT 1 FROM verified_objects'),
        isEmpty,
        reason: 'nothing moved, nothing verified',
      );

      expect(await r.run(now()), 1);
      await a.settle();
      await b.settle();
      expect(a.hash, b.hash);
      final fresh = liveContainers(b).single;
      expect(fresh, isNot(box));
      expect((await open(b, fresh)).entries, hasLength(2));
      expect(fileObject(b, 'f3.bin')['container'], fresh);
      expect(fileObject(b, 'f4.bin')['container'], fresh);
    });

    test('two devices repack the same container at once: the first '
        'applies, the second is empty, both converge', () async {
      final box = await pack(a, 4);
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      await b.settle();
      final ra = repacker(a), rb = repacker(b);
      expect(await ra.repack(box), RepackResult.queued);
      expect(await rb.repack(box), RepackResult.queued);
      await b.settle();
      await a.settle();
      await b.settle();
      expect(a.hash, b.hash);
      ra.settle();
      rb.settle();
      expect(ra.hasJobs || rb.hasJobs, isFalse);
      final live = liveContainers(a).single;
      expect(live, isNot(box));
      expect(fileObject(a, 'f2.bin')['container'], live);
      // Only the winner recorded the check of its files.
      expect(
        b.engine.sql.select('SELECT 1 FROM verified_objects'),
        hasLength(2),
      );
      expect(a.engine.sql.select('SELECT 1 FROM verified_objects'), isEmpty);
      expect(a.engine.readOnly || b.engine.readOnly, isFalse);
    });

    test('a file added to the old container while it is repacked stays '
        'readable: the repack is empty', () async {
      final box = await pack(a, 3);
      await kill(a, 'f0.bin');
      await b.settle();
      final r = repacker(a);
      expect(await r.repack(box), RepackResult.queued);
      // B restores a version: f1 gets a second holder — and a new file
      // `in` the old container is registered (as an orphan adoption does).
      final f0 = b.engine.sql.one(
        'SELECT * FROM objects WHERE container = ? AND state = 3',
        [box],
      )!;
      final again = net.id();
      await b.run([
        op('object.add', {
          'object_id': again,
          'type': 1,
          'fk': net.bytes(32),
          'size': f0['size'],
          'mime': 'application/octet-stream',
          'padded': false,
          'parts': const <Object?>[],
          'in': {
            'o': box,
            'off': f0['container_off'],
            'len': f0['container_len'],
          },
        }),
        fileNode(net.id(), null, 'late.bin', again),
      ]);
      await a.settle();
      await b.settle();
      expect(a.hash, b.hash);
      expect(liveContainers(a), [box]);
      expect(object(a, again)['container'], box);
      expect(a.engine.readOnly, isFalse);
    });

    test(
      'a repack group queued again after it was applied is not sent '
      'without its object.add (SYNC-4.2-u would stop every reader)',
      () async {
        final box = await pack(a, 3);
        await kill(a, 'f0.bin');
        final r = repacker(a);
        expect(await r.repack(box), RepackResult.queued);
        final group = a.engine.pendingOps();
        await a.settle();
        final fresh = liveContainers(a).single;
        final count = net.messages.length;
        a.engine.enqueueRegistration(
          containerId: fresh,
          msgDate: now(),
          records: [group],
          nowMs: clockMs,
        );
        await a.settle();
        await b.settle();
        expect(net.messages.length, count);
        expect(a.engine.pendingOps(), isEmpty);
        expect(a.engine.readOnly || b.engine.readOnly, isFalse);
        expect(a.hash, b.hash);
      },
    );

    test('the record was sent but its confirmation is lost (restart before '
        'it): the job is not given up, the channel is read, the new '
        'container is registered, its document stays and the group is not '
        'sent again (SYNC-7.3-d «Свой новый контейнер без записи», '
        'SYNC-4.3-e, SYNC-4.5-h)', () async {
      final box = await pack(a, 3);
      await kill(a, 'f0.bin');
      final r = repacker(a);
      expect(await r.repack(box), RepackResult.queued);
      final sentMsg = net.documents.keys.reduce((x, y) => x > y ? x : y);
      await a.pull(); // the document of the new container
      expect(a.push(lostAfterPost: true), isTrue);
      expect(a.engine.pendingOps(), hasLength(2), reason: 'still unconfirmed');

      // The restarted app settles before it has read the channel again.
      final restarted = repacker(a)..beginWindow();
      restarted.settle();
      expect(restarted.hasJobs, isTrue);
      expect(a.engine.pendingPartDeletions(), isEmpty);
      await restarted.run(now());
      expect(a.engine.pendingPartDeletions(), isEmpty);

      await a.pull();
      restarted.settle();
      expect(restarted.hasJobs, isFalse);
      final fresh = liveContainers(a).single;
      expect(fresh, isNot(box));
      expect(partOf(a, fresh), sentMsg);
      expect(a.engine.pendingPartDeletions(), isEmpty);
      final records = net.messages.length;
      await a.settle();
      await b.settle();
      expect(net.messages.length, records, reason: 'the group is not resent');
      expect(net.documents.containsKey(sentMsg), isTrue);
      expect(a.hash, b.hash);
      expect(
        a.engine.sql.select(
          'SELECT 1 FROM verified_objects WHERE container = ?',
          [fresh],
        ),
        hasLength(2),
      );
    });

    // Review A of PR #128, finding 7 (plan/REVIEW_CHECKLIST.md, mandatory
    // scenario «база из старой копии»). The host reads the channel before
    // both entries of the repacker (`sync()` at the top of `runMaintenance`
    // and before «Сжать историю»); here the same order by hand.
    test('the database is restored from a copy taken right after the upload '
        'of the new container (repack.sent: a job, nothing pending), while '
        'the record is already in the channel: the channel is read, then '
        'the maintenance — the new container is not given up, its document '
        'stays (SYNC-7.3-d «Свой новый контейнер без записи», '
        'SYNC-5.5-o)', () async {
      final box = await pack(a, 3);
      await kill(a, 'f0.bin');
      Database? copy;
      var copyLast = 0;
      setCrashHook((point) {
        if (point == 'repack.sent') {
          copy = sqlite3.copyIntoMemory(a.db);
          copyLast = a.lastId;
        }
      });
      addTearDown(() => setCrashHook(null));
      expect(await repacker(a).repack(box), RepackResult.queued);
      setCrashHook(null);
      final sentMsg = net.documents.keys.reduce((x, y) => x > y ? x : y);
      await a.settle();
      await b.settle();
      final fresh = liveContainers(b).single;
      expect(fresh, isNot(box));
      expect(partOf(b, fresh), sentMsg);
      final records = net.messages.length;

      // The device comes back from the copy, same device id.
      final old = SimDevice(
        net,
        'A',
        id: a.deviceId,
        database: copy,
        nowMs: () => clockMs,
      )..lastId = copyLast;
      addTearDown(old.dispose);
      var read = false;
      final r = ContainerRepacker(
        engine: old.engine,
        channel: net,
        nowMs: () => clockMs,
        readToEnd: () => read,
      )..beginWindow();
      expect(r.hasJobs, isTrue);
      expect(old.engine.pendingOps(), isEmpty);
      expect(
        old.engine.sql.select('SELECT 1 FROM objects WHERE object_id = ?', [
          fresh,
        ]),
        isEmpty,
        reason: 'the copy does not know the new container',
      );

      // Verification of PR #128, N1: while the last read of the channel
      // did not reach its end (here: nothing is read yet) the own record
      // may lie ahead: nothing is given up, repacked or deleted.
      expect(await r.run(now()), 0);
      r.settle();
      expect(r.hasJobs, isTrue);
      expect(old.engine.pendingPartDeletions(), isEmpty);
      await m(old).runDeletions();
      expect(net.documents.containsKey(sentMsg), isTrue);

      await old.settle(); // sync()
      read = true;
      await r.run(now()); // runMaintenance: the repacker, then deletions
      await m(old).runDeletions();
      await old.settle();
      await b.settle();
      expect(r.hasJobs, isFalse);
      expect(old.engine.pendingPartDeletions(), isEmpty);
      expect(net.documents.containsKey(sentMsg), isTrue);
      expect(liveContainers(old).single, fresh);
      expect(partOf(old, fresh), sentMsg);
      expect(net.messages.length, records, reason: 'nothing is sent again');
      expect(old.hash, b.hash);
    });

    test('reconnected as a new device, a repack group that was not sent is '
        'sent again whole and applied (SYNC-7.5-a)', () async {
      final box = await pack(a, 4);
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      final r = repacker(a);
      expect(await r.repack(box), RepackResult.queued);
      expect(a.engine.pendingOps().map((o) => o.type), [
        'object.add',
        'container.repack',
      ]);
      final a2 = SimDevice(net, 'A2', database: a.db, nowMs: () => clockMs)
        ..lastId = a.lastId;
      addTearDown(() {
        a2.engine.dispose();
      });
      expect(a2.engine.prepareReconnect(register(a2)), 2);
      expect(a2.engine.pendingOps().map((o) => o.type), [
        'device.register',
        'object.add',
        'container.repack',
      ]);
      final records = net.messages.length;
      await a2.settle();
      expect(net.messages.length, records + 2, reason: 'register + one group');
      await b.settle();
      expect(a2.hash, b.hash);
      final fresh = liveContainers(b).single;
      expect(fresh, isNot(box));
      expect((await open(b, fresh)).entries, hasLength(2));
      expect(object(b, box)['state'], 2);
      expect(fileObject(b, 'f2.bin')['container'], fresh);
    });

    test('a repack group older than 12 hours when it is sealed is dropped: '
        'the new container goes to own deletions, the old one is not '
        'touched (SYNC-4.5-h, SYNC-7.3-d «Одна запись»)', () async {
      final box = await pack(a, 3);
      await kill(a, 'f0.bin');
      final r = repacker(a);
      expect(await r.repack(box), RepackResult.queued);
      final sentMsg = net.documents.keys.reduce((x, y) => x > y ? x : y);
      advance(12 * 3600 + 60);
      await a.settle();
      expect(a.engine.pendingOps(), isEmpty, reason: 'the group was dropped');
      expect(r.hasJobs, isTrue);
      r.settle();
      expect(r.hasJobs, isFalse);
      expect(a.engine.pendingPartDeletions(), [sentMsg]);
      expect(liveContainers(a), [box]);
      expect(fileObject(a, 'f1.bin')['container'], box);
      await m(a).runDeletions();
      await a.settle();
      expect(strayDocuments(a), isEmpty);
    });

    /// B starts a rotation to version [to] and its `keys.rotate` lands.
    Future<void> rotateOnB([int to = 2]) async {
      await b.pull();
      net.masters[to] = net.bytes(32);
      b.enqueue([
        op('keys.rotate', {'new_version': to, 'keys_hash': net.bytes(32)}),
      ]);
      expect(b.push(), isTrue);
      await b.pull();
      expect(b.engine.keyVersion, to, reason: 'rotation won');
      b.enterPassword();
    }

    /// A learns the state of B from a snapshot, not from the journal.
    void loadFromB() {
      final snap = openSnapshotFile(
        sqlite: sqlite3,
        crypto: a.engine.crypto,
        gz: b.engine.buildSnapshot(sqlite3, appVersion: 'test'),
      );
      addTearDown(snap.close);
      a.engine.loadSnapshot(snap);
      a.lastId = snap.info.appliedUpto;
      a.enterPassword();
    }

    Map<String, (String, Object?)> keysOf(SimDevice d, List<String> names) => {
      for (final n in names)
        n: (
          hexOf(fileObject(d, n)['fk']! as Uint8List),
          fileObject(d, n)['created_at'],
        ),
    };

    test('a key rotation lands between the upload of the new container and '
        'its record: the record is sent again under the new key and '
        'applied, the files keep FK and created_at (CRYPTO-4.5-g, '
        'SYNC-4.1-e)', () async {
      final box = await pack(a, 4);
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      await b.settle();
      const live = ['f2.bin', 'f3.bin'];
      final before = keysOf(a, live);
      final r = repacker(a);
      expect(await r.repack(box), RepackResult.queued);
      await rotateOnB();

      await a.settle();
      // The record waits for the new key (SYNC-4.1-e).
      expect(a.engine.needsPassword, isTrue);
      expect(a.engine.pendingOps(), hasLength(2));
      a.enterPassword();
      await a.settle();
      r.settle();
      await b.settle();
      expect(a.engine.pendingOps(), isEmpty);
      expect(r.hasJobs, isFalse);
      expect(a.engine.readOnly || b.engine.readOnly, isFalse);
      expect(a.hash, b.hash);

      final fresh = liveContainers(b).single;
      expect(fresh, isNot(box));
      expect(object(b, box)['state'], 2);
      expect(strayDocuments(a), isEmpty, reason: 'nothing abandoned');
      for (final d in [a, b]) {
        expect(keysOf(d, live), before);
        for (final n in live) {
          expect(fileObject(d, n)['container'], fresh);
        }
      }
      // Registered after the rotation, uploaded before it: old by upload.
      expect(b.engine.isOldContainer(fresh), isTrue);
      expect(a.engine.isOldContainer(fresh), isTrue);
      // The check of the new container counts (SYNC-7.3-c).
      expect(
        a.engine.sql.select(
          'SELECT 1 FROM verified_objects WHERE container = ?',
          [fresh],
        ),
        hasLength(live.length),
      );
    });

    test('a container that is old for the rotation is not repacked, in the '
        'window or before «Сжать историю»; a device without key_rotations '
        '(joined from a later snapshot) knows it by the caption '
        '(CRYPTO-4.5-g, SYNC-7.3-d, SYNC-7.4-d)', () async {
      final box = await pack(a, 4);
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      await b.settle();
      final r = repacker(a);
      expect(r.candidates(now()), [box]);
      expect(r.leftToRotation, isFalse);
      await rotateOnB();
      await a.settle();
      a.enterPassword();
      await a.settle();
      expect(a.engine.keyVersion, 2);

      final documents = net.documents.length;
      expect(r.candidates(now()), isEmpty);
      expect(r.candidates(now(), beforeCompaction: true), isEmpty);
      expect(r.leftToRotation, isTrue);
      expect(await r.run(now()), 0);
      expect(await r.repack(box), RepackResult.skipped);

      a.engine.sql.exec('DELETE FROM key_rotations');
      expect(r.candidates(now()), [box]);
      expect(await r.repack(box), RepackResult.skipped);
      expect(net.documents.length, documents, reason: 'nothing uploaded');
      expect(r.hasJobs, isFalse);
      expect(a.engine.pendingOps(), isEmpty);
    });

    test('a marked live container without a collected row that is old for '
        'the rotation is left to it and the compaction is told so '
        '(SYNC-7.4-d, SYNC-7.3-d)', () async {
      final box = await pack(a, 4);
      await b.settle();
      for (final d in [a, b]) {
        d.engine.sql.exec(
          'UPDATE objects SET repacked = 1 WHERE object_id = ?',
          [box],
        );
      }
      final r = repacker(a);
      expect(r.candidates(now()), [box]);
      expect(r.leftToRotation, isFalse);
      await rotateOnB();
      await a.settle();
      a.enterPassword();
      await a.settle();
      expect(object(a, box)['state'], 0);
      expect(r.candidates(now(), beforeCompaction: true), isEmpty);
      expect(r.leftToRotation, isTrue);
    });

    test('the only rotation came inside a snapshot: an own late container '
        'moves in the window, also after a second snapshot (CRYPTO-4.5-g, '
        'SYNC-4.3-g, item 2; part 2ж)', () async {
      final early = await pack(a, 3);
      await b.settle();
      advance(10);
      await rotateOnB();
      final snap = openSnapshotFile(
        sqlite: sqlite3,
        crypto: a.engine.crypto,
        gz: b.engine.buildSnapshot(sqlite3, appVersion: 'test'),
      );
      addTearDown(snap.close);
      advance(10);
      final t = transfers(a);
      final batch = t.newBatch();
      for (var i = 0; i < 3; i++) {
        files['late$i'] = MemorySource(patternBytes(900, 50 + i));
        t.enqueueUpload(assetKey: 'late$i', name: 'late$i.bin', batch: batch);
      }
      await t.runAll();
      a.engine.loadSnapshot(snap);
      a.lastId = snap.info.appliedUpto;
      a.enterPassword();
      await a.settle();
      await b.settle();
      loadFromB();
      await a.settle();
      final re = Reencryptor(
        engine: a.engine,
        channel: net,
        containers: repacker(a),
      );
      expect(a.engine.rotationBound(), isNull);
      final old = re.containerCandidates().single;
      expect(old, isNot(early));
      expect(a.engine.isOldContainer(old), isTrue);
      expect(a.engine.isOldContainer(early), isFalse);
      expect(re.partsToReseal(), isEmpty, reason: 'never of a container');
      expect(await re.runHidden(), 3);
      await a.settle();
      await b.settle();
      expect(a.stopped ?? b.stopped, isNull);
      expect(a.hash, b.hash);
      expect(await re.runHidden(), 0);
      for (var i = 0; i < 3; i++) {
        final o = fileObject(b, 'late$i.bin');
        expect(o['state'], 0);
        expect(o['container'], isNot(old));
      }
    });

    test('the last rotation came inside a snapshot: what is old by the '
        'earlier one stays old, and the own container uploaded between the '
        'two moves in the window (CRYPTO-4.5-g, SYNC-7.4-d, SYNC-4.3-g, '
        'item 2; review of PR #152, finding 4)', () async {
      final (_, single) = await a.uploadFile('x', patternBytes(1000, 9));
      final early = await pack(a, 4);
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      await rotateOnB();
      await a.settle();
      a.enterPassword();
      await a.settle();
      advance(10);
      final between = await pack(a, 3, size: 900);
      await b.settle();
      advance(10);
      await rotateOnB(3);
      loadFromB();
      await a.settle();
      expect(a.engine.lastRotation(), isNull);
      a.engine.sql.exec(
        'INSERT INTO integrity_marks(object_id, missing_parts, noticed_at) '
        'VALUES (?, ?, 0)',
        [
          single.objectId,
          cborEncode([0]),
        ],
      );

      final r = repacker(a);
      expect(a.engine.isOldContainer(early), isTrue);
      expect(r.candidates(now(), beforeCompaction: true), isEmpty);
      expect(r.leftToRotation, isTrue);
      final re = Reencryptor(engine: a.engine, channel: net, containers: r);
      expect(re.skipped(), [single.objectId]);
      expect(
        {for (final c in re.containerCandidates()) hexOf(c)},
        {hexOf(early), hexOf(between)},
      );
      expect(await re.runHidden(), 3);
      await a.settle();
      await b.settle();
      expect(a.hash, b.hash);
      bool holdsLive(Uint8List box) => b.engine.sql.exists(
        'SELECT 1 FROM objects WHERE container = ? AND state = 0',
        [box],
      );
      expect(holdsLive(between), isFalse);
      expect(holdsLive(early), isTrue, reason: 'left to the rotation');
    });

    for (final bySnapshot in [false, true]) {
      test('a rotation applied${bySnapshot ? ' inside a snapshot' : ''} while '
          'the new container of a repack is checked: the container is given up '
          '(CRYPTO-4.5-g, SYNC-7.3-d)', () async {
        final box = await pack(a, 4);
        await kill(a, 'f0.bin');
        await kill(a, 'f1.bin');
        await b.settle();
        net.onForget = () async {
          await rotateOnB();
          if (bySnapshot) loadFromB();
          await a.pull();
          a.enterPassword();
          await a.pull();
        };
        final r = repacker(a);
        expect(await r.repack(box), RepackResult.skipped);
        expect(a.engine.keyVersion, 2);
        expect(a.engine.lastRotation() == null, bySnapshot);
        expect(a.engine.pendingOps(), isEmpty);
        expect(r.hasJobs, isFalse);
        await m(a).runDeletions();
        expect(strayDocuments(a), isEmpty);
        expect(liveContainers(a), [box]);
      });
    }

    test('a repack queued under the old key, then a snapshot with the '
        'rotation: its position is not known, the group is dropped '
        '(CRYPTO-4.5-g)', () async {
      final box = await pack(a, 4);
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      await b.settle();
      await rotateOnB();
      final r = repacker(a);
      expect(await r.repack(box), RepackResult.queued);
      loadFromB();
      await a.settle();
      r.settle();
      await b.settle();
      expect(a.engine.pendingOps(), isEmpty);
      expect(r.hasJobs, isFalse);
      expect(a.hash, b.hash);
      for (final d in [a, b]) {
        expect(liveContainers(d), [box]);
        expect(fileObject(d, 'f2.bin')['container'], box);
      }
    });

    test(
      'a repack whose new container went out under the old key after a '
      'keys.rotate not read yet: its group is dropped when sealed and the '
      'container is given up (CRYPTO-4.5-g, adversary of PR #136, M1)',
      () async {
        final box = await pack(a, 4);
        await kill(a, 'f0.bin');
        await kill(a, 'f1.bin');
        await b.settle();
        await rotateOnB();
        final r = repacker(a);
        expect(await r.repack(box), RepackResult.queued);
        await a.settle();
        a.enterPassword();
        await a.settle();
        expect(a.engine.pendingOps(), isEmpty);
        expect(r.hasJobs, isTrue);
        r.settle();
        expect(r.hasJobs, isFalse);
        await m(a).runDeletions();
        await b.settle();
        expect(a.hash, b.hash);
        expect(strayDocuments(a), isEmpty);
        expect(liveContainers(b), [box]);
      },
    );
  });

  test('crash bench of the repack: killed at any point, the restart ends '
      'with one live container holding every live file, no stray document '
      'and no operation left (SYNC-7.3-d, SYNC-7.3-e)', () async {
    final points = await checkCrashPoints<SimDevice>(
      operations: ['repack'],
      sources: [
        for (final f in Directory('lib').listSync(recursive: true))
          if (f is File && f.path.endsWith('.dart')) f.readAsStringSync(),
      ],
      setUp: () async {
        a.dispose();
        b.dispose();
        await world();
        await pack(a, 4);
        await kill(a, 'f0.bin');
        await kill(a, 'f1.bin');
      },
      run: (_) async {
        await repacker(a).run(now());
        await a.settle();
      },
      // In memory: a killed process leaves its database as it is.
      capture: () => a,
      check: (d, point) async {
        final r = repacker(d); // the restarted app, a new window
        for (var i = 0; i < 2; i++) {
          await r.run(now());
          await d.settle();
        }
        r.settle();
        await m(d).runDeletions();
        await d.settle();
        expect(r.hasJobs, isFalse, reason: '$point');
        expect(d.engine.pendingOps(), isEmpty, reason: '$point');
        expect(d.engine.readOnly, isFalse, reason: '$point');
        final live = liveContainers(d).single;
        expect((await open(d, live)).entries, hasLength(2), reason: '$point');
        for (final n in ['f2.bin', 'f3.bin']) {
          final f = fileObject(d, n);
          expect(f['state'], 0, reason: '$point $n');
          expect(f['container'], live, reason: '$point $n');
          expect(
            d.engine.sql.one(
              'SELECT container FROM verified_objects WHERE object_id = ?',
              [f['object_id']],
            )?['container'],
            live,
            reason: '$point $n',
          );
        }
        expect(strayDocuments(d), isEmpty, reason: '$point');
        expect(d.engine.pendingPartDeletions(), isEmpty, reason: '$point');
      },
    );
    expect(points, ['repack.sending', 'repack.sent', 'repack.verified']);
  });

  group('«Освободить место» of a file in a container (SYNC-7.3-c)', () {
    test('the whole container is read from the server and the file opens '
        'with its cid; the check counts only for the container it was '
        'made in', () async {
      final box = await pack(a, 4);
      await b.settle();
      final f2 = fileObject(b, 'f2.bin')['object_id']! as Uint8List;
      final mt = m(b);
      expect(mt.canFreeSpace(f2), isFalse);
      expect(await mt.verifyForFreeSpace(f2), isTrue);
      expect(net.forgotten, [partOf(b, box)]);
      expect(mt.canFreeSpace(f2), isFalse, reason: 'no snapshot yet');
      await b.snapshots.publish();
      await b.settle();
      expect(await b.snapshots.confirmLatest(), isNotNull);
      expect(mt.canFreeSpace(f2), isTrue);

      // A repacks: the check of B was made in the old container.
      await a.settle();
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      expect(await repacker(a).run(now()), 1);
      await a.settle();
      await b.settle();
      expect(mt.canFreeSpace(f2), isFalse, reason: 'another container');
      expect(await mt.verifyForFreeSpace(f2), isTrue);
      await b.snapshots.publish();
      await b.settle();
      expect(await b.snapshots.confirmLatest(), isNotNull);
      expect(mt.canFreeSpace(f2), isTrue);

      // A mark on the container blocks it (SYNC-10-a).
      final fresh = liveContainers(b).single;
      b.engine.sql.exec(
        'INSERT INTO integrity_marks(object_id, missing_parts, noticed_at) '
        'VALUES (?, ?, 0)',
        [
          fresh,
          cborEncode([0]),
        ],
      );
      expect(mt.canFreeSpace(f2), isFalse);
    });

    test('a damaged container, a file with another cid or a lost '
        'container fail the check', () async {
      final box = await pack(a, 3);
      final f1 = fileObject(a, 'f1.bin')['object_id']! as Uint8List;
      final mt = m(a);
      final msg = partOf(a, box);
      net.onDownload = (id, bytes) =>
          Uint8List.fromList(bytes)..[bytes.length - 20] ^= 1;
      expect(await mt.verifyForFreeSpace(f1), isFalse, reason: 'part_hash');
      net.onDownload = null;
      a.engine.sql.exec('UPDATE objects SET cid = ? WHERE object_id = ?', [
        net.bytes(32),
        f1,
      ]);
      expect(await mt.verifyForFreeSpace(f1), isFalse, reason: 'cid');
      final f2 = fileObject(a, 'f2.bin')['object_id']! as Uint8List;
      expect(await mt.verifyForFreeSpace(f2), isTrue);
      net.deleteExternally(msg);
      expect(await mt.verifyForFreeSpace(f2), isFalse, reason: 'gone');
      expect(
        a.engine.sql.select('SELECT 1 FROM verified_objects'),
        hasLength(1),
      );
    });
  });

  group('review of PR #128, pass 1', () {
    test('the old container does not download for another reason than '
        '«gone» (network, flood): a spent attempt, and the run goes on to '
        'the next container (SYNC-7.3-g)', () async {
      final box = await pack(a, 4);
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      final oldMsg = partOf(a, box);
      var tries = 0;
      net.onDownload = (id, bytes) {
        if (id == oldMsg) {
          tries++;
          throw const ChannelError(500, 'no network');
        }
        return bytes;
      };
      final r = repacker(a);
      expect(await r.repack(box), RepackResult.failed);
      expect(await r.run(now()), 0, reason: 'does not throw');
      expect(await r.run(now()), 0);
      expect(await r.run(now()), 0, reason: 'out of attempts');
      expect(tries, maxRepackAttempts);
      net.onDownload = null;
      expect(r.hasJobs, isFalse);
    });

    test('two attempts for one container at once on the same repacker (the '
        'maintenance window and «Сжать историю»): one upload, one record '
        '(SYNC-7.3-g)', () async {
      final box = await pack(a, 4);
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      final docs = net.documents.length;
      final r = repacker(a);
      final results = await Future.wait([r.repack(box), r.repack(box)]);
      expect(
        results,
        unorderedEquals([RepackResult.queued, RepackResult.skipped]),
      );
      expect(net.documents.length, docs + 1);
      // The guard is not left behind.
      await a.settle();
      r.settle();
      expect(await r.repack(box), RepackResult.skipped, reason: 'state 2');
    });

    test('a row of the new container that is not the registration this '
        'device made (another creator, another message or part_hash) gives '
        'no record of the check (SYNC-7.3-c)', () async {
      for (final spoil in [
        'UPDATE objects SET created_by = x\'00\' WHERE type = 7 AND state = 0',
        'UPDATE objects SET part_hashes = (SELECT part_hashes FROM objects '
            'WHERE type = 7 AND state = 2) WHERE type = 7 AND state = 0',
        'UPDATE objects SET part_msg_ids = (SELECT part_msg_ids FROM objects '
            'WHERE type = 7 AND state = 2) WHERE type = 7 AND state = 0',
      ]) {
        a.dispose();
        b.dispose();
        await world();
        await pack(a, 4);
        await kill(a, 'f0.bin');
        await kill(a, 'f1.bin');
        final r = repacker(a);
        expect(await r.run(now()), 1);
        await a.settle();
        a.engine.sql.exec(spoil);
        r.settle();
        expect(r.hasJobs, isFalse);
        expect(
          a.engine.sql.select('SELECT 1 FROM verified_objects'),
          isEmpty,
          reason: spoil,
        );
      }
    });

    test('a file registered in the new container at another offset than the '
        'directory that was read back gets no record; the others do '
        '(SYNC-7.3-c)', () async {
      await pack(a, 4);
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      final r = repacker(a);
      expect(await r.run(now()), 1);
      await a.settle();
      final f2 = fileObject(a, 'f2.bin')['object_id']! as Uint8List;
      final f3 = fileObject(a, 'f3.bin')['object_id']! as Uint8List;
      a.engine.sql.exec(
        'UPDATE objects SET container_off = container_off + 1 '
        'WHERE object_id = ?',
        [f2],
      );
      r.settle();
      expect(
        [
          for (final v in a.engine.sql.select(
            'SELECT object_id FROM verified_objects',
          ))
            hexOf(v['object_id']! as Uint8List),
        ],
        [hexOf(f3)],
      );
    });
  });

  group('a move to another channel (SYNC-12.6-e)', () {
    test('a repack applied before the move leaves no job behind: the check '
        'of SYNC-7.3-e made in the old channel is not recorded for the new '
        'one (SYNC-7.3-c, INVARIANTS.md rule 17)', () async {
      await pack(a, 4);
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      final r = repacker(a);
      expect(await r.run(now()), 1);
      await a.settle();
      expect(r.hasJobs, isTrue, reason: 'applied, not settled yet');
      a.engine.sql.setLocal('compact_containers_left', 1);

      // What `relocate` and the channel switch do to the local state
      // (relocation.dart, channel_switch.dart).
      a.engine.forgetChannelPositions();
      resetUploadsForNewChannel(a.engine.sql);

      r.settle();
      expect(a.engine.sql.select('SELECT 1 FROM verified_objects'), isEmpty);
      expect(r.hasJobs, isFalse);
      final f2 = fileObject(a, 'f2.bin')['object_id']! as Uint8List;
      expect(m(a).canFreeSpace(f2), isFalse);
      expect(a.engine.sql.local('compact_containers_left'), isNull);
    });

    test('a repack not applied before the move: its job is gone and the '
        'next settle deletes nothing in the new channel', () async {
      await pack(a, 4);
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      final r = repacker(a);
      expect(await r.run(now()), 1);
      a.engine.forgetChannelPositions();
      resetUploadsForNewChannel(a.engine.sql);
      expect(r.hasJobs, isFalse);
      r.settle();
      expect(a.engine.sql.select('SELECT 1 FROM part_deletions'), isEmpty);
      expect(a.engine.sql.select('SELECT 1 FROM verified_objects'), isEmpty);
    });
  });

  group('before «Сжать историю» (SYNC-7.4-d)', () {
    CompactionService comp(SimDevice d) => CompactionService(
      engine: d.engine,
      snapshots: d.snapshots,
      repacker: repacker(d),
    );

    Future<bool> compact(CompactionService c, SimDevice d) async {
      for (var i = 0; i < 8; i++) {
        if (await c.start()) return true;
        await d.settle();
      }
      return false;
    }

    test('every live container with a collected file is repacked first, '
        'below the threshold and by a device that did not create it; S is '
        'built without such containers', () async {
      final box = await pack(a, 5);
      await kill(a, 'f0.bin');
      await b.settle();
      expect(repacker(b).candidates(now()), isEmpty);
      final c = comp(b);
      var sawPending = false;
      for (var i = 0; i < 8; i++) {
        if (await c.start()) break;
        sawPending |= c.repackPending;
        if (c.repackPending) {
          expect(
            b.engine.pendingOps().any((o) => o.type == 'history.compact'),
            isFalse,
          );
        }
        await b.settle();
      }
      expect(sawPending, isTrue);
      await b.settle();
      await a.settle();
      expect(a.hash, b.hash);
      expect(b.engine.sql.meta('history_compact_msg'), isNotNull);
      expect(c.containersLeft, isFalse);
      final live = liveContainers(b).single;
      expect(live, isNot(box));
      expect(repacker(b).candidates(now(), beforeCompaction: true), isEmpty);
      // The repack was applied before the position S stands at.
      final repackAt = b.engine.sql.one(
        'SELECT created_at FROM objects WHERE object_id = ?',
        [live],
      );
      expect(repackAt, isNotNull);
    });

    test('the own repack record is in the channel but not read back when '
        '«Сжать историю» starts (its confirmation was lost, the app '
        'restarted): the new container is not given up, its document stays, '
        'and once the channel is read the compaction goes on with it '
        '(SYNC-7.3-d «Свой новый контейнер без записи», SYNC-7.4-d, '
        'SYNC-4.3-e)', () async {
      final box = await pack(a, 3);
      await kill(a, 'f0.bin');
      expect(await repacker(a).repack(box), RepackResult.queued);
      final sentMsg = net.documents.keys.reduce((x, y) => x > y ? x : y);
      await a.pull(); // the document of the new container
      expect(a.push(lostAfterPost: true), isTrue);
      // The restarted app starts the compaction before the channel was read
      // again: nothing is given up and nothing is repacked a second time.
      final c = comp(a);
      expect(await c.start(), isFalse);
      repacker(a).settle();
      expect(repacker(a).hasJobs, isTrue);
      expect(a.engine.pendingPartDeletions(), isEmpty);
      expect(
        a.engine.pendingOps().where((o) => o.type == 'container.repack'),
        hasLength(1),
        reason: 'no second repack of the same container',
      );
      expect(
        a.engine.pendingOps().any((o) => o.type == 'history.compact'),
        isFalse,
      );

      expect(await compact(c, a), isTrue);
      await a.settle();
      await b.settle();
      expect(a.hash, b.hash);
      final fresh = liveContainers(a).single;
      expect(fresh, isNot(box));
      expect(partOf(a, fresh), sentMsg);
      expect(net.documents.containsKey(sentMsg), isTrue);
      expect(a.engine.pendingPartDeletions(), isEmpty);
      expect(a.engine.sql.meta('history_compact_msg'), isNotNull);
    });

    test('a repack of another device and the compaction at once: one '
        'repack applies, the compaction goes on', () async {
      final box = await pack(a, 4);
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      await b.settle();
      expect(await repacker(a).repack(box), RepackResult.queued);
      final c = comp(b);
      expect(await c.start(), isFalse);
      await b.settle();
      await a.settle(); // the repack of A arrives too: one of them is empty
      expect(await compact(c, b), isTrue);
      await b.settle();
      await a.settle();
      expect(a.hash, b.hash);
      expect(liveContainers(a), hasLength(1));
      expect(liveContainers(a).single, isNot(box));
      expect(b.engine.sql.meta('history_compact_msg'), isNotNull);
      expect(a.engine.readOnly || b.engine.readOnly, isFalse);
    });

    test('a compaction interrupted after some rounds leaves no count '
        'behind: the next one, after a restart or in the same process, '
        'repacks from the first round (SYNC-7.3-g, SYNC-7.4-d)', () async {
      final box = await pack(a, 4);
      await kill(a, 'f0.bin');
      net.documents[partOf(a, box)]![300] ^= 1; // never opens
      final oldMsg = partOf(a, box);
      var tries = 0;
      var dieAt = 2;
      net.onDownload = (id, bytes) {
        if (id == oldMsg && ++tries == dieAt) {
          throw StateError('the app is closed');
        }
        return bytes;
      };
      // Interrupted in the second round.
      final c = comp(a);
      Object? error;
      try {
        for (var i = 0; i < 8 && !await c.start(); i++) {
          await a.settle();
        }
      } on StateError catch (e) {
        error = e;
      }
      expect(error, isNotNull);
      expect(a.engine.sql.local('compact_repack_rounds'), isNull);

      // The same process, a new «Сжать историю» (the host begins a window).
      tries = 0;
      dieAt = 3;
      c.beginWindow();
      try {
        for (var i = 0; i < 8 && !await c.start(); i++) {
          await a.settle();
        }
        fail('not interrupted');
      } on StateError {
        expect(tries, 3, reason: 'two rounds were not carried over');
      }

      // After a restart: all three rounds again.
      tries = 0;
      dieAt = -1;
      final again = comp(a);
      expect(await compact(again, a), isTrue);
      expect(tries, maxRepackAttempts);
      expect(again.containersLeft, isTrue);
    });

    test('a container left to an unfinished rotation does not stop the '
        'compaction and takes no rounds: it goes on and says so '
        '(SYNC-7.4-d, CRYPTO-4.5-g)', () async {
      final box = await pack(a, 4);
      await kill(a, 'f0.bin');
      net.masters[2] = net.bytes(32);
      a.enqueue([
        op('keys.rotate', {'new_version': 2, 'keys_hash': net.bytes(32)}),
      ]);
      await a.settle();
      a.enterPassword();
      await a.settle();
      final oldMsg = partOf(a, box);
      var tries = 0;
      net.onDownload = (id, bytes) {
        if (id == oldMsg) tries++;
        return bytes;
      };
      final c = comp(a);
      expect(await compact(c, a), isTrue);
      await a.settle();
      expect(tries, 0);
      expect(a.engine.sql.meta('history_compact_msg'), isNotNull);
      expect(c.containersLeft, isTrue);
      expect(liveContainers(a), [box]);
    });

    test('containers that cannot be repacked in three rounds do not stop '
        'the compaction: it goes on and says so', () async {
      final box = await pack(a, 4);
      await kill(a, 'f0.bin');
      net.documents[partOf(a, box)]![300] ^= 1; // never opens
      final oldMsg = partOf(a, box);
      var tries = 0;
      net.onDownload = (id, bytes) {
        if (id == oldMsg) tries++;
        return bytes;
      };
      final c = comp(a);
      expect(await compact(c, a), isTrue);
      expect(tries, maxRepackAttempts, reason: 'SYNC-7.3-g: one window');
      await a.settle();
      expect(a.engine.sql.meta('history_compact_msg'), isNotNull);
      expect(c.containersLeft, isTrue);
      expect(liveContainers(a), [box]);
      expect(a.engine.sql.local('compact_repack_rounds'), isNull);
    });
  });

  group('the new container of an empty repack (SYNC-7.3-d)', () {
    /// A container of six files; `f5.bin` has no row anywhere (its writer
    /// is gone), `f0.bin` and `f1.bin` are collected.
    Future<(Uint8List, Uint8List)> partial() async {
      final box = await pack(a, 6);
      await b.settle();
      final id = fileObject(a, 'f5.bin')['object_id']! as Uint8List;
      for (final d in [a, b]) {
        for (final t in ['nodes', 'versions', 'objects']) {
          d.engine.sql.exec('DELETE FROM $t WHERE object_id = ?', [id]);
        }
      }
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      await b.settle();
      expect(a.hash, b.hash);
      return (box, id);
    }

    Future<void> recover() async {
      expect(
        await Recovery(engine: b.engine, channel: net).fromCaptions(),
        greaterThan(0),
      );
      for (var i = 0; i < 2; i++) {
        await b.settle();
        await a.settle();
      }
      expect(a.hash, b.hash);
    }

    Future<void> compactAndExpectClean(Uint8List carried) async {
      final c = CompactionService(
        engine: a.engine,
        snapshots: a.snapshots,
        repacker: repacker(a),
      )..beginWindow();
      var done = false;
      for (var i = 0; i < 12 && !done; i++) {
        done = await c.start();
        await a.settle();
      }
      await b.settle();
      expect(done, isTrue);
      expect(c.containersLeft, isFalse);
      expect(a.hash, b.hash);
      final seen = <String>{};
      for (final box in liveContainers(a)) {
        for (final e in (await open(a, box)).entries) {
          seen.add(hexOf(e.objectId));
          expect(object(a, e.objectId)['state'], isNot(3));
        }
      }
      expect(seen, contains(hexOf(carried)), reason: 'no live file is lost');
      expect(object(a, carried)['state'], 0);
    }

    test('another device registered it first: a file deleted for good is in '
        'no live container after «Сжать историю» (SYNC-7.4-d)', () async {
      final (box, carried) = await partial();
      expect(await repacker(a).repack(box), RepackResult.queued);
      await a.pull();
      a.push(lost: true); // sealed, arrives days later
      advance(3 * day);
      await recover();
      final fresh = object(a, carried)['container']! as Uint8List;
      expect(fresh, isNot(box));
      expect(object(a, fresh)['repacked'], 1);
      await kill(a, 'f2.bin');
      await compactAndExpectClean(carried);
    });

    test('object.gc of a file came first: the same (SYNC-7.4-d)', () async {
      final (box, carried) = await partial();
      expect(await repacker(a).repack(box), RepackResult.queued);
      await kill(b, 'f2.bin');
      await a.settle();
      await b.settle();
      await recover();
      final fresh = object(a, carried)['container']! as Uint8List;
      expect(fresh, isNot(box));
      expect(object(a, fresh)['repacked'], 1);
      await compactAndExpectClean(carried);
    });

    /// The marked `new` of an empty repack of A; [byB]: B registered it
    /// first, else A owns both containers.
    Future<(Uint8List, Uint8List, Uint8List)> markedNew({
      required bool byB,
    }) async {
      final (box, carried) = await partial();
      expect(await repacker(a).repack(box), RepackResult.queued);
      if (byB) {
        await a.pull();
        a.push(lost: true); // sealed, arrives days later
        advance(3 * day);
      } else {
        await kill(b, 'f2.bin');
        await a.settle();
        await b.settle();
      }
      await recover();
      final fresh = object(a, carried)['container']! as Uint8List;
      expect(object(a, fresh)['repacked'], 1);
      expect(object(a, fresh)['created_by'], (byB ? b : a).deviceId);
      return (box, fresh, carried);
    }

    /// Live containers whose document is in the channel and holds [name].
    Future<int> copies(SimDevice d, String name) async {
      final id = hexOf(fileObject(d, name)['object_id']! as Uint8List);
      var n = 0;
      for (final box in liveContainers(d)) {
        if (!net.documents.containsKey(partOf(d, box))) continue;
        if ((await open(d, box)).entries.any((e) => hexOf(e.objectId) == id)) {
          n++;
        }
      }
      return n;
    }

    bool marked(SimDevice d, Uint8List id) => d.engine.sql.exists(
      'SELECT 1 FROM integrity_marks WHERE object_id = ?',
      [id],
    );

    for (final byB in [true, false]) {
      test('the container the other files lie in is gone and nobody noticed '
          '(${byB ? 'two owners' : 'one owner'}): their copies are carried, '
          'a deleted one is not (item 2, INVARIANTS.md rule 17)', () async {
        final (box, fresh, carried) = await markedNew(byB: byB);
        final d = byB ? b : a;
        if (byB) await kill(a, 'f2.bin');
        await b.settle();
        net.deleteExternally(partOf(d, box));
        expect(marked(d, box), isFalse);
        final log = newLog(MemoryDiagStore());
        final r = repacker(d, log: log)..beginWindow();
        if (byB) {
          expect(r.candidates(now()).map(hexOf), [hexOf(fresh)]);
          expect(await r.run(now()), 1);
        } else {
          // The order of the random ids that loses: `new` before `old`.
          expect(await r.repack(fresh), RepackResult.queued);
          expect(await r.run(now()), 0);
        }
        await d.settle();
        await a.settle();
        await b.settle();
        expect(a.hash, b.hash);
        expect(marked(d, box), isTrue);
        expect(log.entries().single.event, 'repack.missing');
        final last = object(d, carried)['container']! as Uint8List;
        expect(last, isNot(fresh));
        expect(
          {for (final e in (await open(d, last)).entries) hexOf(e.objectId)},
          {
            hexOf(carried),
            for (final n in ['f3.bin', 'f4.bin'])
              hexOf(fileObject(d, n)['object_id']! as Uint8List),
          },
        );
      });
    }

    test('the channel does not tell whether the other container is there: a '
        'failed attempt, nothing is dropped (item 2)', () async {
      final (_, fresh, _) = await markedNew(byB: false);
      final r = repacker(a)..settle(); // the job of the empty repack
      for (final error in const [
        NetworkError('offline'),
        ChannelNotFound('Chat not found'),
      ]) {
        net.onDownload = (id, bytes) {
          net.onDownload = null; // only the question after this download
          net.injectFailure(error, op: 'getMessages');
          return bytes;
        };
        final sent = net.calls['sendDocument'];
        expect(await r.repack(fresh), RepackResult.failed);
        expect(net.calls['sendDocument'], sent, reason: 'nothing is built');
        expect(r.hasJobs, isFalse);
        expect(object(a, fresh)['state'], 0);
        expect(await copies(a, 'f3.bin'), 2);
      }
      expect(a.engine.sql.exists('SELECT 1 FROM integrity_marks'), isFalse);
      expect(await r.repack(fresh), RepackResult.queued);
    });

    test('a stale mark of the other container is cleared and keeps no copy '
        '(SYNC-10-a)', () async {
      final (box, fresh, _) = await markedNew(byB: false);
      a.engine.sql.exec(
        'INSERT INTO integrity_marks(object_id, missing_parts, noticed_at) '
        'VALUES (?, ?, 0)',
        [box, object(a, box)['part_msg_ids']],
      );
      expect(await repacker(a).repack(fresh), RepackResult.queued);
      expect(marked(a, box), isFalse);
      await a.settle();
      expect(await copies(a, 'f3.bin'), 1);
    });

    test('marked with nothing to drop: repacked once, then no window '
        'downloads anything (SYNC-7.3-g)', () async {
      final box = await pack(a, 3);
      await a.run([
        // Empty: `box` is held and registered earlier.
        containerAdd(net, box, size: 1000),
        containerRepack(net.id(), box, [(net.id(), 104, 200)]),
      ]);
      expect(object(a, box)['repacked'], 1);
      var downloads = 0;
      net.onDownload = (id, bytes) {
        downloads++;
        return bytes;
      };
      final r = repacker(a);
      var queued = 0;
      for (var i = 0; i < 4; i++) {
        advance(day);
        r.beginWindow();
        queued += await r.run(now());
        await a.settle();
      }
      net.onDownload = null;
      expect(queued, 1);
      expect(downloads, 2, reason: 'the old one and the check of the new one');
      expect(object(a, liveContainers(a).single)['repacked'], 0);
      expect(r.candidates(now(), beforeCompaction: true), isEmpty);
    });
  });

  group('the message of the old container is gone (SYNC-7.3-d, SYNC-10-a)', () {
    for (final late in [false, true]) {
      test('${late ? 'between the caption and the download' : 'already'}: a '
          'mark, one line, no more tries in this window; the compaction does '
          'not wait (SYNC-7.4-d)', () async {
        final box = await pack(a, 4);
        await kill(a, 'f0.bin');
        await kill(a, 'f1.bin');
        final hash = a.hash;
        final msg = partOf(a, box);
        final saved = net.documents[msg]!;
        final message = net.byId(msg)!;
        if (late) {
          net.onDownload = (id, bytes) {
            if (id != msg) return bytes;
            net.deleteExternally(msg);
            throw const ChannelNotFound();
          };
        } else {
          net.deleteExternally(msg);
        }
        final log = newLog(MemoryDiagStore());
        final r = repacker(a, log: log);
        // Noticed by the first try, not by a later one.
        expect(await r.repack(box), RepackResult.skipped);
        expect(r.candidates(now()), isEmpty);
        for (var i = 0; i < 3; i++) {
          expect(await r.run(now()), 0);
        }
        expect(a.hash, hash, reason: 'a local mark');
        expect(
          a.engine.sql.exists(
            'SELECT 1 FROM integrity_marks WHERE object_id = ?',
            [box],
          ),
          isTrue,
        );
        final line = log.entries().single;
        expect((line.event, line.fields.isEmpty), ('repack.missing', true));
        final c = CompactionService(
          engine: a.engine,
          snapshots: a.snapshots,
          repacker: r,
        )..beginWindow();
        var done = false;
        for (var i = 0; i < 12 && !done; i++) {
          done = await c.start();
          expect(c.repackPending, isFalse);
          await a.settle();
        }
        expect(done, isTrue);
        expect(c.containersLeft, isFalse);
        // Back in a later window: repacked as usual.
        net.onDownload = null;
        net.documents[msg] = saved;
        net.messages
          ..add(message)
          ..sort((x, y) => x.id.compareTo(y.id));
        r.beginWindow();
        expect(await r.run(now()), 1);
        expect(
          a.engine.sql.exists('SELECT 1 FROM integrity_marks'),
          isFalse,
          reason: 'found: the mark is cleared',
        );
      });
    }

    for (final op in ['getMessages', 'download']) {
      test('"not found" thrown by $op while the message is there (the chat was '
          'not found) is no mark; the compaction tells that containers are '
          'left', () async {
        final box = await pack(a, 4);
        await kill(a, 'f0.bin');
        final log = newLog(MemoryDiagStore());
        final r = repacker(a, log: log);
        const error = ChannelNotFound('Chat not found');
        net.injectFailure(error, op: op);
        expect(
          await r.repack(box),
          op == 'download' ? RepackResult.failed : RepackResult.skipped,
        );
        expect(a.engine.sql.exists('SELECT 1 FROM integrity_marks'), isFalse);
        expect(log.entries(), isEmpty);
        expect(r.candidates(now(), beforeCompaction: true), hasLength(1));
        final c = CompactionService(
          engine: a.engine,
          snapshots: a.snapshots,
          repacker: r,
        )..beginWindow();
        await c.start(); // asks for a checkpoint first
        await a.settle();
        net.injectFailure(error, op: op, times: maxRepackAttempts);
        await c.start();
        expect(c.containersLeft, isTrue);
      });
    }
  });

  group('rotation by containers (CRYPTO-4.5-g)', () {
    Reencryptor reenc(SimDevice d, {bool containers = true}) => Reencryptor(
      engine: d.engine,
      channel: net,
      containers: containers ? repacker(d) : null,
    );

    Future<void> both() async {
      for (var i = 0; i < 3; i++) {
        await a.settle();
        await b.settle();
      }
    }

    /// [by] (B) starts a rotation to version [to], it wins, both enter the
    /// password. [quiet]: what the devices have queued stays queued.
    Future<void> rotateKey({
      SimDevice? by,
      int to = 2,
      bool quiet = false,
    }) async {
      final first = by ?? b, second = identical(first, a) ? b : a;
      if (!quiet) await both();
      await first.pull();
      advance(10);
      net.masters[to] = net.bytes(32);
      first.enqueue([
        op('keys.rotate', {'new_version': to, 'keys_hash': net.bytes(32)}),
      ]);
      expect(first.push(), isTrue);
      await first.pull();
      first.enterPassword();
      await second.pull();
      second.enterPassword();
      await second.pull();
      if (!quiet) await both();
      expect(a.engine.keyVersion, to);
      expect(b.engine.keyVersion, to);
      advance(10);
    }

    int rotationDate(SimDevice d) => d.engine.lastRotation()!.$2;

    Uint8List flip(Uint8List bytes) =>
        Uint8List.fromList(bytes)..[bytes.length ~/ 2] ^= 1;

    /// The file as a reader gets it: by the index, from its container.
    Future<Uint8List> content(SimDevice d, String name) async {
      final f = fileObject(d, name);
      final plain = await open(d, f['container']! as Uint8List);
      final e = plain.entries.firstWhere(
        (e) => hexOf(e.objectId) == hexOf(f['object_id']! as Uint8List),
      );
      expect(e.fk, f['fk']);
      expect(e.off, f['container_off']);
      return (await openContainerEntry(crypto, plain, e)).data;
    }

    test(
      'a container with one file that has an old FK moves as a unit: '
      'every live file gets a new FK and object_id in one new container, '
      'a collected file stays behind, upto_object is not written, and the '
      'rotation is not complete before that (CRYPTO-4.5-g, SYNC-4.5-c)',
      () async {
        final box = await pack(a, 4);
        await kill(a, 'f0.bin');
        await rotateKey();
        // The container and f3 as if uploaded and registered after the
        // rotation: f1 and f2 alone make it a unit.
        final oldMsg = partOf(b, box), newMsg = net.postDocument();
        net.documents[newMsg] = net.documents.remove(oldMsg)!;
        for (final d in [a, b]) {
          d.engine.sql.exec(
            'UPDATE objects SET part_msg_ids = ? WHERE object_id = ?',
            [
              cborEncode([newMsg]),
              box,
            ],
          );
          d.engine.sql.exec(
            'UPDATE objects SET created_at = ? WHERE object_id IN (?, ?)',
            [rotationDate(d) + 5, box, fileObject(d, 'f3.bin')['object_id']],
          );
        }
        const names = ['f1.bin', 'f2.bin', 'f3.bin'];
        final before = {for (final n in names) n: fileObject(b, n)};
        final r = reenc(b);
        expect(r.containerCandidates(), [box]);
        expect(r.candidates(), isEmpty, reason: 'never as stand-alone objects');
        expect(r.status().remaining, 2);
        // Without the rotation by containers nothing moves and nothing is
        // complete.
        expect(await reenc(b, containers: false).run(), 0);
        expect(r.status().reencrypted, isFalse);
        expect(r.status().complete, isFalse);

        expect(await r.run(), 3);
        expect(b.engine.pendingOps().map((o) => o.type), [
          'object.add',
          'object.reencrypt',
          'object.reencrypt',
          'object.reencrypt',
        ]);
        await both();
        expect(a.hash, b.hash);
        for (final d in [a, b]) {
          final live = fileObject(d, 'f1.bin')['container']! as Uint8List;
          expect(live, isNot(box));
          expect((await open(d, live)).entries, hasLength(3));
          for (final n in names) {
            final f = fileObject(d, n), old = before[n]!;
            expect(f['state'], 0, reason: n);
            expect(f['container'], live, reason: n);
            expect(f['object_id'], isNot(old['object_id']), reason: n);
            expect(f['fk'], isNot(old['fk']), reason: n);
            expect(f['cid'], old['cid'], reason: n);
            expect(f['size'], old['size'], reason: n);
            expect(
              object(d, old['object_id']! as Uint8List)['state'],
              2,
              reason: n,
            );
          }
        }
        expect(await content(a, 'f1.bin'), patternBytes(1000, 2));
        expect(await content(a, 'f3.bin'), patternBytes(1000, 4));
        expect(b.engine.sql.meta('reencrypt_progress'), isNull);
        expect(r.containerCandidates(), isEmpty);
        expect(r.status().remaining, 0);
        expect(r.status().reencrypted, isTrue);
        expect(await r.run(), 0);
        expect(repacker(b).hasJobs, isFalse);
        expect(strayDocuments(b), isEmpty);
      },
    );

    test('a file registered after the rotation in a container registered '
        'before it has an old FK too; a file the index and the directory '
        'disagree about stays, the others move, and the rotation does not '
        'complete while the set is not empty (CRYPTO-4.5-g)', () async {
      final box = await pack(a, 2);
      await rotateKey();
      final f1 = fileObject(b, 'f1.bin')['object_id']! as Uint8List;
      b.engine.sql.exec(
        'UPDATE objects SET created_at = ?, container_off = container_off + 1 '
        'WHERE object_id = ?',
        [rotationDate(b) + 5, f1],
      );
      final r = reenc(b);
      expect(r.status().remaining, 2, reason: 'the container is old');
      expect(await r.run(), 1);
      await b.settle();
      expect(fileObject(b, 'f0.bin')['container'], isNot(box));
      expect(fileObject(b, 'f1.bin')['object_id'], f1);
      expect(fileObject(b, 'f1.bin')['container'], box);
      expect(r.containerCandidates(), [box]);
      expect(r.status().remaining, 1);
      expect(r.status().complete, isFalse);
      // One try a run, and nothing is uploaded for nothing.
      final documents = net.documents.length;
      expect(await r.run(), 0);
      expect(net.documents.length, documents);
      expect(b.engine.pendingOps(), isEmpty);
    });

    test('the new container differs on the server, or the old one does not '
        'download: nothing is queued, the new one goes to own deletions and '
        'the container stays in the set (CRYPTO-4.5-g, SYNC-7.3-e)', () async {
      final box = await pack(a, 3);
      await rotateKey();
      final oldMsg = partOf(b, box);
      net.onDownload = (id, bytes) => id == oldMsg ? bytes : flip(bytes);
      final r = reenc(b);
      expect(await r.run(), 0);
      expect(b.engine.pendingOps(), isEmpty);
      expect(repacker(b).hasJobs, isFalse);
      expect(b.engine.pendingPartDeletions(), hasLength(1));
      net.onDownload = (id, bytes) => flip(bytes);
      expect(await r.run(), 0);
      expect(b.engine.pendingPartDeletions(), hasLength(1));
      expect(r.containerCandidates(), [box]);
      expect(r.status().reencrypted, isFalse);

      net.onDownload = null;
      await m(b).runDeletions();
      expect(await r.run(), 3);
      await both();
      expect(a.hash, b.hash);
      expect(fileObject(a, 'f0.bin')['container'], isNot(box));
      expect(strayDocuments(b), isEmpty);
    });

    test('object.gc of a file lands before the records of the rotation: its '
        'new object has no holder and goes to garbage collection, the other '
        'files move, the devices agree (CRYPTO-4.5-g, SYNC-4.5-c)', () async {
      await pack(a, 3);
      await rotateKey();
      expect(await reenc(b).run(), 3);
      await kill(a, 'f0.bin');
      await both();
      expect(b.stopped, isNull);
      expect(a.hash, b.hash);
      final live = fileObject(a, 'f1.bin')['container']! as Uint8List;
      expect(
        a.engine.sql
            .select(
              'SELECT state FROM objects WHERE container = ? ORDER BY state',
              [live],
            )
            .map((r) => r['state']),
        [0, 0, 2],
      );
      expect(await content(a, 'f2.bin'), patternBytes(1000, 3));
      expect(reenc(b).containerCandidates(), isEmpty);
    });

    test('a repack by another device lands before the records of the '
        'rotation: the files move from where the repack put them '
        '(CRYPTO-4.5-g, SYNC-7.3-d)', () async {
      final box = await pack(a, 4);
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      await both();
      // A repacks before it knows of the rotation; the record waits.
      expect(await repacker(a).repack(box), RepackResult.queued);
      await rotateKey(quiet: true);
      expect(await reenc(b).run(), 2);
      final mine = b.engine.pendingOps().first.id('object_id');
      // A rotation of this container is not settled: no repack of it here.
      expect(await repacker(b).repack(box), RepackResult.skipped);
      await both();
      expect(b.stopped, isNull);
      expect(a.hash, b.hash);
      expect(liveContainers(a).map(hexOf), contains(hexOf(mine)));
      for (final n in ['f2.bin', 'f3.bin']) {
        expect(fileObject(a, n)['state'], 0, reason: n);
        expect(fileObject(a, n)['container'], mine, reason: n);
      }
      expect(await content(a, 'f3.bin'), patternBytes(1000, 4));
      repacker(b).settle();
      expect(repacker(b).hasJobs, isFalse);
      expect(reenc(b).containerCandidates(), isEmpty);
    });

    test('a file and a container uploaded before the rotation and registered '
        'after it are old on every device and get new FKs (CRYPTO-4.5-c '
        'item 4, CRYPTO-4.5-g; adversary of PR #136, M1)', () async {
      await both();
      final t = transfers(a);
      final batch = t.newBatch();
      for (var i = 0; i < 2; i++) {
        files['f$i'] = MemorySource(patternBytes(1000, 1 + i));
        t.enqueueUpload(assetKey: 'f$i', name: 'f$i.bin', batch: batch);
      }
      await t.runAll();
      final (_, solo) = await a.uploadFile('solo.bin', patternBytes(700, 9));
      await rotateKey(quiet: true);
      await both();
      final box = liveContainers(b).single;
      for (final d in [a, b]) {
        expect(
          object(d, box)['created_at'],
          greaterThan(rotationDate(d)),
          reason: 'the date alone does not tell',
        );
        expect(
          object(d, solo.objectId)['created_at'],
          greaterThan(rotationDate(d)),
        );
        expect(reenc(d).candidates(), [solo.objectId]);
        expect(reenc(d).containerCandidates(), [box]);
        expect(reenc(d).status().remaining, 3);
      }
      final before = {
        for (final n in ['f0.bin', 'f1.bin', 'solo.bin'])
          n: fileObject(b, n)['fk'],
      };
      expect(await reenc(b).run(), 3);
      await both();
      expect(a.hash, b.hash);
      for (final d in [a, b]) {
        expect(reenc(d).status().remaining, 0);
        expect(reenc(d).status().oldAwaitingGc, 3);
        for (final MapEntry(:key, :value) in before.entries) {
          expect(fileObject(d, key)['fk'], isNot(value), reason: key);
        }
        expect(await content(d, 'f1.bin'), patternBytes(1000, 2));
      }
    });

    test(
      'a second keys.rotate wins between the upload of the new container '
      'and the records of the rotation: they apply, the new container is '
      'old for the second rotation and moves on the next run '
      '(CRYPTO-4.5-g; review of PR #136, finding 7; adversary, M1)',
      () async {
        final box = await pack(a, 3);
        await rotateKey();
        expect(await reenc(b).run(), 3);
        final second = b.engine.pendingOps().first.id('object_id');
        await rotateKey(by: a, to: 3, quiet: true);
        expect(b.engine.pendingOps(), hasLength(4));
        await both();
        expect(a.stopped ?? b.stopped, isNull);
        expect(a.hash, b.hash);
        for (final d in [a, b]) {
          expect(fileObject(d, 'f1.bin')['container'], second);
          expect(
            object(d, second)['created_at'],
            greaterThan(rotationDate(d)),
            reason: 'the date alone does not tell',
          );
          expect(reenc(d).containerCandidates(), [second]);
          expect(reenc(d).status().remaining, 3);
          expect(reenc(d).status().complete, isFalse);
        }
        final fk = fileObject(b, 'f1.bin')['fk'];
        expect(await reenc(b).run(), 3, reason: 'its own job is settled');
        await both();
        expect(a.hash, b.hash);
        for (final d in [a, b]) {
          final live = fileObject(d, 'f1.bin');
          expect(live['container'], isNot(box));
          expect(live['container'], isNot(second));
          expect(live['fk'], isNot(fk));
          expect(await content(d, 'f1.bin'), patternBytes(1000, 2));
          expect(reenc(d).containerCandidates(), isEmpty);
          expect(reenc(d).status().remaining, 0);
        }
        expect(strayDocuments(b), isEmpty);
      },
    );

    test('two devices rotate one container at once: the first records win, '
        'the objects of the second have no holders and its container goes '
        'to garbage collection (CRYPTO-4.5-g, SYNC-4.5-c)', () async {
      final box = await pack(a, 3);
      await rotateKey();
      expect(await reenc(b).run(), 3);
      expect(await reenc(a).run(), 3);
      await both();
      expect(a.stopped, isNull);
      expect(a.hash, b.hash);
      final live = fileObject(a, 'f1.bin')['container']! as Uint8List;
      expect(live, isNot(box));
      for (var i = 0; i < 3; i++) {
        expect(fileObject(a, 'f$i.bin')['container'], live);
        expect(await content(b, 'f$i.bin'), patternBytes(1000, 1 + i));
      }
      expect(
        a.engine.sql.one(
          'SELECT count(*) AS n FROM objects WHERE type = 1 AND state = 2',
        )!['n'],
        6,
        reason: 'the old files and the objects of the second rotation',
      );
      expect(reenc(a).containerCandidates(), isEmpty);
      expect(reenc(b).status().remaining, 0);
    });

    test(
      'a group queued again after it was applied is not sent; groups '
      'past the 12-hour limit are dropped, the new container is given up '
      'and the container is rotated again (CRYPTO-4.5-g, SYNC-4.5-h)',
      () async {
        final box = await pack(a, 2);
        final box2 = await pack(a, 2, size: 500, path: (i) => 'other');
        await rotateKey();
        final r = reenc(b);
        expect(r.containerCandidates(), unorderedEquals([box, box2]));
        expect(await repacker(b).rotate(box), 2);
        final ops = b.engine.pendingOps();
        await both();
        b.engine.enqueueRegistration(
          containerId: ops.first.id('object_id'),
          msgDate: now(),
          records: [ops],
          nowMs: clockMs,
          sentLocal: now(),
        );
        expect(b.push(), isFalse);
        expect(b.engine.pendingOps(), isEmpty);

        expect(await repacker(b).rotate(box2), 2);
        advance(13 * 3600);
        await b.pull();
        expect(b.push(), isFalse);
        expect(b.engine.pendingOps(), isEmpty);
        expect(r.containerCandidates(), [box2]);
        expect(await r.run(), 2, reason: 'settled, then rotated again');
        expect(b.engine.pendingPartDeletions(), hasLength(1));
        await m(b).runDeletions();
        await both();
        expect(a.hash, b.hash);
        expect(r.containerCandidates(), isEmpty);
        expect(strayDocuments(b), isEmpty);
      },
    );

    test(
      'the rotation is not complete while an old container or a file '
      'that is old by its container waits for collection: a moved file '
      'registered after the rotation and the container without holders '
      'are counted (CRYPTO-4.5-g «Завершение», CRYPTO-4.5-c item 6)',
      () async {
        final box = await pack(a, 3);
        await kill(a, 'f0.bin');
        await rotateKey();
        final olds = [
          for (final n in ['f1.bin', 'f2.bin'])
            fileObject(b, n)['object_id']! as Uint8List,
        ];
        // f2 as if registered after the rotation (a late second record).
        for (final d in [a, b]) {
          d.engine.sql.exec(
            'UPDATE objects SET created_at = ? WHERE object_id = ?',
            [rotationDate(d) + 5, olds[1]],
          );
        }
        final r = reenc(b);
        expect(await r.run(), 2);
        await both();
        expect(r.status().remaining, 0);
        expect(r.status().oldAwaitingGc, 2, reason: 'f1 and, by its box, f2');
        expect(r.status().total, 3, reason: 'f0 (collected), f1, f2');
        for (final id in olds) {
          await a.run([
            op('object.gc', {'object_id': id}),
          ]);
        }
        await both();
        expect(object(b, box)['state'], 2);
        expect(r.status().oldAwaitingGc, 1, reason: 'the old container');
        expect(r.status().complete, isFalse);
        await a.run([
          op('object.gc', {'object_id': box}),
        ]);
        await both();
        expect(object(b, box)['state'], 3);
        expect(r.status().oldAwaitingGc, 0);
        expect(a.hash, b.hash);
      },
    );

    CompactionService comp(SimDevice d) => CompactionService(
      engine: d.engine,
      snapshots: d.snapshots,
      repacker: repacker(d),
    );

    Future<bool> compact(CompactionService c, SimDevice d) async {
      for (var i = 0; i < 8; i++) {
        if (await c.start()) return true;
        await d.settle();
      }
      return false;
    }

    List<int> groupSizes(SimDevice d) => [
      for (final r in d.engine.sql.select(
        'SELECT count(*) AS n FROM pending_ops WHERE grp IS NOT NULL '
        'GROUP BY grp ORDER BY grp',
      ))
        r['n']! as int,
    ];

    test('«Сжать историю» on the device whose rotation records are queued: '
        'S is not built before they are applied, the container is not '
        'repacked under the rotation, then the compaction goes on '
        '(CRYPTO-4.5-g, SYNC-7.4-d)', () async {
      await pack(a, 4);
      await kill(a, 'f0.bin');
      await rotateKey();
      // A checkpoint to compare S with (SYNC-7.4-a) is there already.
      b.enqueue([b.engine.makeCheckpoint()]);
      await both();
      expect(await reenc(b).run(), 3);
      final mine = b.engine.pendingOps().first.id('object_id');
      final documents = net.documents.length;
      final c = comp(b);
      expect(await c.start(), isFalse);
      expect(c.repackPending, isTrue);
      expect(net.documents.length, documents, reason: 'no repack, no S');
      expect(b.engine.pendingOps().map((o) => o.type), [
        'object.add',
        'object.reencrypt',
        'object.reencrypt',
        'object.reencrypt',
      ]);
      expect(await compact(c, b), isTrue);
      await both();
      expect(b.stopped, isNull);
      expect(a.engine.readOnly || b.engine.readOnly, isFalse);
      expect(a.hash, b.hash);
      expect(b.engine.sql.meta('history_compact_msg'), isNotNull);
      for (var i = 1; i < 4; i++) {
        final f = fileObject(a, 'f$i.bin');
        expect(f['state'], 0, reason: 'f$i');
        expect(f['container'], mine, reason: 'f$i');
        expect(await content(a, 'f$i.bin'), patternBytes(1000, 1 + i));
      }
      expect(repacker(b).hasJobs, isFalse);
      expect(reenc(b).containerCandidates(), isEmpty);
      expect(reenc(a).status().remaining, 0);
    });

    test('a container too large for one record moves in several groups; '
        'another device compacts the history between them and the '
        'confirmation of the first is lost: every file moves once, the '
        'devices agree (CRYPTO-4.5-g «Записи», SYNC-4.5-b, SYNC-4.5-h, '
        'SYNC-7.4-d)', () async {
      const n = maxOpsPerRecord + 100;
      final box = await pack(a, n, size: 16);
      await rotateKey();
      expect(await repacker(b).rotate(box), n);
      // The first record begins with the container and is full.
      expect(groupSizes(b), [maxOpsPerRecord, 101]);
      final mine = b.engine.pendingOps().first.id('object_id');
      await b.pull();
      expect(b.push(lostAfterPost: true), isTrue);
      // Another device reads the first record and compacts the history
      // before the second one exists.
      await a.settle();
      expect(object(a, mine)['state'], 0);
      expect(reenc(a).status().remaining, 101);
      expect(await compact(comp(a), a), isTrue);
      await both();
      expect(a.stopped ?? b.stopped, isNull);
      expect(a.engine.readOnly || b.engine.readOnly, isFalse);
      expect(a.hash, b.hash);
      expect(b.engine.pendingOps(), isEmpty);
      expect(
        a.engine.sql.one(
          'SELECT count(*) AS n FROM objects WHERE container = ? AND '
          'type = 1 AND state = 0',
          [mine],
        )!['n'],
        n,
      );
      expect(
        a.engine.sql.one(
          'SELECT count(*) AS n FROM objects WHERE type = 1 AND state = 2',
        )!['n'],
        n,
        reason: 'the old files, and no object of a record sent twice',
      );
      expect(object(a, box)['state'], 0, reason: 'held until they are gone');
      expect(await content(a, 'f0.bin'), patternBytes(16, 1));
      expect(await content(b, 'f${n - 1}.bin'), patternBytes(16, n));
      repacker(b).settle();
      expect(repacker(b).hasJobs, isFalse);
      expect(reenc(b).containerCandidates(), isEmpty);
      expect(b.engine.pendingPartDeletions(), isEmpty);
    });

    test('the first group is applied and the rest is dropped by the 12-hour '
        'limit: the new container lives, the files left stay in the old '
        'one, which is rotated again (CRYPTO-4.5-g «Свой новый контейнер '
        'без записи», SYNC-4.5-h)', () async {
      const n = maxOpsPerRecord + 100;
      final box = await pack(a, n, size: 16);
      await rotateKey();
      final r = reenc(b);
      expect(await r.run(), n);
      final mine = b.engine.pendingOps().first.id('object_id');
      await b.pull();
      expect(b.push(), isTrue);
      await b.pull();
      advance(13 * 3600);
      expect(b.push(), isFalse);
      expect(b.engine.pendingOps(), isEmpty);
      repacker(b).settle();
      expect(repacker(b).hasJobs, isFalse);
      expect(b.engine.pendingPartDeletions(), isEmpty, reason: 'not given up');
      expect(object(b, mine)['state'], 0);
      expect(r.containerCandidates(), [box]);
      expect(r.status().remaining, 101);
      expect(fileObject(b, 'f${n - 1}.bin')['container'], box);

      fresh(b);
      expect(await r.run(), 101);
      await both();
      expect(a.stopped ?? b.stopped, isNull);
      expect(a.hash, b.hash);
      expect(r.containerCandidates(), isEmpty);
      final second = fileObject(a, 'f${n - 1}.bin')['container']! as Uint8List;
      expect(second, isNot(box));
      expect(second, isNot(mine));
      expect(fileObject(a, 'f0.bin')['container'], mine);
      expect(await content(a, 'f${n - 1}.bin'), patternBytes(16, n));
      expect(await content(a, 'f0.bin'), patternBytes(16, 1));
      // The entries of the first new container that were never registered
      // are bytes without a row, not second copies in the index.
      expect((await open(a, mine)).entries, hasLength(n));
      expect(
        a.engine.sql.one(
          'SELECT count(*) AS n FROM objects WHERE container = ?',
          [mine],
        )!['n'],
        maxOpsPerRecord - 1,
      );
      expect(b.engine.pendingPartDeletions(), isEmpty);
    });

    /// A registers a container of 1100 files in two records (999 files
    /// with the container, 101 in the second group) and sends the first;
    /// then the key changes and B, alone, enters the password.
    /// [before]: what happens on B before the key changes.
    Future<Uint8List> halfRegistered({Future<void> Function()? before}) async {
      const n = 1100;
      final t = transfers(a);
      final batch = t.newBatch();
      for (var i = 0; i < n; i++) {
        files['f$i'] = MemorySource(patternBytes(16, 1 + i));
        t.enqueueUpload(assetKey: 'f$i', name: 'f$i.bin', batch: batch);
      }
      await t.runAll();
      expect(groupSizes(a), [1999, 202]);
      await a.pull();
      expect(a.push(), isTrue);
      await a.pull();
      final box = liveContainers(a).single;
      expect(groupSizes(a), [202]);
      await before?.call();
      advance(10);
      net.masters[2] = net.bytes(32);
      b.enqueue([
        op('keys.rotate', {'new_version': 2, 'keys_hash': net.bytes(32)}),
      ]);
      await b.settle();
      b.enterPassword();
      await b.settle();
      advance(10);
      return box;
    }

    test('a container with a directory entry that has no row in the index '
        'is not rotated: nothing is uploaded, it stays in the set; the late '
        'registration record of the writer lands after keys.rotate, its '
        'files are old by the container, and then the whole container moves '
        '(CRYPTO-4.5-g «Что переносится», «Файл со старым FK — ещё и по '
        'контейнеру», SYNC-4.5-h; adversary of PR #136, B2)', () async {
      const n = 1100;
      final box = await halfRegistered();
      final r = reenc(b);
      expect(r.containerCandidates(), [box]);
      expect(r.status().remaining, 999);
      // The 101 files of the second record are bytes of the old container
      // only: a rotation would leave it without holders.
      final documents = net.documents.length;
      expect(await r.run(), 0);
      expect(net.documents.length, documents, reason: 'nothing uploaded');
      expect(b.engine.pendingOps(), isEmpty);
      expect(repacker(b).hasJobs, isFalse);
      expect(r.containerCandidates(), [box]);
      expect(r.status().remaining, 999);
      expect(r.status().complete, isFalse);
      expect(fileObject(b, 'f0.bin')['container'], box);

      // The writer comes back, enters the password and sends the rest.
      advance(10);
      await a.pull();
      a.enterPassword();
      await a.settle();
      await b.settle();
      expect(a.stopped ?? b.stopped, isNull);
      expect(a.hash, b.hash);
      final late = fileObject(b, 'f${n - 1}.bin');
      expect(late['state'], 0);
      expect(late['container'], box);
      expect(late['created_at']! as int, greaterThan(rotationDate(b)));
      expect(object(b, box)['created_at']! as int, lessThan(rotationDate(b)));
      expect(r.candidates(), isEmpty);
      expect(r.containerCandidates(), [box]);
      expect(r.status().remaining, n);
      expect(r.status().reencrypted, isFalse);
      expect(r.status().complete, isFalse);

      expect(await r.run(), n);
      await both();
      expect(a.stopped ?? b.stopped, isNull);
      expect(a.hash, b.hash);
      expect(r.containerCandidates(), isEmpty);
      expect(r.status().remaining, 0);
      final moved = fileObject(a, 'f${n - 1}.bin');
      expect(moved['object_id'], isNot(late['object_id']));
      expect(moved['fk'], isNot(late['fk']));
      expect(moved['container'], isNot(box));
      expect(object(a, late['object_id']! as Uint8List)['state'], 2);
      expect(await content(a, 'f${n - 1}.bin'), patternBytes(16, n));
      expect(await content(a, 'f0.bin'), patternBytes(16, 1));
      expect(
        a.engine.sql.one(
          'SELECT count(*) AS n FROM objects WHERE container = ? AND '
          'state = 0',
          [box],
        )!['n'],
        0,
      );
    });

    test('the writer is gone before the second registration record: '
        'its files have no row, the container is never rotated, keeps its '
        'holders and keeps the rotation from completing (CRYPTO-4.5-g «Что '
        'переносится», INVARIANTS rules 16, 20; adversary of PR #136, '
        'B2)', () async {
      final box = await halfRegistered();
      advance(13 * 3600);
      await b.settle();
      expect((await open(b, box)).entries, hasLength(1100));
      final r = reenc(b);
      for (var i = 0; i < 5; i++) {
        final read = net.bytesReceived;
        expect(await r.run(), 0);
        expect(b.engine.pendingOps(), isEmpty);
        // Downloaded once: it waits for a row (adversary, M5).
        expect(net.bytesReceived == read, i > 0);
      }
      expect(repacker(b).hasJobs, isFalse);
      expect(r.containerCandidates(), [box]);
      expect(r.status().remaining, 999);
      expect(r.status().complete, isFalse);
      expect(object(b, box)['state'], 0);
      expect(
        b.engine.sql.one(
          'SELECT count(*) AS n FROM objects WHERE container = ? AND '
          'state = 0',
          [box],
        )!['n'],
        999,
        reason: 'the holders of the old container stay',
      );
    });

    test(
      'then the integrity check gives its files a row and the whole '
      'container moves (CRYPTO-4.5-g «Что переносится», SYNC-10-e)',
      () async {
        final box = await halfRegistered();
        final r = reenc(b);
        expect(await r.run(), 0);
        advance(25 * 3600);
        expect(
          await Recovery(engine: b.engine, channel: net).adoptOrphans(now()),
          101,
        );
        await b.settle();
        expect(r.status().remaining, 1100);
        expect(await r.run(), 1100);
        await b.settle();
        expect(b.stopped, isNull);
        expect(r.containerCandidates(), isEmpty);
        expect(r.status().reencrypted, isTrue);
        expect(
          b.engine.sql.exists(
            'SELECT 1 FROM objects WHERE container = ? AND state = 0',
            [box],
          ),
          isFalse,
        );
        for (final i in [0, 998, 999, 1099]) {
          expect(await content(b, 'f$i.bin'), patternBytes(16, 1 + i));
        }
      },
    );

    test('a file of it that does not come back (deleted since, or alive at its '
        'path) is waited for as well and does not keep the rotation from '
        'completing (CRYPTO-4.5-g «Что переносится», SYNC-10-e, items 2 and '
        '3)', () async {
      late List<Uint8List> out;
      final box = await halfRegistered(
        before: () async {
          out = [
            for (final o in a.engine.pendingOps())
              if (o.type == 'object.add') o.id('object_id'),
          ].sublist(99);
          final t = transfers(b);
          for (final n in ['f1098', 'f1099']) {
            t.enqueueUpload(assetKey: n, name: '$n.bin');
            await t.runAll();
          }
          await b.settle();
          await b.run([
            op('node.purge', {'node_id': node(b, 'f1099.bin')['node_id']}),
          ]);
        },
      );
      expect(out, hasLength(2));
      final r = reenc(b);
      final documents = net.documents.length;
      expect(await r.run(), 1, reason: 'the stand-alone file');
      expect(net.documents.length, documents + 1);
      expect(r.containerCandidates(), [box]);

      advance(25 * 3600);
      expect(
        await Recovery(engine: b.engine, channel: net).adoptOrphans(now()),
        99,
      );
      await b.settle();
      for (final id in out) {
        expect(object(b, id)['state'], 2);
      }
      expect(await r.run(), 1098);
      await b.settle();
      expect(b.stopped, isNull);
      expect(r.status().reencrypted, isTrue);
      expect(r.status().skipped, isEmpty);

      // A is gone for good; the garbage is collected and the history
      // compacted.
      await b.run([
        op('device.retire', {'device_id': a.deviceId}),
      ]);
      advance(31 * day);
      Future<void> collect() async {
        fresh(b);
        await m(b).run(now(), forceSeen: true);
        await b.settle();
      }

      // device.seen, the files, device.seen again, the container.
      for (var i = 0; i < 4; i++) {
        await collect();
      }
      expect(object(b, box)['state'], 3);
      final c = comp(b);
      expect(await compact(c, b), isTrue);
      await b.settle();
      await collect();
      await c.finish();
      expect(r.status().complete, isTrue);
      expect(
        b.engine.sql.select(
          "SELECT name FROM nodes WHERE purged = 0 AND name LIKE 'f109_.bin'",
        ),
        hasLength(9),
      );
    });

    test('a nested file that does not open with its own k stays in the old '
        'container, the others move (CRYPTO-4.5-g «Что переносится», '
        'CRYPTO-5.3-a; review of PR #136, finding 5)', () async {
      final box = await pack(a, 3);
      await both();
      // The same container as a broken writer would build it: the entry of
      // f1 is right, the bytes of its nested object are damaged.
      final f1 = fileObject(b, 'f1.bin')['object_id']! as Uint8List;
      final plain = await open(b, box);
      final e = plain.entries.firstWhere((e) => hexOf(e.objectId) == hexOf(f1));
      final bytes = Uint8List.fromList(plain.bytes);
      bytes[e.off + e.len - 1] ^= 1;
      final msg = partOf(b, box);
      final fk = crypto.secureCopy(
        Uint8List.fromList(object(b, box)['fk']! as Uint8List),
      );
      final part = BytesBuilder();
      await for (final piece in ObjectEncryptor(crypto).encrypt(
        fk: fk,
        header: ObjectHeader.decode(
          net.documents[msg]!.sublist(0, ObjectFormat.objectHeaderSize),
        ),
        dataLength: bytes.length,
        data: Stream.value(bytes),
      )) {
        part.add(piece.bytes);
      }
      fk.dispose();
      net.documents[msg] = part.takeBytes();
      for (final d in [a, b]) {
        d.engine.sql.exec(
          'UPDATE objects SET part_hashes = ? WHERE object_id = ?',
          [
            cborEncode([partHash(crypto, net.documents[msg]!)]),
            box,
          ],
        );
      }
      final again = await open(b, box);
      await expectLater(
        openContainerEntry(
          crypto,
          again,
          again.entries.firstWhere((e) => hexOf(e.objectId) == hexOf(f1)),
        ),
        throwsA(isA<MnemosCryptoException>()),
      );

      await rotateKey();
      final r = reenc(b);
      expect(await r.run(), 2);
      await both();
      expect(a.hash, b.hash);
      final live = fileObject(b, 'f0.bin')['container']! as Uint8List;
      expect(live, isNot(box));
      expect((await open(b, live)).entries, hasLength(2));
      expect(fileObject(b, 'f2.bin')['container'], live);
      expect(await content(a, 'f2.bin'), patternBytes(1000, 3));
      expect(fileObject(b, 'f1.bin')['object_id'], f1);
      expect(fileObject(b, 'f1.bin')['container'], box);
      expect(object(b, box)['state'], 0);
      expect(r.containerCandidates(), [box]);
      expect(r.status().remaining, 1);
      expect(r.status().complete, isFalse);
    });

    test('an enabled mirror is waited for until it holds the object.gc of '
        'the old container, not only of its files (CRYPTO-4.5-g '
        '«Завершение», SYNC-12.1-c; review of PR #136, finding 8)', () async {
      final mid = net.bytes(16);
      await a.run([
        MirrorCopier.setOp(
          mirrorId: mid,
          kind: MirrorKinds.disk,
          enabled: true,
        ),
      ]);
      final box = await pack(a, 2);
      await rotateKey();
      final olds = [
        for (final n in ['f0.bin', 'f1.bin'])
          fileObject(b, n)['object_id']! as Uint8List,
      ];
      final r = reenc(b);
      expect(await r.run(), 2);
      await both();
      Future<void> gc(Uint8List id) => a.run([
        op('object.gc', {'object_id': id}),
      ]);
      Future<void> seen(int upto) async {
        await a.run([
          op('mirror.seen', {'mirror_id': mid, 'upto_msg': upto}),
        ]);
        await both();
      }

      for (final id in olds) {
        await gc(id);
      }
      await seen(a.engine.appliedUpto);
      expect(r.status().mirrorsWaiting, isEmpty, reason: 'has the files');
      await gc(box);
      await both();
      expect(object(b, box)['state'], 3);
      expect(r.status().oldAwaitingGc, 0);
      expect(r.status().mirrorsWaiting, [mid]);
      expect(r.status().complete, isFalse);
      final boxGc =
          b.engine.sql.one('SELECT msg_id FROM gc_msgs WHERE object_id = ?', [
                box,
              ])!['msg_id']!
              as int;
      await seen(boxGc - 1);
      expect(r.status().mirrorsWaiting, [mid]);
      await seen(boxGc);
      expect(r.status().mirrorsWaiting, isEmpty);
      expect(reenc(a).status().mirrorsWaiting, isEmpty);
    });

    for (final (what, skew) in [('ahead', 3 * 3600), ('behind', -3 * 3600)]) {
      for (final repack in [false, true]) {
        test('the 12 hours of a ${repack ? 'repack' : 'rotation'} group count '
            'from the date of the message by a trusted clock, also when the '
            'device clock was $what at the upload (CRYPTO-4.5-g «Записи», '
            'SYNC-4.5-h, SYNC-7.3-d; review of PR #136, finding 9; '
            'adversary, M3)', () async {
          final box = await pack(a, 3);
          await kill(a, 'f0.bin');
          await both();
          if (!repack) await rotateKey();
          final d = repack ? a : b;
          Future<void> upload() async {
            clockMs += skew * 1000;
            final r = repacker(d);
            if (repack) {
              expect(await r.repack(box), RepackResult.queued);
            } else {
              expect(await r.rotate(box), 2);
            }
            clockMs -= skew * 1000;
          }

          await upload();
          advance(12 * 3600 + 60);
          fresh(d);
          await d.pull();
          expect(d.engine.clockTrusted(now()), isTrue);
          expect(d.push(), isFalse);
          expect(d.engine.pendingOps(), isEmpty, reason: 'dropped');
          await d.pull();
          repacker(d).settle();
          expect(repacker(d).hasJobs, isFalse);

          await upload();
          advance(12 * 3600 - 60);
          fresh(d);
          await d.pull();
          expect(d.push(), isTrue, reason: 'not over yet');
          await both();
          expect(fileObject(b, 'f1.bin')['container'], isNot(box));
          expect(a.hash, b.hash);
        });
      }
    }

    test(
      'without a trusted clock the 12 hours count from the return of the '
      'send, not from the end of the check (SYNC-4.5-h, SYNC-7.3-e)',
      () async {
        final box = await pack(a, 2);
        await rotateKey();
        final oldMsg = partOf(b, box);
        net.onDownload = (id, bytes) {
          if (id != oldMsg) advance(2 * 3600); // a slow read back
          return bytes;
        };
        expect(await repacker(b).rotate(box), 2);
        net.onDownload = null;
        advance(10 * 3600 + 60);
        await b.pull();
        expect(b.engine.clockTrusted(now()), isFalse);
        expect(b.push(), isFalse);
        expect(b.engine.pendingOps(), isEmpty);
      },
    );

    for (final (name, queue) in [
      ('repack', (Uint8List box) => repacker(b).repack(box)),
      ('rotation', (Uint8List box) => repacker(b).rotate(box)),
    ]) {
      test('$name: a clock set back before the own send counts as expired, '
          'the groups are dropped (SYNC-4.5-h, SYNC-5.7-b)', () async {
        final box = await pack(a, 4);
        if (name == 'repack') {
          await kill(a, 'f0.bin');
          await kill(a, 'f1.bin');
          await b.settle();
        } else {
          await rotateKey();
        }
        await queue(box);
        expect(b.engine.pendingOps(), isNotEmpty);
        await b.pull();
        clockMs -= 2 * 3600 * 1000;
        expect(b.engine.clockTrusted(now()), isFalse);
        expect(b.push(), isFalse);
        expect(b.engine.pendingOps(), isEmpty);
      });
    }

    test('a container that failed three times by its content is downloaded '
        'once in 7 days, also after a restart; a clock set back does not '
        'delay it; it stays in the set and moves when it is whole again '
        '(CRYPTO-4.5-g «Между запусками»; adversary of PR #136, M5)', () async {
      final box = await pack(a, 2);
      await rotateKey();
      final oldMsg = partOf(b, box);
      var downloads = 0;
      var spoilOld = true;
      net.onDownload = (id, bytes) {
        if (id == oldMsg) downloads++;
        return (id == oldMsg) == spoilOld ? flip(bytes) : bytes;
      };
      // [reenc] makes a new repacker: nothing is kept in memory.
      Future<void> tried(int times) async {
        final before = downloads;
        expect(await reenc(b).run(), 0);
        expect(downloads - before, times);
        expect(reenc(b).containerCandidates(), [box]);
        expect(reenc(b).status().complete, isFalse);
      }

      await tried(1);
      await tried(1);
      spoilOld = false; // now the new container comes back other than sent
      await tried(1);
      await tried(0);
      advance(rotationRetrySeconds - 60);
      await tried(0);
      advance(60);
      await tried(1);
      await tried(0);
      clockMs -= 3600 * 1000;
      await tried(1);
      await tried(0);
      clockMs += 3600 * 1000;

      net.onDownload = null;
      advance(rotationRetrySeconds);
      expect(await reenc(b).run(), 2);
      expect(b.engine.sql.local('container_rotation_tries'), isNull);
      await b.pull();
      await m(b).runDeletions();
      await both();
      expect(a.hash, b.hash);
      expect(reenc(b).containerCandidates(), isEmpty);
    });

    for (final caption in ['no answer', 'no message', 'not readable']) {
      test('the age of a container cannot be verified by its caption '
          '($caption): not repacked (SYNC-7.3-d; adversary of PR #136, '
          'A5)', () async {
        final box = await pack(a, 4);
        await kill(a, 'f0.bin');
        await kill(a, 'f1.bin');
        await rotateKey();
        // As after joining from a later snapshot.
        a.engine.sql.exec('DELETE FROM key_rotations');
        final r = repacker(a);
        expect(r.candidates(now()), [box]);
        switch (caption) {
          case 'no answer':
            net.injectFailure(const NetworkError('down'), op: 'getMessages');
          case 'no message':
            net.deleteExternally(partOf(a, box));
          default:
            await net.editCaption(partOf(a, box), 'something else');
        }
        final documents = net.documents.length;
        expect(await r.repack(box), RepackResult.skipped);
        expect(net.documents.length, documents);
        expect(a.engine.pendingOps(), isEmpty);
      });
    }

    test('a rotation whose new container went out under the old key after a '
        'second keys.rotate not read yet: its groups are dropped when sealed, '
        'the next run moves the files (CRYPTO-4.5-g; review of PR #136, R4, '
        'item 1)', () async {
      final box = await pack(a, 3);
      await rotateKey();
      net.masters[3] = net.bytes(32);
      b.enqueue([
        op('keys.rotate', {'new_version': 3, 'keys_hash': net.bytes(32)}),
      ]);
      expect(b.push(), isTrue);
      await b.pull();
      b.enterPassword();
      expect(await repacker(a).rotate(box), 3);
      await a.pull();
      a.enterPassword();
      await both();
      expect(a.engine.keyVersion, 3);
      expect(a.engine.pendingOps(), isEmpty);
      for (final d in [a, b]) {
        expect(liveContainers(d), [box]);
        expect(reenc(d).status().remaining, 3);
      }
      expect(await reenc(a).run(), 3);
      await both();
      expect(a.hash, b.hash);
      for (final d in [a, b]) {
        expect(reenc(d).status().remaining, 0);
      }
    });

    test('a rotation container of several records whose first record was '
        'sealed before a second keys.rotate: the other groups are sent too, '
        'nothing is left without a row (CRYPTO-4.5-g)', () async {
      final box = await pack(a, 2100, size: 10);
      await both();
      await rotateKey();
      net.masters[3] = net.bytes(32);
      b.enqueue([
        op('keys.rotate', {'new_version': 3, 'keys_hash': net.bytes(32)}),
      ]);
      expect(b.push(), isTrue);
      await b.pull();
      b.enterPassword();
      expect(await repacker(a).rotate(box), 2100);
      final out = a.engine.nextOutgoing(caughtUp: true, nowMs: clockMs)!;
      net.post(out.text);
      a.engine.onSendFailed(out.seq);
      await a.pull();
      a.enterPassword();
      await both();
      expect(a.engine.pendingOps(), isEmpty);
      expect(liveContainers(b), isNot(contains(box)));
      expect(reenc(a).status().remaining, 2100, reason: 'the uploader knows');
      expect(await reenc(a).runHidden(), 2100);
      await both();
      expect(reenc(a).status().remaining, 0);
      expect(a.hash, b.hash);
    });

    test('nothing in a container can be moved: a failed try like the others, '
        'after three it is not downloaded (CRYPTO-4.5-g «Между запусками»; '
        'review of PR #136, R4, item 4)', () async {
      final box = await pack(a, 2);
      await rotateKey();
      b.engine.sql.exec(
        'UPDATE objects SET size = size + 1 WHERE container = ?',
        [box],
      );
      for (var i = 0; i <= maxRotationFailures; i++) {
        final read = net.bytesReceived;
        expect(await reenc(b).run(), 0);
        expect(net.bytesReceived > read, i < maxRotationFailures);
      }
      expect(reenc(b).containerCandidates(), [box]);
    });

    test('a waiting container is downloaded again only when the last missing '
        'entry has a row, not the first (CRYPTO-4.5-g «Что переносится»; '
        'review of PR #136, R4, item 5)', () async {
      await pack(a, 3);
      await rotateKey();
      final sql = b.engine.sql;
      final ids = [
        for (final r in sql.select(
          'SELECT object_id FROM objects WHERE type = 1 ORDER BY '
          'container_off',
        ))
          r['object_id'],
      ];
      sql.exec('CREATE TEMP TABLE held AS SELECT * FROM objects');
      sql.exec('DELETE FROM objects WHERE object_id IN (?, ?)', [
        ids[1],
        ids[2],
      ]);
      Future<bool> downloads(int moved) async {
        final read = net.bytesReceived;
        expect(await reenc(b).run(), moved);
        return net.bytesReceived > read;
      }

      expect(await downloads(0), isTrue);
      const back = 'INSERT INTO objects SELECT * FROM held WHERE object_id = ?';
      sql.exec(back, [ids[1]]);
      expect(await downloads(0), isFalse);
      sql.exec(back, [ids[2]]);
      expect(await downloads(3), isTrue);
      await both();
      expect(a.hash, b.hash);
    });

    test('a network failure is not a failed try: the container is tried on '
        'every run; a move to another channel forgets the tries '
        '(CRYPTO-4.5-g «Между запусками», SYNC-12.6-e)', () async {
      await pack(a, 2);
      await rotateKey();
      for (final step in ['download', 'sendDocument', 'getMessages']) {
        for (var i = 0; i < maxRotationFailures; i++) {
          net.injectFailure(const NetworkError('down'), op: step);
          expect(await reenc(b).run(), 0, reason: step);
          expect(b.engine.sql.local('container_rotation_tries'), isNull);
        }
      }
      net.onDownload = (id, bytes) => flip(bytes);
      expect(await reenc(b).run(), 0);
      expect(b.engine.sql.local('container_rotation_tries'), isNotNull);
      net.onDownload = null;
      b.engine.forgetChannelPositions();
      expect(b.engine.sql.local('container_rotation_tries'), isNull);
    });

    test('the channel was not read to its end: nothing is rotated; an '
        'upload of the new container that fails is a failed try of that '
        'container and the pass goes on (review of PR #136, finding 3; '
        'adversary, M2 and M4)', () async {
      final box = await pack(a, 2);
      await pack(a, 2, size: 500, path: (i) => 'other');
      await rotateKey();
      var read = false;
      final rep = ContainerRepacker(
        engine: b.engine,
        channel: net,
        nowMs: () => clockMs,
        readToEnd: () => read,
      );
      final r = Reencryptor(engine: b.engine, channel: net, containers: rep);
      final documents = net.documents.length;
      expect(await rep.rotate(box), 0);
      expect(await r.run(), 0);
      expect(net.documents.length, documents);
      expect(b.engine.pendingOps(), isEmpty);
      expect(rep.hasJobs, isFalse);
      expect(r.status().remaining, 4);

      read = true;
      net.injectFailure(const NetworkError('down'), op: 'sendDocument');
      expect(await r.run(), 2, reason: 'the second container still moves');
      expect(net.documents.length, documents + 1);
      await both();
      expect(r.containerCandidates(), hasLength(1));
      expect(await r.run(), 2);
      await both();
      expect(a.hash, b.hash);
      expect(r.containerCandidates(), isEmpty);
      rep.settle();
      expect(rep.hasJobs, isFalse);
      await m(b).runDeletions();
      expect(strayDocuments(b), isEmpty);
    });

    for (final change in [
      'container_len = container_len + 1',
      'size = size + 1',
      'fk = randomblob(32)',
    ]) {
      test('a file the index and the directory disagree about ($change) '
          'stays, a deleted file that is not collected is not carried '
          '(CRYPTO-4.5-g «Что переносится»; review of PR #136, '
          'finding 5)', () async {
        final box = await pack(a, 3);
        await a.run([
          op('node.purge', {'node_id': node(a, 'f2.bin')['node_id']}),
        ]);
        await rotateKey();
        final f1 = fileObject(b, 'f1.bin')['object_id']! as Uint8List;
        final f2 = b.engine.sql.one(
          'SELECT object_id FROM objects WHERE container = ? AND state = 2',
          [box],
        )!['object_id']!;
        b.engine.sql.exec('UPDATE objects SET $change WHERE object_id = ?', [
          f1,
        ]);
        final r = reenc(b);
        expect(await r.run(), 1);
        await b.settle();
        final live = fileObject(b, 'f0.bin')['container']! as Uint8List;
        expect(live, isNot(box));
        expect((await open(b, live)).entries, hasLength(1));
        expect(fileObject(b, 'f1.bin')['object_id'], f1);
        expect(fileObject(b, 'f1.bin')['container'], box);
        expect(object(b, f2 as Uint8List)['container'], box);
        expect(r.containerCandidates(), [box]);
        expect(r.status().complete, isFalse);
      });
    }

    test('a nested file without parts (state 4) that is old by its date is '
        'in the skipped list and keeps the rotation from completing '
        '(CRYPTO-4.5-g «Пропавшее»; review of PR #136, finding 8)', () async {
      await pack(a, 2);
      await rotateKey();
      final f1 = fileObject(b, 'f1.bin')['object_id']! as Uint8List;
      b.engine.sql.exec('UPDATE objects SET state = 4 WHERE object_id = ?', [
        f1,
      ]);
      final r = reenc(b);
      expect(r.skipped(), [f1]);
      expect(await r.run(), 1);
      await b.settle();
      expect(r.skipped(), [f1]);
      expect(r.status().remaining, 0);
      expect(r.status().complete, isFalse);
    });

    test('a container with an own unsettled repack or rotation is not '
        'taken; the new directory keeps m, p and c and the order of the old '
        'one, every FK is new and its own, and no verification record is '
        'made (CRYPTO-4.5-g «Новый контейнер», «Одновременно с другим», '
        'INVARIANTS rule 5; review of PR #136, findings 6–8)', () async {
      final box = await pack(a, 4, path: (i) => 'dir$i/f$i.bin');
      await kill(a, 'f0.bin');
      await both();
      final rep = repacker(b);
      expect(await rep.repack(box), RepackResult.queued);
      await rotateKey(by: a, quiet: true);
      var documents = net.documents.length;
      expect(await rep.rotate(box), 0, reason: 'an own repack job');
      expect(net.documents.length, documents);
      await both();
      rep.settle();
      expect(rep.hasJobs, isFalse);
      final packed = fileObject(b, 'f1.bin')['container']! as Uint8List;
      expect(packed, isNot(box));
      final old = await open(b, packed);
      final oldBoxFk = object(b, packed)['fk']! as Uint8List;

      expect(await rep.rotate(packed), 3);
      documents = net.documents.length;
      expect(await rep.rotate(packed), 0, reason: 'own records are queued');
      expect(await repacker(b).rotate(packed), 0);
      expect(net.documents.length, documents);
      await both();
      expect(a.hash, b.hash);
      final live = fileObject(b, 'f1.bin')['container']! as Uint8List;
      expect(live, isNot(packed));
      final neu = await open(b, live);
      expect(neu.entries.map((e) => e.path), old.entries.map((e) => e.path));
      expect(neu.entries.map((e) => e.path), [
        for (var i = 1; i < 4; i++) 'dir$i/f$i.bin',
      ]);
      expect(neu.entries.map((e) => e.mtime), old.entries.map((e) => e.mtime));
      expect(neu.entries.map((e) => e.size), old.entries.map((e) => e.size));
      expect(neu.entries.map((e) => e.mime), old.entries.map((e) => e.mime));
      for (var i = 0; i < 3; i++) {
        expect(neu.entries[i].cid, isNotNull);
        expect(neu.entries[i].cid, old.entries[i].cid);
        if (i > 0) {
          expect(neu.entries[i].off, greaterThan(neu.entries[i - 1].off));
        }
      }
      final fks = {
        for (final e in neu.entries) hexOf(e.fk),
        hexOf(object(b, live)['fk']! as Uint8List),
      };
      expect(fks, hasLength(4), reason: 'a key of its own for each');
      for (final k in [for (final e in old.entries) e.fk, oldBoxFk]) {
        expect(fks, isNot(contains(hexOf(k))));
      }
      expect(
        {for (final e in neu.entries) hexOf(e.objectId)}
            .intersection({for (final e in old.entries) hexOf(e.objectId)}),
        isEmpty,
      );
      expect(
        b.engine.sql.select(
          'SELECT 1 FROM verified_objects WHERE container = ?',
          [live],
        ),
        isEmpty,
      );
    });

    test('reconnected as a new device, the groups of a rotation that were '
        'not sent are sent again as groups and applied (CRYPTO-4.5-g, '
        'SYNC-7.5-a)', () async {
      final box = await pack(a, 3);
      await rotateKey();
      expect(await reenc(b).run(), 3);
      final mine = b.engine.pendingOps().first.id('object_id');
      final b2 = SimDevice(
        net,
        'B2',
        keyVersion: 2,
        database: b.db,
        nowMs: () => clockMs,
      )..lastId = b.lastId;
      addTearDown(() {
        b2.engine.dispose();
      });
      b2.enterPassword();
      expect(b2.engine.prepareReconnect(register(b2)), 4);
      expect(b2.engine.pendingOps().map((o) => o.type), [
        'device.register',
        'object.add',
        'object.reencrypt',
        'object.reencrypt',
        'object.reencrypt',
      ]);
      expect(groupSizes(b2), [4]);
      // The job of the old identity is still there: no second rotation.
      final r2 = Reencryptor(
        engine: b2.engine,
        channel: net,
        containers: repacker(b2),
      );
      final documents = net.documents.length;
      expect(await r2.run(), 0);
      expect(net.documents.length, documents);
      final records = net.messages.length;
      await b2.settle();
      expect(net.messages.length, records + 2, reason: 'register + one group');
      await a.settle();
      expect(a.stopped ?? b2.stopped, isNull);
      expect(a.hash, b2.hash);
      for (var i = 0; i < 3; i++) {
        expect(fileObject(a, 'f$i.bin')['container'], mine);
        expect(await content(a, 'f$i.bin'), patternBytes(1000, 1 + i));
      }
      expect(object(a, box)['state'], 0);
      repacker(b2).settle();
      expect(repacker(b2).hasJobs, isFalse);
      expect(b2.engine.pendingPartDeletions(), isEmpty);
      expect(r2.containerCandidates(), isEmpty);
      expect(await r2.run(), 0);
    });

    test('the database is restored from a copy taken right after the upload '
        'of the new container (rotation.sent: a job, nothing pending) while '
        'the records are already in the channel: nothing is given up before '
        'the channel is read, then the job ends, the document stays and '
        'nothing is rotated twice (CRYPTO-4.5-g «Свой новый контейнер без '
        'записи», SYNC-5.5-o)', () async {
      final box = await pack(a, 3);
      await rotateKey();
      Database? copy;
      var copyLast = 0;
      setCrashHook((point) {
        if (point == 'rotation.sent') {
          copy = sqlite3.copyIntoMemory(b.db);
          copyLast = b.lastId;
        }
      });
      addTearDown(() => setCrashHook(null));
      expect(await reenc(b).run(), 3);
      setCrashHook(null);
      final sentMsg = net.documents.keys.reduce((x, y) => x > y ? x : y);
      await both();
      final mine = fileObject(a, 'f0.bin')['container']! as Uint8List;
      expect(partOf(a, mine), sentMsg);
      final records = net.messages.length;
      final documents = net.documents.length;

      final old = SimDevice(
        net,
        'B',
        id: b.deviceId,
        keyVersion: 2,
        database: copy,
        nowMs: () => clockMs,
      )..lastId = copyLast;
      addTearDown(old.dispose);
      old.enterPassword();
      var read = false;
      final rp = ContainerRepacker(
        engine: old.engine,
        channel: net,
        nowMs: () => clockMs,
        readToEnd: () => read,
      );
      final r = Reencryptor(engine: old.engine, channel: net, containers: rp);
      expect(rp.hasJobs, isTrue);
      expect(old.engine.pendingOps(), isEmpty);
      expect(r.containerCandidates(), [box]);

      // Before the channel is read to its end the own records may lie
      // ahead: the new container is not given up and not built again.
      expect(await r.run(), 0);
      expect(rp.hasJobs, isTrue);
      expect(old.engine.pendingPartDeletions(), isEmpty);
      await m(old).runDeletions();
      expect(net.documents.containsKey(sentMsg), isTrue);
      expect(net.documents.length, documents);

      await old.settle();
      read = true;
      expect(await r.run(), 0);
      await m(old).runDeletions();
      await old.settle();
      await a.settle();
      expect(rp.hasJobs, isFalse);
      expect(old.engine.pendingPartDeletions(), isEmpty);
      expect(net.documents.containsKey(sentMsg), isTrue);
      expect(net.documents.length, documents);
      expect(net.messages.length, records, reason: 'nothing is sent again');
      expect(fileObject(old, 'f1.bin')['container'], mine);
      expect(r.containerCandidates(), isEmpty);
      expect(old.hash, a.hash);
    });

    test('crash bench of the rotation of a container: killed at any point, '
        'the restart ends with every file re-encrypted in one live '
        'container, no stray document and no operation left '
        '(CRYPTO-4.5-g, SYNC-7.3-e)', () async {
      final points = await checkCrashPoints<SimDevice>(
        operations: ['rotation'],
        sources: [
          for (final f in Directory('lib').listSync(recursive: true))
            if (f is File && f.path.endsWith('.dart')) f.readAsStringSync(),
        ],
        setUp: () async {
          a.dispose();
          b.dispose();
          await world();
          await pack(a, 3);
          await rotateKey();
        },
        run: (_) async {
          await reenc(b).run();
          await b.settle();
        },
        capture: () => b,
        check: (d, point) async {
          for (var i = 0; i < 2; i++) {
            await reenc(d).run();
            await d.settle();
          }
          await m(d).runDeletions();
          await d.settle();
          expect(repacker(d).hasJobs, isFalse, reason: '$point');
          expect(d.engine.pendingOps(), isEmpty, reason: '$point');
          expect(d.engine.readOnly, isFalse, reason: '$point');
          final live = fileObject(d, 'f1.bin')['container']! as Uint8List;
          for (var i = 0; i < 3; i++) {
            final f = fileObject(d, 'f$i.bin');
            expect(f['state'], 0, reason: '$point f$i');
            expect(f['container'], live, reason: '$point f$i');
            expect(
              await content(d, 'f$i.bin'),
              patternBytes(1000, 1 + i),
              reason: '$point f$i',
            );
          }
          expect(reenc(d).containerCandidates(), isEmpty, reason: '$point');
          expect(strayDocuments(d), isEmpty, reason: '$point');
          expect(d.engine.pendingPartDeletions(), isEmpty, reason: '$point');
        },
      );
      expect(points, [
        'rotation.sending',
        'rotation.sent',
        'rotation.verified',
      ]);
    });

    group('the last copy of a file (SYNC-10-e, SYNC-7.2-e)', () {
      late Map<String, Map<String, Object?>> rows;
      late Map<String, Map<String, Object?>> nodes;

      /// The files [names] lose their rows: their registration is late.
      void unregister(List<String> names) {
        rows = {for (final n in names) n: fileObject(a, n)};
        nodes = {for (final n in names) n: node(a, n)};
        for (final d in [a, b]) {
          for (final r in rows.values) {
            for (final t in ['nodes', 'versions', 'objects']) {
              d.engine.sql.exec('DELETE FROM $t WHERE object_id = ?', [
                r['object_id'],
              ]);
            }
          }
        }
      }

      /// The late record of the writer: [name] at its place in [box].
      Future<void> register(String name, Uint8List box, {int? off}) async {
        final r = rows[name]!;
        await b.run([
          op('object.add', {
            'object_id': r['object_id'],
            'type': 1,
            'fk': r['fk'],
            'size': r['size'],
            'cid': ?r['cid'],
            'mime': ?r['mime'],
            'padded': r['padded'] == 1,
            'parts': const <Object?>[],
            'in': {
              'o': box,
              'off': off ?? r['container_off'],
              'len': r['container_len'],
            },
          }),
          op('node.create', {
            'node_id': nodes[name]!['node_id'],
            'parent_id': null,
            'kind': 2,
            'name': name,
            'object_id': r['object_id'],
            'modified_at': 1,
          }),
        ]);
        await both();
      }

      Future<void> purge(String name) => b.run([
        op('node.purge', {'node_id': node(b, name)['node_id']}),
      ]);

      /// A maintenance window of A, in the order of the host.
      Future<int> window() async {
        advance(31 * day);
        fresh(a);
        await b.run([
          op('device.seen', {'upto_msg': b.engine.appliedUpto}),
        ]);
        await a.pull();
        final r = repacker(a)..beginWindow();
        final n = await r.rescue(now());
        await a.settle();
        await m(a).run(now(), forceSeen: true);
        await a.settle();
        await r.run(now());
        await a.settle();
        await m(a).runDeletions();
        await both();
        expect(a.hash, b.hash);
        return n;
      }

      Future<Uint8List> repacked(Uint8List box) async {
        expect(await repacker(a).repack(box), RepackResult.queued);
        await both();
        return liveContainers(a).single;
      }

      /// The file was registered late in a container that is collected; its
      /// bytes went to the returned one.
      Future<Uint8List> stranded() async {
        final box = await pack(a, 4);
        await b.settle();
        unregister(['f3.bin']);
        await kill(a, 'f0.bin');
        final to = await repacked(box);
        await a.run([
          op('object.gc', {'object_id': box}),
        ]);
        await m(a).runDeletions();
        await register('f3.bin', box);
        expect(fileObject(a, 'f3.bin')['state'], 3);
        return to;
      }

      test('a master key change does not lose it and completes (adversary of '
          'PR #144)', () async {
        final box = await pack(a, 5);
        await b.settle();
        unregister(['f3.bin', 'f4.bin']);
        await kill(a, 'f0.bin');
        final to = await repacked(box);
        final place = (await open(a, to)).entries.firstWhere(
          (e) =>
              hexOf(e.objectId) ==
              hexOf(rows['f3.bin']!['object_id']! as Uint8List),
        );
        await kill(a, 'f1.bin');
        await kill(a, 'f2.bin');
        await a.run([
          op('object.gc', {'object_id': to}),
        ]);
        await m(a).runDeletions();
        await register('f3.bin', to, off: place.off);
        await register('f4.bin', box);
        expect(fileObject(a, 'f3.bin')['state'], 3);
        expect(object(a, box)['state'], 0);

        await rotateKey();
        expect(await reenc(a).run(), 1);
        await both();
        expect(await repacker(a).mayCollect(box), isFalse);

        // Not returned yet: the old container is held and the rotation is
        // not complete, with everything else done.
        for (var i = 0; i < 4; i++) {
          advance(31 * day);
          fresh(a);
          await b.run([
            op('device.seen', {'upto_msg': b.engine.appliedUpto}),
          ]);
          await a.pull();
          await m(a).run(now(), forceSeen: true);
          await both();
        }
        expect(object(a, box)['state'], 2);
        final early = comp(a);
        expect(await compact(early, a), isTrue);
        await both();
        for (final d in [b, a]) {
          await d.run([
            op('device.seen', {'upto_msg': d.engine.appliedUpto}),
          ]);
        }
        await both();
        await early.finish();
        final held = reenc(a).status();
        expect(held.remaining, 0);
        expect(held.skipped, isEmpty);
        expect(held.compacted, isTrue);
        // And `to`: the compaction queued its document as a leftover, and no
        // return has looked yet whether it is still there (SYNC-7.2-c).
        expect(held.oldAwaitingGc, 2);
        expect(held.held, {HoldReason.lastCopy: 2});
        expect(held.complete, isFalse);

        expect(await window(), 1);
        expect(await content(b, 'f3.bin'), patternBytes(1000, 4));
        expect(await content(b, 'f4.bin'), patternBytes(1000, 5));
        for (var i = 0; i < 4 && object(a, box)['state'] != 3; i++) {
          expect(await window(), 0);
        }
        expect(object(a, box)['state'], 3);
        expect(net.documents.containsKey(partOf(a, box)), isFalse);
        expect(fileObject(a, 'f3.bin')['fk'], isNot(rows['f3.bin']!['fk']));
        final c = comp(a);
        expect(await compact(c, a), isTrue);
        await both();
        await window();
        await c.finish();
        expect(reenc(a).status().complete, isTrue);
      });

      test('a file registered late in a collected container comes back from '
          'the one its bytes went to, with its history', () async {
        final to = await stranded();
        // The late file also got a newer version.
        final other = fileObject(a, 'f1.bin')['object_id'];
        await b.run([
          op('node.version', {
            'node_id': node(b, 'f3.bin')['node_id'],
            'object_id': other,
            'base_object_id': rows['f3.bin']!['object_id'],
            'modified_at': 2,
          }),
        ]);
        await both();
        // Before that neither a repack nor the GC drops the bytes.
        await kill(a, 'f2.bin');
        final next = await repacked(to);
        expect((await open(a, next)).entries, hasLength(2));
        expect(await repacker(a).mayCollect(next), isFalse);
        expect(await window(), 1);
        final old = a.engine.sql.one(
          'SELECT o.* FROM versions v JOIN objects o USING (object_id) WHERE '
          'v.node_id = ? AND v.object_id != ?',
          [node(a, 'f3.bin')['node_id'], other],
        )!;
        expect(old['state'], 0);
        expect(await window(), 0);
      });

      test('a file deleted for good does not come back and does not hold the '
          'container', () async {
        final to = await stranded();
        await purge('f3.bin');
        await purge('f1.bin');
        await purge('f2.bin');
        await both();
        for (var i = 0; i < 4 && object(a, to)['state'] != 3; i++) {
          expect(await window(), 0);
        }
        expect(object(a, to)['state'], 3);
        expect(net.documents, isEmpty);
      });

      test('the file deleted while its copy is on the way: no holder, no '
          'node', () async {
        await stranded();
        await purge('f3.bin');
        expect(await repacker(a).rescue(now()), 1);
        await both();
        expect(a.hash, b.hash);
        expect(
          a.engine.sql.exists(
            "SELECT 1 FROM nodes WHERE name = 'f3.bin' AND purged = 0",
          ),
          isFalse,
        );
        final last = a.engine.sql.one(
          'SELECT state FROM objects WHERE type = 1 ORDER BY created_at DESC '
          'LIMIT 1',
        )!;
        expect(last['state'], 2);
      });

      test('the new container does not come back from the server: nothing is '
          'queued, the next window repeats', () async {
        await stranded();
        net.onForget = () async => net.deleteExternally(
          net.documents.keys.reduce((x, y) => x > y ? x : y),
        );
        final r = repacker(a);
        expect(await r.rescue(now()), 0);
        expect(r.hasJobs, isFalse);
        expect(a.engine.pendingOps(), isEmpty);
        expect(await window(), 1);
        expect(await content(b, 'f3.bin'), patternBytes(1000, 4));
      });

      /// B adopts what A left when it was killed after the upload.
      Future<void> orphanOfReturn({
        required Future<void> Function() then,
      }) async {
        net.onForget = () async => throw StateError('killed');
        await expectLater(repacker(a).rescue(now()), throwsStateError);
        await then();
        await b.settle();
        advance(26 * 3600);
        await Recovery(engine: b.engine, channel: net).adoptOrphans(now());
        await b.settle();
        await a.pull();
        expect(a.hash, b.hash);
      }

      List<Object?> alive(SimDevice d) => [
        for (final r in d.engine.sql.select(
          "SELECT name FROM nodes WHERE purged = 0 AND name LIKE 'f3%' "
          'ORDER BY name',
        ))
          r['name'],
      ];

      for (final hidden in [false, true]) {
        test('the returning device is gone after the upload and the file'
            '${hidden ? ', hidden,' : ''} is deleted for good: the orphan does '
            'not bring it back (SYNC-10-e, item 2, SYNC-7.1-r)', () async {
          await stranded();
          if (hidden) {
            await b.run([
              op('node.set', {
                'node_id': node(b, 'f3.bin')['node_id'],
                'hidden': true,
              }),
            ]);
            await both();
          }
          await orphanOfReturn(then: () => purge('f3.bin'));
          expect(alive(b), isEmpty);
        });
      }

      test(
        'the same with the file alive: a second node, nothing is lost',
        () async {
          await stranded();
          await orphanOfReturn(then: () async {});
          expect(alive(b), hasLength(2));
        },
      );

      test('a copy that never opens does not keep the healthy files of its '
          'container under the old key', () async {
        await stranded();
        for (final d in [a, b]) {
          d.engine.sql.exec('UPDATE objects SET fk = ? WHERE object_id = ?', [
            Uint8List(32),
            rows['f3.bin']!['object_id'],
          ]);
        }
        for (var i = 0; i < maxRotationFailures; i++) {
          advance(day);
          expect(await (repacker(a)..beginWindow()).rescue(now()), 0);
        }
        await rotateKey();
        expect(await repacker(a).rescue(now()), 0);
        expect(await reenc(a).run(), 2);
      });

      test('an object.gc that waits in the queue is checked again when '
          'something was applied since', () async {
        final box = await pack(a, 2);
        await kill(a, 'f0.bin');
        final f1 = fileObject(a, 'f1.bin')['object_id'];
        await kill(a, 'f1.bin');
        await both();
        advance(31 * day);
        fresh(a);
        await b.run([
          op('device.seen', {'upto_msg': b.engine.appliedUpto}),
        ]);
        await a.pull();
        await a.run([
          op('device.seen', {'upto_msg': a.engine.appliedUpto}),
        ]);
        bool waits() => a.engine.pendingOps().any(
          (o) =>
              o.type == 'object.gc' && hexOf(o.id('object_id')) == hexOf(box),
        );
        await m(a).run(now());
        expect(waits(), isTrue); // and the network drops
        await b.run([
          op('node.create', {
            'node_id': net.id(),
            'parent_id': null,
            'kind': 2,
            'name': 'late',
            'object_id': f1,
            'modified_at': 1,
          }),
        ]);
        await a.settle();
        expect(waits(), isFalse);
        expect(object(a, box)['state'], 2);
        expect(await window(), 1);
        expect(await content(b, 'late'), patternBytes(1000, 2));
        await window();
        expect(object(a, box)['state'], 3);
      });

      test('a container whose message is gone does not wait for a last copy '
          'in it', () async {
        final to = await stranded();
        await kill(a, 'f1.bin');
        await kill(a, 'f2.bin');
        final r = repacker(a);
        expect(await r.mayCollect(to), isFalse);
        net.deleteExternally(partOf(a, to));
        expect(await r.mayCollect(to), isTrue);
      });

      /// A container of A with both files collected, due for `object.gc`,
      /// and what [Maintenance.run] of A does while it is being checked.
      Future<List<String>> collectWhile(Future<void> Function() during) async {
        await both();
        advance(31 * day);
        fresh(a);
        for (final d in [b, a]) {
          await d.run([
            op('device.seen', {'upto_msg': d.engine.appliedUpto}),
          ]);
        }
        await a.pull();
        final r = repacker(a);
        final ops = await Maintenance(
          engine: a.engine,
          channel: net,
          mayCollect: (id) async {
            final ok = await r.mayCollect(id);
            await during();
            return ok;
          },
        ).run(now());
        return [for (final o in ops) o.type];
      }

      for (final confirmed in [true, false]) {
        test(
          'a file restored from the trash while a container is checked is '
          'not deleted for good (review of PR #153, 1), confirmed: $confirmed',
          () async {
            await pack(a, 2);
            await kill(a, 'f0.bin');
            await kill(a, 'f1.bin');
            final keep = net.id();
            await a.run([
              op('node.create', {
                'node_id': keep,
                'parent_id': null,
                'kind': 1,
                'name': 'keep',
                'modified_at': 1,
              }),
            ]);
            await a.run([
              op('node.trash', {'node_id': keep}),
            ]);
            final ops = await collectWhile(() async {
              final restore = [
                op('node.untrash', {'node_id': keep}),
              ];
              confirmed ? await a.run(restore) : a.enqueue(restore);
            });
            expect(ops, isNot(contains('node.purge')));
            await a.settle();
            expect(node(a, 'keep')['purged'], 0);
          },
        );
      }

      test('an operation applied after a container was checked: it waits for '
          'the next window (review of PR #153, 2)', () async {
        final box = await pack(a, 2);
        final f0 = fileObject(a, 'f0.bin')['object_id'];
        await kill(a, 'f0.bin');
        await kill(a, 'f1.bin');
        final ops = await collectWhile(() async {
          await b.run([
            op('node.create', {
              'node_id': net.id(),
              'parent_id': null,
              'kind': 2,
              'name': 'late',
              'object_id': f0,
              'modified_at': 1,
            }),
          ]);
          await a.pull();
        });
        expect(ops, isNot(contains('object.gc')));
        expect(await window(), 1);
        expect(await content(b, 'late'), patternBytes(1000, 1));
        expect(object(a, box)['state'], isNot(0));
      });

      test('the container a file moved to is gone from the channel: it comes '
          'back from the old one', () async {
        final box = await pack(a, 3);
        await kill(a, 'f0.bin');
        final to = await repacked(box);
        net.deleteExternally(partOf(a, to));
        var n = 0;
        for (var i = 0; i < 3; i++) {
          expect(object(a, box)['state'], 2);
          n += await window();
          if (n > 0) break;
        }
        expect(n, 2);
        for (final i in [1, 2]) {
          expect(await content(b, 'f$i.bin'), patternBytes(1000, 1 + i));
        }
      });

      test('a file outside the mirror (state 4) comes back from a container '
          'that has its bytes', () async {
        await stranded();
        for (final d in [a, b]) {
          d.engine.sql.exec(
            'UPDATE objects SET state = 4 WHERE object_id = ?',
            [rows['f3.bin']!['object_id']],
          );
        }
        expect(await window(), 1);
        expect(await content(b, 'f3.bin'), patternBytes(1000, 4));
      });

      test(
        'SYNC-10-e, «Статус ротации»: the status names why an old '
        'container is held: no row, not read; nothing once it may go',
        () async {
          final box = await pack(a, 3);
          await b.settle();
          unregister(['f2.bin']);
          await rotateKey();
          // Not moved: an entry without a row.
          expect(await reenc(a).run(), 0);
          expect(reenc(a).status().held, {HoldReason.noRow: 1});
          await kill(a, 'f0.bin');
          await kill(a, 'f1.bin');
          await both();
          expect(object(a, box)['state'], 2);
          expect(reenc(a).status().held, isEmpty, reason: 'not checked yet');
          final r = repacker(a);
          expect(await r.mayCollect(box), isFalse);
          expect(reenc(a).status().held, {HoldReason.noRow: 1});
          expect(reenc(a).status().oldAwaitingGc, 1);
          net.injectFailure(const NetworkError('off'), op: 'getMessages');
          expect(await r.mayCollect(box), isFalse);
          expect(reenc(a).status().held, {HoldReason.unread: 1});
          net.deleteExternally(partOf(a, box));
          expect(await r.mayCollect(box), isTrue);
          expect(reenc(a).status().held, isEmpty);
        },
      );

      test('a damaged directory: collected, but not while the index has a '
          'needed file in it', () async {
        final box = await pack(a, 2);
        final f0 = fileObject(a, 'f0.bin')['object_id'];
        await kill(a, 'f0.bin');
        await kill(a, 'f1.bin');
        net.documents[partOf(a, box)]![300] ^= 1;
        expect(await repacker(a).mayCollect(box), isTrue);
        await b.settle();
        await b.run([
          op('node.create', {
            'node_id': net.id(),
            'parent_id': null,
            'kind': 2,
            'name': 'late',
            'object_id': f0,
            'modified_at': 1,
          }),
        ]);
        await a.pull();
        expect(await repacker(a).mayCollect(box), isFalse);
      });

      /// A container of A whose two files are collected; `object.gc` for it
      /// is sealed, but the network fails at the send.
      Future<Uint8List> sealedGc() async {
        final box = await pack(a, 2);
        await kill(a, 'f0.bin');
        await kill(a, 'f1.bin');
        await both();
        advance(31 * day);
        fresh(a);
        for (final d in [b, a]) {
          await d.run([
            op('device.seen', {'upto_msg': d.engine.appliedUpto}),
          ]);
        }
        await a.pull();
        expect([
          for (final o in await m(a).run(now())) o.type,
        ], contains('object.gc'));
        a.push(lost: true);
        return box;
      }

      Future<void> late(Object? object) => b.run([
        op('node.create', {
          'node_id': net.id(),
          'parent_id': null,
          'kind': 2,
          'name': 'late',
          'object_id': object,
          'modified_at': 1,
        }),
      ]);

      test(
        'a sealed object.gc is sent again after a late reference: the '
        'document stays until the file is back (SYNC-7.2-c, SYNC-10-c)',
        () async {
          final box = await sealedGc();
          final msg = partOf(a, box);
          final f1 = a.engine.sql.one(
            "SELECT object_id FROM nodes WHERE name = 'f1.bin'",
          )!['object_id'];
          advance(3 * day);
          await late(f1);
          await a.pull();
          await a.settle();
          expect(object(a, box)['state'], 3);
          queueLeftoverParts(a.engine);
          expect(a.engine.pendingPartDeletions(), isEmpty);
          expect(await m(a).runDeletions(), 0);
          expect(net.documents.containsKey(msg), isTrue);
          await both();
          await rotateKey();
          expect(reenc(a).status().oldAwaitingGc, 1);

          // Another device that looks for leftovers keeps it too.
          queueLeftoverParts(b.engine);
          expect(await m(b).runDeletions(), 0);

          expect(await window(), 1);
          expect(await content(b, 'late'), patternBytes(1000, 2));
          expect(net.documents.containsKey(msg), isFalse);
          expect(reenc(a).status().oldAwaitingGc, 0);
          expect(await window(), 0);
        },
      );

      for (final damaged in [false, true]) {
        test('a lost file whose bytes are nowhere: a collected container is '
            'looked into once and deleted, damaged: $damaged '
            '(SYNC-7.2-c)', () async {
          final first = await pack(a, 2);
          final gone = fileObject(a, 'f0.bin')['object_id'];
          await kill(a, 'f0.bin');
          await kill(a, 'f1.bin');
          await a.run([
            op('object.gc', {'object_id': first}),
          ]);
          await m(a).runDeletions();
          await both();
          for (final d in [a, b]) {
            d.engine.sql.exec("UPDATE nodes SET name = 'old-' || name");
          }
          final box = await sealedGc();
          final msg = partOf(a, box);
          if (damaged) net.documents[msg]![300] ^= 1;
          await late(gone);
          await a.pull();
          await a.settle();
          expect(object(a, box)['state'], 3);
          expect(await m(a).runDeletions(), 0);
          net.injectFailure(const NetworkError('off'), op: 'getMessages');
          expect(await repacker(a).rescue(now()), 0);
          expect(await m(a).runDeletions(), 0);
          expect(await repacker(a).rescue(now()), 0);
          expect(await m(a).runDeletions(), 1);
          expect(net.documents.containsKey(msg), isFalse);
          // Leftovers of the scan: known already, nothing is asked for.
          queueLeftoverParts(a.engine);
          expect(await repacker(a).rescue(now()), 0);
          expect(await m(a).runDeletions(), 2);
        });
      }

      test('a collected file that only an open transfer names comes back '
          '(SYNC-7.1-r)', () async {
        await pack(a, 2);
        await b.settle();
        final f0 = fileObject(a, 'f0.bin')['object_id'];
        await kill(a, 'f0.bin');
        await b.run([
          op('device.send', {
            'send_id': net.id(),
            'to_device': a.deviceId,
            'kind': 0,
            'object_id': f0,
            'name': 'sent',
          }),
        ]);
        await both();
        expect(await window(), 1);
        expect(
          a.engine.sql.one(
            'SELECT o.state FROM transfers t JOIN objects o USING (object_id) '
            'WHERE t.done = 0',
          )!['state'],
          0,
        );
      });

      test('a damaged local copy of the directory is dropped and read again '
          'by the return', () async {
        final msg = partOf(a, await stranded());
        final good = net.documents[msg]!;
        net.documents[msg] = Uint8List.fromList(good)..[300] ^= 1;
        net.onForget = () async => net.documents[msg] = good;
        expect(await repacker(a).rescue(now()), 1);
        expect(net.forgotten, contains(msg));
      });

      test('a held account ends the return and the check at once '
          '(SYNC-4.3-g, item 2)', () async {
        final to = await stranded();
        for (final step in <Future<Object?> Function()>[
          () => repacker(a).rescue(now()),
          () => repacker(a).mayCollect(to),
        ]) {
          net.injectFailure(const SessionEnded());
          await expectLater(step(), throwsA(isA<AccountProblem>()));
        }
      });

      test('crash bench of the return: killed at any point, the restart '
          'brings the file back once, no stray document', () async {
        final points = await checkCrashPoints<SimDevice>(
          operations: ['rotation'],
          sources: [
            for (final f in Directory('lib').listSync(recursive: true))
              if (f is File && f.path.endsWith('.dart')) f.readAsStringSync(),
          ],
          setUp: () async {
            a.dispose();
            b.dispose();
            await world();
            await stranded();
          },
          run: (_) async {
            await repacker(a).rescue(now());
            await a.settle();
          },
          capture: () => a,
          check: (d, point) async {
            for (var i = 0; i < 2; i++) {
              await repacker(d).rescue(now());
              await d.settle();
            }
            await m(d).runDeletions();
            await d.settle();
            expect(repacker(d).hasJobs, isFalse, reason: '$point');
            expect(d.engine.pendingOps(), isEmpty, reason: '$point');
            expect(await content(d, 'f3.bin'), patternBytes(1000, 4));
            expect(strayDocuments(d), isEmpty, reason: '$point');
          },
        );
        expect(points, hasLength(3));
      });

      test('an entry without a row holds the container (SYNC-10-f, (е)); a '
          'channel that does not answer too, a missing message does not '
          'unless a mirror is on (SYNC-7.2-e)', () async {
        final box = await pack(a, 3);
        await b.settle();
        unregister(['f2.bin']);
        await kill(a, 'f0.bin');
        await kill(a, 'f1.bin');
        await both();
        for (var i = 0; i < 3; i++) {
          await window();
        }
        expect(object(a, box)['state'], 2);
        await register('f2.bin', box);
        expect(object(a, box)['state'], 0);
        await kill(a, 'f2.bin');
        final r = repacker(a);
        expect(await r.mayCollect(box), isTrue);
        net.injectFailure(const NetworkError('off'), op: 'getMessages');
        expect(await r.mayCollect(box), isFalse);
        net.deleteExternally(partOf(a, box));
        expect(await r.mayCollect(box), isTrue);
        a.engine.sql.exec(
          'INSERT INTO mirrors(mirror_id, kind, owner_device, enabled) '
          'VALUES (?, 1, ?, 1)',
          [net.id(), a.deviceId],
        );
        expect(await r.mayCollect(box), isFalse);
      });
    });
  });
}
