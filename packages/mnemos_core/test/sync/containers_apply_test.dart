// Containers of small files in the index (INDEX_SYNC_SPEC.md 4.4, 4.5,
// 7.1–7.3; CRYPTO_SPEC.md 4.5, 5.7): `object.add` and `object.reencrypt`
// with `in`, `container.repack`, references and GC of containers.
import 'dart:math';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

void main() {
  setUpAll(initCrypto);

  late SimNet net;
  late SimDevice a, b;

  setUp(() async {
    net = SimNet(seed: 11);
    a = SimDevice(net, 'ПК');
    b = SimDevice(net, 'Телефон');
    await a.run([register(a)]);
    await b.run([register(b)]);
    await a.pull();
  });

  tearDown(() {
    a.dispose();
    b.dispose();
  });

  Future<void> both() async {
    await a.settle();
    await b.settle();
    await a.settle();
    expect(a.hash, b.hash, reason: 'replicas must converge');
  }

  int lastMsg() => net.messages.last.id;
  int state(Uint8List id) => objectState(a.engine.sql, id);
  Map<String, Object?> row(Uint8List id) => objectRow(a.engine.sql, id);

  // Offsets of three 200-byte files after a directory of 100 bytes.
  const o1 = 104, o2 = 304, o3 = 504, size = 704;

  /// Container [box] with files [f] (and their nodes [n]) in one record.
  Future<void> upload(Uint8List box, List<Uint8List> f, List<Uint8List> n) =>
      a.run([
        containerAdd(net, box, size: size),
        for (var i = 0; i < f.length; i++) ...[
          fileIn(net, f[i], box, off: o1 + 200 * i),
          fileNode(n[i], null, 'f$i.txt', f[i]),
        ],
      ]);

  /// Purges node [n] and collects its object [f] (SYNC-7.2-b; the 30 days
  /// and `device.seen` are the sender's conditions, not apply's).
  Future<int> purgeAndCollect(Uint8List n, Uint8List f) async {
    await a.run([
      op('node.purge', {'node_id': n}),
    ]);
    final purged = lastMsg();
    await a.run([
      op('object.gc', {'object_id': f}),
    ]);
    return purged;
  }

  group('schema (INDEX_SYNC_SPEC.md 4.4)', () {
    Map<String, Object?> box() => containerAdd(net, net.id()).toCbor();
    Map<String, Object?> file() =>
        fileIn(net, net.id(), net.id(), off: 4).toCbor();
    final part = {'msg_id': 1, 'part_hash': Uint8List(32)};

    test('container: one part, padded, no cid, media, in (CRYPTO-5.7-b, '
        'SYNC-4.5-b)', () {
      expect(Op.fromCbor(box()), isA<KnownOp>());
      expect(
        Op.fromCbor({...box(), 'size': maxContainerPlaintext}),
        isA<KnownOp>(),
      );
      for (final bad in [
        {...box(), 'size': maxContainerPlaintext + 1},
        {...box(), 'padded': false},
        {
          ...box(),
          'parts': [part, part],
        },
        {...box(), 'parts': <Object?>[]},
        {...box(), 'cid': Uint8List(32)},
        {
          ...box(),
          'media': {'width': 1},
        },
        {
          ...box(),
          'parts': <Object?>[],
          'in': {'o': Uint8List(16), 'off': 4, 'len': 112},
        },
      ]) {
        expect(Op.fromCbor(bad), isA<UnknownOp>(), reason: '$bad');
      }
    });

    test('in: no parts, files only, len ≥ 112, exact fields (SYNC-4.5-b)', () {
      expect(Op.fromCbor(file()), isA<KnownOp>());
      expect(Op.fromCbor({...file(), 'padded': true}), isA<KnownOp>());
      final noIn = file()..remove('in');
      for (final bad in [
        {
          ...file(),
          'parts': [part],
        },
        noIn,
        {...file(), 'type': 3},
        {...file(), 'type': 7},
        {
          ...file(),
          'in': {'o': Uint8List(16), 'off': 4, 'len': 111},
        },
        {
          ...file(),
          'in': {'o': Uint8List(16), 'off': 4},
        },
        {
          ...file(),
          'in': {'o': Uint8List(16), 'off': 4, 'len': 112, 'x': 1},
        },
        {
          ...file(),
          'in': {'o': Uint8List(15), 'off': 4, 'len': 112},
        },
      ]) {
        expect(Op.fromCbor(bad), isA<UnknownOp>(), reason: '$bad');
      }
    });

    test('object.reencrypt: parts xor in (SYNC-4.5-c)', () {
      final r = {
        't': 'object.reencrypt',
        'old_object_id': Uint8List(16),
        'new_object_id': Uint8List(16)..[0] = 1,
        'fk': Uint8List(32),
        'parts': <Object?>[],
        'in': {'o': Uint8List(16), 'off': 4, 'len': 112},
      };
      expect(Op.fromCbor(r), isA<KnownOp>());
      expect(
        Op.fromCbor({
          ...r,
          'parts': [part],
        }),
        isA<UnknownOp>(),
      );
      expect(Op.fromCbor(Map.of(r)..remove('in')), isA<UnknownOp>());
    });

    test('container.repack: entries not empty and distinct, old ≠ new '
        '(SYNC-7.3-d)', () {
      Map<String, Object?> e(int b) => {
        'object_id': Uint8List(16)..[0] = b,
        'off': 4 + 112 * (b - 5),
        'len': 112,
      };
      final r = {
        't': 'container.repack',
        'old_object_id': Uint8List(16),
        'new_object_id': Uint8List(16)..[1] = 1,
        'entries': [e(5), e(6)],
      };
      expect(Op.fromCbor(r), isA<KnownOp>());
      // Adjacent places do not overlap.
      expect(
        Op.fromCbor({
          ...r,
          'entries': [e(6), e(5)],
        }),
        isA<KnownOp>(),
      );
      for (final bad in [
        {...r, 'entries': <Object?>[]},
        {
          ...r,
          'entries': [e(5), e(5)],
        },
        {...r, 'new_object_id': Uint8List(16)},
        {
          ...r,
          'entries': [
            {...e(5), 'len': 100},
          ],
        },
        // Overlapping places in the new container.
        {
          ...r,
          'entries': [
            e(5),
            {...e(6), 'off': 115},
          ],
        },
      ]) {
        expect(Op.fromCbor(bad), isA<UnknownOp>(), reason: '$bad');
      }
    });
  });

  group('registration (SYNC-4.5-b)', () {
    test('container and its files in one record: rows, references', () async {
      final box = net.id(), f1 = net.id(), f2 = net.id();
      await upload(box, [f1, f2], [net.id(), net.id()]);
      await both();
      expect(state(box), 0);
      expect(row(box)['container'], isNull);
      for (final (f, off) in [(f1, o1), (f2, o2)]) {
        final r = row(f);
        expect(r['state'], 0);
        expect(r['container'], box);
        expect(r['container_off'], off);
        expect(r['container_len'], 200);
        expect(cborDecode(r['part_msg_ids']! as Uint8List), isEmpty);
        expect(cborDecode(r['part_hashes']! as Uint8List), isEmpty);
      }
    });

    test('a container without files waits in state 2; a file in a later '
        'record holds it (SYNC-7.1-r)', () async {
      final box = net.id(), f = net.id();
      await a.run([containerAdd(net, box, size: size)]);
      expect(state(box), 2);
      expect(row(box)['unref_since_msg'], lastMsg());
      await a.run([
        fileIn(net, f, box, off: o1),
        fileNode(net.id(), null, 'x', f),
      ]);
      await both();
      expect(state(box), 0);
      expect(row(box)['unref_since_msg'], isNull);
    });

    test('a file without a node holds its container from state 2 '
        '(SYNC-7.1-r)', () async {
      final box = net.id(), f = net.id();
      await a.run([
        containerAdd(net, box, size: size),
        fileIn(net, f, box, off: o1),
      ]);
      await both();
      expect(state(f), 2);
      expect(state(box), 0);
    });

    for (final (label, ops) in <(String, List<KnownOp> Function(SimNet))>[
      ('an unknown container', (n) => [fileIn(n, n.id(), n.id(), off: o1)]),
      (
        'a file, not a container',
        (n) {
          final other = n.id();
          return [objectAdd(n, other), fileIn(n, n.id(), other, off: 0)];
        },
      ),
      (
        'a len not of the file size (CRYPTO-5.7-d)',
        (n) {
          final box = n.id();
          return [
            containerAdd(n, box, size: size),
            fileIn(n, n.id(), box, off: o1, size: 50),
          ];
        },
      ),
      (
        'a len of the other padding (CRYPTO-5.6-a)',
        (n) {
          final box = n.id();
          final add = fileIn(n, n.id(), box, off: o1);
          return [
            containerAdd(n, box, size: size),
            KnownOp('object.add', {...add.fields, 'padded': true}),
          ];
        },
      ),
      (
        'a place beyond the container size',
        (n) {
          final box = n.id();
          return [
            containerAdd(n, box, size: size),
            fileIn(n, n.id(), box, off: size - 199),
          ];
        },
      ),
    ]) {
      test('in to $label: not understood, record rolled back, read-only '
          '(SYNC-4.2-u)', () async {
        final hash = b.hash;
        await a.run([folder(net.id(), null, 'before'), ...ops(net)]);
        await b.pull();
        expect(b.stopped?.reason, StopReason.readOnly);
        expect(b.hash, hash);
        expect(a.engine.readOnly, isTrue);
      });
    }

    test(
      'a file in a collected container is registered collected; in a '
      'container outside the mirror, outside it (SYNC-4.5-b, SYNC-7.3-b)',
      () async {
        final box = net.id(), f = net.id(), g = net.id();
        await upload(box, [f], [net.id()]);
        // State 3 and 4 are set by GC and by the channel switch; set directly.
        a.engine.sql.exec('UPDATE objects SET state = 3 WHERE object_id = ?', [
          box,
        ]);
        await a.run([
          fileIn(net, g, box, off: o2),
          fileNode(net.id(), null, 'late', g),
        ]);
        expect(state(g), 3);
        expect(row(g)['unref_since_msg'], isNull);
        a.engine.sql.exec('UPDATE objects SET state = 4 WHERE object_id = ?', [
          box,
        ]);
        final h = net.id();
        await a.run([
          fileIn(net, h, box, off: o3),
          fileNode(net.id(), null, 'mirror', h),
        ]);
        expect(state(h), 4);
        expect(state(box), 4);
      },
    );

    test('a repeated object.add with in is empty (5.2)', () async {
      final box = net.id(), f = net.id();
      await upload(box, [f], [net.id()]);
      final before = row(f);
      await a.run([fileIn(net, f, box, off: o2)]);
      expect(row(f), before);
    });
  });

  group('GC of files and containers (SYNC-7.1-r, SYNC-7.2-d)', () {
    test('the container dies with its last file and is unreferenced since '
        'the latest unref_since_msg of its files, not since the gc', () async {
      final box = net.id(), f1 = net.id(), f2 = net.id();
      final n1 = net.id(), n2 = net.id();
      await upload(box, [f1, f2], [n1, n2]);
      await purgeAndCollect(n1, f1);
      expect(state(f1), 3);
      expect(state(box), 0, reason: 'f2 still holds it');
      final purged2 = await purgeAndCollect(n2, f2);
      await both();
      expect(state(f2), 3);
      expect(row(f2)['unref_since_msg'], purged2, reason: 'kept after GC');
      expect(state(box), 2);
      expect(row(box)['unref_since_msg'], purged2);
      expect(row(box)['unref_since_msg'], lessThan(lastMsg()));
      await a.run([
        op('object.gc', {'object_id': box}),
      ]);
      await both();
      expect(state(box), 3);
    });

    test('a file in state 2 holds the container; a new reference brings '
        'the file back (SYNC-7.1-r)', () async {
      final box = net.id(), f = net.id(), n = net.id();
      await upload(box, [f], [n]);
      await a.run([
        op('node.purge', {'node_id': n}),
      ]);
      expect(state(f), 2);
      expect(state(box), 0);
      await a.run([fileNode(net.id(), null, 'again', f)]);
      await both();
      expect(state(f), 0);
    });

    test('files without unref_since_msg: the container counts from the '
        'gc (SYNC-7.1-r)', () async {
      final box = net.id(), f = net.id();
      await upload(box, [f], [net.id()]);
      // An adopted file may have no unref_since_msg; set directly.
      for (final d in [a, b]) {
        await d.pull();
        d.engine.sql.exec(
          'UPDATE objects SET state = 2, unref_since_msg = NULL '
          'WHERE object_id = ?',
          [f],
        );
      }
      await a.run([
        op('object.gc', {'object_id': f}),
      ]);
      expect(state(box), 2);
      expect(row(box)['unref_since_msg'], lastMsg());
    });
  });

  group('the same container registered twice (SYNC-4.5-b)', () {
    int nodesOf(Uint8List f) =>
        a.engine.sql.one(
              'SELECT COUNT(*) AS c FROM nodes WHERE object_id = ?',
              [f],
            )!['c']!
            as int;

    test('the writer\'s late group after an integrity check: one node per '
        'file, the repeated object.add empties node.create and node.version '
        'of the same record', () async {
      final box = net.id();
      final f = [net.id(), net.id()];
      final n = [net.id(), net.id()];
      // The integrity check of B adopts the container first (SYNC-10-e).
      await b.run([
        containerAdd(net, box, size: size),
        for (var i = 0; i < 2; i++) ...[
          fileIn(net, f[i], box, off: o1 + 200 * i),
          fileNode(net.id(), null, 'adopted $i.txt', f[i]),
        ],
      ]);
      // The writer's group, sealed in time, arrives later: f0 with its
      // node.create, f1 with a node.version of an existing node.
      final g = net.id();
      await a.run([objectAdd(net, g), fileNode(n[1], null, 'f1.txt', g)]);
      await a.run([
        containerAdd(net, box, size: size),
        fileIn(net, f[0], box, off: o1),
        fileNode(n[0], null, 'f0.txt', f[0]),
        fileIn(net, f[1], box, off: o1 + 200),
        op('node.version', {
          'node_id': n[1],
          'object_id': f[1],
          'base_object_id': g,
          'modified_at': 0,
        }),
      ]);
      await both();
      expect(nodesOf(f[0]), 1);
      expect(nodesOf(f[1]), 1);
      expect(nodeRow(a.engine.sql, n[0]), isNull);
      expect(nodeRow(a.engine.sql, n[1])!['object_id'], g);
    });

    test(
      'a node in a later record and a file without in are not touched',
      () async {
        final box = net.id(), f0 = net.id(), plain = net.id();
        await upload(box, [f0], [net.id()]);
        await a.run([objectAdd(net, plain)]);
        await a.run([fileIn(net, f0, box, off: o1), objectAdd(net, plain)]);
        await a.run([fileNode(net.id(), null, 'again.txt', f0)]);
        await a.run([
          objectAdd(net, plain),
          fileNode(net.id(), null, 'plain.txt', plain),
        ]);
        await both();
        expect(nodesOf(f0), 2);
        expect(nodesOf(plain), 1);
      },
    );
  });

  group('container.repack (SYNC-7.3-d)', () {
    late Uint8List box, f1, f2, f3, n2;
    setUp(() async {
      box = net.id();
      f1 = net.id();
      f2 = net.id();
      f3 = net.id();
      n2 = net.id();
      await upload(box, [f1, f2, f3], [net.id(), n2, net.id()]);
      await purgeAndCollect(n2, f2);
      await both();
    });

    List<KnownOp> repack(Uint8List to, List<Uint8List> files) => [
      containerAdd(net, to, size: 4 + 100 + 200 * files.length),
      containerRepack(box, to, [
        for (var i = 0; i < files.length; i++) (files[i], 104 + 200 * i, 200),
      ]),
    ];

    test('live files move with their place; the old container dies with '
        'the repack, the new one is held', () async {
      final to = net.id();
      await a.run(repack(to, [f1, f3]));
      await both();
      final msg = lastMsg();
      expect(row(f1)['container'], to);
      expect(row(f3)['container'], to);
      expect(row(f3)['container_off'], 304);
      expect(row(f2)['container'], box, reason: 'collected file stays');
      expect(state(box), 2);
      expect(row(box)['unref_since_msg'], msg);
      expect(state(to), 0);
      expect(row(to)['unref_since_msg'], isNull);
    });

    test('entries with a file collected earlier in channel order: empty, '
        'its container goes to GC', () async {
      final to = net.id();
      await a.run(repack(to, [f1, f2, f3]));
      await both();
      expect(row(f1)['container'], box);
      expect(state(box), 0);
      expect(state(to), 2);
    });

    test('entries missing a live file: empty', () async {
      final to = net.id();
      await a.run(repack(to, [f1]));
      expect(row(f1)['container'], box);
      expect(state(to), 2);
    });

    test('two devices repack at once: the first wins, the second is empty, '
        'replicas converge', () async {
      final x = net.id(), y = net.id();
      a.enqueue(repack(x, [f1, f3]));
      b.enqueue(repack(y, [f3, f1]));
      a.push();
      b.push();
      await both();
      expect(row(f1)['container'], x);
      expect(state(x), 0);
      expect(state(y), 2);
      expect(state(box), 2);
    });

    test('repack of a container no longer live: empty', () async {
      final x = net.id(), y = net.id();
      await a.run(repack(x, [f1, f3]));
      // x is live now, box is not: a late repack of box does nothing.
      await a.run(repack(y, [f1, f3]));
      expect(row(f1)['container'], x);
      expect(state(y), 2);
    });

    for (final (label, make) in <(String, List<KnownOp> Function())>[
      (
        'a new container that is not registered',
        () {
          final to = net.id();
          return [
            containerRepack(box, to, [(f1, 104, 200), (f3, 304, 200)]),
          ];
        },
      ),
      (
        'a new object that is not a container',
        () {
          final to = net.id();
          return [
            objectAdd(net, to),
            containerRepack(box, to, [(f1, 104, 200), (f3, 304, 200)]),
          ];
        },
      ),
      (
        'an entry with another nested length',
        () {
          final to = net.id();
          return [
            containerAdd(net, to, size: size),
            containerRepack(box, to, [(f1, 104, 201), (f3, 305, 200)]),
          ];
        },
      ),
      (
        'an entry beyond the new container',
        () {
          final to = net.id();
          return [
            containerAdd(net, to, size: 400),
            containerRepack(box, to, [(f1, 104, 200), (f3, 304, 200)]),
          ];
        },
      ),
    ]) {
      test('$label: not understood (SYNC-4.2-u)', () async {
        final ops = make();
        final hash = b.hash;
        await a.run(ops);
        await b.pull();
        expect(b.stopped?.reason, StopReason.readOnly);
        expect(b.hash, hash);
      });
    }

    /// The repack into [to] did nothing to `box` and marked [to].
    Future<void> expectEmpty(Uint8List to) async {
      await both();
      for (final d in [a, b]) {
        expect(d.engine.readOnly, isFalse);
        expect(d.stopped, isNull);
      }
      expect(row(f1)['container'], box);
      expect(row(f3)['container'], box);
      expect(state(box), 0);
      expect(row(box)['repacked'], 0, reason: 'only `new` is marked');
      expect(row(to)['repacked'], 1);
    }

    test('`new` registered by another device before the sealed record of '
        'the repack arrives: empty, nobody stops (SYNC-4.1-d)', () async {
      final to = net.id();
      a.enqueue(repack(to, [f1, f3]));
      a.push(lost: true); // sealed, never reached the channel
      final add = containerAdd(net, to, size: 504);
      await b.run([add]);
      expect(objectRow(b.engine.sql, to)['repacked'], 0);
      await expectEmpty(to);
      expect(state(to), 2, reason: 'nobody holds it');
      expect(row(to)['created_by'], b.deviceId);
      // The other device then repacks into a container of its own.
      await b.run(repack(net.id(), [f1, f3]));
      await both();
      expect(state(box), 2);
    });

    test('`new` registered earlier: empty also when it was collected, holds '
        'a file, or its row makes the entries too long', () async {
      final gone = net.id(), held = net.id(), small = net.id(), g = net.id();
      await b.run([containerAdd(net, gone, size: size)]);
      await b.run([
        op('object.gc', {'object_id': gone}),
      ]);
      await b.run([
        containerAdd(net, held, size: size),
        fileIn(net, g, held, off: o1),
        fileNode(net.id(), null, 'g.txt', g),
      ]);
      await b.run([containerAdd(net, small, size: 304)]);
      await a.pull();
      for (final to in [gone, held, small]) {
        await a.run(repack(to, [f1, f3]));
        await expectEmpty(to);
      }
      expect([state(gone), state(held), state(small)], [3, 0, 2]);
      expect(row(g)['container'], held);
    });

    test('`new` taken earlier in the same record: empty (a second repack '
        'into it, a file in it)', () async {
      final g = net.id(), h = net.id(), to = net.id(), other = net.id();
      final taken = net.id();
      await a.run([
        containerAdd(net, other, size: size),
        fileIn(net, g, other, off: o1),
        fileNode(net.id(), null, 'g.txt', g),
        containerAdd(net, to, size: size),
        containerRepack(other, to, [(g, 504, 200)]),
        containerRepack(box, to, [(f1, 104, 200), (f3, 304, 200)]),
      ]);
      await expectEmpty(to);
      expect(row(g)['container'], to);
      expect(row(other)['repacked'], 1);
      await a.run([
        containerAdd(net, taken, size: size),
        fileIn(net, h, taken, off: 504),
        containerRepack(box, taken, [(f1, 104, 200), (f3, 304, 200)]),
      ]);
      await expectEmpty(taken);
    });

    test('an empty repack marks `new` for the other reasons too: a file '
        'collected first, a file missing, `old` not live', () async {
      final late = net.id(), less = net.id(), dead = net.id();
      await a.run(repack(less, [f1]));
      await expectEmpty(less);
      await a.run(repack(late, [f1, f2, f3]));
      await expectEmpty(late);
      await a.run(repack(net.id(), [f1, f3]));
      expect(state(box), 2);
      await a.run(repack(dead, [f1, f3]));
      await both();
      expect(row(dead)['repacked'], 1);
      expect([state(late), state(less), state(dead)], [2, 2, 2]);
      // Live by a late file: still marked, on both devices.
      final g = net.id();
      await b.run([
        fileIn(net, g, late, off: o1),
        fileNode(net.id(), null, 'g.txt', g),
      ]);
      await both();
      expect((state(late), row(late)['repacked']), (0, 1));
    });

    test('an applied repack marks the old container, and the mark stays: '
        'live again by a late file, repacked again, collected, in a '
        'snapshot (SYNC-6.1-a)', () async {
      final x = net.id(), y = net.id(), late = net.id();
      await a.run(repack(x, [f1, f3]));
      expect(row(box)['repacked'], 1);
      expect(row(x)['repacked'], 0);
      await b.pull();
      await b.run([
        fileIn(net, late, box, off: o2),
        fileNode(net.id(), null, 'late.txt', late),
      ]);
      await both();
      expect(state(box), 0);
      expect(row(box)['repacked'], 1);
      await a.run(repack(y, [late]));
      expect(row(late)['container'], y);
      expect(state(box), 2);
      await a.run([
        op('object.gc', {'object_id': box}),
      ]);
      await both();
      expect(row(box)['repacked'], 1);
      expect(state(box), 3);
      await a.snapshots.publish();
      final c = SimDevice(net, 'Новый');
      addTearDown(c.dispose);
      expect(await c.join(), isNotNull, reason: 'from the snapshot');
      await a.settle();
      await c.settle();
      expect(c.hash, a.hash);
      expect(objectRow(c.engine.sql, box)['repacked'], 1);
    });

    test('then the old container is collected; files of the new one keep '
        'it alive (SYNC-7.2-d)', () async {
      final to = net.id();
      await a.run(repack(to, [f1, f3]));
      await a.run([
        op('object.gc', {'object_id': box}),
      ]);
      await both();
      expect(state(box), 3);
      expect(state(to), 0);
      expect(state(f1), 0);
    });
  });

  // The same journal read by a device restoring from an emergency mirror
  // map: purges by the trash term are skipped (SYNC-12.2-b).
  group('container.repack after a skipped purge (SYNC-12.2-b)', () {
    late Uint8List box, to, f1, f2, f3, n1, n2, n3;
    late SimDevice c;

    setUp(() async {
      [box, to, f1, f2, f3, n1, n2, n3] = [
        for (var i = 0; i < 8; i++) net.id(),
      ];
      await upload(box, [f1, f2, f3], [n1, n2, n3]);
      await a.run([
        op('node.trash', {'node_id': n2}),
      ]);
      net.clock += 31 * 24 * 3600;
      c = SimDevice(net, 'Новый');
      addTearDown(c.dispose);
    });

    KnownOp purge(Uint8List n) =>
        op('node.purge', {'node_id': n, 'expired': true});
    KnownOp gc(Uint8List o) => op('object.gc', {'object_id': o});
    List<KnownOp> repack(List<Uint8List> live) => [
      containerAdd(net, to, size: size),
      containerRepack(box, to, [
        for (final (i, f) in live.indexed) (f, o1 + 200 * i, 200),
      ]),
    ];
    Future<void> emergency() async {
      c.engine.rewindForEmergency();
      await c.pull();
    }

    Map<String, Object?> there(Uint8List id) => objectRow(c.engine.sql, id);
    // Every file the channel still has lies in the same container.
    void sameLive() {
      for (final f in [f1, f2, f3]) {
        if (state(f) != 0) continue;
        expect(there(f)['state'], 0);
        expect(there(f)['container'], row(f)['container']);
      }
    }

    test('the live files move, the collected one stays as it was', () async {
      await a.run([purge(n2)]);
      await a.run([gc(f2)]);
      await a.run(repack([f1, f3]));
      expect(row(f1)['container'], to);
      await emergency();
      sameLive();
      expect(nodeRow(c.engine.sql, n2)!['purged'], 0);
      expect(there(f2)['state'], 0);
      expect(there(f2)['container'], box);
      expect((there(box)['state'], there(box)['repacked']), (0, 1));
      expect(there(to)['state'], 0);
    });

    test('purged but not collected yet: the repack names it', () async {
      await a.run([purge(n2)]);
      await a.run(repack([f1, f2, f3]));
      expect(row(f2)['container'], to);
      await emergency();
      sameLive();
      expect(there(f2)['container'], to);
    });

    test('a repack empty in the channel is empty here too: built before '
        'the collection', () async {
      await a.run([purge(n2)]);
      await a.run([gc(f2)]);
      await a.run(repack([f1, f2, f3]));
      expect(row(f1)['container'], box);
      await emergency();
      sameLive();
    });

    test('a file somebody else holds is not taken for collected', () async {
      final other = net.id();
      await a.run([purge(n2), fileNode(other, null, 'копия.txt', f2)]);
      await a.run([gc(f2)]); // empty in the channel
      expect(state(f2), 0);
      await a.run(repack([f1, f2, f3]));
      expect(row(f2)['container'], to);
      await emergency();
      sameLive();
    });

    test('nor is one that a copy of a file deleted by hand holds', () async {
      await a.run([
        op('node.purge', {'node_id': n2}),
      ]);
      await a.run([
        op('node.revert', {'node_id': n2, 'object_id': f2}),
      ]);
      await a.run([gc(f2)]); // empty in the channel
      expect(state(f2), 0);
      await a.run(repack([f1, f2, f3]));
      expect(row(f2)['container'], to);
      await emergency();
      sameLive();
    });

    test('a compaction leaves a gap unless its snapshot is loaded or another '
        'one reaches as far (SYNC-12.2-c)', () async {
      final s = net.id(), other = net.id(), upto = lastMsg();
      await a.run([
        op('history.compact', {
          'snapshot_object': s,
          'upto_msg': upto,
          'state_hash': Uint8List(32),
        }),
      ]);
      await emergency();
      bool gap(Uint8List? loaded, int to) => c.engine.historyGap(loaded, to);
      expect([gap(s, 0), gap(other, upto)], [false, false]);
      expect([gap(other, upto - 1), gap(null, 0)], [true, true]);
    });

    for (final how in ['an old version', 'a file being sent']) {
      test('nor is one that $how of somebody else holds', () async {
        final other = net.id(), next = net.id();
        await a.run([
          if (how == 'an old version') ...[
            objectAdd(net, next),
            fileNode(other, null, 'копия.txt', f2),
            op('node.version', {
              'node_id': other,
              'object_id': next,
              'base_object_id': f2,
              'modified_at': 1,
            }),
          ] else
            op('device.send', {
              'send_id': net.id(),
              'to_device': b.deviceId,
              'kind': 0,
              'object_id': f2,
              'name': 'f1.txt',
            }),
        ]);
        await a.run([purge(n2)]);
        await a.run([gc(f2)]); // empty in the channel
        expect(state(f2), 0);
        await a.run(repack([f1, f2, f3]));
        expect(row(f2)['container'], to);
        await emergency();
        sameLive();
      });
    }

    test(
      'a file added to the old container later still makes it empty',
      () async {
        final late = net.id();
        await a.run([purge(n2)]);
        await a.run([gc(f2)]);
        await a.run([
          fileIn(net, late, box, off: o2),
          fileNode(net.id(), null, 'late.txt', late),
        ]);
        await a.run(repack([f1, f3]));
        expect(row(f1)['container'], box);
        await emergency();
        sameLive();
      },
    );

    for (final how in [
      'a late untrash',
      'an empty purge',
      'a late untrash and purge',
    ]) {
      test('edited, then deleted for good by hand: the copy made only here '
          'does not hold it ($how)', () async {
        final edited = net.id(), last = net.id();
        if (how != 'an empty purge') {
          await a.run([purge(n2)]);
          await a.run([
            gc(f2), // so the restore is empty in the channel (SYNC-5.3-r)
            op('node.untrash', {'node_id': n2}),
          ]);
        } else {
          await a.run([
            op('setting.set', {
              'scope': 'profile',
              'key': 'trash_days',
              'value': 60,
            }),
          ]);
          await a.run([purge(n2)]);
        }
        KnownOp edit(Uint8List node, Uint8List object, Uint8List base) =>
            op('node.version', {
              'node_id': node,
              'object_id': object,
              'base_object_id': base,
              'modified_at': 1,
            });
        // Both versions are files of the container (apply takes any offset).
        await a.run([fileIn(net, edited, box, off: o2), edit(n2, edited, f2)]);
        final node =
            a.engine.sql.one(
                  'SELECT node_id FROM nodes WHERE object_id = ? AND purged = 0',
                  [edited],
                )!['node_id']!
                as Uint8List;
        if (how == 'a late untrash and purge') {
          await a.run([
            op('node.purge', {'node_id': n2}), // empty in the channel
          ]);
        }
        await a.run([
          fileIn(net, last, box, off: o2),
          edit(node, last, edited),
        ]);
        await a.run([
          op('node.purge', {'node_id': node}),
        ]);
        await a.run([
          for (final o in [f2, edited, last]) gc(o),
        ]);
        expect([state(f2), state(edited), state(last)], [3, 3, 3]);
        await a.run(repack([f1, f3]));
        expect(row(f1)['container'], to);
        await emergency();
        sameLive();
      });
    }

    test('a purged folder: its files too', () async {
      final dir = net.id();
      await a.run([
        folder(dir, null, 'папка'),
        op('node.untrash', {'node_id': n2}),
        op('node.move', {'node_id': n2, 'parent_id': dir}),
        op('node.trash', {'node_id': dir}),
      ]);
      net.clock += 31 * 24 * 3600;
      await a.run([purge(dir)]);
      await a.run([gc(f2)]);
      await a.run(repack([f1, f3]));
      expect(row(f1)['container'], to);
      await emergency();
      sameLive();
    });
  });

  group('content put into what a skipped purge left in the bin '
      '(SYNC-12.2-b)', () {
    late Uint8List dir, f, o;
    late SimDevice c;

    setUp(() async {
      [dir, f, o] = [for (var i = 0; i < 3; i++) net.id()];
      await a.run([
        folder(dir, null, 'папка'),
        objectAdd(net, o),
        fileNode(f, dir, 'f.txt', o),
        op('node.trash', {'node_id': dir}),
      ]);
      net.clock += 31 * 24 * 3600;
      c = SimDevice(net, 'Новый');
      addTearDown(c.dispose);
    });

    KnownOp purge() => op('node.purge', {'node_id': dir, 'expired': true});
    KnownOp edit(Uint8List node, Uint8List object, Uint8List base) =>
        op('node.version', {
          'node_id': node,
          'object_id': object,
          'base_object_id': base,
          'modified_at': 1,
        });
    Uint8List holder(SimDevice d, Uint8List object) =>
        d.engine.sql.one(
              'SELECT node_id FROM nodes WHERE object_id = ? AND purged = 0',
              [object],
            )!['node_id']!
            as Uint8List;
    Future<void> emergency() async {
      c.engine.rewindForEmergency();
      await c.pull();
    }

    Map<String, Object?> there(Uint8List id) => nodeRow(c.engine.sql, id)!;

    test('an edit, a revert and a further edit of the copy', () async {
      final p1 = net.id(), p2 = net.id();
      await a.run([purge()]);
      await a.run([
        objectAdd(net, p1),
        edit(f, p1, o),
        op('node.revert', {'node_id': f, 'object_id': o}),
      ]);
      final copy = holder(a, p1), reverted = holder(a, o);
      await a.run([objectAdd(net, p2), edit(copy, p2, p1)]);
      await emergency();
      for (final (node, object) in [(copy, p2), (reverted, o)]) {
        expect(there(node)['object_id'], object);
        expect(there(node)['parent_id'], lostFolderId);
        expect(there(node)['trashed_at'], isNull);
      }
      expect(there(f)['object_id'], o);
      expect(there(dir)['trashed_at'], isNotNull);
    });

    test('a new file and a moved one are live', () async {
      final made = net.id(), moved = net.id(), o2 = net.id(), o3 = net.id();
      await a.run([
        objectAdd(net, o2),
        objectAdd(net, o3),
        fileNode(moved, null, 'moved.txt', o3),
      ]);
      await a.run([purge()]);
      await a.run([
        fileNode(made, dir, 'made.txt', o2),
        op('node.move', {'node_id': moved, 'parent_id': dir}),
      ]);
      await emergency();
      for (final n in [made, moved]) {
        expect(there(n)['parent_id'], lostFolderId);
        expect(there(n)['parent_id'], nodeRow(a.engine.sql, n)!['parent_id']);
      }
    });

    test('in a hidden folder: the copy and the new file stay hidden', () async {
      final made = net.id(), o2 = net.id(), p1 = net.id();
      await a.run([
        op('node.set', {'node_id': dir, 'hidden': true}),
        objectAdd(net, o2),
        objectAdd(net, p1),
      ]);
      await a.run([purge()]);
      await a.run([fileNode(made, dir, 'made.txt', o2), edit(f, p1, o)]);
      await emergency();
      for (final n in [made, holder(a, p1)]) {
        expect(there(n)['parent_id'], hiddenFolderId);
      }
    });

    test('restored here, an erased tombstone in the channel: edits of the copy are '
        'kept', () async {
      final p1 = net.id(), p2 = net.id(), p3 = net.id();
      await a.run([purge()]);
      await a.run([
        op('object.gc', {'object_id': o}),
        op('node.untrash', {'node_id': dir}), // not [f] (SYNC-5.3-r)
        objectAdd(net, p1),
        edit(f, p1, o),
      ]);
      final copy = holder(a, p1);
      await a.run([objectAdd(net, p2), edit(copy, p2, p1)]);
      await a.run([objectAdd(net, p3), edit(copy, p3, p2)]);
      await emergency();
      expect(there(f)['object_id'], p1);
      expect(there(f)['trashed_at'], isNull);
      for (final p in [p2, p3]) {
        expect(there(holder(c, p))['parent_id'], lostFolderId);
        expect(objectState(c.engine.sql, p), 0);
      }
    });

    test('an edit of a copy only the channel made, when its content is an '
        'old version here', () async {
      final p1 = net.id(), p2 = net.id(), p3 = net.id();
      await a.run([purge()]);
      await a.run([
        op('object.gc', {'object_id': o}),
        op('node.untrash', {'node_id': dir}), // not [f] (SYNC-5.3-r)
        objectAdd(net, p1),
        objectAdd(net, p2),
        objectAdd(net, p3),
        edit(f, p1, o),
      ]);
      final copy = holder(a, p1);
      await a.run([edit(f, p2, p1)]);
      await a.run([edit(copy, p3, p1)]);
      await emergency();
      expect(there(f)['object_id'], p2);
      expect(there(holder(c, p3))['parent_id'], lostFolderId);
    });

    for (final split in [false, true]) {
      test('a conflict decision makes the same copy '
          '(${split ? 'split' : 'keep'})', () async {
        final p1 = net.id(), p2 = net.id();
        await a.run([
          op('node.untrash', {'node_id': dir}),
          objectAdd(net, p1),
          objectAdd(net, p2),
          edit(f, p1, o),
          edit(f, p2, o),
        ]);
        expect(a.engine.sql.select('SELECT 1 FROM conflicts'), isNotEmpty);
        await a.run([
          op('node.trash', {'node_id': dir}),
        ]);
        net.clock += 31 * 24 * 3600;
        await a.run([purge()]);
        await a.run([
          op('conflict.resolve', {
            'node_id': f,
            if (split)
              'split': [
                {'object_id': p1, 'new_node_id': net.id()},
              ]
            else
              'keep': p1,
          }),
        ]);
        await emergency();
        final copy = there(holder(a, p1));
        expect(copy['object_id'], p1);
        expect(copy['parent_id'], lostFolderId);
      });
    }

    test('the copy of a hidden file stays hidden though a visible file, '
        'made earlier, has the same content', () async {
      final open = net.id();
      final p1 = net.id(), p2 = net.id();
      await a.run([
        objectAdd(net, p1),
        fileNode(open, null, 'open.txt', p1),
        op('node.set', {'node_id': dir, 'hidden': true}),
      ]);
      await a.run([purge()]);
      await a.run([
        op('object.gc', {'object_id': o}),
        op('node.untrash', {'node_id': dir}), // not [f] (SYNC-5.3-r)
        edit(f, p1, o),
      ]);
      final copy =
          a.engine.sql.one(
                'SELECT node_id FROM nodes WHERE object_id = ? AND '
                'node_id != ? AND purged = 0',
                [p1, open],
              )!['node_id']!
              as Uint8List;
      expect(nodeRow(a.engine.sql, copy)!['parent_id'], hiddenFolderId);
      await a.run([objectAdd(net, p2), edit(copy, p2, p1)]);
      await emergency();
      expect(there(holder(c, p2))['parent_id'], hiddenFolderId);
      expect(there(holder(c, p2))['name'], 'f.txt');
    });

    test('a purge empty without any date leaves the folder alone', () async {
      final made = net.id(), o2 = net.id();
      await a.run([
        op('node.untrash', {'node_id': dir}),
      ]);
      await a.run([purge()]);
      await a.run([
        op('node.trash', {'node_id': dir}),
        objectAdd(net, o2),
        fileNode(made, dir, 'made.txt', o2),
      ]);
      await emergency();
      expect(there(made)['parent_id'], dir);
    });
  });

  test('the new container is known across rules of one record: one '
      'context per record, not per rules instance (rules.upgrade)', () async {
    final box = net.id(), f = net.id(), to = net.id();
    await upload(box, [f], [net.id()]);
    ApplyContext ctx({Set<String>? added}) => ApplyContext(
      msgId: net.top + 1,
      date: net.clock,
      dev: a.deviceId,
      sealedKeyVersion: 1,
      addedInRecord: added,
    );
    final record = ctx();
    rulesFor(
      1,
      a.engine.sql,
      crypto,
    ).apply(containerAdd(net, to, size: 304), record);
    final repack = containerRepack(box, to, [(f, 104, 200)]);
    expect(
      rulesFor(1, a.engine.sql, crypto).apply(repack, ctx()),
      isFalse,
      reason: 'another record: registered earlier',
    );
    expect(rulesFor(1, a.engine.sql, crypto).apply(repack, record), isTrue);
    expect(row(f)['container'], to);
  });

  group('file operations on an object that is not a file (SYNC-4.2-u)', () {
    late Uint8List box, f;
    setUp(() async {
      box = net.id();
      f = net.id();
      await upload(box, [f], [net.id()]);
      await b.pull();
    });

    for (final (label, make)
        in <(String, KnownOp Function(Uint8List, Uint8List))>[
          (
            'node.create of a container',
            (box, f) => fileNode(net.id(), null, 'c', box),
          ),
          (
            'node.version to a container',
            (box, f) => op('node.version', {
              'node_id': net.id(),
              'object_id': box,
              'base_object_id': f,
              'modified_at': 1,
            }),
          ),
          (
            'node.revert to a container',
            (box, f) =>
                op('node.revert', {'node_id': net.id(), 'object_id': box}),
          ),
          (
            'object.set_cid of a container',
            (box, f) =>
                op('object.set_cid', {'object_id': box, 'cid': net.bytes(32)}),
          ),
          (
            'object.reencrypt of a container (CRYPTO-4.5-g)',
            (box, f) => op('object.reencrypt', {
              'old_object_id': box,
              'new_object_id': net.id(),
              'fk': net.bytes(32),
              'parts': [
                {'msg_id': 5, 'part_hash': net.bytes(32)},
                {'msg_id': 6, 'part_hash': net.bytes(32)},
              ],
            }),
          ),
        ]) {
      test('$label: not understood', () async {
        final hash = b.hash;
        await a.run([make(box, f)]);
        await b.pull();
        expect(b.stopped?.reason, StopReason.readOnly);
        expect(b.hash, hash);
      });
    }

    for (final type in [3, 6]) {
      test('a node first, then object.reencrypt of a pack (type $type) into '
          'its object_id: not understood (adversary #105, recheck)', () async {
        final pack = net.id(), x = net.id();
        await a.run([objectAdd(net, pack, type: type)]);
        await b.pull();
        final hash = b.hash;
        await a.run([
          fileNode(net.id(), null, 'x', x),
          op('object.reencrypt', {
            'old_object_id': pack,
            'new_object_id': x,
            'fk': net.bytes(32),
            'parts': [
              {'msg_id': 5, 'part_hash': net.bytes(32)},
            ],
          }),
        ]);
        await b.pull();
        expect(b.stopped?.reason, StopReason.readOnly);
        expect(b.hash, hash);
      });
    }

    for (final (label, type) in [('a container', 7), ('a pack', 3)]) {
      test('a node first, then object.add of $label under its object_id: '
          'not understood (adversary #105, recheck)', () async {
        final x = net.id();
        final hash = b.hash;
        await a.run([
          fileNode(net.id(), null, 'x', x),
          type == 7
              ? containerAdd(net, x, size: size)
              : objectAdd(net, x, type: 3),
        ]);
        await b.pull();
        expect(b.stopped?.reason, StopReason.readOnly);
        expect(b.hash, hash);
      });
    }
  });

  group('object.reencrypt with in (SYNC-4.5-c, CRYPTO-4.5-g)', () {
    test('references move to the new nested object; the old file still '
        'holds the old container until its GC', () async {
      final box = net.id(), f = net.id(), n = net.id();
      await upload(box, [f], [n]);
      final box2 = net.id(), f2 = net.id();
      await a.run([
        containerAdd(net, box2, size: size),
        op('object.reencrypt', {
          'old_object_id': f,
          'new_object_id': f2,
          'fk': net.bytes(32),
          'parts': <Object?>[],
          'in': {'o': box2, 'off': o1, 'len': 200},
        }),
      ]);
      final moved = lastMsg();
      await both();
      expect(nodeRow(a.engine.sql, n)!['object_id'], f2);
      expect(row(f2)['container'], box2);
      expect(row(f2)['container_off'], o1);
      expect(row(f2)['size'], row(f)['size']);
      expect(state(f2), 0);
      expect(state(box2), 0);
      expect(state(f), 2);
      expect(state(box), 0, reason: 'held by the old file in state 2');
      await a.run([
        op('object.gc', {'object_id': f}),
      ]);
      await both();
      expect(state(box), 2);
      expect(
        row(box)['unref_since_msg'],
        moved,
        reason: 'collected right after its files, not 30 days later',
      );
    });

    KnownOp reenc(
      Uint8List from,
      Uint8List to,
      Uint8List? into, [
      int o = o1,
    ]) => op('object.reencrypt', {
      'old_object_id': from,
      'new_object_id': to,
      'fk': net.bytes(32),
      'parts': <Object?>[
        if (into == null) {'msg_id': 5, 'part_hash': net.bytes(32)},
      ],
      if (into != null) 'in': {'o': into, 'off': o, 'len': 200},
    });
    bool known(Uint8List id) =>
        a.engine.sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [id]);

    test('a file that is there never moves where the bytes are gone: the '
        'operation is empty, and a later move works (INVARIANTS.md #14)', () async {
      final box = net.id(), f = net.id(), g = net.id();
      final n = net.id(), ng = net.id();
      await upload(box, [f, g], [n, ng]);
      await a.run([fileNode(net.id(), null, 'ссылка.txt', f)]);
      // Collected, and outside the mirror (set here as a move does it).
      final dead = net.id(), outside = net.id();
      await a.run([
        containerAdd(net, dead, size: size),
        containerAdd(net, outside, size: size),
      ]);
      await both();
      await upload(dead, const [], const []);
      await a.run([
        op('object.gc', {'object_id': dead}),
      ]);
      await both();
      for (final d in [a, b]) {
        d.engine.sql.exec('UPDATE objects SET state = 4 WHERE object_id = ?', [
          outside,
        ]);
        if (objectState(d.engine.sql, dead) != 3) {
          d.engine.sql.exec(
            'UPDATE objects SET state = 3 WHERE object_id = ?',
            [dead],
          );
        }
      }
      String rows() =>
          '${[
            for (final t in ['objects', 'nodes', 'versions', 'thumbs', 'texts', 'media'])
              for (final r in a.engine.sql.select('SELECT * FROM $t ORDER BY 1, 2')) r.values,
          ]}';
      final before = rows();
      final to = net.id();
      await a.run([reenc(f, to, dead), reenc(f, to, outside)]);
      await both();
      expect(rows(), before);
      expect(known(to), isFalse);
      // The same id is still free for a container that is there.
      final good = net.id();
      await a.run([containerAdd(net, good, size: size), reenc(f, to, good)]);
      await both();
      expect(nodeRow(a.engine.sql, n)!['object_id'], to);
      expect((state(to), state(f), state(good)), (0, 2, 0));

      // In state 2 its bytes are there too.
      final still = rows();
      await a.run([reenc(f, net.id(), dead, o2), reenc(f, net.id(), outside)]);
      await both();
      expect(rows(), still);

      // The old bytes are gone as well: registered with the state of its
      // place, as before.
      for (final (from, was) in [(g, 3), (g, 4)]) {
        if (was > 2) {
          for (final d in [a, b]) {
            d.engine.sql.exec(
              'UPDATE objects SET state = ? WHERE object_id = ?',
              [was, from],
            );
          }
        }
        for (final (at, expected) in [(dead, 3), (outside, 4)]) {
          final late = net.id();
          await a.run([reenc(from, late, at, o2)]);
          await both();
          expect(state(late), expected, reason: '$was into $expected');
        }
      }
    });

    test('a file purged by the term, then moved where the bytes are gone: a '
        'late node.untrash brings it back whole (SYNC-5.3-r)', () async {
      final box = net.id(), f = net.id(), n = net.id(), dead = net.id();
      final keep = net.id(), nk = net.id();
      await upload(box, [f, keep], [n, nk]);
      await upload(dead, const [], const []);
      await a.run([
        op('object.gc', {'object_id': dead}),
        op('node.trash', {'node_id': n}),
      ]);
      await both();
      expect(state(dead), 3);
      net.clock += 31 * 24 * 3600;
      await a.run([
        op('node.purge', {'node_id': n, 'expired': true}),
      ]);
      expect(state(f), 2);
      final to = net.id();
      await a.run([reenc(f, to, dead)]);
      await b.run([
        op('node.untrash', {'node_id': n}),
      ]);
      await both();
      expect(nodeRow(a.engine.sql, n)!['object_id'], f);
      expect((state(f), state(box), known(to)), (0, 0, false));
      // Two moves of one file into containers that are there still converge.
      final c1 = net.id(), c2 = net.id(), t1 = net.id(), t2 = net.id();
      await a.run([containerAdd(net, c1, size: size), reenc(f, t1, c1)]);
      await b.run([containerAdd(net, c2, size: size), reenc(f, t2, c2)]);
      await both();
      expect((state(t1), state(f), state(t2)), (0, 2, 2));
    });

    test('random moves, purges, returns and collections: no content is lost '
        'by a move, and a device from a snapshot agrees', () async {
      for (var seed = 1; seed <= 25; seed++) {
        final rnd = Random(seed);
        T any<T>(List<T> l) => l[rnd.nextInt(l.length)];
        final boxes = <Uint8List>[], files = <Uint8List>[];
        final nodes = <Uint8List>[];
        for (var i = 0; i < 3; i++) {
          final f = [net.id(), net.id()], n = [net.id(), net.id()];
          boxes.add(net.id());
          await upload(boxes.last, f, n);
          files.addAll(f);
          nodes.addAll(n);
        }
        boxes.add(net.id());
        await upload(boxes.last, const [], const []);
        await both();
        Map<String, int> gone() => {
          for (final n in nodes)
            if (nodeRow(a.engine.sql, n)!['object_id'] case final Uint8List o
                when state(o) > 2)
              hexOf(n): state(o),
        };
        for (var i = 0; i < 25; i++) {
          final before = gone();
          final d = rnd.nextBool() ? a : b;
          final k = rnd.nextInt(10);
          switch (k) {
            case 0:
              await d.run([
                op('node.trash', {'node_id': any(nodes)}),
              ]);
              net.clock += 31 * 24 * 3600;
            case 1 || 2:
              await d.run([
                op('node.purge', {
                  'node_id': any(nodes),
                  if (rnd.nextInt(4) > 0) 'expired': true,
                }),
              ]);
            case 3 || 4:
              await d.run([
                op('node.untrash', {'node_id': any(nodes)}),
              ]);
            case 5 || 6:
              await d.run([
                op('object.gc', {
                  'object_id': any([...files, ...boxes]),
                }),
              ]);
            default:
              final from = any(files);
              files.add(net.id());
              await d.run([
                reenc(from, files.last, any(boxes), any([o1, o2, o3])),
              ]);
          }
          await both();
          if (k > 6) expect(gone(), before, reason: 'seed $seed, step $i');
        }
        final c = SimDevice(net, 'c$seed');
        final snap = openSnapshotFile(
          sqlite: sqlite3,
          crypto: crypto,
          gz: a.engine.buildSnapshot(sqlite3, appVersion: 'test'),
        );
        c.engine.loadSnapshot(snap);
        snap.close();
        expect(c.hash, a.hash, reason: 'seed $seed');
        c.dispose();
      }
    });

    test('into a container that waits for its collection: an ordinary move, '
        'the container lives again (SYNC-7.1-r)', () async {
      final box = net.id(), f = net.id(), n = net.id();
      await upload(box, [f], [n]);
      final waits = net.id(), x = net.id(), nx = net.id();
      await upload(waits, [x], [nx]);
      await purgeAndCollect(nx, x);
      expect(state(waits), 2);
      final to = net.id();
      await a.run([reenc(f, to, waits, o2)]);
      await both();
      expect((state(to), state(waits), state(f)), (0, 0, 2));
      expect(row(waits)['unref_since_msg'], isNull);
    });

    test(
      'without `in`, and with a new id that is registered: as before',
      () async {
        final box = net.id(), f = net.id(), n = net.id();
        await upload(box, [f], [n]);
        final other = net.id(), to = net.id();
        await a.run([
          objectAdd(net, other),
          fileNode(net.id(), null, 'o', other),
        ]);
        await both();
        final hash = a.hash;
        await a.run([reenc(f, other, null)]);
        await both();
        expect((state(f), state(other)), (0, 0));
        expect(nodeRow(a.engine.sql, n)!['object_id'], f);
        expect(a.hash, isNot(hash), reason: 'the record itself is counted');
        await a.run([reenc(f, to, null)]);
        await both();
        expect((state(f), state(to)), (2, 0));
      },
    );

    test('a nested file re-encrypted on its own has no container', () async {
      final box = net.id(), f = net.id(), n = net.id();
      await upload(box, [f], [n]);
      final g = net.id();
      await a.run([
        op('object.reencrypt', {
          'old_object_id': f,
          'new_object_id': g,
          'fk': net.bytes(32),
          'parts': [
            {'msg_id': 5, 'part_hash': net.bytes(32)},
          ],
        }),
      ]);
      await both();
      expect(row(g)['container'], isNull);
      expect(row(g)['container_off'], isNull);
      expect(state(box), 0);
    });

    test('in for a pack or into an unknown container: not understood '
        '(SYNC-4.2-u)', () async {
      final pack = net.id(), box = net.id();
      await a.run([
        objectAdd(net, pack, type: 3),
        containerAdd(net, box, size: size),
      ]);
      await b.pull();
      final hash = b.hash;
      await a.run([
        op('object.reencrypt', {
          'old_object_id': pack,
          'new_object_id': net.id(),
          'fk': net.bytes(32),
          'parts': <Object?>[],
          'in': {'o': box, 'off': o1, 'len': 200},
        }),
      ]);
      await b.pull();
      expect(b.stopped?.reason, StopReason.readOnly);
      expect(b.hash, hash);
    });
  });
}
