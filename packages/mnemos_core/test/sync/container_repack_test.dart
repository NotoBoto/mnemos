// Repacking of small-file containers by a device (INDEX_SYNC_SPEC.md 7.3:
// SYNC-7.3-d … SYNC-7.3-g), the check of a nested file for «Освободить
// место» (SYNC-7.3-c) and containers before «Сжать историю» (SYNC-7.4-d).
// The apply of `container.repack` itself: containers_apply_test.dart and
// containers_convergence_test.dart.
import 'dart:io';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_core/testing.dart';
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

  ContainerRepacker repacker(SimDevice d) =>
      ContainerRepacker(engine: d.engine, channel: net, nowMs: () => clockMs);

  Maintenance m(SimDevice d) => Maintenance(engine: d.engine, channel: net);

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

    test('a file of the directory that is not registered yet keeps the '
        'container from being repacked (INVARIANTS.md rules 16, 20)', () async {
      final box = await pack(a, 4);
      await kill(a, 'f0.bin');
      await b.settle();
      // The index of B does not know f3 (its registration never came).
      final f3 = fileObject(b, 'f3.bin')['object_id'];
      b.engine.sql.exec('DELETE FROM objects WHERE object_id = ?', [f3]);
      final docs = net.documents.length;
      expect(await repacker(b).repack(box), RepackResult.skipped);
      expect(net.documents.length, docs);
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

    /// B starts a rotation to version 2 and its `keys.rotate` lands.
    Future<void> rotateOnB() async {
      await b.pull();
      net.masters[2] = net.bytes(32);
      b.enqueue([
        op('keys.rotate', {'new_version': 2, 'keys_hash': net.bytes(32)}),
      ]);
      expect(b.push(), isTrue);
      await b.pull();
      expect(b.engine.keyVersion, 2, reason: 'rotation won');
      b.enterPassword();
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
      // The check of the new container counts (SYNC-7.3-c).
      expect(
        a.engine.sql.select(
          'SELECT 1 FROM verified_objects WHERE container = ?',
          [fresh],
        ),
        hasLength(live.length),
      );
    });

    test('a repack started while a rotation is not finished moves the files '
        'with their old FK and created_at (CRYPTO-4.5-g)', () async {
      final box = await pack(a, 4);
      await kill(a, 'f0.bin');
      await kill(a, 'f1.bin');
      await b.settle();
      const live = ['f2.bin', 'f3.bin'];
      final before = keysOf(a, live);
      await rotateOnB();
      await a.settle();
      a.enterPassword();
      await a.settle();
      expect(a.engine.keyVersion, 2);

      final r = repacker(a);
      expect(await r.run(now()), 1);
      await a.settle();
      r.settle();
      await b.settle();
      expect(a.hash, b.hash);
      final fresh = liveContainers(b).single;
      expect(fresh, isNot(box));
      for (final d in [a, b]) {
        expect(keysOf(d, live), before);
        for (final n in live) {
          expect(fileObject(d, n)['container'], fresh);
        }
      }
    });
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

    test('containers that cannot be repacked in three rounds do not stop '
        'the compaction: it goes on and says so', () async {
      final box = await pack(a, 4);
      await kill(a, 'f0.bin');
      net.documents[partOf(a, box)]![300] ^= 1; // never opens
      final c = comp(a);
      expect(await compact(c, a), isTrue);
      await a.settle();
      expect(a.engine.sql.meta('history_compact_msg'), isNotNull);
      expect(c.containersLeft, isTrue);
      expect(liveContainers(a), [box]);
      expect(a.engine.sql.local('compact_repack_rounds'), isNull);
    });
  });
}
