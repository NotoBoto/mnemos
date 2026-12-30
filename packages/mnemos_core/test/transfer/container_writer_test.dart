// The writer of small-file containers (INDEX_SYNC_SPEC.md 4.5,
// CRYPTO_SPEC.md 5.7): what is packed (SYNC-4.5-a, SYNC-4.5-g), batches and
// closing (SYNC-4.5-f), registration in groups (SYNC-4.5-b), resuming the
// upload (SYNC-4.5-e) and the registration (SYNC-4.5-h), reading a file by
// range or with its container (SYNC-4.5-d), the own-deletions guard (SYNC-4.3-f) and own GC of a
// nested file (SYNC-7.2-d).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_core/testing.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

/// A channel whose next part sends arrive but are reported failed.
final class FlakyNet extends SimNet {
  FlakyNet({super.seed});
  int failAfterPost = 0;

  /// The process is killed after the next send arrived, before its
  /// message id is kept.
  bool killAfterPost = false;
  Future<void> Function()? beforeSend;
  final List<(String, int)> sentParts = [];
  int bytesRead = 0;

  @override
  Future<Uint8List> readRange(int msgId, int offset, int length) {
    bytesRead += length;
    return super.readRange(msgId, offset, length);
  }

  @override
  Future<SentMessage> sendPart(
    String fileName,
    int length,
    Stream<List<int>> bytes, {
    required Future<String> Function() caption,
  }) async {
    final hook = beforeSend;
    beforeSend = null;
    await hook?.call();
    final sent = await super.sendPart(
      fileName,
      length,
      bytes,
      caption: caption,
    );
    sentParts.add((fileName, sent.id));
    if (killAfterPost) {
      killAfterPost = false;
      throw StateError('killed after the send arrived');
    }
    if (failAfterPost > 0) {
      failAfterPost--;
      throw const ChannelNotFound('reported failed after it arrived');
    }
    return sent;
  }
}

/// Counts how many times the source is read.
final class CountingSource extends MemorySource {
  CountingSource(super.bytes);
  int opens = 0;

  @override
  Stream<List<int>> open([int offset = 0]) {
    opens++;
    return super.open(offset);
  }
}

