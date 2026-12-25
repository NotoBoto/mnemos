// Containers whose writer is gone before (or between) the registration
// records (INDEX_SYNC_SPEC.md 10, SYNC-10-e): adoption by the directory,
// what comes back and what does not, and the marks of a missing container.
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_core/src/crypto/bytes.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

void main() {
  setUpAll(initCrypto);

  late SimNet net;
  late SimDevice a, b;
  late FileTransfers t;
  late Map<String, LocalSource> files;
  var clockMs = 0;

  FileTransfers transfers(SimDevice d) => FileTransfers(
    engine: d.engine,
    backend: net,
    scheduler: TransferScheduler(
      policy: const TransferPolicy(backupWifiOnly: false),
      nowMs: () => clockMs,
      sleep: (d) async => clockMs += d.inMilliseconds,
    ),
    sources: (k) => files[k],
    sinks: (k, {required resumeAt}) async => MemorySink(),
    nowMs: () => clockMs,
  );

  setUp(() async {
    net = SimNet(seed: 21);
    clockMs = net.clock * 1000;
    files = {};
    a = SimDevice(net, 'A', nowMs: () => clockMs);
    b = SimDevice(net, 'B', nowMs: () => clockMs);
    t = transfers(a);
    await a.run([register(a)]);
    await b.run([register(b)]);
    await a.pull();
  });

  tearDown(() {
    a.dispose();
    b.dispose();
  });

  List<Map<String, Object?>> rows(
    SimDevice d,
    String sql, [
    List<Object?> args = const [],
  ]) => d.engine.sql.select(sql, args).toList();

  void later(int hours) {
    clockMs += hours * 3600 * 1000;
    net.clock += hours * 3600;
  }

  /// A sends the files `f0.bin`… ([seeds]: the content) as one container and
  /// is gone before the registration. Returns their objects in that order.
  Future<List<Uint8List>> orphan(
    List<int> seeds, {
    List<String?>? paths,
  }) async {
    final batch = t.newBatch();
    for (final (i, s) in seeds.indexed) {
      files['f$s$i'] = MemorySource(patternBytes(1000, s));
      t.enqueueUpload(
        assetKey: 'f$s$i',
        name: 'f$i.bin',
        path: paths?[i],
        batch: batch,
      );
    }
    await t.runAll();
    return [
      for (final o in a.engine.pendingOps())
        if (o.type == 'object.add' && o.has('in')) o.id('object_id'),
    ];
  }

  Uint8List boxOf(SimDevice d) =>
      rows(d, 'SELECT container FROM pending_groups').first['container']!
          as Uint8List;

  /// The next integrity check of [d]; its operations are applied by it.
  Future<int> check(SimDevice d) async {
    await d.pull();
    final n = await Recovery(
      engine: d.engine,
      channel: net,
    ).adoptOrphans(clockMs ~/ 1000);
    await d.settle();
    return n;
  }

  Future<void> both() async {
    for (var i = 0; i < 3; i++) {
      await a.settle();
      await b.settle();
    }
    await a.pull();
    expect(a.stopped, isNull);
    expect(b.stopped, isNull);
    expect(a.hash, b.hash);
  }

  int? state(Uint8List o) =>
      b.engine.sql.one('SELECT state FROM objects WHERE object_id = ?', [
            o,
          ])?['state']
          as int?;

  Set<String> names(SimDevice d) => {
    for (final r in rows(
      d,
      'SELECT name FROM nodes WHERE kind = 2 AND purged = 0',
    ))
      r['name']! as String,
  };

  Uint8List nodeNamed(SimDevice d, String name) =>
      rows(d, 'SELECT node_id FROM nodes WHERE kind = 2 AND name = ?', [
            name,
          ]).single['node_id']!
          as Uint8List;

  /// B has the content [seed] as a stand-alone file.
  Future<Uint8List> uploadB(int seed, String name, {Uint8List? parent}) async {
    files['b$name'] = MemorySource(patternBytes(1000, seed));
    final tb = transfers(b)
      ..enqueueUpload(assetKey: 'b$name', name: name, parentId: parent);
    await tb.runAll();
    await b.settle();
    return nodeNamed(b, name);
  }

  test('SYNC-10-e, item 4: an orphan older than 24 hours is adopted by its '
      'directory, each file with its node in one record; the writer that '
      'returns loses neither a file nor an edit', () async {
    final ids = await orphan([1, 2, 3]);
    final own = a.engine
        .pendingOps()
        .firstWhere((o) => o.fields['name'] == 'f0.bin')
        .id('node_id');
    a.engine.enqueue([
      op('node.rename', {'node_id': own, 'name': 'edited.bin'}),
    ], nowMs: clockMs);
    later(23);
    expect(await check(b), 0, reason: 'younger than 24 hours');
    later(2);
    await Recovery(
      engine: b.engine,
      channel: net,
    ).adoptOrphans(clockMs ~/ 1000);
    final groups = rows(b, 'SELECT grp, op FROM pending_ops ORDER BY local_id');
    expect(groups.map((r) => r['grp']).toSet(), hasLength(1));
    expect(groups.first['grp'], isNotNull);
    await b.settle();
    expect(names(b), {'f0.bin', 'f1.bin', 'f2.bin'});
    expect(ids.map(state), everyElement(0));
    await both();
    expect(names(b), {'edited.bin', 'f1.bin', 'f2.bin'});
    expect(await check(b), 0);
    expect(names(b), hasLength(3));
  });

  test('SYNC-10-e: many files split into records, never a file from its '
      'node', () async {
    await orphan([for (var i = 0; i < 1500; i++) i % 250]);
    later(25);
    await b.pull();
    await Recovery(
      engine: b.engine,
      channel: net,
    ).adoptOrphans(clockMs ~/ 1000);
    final groups = <int, List<KnownOp>>{};
    for (final r in rows(b, 'SELECT grp, op FROM pending_ops')) {
      (groups[r['grp']! as int] ??= []).add(
        Op.fromCbor(cborDecode(r['op']! as Uint8List)) as KnownOp,
      );
    }
    expect(groups.length, greaterThan(1));
    for (final g in groups.values) {
      expect(SyncEngine.fitsOneRecord(g), isTrue);
      final adds = {
        for (final o in g)
          if (o.type == 'object.add' && o.has('in')) hexOf(o.id('object_id')),
      };
      expect({
        for (final o in g)
          if (o.type == 'node.create') hexOf(o.id('object_id')),
      }, adds);
    }
  });

  test('SYNC-10-e: a caption of an older key version is enough', () async {
    final ids = await orphan([1, 2]);
    await b.pull();
    net.masters[2] = net.bytes(32);
    await b.run([
      op('keys.rotate', {'new_version': 2, 'keys_hash': net.bytes(32)}),
    ]);
    b.enterPassword();
    await b.pull();
    expect(b.engine.keyVersion, 2);
    later(25);
    expect(await check(b), 2);
    expect(ids.map(state), everyElement(0));
  });

  test('SYNC-10-e, item 1: a known container gets its missing files, not one '
      'that was collected', () async {
    final ids = await orphan([1, 2, 3]);
    final ops = a.engine.pendingOps();
    // The writer was gone after a record with f0 only.
    await b.run([
      for (final o in ops)
        if (!o.has('in') && o.type == 'object.add' ||
            o.has('object_id') && bytesEqual(o.id('object_id'), ids[0]))
          o,
    ]);
    final f0 = nodeNamed(b, 'f0.bin');
    await b.run([
      op('node.purge', {'node_id': f0}),
      op('object.gc', {'object_id': ids[0]}),
    ]);
    expect(state(ids[0]), 3);
    expect(rows(b, 'SELECT state FROM objects WHERE type = 7').single, {
      'state': 2,
    });
    later(25);
    expect(await check(b), 2);
    expect(names(b), {'f1.bin', 'f2.bin'});
    expect(ids.map(state), [3, 0, 0]);
    expect(await check(b), 0);
    expect(
      b.engine.sql.local('whole_containers'),
      hasLength(1),
      reason: 'not read again',
    );
  });

  group('SYNC-10-e, item 2: a deleted file stays deleted,', () {
    test('deleted after the message of the orphan', () async {
      final f = await uploadB(1, 'other.bin');
      final ids = await orphan([1, 2]);
      await b.run([
        op('node.purge', {'node_id': f}),
      ]);
      later(25);
      expect(await check(b), 1);
      expect(names(b), {'f1.bin'});
      expect(state(ids[0]), 2, reason: 'registered without a node');
      expect(await check(b), 0);
      expect(names(b), {'f1.bin'});
    });

    for (final rotated in [false, true]) {
      test(
        'deleted before it, ${rotated ? 'and a key change' : 'without a '
                  'key change: a new upload, it comes back'}',
        () async {
          final f = await uploadB(1, 'other.bin');
          await b.run([
            op('node.purge', {'node_id': f}),
          ]);
          net.clock += 5;
          if (rotated) {
            net.masters[2] = net.bytes(32);
            await b.run([
              op('keys.rotate', {'new_version': 2, 'keys_hash': net.bytes(32)}),
            ]);
            b.enterPassword();
            await b.pull();
          }
          await orphan([1, 2]);
          later(25);
          expect(await check(b), rotated ? 1 : 2);
          expect(names(b), {'f1.bin', if (!rotated) 'f0.bin'});
        },
      );
    }

    test('but an object without a file is no deleted file: the same content '
        'at another path comes back', () async {
      await uploadB(1, 'f0.bin');
      await orphan([1, 2]);
      await orphan([1, 3], paths: ['dir/x.bin', 'dir/y.bin']);
      later(25);
      // The newest first: x.bin, y.bin; f0.bin is there already.
      expect(await check(b), 3);
      expect(names(b), {'f0.bin', 'f1.bin', 'x.bin', 'y.bin'});
    });
  });

  group('SYNC-10-e, item 3: the content is alive,', () {
    test('at the same path: no second file, not after a rename either; at '
        'another path: a file of its own', () async {
      final f = await uploadB(1, 'f0.bin');
      final ids = await orphan([1, 1], paths: ['F0.bin', 'dir/copy.bin']);
      later(25);
      expect(await check(b), 1);
      expect(names(b), {'f0.bin', 'copy.bin'});
      expect(ids.map(state), [2, 0]);
      await b.run([
        op('node.rename', {'node_id': f, 'name': 'renamed.bin'}),
        op('node.purge', {'node_id': nodeNamed(b, 'copy.bin')}),
      ]);
      expect(await check(b), 0);
      expect(names(b), {'renamed.bin'});
    });

    test('as an older version of the file at that path', () async {
      final f = await uploadB(1, 'f0.bin');
      final old = rows(b, 'SELECT object_id FROM nodes WHERE node_id = ?', [
        f,
      ]).single['object_id'];
      await orphan([1, 2]);
      final now = objectAdd(net, net.id());
      await b.run([
        now,
        op('node.version', {
          'node_id': f,
          'object_id': now.id('object_id'),
          'base_object_id': old,
          'modified_at': 0,
        }),
      ]);
      later(25);
      expect(await check(b), 1);
      expect(names(b), {'f0.bin', 'f1.bin'});
    });

    test('in a hidden folder: nothing in the open tree', () async {
      final hidden = net.id();
      await b.run([
        folder(hidden, null, 'secret'),
        op('node.set', {'node_id': hidden, 'hidden': true}),
      ]);
      await uploadB(1, 'moved.bin', parent: hidden);
      final ids = await orphan([1, 2]);
      later(25);
      expect(await check(b), 1);
      expect(names(b), {'moved.bin', 'f1.bin'});
      expect(state(ids[0]), 2);
    });

    test('the writer that returns puts its own file on the object registered '
        'without one', () async {
      await uploadB(1, 'f0.bin');
      final ids = await orphan([1, 2]);
      later(25);
      expect(await check(b), 1);
      await both();
      expect(names(b), {'f0.bin', 'f0 (2).bin', 'f1.bin'});
      expect(ids.map(state), everyElement(0));
    });
  });

  test('SYNC-10-e, requirement (a): a container whose groups wait in the own '
      'queue is neither adopted nor completed by this device', () async {
    await orphan([1, 2]);
    final ops = a.engine.pendingOps();
    later(25);
    final r = Recovery(engine: a.engine, channel: net);
    expect(await r.adoptOrphans(clockMs ~/ 1000), 0);
    expect(a.engine.pendingOps(), hasLength(ops.length));
    // Another device registered the container with the first file.
    await b.run(ops.sublist(0, 3));
    await a.pull();
    expect(await r.adoptOrphans(clockMs ~/ 1000), 0);
    expect(a.engine.pendingOps(), hasLength(ops.length));
    await both();
    expect(names(b), {'f0.bin', 'f1.bin'});
  });

  test('SYNC-10-e: a container of a task in upload_queue is left to the '
      'task, though its index row has no files', () async {
    await orphan([1, 2]);
    final ops = a.engine.pendingOps();
    await b.run([ops.first]);
    await a.pull();
    a.engine.sql
      ..exec('DELETE FROM pending_ops')
      ..exec('DELETE FROM pending_groups')
      ..exec('INSERT INTO upload_queue(item) VALUES (?)', [
        cborEncode({'coid': ops.first.id('object_id')}),
      ]);
    later(25);
    final r = Recovery(engine: a.engine, channel: net);
    expect(await r.adoptOrphans(clockMs ~/ 1000), 0);
    a.engine.sql.exec('DELETE FROM upload_queue');
    expect(await r.adoptOrphans(clockMs ~/ 1000), 2);
  });

  test('SYNC-10-e: an own container is not an orphan while begun, and is '
      'deleted once given up', () async {
    await orphan([1, 2]);
    final box = boxOf(a);
    a.engine.sql
      ..exec('DELETE FROM pending_ops')
      ..exec('DELETE FROM pending_groups');
    later(25);
    final r = Recovery(engine: a.engine, channel: net);
    expect(await r.adoptOrphans(clockMs ~/ 1000), 0);
    expect(a.engine.pendingPartDeletions(), isEmpty);
    a.engine.abandonOwnUpload(box);
    a.engine.sql.exec('DELETE FROM part_deletions');
    expect(await r.adoptOrphans(clockMs ~/ 1000), 0);
    expect(a.engine.pendingPartDeletions(), hasLength(1));
    expect(a.engine.pendingOps(), isEmpty);
  });

  test('SYNC-10-e: nothing is adopted from a container while the channel is '
      'not read to the end', () async {
    await orphan([1, 2]);
    later(25);
    await b.pull();
    Future<int> scan({required bool readToEnd}) async =>
        (await IntegrityChecker(
              engine: b.engine,
              channel: net,
              readToEnd: readToEnd,
            ).scan(
              nowSeconds: clockMs ~/ 1000,
              channelTopMsgId: net.messages.last.id,
            ))
            .adopted;
    expect(await scan(readToEnd: false), 0);
    expect(b.engine.pendingOps(), isEmpty);
    expect(await scan(readToEnd: true), 2);
  });

  test('SYNC-10-e, requirement (c): a foreign orphan with nothing to register '
      'gets a row and is never deleted directly; the late record of its '
      'repack loses no file', () async {
    final ids = await orphan([1, 2, 3]);
    await both();
    await a.run([
      op('node.purge', {'node_id': nodeNamed(a, 'f0.bin')}),
      op('object.gc', {'object_id': ids[0]}),
    ]);
    final repacker = ContainerRepacker(
      engine: a.engine,
      channel: net,
      nowMs: () => clockMs,
    );
    expect(await repacker.run(clockMs ~/ 1000), 1);
    final fresh = boxOf(a);
    // Sealed in time, delivered after the check of B.
    expect(
      a.engine.nextOutgoing(caughtUp: true, nowMs: clockMs)?.text,
      isNotNull,
    );
    later(25);
    expect(await check(b), 0);
    expect(state(fresh), 2);
    expect(b.engine.pendingPartDeletions(), isEmpty);
    a.engine.resetUnconfirmedSends();
    await both();
    expect(names(b), {'f1.bin', 'f2.bin'});
    for (final id in ids.skip(1)) {
      final o = rows(
        b,
        'SELECT state, container FROM objects WHERE '
        'object_id = ?',
        [id],
      ).single;
      expect(o['state'], 0);
      expect(hexOf(o['container']! as Uint8List), isNot(hexOf(fresh)));
    }
  });

  test('SYNC-10-e, SYNC-10-a: a missing container marks its files; the marks '
      'go when it is found, or with a file that moved away', () async {
    final ids = await orphan([1, 2]);
    await both();
    final row = rows(
      b,
      'SELECT object_id, part_msg_ids FROM objects WHERE type = 7',
    ).single;
    final box = row['object_id']! as Uint8List;
    final msgs = row['part_msg_ids'];
    final c = IntegrityChecker(engine: b.engine, channel: net);
    Set<String> marked() => {for (final id in c.damaged()) hexOf(id)};
    await c.checkParts(nowSeconds: 0);
    expect(marked(), isEmpty);
    void part(Object? ids) => b.engine.sql.exec(
      'UPDATE objects SET part_msg_ids = ? WHERE object_id = ?',
      [ids, box],
    );
    part(cborEncode([999999]));
    for (var i = 0; i < 2; i++) {
      await c.checkParts(nowSeconds: 0);
      expect(marked(), {
        for (final id in [box, ...ids]) hexOf(id),
      });
    }
    b.engine.sql.exec(
      'UPDATE objects SET container = NULL WHERE object_id = ?',
      [ids[0]],
    );
    expect(marked(), {hexOf(box), hexOf(ids[1])});
    part(msgs);
    await c.checkParts(nowSeconds: 0);
    expect(marked(), isEmpty);
  });

  test('SYNC-10-e, SYNC-4.3-g: an own object.add without a node leaves the '
      'pair: what is queued behind it names the old object', () async {
    final old = net.id(), fresh = net.id(), box = net.id();
    await a.run([objectAdd(net, old), fileNode(net.id(), null, 'x', old)]);
    for (final bare in [true, false]) {
      a.engine
        ..noteOwnUpload(fresh, net.bytes(32), replaces: old)
        ..abandonOwnUpload(fresh);
      final add = objectAdd(net, fresh);
      a.engine
        ..enqueueRegistration(
          containerId: box,
          msgDate: 0,
          records: [
            [add],
          ],
          nowMs: 0,
          bare: {if (bare) add},
        )
        ..enqueue([fileNode(net.id(), null, 'y', fresh)], nowMs: 0);
      expect(a.engine.pendingOps().last.id('object_id'), bare ? old : fresh);
      a.engine.sql.exec('DELETE FROM pending_ops');
    }
  });
}
