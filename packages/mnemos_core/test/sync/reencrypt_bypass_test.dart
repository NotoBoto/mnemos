// SYNC-4.3-g, item 5: the new object of a re-encryption is registered past
// its own `object.reencrypt`. The file stays on the old object, the new one
// gets a copy; an operation put on the file acts on the file.
import 'dart:math';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

/// Two devices of one storage; A uploads and re-encrypts.
final class _Bench {
  _Bench(int seed) : net = SimNet(seed: seed) {
    clockMs = net.clock * 1000;
    a = SimDevice(net, 'A', nowMs: () => clockMs);
    b = SimDevice(net, 'B', nowMs: () => clockMs);
    t = _transfers(a);
  }

  final SimNet net;
  late SimDevice a, b;
  late FileTransfers t;
  final files = <String, LocalSource>{};
  var clockMs = 0;
  var _key = 1;

  FileTransfers _transfers(SimDevice d) => FileTransfers(
    engine: d.engine,
    backend: net,
    scheduler: TransferScheduler(
      policy: const TransferPolicy(backupWifiOnly: false),
      nowMs: () => clockMs,
      sleep: (x) async => clockMs += x.inMilliseconds,
    ),
    sources: (k) => files[k],
    sinks: (k, {required resumeAt}) async => MemorySink(),
    nowMs: () => clockMs,
  );

  Future<void> start() async {
    await a.run([register(a)]);
    await b.run([register(b)]);
    await a.pull();
  }

  void dispose() {
    a.dispose();
    b.dispose();
  }

  Future<void> both() async {
    for (var i = 0; i < 3; i++) {
      for (final d in [a, b]) {
        await d.pull();
        d.enterPassword();
        await d.settle();
      }
    }
  }

  Future<void> upload(List<String> names, {bool container = false}) async {
    final batch = container ? t.newBatch() : null;
    for (final n in names) {
      files[n] = MemorySource(patternBytes(1000, n.hashCode & 0xffff));
      t.enqueueUpload(assetKey: n, name: n, batch: batch);
      if (!container) await t.runAll();
    }
    await t.runAll();
    await both();
  }

  /// The main key changes and both devices know it.
  Future<void> rotate() async {
    await both();
    final to = ++_key;
    net.masters[to] = net.bytes(32);
    b.enqueue([
      op('keys.rotate', {'new_version': to, 'keys_hash': net.bytes(32)}),
    ]);
    expect(b.push(), isTrue);
    await both();
    expect(a.engine.keyVersion, to);
  }

  Reencryptor reenc(SimDevice d) => Reencryptor(
    engine: d.engine,
    channel: net,
    containers: ContainerRepacker(
      engine: d.engine,
      channel: net,
      nowMs: () => clockMs,
    ),
  );

  Future<int> recover(SimDevice d) =>
      Recovery(engine: d.engine, channel: net).fromCaptions();

  void hours(int n) {
    clockMs += n * 3600 * 1000;
    net.clock += n * 3600;
  }

  Map<String, Object?> node(SimDevice d, String name) => d.engine.sql.select(
    'SELECT * FROM nodes WHERE name = ? AND purged = 0',
    [name],
  ).single;

  Uint8List objectOf(SimDevice d, Uint8List node) =>
      nodeRow(d.engine.sql, node)!['object_id']! as Uint8List;

  /// What the screen of A shows for [node].
  Uint8List shown(Uint8List node) => a.engine.optimistic(
    (sql) => nodeRow(sql, node)!['object_id']! as Uint8List,
    nowSeconds: clockMs ~/ 1000,
  );

  int? taken(SimDevice d, Uint8List object) =>
      d.engine.sql.one('SELECT taken_at FROM media WHERE object_id = ?', [
            object,
          ])?['taken_at']
          as int?;

  List<Map<String, Object?>> conflicts(SimDevice d, Uint8List node) => d
      .engine
      .sql
      .select('SELECT * FROM conflicts WHERE node_id = ?', [node])
      .toList();

  KnownOp version(Uint8List node, Uint8List object, Uint8List base) =>
      op('node.version', {
        'node_id': node,
        'object_id': object,
        'base_object_id': base,
        'modified_at': 0,
      });

  KnownOp edit(Uint8List object, int taken) =>
      op('media.edit', {'object_id': object, 'taken_at': taken});

  void expectSame() => expect(a.hash, b.hash);
}

/// How the new object got into the index.
enum _Way {
  /// B adopts the file while the `object.reencrypt` of A is queued.
  file,

  /// B recovers the container while the group of A is queued.
  container,

