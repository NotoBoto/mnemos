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

  Future<void> rotate(SimDevice d) async {
    net.clock += 5;
    net.masters[2] = net.bytes(32);
    await d.run([
      op('keys.rotate', {'new_version': 2, 'keys_hash': net.bytes(32)}),
    ]);
    d.enterPassword();
    await d.pull();
  }

  Future<Uint8List> hiddenFolder(SimDevice d, String name) async {
    final h = net.id();
    await d.run([
      folder(h, null, name),
      op('node.set', {'node_id': h, 'hidden': true}),
    ]);
    return h;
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
      final f = await uploadB(1, 'f0.bin');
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
          final f = await uploadB(1, 'f0.bin');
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

    for (final rotated in [false, true]) {
      final when = rotated ? ', a key change since' : '';
      Future<void> purgeAnd(List<KnownOp> before, Uint8List f) async {
        await b.run([
          ...before,
          op('node.purge', {'node_id': f}),
        ]);
        if (rotated) {
          net.clock += 5;
          await rotate(b);
        }
      }

      test('but at another path it comes back$when', () async {
        final f = await uploadB(1, 'other.bin');
        if (rotated) await purgeAnd([], f);
        final ids = await orphan([1, 2]);
        if (!rotated) await purgeAnd([], f);
        later(25);
        expect(await check(b), 2);
        expect(names(b), {'f0.bin', 'f1.bin'});
        expect(ids.map(state), [0, 0]);
      });

      test('renamed and then deleted: it may come back under the old '
          'name$when', () async {
        final f = await uploadB(1, 'f0.bin');
        final renamed = [
          op('node.rename', {'node_id': f, 'name': 'new.bin'}),
        ];
        if (rotated) await purgeAnd(renamed, f);
        await orphan([1, 2]);
        if (!rotated) await purgeAnd(renamed, f);
        later(25);
        expect(await check(b), 2);
        expect(names(b), {'f0.bin', 'f1.bin'});
      });

      test('moved into a hidden folder and deleted there: nothing in the open '
          'tree$when', () async {
        final f = await uploadB(1, 'f0.bin');
        final moved = [
          op('node.move', {
            'node_id': f,
            'parent_id': await hiddenFolder(b, 'secret'),
          }),
        ];
        if (rotated) await purgeAnd(moved, f);
        await orphan([1, 2]);
        if (!rotated) await purgeAnd(moved, f);
        later(25);
        expect(await check(b), 1);
        expect(names(b), {'f1.bin'});
      });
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

  group('SYNC-5.3-p, SYNC-10-e: a file is deleted at a place,', () {
    /// `top/dir/f0.bin` on B and an orphan of A with that path.
    Future<(Uint8List, Uint8List, Uint8List)> scene() async {
      final top = net.id(), dir = net.id();
      await b.run([folder(top, null, 'top'), folder(dir, top, 'dir')]);
      final f = await uploadB(1, 'f0.bin', parent: dir);
      await orphan([1, 2], paths: ['top/dir/f0.bin', 'x/f1.bin']);
      return (top, dir, f);
    }

    final changes = <String, List<KnownOp> Function(Uint8List, Uint8List)>{
      'its folder renamed': (top, dir) => [
        op('node.rename', {'node_id': dir, 'name': 'dir2'}),
      ],
      'its folder moved': (top, dir) => [
        op('node.move', {'node_id': dir, 'parent_id': null}),
      ],
      'a folder above renamed': (top, dir) => [
        op('node.rename', {'node_id': top, 'name': 'top2'}),
      ],
      'the folder above deleted, renamed before': (top, dir) => [
        op('node.rename', {'node_id': top, 'name': 'top2'}),
        op('node.purge', {'node_id': top}),
      ],
    };
    for (final MapEntry(key: what, value: change) in changes.entries) {
      test('$what since: it stays deleted', () async {
        final (top, dir, f) = await scene();
        await b.run([
          op('node.purge', {'node_id': f}),
        ]);
        await b.run(change(top, dir));
        later(25);
        expect(await check(b), 1);
        expect(names(b), {'f1.bin'});
        expect(await check(b), 0);
        await a.pull();
        expect(a.hash, b.hash);
      });

      test('$what since, a key change before the orphan: it stays '
          'deleted', () async {
        final top = net.id(), dir = net.id();
        await b.run([folder(top, null, 'top'), folder(dir, top, 'dir')]);
        final f = await uploadB(1, 'f0.bin', parent: dir);
        await b.run([
          op('node.purge', {'node_id': f}),
        ]);
        await b.run(change(top, dir));
        await rotate(b);
        await orphan([1, 2], paths: ['top/dir/f0.bin', 'x/f1.bin']);
        later(25);
        expect(await check(b), 1);
        expect(names(b), {'f1.bin'});
      });

      test('$what since: a device joined by a snapshot decides the '
          'same', () async {
        final (top, dir, f) = await scene();
        await b.run([
          op('node.purge', {'node_id': f}),
        ]);
        await b.run(change(top, dir));
        await b.snapshots.publish();
        await b.settle();
        final c = SimDevice(net, 'C', nowMs: () => clockMs);
        addTearDown(c.dispose);
        expect(await c.join(), isNotNull);
        await c.run([register(c)]);
        await b.pull();
        expect(c.hash, b.hash);
        later(25);
        expect(await check(c), 1);
        expect(names(c), {'f1.bin'});
      });
    }

    test('its folder deleted as a whole, the one above renamed since: it '
        'stays deleted', () async {
      final (top, dir, _) = await scene();
      await b.run([
        op('node.purge', {'node_id': dir}),
      ]);
      await b.run([
        op('node.rename', {'node_id': top, 'name': 'top2'}),
      ]);
      later(25);
      expect(await check(b), 1);
      expect(names(b), {'f1.bin'});
    });

    for (final (how, change)
        in <(String, List<KnownOp> Function(Uint8List h, Uint8List sub))>[
          ('nothing since', (h, sub) => []),
          (
            'the folder shown since',
            (h, sub) => [
              op('node.set', {'node_id': h, 'hidden': false}),
            ],
          ),
          (
            'moved out of the hidden one since',
            (h, sub) => [
              op('node.move', {'node_id': sub, 'parent_id': null}),
            ],
          ),
        ]) {
      for (final bySnapshot in [false, true]) {
        test('in a hidden folder, $how${bySnapshot ? ', joined by a '
                      'snapshot' : ''}: it does not come back at its old open '
            'path', () async {
          final h = net.id(), sub = net.id(), dir = net.id();
          await b.run([
            folder(h, null, 'H'),
            folder(sub, h, 'sub'),
            op('node.set', {'node_id': h, 'hidden': true}),
            folder(dir, null, 'dir'),
          ]);
          final f = await uploadB(1, 'f0.bin', parent: dir);
          await orphan([1, 2], paths: ['dir/f0.bin', 'x/f1.bin']);
          await b.run([
            op('node.move', {'node_id': f, 'parent_id': sub}),
            op('node.trash', {'node_id': f}),
            op('node.purge', {'node_id': f}),
          ]);
          await b.run(change(h, sub));
          var d = b;
          if (bySnapshot) {
            await b.snapshots.publish();
            await b.settle();
            d = SimDevice(net, 'C', nowMs: () => clockMs);
            addTearDown(d.dispose);
            expect(await d.join(), isNotNull);
            await d.run([register(d)]);
          }
          later(25);
          expect(await check(d), 1);
          expect(names(d), {'f1.bin'});
        });
      }
    }

    for (final (how, change)
        in <(String, List<KnownOp> Function(Uint8List dir, Uint8List old))>[
          (
            'trashed',
            (dir, old) => [
              op('node.trash', {'node_id': dir}),
            ],
          ),
          (
            'trashed and purged',
            (dir, old) => [
              op('node.trash', {'node_id': dir}),
              op('node.purge', {'node_id': dir}),
            ],
          ),
          (
            'moved into the bin',
            (dir, old) => [
              op('node.move', {'node_id': dir, 'parent_id': old}),
            ],
          ),
        ]) {
      test('its folder $how since, then a key change and the orphan: it '
          'stays deleted', () async {
        final dir = net.id(), old = net.id();
        await b.run([
          folder(dir, null, 'dir'),
          folder(old, null, 'old'),
          op('node.trash', {'node_id': old}),
        ]);
        final f = await uploadB(1, 'f0.bin', parent: dir);
        await b.run([
          op('node.purge', {'node_id': f}),
        ]);
        later(1);
        await b.run(change(dir, old));
        await rotate(b);
        later(1);
        await orphan([1, 2], paths: ['dir/f0.bin', 'x/f1.bin']);
        later(25);
        expect(await check(b), 1);
        expect(names(b), {'f1.bin'});
      });
    }

    test('in the open, its folder hidden since: a copy at another path comes '
        'back, one at the same path does not', () async {
      final dir = net.id();
      await b.run([folder(dir, null, 'dir')]);
      final f = await uploadB(1, 'f0.bin', parent: dir);
      final g = await uploadB(2, 'f1.bin', parent: dir);
      await orphan([1, 2], paths: ['other/f0.bin', 'dir/f1.bin']);
      await b.run([
        for (final n in [f, g]) ...[
          op('node.trash', {'node_id': n}),
          op('node.purge', {'node_id': n}),
        ],
        op('node.set', {'node_id': dir, 'hidden': true}),
      ]);
      later(25);
      expect(await check(b), 1);
      expect(names(b), {'f0.bin'});
    });

    for (final purgeFolder in [false, true]) {
      test('its folder in the bin, uploaded again, then '
          '${purgeFolder ? 'the folder' : 'the file'} purged and what is '
          'above restored: the new upload comes back', () async {
        final top = net.id(), dir = net.id();
        await b.run([folder(top, null, 'top'), folder(dir, top, 'dir')]);
        final f = await uploadB(1, 'f0.bin', parent: dir);
        await b.run([
          op('node.trash', {'node_id': top}),
        ]);
        later(1);
        await orphan([1, 2], paths: ['top/dir/f0.bin', 'x/f1.bin']);
        later(1);
        await b.run([
          op('node.purge', {'node_id': purgeFolder ? dir : f}),
        ]);
        await b.run([
          op('node.untrash', {'node_id': top}),
        ]);
        later(25);
        expect(await check(b), 2);
        expect(names(b), {'f0.bin', 'f1.bin'});
      });
    }

    test('another folder that gets the path of the orphan later says '
        'nothing: the file comes back', () async {
      final other = net.id();
      await b.run([folder(other, null, 'other')]);
      final f = await uploadB(1, 'f0.bin', parent: other);
      await orphan([1, 2], paths: ['dir/f0.bin', 'x/f1.bin']);
      await b.run([
        op('node.purge', {'node_id': f}),
      ]);
      await b.run([
        op('node.rename', {'node_id': other, 'name': 'dir'}),
      ]);
      later(25);
      expect(await check(b), 2);
      expect(names(b), {'f0.bin', 'f1.bin'});
    });

    test('a tombstone without a place (made by an older build) is compared '
        'by the present folders', () async {
      for (final renamed in [false, true]) {
        final dir = net.id(), d = 'dir$renamed', seed = renamed ? 3 : 1;
        await b.run([folder(dir, null, d)]);
        final f = await uploadB(seed, 'f$renamed', parent: dir);
        await orphan([seed, seed + 1], paths: ['$d/f$renamed', 'x/$renamed']);
        await b.run([
          op('node.purge', {'node_id': f}),
          if (renamed) op('node.rename', {'node_id': dir, 'name': 'new'}),
        ]);
      }
      b.engine.sql.exec('UPDATE nodes SET purged_place = NULL');
      later(25);
      await check(b);
      expect(names(b), {'false', 'true', 'ftrue'});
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

    for (final (inFolder, rotated, purged) in [
      (false, false, false),
      (true, false, false),
      (false, true, false),
      (false, false, true),
      (true, true, true),
    ]) {
      final how =
          '${inFolder ? ', with its folder' : ''}'
          '${rotated ? ', a key change since' : ''}'
          '${purged ? ', the bin emptied before the check' : ''}';
      // The file of B, its content uploaded again to the same path by A.
      Future<void> binned({required bool first}) async {
        final d = inFolder ? net.id() : null;
        if (d != null) await b.run([folder(d, null, 'dir')]);
        final f = await uploadB(1, 'f0.bin', parent: d);
        final paths = inFolder ? ['dir/f0.bin', 'dir/f1.bin'] : null;
        final trash = op('node.trash', {'node_id': d ?? f});
        if (first) await b.run([trash]);
        net.clock += 5;
        if (rotated) await rotate(b);
        net.clock += 5;
        await orphan([1, 2], paths: paths);
        net.clock += 5;
        if (!first) await b.run([trash]);
        final empty = [
          op('node.purge', {'node_id': d ?? f}),
        ];
        if (purged) await b.run(empty);
        later(25);
        expect(await check(b), first ? 2 : 1);
        if (!purged) await b.run(empty);
        expect(names(b), {if (first) 'f0.bin', 'f1.bin'});
      }

      test('in the bin before the upload: a new one, it stays$how', () async {
        await binned(first: true);
      });

      test('in the bin after the upload: no second file$how', () async {
        await binned(first: false);
      });
    }

    test('its folder in the bin got a new node after the upload: the start of '
        'the term moves, the date in the bin does not (SYNC-5.3-b)', () async {
      final d = net.id();
      await b.run([folder(d, null, 'dir')]);
      final f = await uploadB(1, 'f0.bin', parent: d);
      await b.run([
        op('node.trash', {'node_id': d}),
      ]);
      net.clock += 5;
      final o = await orphan([1, 2], paths: ['dir/f0.bin', 'dir/f1.bin']);
      net.clock += 5;
      await b.run([folder(net.id(), d, 'new')]);
      later(25);
      expect(await check(b), 2);
      expect(nodeRow(b.engine.sql, f)!['purged'], 0);
      final live = rows(
        b,
        'SELECT node_id FROM nodes WHERE object_id = ? AND purged = 0',
        [o.first],
      );
      expect(live, hasLength(1), reason: 'the later upload has its node');
      expect(state(o.first), 0);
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
            [add, if (!bare) fileNode(net.id(), null, 'z', fresh)],
          ],
          nowMs: 0,
        )
        ..enqueue([fileNode(net.id(), null, 'y', fresh)], nowMs: 0);
      expect(a.engine.pendingOps().last.id('object_id'), bare ? old : fresh);
      a.engine.sql.exec('DELETE FROM pending_ops');
    }
  });

  /// [d] decides; its operations stay in the queue.
  Future<int> decide(SimDevice d) async {
    await d.pull();
    return Recovery(
      engine: d.engine,
      channel: net,
    ).adoptOrphans(clockMs ~/ 1000);
  }

  Future<SimDevice> third() async {
    final c = SimDevice(net, 'C', nowMs: () => clockMs);
    addTearDown(c.dispose);
    await c.run([register(c)]);
    return c;
  }

  group('SYNC-10-e: the decision is checked again at sealing:', () {
    for (final byOther in [true, false]) {
      test(
        'a file purged since stays deleted${byOther ? ', registered by '
                  'another check' : ''}',
        () async {
          final f = await uploadB(1, 'other.bin');
          final ids = await orphan([1, 2]);
          final c = await third();
          later(25);
          expect(await decide(b), 2);
          await c.run([
            op('node.rename', {'node_id': f, 'name': 'f0.bin'}),
            op('node.purge', {'node_id': f}),
          ]);
          if (byOther) expect(await check(c), 1);
          await b.settle();
          await c.pull();
          expect(names(b), {'f1.bin'});
          expect(names(c), {'f1.bin'});
          expect(state(ids[0]), 2);
          expect(b.hash, c.hash);
        },
      );
    }

    test('the bin emptied since: the file uploaded after stays', () async {
      final f = await uploadB(1, 'f0.bin');
      await b.run([
        op('node.trash', {'node_id': f}),
      ]);
      net.clock += 5;
      await orphan([1, 2]);
      final c = await third();
      later(25);
      expect(await decide(b), 2);
      await c.run([
        op('node.purge', {'node_id': f}),
      ]);
      await b.settle();
      expect(names(b), {'f0.bin', 'f1.bin'});
    });

    test('a file moved into a hidden folder since is not shown', () async {
      final f = await uploadB(1, 'other.bin');
      await orphan([1, 2]);
      final c = await third();
      later(25);
      await decide(b);
      final h = await hiddenFolder(c, 'secret');
      await c.run([
        op('node.move', {'node_id': f, 'parent_id': h}),
      ]);
      await b.settle();
      expect(names(b), {'other.bin', 'f1.bin'});
    });

    // The writer's file is a new version of z.bin.
    Future<void> versionOrphan() async {
      final z = await uploadB(9, 'z.bin');
      final base =
          rows(b, 'SELECT object_id FROM nodes WHERE node_id = ?', [
                z,
              ]).single['object_id']!
              as Uint8List;
      await a.pull();
      final batch = t.newBatch();
      for (final s in [1, 2]) {
        files['v$s'] = MemorySource(patternBytes(1000, s));
      }
      t
        ..enqueueUpload(
          assetKey: 'v1',
          name: 'z.bin',
          replaceNodeId: z,
          baseObjectId: base,
          batch: batch,
        )
        ..enqueueUpload(assetKey: 'v2', name: 'n.bin', batch: batch);
      await t.runAll();
      later(25);
    }

    for (final captions in [false, true]) {
      test('SYNC-4.5-i: the writer registered a new version since, no second '
          'file${captions ? ' (SYNC-6.5-b)' : ''}', () async {
        await versionOrphan();
        await b.pull();
        final r = Recovery(engine: b.engine, channel: net);
        expect(
          await (captions ? r.fromCaptions() : r.adoptOrphans(clockMs ~/ 1000)),
          2,
        );
        await a.settle();
        await b.settle();
        expect(names(b), {'z.bin', 'n.bin'});
      });
    }

    test('the same when the record of the writer comes first to the channel '
        'but after the sealing', () async {
      await versionOrphan();
      expect(await decide(b), 2);
      expect(
        b.engine.nextOutgoing(caughtUp: true, nowMs: clockMs)?.text,
        isNotNull,
      );
      await a.settle();
      b.engine.resetUnconfirmedSends();
      await both();
      expect(names(b), {'z.bin', 'n.bin'});
    });

    test('a file the user edited meanwhile keeps its node', () async {
      final f = await uploadB(1, 'other.bin');
      await orphan([1, 2]);
      final c = await third();
      later(25);
      await decide(b);
      final own = b.engine
          .pendingOps()
          .firstWhere((o) => o.fields['name'] == 'f0.bin')
          .id('node_id');
      b.engine.enqueue([
        op('node.rename', {'node_id': own, 'name': 'mine.bin'}),
      ], nowMs: clockMs);
      await c.run([
        op('node.purge', {'node_id': f}),
      ]);
      await b.settle();
      expect(names(b), {'mine.bin', 'f1.bin'});
    });

    test('SYNC-4.3-g: a file that loses its node leaves the pair', () async {
      final f = await uploadB(1, 'other.bin');
      final ids = await orphan([1, 2]);
      final c = await third();
      later(25);
      await b.pull();
      final old = net.id();
      await b.run([objectAdd(net, old), fileNode(net.id(), null, 'x', old)]);
      b.engine
        ..noteOwnUpload(ids[0], net.bytes(32), replaces: old)
        ..abandonOwnUpload(ids[0]);
      await decide(b);
      Object? adopted() => rows(
        b,
        'SELECT adopted FROM own_uploads WHERE object_id = ?',
        [ids[0]],
      ).single['adopted'];
      expect(adopted(), 1);
      await c.run([
        op('node.rename', {'node_id': f, 'name': 'f0.bin'}),
        op('node.purge', {'node_id': f}),
      ]);
      await b.pull();
      b.engine.nextOutgoing(caughtUp: true, nowMs: clockMs);
      expect(adopted(), 0);
    });
  });

  group('SYNC-10-e: the date of the rotation is not known:', () {
    Future<(SimDevice, List<Uint8List>)> joined(
      List<int> seeds, {
      bool hidden = false,
    }) async {
      final home = hidden ? await hiddenFolder(b, 'secret') : null;
      for (final s in seeds) {
        final f = await uploadB(s, 'f${s - 1}.bin', parent: home);
        await b.run([
          op('node.purge', {'node_id': f}),
        ]);
      }
      await rotate(b);
      final ids = await orphan([1, 2]);
      await b.snapshots.publish();
      await b.settle();
      final c = SimDevice(net, 'C', keyVersion: 2, nowMs: () => clockMs);
      addTearDown(c.dispose);
      expect(await c.join(), isNotNull);
      await c.run([register(c)]);
      expect(c.engine.lastRotation(), isNull);
      later(25);
      return (c, ids);
    }

    test('left to a device that knows it', () async {
      final (c, ids) = await joined([1]);
      expect(await check(c), 1);
      expect(names(c), {'f1.bin'});
      await b.pull();
      expect(state(ids[0]), isNull);
      expect(await check(b), 0);
      expect(state(ids[0]), 2);
      expect(names(b), {'f1.bin'});
    });

    test('a container with nothing else is left as a whole', () async {
      final (c, ids) = await joined([1, 2]);
      expect(await check(c), 0);
      expect(c.engine.pendingOps(), isEmpty);
      expect(rows(c, 'SELECT 1 FROM objects WHERE type = 7'), isEmpty);
      expect(await check(b), 0);
      expect(ids.map(state), [2, 2]);
    });

    test('a file deleted in a hidden folder is not shown, not after 14 days '
        'either', () async {
      final (c, ids) = await joined([1], hidden: true);
      expect(await check(c), 1);
      later(15 * 24);
      expect(await check(c), 0);
      expect(names(c), {'f1.bin'});
      await b.pull();
      expect(state(ids[0]), 2);
    });

    test('after 14 days decided without it: nothing is lost', () async {
      final (c, _) = await joined([1]);
      expect(await check(c), 1);
      later(12 * 24);
      expect(await check(c), 0);
      later(24);
      expect(await check(c), 1);
      expect(names(c), {'f0.bin', 'f1.bin'});
    });
  });

  test('SYNC-10-e: only an earlier rotation is known, the last one came in a '
      'snapshot', () async {
    final f = await uploadB(1, 'f0.bin');
    await b.run([
      op('node.purge', {'node_id': f}),
    ]);
    await rotate(b);
    await orphan([1, 2]);
    await b.snapshots.publish();
    await b.settle();
    final c = SimDevice(net, 'C', keyVersion: 2, nowMs: () => clockMs);
    addTearDown(c.dispose);
    expect(await c.join(), isNotNull);
    c.engine.sql.exec(
      'INSERT INTO key_rotations(msg_id, key_version, date) VALUES (1, 1, 1)',
    );
    await c.run([register(c)]);
    later(25);
    expect(await check(c), 1);
    expect(names(c), {'f1.bin'});
  });

  for (final hidden in [false, true]) {
    test(
      'SYNC-10-e, item 2: a live file whose bytes are gone is no deleted '
      'one${hidden ? '; in a hidden folder the copy goes there too' : ''}',
      () async {
        final ids = await orphan([1, 2]);
        final cid =
            a.engine
                    .pendingOps()
                    .firstWhere(
                      (o) =>
                          o.type == 'object.add' &&
                          bytesEqual(o.id('object_id'), ids[0]),
                    )
                    .fields['cid']!
                as Uint8List;
        final box = net.id(), first = net.id(), late = net.id(), n = net.id();
        final home = hidden ? await hiddenFolder(b, 'secret') : null;
        await b.run([
          containerAdd(net, box),
          fileIn(net, first, box, off: 10),
          fileNode(n, null, 'gone', first),
        ]);
        await b.run([
          op('node.purge', {'node_id': n}),
        ]);
        later(24 * 31);
        await b.run([
          op('object.gc', {'object_id': first}),
        ]);
        await b.run([
          op('object.gc', {'object_id': box}),
        ]);
        await b.run([
          fileIn(net, late, box, off: 300, cid: cid),
          fileNode(net.id(), home, 'live.bin', late),
        ]);
        expect(state(late), 3);
        await rotate(b);
        await check(b);
        expect(state(ids[0]), 0);
        expect(
          rows(b, 'SELECT parent_id FROM nodes WHERE object_id = ?', [
            ids[0],
          ]).single['parent_id'],
          home,
        );
      },
    );
  }

  group('SYNC-10-e: equal files of one directory are different files:', () {
    for (final moved in [false, true]) {
      test('one is deleted${moved ? ' after a re-encryption' : ''}, the other '
          'comes back', () async {
        final ids = await orphan([1, 1], paths: ['one/a.bin', 'two/b.bin']);
        await b.run(a.engine.pendingOps().sublist(0, 3));
        final f = nodeNamed(b, 'f0.bin');
        if (moved) {
          net.clock += 5;
          await b.run([
            op('object.reencrypt', {
              'old_object_id': ids[0],
              'new_object_id': net.id(),
              'fk': net.bytes(32),
              'parts': [
                {'msg_id': 1, 'part_hash': net.bytes(32)},
              ],
            }),
          ]);
        }
        await b.run([
          op('node.purge', {'node_id': f}),
        ]);
        later(25);
        expect(await check(b), 1);
        expect(names(b), {'b.bin'});
        expect(state(ids[1]), 0);
      });
    }

    test('at one path too', () async {
      await orphan([1, 1], paths: ['f.bin', 'f.bin']);
      later(25);
      expect(await check(b), 2);
      expect(names(b), {'f.bin', 'f (2).bin'});
    });
  });

  group('SYNC-10-e: two orphans of one upload in one check give each file '
      'once:', () {
    test('two containers', () async {
      final old = await orphan([1, 2]);
      final fresh = await orphan([1, 2]);
      later(25);
      expect(await check(b), 2);
      expect(names(b), {'f0.bin', 'f1.bin'});
      expect(old.map(state), [2, 2]);
      expect(fresh.skip(2).map(state), [0, 0]);
    });

    test('though their names are taken', () async {
      await uploadB(8, 'f0.bin');
      await orphan([1, 2]);
      await orphan([1, 2]);
      later(25);
      expect(await check(b), 2);
      expect(names(b), {'f0.bin', 'f0 (2).bin', 'f1.bin'});
    });

    test('a stand-alone file and a container', () async {
      // The caption has `c` when a file of the same size is known.
      await uploadB(8, 'z.bin');
      await a.pull();
      files['s'] = MemorySource(patternBytes(1000, 1));
      t.enqueueUpload(assetKey: 's', name: 'f0.bin', path: 'f0.bin');
      await t.runAll();
      await orphan([1, 2]);
      later(25);
      expect(await check(b), 2);
      expect(names(b), {'z.bin', 'f0.bin', 'f1.bin'});
    });
  });

  group('SYNC-10-e: the rest of a container whose files are hidden now', () {
    /// `Trip/f0.bin` is registered, `Trip/f1.bin` is not; B hides `Trip`.
    Future<Uint8List> hideTrip() async {
      await orphan([1, 2], paths: ['Trip/f0.bin', 'Trip/f1.bin']);
      final ops = a.engine.pendingOps();
      final trip = net.id();
      await b.run([
        folder(trip, null, 'Trip'),
        ops[0],
        ops[1],
        fileNode(net.id(), trip, 'f0.bin', ops[1].id('object_id')),
      ]);
      final h = await hiddenFolder(b, 'secret');
      await b.run([
        op('node.move', {'node_id': trip, 'parent_id': h}),
      ]);
      later(25);
      return trip;
    }

    Uint8List? parentOf(String name) =>
        rows(b, 'SELECT parent_id FROM nodes WHERE name = ?', [
              name,
            ]).single['parent_id']
            as Uint8List?;

    test('goes next to them', () async {
      final trip = await hideTrip();
      await check(b);
      expect(rows(b, "SELECT 1 FROM nodes WHERE name = 'Trip'"), hasLength(1));
      expect(parentOf('f1.bin'), trip);
    });

    test('goes to the hidden folder above when theirs is in the bin', () async {
      final trip = await hideTrip();
      await b.run([
        op('node.trash', {'node_id': trip}),
      ]);
      await check(b);
      expect(
        parentOf('f1.bin'),
        rows(
          b,
          "SELECT node_id FROM nodes WHERE name = 'secret'",
        ).single['node_id'],
      );
    });

    test('goes by its path when one of them is in the open tree', () async {
      final ids = await orphan([1, 2, 3], paths: ['d/a', 'd/b', 'd/c']);
      final ops = a.engine.pendingOps();
      final d = net.id();
      await b.run([
        folder(d, null, 'd'),
        ...ops.take(2),
        fileNode(net.id(), d, 'a', ids[0]),
        ops[3],
        fileNode(net.id(), d, 'b', ids[1]),
      ]);
      final h = await hiddenFolder(b, 'secret');
      await b.run([
        op('node.move', {'node_id': nodeNamed(b, 'a'), 'parent_id': h}),
      ]);
      later(25);
      await check(b);
      expect(
        rows(b, 'SELECT parent_id FROM nodes WHERE object_id = ?', [
          ids[2],
        ]).single['parent_id'],
        d,
      );
    });
  });

  test('SYNC-10-e: a container without a row is not remembered as read by a '
      'recovery', () async {
    await orphan([1, 2]);
    await both();
    final repacker = ContainerRepacker(
      engine: a.engine,
      channel: net,
      nowMs: () => clockMs,
    );
    await a.run([
      op('node.purge', {'node_id': nodeNamed(a, 'f0.bin')}),
    ]);
    later(24 * 31);
    await a.run([
      op('object.gc', {
        'object_id': rows(
          a,
          'SELECT object_id FROM objects WHERE type = 1 AND state = 2',
        ).single['object_id'],
      }),
    ]);
    expect(await repacker.run(clockMs ~/ 1000), 1);
    final fresh = boxOf(a);
    later(25);
    await b.pull();
    expect(await Recovery(engine: b.engine, channel: net).fromCaptions(), 0);
    expect(await check(b), 0);
    expect(state(fresh), 2);
  });

  test('SYNC-10-e: an upload task larger than the usual CBOR limit does not '
      'stop the check', () async {
    await orphan([1, 2]);
    b.engine.sql.exec('INSERT INTO upload_queue(item) VALUES (?)', [
      cborEncode({
        'm': [for (var i = 0; i < 100001; i++) 0],
      }),
    ]);
    later(25);
    expect(await decide(b), 2);
  });

  test('SYNC-10-e, SYNC-4.3-g: a sweep of the queue leaves the pair of an '
      'object.add without a node', () async {
    final old = net.id(), fresh = net.id();
    final old2 = net.id(), fresh2 = net.id();
    await a.run([objectAdd(net, old), fileNode(net.id(), null, 'x', old)]);
    a.engine
      ..noteOwnUpload(fresh, net.bytes(32), replaces: old)
      ..abandonOwnUpload(fresh)
      ..enqueueRegistration(
        containerId: net.id(),
        msgDate: 0,
        records: [
          [
            op('object.reencrypt', {
              'old_object_id': old2,
              'new_object_id': fresh2,
              'fk': net.bytes(32),
              'parts': <Object?>[],
              'in': {'o': net.id(), 'off': 10, 'len': 200},
            }),
          ],
        ],
        nowMs: 0,
        sentLocal: 0,
      )
      ..enqueueRegistration(
        containerId: net.id(),
        msgDate: 0,
        records: [
          [fileIn(net, fresh, net.id(), off: 10)],
        ],
        nowMs: 0,
      );
    later(13);
    a.engine.nextOutgoing(caughtUp: true, nowMs: clockMs);
    expect(a.engine.pendingOps().map((o) => o.type), ['object.add']);
    expect(
      rows(a, 'SELECT adopted FROM own_uploads WHERE object_id = ?', [
        fresh,
      ]).single['adopted'],
      0,
    );
  });
}