void main() {
  setUpAll(initCrypto);

  late FlakyNet net;
  late SimDevice a, b;
  late Map<String, LocalSource> files;
  late Map<String, MemorySink> sinks;
  var clockMs = 0;

  setUp(() async {
    net = FlakyNet(seed: 7);
    clockMs = net.clock * 1000;
    a = SimDevice(net, 'A', nowMs: () => clockMs);
    b = SimDevice(net, 'B', nowMs: () => clockMs);
    await a.run([register(a)]);
    await b.run([register(b)]);
    await a.pull();
    files = {};
    sinks = {};
  });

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
    sinks: (k, {required resumeAt}) async =>
        sinks.putIfAbsent(k, MemorySink.new),
    nowMs: () => clockMs,
  );

  /// Queues [n] files of [size] bytes in one batch (or none).
  List<int> queue(
    FileTransfers t,
    int n, {
    int size = 1000,
    bool batch = true,
    String prefix = 'f',
    Uint8List? parent,
    String Function(int i)? path,
    int seed = 1,
  }) {
    final batchId = batch ? t.newBatch() : null;
    return [
      for (var i = 0; i < n; i++)
        () {
          final key = '$prefix$i';
          files[key] = MemorySource(patternBytes(size, seed + i));
          return t.enqueueUpload(
            assetKey: key,
            name: '$prefix$i.bin',
            parentId: parent,
            path: path?.call(i),
            batch: batchId,
          );
        }(),
    ];
  }

  List<Map<String, Object?>> objects(SimDevice d, {int? type}) => [
    for (final r in d.engine.sql.select(
      'SELECT * FROM objects${type == null ? '' : ' WHERE type = $type'} '
      'ORDER BY object_id',
    ))
      Map.of(r),
  ];

  Map<String, Object?> fileObject(SimDevice d, String name) => Map.of(
    d.engine.sql.one(
      'SELECT o.* FROM nodes n JOIN objects o ON o.object_id = n.object_id '
      'WHERE n.name = ? AND n.kind = 2',
      [name],
    )!,
  );

  /// Server and device clocks move together.
  void advance(int seconds) {
    clockMs += seconds * 1000;
    net.clock += seconds;
  }

  /// A fresh message just arrived (SYNC-5.7-b).
  void fresh(SimDevice d) =>
      d.engine.noteFreshMessage(date: net.clock, nowSeconds: clockMs ~/ 1000);

  Future<void> runAndSettle(SimDevice d, FileTransfers t) async {
    await t.runAll();
    await d.settle();
  }

  group('what is packed (SYNC-4.5-a, SYNC-4.5-f, SYNC-4.5-g)', () {
    test('small files of a batch share one container; a big file, a path '
        'over 4096 bytes and files without a batch stay stand-alone; '
        'another device registers them and reads one file by range '
        '(SYNC-4.5-a, SYNC-4.5-b, SYNC-4.5-d, CRYPTO_SPEC.md 5.7)', () async {
      final t = transfers(a);
      queue(t, 5, size: 900000);
      final batch = t.newBatch();
      files['big'] = MemorySource(patternBytes(packThreshold, 99));
      t.enqueueUpload(assetKey: 'big', name: 'big.bin', batch: batch);
      files['long'] = MemorySource(patternBytes(500, 98));
      final longPath = 'a' * 4097;
      t.enqueueUpload(
        assetKey: 'long',
        name: 'long.bin',
        path: longPath,
        batch: batch,
      );
      queue(t, 2, batch: false, prefix: 'solo');
      await runAndSettle(a, t);
      await b.settle();

      final containers = objects(b, type: 7);
      expect(containers, hasLength(1));
      final box = containers.single;
      expect(box['state'], 0);
      expect(box['padded'], 1);
      for (var i = 0; i < 5; i++) {
        final o = fileObject(b, 'f$i.bin');
        expect(o['container'], box['object_id'], reason: 'f$i');
        expect(cborDecode(o['part_msg_ids']! as Uint8List), isEmpty);
        expect(o['state'], 0);
      }
      for (final n in ['big.bin', 'long.bin', 'solo0.bin', 'solo1.bin']) {
        expect(fileObject(b, n)['container'], isNull, reason: n);
      }
      // The long path did not go into a directory: the only container
      // holds the five batch files (CRYPTO_SPEC.md 5.7).
      final msg = (cborDecode(box['part_msg_ids']! as Uint8List)! as List)
          .cast<int>()
          .single;
      final dir = await readContainerIndex(
        crypto,
        source: ChannelPartSource(net, [msg]),
        containerObjectId: box['object_id']! as Uint8List,
        containerFk: crypto.secureCopy(box['fk']! as Uint8List),
        containerSize: box['size']! as int,
      );
      expect(dir.directory.entries, hasLength(5));
      expect(
        dir.directory.entries.map((e) => e.path),
        isNot(contains(longPath)),
      );

      // SYNC-4.5-d: B downloads one file without the whole container.
      final tb = transfers(b);
      final node =
          b.engine.sql.one(
                "SELECT node_id FROM nodes WHERE name = 'f3.bin'",
              )!['node_id']!
              as Uint8List;
      final before = net.bytesRead;
      final id = tb.enqueueDownload(nodeId: node, destKey: 'out');
      expect(await tb.runDownload(id), isTrue);
      expect(sinks['out']!.bytes, patternBytes(900000, 4));
      expect(
        net.bytesRead - before,
        lessThan(containerPartLength(box['size']! as int)),
      );
    });

    test('a single small file of a batch, and a file left alone, go '
        'stand-alone (SYNC-4.5-f)', () async {
      final t = transfers(a);
      queue(t, 1);
      await runAndSettle(a, t);
      expect(objects(a, type: 7), isEmpty);
      expect(fileObject(a, 'f0.bin')['container'], isNull);
    });

    test('pack_small = false turns packing off; a value that is not a bool '
        'reads as true (SYNC-4.5-g)', () async {
      final s = SyncedSettings(a.engine);
      await a.run([s.setOp('profile', packSmallSetting, false)]);
      final t = transfers(a);
      queue(t, 3);
      await runAndSettle(a, t);
      expect(objects(a, type: 7), isEmpty);

      await a.run([s.setOp('profile', packSmallSetting, 'no')]);
      queue(t, 3, prefix: 'g', seed: 50);
      await runAndSettle(a, t);
      expect(objects(a, type: 7), hasLength(1));
    });

    test('files of a hidden folder and the rest never share a container '
        '(SYNC-4.5-a)', () async {
      final hidden = a.net.id();
      await a.run([
        folder(hidden, null, 'secret'),
        op('node.set', {'node_id': hidden, 'hidden': true}),
      ]);
      final t = transfers(a);
      final batch = t.newBatch();
      for (var i = 0; i < 4; i++) {
        files['m$i'] = MemorySource(patternBytes(800, 40 + i));
        t.enqueueUpload(
          assetKey: 'm$i',
          name: 'm$i.bin',
          parentId: i.isEven ? hidden : null,
          batch: batch,
        );
      }
      await runAndSettle(a, t);
      final boxes = objects(a, type: 7);
      expect(boxes, hasLength(2));
      String box(String n) =>
          hexOf(fileObject(a, n)['container']! as Uint8List);
      expect(box('m0.bin'), box('m2.bin'));
      expect(box('m1.bin'), box('m3.bin'));
      expect(box('m0.bin'), isNot(box('m1.bin')));
    });

    test('deduplication comes before packing (SYNC-4.3-b)', () async {
      final t = transfers(a);
      files['orig'] = MemorySource(patternBytes(1000, 2));
      await t.runUpload(t.enqueueUpload(assetKey: 'orig', name: 'orig.bin'));
      await a.settle();
      final live = fileObject(a, 'orig.bin')['object_id'];
      queue(t, 3); // f1 has the bytes of orig
      await runAndSettle(a, t);
      expect(fileObject(a, 'f1.bin')['object_id'], live);
      expect(fileObject(a, 'f0.bin')['container'], isNotNull);
      expect(fileObject(a, 'f2.bin')['container'], isNotNull);
    });

    test('the content id computed for deduplication before packing is kept '
        'as a hint: a file left alone is not read for it again (review A '
        '#108, minor 6)', () async {
      final t = transfers(a);
      files['live'] = MemorySource(patternBytes(1000, 500));
      await t.runUpload(t.enqueueUpload(assetKey: 'live', name: 'live.bin'));
      await a.settle();
      final src = CountingSource(patternBytes(1000, 501));
      files['alone'] = src;
      t.enqueueUpload(
        assetKey: 'alone',
        name: 'alone.bin',
        batch: t.newBatch(),
      );
      await t.runAll();
      await a.settle();
      // One read for the content id before packing, one for the send.
      expect(src.opens, 2);
      expect(fileObject(a, 'alone.bin')['cid'], isNotNull);
      expect(fileObject(a, 'alone.bin')['container'], isNull);

      // The same content as a live object: deduplicated (the hint names it,
      // so the id is computed again).
      files['twin'] = MemorySource(patternBytes(1000, 500));
      t.enqueueUpload(assetKey: 'twin', name: 'twin.bin', batch: t.newBatch());
      await t.runAll();
      await a.settle();
      expect(
        fileObject(a, 'twin.bin')['object_id'],
        fileObject(a, 'live.bin')['object_id'],
      );
    });

    test('4096 files with paths of 4000 bytes make two containers, each '
        'directory within 16 MiB (SYNC-4.5-f, CRYPTO-5.7-b)', () async {
      final t = transfers(a);
      queue(
        t,
        4096,
        size: 10,
        path: (i) => '${'p' * 3990}/${'$i'.padLeft(9, '0')}',
      );
      await t.runAll();
      final groups = a.engine.sql.select(
        'SELECT container, count(*) AS n FROM pending_groups g JOIN '
        'pending_ops p ON p.grp = g.grp GROUP BY container',
      );
      expect(groups, hasLength(2));
      await a.settle();
      final boxes = objects(a, type: 7);
      expect(boxes, hasLength(2));
      var total = 0;
      for (final box in boxes) {
        final n =
            a.engine.sql.one(
                  'SELECT count(*) AS n FROM objects WHERE container = ?',
                  [box['object_id']],
                )!['n']!
                as int;
        total += n;
        final dir = await readContainerIndex(
          crypto,
          source: ChannelPartSource(net, [
            ((cborDecode(box['part_msg_ids']! as Uint8List)! as List).single
                as int),
          ]),
          containerObjectId: box['object_id']! as Uint8List,
          containerFk: crypto.secureCopy(box['fk']! as Uint8List),
          containerSize: box['size']! as int,
        );
        expect(dir.directory.dirLength, lessThanOrEqualTo(16 * 1024 * 1024));
        expect(dir.directory.entries, hasLength(n));
      }
      expect(total, 4096);
    }, timeout: const Timeout(Duration(minutes: 5)));
  });

  group('registration (SYNC-4.5-b, SYNC-4.5-h)', () {
    test('a big container is registered in several records, each a group '
        'sealed alone: the first begins with the container, every file is '
        'with its node (SYNC-4.5-b)', () async {
      final t = transfers(a);
      queue(t, 1500, size: 20);
      await t.runAll();
      // Unrelated operations queued before and after the groups.
      final f1 = a.net.id(), f2 = a.net.id();
      a.enqueue([folder(f1, null, 'before')]);
      a.engine.sql.exec(
        'UPDATE pending_ops SET local_id = -1 WHERE local_id = '
        '(SELECT max(local_id) FROM pending_ops)',
      );
      a.enqueue([folder(f2, null, 'after')]);
      final records = <List<KnownOp>>[];
      while (true) {
        await a.pull();
        if (!a.push()) break;
        final seq =
            a.engine.sql.one('SELECT max(seq) AS s FROM pending_records')!['s']!
                as int;
        records.add([
          for (final r in a.engine.sql.select(
            'SELECT op FROM pending_ops WHERE seq = ? ORDER BY local_id',
            [seq],
          ))
            Op.fromCbor(cborDecode(r['op']! as Uint8List)) as KnownOp,
        ]);
      }
      expect(records.length, greaterThanOrEqualTo(4));
      expect(records.first.single.type, 'node.create'); // 'before'
      expect(records.last.single.type, 'node.create'); // 'after'
      final regs = records.sublist(1, records.length - 1);
      expect(regs.first.first.type, 'object.add');
      expect(regs.first.first.fields['type'], 7);
      var nFiles = 0;
      for (final r in regs) {
        final start = identical(r, regs.first) ? 1 : 0;
        expect((r.length - start).isEven, isTrue);
        for (var i = start; i < r.length; i += 2) {
          expect(r[i].type, 'object.add');
          expect(r[i].fields['in'], isNotNull);
          expect(r[i + 1].type, 'node.create');
          expect(r[i + 1].fields['object_id'], r[i].fields['object_id']);
          nFiles++;
        }
      }
      expect(nFiles, 1500);
      await a.settle();
      await b.settle();
      expect(
        b.engine.sql.one(
          'SELECT count(*) AS n FROM objects WHERE container IS NOT NULL '
          'AND state = 0',
        )!['n'],
        1500,
      );
    });

    test('the queued groups are sent however late, with a trusted clock or '
        'not (SYNC-4.5-h, SYNC-5.7-b)', () async {
      final t = transfers(a);
      queue(t, 3);
      await t.runAll();
      expect(a.engine.sql.select('SELECT * FROM pending_groups'), hasLength(1));
      advance(12 * 3600 + 60);
      fresh(a);
      await a.settle();
      expect(objects(a, type: 7), hasLength(1));
      expect(fileObject(a, 'f2.bin')['state'], 0);
      expect(a.engine.pendingOps(), isEmpty);
      expect(a.engine.pendingPartDeletions(), isEmpty);
      expect(t.pendingUploads(), isEmpty);
      expect(net.sentParts, hasLength(1));

      // An untrusted clock, far ahead or set back before the own send.
      var n = 1;
      for (final shift in [12 * 3600 + 60, -60]) {
        queue(t, 2, prefix: 's$shift', seed: 40 + 10 * n);
        await t.runAll();
        clockMs += shift * 1000;
        a.engine.sql.setLocal('fresh_msg', null);
        await a.settle();
        expect(objects(a, type: 7), hasLength(++n), reason: 'shift $shift');
        clockMs -= shift * 1000;
      }
    });

    test('a writer back after a crash between the container upload and its '
        'registration registers without uploading again, however '
        'late (SYNC-4.5-h)', () async {
      Future<void> crashAfterSend(FileTransfers t) async {
        setCrashHook((p) {
          if (p == 'container.sent') throw StateError('killed');
        });
        try {
          await t.runAll();
          fail('no crash');
        } on StateError {
          // killed
        } finally {
          setCrashHook(null);
        }
      }

      final t = transfers(a);
      queue(t, 3);
      await crashAfterSend(t);
      advance(3600);
      fresh(a);
      await transfers(a).runAll();
      await a.settle();
      expect(net.sentParts, hasLength(1));
      expect(objects(a, type: 7), hasLength(1));
      expect(fileObject(a, 'f0.bin')['state'], 0);

      queue(t, 3, prefix: 'l', seed: 20);
      await crashAfterSend(t);
      advance(12 * 3600 + 60);
      fresh(a);
      await transfers(a).runAll();
      await a.settle();
      expect(net.sentParts, hasLength(2));
      expect(objects(a, type: 7), hasLength(2));
      expect(t.pendingUploads(), isEmpty);
      expect(a.engine.pendingPartDeletions(), isEmpty);

      queue(t, 3, prefix: 'n', seed: 40);
      await crashAfterSend(t);
      clockMs += (12 * 3600 + 60) * 1000;
      a.engine.sql.setLocal('fresh_msg', null); // not trusted
      await transfers(a).runAll();
      await a.settle();
      expect(objects(a, type: 7), hasLength(3));
      expect(t.pendingUploads(), isEmpty);
    });

    test('without a fresh message (a restart after container.sent) and '
        'with the device clock 3 hours off the server, the files are '
        'registered: the 12 hours are measured from the own send (SYNC-4.5-h, '
        'SYNC-5.7-b; review A #108, important 1)', () async {
      clockMs = (net.clock + 3 * 3600) * 1000; // 3 hours ahead
      final t = transfers(a);
      // Registered in the same pass as the upload.
      queue(t, 3);
      await t.runAll();
      await a.settle();
      expect(objects(a, type: 7), hasLength(1));
      expect(fileObject(a, 'f2.bin')['state'], 0);

      // Killed after container.sent; the restart sees no fresh message.
      queue(t, 3, prefix: 'r', seed: 20);
      setCrashHook((p) {
        if (p == 'container.sent') throw StateError('killed');
      });
      try {
        await expectLater(t.runAll(), throwsStateError);
      } finally {
        setCrashHook(null);
      }
      a.engine.sql.setLocal('fresh_msg', null);
      clockMs += 2 * 3600 * 1000; // two hours later, still 3 hours off
      net.clock += 2 * 3600;
      expect(a.engine.clockTrusted(clockMs ~/ 1000), isFalse);
      await transfers(a).runAll();
      await a.settle();
      expect(net.sentParts, hasLength(2), reason: 'not sent again');
      expect(objects(a, type: 7), hasLength(2));
      for (var i = 0; i < 3; i++) {
        expect(fileObject(a, 'r$i.bin')['state'], 0, reason: 'r$i');
      }
      expect(a.engine.pendingOps(), isEmpty);
    });

    test('files already in objects (adopted) are dropped from a group with '
        'their node when it is sealed: no second node (SYNC-4.5-h, '
        'SYNC-10-e)', () async {
      final t = transfers(a);
      queue(t, 3);
      await t.runAll();
      final ops = a.engine.pendingOps();
      // B "adopts" the container and the first file with a node of its own
      // (as an integrity check would, by the directory).
      final adoptedNode = b.net.id();
      await b.run([
        ops[0],
        ops[1],
        op('node.create', {
          ...ops[2].fields,
          'node_id': adoptedNode,
          'name': 'adopted.bin',
        }),
      ]);
      await a.settle();
      await b.settle();
      final oid = ops[1].fields['object_id']! as Uint8List;
      expect(
        b.engine.sql.select('SELECT * FROM nodes WHERE object_id = ?', [oid]),
        hasLength(1),
      );
      expect(
        b.engine.sql.one(
          'SELECT count(*) AS n FROM objects WHERE container IS NOT NULL',
        )!['n'],
        3,
      );
      expect(fileObject(b, 'f1.bin')['state'], 0);
    });

    test('a restart between records sends the remaining groups, not the '
        'container again (SYNC-4.5-h)', () async {
      final t = transfers(a);
      queue(t, 1200, size: 20);
      await t.runAll();
      await a.pull();
      expect(a.push(), isTrue); // first record only
      // "Restart": a new FileTransfers over the same database.
      final t2 = transfers(a);
      await t2.runAll();
      await a.settle();
      expect(net.sentParts, hasLength(1));
      expect(
        a.engine.sql.one(
          'SELECT count(*) AS n FROM objects WHERE container IS NOT NULL',
        )!['n'],
        1200,
      );
      expect(
        a.engine.sql.one(
          'SELECT count(*) AS n FROM nodes WHERE kind = 2',
        )!['n'],
        1200,
      );
    });
  });

  test('a mirror copier that reaches a container between its records '
      'copies it: an incomplete container passes the filter (SYNC-12.1-e; '
      'review A #108, important 3)', () async {
    final t = transfers(a);
    final batch = t.newBatch();
    for (var i = 0; i < 1200; i++) {
      final key = 'p$i';
      files[key] = MemorySource(patternBytes(20, i + 1));
      // Documents first: the first record holds no photo.
      t.enqueueUpload(
        assetKey: key,
        name: '$key.${i < 1100 ? 'txt' : 'jpg'}',
        mime: i < 1100 ? 'text/plain' : 'image/jpeg',
        batch: batch,
      );
    }
    await t.runAll();
    await a.pull();
    expect(a.push(), isTrue); // first record only
    final mid = b.net.id();
    await b.run([
      MirrorCopier.setOp(
        mirrorId: mid,
        kind: MirrorKinds.disk,
        enabled: true,
        filter: const MirrorFilter(photosOnly: true),
      ),
    ]);
    await b.pull();
    final box = objects(b, type: 7).single;
    final registered = b.engine.sql.one(
      'SELECT count(*) AS n, max(mime) AS m FROM objects WHERE container = ?',
      [box['object_id']],
    )!;
    expect(registered['n'], lessThan(1200), reason: 'between the records');
    expect(registered['m'], 'text/plain');
    final copier = MirrorCopier(
      engine: b.engine,
      source: net,
      store: DiskMirrorStore(MemoryMirrorFileSystem(), source: net),
      mirrorId: mid,
    );
    await copier.run();
    final boxMsg = net.sentParts.single.$2;
    expect(
      b.engine.sql.one(
        'SELECT loc FROM mirror_entries WHERE mirror_id = ? AND orig_msg = ?',
        [mid, boxMsg],
      )!['loc'],
      isNotNull,
    );

    // The limit still holds for an incomplete container (adversary #108
    // recheck, N3).
    final small = b.net.id();
    await b.run([
      MirrorCopier.setOp(
        mirrorId: small,
        kind: MirrorKinds.disk,
        enabled: true,
        filter: const MirrorFilter(photosOnly: true, limit: 1000),
      ),
    ]);
    await b.pull();
    expect(
      b.engine.sql.one(
        'SELECT count(*) AS n FROM objects WHERE container = ?',
        [box['object_id']],
      )!['n'],
      lessThan(1200),
    );
    await MirrorCopier(
      engine: b.engine,
      source: net,
      store: DiskMirrorStore(MemoryMirrorFileSystem(), source: net),
      mirrorId: small,
    ).run();
    expect(
      b.engine.sql.one(
        'SELECT loc FROM mirror_entries WHERE mirror_id = ? AND orig_msg = ?',
        [small, boxMsg],
      )!['loc'],
      isNull,
    );

    // A complete container of documents only is still filtered out.
    queue(t, 3, prefix: 'd', seed: 90);
    await t.runAll();
    await a.settle();
    await b.pull();
    await copier.run();
    expect(net.sentParts, hasLength(2));
    expect(
      b.engine.sql.one(
        'SELECT loc FROM mirror_entries WHERE mirror_id = ? AND orig_msg = ?',
        [mid, net.sentParts[1].$2],
      )!['loc'],
      isNull,
    );
  });

  test('crash bench of the container upload: killed at any point, the '
      'restart registers every file once in one container, sends the '
      'container at most twice and deletes the copy that is not its part '
      '(SYNC-4.5-e, SYNC-4.5-h, SYNC-4.3-f)', () async {
    final points = await checkCrashPoints<SimDevice>(
      operations: ['container'],
      sources: [
        for (final f in Directory('lib').listSync(recursive: true))
          if (f is File && f.path.endsWith('.dart')) f.readAsStringSync(),
      ],
      setUp: () async {
        a.dispose();
        net = FlakyNet(seed: 7);
        clockMs = net.clock * 1000;
        a = SimDevice(net, 'A', nowMs: () => clockMs);
        await a.run([register(a)]);
        files = {};
        queue(transfers(a), 3);
      },
      run: (_) async {
        await transfers(a).runAll();
        await a.settle();
      },
      // In memory: a killed process leaves its database as it is.
      capture: () => a,
      check: (d, point) async {
        final t = transfers(d); // the restarted app
        await t.runAll();
        await d.settle();
        expect(t.pendingUploads(), isEmpty, reason: '$point');
        expect(d.engine.pendingOps(), isEmpty, reason: '$point');
        final box = objects(d, type: 7).single;
        for (var i = 0; i < 3; i++) {
          final f = fileObject(d, 'f$i.bin');
          expect(f['state'], 0, reason: '$point f$i');
          expect(f['container'], box['object_id'], reason: '$point f$i');
        }
        expect(
          d.engine.sql.one(
            'SELECT count(*) AS n FROM nodes WHERE kind = 2',
          )!['n'],
          3,
          reason: '$point',
        );
        expect(net.sentParts.length, lessThanOrEqualTo(2), reason: '$point');
        final part =
            (cborDecode(box['part_msg_ids']! as Uint8List)! as List).single;
        expect(d.engine.pendingPartDeletions(), [
          for (final (_, id) in net.sentParts)
            if (id != part) id,
        ], reason: '$point');
      },
    );
    expect(points, ['container.sending', 'container.sent']);
  });

  group('resuming the upload (SYNC-4.5-e)', () {
    test('a container whose send was reported failed is sent again with '
        'the same keys when nothing changed', () async {
      final t = transfers(a);
      queue(t, 3);
      net.failAfterPost = 1;
      await t.runAll();
      await t.runAll();
      await a.settle();
      expect(net.sentParts, hasLength(2));
      expect(net.sentParts[0].$1, net.sentParts[1].$1, reason: 'same object');
      expect(objects(a, type: 7), hasLength(1));
    });

    test('a changed source or a member removed from the queue builds the '
        'container with new keys for everything', () async {
      final t = transfers(a);
      final ids = queue(t, 3);
      net.failAfterPost = 1;
      await t.runAll();
      final firstOids = {
        for (final f
            in (cborDecode(
                      a.engine.sql.one(
                            'SELECT item FROM upload_queue WHERE item LIKE ?',
                            ['%'],
                          )!['item']!
                          as Uint8List,
                    )!
                    as Map)
                .keys)
          f,
      };
      expect(firstOids, isNotEmpty);
      files['f0'] = MemorySource(patternBytes(1000, 77)); // edited
      await t.runAll();
      await a.settle();
      expect(net.sentParts, hasLength(2));
      expect(net.sentParts[0].$1, isNot(net.sentParts[1].$1));
      expect(objects(a, type: 7), hasLength(1));
      expect(
        await (() async {
          final o = fileObject(a, 'f0.bin');
          final tb = transfers(a);
          final id = tb.enqueueDownload(
            nodeId:
                a.engine.sql.one(
                      "SELECT node_id FROM nodes WHERE name = 'f0.bin'",
                    )!['node_id']!
                    as Uint8List,
            destKey: 'x',
          );
          await tb.runDownload(id);
          return o['container'] != null ? sinks['x']!.bytes : null;
        })(),
        patternBytes(1000, 77),
      );

      // A member removed after a failed send: the rest goes with new keys.
      final more = queue(t, 3, prefix: 'r', seed: 60);
      net.failAfterPost = 1;
      await t.runAll();
      a.engine.sql.exec('DELETE FROM upload_queue WHERE id = ?', [more[0]]);
      await t.runAll();
      await a.settle();
      expect(objects(a, type: 7), hasLength(2));
      expect(
        a.engine.sql.select("SELECT * FROM nodes WHERE name = 'r0.bin'"),
        isEmpty,
      );
      expect(ids, hasLength(3));
    });
  });

  test('a rotation never takes a file in a container as a stand-alone '
      'object: its container is the unit, and the rotation does not '
      'complete while one has the old FK (CRYPTO-4.5-g)', () async {
    final t = transfers(a);
    queue(t, 3);
    await runAndSettle(a, t);
    files['solo'] = MemorySource(patternBytes(2000, 90));
    await t.runUpload(t.enqueueUpload(assetKey: 'solo', name: 'solo.bin'));
    await a.settle();
    net.masters[2] = net.bytes(32);
    a.enqueue([
      op('keys.rotate', {'new_version': 2, 'keys_hash': net.bytes(32)}),
    ]);
    await a.pull();
    expect(a.push(), isTrue);
    await a.pull();
    a.enterPassword();
    final r = Reencryptor(engine: a.engine, channel: net);
    final nested = {
      for (var i = 0; i < 3; i++)
        hexOf(fileObject(a, 'f$i.bin')['object_id']! as Uint8List),
    };
    expect(r.candidates().map(hexOf), [
      hexOf(fileObject(a, 'solo.bin')['object_id']! as Uint8List),
    ]);
    expect(r.skipped(), isEmpty);
    expect(r.containerCandidates(), hasLength(1));
    expect(r.status().remaining, 1 + nested.length);
    expect(r.status().complete, isFalse);
  });

  group('two passes at once (adversary #108, minor 7)', () {
    Future<void> twoPasses(
      FileTransfers first,
      FileTransfers second, {
      bool edit = true,
    }) async {
      queue(first, 3);
      Future<void>? other;
      net.beforeSend = () async {
        if (edit) files['f0'] = MemorySource(patternBytes(1000, 77));
        other = second.runAll();
        await other;
      };
      await first.runAll();
      await other;
      // The part the queued registration names is never queued for
      // deletion (adversary #108 recheck, N2).
      for (final o in a.engine.pendingOps()) {
        if (o.type != 'object.add' || o.fields['type'] != 7) continue;
        final parts = o.fields['parts']! as List;
        final msg = (parts.single as Map)['msg_id'];
        expect(a.engine.pendingPartDeletions(), isNot(contains(msg)));
      }
      await a.settle();
      await first.runAll();
      await a.settle();
      expect(objects(a, type: 7), hasLength(1));
      for (var i = 0; i < 3; i++) {
        expect(
          a.engine.sql.select('SELECT 1 FROM nodes WHERE name = ?', [
            'f$i.bin',
          ]),
          hasLength(1),
        );
        expect(fileObject(a, 'f$i.bin')['container'], isNotNull);
      }
      expect(first.pendingUploads(), isEmpty);
      // Every container sent but not registered is deleted.
      final box = hexOf(objects(a, type: 7).single['object_id']! as Uint8List);
      final pending = a.engine.pendingPartDeletions();
      for (final (name, msg) in net.sentParts) {
        if (parsePartFileName(name)!.$1 != box) {
          expect(pending, contains(msg), reason: name);
        }
      }
    }

    test('in one FileTransfers the second pass skips a container task in '
        'work: one container, one node per file', () async {
      final t = transfers(a);
      await twoPasses(t, t);
      expect(net.sentParts, hasLength(1));
    });

    test('in two FileTransfers over one profile the registration checks the '
        'task is still its own: one container registered, the other '
        'deleted', () async {
      await twoPasses(transfers(a), transfers(a));
    });

    test('in two FileTransfers with the same source both send the same '
        'container: the loser never abandons it; its second document is '
        'deleted once registered (adversary #108 recheck, N2)', () async {
      await twoPasses(transfers(a), transfers(a), edit: false);
      expect(net.sentParts, hasLength(2));
      expect(net.sentParts[0].$1, net.sentParts[1].$1, reason: 'same keys');
      final box = objects(a, type: 7).single;
      final part =
          (cborDecode(box['part_msg_ids']! as Uint8List)! as List).single;
      expect(a.engine.pendingPartDeletions(), [
        for (final (_, id) in net.sentParts)
          if (id != part) id,
      ]);
      expect(a.engine.sql.select('SELECT * FROM own_uploads'), isEmpty);
    });
  });

  group('deletions', () {
    test('the own-deletions queue never deletes a message of an object in '
        'objects in state 0, 1, 2 or 4 (SYNC-4.3-f)', () async {
      final t = transfers(a);
      files['x'] = MemorySource(patternBytes(5000, 3));
      await t.runUpload(t.enqueueUpload(assetKey: 'x', name: 'x.bin'));
      await a.settle();
      final o = fileObject(a, 'x.bin');
      final msg =
          (cborDecode(o['part_msg_ids']! as Uint8List)! as List).single as int;
      a.engine.queuePartDeletions([msg]);
      expect(a.engine.pendingPartDeletions(), isEmpty);
    });

    for (final readBetween in [false, true]) {
      test('a container abandoned for new keys after a send that arrived '
          'is deleted when read (SYNC-4.3-e, SYNC-4.5-e; read '
          '${readBetween ? 'before' : 'after'} the new keys)', () async {
        final t = transfers(a);
        queue(t, 3);
        net.failAfterPost = 1;
        await t.runAll();
        if (readBetween) await a.pull();
        files['f0'] = MemorySource(patternBytes(1000, 77)); // edited
        await t.runAll();
        await a.settle();
        expect(net.sentParts, hasLength(2));
        final pending = a.engine.pendingPartDeletions();
        expect(pending, contains(net.sentParts[0].$2));
        expect(pending, isNot(contains(net.sentParts[1].$2)));
        // B never adopts it: A deletes it first, and A does not adopt its
        // own part (SYNC-10-b).
        expect(
          a.engine.sql.exists('SELECT 1 FROM own_parts WHERE msg_id = ?', [
            net.sentParts[0].$2,
          ]),
          isTrue,
        );
      });
    }

    test('a document someone else named after an own upload is not taken '
        'for ours: not in own_parts, never deleted or re-sealed (adversary '
        '#108 recheck, N4)', () async {
      final t = transfers(a);
      queue(t, 3);
      net.failAfterPost = 1;
      await t.runAll();
      final name = net.sentParts.single.$1;
      final planted = [
        net.post(null, fileName: name, bytes: Uint8List(64)),
        net.post(null, fileName: name, caption: 'x', bytes: Uint8List(64)),
      ];
      files['f0'] = MemorySource(patternBytes(1000, 77)); // edited
      await t.runAll();
      await a.settle();
      final ownParts = [
        for (final r in a.engine.sql.select('SELECT msg_id FROM own_parts'))
          r['msg_id'],
      ];
      expect(ownParts, contains(net.sentParts[0].$2));
      final pending = a.engine.pendingPartDeletions();
      expect(pending, contains(net.sentParts[0].$2));
      for (final id in planted) {
        expect(ownParts, isNot(contains(id)));
        expect(pending, isNot(contains(id)));
      }
    });

    test('a container sent again with the same keys after a send that '
        'arrived leaves no second document: it is deleted once the '
        'container is registered (SYNC-4.3-f)', () async {
      final t = transfers(a);
      queue(t, 3);
      net.failAfterPost = 1;
      await t.runAll();
      await t.runAll();
      await a.settle();
      expect(net.sentParts, hasLength(2));
      expect(net.sentParts[0].$1, net.sentParts[1].$1);
      final box = objects(a, type: 7).single;
      expect(
        (cborDecode(box['part_msg_ids']! as Uint8List)! as List).single,
        net.sentParts[1].$2,
      );
      expect(a.engine.pendingPartDeletions(), [net.sentParts[0].$2]);
      expect(
        a.engine.sql.select('SELECT * FROM own_uploads'),
        isEmpty,
        reason: 'a registered object is no longer watched',
      );
    });

    test('killed before the send (container.sending) or after it arrived '
        'but before its message id is kept: the restart sends the same '
        'bytes, and the second document is deleted once registered '
        '(SYNC-4.3-e, SYNC-4.3-f; review A #108, minor 4)', () async {
      final t = transfers(a);
      queue(t, 3);
      setCrashHook((p) {
        if (p == 'container.sending') throw StateError('killed');
      });
      try {
        await expectLater(t.runAll(), throwsStateError);
      } finally {
        setCrashHook(null);
      }
      expect(net.sentParts, isEmpty);
      await transfers(a).runAll();
      await a.settle();
      expect(net.sentParts, hasLength(1));
      expect(objects(a, type: 7), hasLength(1));
      expect(a.engine.pendingPartDeletions(), isEmpty);

      queue(t, 3, prefix: 'k', seed: 50);
      net.killAfterPost = true;
      await expectLater(t.runAll(), throwsStateError);
      expect(net.sentParts, hasLength(2));
      await transfers(a).runAll();
      await a.settle();
      expect(net.sentParts, hasLength(3));
      expect(net.sentParts[1].$1, net.sentParts[2].$1, reason: 'same keys');
      expect(
        await net.downloadDocument(net.sentParts[1].$2),
        await net.downloadDocument(net.sentParts[2].$2),
        reason: 'the same bytes',
      );
      expect(objects(a, type: 7), hasLength(2));
      expect(a.engine.pendingPartDeletions(), [net.sentParts[1].$2]);
    });

    test('a stand-alone part: a send that arrived is deleted when the '
        'object starts over, and a repeated one once registered '
        '(SYNC-4.3-e, SYNC-4.3-f)', () async {
      final t = transfers(a);
      files['x'] = MemorySource(patternBytes(5000, 3));
      final id = t.enqueueUpload(assetKey: 'x', name: 'x.bin');
      net.failAfterPost = 1;
      await t.runAll();
      files['x'] = MemorySource(patternBytes(6000, 4)); // edited
      net.failAfterPost = 1;
      await t.runAll();
      await t.runAll();
      await a.settle();
      expect(net.sentParts, hasLength(3));
      expect(net.sentParts[1].$1, net.sentParts[2].$1);
      final o = fileObject(a, 'x.bin');
      expect(
        (cborDecode(o['part_msg_ids']! as Uint8List)! as List).single,
        net.sentParts[2].$2,
      );
      expect(a.engine.pendingPartDeletions(), [
        net.sentParts[0].$2,
        net.sentParts[1].$2,
      ]);
      expect(id, isPositive);
    });

    test('recovery by captions never registers an abandoned container: '
        'no second node with the old content, its message is queued for '
        'own deletion (SYNC-10-b, SYNC-6.5-b; review A #108, important '
        '2)', () async {
      final t = transfers(a);
      queue(t, 3);
      net.failAfterPost = 1;
      await t.runAll();
      files['f0'] = MemorySource(patternBytes(1000, 77)); // edited
      await t.runAll();
      await a.settle();
      expect(net.sentParts, hasLength(2));
      final old = net.sentParts[0].$2;
      // As if the own deletion had not been queued yet.
      a.engine.sql.exec('DELETE FROM part_deletions');
      expect(await Recovery(engine: a.engine, channel: net).fromCaptions(), 0);
      await a.settle();
      expect(objects(a, type: 7), hasLength(1));
      expect(
        a.engine.sql.one(
          'SELECT count(*) AS n FROM nodes WHERE kind = 2',
        )!['n'],
        3,
      );
      expect(a.engine.pendingPartDeletions(), [old]);
      // The integrity check (SYNC-10-b) after 24 hours: the same.
      advance(25 * 3600);
      expect(
        await Recovery(
          engine: a.engine,
          channel: net,
        ).adoptOrphans(clockMs ~/ 1000),
        0,
      );
    });

    test('an abandoned stand-alone part is never adopted or recovered; its '
        'message is queued for own deletion (SYNC-10-b; review A #108, '
        'important 2)', () async {
      final t = transfers(a);
      files['x'] = MemorySource(patternBytes(5000, 3));
      t.enqueueUpload(assetKey: 'x', name: 'x.bin');
      net.failAfterPost = 1;
      await t.runAll();
      files['x'] = MemorySource(patternBytes(6000, 4)); // edited
      await t.runAll();
      await a.settle();
      expect(net.sentParts, hasLength(2));
      final old = net.sentParts[0].$2;
      a.engine.sql.exec('DELETE FROM part_deletions');
      a.engine.sql.exec('DELETE FROM own_parts');
      advance(25 * 3600);
      final r = Recovery(engine: a.engine, channel: net);
      expect(await r.adoptOrphans(clockMs ~/ 1000), 0);
      expect(a.engine.pendingPartDeletions(), [old]);
      a.engine.sql.exec('DELETE FROM part_deletions');
      expect(await r.fromCaptions(), 0);
      await a.settle();
      expect(
        a.engine.sql.select('SELECT * FROM nodes WHERE kind = 2'),
        hasLength(1),
      );
      expect(a.engine.pendingPartDeletions(), [old]);
    });

    test('an own upload begun but not abandoned is not an orphan '
        '(own_uploads, SYNC-10-b)', () async {
      final t = transfers(a);
      files['x'] = MemorySource(patternBytes(5000, 3));
      t.enqueueUpload(assetKey: 'x', name: 'x.bin');
      net.failAfterPost = 1;
      await t.runAll();
      await a.settle();
      a.engine.sql.exec('DELETE FROM own_parts'); // not read yet
      advance(25 * 3600);
      expect(
        await Recovery(
          engine: a.engine,
          channel: net,
        ).adoptOrphans(clockMs ~/ 1000),
        0,
      );
      expect(a.engine.pendingPartDeletions(), isEmpty);
    });

    test('own object.gc of a file in a container queues no deletions; the '
        'container message stays (SYNC-7.2-d)', () async {
      final t = transfers(a);
      queue(t, 3);
      await runAndSettle(a, t);
      final f = fileObject(a, 'f0.bin');
      final node =
          a.engine.sql.one(
                "SELECT node_id FROM nodes WHERE name = 'f0.bin'",
              )!['node_id']!
              as Uint8List;
      await a.run([
        op('node.purge', {'node_id': node}),
      ]);
      await a.run([
        op('object.gc', {'object_id': f['object_id']}),
      ]);
      expect(fileObject(a, 'f1.bin')['state'], 0);
      expect(
        a.engine.sql.one('SELECT state FROM objects WHERE object_id = ?', [
          f['object_id'],
        ])!['state'],
        3,
      );
      expect(a.engine.pendingPartDeletions(), isEmpty);
    });
  });

  test('without a given path the directory keeps the full path from the '
      'folders, and the 4096-byte limit applies to it (CRYPTO_SPEC.md 5.7, '
      'adversary #108, minor 6)', () async {
    final t = transfers(a);
    final docs = net.id(), sub = net.id();
    // 18 folders of 240 bytes: a path over 4096 bytes.
    final chain = [for (var i = 0; i < 18; i++) net.id()];
    await a.run([
      folder(docs, null, 'Документы'),
      folder(sub, docs, 'Отчёты'),
      for (var i = 0; i < 18; i++)
        folder(chain[i], i == 0 ? null : chain[i - 1], '$i'.padLeft(240, 'x')),
    ]);
    queue(t, 2, parent: sub);
    queue(t, 2, parent: chain.last, prefix: 'g', seed: 50);
    await runAndSettle(a, t);
    final box = objects(a, type: 7).single;
    final dir = await readContainerIndex(
      crypto,
      source: ChannelPartSource(net, [
        ((cborDecode(box['part_msg_ids']! as Uint8List)! as List).single
            as int),
      ]),
      containerObjectId: box['object_id']! as Uint8List,
      containerFk: crypto.secureCopy(box['fk']! as Uint8List),
      containerSize: box['size']! as int,
    );
    expect(dir.directory.entries.map((e) => e.path).toSet(), {
      'Документы/Отчёты/f0.bin',
      'Документы/Отчёты/f1.bin',
    });
    // 18 × 241 + 6 bytes: over 4096, uploaded on their own.
    expect(fileObject(a, 'g0.bin')['container'], isNull);
    expect(fileObject(a, 'g1.bin')['container'], isNull);
  });

  test('a path over 4096 bytes is checked in UTF-8 bytes, not characters '
      '(CRYPTO_SPEC.md 5.7)', () async {
    final t = transfers(a);
    // 1366 three-byte characters: 4098 bytes, 1366 characters.
    queue(t, 3, path: (i) => '${'ж' * 2049}$i');
    await runAndSettle(a, t);
    expect(utf8.encode('${'ж' * 2049}0').length, greaterThan(4096));
    expect(objects(a, type: 7), isEmpty);
  });

  group('several files of one container (SYNC-4.5-d, CRYPTO-5.3-c)', () {
    const count = 8;
    const size = 900000;
    late FileTransfers tb;
    late TransferScheduler scheduler;
    late Map<String, Object?> box;
    late int length;

    late LocalSink Function(String key) sinkOf;

    setUp(() async {
      final t = transfers(a);
      queue(t, count, size: size);
      sinkOf = (k) => sinks.putIfAbsent(k, MemorySink.new);
      await runAndSettle(a, t);
      await b.settle();
      box = objects(b, type: 7).single;
      length = containerPartLength(box['size']! as int);
      scheduler = TransferScheduler(
        nowMs: () => clockMs,
        sleep: (d) async => clockMs += d.inMilliseconds,
      );
      tb = FileTransfers(
        engine: b.engine,
        backend: net,
        scheduler: scheduler,
        sources: (k) => null,
        sinks: (k, {required resumeAt}) async => sinkOf(k),
        nowMs: () => clockMs,
      );
      net.bytesRead = 0;
    });

    void download(
      int i, [
      TransferPriority priority = TransferPriority.interactive,
    ]) => tb.enqueueDownload(
      nodeId:
          b.engine.sql.one('SELECT node_id FROM nodes WHERE name = ?', [
                'f$i.bin',
              ])!['node_id']!
              as Uint8List,
      destKey: '$i',
      priority: priority,
    );

    void expectFile(int i) {
      expect(sinks['$i']?.finished, isTrue, reason: 'file $i');
      expect(sinks['$i']!.bytes, patternBytes(size, 1 + i), reason: 'file $i');
    }

    int boxMessage() =>
        (cborDecode(box['part_msg_ids']! as Uint8List)! as List).single as int;

    test('are read by one download of the whole container', () async {
      for (var i = 0; i < count; i++) {
        download(i);
      }
      expect(await tb.runAll(), count);
      for (var i = 0; i < count; i++) {
        expectFile(i);
      }
      expect(net.bytesRead, length);
      expect(tb.trafficSince(1).values.single, length);
      expect(tb.pendingDownloads(), isEmpty);
    });

    test('that cover less than half of it are read by ranges', () async {
      download(0);
      download(1);
      expect(await tb.runAll(), 2);
      expectFile(0);
      expectFile(1);
      expect(net.bytesRead, lessThan(length ~/ 2));
    });

    test(
      'a file held for Wi-Fi does not count and is not downloaded',
      () async {
        scheduler.setNetwork(NetworkType.mobile);
        download(0);
        for (var i = 1; i < count; i++) {
          download(i, TransferPriority.backup);
        }
        expect(await tb.runAll(), 1);
        expectFile(0);
        expect(net.bytesRead, lessThan(length ~/ 2));
        expect(tb.pendingDownloads(), hasLength(count - 1));
      },
    );

    /// Runs the queue while every slot is taken; [meanwhile] happens before
    /// a slot is free.
    Future<int> runAfter(void Function() meanwhile) async {
      final gates = [
        for (var i = 0; i < scheduler.policy.parallel; i++) Completer<void>(),
      ];
      final busy = [
        for (final g in gates)
          scheduler.run(TransferPriority.interactive, () => g.future),
      ];
      final run = tb.runAll();
      await pumpEventQueue();
      expect(net.bytesRead, 0);
      meanwhile();
      for (final g in gates) {
        g.complete();
      }
      await Future.wait(busy);
      return run;
    }

    test('files for Wi-Fi only wait when the network changed before the task '
        'got a slot', () async {
      scheduler.setNetwork(NetworkType.wifi);
      download(0);
      for (var i = 1; i < count; i++) {
        download(i, TransferPriority.backup);
      }
      final run = runAfter(() => scheduler.setNetwork(NetworkType.mobile));
      await pumpEventQueue(times: 200);
      expectFile(0);
      expect(sinks.keys, ['0']);
      expect(net.bytesRead, lessThan(length ~/ 2));
      expect(tb.pendingDownloads(), hasLength(count - 1));
      scheduler.setNetwork(NetworkType.wifi);
      expect(await run, count);
    });

    test('the task stops between segments when Wi-Fi is lost', () async {
      scheduler.setNetwork(NetworkType.wifi);
      for (var i = 0; i < count; i++) {
        download(i, TransferPriority.backup);
      }
      var reads = 0;
      net.onDownload = (_, bytes) {
        if (++reads == 3) scheduler.setNetwork(NetworkType.mobile);
        return bytes;
      };
      expect(await tb.runAll(), 0);
      expect(reads, 3);
      expect(tb.pendingDownloads(), hasLength(count));
      scheduler.setNetwork(NetworkType.wifi);
      expect(await tb.runAll(), count);
    });

    test(
      'files that left the queue while the task waited do not count',
      () async {
        for (var i = 0; i < count; i++) {
          download(i);
        }
        final ids = tb.pendingDownloads();
        expect(
          await runAfter(() {
            for (final id in ids.skip(1)) {
              b.engine.sql.exec('DELETE FROM download_queue WHERE id = ?', [
                id,
              ]);
            }
          }),
          1,
        );
        expectFile(0);
        expect(net.bytesRead, lessThan(length ~/ 2));
      },
    );

    test('the threshold is half of the segments', () async {
      final total = (length - 96 + (1 << 20)) ~/ ((1 << 20) + 16);
      final covered = <int>{};
      var n = 0;
      // The files in the order of the container, up to half of it.
      while (covered.length * 2 < total) {
        final o = fileObject(b, 'f$n.bin');
        final off = o['container_off']! as int;
        final last = off + (o['container_len']! as int) - 1;
        for (var s = off >> 20; s <= last >> 20; s++) {
          covered.add(s);
        }
        download(n++);
      }
      expect(covered.length * 3 < total * 2, isTrue);
      expect(await tb.runAll(), n);
      expect(net.bytesRead, length);

      net.bytesRead = 0;
      for (var i = 0; i < n - 1; i++) {
        download(i);
      }
      expect(await tb.runAll(), n - 1);
      expect(net.bytesRead, isNot(length));
    });

    test('a file with another priority is not in the task: a tapped file does '
        'not wait for the container', () async {
      scheduler
        ..setNetwork(NetworkType.wifi)
        ..setPolicy(const TransferPolicy(maxParallel: 1));
      for (var i = 1; i < count; i++) {
        download(i, TransferPriority.backup);
      }
      download(0);
      int? readBefore;
      sinkOf = (k) {
        if (k == '0') readBefore = net.bytesRead;
        return sinks.putIfAbsent(k, MemorySink.new);
      };
      expect(await tb.runAll(), count);
      expect(readBefore, lessThan(length ~/ 2));
      expect(net.bytesRead, readBefore! + length);
    });

    test('the download speed limit holds', () async {
      scheduler.setPolicy(
        const TransferPolicy(downloadBytesPerSecond: 1000000),
      );
      for (var i = 0; i < count; i++) {
        download(i);
      }
      final from = clockMs;
      expect(await tb.runAll(), count);
      expect(clockMs - from, greaterThanOrEqualTo(length ~/ 1000));
    });

    test('a container with another part_hash is dropped and reported; its '
        'intact files are read by range, now and in the next runs', () async {
      final part = Uint8List.fromList(net.documents[boxMessage()]!);
      part[part.length - 1] ^= 1; // in the last segment
      net.documents[boxMessage()] = part;
      final intact = [
        for (var i = 0; i < count; i++)
          if (() {
            final o = fileObject(b, 'f$i.bin');
            final end =
                (o['container_off']! as int) + (o['container_len']! as int);
            return (end - 1) >> 20 < (box['size']! as int) >> 20;
          }())
            i,
      ];
      expect(intact.length, inExclusiveRange(1, count));
      for (var i = 0; i < count; i++) {
        download(i);
      }
      await expectLater(
        tb.runAll(),
        throwsA(
          isA<IntegrityException>().having(
            (e) => e.message,
            'message',
            contains('part_hash'),
          ),
        ),
      );
      intact.forEach(expectFile);
      expect(sinks, hasLength(intact.length));
      expect(tb.pendingDownloads(), hasLength(count - intact.length));

      // The whole container is not downloaded again.
      sinks.clear();
      intact.forEach(download);
      final reads = <int>[];
      net.onDownload = (_, bytes) {
        reads.add(bytes.length);
        return bytes;
      };
      await expectLater(tb.runAll(), throwsA(isA<AuthenticationException>()));
      intact.forEach(expectFile);
      // Each range read starts with the part header.
      expect(reads.where((n) => n == 96), hasLength(count));
    });

    test('files for Wi-Fi only stay queued when Wi-Fi is lost while the files '
        'of a damaged container are read by range', () async {
      final part = Uint8List.fromList(net.documents[boxMessage()]!);
      part[part.length - 1] ^= 1; // in the last segment
      net.documents[boxMessage()] = part;
      scheduler.setNetwork(NetworkType.wifi);
      for (var i = 0; i < count; i++) {
        download(i, TransferPriority.backup);
      }
      final normal = sinkOf;
      sinkOf = (k) {
        scheduler.setNetwork(NetworkType.mobile);
        return normal(k);
      };
      await expectLater(tb.runAll(), throwsA(isA<IntegrityException>()));
      expect(sinks, hasLength(1));
      expect(tb.pendingDownloads(), hasLength(count - 1));
    });

    test('a run that read nothing does not keep the next one from reading the '
        'whole container', () async {
      for (var i = 0; i < count; i++) {
        download(i);
      }
      net.onDownload = (_, bytes) => throw const ChannelNotFound('offline');
      expect(await tb.runAll(), 0);
      net
        ..onDownload = null
        ..bytesRead = 0;
      expect(await tb.runAll(), count);
      expect(net.bytesRead, length);
    });

    test('runs that break off too early for the whole container still get '
        'its files', () async {
      for (var i = 0; i < count; i++) {
        download(i);
      }
      for (var r = 0; r < 12 && tb.pendingDownloads().isNotEmpty; r++) {
        var reads = 0;
        net.onDownload = (_, bytes) {
          if (++reads > 5) throw const ChannelNotFound('cut');
          return bytes;
        };
        await tb.runAll();
      }
      for (var i = 0; i < count; i++) {
        expectFile(i);
      }
    });

    test('one file that does not open does not stop the others', () async {
      b.engine.sql.exec('UPDATE objects SET fk = ? WHERE object_id = ?', [
        Uint8List(32),
        fileObject(b, 'f2.bin')['object_id'],
      ]);
      for (var i = 0; i < count; i++) {
        download(i);
      }
      await expectLater(tb.runAll(), throwsA(isA<WrongKeyException>()));
      for (var i = 0; i < count; i++) {
        if (i != 2) expectFile(i);
      }
      expect(sinks['2'], isNull);
      expect(tb.pendingDownloads(), hasLength(1));
    });

    test('a download that broke off starts again; files already written are '
        'not downloaded twice', () async {
      for (var i = 0; i < count; i++) {
        download(i);
      }
      var reads = 0;
      net.onDownload = (_, bytes) {
        if (++reads == 3) throw const ChannelNotFound('lost');
        return bytes;
      };
      expect(await tb.runAll(), 0);
      expect(tb.pendingDownloads(), hasLength(count));
      net.onDownload = null;

      final full = _FullDisk();
      final normal = sinkOf;
      sinkOf = (k) => k == '5' ? full : normal(k);
      await expectLater(tb.runAll(), throwsStateError);
      expect(tb.pendingDownloads(), hasLength(1));
      expect(full.closed, isTrue);
      sinkOf = normal;
      net.bytesRead = 0;
      expect(await tb.runAll(), 1);
      for (var i = 0; i < count; i++) {
        expectFile(i);
      }
      expect(net.bytesRead, lessThan(length ~/ 2));
    });
  });
}

final class _FullDisk implements LocalSink {
  bool closed = false;
  @override
  Future<void> write(int offset, List<int> bytes) async =>
      throw StateError('disk full');
  @override
  Future<void> finish(int length) async {}
  @override
  Future<void> close() async => closed = true;
}