  /// The group of A passes 12 hours; A recovers the container itself.
  own,

  /// The group of A passes 12 hours; B recovers the container afterwards.
  late,
}

void main() {
  setUpAll(initCrypto);

  late _Bench w;
  setUp(() async {
    w = _Bench(21);
    await w.start();
  });
  tearDown(() => w.dispose());

  /// f0 is re-encrypted by A and its new object registered by [way]. A has
  /// not read that (its own registration is queued). With [history] the file
  /// has a newer version V, and the re-encrypted object is in its history
  /// and in a conflict.
  Future<({Uint8List node, Uint8List old, Uint8List now, Uint8List cur})>
  bypassed(_Way way, {bool history = false}) async {
    await w.upload([
      'f0',
      if (way != _Way.file) ...['f1', 'f2'],
    ], container: way != _Way.file);
    final node = w.node(w.a, 'f0')['node_id']! as Uint8List;
    final old = w.objectOf(w.a, node);
    await w.rotate();
    var cur = old;
    if (history) {
      cur = w.net.id();
      await w.b.run([
        objectAdd(w.net, cur),
        w.version(node, cur, old),
        w.version(node, old, w.net.id()),
      ]);
      await w.both();
      expect(w.objectOf(w.a, node), cur);
      expect(w.conflicts(w.a, node), hasLength(1));
    }
    expect(await w.reenc(w.a).run(), way == _Way.file ? 1 : 3);
    final now = w.a.engine
        .pendingOps()
        .where((o) => o.type == 'object.reencrypt')
        .singleWhere((o) => hexOf(o.id('old_object_id')) == hexOf(old))
        .id('new_object_id');
    switch (way) {
      case _Way.file:
        await w.b.settle();
        expect(
          await Recovery(
            engine: w.b.engine,
            channel: w.net,
          ).adoptOrphans(w.net.clock + 25 * 3600),
          1,
        );
        await w.b.settle();
      case _Way.container:
        await w.b.settle();
        expect(await w.recover(w.b), 3);
        await w.b.settle();
      case _Way.own:
        w.hours(13);
        await w.a.settle();
        expect(w.a.engine.pendingOps(), isEmpty);
        expect(await w.recover(w.a), 3);
      case _Way.late:
        w.hours(13);
        await w.a.settle();
        expect(w.a.engine.pendingOps(), isEmpty);
        await w.b.settle();
        expect(await w.recover(w.b), 3);
        await w.b.settle();
    }
    return (node: node, old: old, now: now, cur: cur);
  }

  /// The copy is there, on the new object, and the devices agree.
  void expectCopy(Uint8List now) {
    w.expectSame();
    for (final d in [w.a, w.b]) {
      expect(objectState(d.engine.sql, now), 0);
      expect(
        d.engine.sql.select('SELECT * FROM nodes WHERE object_id = ?', [now]),
        hasLength(1),
      );
      expect(
        d.engine.sql.select(
          'SELECT 1 FROM nodes n JOIN objects o USING (object_id) '
          'WHERE n.purged = 0 AND o.state = 3',
        ),
        isEmpty,
      );
    }
    expect(w.a.engine.pendingOps(), isEmpty);
  }

  for (final way in _Way.values) {
    for (final rebuild in [false, true]) {
      group(
        'SYNC-4.3-g, item 5: registered by ${switch (way) {
          _Way.file => 'another device, a stand-alone file',
          _Way.container => 'another device, a file in a container',
          _Way.own => 'own recovery, a file in a container',
          _Way.late => 'another device after the group was dropped',
        }}${rebuild ? ', during a rebuild' : ''}:',
        () {
          /// Queues [ops]; with [rebuild] while the index is empty.
          Future<void> queue(List<KnownOp> ops) async {
            if (rebuild) {
              w.a.engine.resetForRebuild();
              w.a.lastId = 0;
            }
            w.a.enqueue(ops);
            await w.both();
          }

          test('a new version is current, without a conflict', () async {
            final f = await bypassed(way);
            final v = w.net.id();
            await queue([objectAdd(w.net, v), w.version(f.node, v, f.now)]);
            for (final d in [w.a, w.b]) {
              expect(w.objectOf(d, f.node), v);
              expect(w.conflicts(d, f.node), isEmpty);
            }
            expectCopy(f.now);
          });

          test('node.revert', () async {
            final f = await bypassed(way, history: true);
            await queue([
              op('node.revert', {'node_id': f.node, 'object_id': f.now}),
            ]);
            for (final d in [w.a, w.b]) {
              expect(w.objectOf(d, f.node), f.old);
            }
            expectCopy(f.now);
          });

          test('conflict.resolve keep', () async {
            final f = await bypassed(way, history: true);
            await queue([
              op('conflict.resolve', {'node_id': f.node, 'keep': f.now}),
            ]);
            for (final d in [w.a, w.b]) {
              expect(w.objectOf(d, f.node), f.old);
              expect(w.conflicts(d, f.node), isEmpty);
            }
            expectCopy(f.now);
          });

          test('conflict.resolve split', () async {
            final f = await bypassed(way, history: true);
            final n = w.net.id();
            await queue([
              op('conflict.resolve', {
                'node_id': f.node,
                'split': [
                  {'object_id': f.now, 'new_node_id': n},
                ],
              }),
            ]);
            for (final d in [w.a, w.b]) {
              expect(w.objectOf(d, f.node), f.cur);
              expect(w.objectOf(d, n), f.old);
              expect(w.conflicts(d, f.node), isEmpty);
            }
            expectCopy(f.now);
          });

          if (way != _Way.own) {
            test('media.edit changes the file, not the copy', () async {
              final f = await bypassed(way);
              await queue([w.edit(f.now, 777)]);
              for (final d in [w.a, w.b]) {
                expect(w.taken(d, f.old), 777);
                expect(w.taken(d, f.now), isNot(777));
              }
              expectCopy(f.now);
            });
          }

          test('media.edit with the node of the file, from a screen opened '
              'before', () async {
            final f = await bypassed(way);
            if (!rebuild) await w.a.pull();
            if (rebuild) {
              w.a.engine.resetForRebuild();
              w.a.lastId = 0;
            }
            w.a.engine.enqueue([w.edit(f.now, 777)], nowMs: 0, node: f.node);
            await w.both();
            for (final d in [w.a, w.b]) {
              expect(w.taken(d, f.old), 777);
              expect(w.taken(d, f.now), isNot(777));
            }
            expectCopy(f.now);
          });

          test('a conflict with another device stays a conflict', () async {
            final f = await bypassed(way);
            final theirs = w.net.id(), v = w.net.id();
            await w.b.run([
              objectAdd(w.net, theirs),
              w.version(f.node, theirs, f.old),
            ]);
            await queue([objectAdd(w.net, v), w.version(f.node, v, f.now)]);
            for (final d in [w.a, w.b]) {
              expect(w.objectOf(d, f.node), theirs);
              expect(w.conflicts(d, f.node).single['object_id'], v);
            }
            expectCopy(f.now);
          });

          test('operations on the copy act on the copy', () async {
            final f = await bypassed(way);
            await w.both();
            final copy =
                w.a.engine.sql.one(
                      'SELECT node_id FROM nodes WHERE '
                      'object_id = ?',
                      [f.now],
                    )!['node_id']!
                    as Uint8List;
            final v = w.net.id();
            await queue([
              w.edit(f.now, 888),
              objectAdd(w.net, v),
              w.version(copy, v, f.now),
            ]);
            for (final d in [w.a, w.b]) {
              expect(w.taken(d, f.now), 888);
              expect(w.taken(d, f.old), isNot(888));
              expect(w.objectOf(d, copy), v);
              expect(w.objectOf(d, f.node), f.old);
              expect(w.conflicts(d, copy), isEmpty);
            }
            w.expectSame();
          });
        },
      );
    }
  }

  test('SYNC-4.3-g, item 5: an upload whose base is the new object ends after '
      'the next re-encryption of the file', () async {
    final f = await bypassed(_Way.file);
    await w.both();
    w.a.engine.pendingPartDeletions(); // ends what is no longer watched
    expect(await w.reenc(w.a).run(), 1);
    await w.both();
    expect(w.objectOf(w.a, f.node), isNot(f.old));
    w.files['v'] = MemorySource(patternBytes(1234, 9));
    w.t.enqueueUpload(
      assetKey: 'v',
      name: 'f0',
      replaceNodeId: f.node,
      baseObjectId: f.now,
    );
    await w.t.runAll();
    await w.both();
    for (final d in [w.a, w.b]) {
      expect(w.conflicts(d, f.node), isEmpty);
      expect(objectRow(d.engine.sql, w.objectOf(d, f.node))['size'], 1234);
    }
    expectCopy(f.now);
  });

  test('SYNC-4.3-g, item 5: another device re-encrypts the file while the own '
      'object.reencrypt is queued: the edits follow the file', () async {
    await w.upload(['f0']);
    final node = w.node(w.a, 'f0')['node_id']! as Uint8List;
    await w.rotate();
    expect(await w.reenc(w.a).run(), 1);
    final mine = w.shown(node);
    expect(await w.reenc(w.b).run(), 1);
    await w.b.settle();
    final v = w.net.id();
    w.a.enqueue([
      w.edit(mine, 777),
      objectAdd(w.net, v),
      w.version(node, v, mine),
    ]);
    await w.both();
    for (final d in [w.a, w.b]) {
      expect(w.objectOf(d, node), v);
      expect(w.conflicts(d, node), isEmpty);
      final before = d.engine.sql
          .select('SELECT object_id FROM versions WHERE node_id = ?', [node])
          .map((r) => r['object_id']! as Uint8List)
          .singleWhere((o) => hexOf(o) != hexOf(v));
      expect(w.taken(d, before), 777);
    }
    w.expectSame();
  });

  test('SYNC-4.3-g, item 5: an operation that names the new object is not in '
      'one record with its object.reencrypt', () async {
    await w.upload(['f0']);
    final node = w.node(w.a, 'f0')['node_id']! as Uint8List;
    final old = w.objectOf(w.a, node);
    await w.rotate();
    expect(await w.reenc(w.a).run(), 1);
    final now = w.shown(node);
    w.a.enqueue([w.edit(now, 777)]);
    await w.b.pull();
    // The adoption reaches the channel while the record of A is on its way.
    final out = w.a.engine.nextOutgoing(caughtUp: true, nowMs: w.clockMs)!;
    expect(
      await Recovery(
        engine: w.b.engine,
        channel: w.net,
      ).adoptOrphans(w.net.clock + 25 * 3600),
      1,
    );
    expect(w.b.push(), isTrue);
    w.a.engine.onSendSucceeded(out.seq, w.net.post(out.text));
    await w.both();
    for (final d in [w.a, w.b]) {
      expect(w.taken(d, old), 777);
      expect(w.taken(d, now), isNot(777));
    }
    expectCopy(now);
  });

  test('SYNC-4.3-g, item 5: an applied re-encryption leaves no pair, the '
      'operations behind it name the new object', () async {
    await w.upload(['f0', 'f1', 'f2'], container: true);
    await w.upload(['g']);
    final node = w.node(w.a, 'f0')['node_id']! as Uint8List;
    await w.rotate();
    expect(await w.reenc(w.a).run(), 4);
    final now = w.shown(node), v = w.net.id();
    w.a.enqueue([
      w.edit(now, 777),
      objectAdd(w.net, v),
      w.version(node, v, now),
    ]);
    await w.both();
    for (final d in [w.a, w.b]) {
      expect(w.taken(d, now), 777);
      expect(w.objectOf(d, node), v);
      expect(w.conflicts(d, node), isEmpty);
    }
    w.a.engine.pendingPartDeletions();
    expect(w.a.engine.sql.select('SELECT * FROM own_uploads'), isEmpty);
    w.expectSame();
  });

  test('SYNC-4.3-g, item 5: a new file with the content of a collected copy '
      'names the object of the file', () async {
    final f = await bypassed(_Way.file);
    await w.both();
    final copy = w.a.engine.sql.one(
      'SELECT node_id FROM nodes WHERE object_id = ?',
      [f.now],
    )!['node_id'];
    await w.a.run([
      op('node.trash', {'node_id': copy}),
      op('node.purge', {'node_id': copy}),
    ]);
    await w.a.run([
      op('object.gc', {'object_id': f.now}),
    ]);
    expect(objectState(w.a.engine.sql, f.now), 3);
    final n = w.net.id(), z = w.net.id(), v = w.net.id();
    w.a.enqueue([
      fileNode(n, null, 'y', f.now),
      fileNode(z, null, 'z', f.now),
      objectAdd(w.net, v),
      w.version(z, v, f.now), // on top of what the line above gives z
    ]);
    await w.both();
    for (final d in [w.a, w.b]) {
      expect(w.objectOf(d, n), f.old);
      expect(w.objectOf(d, z), v);
      expect(w.conflicts(d, z), isEmpty);
    }
    w.expectSame();
  });

  test('SYNC-4.3-g, item 5: the registration comes with a snapshot: what was '
      'queued before means the file, what is queued after, the copy', () async {
    final f = await bypassed(_Way.file);
    w.a.enqueue([w.edit(f.now, 777)]);
    await w.b.snapshots.publish();
    expect(await w.a.join(), isNotNull);
    expect(objectState(w.a.engine.sql, f.now), 0);
    w.a.enqueue([w.edit(f.now, 888)]);
    await w.both();
    for (final d in [w.a, w.b]) {
      expect(w.taken(d, f.old), 777);
      expect(w.taken(d, f.now), 888);
    }
    w.expectSame();
  });

  test('SYNC-4.3-g, item 5, SYNC-10-b: the new object of an adopted pair is '
      'recovered after the journal is lost, not deleted', () async {
    final f = await bypassed(_Way.file);
    await w.both();
    expect(w.a.engine.pendingPartDeletions(), isEmpty);
    expect(w.a.engine.pendingPartDeletions(), isEmpty);
    // The journal ends before the adoption.
    final at =
        w.a.engine.sql.one(
              "SELECT msg_id FROM action_log WHERE type = 'object.add' "
              'AND subject = ?',
              [f.now],
            )!['msg_id']!
            as int;
    w.a.engine.resetForRebuild();
    for (final m in w.net.messages.where((m) => m.id < at)) {
      await w.a.engine.ingest(m);
    }
    // Looks for interrupted uploads.
    await Reencryptor(engine: w.a.engine, channel: w.net).runHidden();
    await w.recover(w.a);
    expect(
      w.a.engine.pendingOps().where(
        (o) =>
            o.type == 'object.add' && hexOf(o.id('object_id')) == hexOf(f.now),
      ),
      hasLength(1),
    );
    expect(w.a.engine.sql.select('SELECT * FROM part_deletions'), isEmpty);
  });

  test('SYNC-4.3-g, item 5, SYNC-5.5-o: a database restored from a copy finds '
      'its settled operations in the channel and does not send them '
      'again', () async {
    final f = await bypassed(_Way.file);
    await w.a.pull();
    while (w.a.push()) {
      await w.a.pull();
    }
    final v1 = w.net.id(), v2 = w.net.id();
    w.a.enqueue([objectAdd(w.net, v1), w.version(f.node, v1, f.now)]);
    final copy = sqlite3.copyIntoMemory(w.a.db);
    await w.a.settle();
    await w.a.run([objectAdd(w.net, v2), w.version(f.node, v2, v1)]);
    final before = w.net.messages.length, old = w.a;
    addTearDown(old.dispose);
    w.a = SimDevice(
      w.net,
      'A',
      id: old.deviceId,
      keyVersion: 2,
      database: copy,
      nowMs: () => w.clockMs,
    )..lastId = w.net.messages[before - 3].id;
    await w.both();
    expect(w.net.messages.length, before, reason: 'nothing is sent again');
    for (final d in [w.a, w.b]) {
      expect(w.objectOf(d, f.node), v2);
      expect(w.conflicts(d, f.node), isEmpty);
    }
    w.expectSame();
  });

  /// The own re-encryption of f0, sealed and posted, not read back.
  /// [before] runs between the sealing and the post.
  Future<({Uint8List node, Uint8List old, Uint8List now})> inFlight({
    Future<void> Function(Uint8List now)? before,
  }) async {
    await w.upload(['f0']);
    final node = w.node(w.a, 'f0')['node_id']! as Uint8List;
    final old = w.objectOf(w.a, node);
    await w.rotate();
    expect(await w.reenc(w.a).run(), 1);
    final now = w.shown(node);
    final out = w.a.engine.nextOutgoing(caughtUp: true, nowMs: w.clockMs)!;
    await before?.call(now);
    w.a.engine.onSendSucceeded(out.seq, w.net.post(out.text));
    return (node: node, old: old, now: now);
  }

  KnownOp thumb(Uint8List object) => op('thumbs.add', {
    'pack_id': w.net.id(),
    'entries': [
      {'object_id': object, 'size_class': 1, 'idx': 0},
    ],
  });

  bool hasThumb(SimDevice d, Uint8List object) =>
      d.engine.sql.exists('SELECT 1 FROM thumbs WHERE object_id = ?', [object]);

  test('SYNC-4.3-g, item 5: the screen keeps the own edit when another '
      'device re-encrypts the file before the queue is sent', () async {
    await w.upload(['f0']);
    final node = w.node(w.a, 'f0')['node_id']! as Uint8List;
    await w.rotate();
    expect(await w.reenc(w.a).run(), 1);
    final v1 = w.net.id(), v2 = w.net.id();
    w.a.enqueue([objectAdd(w.net, v1), w.version(node, v1, w.shown(node))]);
    expect(await w.reenc(w.b).run(), 1);
    await w.b.settle();
    await w.a.pull(); // read, nothing sent yet
    expect(w.shown(node), v1);
    expect(
      w.a.engine.optimistic(
        (sql) => sql.exists('SELECT 1 FROM conflicts'),
        nowSeconds: w.clockMs ~/ 1000,
      ),
      isFalse,
    );
    w.a.enqueue([objectAdd(w.net, v2), w.version(node, v2, w.shown(node))]);
    await w.both();
    for (final d in [w.a, w.b]) {
      expect(w.objectOf(d, node), v2);
      expect(w.conflicts(d, node), isEmpty);
    }
    w.expectSame();
  });

  test('SYNC-4.3-g, item 5: a snapshot holds the own object.reencrypt and the '
      'old object is live again: what is queued stays on the file', () async {
    final f = await inFlight();
    w.a.enqueue([w.edit(f.now, 777), thumb(f.now)]);
    final z = w.net.id();
    await w.b.run([fileNode(z, null, 'z', f.old)]); // deduplication
    await w.b.snapshots.publish();
    expect(await w.a.join(), isNotNull);
    expect(objectState(w.a.engine.sql, f.old), 0);
    expect(
      w.a.engine.sql.select(
        'SELECT 1 FROM own_uploads WHERE replaces IS NOT NULL',
      ),
      isEmpty,
      reason: 'the pair has ended',
    );
    await w.both();
    for (final d in [w.a, w.b]) {
      expect(w.objectOf(d, f.node), f.now);
      expect(w.objectOf(d, z), f.old);
      expect(w.taken(d, f.now), 777);
      expect(w.taken(d, f.old), isNot(777));
      expect(hasThumb(d, f.now), isTrue);
      expect(hasThumb(d, f.old), isFalse);
    }
    w.expectSame();
  });

  /// A goes on from [copy] of its database, read up to [lastId].
  void restore(Database copy, int lastId) {
    final old = w.a;
    addTearDown(old.dispose);
    w.a = SimDevice(
      w.net,
      'A',
      id: old.deviceId,
      keyVersion: 2,
      database: copy,
      nowMs: () => w.clockMs,
    )..lastId = lastId;
  }

  test('SYNC-4.3-g, item 5: a database restored from a copy made before the '
      'sealing, a snapshot holds the own object.reencrypt and the old object '
      'is live again: what is queued stays on the file', () async {
    await w.upload(['f0']);
    final node = w.node(w.a, 'f0')['node_id']! as Uint8List;
    final old = w.objectOf(w.a, node);
    await w.rotate();
    expect(await w.reenc(w.a).run(), 1);
    final now = w.shown(node);
    await w.a.pull();
    final copy = sqlite3.copyIntoMemory(w.a.db), last = w.a.lastId;
    expect(w.a.push(), isTrue);
    restore(copy, last);
    w.a.enqueue([w.edit(now, 777), thumb(now)]);
    final z = w.net.id(), v = w.net.id();
    await w.b.run([fileNode(z, null, 'z', old)]); // deduplication
    await w.b.snapshots.publish();
    expect(await w.a.join(), isNotNull);
    w.a.enqueue([objectAdd(w.net, v), w.version(node, v, now)]);
    await w.both();
    for (final d in [w.a, w.b]) {
      expect(w.objectOf(d, node), v);
      expect(w.conflicts(d, node), isEmpty);
      expect(w.objectOf(d, z), old);
      expect(w.taken(d, now), 777);
      expect(w.taken(d, old), isNot(777));
      expect(hasThumb(d, now), isTrue);
      expect(hasThumb(d, old), isFalse);
    }
    w.expectSame();
  });

  test('SYNC-4.3-g, item 5: a database restored from a copy, a snapshot holds '
      'the new object from the own recovery after a dropped group: a new '
      'version is current, without a conflict', () async {
    await w.upload(['f0', 'f1', 'f2'], container: true);
    final node = w.node(w.a, 'f0')['node_id']! as Uint8List;
    final old = w.objectOf(w.a, node);
    await w.rotate();
    expect(await w.reenc(w.a).run(), 3);
    final now = w.shown(node);
    final copy = sqlite3.copyIntoMemory(w.a.db), last = w.a.lastId;
    w.hours(13);
    await w.a.settle();
    expect(await w.recover(w.a), 3);
    await w.a.settle();
    await w.b.pull();
    expect(w.objectOf(w.b, node), old);
    await w.b.snapshots.publish();
    restore(copy, last);
    final v = w.net.id();
    w.a.enqueue([objectAdd(w.net, v), w.version(node, v, now)]);
    expect(await w.a.join(), isNotNull);
    await w.both();
    for (final d in [w.a, w.b]) {
      expect(w.objectOf(d, node), v);
      expect(w.conflicts(d, node), isEmpty);
    }
    expectCopy(now);
  });

  test('SYNC-4.3-g, item 5: a snapshot holds the own object.reencrypt and a '
      'later one: nothing queued lands on another file', () async {
    final f = await inFlight();
    w.a.enqueue([w.edit(f.now, 777), thumb(f.now)]);
    await w.b.pull();
    final z = w.net.id();
    await w.b.run([
      op('object.reencrypt', {
        'old_object_id': f.now,
        'new_object_id': w.net.id(),
        'fk': w.net.bytes(32),
        'parts': [
          {'msg_id': 1, 'part_hash': w.net.bytes(32)},
        ],
      }),
      fileNode(z, null, 'z', f.old),
    ]);
    await w.b.snapshots.publish();
    expect(await w.a.join(), isNotNull);
    await w.both();
    for (final d in [w.a, w.b]) {
      expect(w.objectOf(d, z), f.old);
      expect(w.taken(d, f.old), isNot(777));
      expect(hasThumb(d, f.old), isFalse);
    }
    w.expectSame();
  });

  test('SYNC-4.3-g, item 5: a snapshot holds the own object.reencrypt, but '
      'the new object was adopted before it: what is queued goes to the '
      'file', () async {
    final f = await inFlight(
      before: (_) async {
        await w.b.pull();
        expect(
          await Recovery(
            engine: w.b.engine,
            channel: w.net,
          ).adoptOrphans(w.net.clock + 25 * 3600),
          1,
        );
        expect(w.b.push(), isTrue);
      },
    );
    final v = w.net.id();
    w.a.enqueue([
      w.edit(f.now, 777),
      thumb(f.now),
      objectAdd(w.net, v),
      w.version(f.node, v, f.now),
    ]);
    await w.b.pull();
    await w.b.snapshots.publish();
    expect(await w.a.join(), isNotNull);
    await w.both();
    for (final d in [w.a, w.b]) {
      expect(w.objectOf(d, f.node), v);
      expect(w.conflicts(d, f.node), isEmpty);
      expect(w.taken(d, f.old), 777);
      expect(w.taken(d, f.now), isNot(777));
      expect(hasThumb(d, f.old), isTrue);
    }
    expectCopy(f.now);
  });

  test('SYNC-4.3-g, item 5: the file is gone when its new object is adopted: '
      'what is queued stays on the copy', () async {
    await w.upload(['f0']);
    final node = w.node(w.a, 'f0')['node_id']! as Uint8List;
    final old = w.objectOf(w.a, node);
    await w.rotate();
    expect(await w.reenc(w.a).run(), 1);
    final now = w.shown(node);
    w.a.enqueue([w.edit(now, 777)]);
    await w.b.run([
      op('node.trash', {'node_id': node}),
      op('node.purge', {'node_id': node}),
    ]);
    expect(
      await Recovery(
        engine: w.b.engine,
        channel: w.net,
      ).adoptOrphans(w.net.clock + 25 * 3600),
      1,
    );
    await w.both();
    for (final d in [w.a, w.b]) {
      expect(objectState(d.engine.sql, old), isNot(0));
      expect(w.taken(d, now), 777);
    }
    w.expectSame();
  });

  test('SYNC-4.3-g, item 5: a version of a file that a queued split creates '
      'is not in one record with it', () async {
    await w.upload(['f0']);
    final node = w.node(w.a, 'f0')['node_id']! as Uint8List;
    final old = w.objectOf(w.a, node), cur = w.net.id();
    await w.rotate();
    await w.b.run([
      objectAdd(w.net, cur),
      w.version(node, cur, old),
      w.version(node, old, w.net.id()),
    ]);
    await w.both();
    expect(w.conflicts(w.a, node), hasLength(1));
    expect(await w.reenc(w.a).run(), 1);
    final now = w.a.engine
        .pendingOps()
        .singleWhere((o) => o.type == 'object.reencrypt')
        .id('new_object_id');
    final out = w.a.engine.nextOutgoing(caughtUp: true, nowMs: w.clockMs)!;
    final s = w.net.id(), v = w.net.id();
    w.a.enqueue([
      op('conflict.resolve', {
        'node_id': node,
        'split': [
          {'object_id': now, 'new_node_id': s},
        ],
      }),
    ]);
    await w.b.pull();
    expect(
      await Recovery(
        engine: w.b.engine,
        channel: w.net,
      ).adoptOrphans(w.net.clock + 25 * 3600),
      1,
    );
    expect(w.b.push(), isTrue);
    w.a.engine.onSendSucceeded(out.seq, w.net.post(out.text));
    await w.a.pull();
    // An upload that began while the screen showed the split file on `now`.
    w.a.enqueue([objectAdd(w.net, v), w.version(s, v, now)]);
    await w.both();
    for (final d in [w.a, w.b]) {
      expect(w.objectOf(d, s), v);
      expect(w.conflicts(d, s), isEmpty);
    }
    expectCopy(now);
  });

  // Only A edits its files and only A re-encrypts, so every edit must end up
  // on its file; both devices recover by captions and adopt.
  test('SYNC-4.3-g, item 5: random runs with recovery by captions on both '
      'devices converge, every edit is on its file', () async {
    const runs = int.fromEnvironment('SEEDS', defaultValue: 60);
    var copies = 0, edits = 0;
    for (var seed = 0; seed < runs; seed++) {
      final r = Random(seed);
      final w = _Bench(1000 + seed);
      try {
        await w.start();
        await w.upload(['f0', 'f1', 'f2'], container: true);
        await w.upload(['g0', 'g1']);
        final nodes = [
          for (final n in ['f0', 'f1', 'f2', 'g0', 'g1'])
            w.node(w.a, n)['node_id']! as Uint8List,
        ];
        final content = <String, int>{}; // node -> size of its last version
        final dates = <String, int>{}; // node -> date set after it
        await w.rotate();
        for (var step = 0; step < 14; step++) {
          final node = nodes[r.nextInt(nodes.length)];
          switch (r.nextInt(10)) {
            case 0 || 1:
              await w.reenc(w.a).run();
            case 2:
              await w.b.settle();
              await w.recover(w.b);
              await w.b.settle();
            case 3:
              await w.b.settle();
              await Recovery(
                engine: w.b.engine,
                channel: w.net,
              ).adoptOrphans(w.net.clock + 25 * 3600);
              await w.b.settle();
            case 4:
              await w.a.pull();
              await w.recover(w.a);
            case 5:
              w.hours(13);
              await w.a.settle();
            case 6 || 7:
              final base = w.shown(node), size = 2000 + ++edits;
              w.files['v$edits'] = MemorySource(patternBytes(size, edits));
              w.t.enqueueUpload(
                assetKey: 'v$edits',
                name: 'v',
                replaceNodeId: node,
                baseObjectId: base,
              );
              if (r.nextBool()) await w.a.pull(); // the task holds its base
              await w.t.runAll();
              content[hexOf(node)] = size;
              dates.remove(hexOf(node));
            case 8:
              w.a.engine.enqueue(
                [w.edit(w.shown(node), ++edits)],
                nowMs: 0,
                node: node, // as the screen does
              );
              dates[hexOf(node)] = edits;
            case 9:
              await (r.nextBool() ? w.rotate() : w.a.settle());
          }
        }
        await w.both();
        for (var i = 0; i < 5 && await w.reenc(w.a).run() > 0; i++) {
          await w.both();
        }
        final why = 'seed $seed';
        expect(w.a.hash, w.b.hash, reason: why);
        expect(w.reenc(w.a).status().remaining, 0, reason: why);
        for (final d in [w.a, w.b]) {
          copies += d.engine.sql
              .select("SELECT 1 FROM nodes WHERE name LIKE '%(%'")
              .length;
          expect(
            d.engine.sql.select('SELECT * FROM conflicts'),
            isEmpty,
            reason: why,
          );
          for (final n in nodes) {
            final o = objectRow(d.engine.sql, w.objectOf(d, n));
            expect(o['state'], 0, reason: why);
            expect(o['size'], content[hexOf(n)] ?? 1000, reason: why);
            if (dates[hexOf(n)] case final int date) {
              expect(
                w.taken(d, w.objectOf(d, n)),
                date,
                reason: '$why: the date of the file',
              );
            }
          }
        }
        // Every live object can still be read.
        for (final o in w.a.engine.sql.select(
          'SELECT part_msg_ids FROM objects WHERE state = 0 AND '
          'container IS NULL',
        )) {
          for (final id
              in cborDecode(o['part_msg_ids']! as Uint8List)! as List) {
            expect(
              (await w.net.getMessages([id as int])).single,
              isNotNull,
              reason: why,
            );
          }
        }
      } finally {
        w.dispose();
      }
    }
    expect(copies, greaterThan(50));
    expect(edits, greaterThan(100));
  }, timeout: const Timeout(Duration(minutes: 3)));
}
