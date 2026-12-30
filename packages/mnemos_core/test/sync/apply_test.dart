// Apply rules v1 (INDEX_SYNC_SPEC.md 5.1–5.4, 5.7, 7.1, 7.2-b).
import 'dart:convert';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

void main() {
  setUpAll(initCrypto);

  late SimNet net;
  late SimDevice a, b;

  setUp(() async {
    net = SimNet(seed: 7);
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

  test('create, rename, move; times from message dates (SYNC-5.7-a)', () async {
    final f = net.id(), g = net.id(), obj = net.id(), file = net.id();
    await a.run([
      folder(f, null, 'Работа'),
      folder(g, null, 'Дом'),
      objectAdd(net, obj),
      fileNode(file, f, 'отчёт.pdf', obj),
    ]);
    final date = net.messages.last.date;
    await b.run([
      op('node.rename', {'node_id': file, 'name': 'Отчёт 2026.pdf'}),
      op('node.move', {'node_id': file, 'parent_id': g}),
    ]);
    await both();
    final r = nodeRow(a.engine.sql, file)!;
    expect(r['name'], 'Отчёт 2026.pdf');
    expect(r['parent_id'], g);
    expect(nodeRow(a.engine.sql, f)!['created_at'], date);
    expect(objectState(a.engine.sql, obj), 0);
  });

  test(
    'later rename wins; name collisions get " (n)" (5.3, SYNC-5.6-d)',
    () async {
      final x = net.id(), y = net.id();
      await a.run([folder(x, null, 'Фото')]);
      await b.pull();
      // Both offline: same name created twice.
      a.enqueue([folder(y, null, 'фото')]);
      b.enqueue([
        op('node.rename', {'node_id': x, 'name': 'Документы'}),
      ]);
      a.push();
      b.push();
      await both();
      final names = liveNodes(a.engine.sql).keys.toSet();
      // a's create landed first: «фото» collided with «Фото» (name_key).
      expect(names, containsAll(['Документы', 'фото (2)']));
      // Now a real collision: rename y onto «Документы» (case-insensitive).
      await a.run([
        op('node.rename', {'node_id': y, 'name': 'ДОКУМЕНТЫ'}),
      ]);
      await both();
      expect(nodeRow(a.engine.sql, y)!['name'], 'ДОКУМЕНТЫ (2)');
    },
  );

  test(
    'move into a missing or purged folder goes to «Потерянные» (5.2)',
    () async {
      final f = net.id(), x = net.id();
      await a.run([folder(f, null, 'A'), folder(x, null, 'B')]);
      await b.pull();
      await a.run([
        op('node.purge', {'node_id': f}),
      ]);
      await b.run([
        op('node.move', {'node_id': x, 'parent_id': f}),
      ]);
      await both();
      expect(nodeRow(a.engine.sql, x)!['parent_id'], lostFolderId);
      final lost = nodeRow(a.engine.sql, lostFolderId)!;
      expect(lost['name'], lostFolderName);
      expect(lost['parent_id'], isNull);
      // «Потерянные» cannot be moved, trashed or purged (SYNC-5.2-l).
      await a.run([
        op('node.trash', {'node_id': lostFolderId}),
        op('node.move', {'node_id': lostFolderId, 'parent_id': x}),
        op('node.purge', {'node_id': lostFolderId}),
      ]);
      await both();
      final after = nodeRow(a.engine.sql, lostFolderId)!;
      expect(after['trashed_at'], isNull);
      expect(after['purged'], 0);
      expect(after['parent_id'], isNull);
    },
  );

  test('cycle: a folder into its own descendant is empty (5.2)', () async {
    final p = net.id(), c = net.id();
    await a.run([folder(p, null, 'P'), folder(c, p, 'C')]);
    await a.run([
      op('node.move', {'node_id': p, 'parent_id': c}),
    ]);
    await both();
    expect(nodeRow(a.engine.sql, p)!['parent_id'], isNull);
    expect(nodeRow(a.engine.sql, c)!['parent_id'], p);
  });

  test(
    'edit of a tombstone → new file in «Потерянные» (SYNC-5.2-t, SYNC-5.2-n)',
    () async {
      final f = net.id(), o1 = net.id(), o2 = net.id();
      await a.run([objectAdd(net, o1), fileNode(f, null, 'план.txt', o1)]);
      await b.pull();
      await a.run([
        op('node.trash', {'node_id': f}),
        op('node.purge', {'node_id': f}),
      ]);
      // b edits offline, its record lands after the purge.
      await b.run([
        objectAdd(net, o2),
        op('node.version', {
          'node_id': f,
          'object_id': o2,
          'base_object_id': o1,
          'modified_at': 5,
        }),
      ]);
      await both();
      final lostFiles = a.engine.sql.select(
        'SELECT * FROM nodes WHERE parent_id = ? AND purged = 0',
        [lostFolderId],
      );
      expect(lostFiles, hasLength(1));
      expect(lostFiles.single['name'], 'план.txt');
      expect(lostFiles.single['object_id'], o2);
      // SYNC-5.2-n: every device derives the same node id.
      final derived = crypto.blake2b(
        Uint8List.fromList([
          ...utf8.encode('mnemos-node'),
          ...utf8.encode('lost'),
          ...f,
          ...o2,
        ]),
      );
      expect(lostFiles.single['node_id'], derived.sublist(0, 16));
      expect(nodeRow(b.engine.sql, derived.sublist(0, 16)), isNotNull);
      expect(
        objectState(a.engine.sql, o2),
        0,
        reason: 'edit not lost (rule 14)',
      );
      expect(
        objectState(a.engine.sql, o1),
        2,
        reason: 'tombstone holds nothing',
      );
    },
  );

  /// The hidden folder «Личное» with a file, known to both devices.
  Future<(Uint8List, Uint8List, Uint8List)> hiddenFile() async {
    final dir = net.id(), f = net.id(), o = net.id();
    await a.run([
      folder(dir, null, 'Личное'),
      op('node.set', {'node_id': dir, 'hidden': true}),
      objectAdd(net, o),
      fileNode(f, dir, 'тайна.txt', o),
    ]);
    await b.pull();
    return (dir, f, o);
  }

  KnownOp edit(Uint8List f, Uint8List base, Uint8List o) => op('node.version', {
    'node_id': f,
    'object_id': o,
    'base_object_id': base,
    'modified_at': 5,
  });

  for (final (what, first, second) in [
    ('edit of a file purged with its hidden folder', 'purge', 'edit'),
    ('edit of a file purged alone', 'purge file', 'edit'),
    ('edit of a file of a hidden folder in the trash', 'trash', 'edit'),
    ('untrash of a file of a hidden folder in the trash', 'trash', 'untrash'),
    ('new file in a purged hidden folder', 'purge', 'create'),
    ('move into a purged hidden folder', 'purge', 'move'),
    ('revert of a purged hidden file', 'purge', 'revert'),
    ('conflict decision on a purged hidden file', 'purge', 'resolve'),
  ]) {
    test('$what stays hidden (SYNC-5.2-h)', () async {
      final (dir, f, o) = await hiddenFile();
      final o2 = net.id(), x = net.id();
      if (second == 'move') {
        await b.run([objectAdd(net, o2), fileNode(x, null, 'x', o2)]);
        await a.pull();
      }
      await a.run([
        op(first == 'trash' ? 'node.trash' : 'node.purge', {
          'node_id': first == 'purge file' ? f : dir,
        }),
      ]);
      await b.run(switch (second) {
        'edit' => [objectAdd(net, o2), edit(f, o, o2)],
        'untrash' => [
          op('node.untrash', {'node_id': f}),
        ],
        'create' => [objectAdd(net, o2), fileNode(x, dir, 'x', o2)],
        'move' => [
          op('node.move', {'node_id': x, 'parent_id': dir}),
        ],
        'revert' => [
          op('node.revert', {'node_id': f, 'object_id': o}),
        ],
        _ => [
          op('conflict.resolve', {'node_id': f, 'keep': o}),
        ],
      });
      await both();
      final live = a.engine.sql
          .select('SELECT * FROM nodes WHERE kind = 2 AND purged = 0')
          .single;
      expect(
        isHiddenPlace(a.engine.sql, live['parent_id'] as Uint8List?),
        isTrue,
      );
      expect(nodeRow(a.engine.sql, lostFolderId), isNull);
    });
  }

  test(
    'trash inheritance, untrash of a child, purge of a folder (SYNC-5.3-k)',
    () async {
      final p = net.id(), c = net.id(), o = net.id();
      await a.run([
        folder(p, null, 'P'),
        objectAdd(net, o),
        fileNode(c, p, 'c.txt', o),
        op('node.trash', {'node_id': p}),
      ]);
      // The child is in the trash by inheritance; untrash moves it to Lost.
      await b.run([
        op('node.untrash', {'node_id': c}),
      ]);
      await both();
      expect(nodeRow(a.engine.sql, c)!['parent_id'], lostFolderId);
      expect(nodeRow(a.engine.sql, c)!['trashed_at'], isNull);
      await a.run([
        op('node.purge', {'node_id': p}),
      ]);
      await both();
      expect(nodeRow(a.engine.sql, p)!['purged'], 1);
      expect(
        nodeRow(a.engine.sql, c)!['purged'],
        0,
        reason: 'moved out before',
      );
      expect(objectState(a.engine.sql, o), 0);
    },
  );

  test('purge of a folder makes every descendant a tombstone; objects unref (SYNC-7.1-r)', () async {
    final p = net.id(), q = net.id(), c = net.id(), o = net.id();
    await a.run([
      folder(p, null, 'P'),
      folder(q, p, 'Q'),
      objectAdd(net, o),
      fileNode(c, q, 'c', o),
      op('node.trash', {'node_id': p}),
      op('node.purge', {'node_id': p}),
    ]);
    await both();
    for (final id in [p, q, c]) {
      expect(nodeRow(a.engine.sql, id)!['purged'], 1);
    }
    expect(objectState(a.engine.sql, o), 2);
    final purgeMsg = net.messages.lastWhere((m) => m.text != null).id;
    final unref = a.engine.sql.one(
      'SELECT unref_since_msg FROM objects WHERE object_id = ?',
      [o],
    )!['unref_since_msg'];
    expect(unref, lessThanOrEqualTo(purgeMsg));
  });

  group('place of a tombstone (SYNC-5.3-p):', () {
    Uint8List placeOf(List<String> path) =>
        path.map(nameKey).fold(rootPlace, (p, k) => placeIn(crypto, p, k));
    Object? place(SimDevice d, Uint8List n) =>
        nodeRow(d.engine.sql, n)!['purged_place'];

    test('the hash, computed apart from this code', () {
      expect(
        [
          for (var i = 1; i <= 3; i++)
            hexOf(placeOf(['Дом', 'Фото', 'A.jpg'].sublist(0, i))),
        ],
        [
          '2e07c1830488963f01e5cdd0076a8863',
          'f8e1ccb3e9217fedf7fa4069a866b9ec',
          '6c0f1f552a355d9604e1604fc1faa17c',
        ],
      );
    });

    test('purge of a folder writes it for every descendant, once', () async {
      final p = net.id(), q = net.id(), x = net.id(), y = net.id();
      final o = net.id(), live = net.id();
      await a.run([
        folder(p, null, 'P'),
        folder(q, p, 'Q'),
        folder(live, null, 'live'),
        objectAdd(net, o),
        fileNode(x, q, 'x', o),
        fileNode(y, q, 'y', o),
      ]);
      await a.run([
        op('node.purge', {'node_id': x}),
      ]);
      await a.run([
        op('node.rename', {'node_id': p, 'name': 'P2'}),
        op('node.move', {'node_id': q, 'parent_id': live}),
        op('node.trash', {'node_id': q}),
        op('node.purge', {'node_id': q}),
        op('node.rename', {'node_id': live, 'name': 'later'}),
        op('node.purge', {'node_id': x}), // empty: a tombstone already
      ]);
      await both();
      for (final d in [a, b]) {
        expect(place(d, x), placeOf(['P', 'Q', 'x']));
        expect(place(d, q), placeOf(['live', 'Q']));
        expect(place(d, y), placeOf(['live', 'Q', 'y']));
        expect(place(d, p), isNull);
        expect(place(d, live), isNull);
      }
    });

    test(
      'hidden and the earliest date in the bin are recorded, once',
      () async {
        final p = net.id(), q = net.id(), shown = net.id();
        final x = net.id(), y = net.id(), z = net.id(), o = net.id();
        await a.run([
          folder(p, null, 'P'),
          folder(q, p, 'Q'),
          folder(shown, null, 'shown'),
          objectAdd(net, o),
          fileNode(x, q, 'x', o),
          fileNode(y, q, 'y', o),
          fileNode(z, shown, 'z', o),
          op('node.set', {'node_id': q, 'hidden': true}),
        ]);
        Object? date(Uint8List n) => nodeRow(a.engine.sql, n)!['trashed_at'];
        Future<int> trash(Uint8List n) async {
          net.clock += 100;
          await a.run([
            op('node.trash', {'node_id': n}),
          ]);
          return date(n)! as int;
        }

        Future<void> purge(Uint8List n) => a.run([
          op('node.purge', {'node_id': n}),
        ]);
        final ofX = await trash(x);
        final ofP = await trash(p);
        expect(ofP, greaterThan(ofX));
        await purge(x);
        await purge(z);
        await a.run([
          op('node.untrash', {'node_id': p}),
          op('node.set', {'node_id': q, 'hidden': false}),
        ]);
        await purge(y);
        await a.run([
          op('node.set', {'node_id': q, 'hidden': true}),
        ]);
        final again = await trash(p);
        await purge(p);
        await both();
        for (final d in [a, b]) {
          (Object?, Object?) mark(Uint8List n) {
            final r = nodeRow(d.engine.sql, n)!;
            return (r['hidden'], r['trashed_at']);
          }

          expect(mark(x), (1, ofX)); // the earliest, hidden by the folder
          expect(mark(z), (0, null)); // neither
          expect(mark(y), (0, null)); // shown and restored before the purge
          expect(mark(q), (1, again));
          expect(mark(p), (0, again));
        }
      },
    );

    for (final purgeFirst in [true, false]) {
      test('a purge and a rename of the folder race, '
          '${purgeFirst ? 'the purge' : 'the rename'} first: the order of '
          'the channel decides on both devices', () async {
        final p = net.id(), x = net.id(), o = net.id();
        await a.run([
          folder(p, null, 'P'),
          objectAdd(net, o),
          fileNode(x, p, 'x', o),
        ]);
        await b.pull();
        a.enqueue([
          op('node.purge', {'node_id': x}),
        ]);
        b.enqueue([
          op('node.rename', {'node_id': p, 'name': 'P2'}),
        ]);
        for (final d in purgeFirst ? [a, b] : [b, a]) {
          d.push();
        }
        await both();
        expect(place(a, x), placeOf([purgeFirst ? 'P' : 'P2', 'x']));
        expect(place(b, x), place(a, x));
      });
    }
  });

  test('uniqueness inside a trashed folder still holds (SYNC-5.3-u)', () async {
    final p = net.id(), x = net.id(), y = net.id();
    await a.run([
      folder(p, null, 'P'),
      op('node.trash', {'node_id': p}),
    ]);
    await a.run([folder(x, p, 'a'), folder(y, p, 'A')]);
    await a.run([
      op('node.untrash', {'node_id': p}),
    ]);
    await both();
    expect(nodeRow(a.engine.sql, y)!['name'], 'A (2)');
  });

  test(
    'directly trashed nodes do not hold their name; untrash re-checks (5.3)',
    () async {
      final x = net.id(), y = net.id();
      await a.run([
        folder(x, null, 'X'),
        op('node.trash', {'node_id': x}),
      ]);
      await a.run([folder(y, null, 'X')]);
      expect(nodeRow(a.engine.sql, y)!['name'], 'X');
      await a.run([
        op('node.untrash', {'node_id': x}),
      ]);
      await both();
      expect(nodeRow(a.engine.sql, x)!['name'], 'X (2)');
    },
  );

  group('edit conflicts (5.4)', () {
    late Uint8List f, o1, o2, o3;
    setUp(() async {
      f = net.id();
      o1 = net.id();
      o2 = net.id();
      o3 = net.id();
      await a.run([objectAdd(net, o1), fileNode(f, null, 'doc.txt', o1)]);
      await b.pull();
    });

    Future<void> parallelEdits() async {
      a.enqueue([
        objectAdd(net, o2),
        op('node.version', {
          'node_id': f,
          'object_id': o2,
          'base_object_id': o1,
          'modified_at': 2,
        }),
      ]);
      b.enqueue([
        objectAdd(net, o3),
        op('node.version', {
          'node_id': f,
          'object_id': o3,
          'base_object_id': o1,
          'modified_at': 3,
        }),
      ]);
      a.push();
      b.push();
      await both();
    }

    test('ask (default): earlier stays current, later in conflicts', () async {
      await parallelEdits();
      expect(nodeRow(a.engine.sql, f)!['object_id'], o2);
      final c = a.engine.sql.select('SELECT * FROM conflicts');
      expect(c.single['object_id'], o3);
      expect(
        a.engine.sql.select('SELECT * FROM versions WHERE node_id = ?', [f]),
        hasLength(3),
        reason: 'both versions in history (rule 15)',
      );
      // Resolve: keep o3; a second, concurrent decision is empty.
      a.enqueue([
        op('conflict.resolve', {'node_id': f, 'keep': o3}),
      ]);
      b.enqueue([
        op('conflict.resolve', {'node_id': f, 'keep': o2}),
      ]);
      a.push();
      b.push();
      await both();
      expect(nodeRow(a.engine.sql, f)!['object_id'], o3);
      expect(a.engine.sql.select('SELECT * FROM conflicts'), isEmpty);
    });

    test('split makes a «(device, DD.MM)» copy marked conflict_of (SYNC-5.4-n, SYNC-5.4-c)', () async {
      await parallelEdits();
      final copy = net.id();
      await a.run([
        op('conflict.resolve', {
          'node_id': f,
          'split': [
            {'object_id': o3, 'new_node_id': copy},
          ],
        }),
      ]);
      await both();
      final name = nodeRow(a.engine.sql, copy)!['name']! as String;
      expect(name, matches(RegExp(r'^doc \(Телефон, \d\d\.\d\d\)\.txt$')));
      expect(nodeRow(a.engine.sql, copy)!['conflict_of'], f);
      expect(nodeRow(a.engine.sql, f)!['conflict_of'], isNull);
      // A rename keeps the mark: the copy is known by data, not by name.
      await a.run([
        op('node.rename', {'node_id': copy, 'name': 'мой.txt'}),
      ]);
      expect(nodeRow(a.engine.sql, copy)!['conflict_of'], f);
    });

    for (final split in [true, false]) {
      for (final hidden in [true, false]) {
        test('a ${split ? 'split' : 'copy mode'} copy of a file '
            '${hidden ? 'hidden by its own flag is hidden' : 'in the open is '
                      'not hidden'} (SYNC-5.4-h)', () async {
          await a.run([
            op('node.set', {'node_id': f, 'hidden': hidden, 'starred': true}),
            if (!split)
              op('setting.set', {
                'scope': 'profile',
                'key': 'conflicts',
                'value': 'copy',
              }),
          ]);
          await b.pull();
          await parallelEdits();
          if (split) {
            await a.run([
              op('conflict.resolve', {
                'node_id': f,
                'split': [
                  {'object_id': o3, 'new_node_id': net.id()},
                ],
              }),
            ]);
            await both();
          }
          final copy = a.engine.sql.select(
            'SELECT * FROM nodes WHERE conflict_of = ?',
            [f],
          ).single;
          expect(copy['object_id'], o3);
          expect(copy['hidden'], hidden ? 1 : 0);
          expect(copy['starred'], 0);
        });
      }
    }

    test('copy names taken already get a deterministic suffix (SYNC-5.4-n, SYNC-5.6-d)', () async {
      await a.run([
        op('setting.set', {
          'scope': 'profile',
          'key': 'conflicts',
          'value': 'copy',
        }),
      ]);
      // The user named a file exactly like the copy will be named.
      final mine = net.id(), om = net.id();
      final copyName = conflictCopyName('doc.txt', 'Телефон', net.clock);
      await a.run([objectAdd(net, om), fileNode(mine, null, copyName, om)]);
      await b.pull();
      // Two stale edits from the same device on the same day.
      for (final _ in [1, 2]) {
        final o = net.id();
        await b.run([
          objectAdd(net, o),
          op('node.version', {
            'node_id': f,
            'object_id': o,
            'base_object_id': o2, // never current: always stale
            'modified_at': 4,
          }),
        ]);
      }
      await both();
      final copies = a.engine.sql.select(
        'SELECT name FROM nodes WHERE conflict_of = ? ORDER BY name',
        [f],
      );
      final stem = copyName.substring(0, copyName.length - 4);
      expect(copies.map((r) => r['name']), ['$stem (2).txt', '$stem (3).txt']);
      expect(nodeRow(a.engine.sql, mine)!['name'], copyName);
      expect(a.hash, b.hash);
    });

    test('copy mode and last-wins mode come from the synced setting', () async {
      await a.run([
        op('setting.set', {
          'scope': 'profile',
          'key': 'conflicts',
          'value': 'copy',
        }),
      ]);
      await b.pull();
      await parallelEdits();
      expect(nodeRow(a.engine.sql, f)!['object_id'], o2);
      final copies = a.engine.sql.select(
        'SELECT * FROM nodes WHERE conflict_of = ?',
        [f],
      );
      expect(copies.single['object_id'], o3);

      await a.run([
        op('setting.set', {
          'scope': 'profile',
          'key': 'conflicts',
          'value': 'last',
        }),
      ]);
      final o4 = net.id();
      await b.run([
        objectAdd(net, o4),
        op('node.version', {
          'node_id': f,
          'object_id': o4,
          'base_object_id': o1, // stale
          'modified_at': 9,
        }),
      ]);
      await both();
      expect(nodeRow(a.engine.sql, f)!['object_id'], o4);
    });

    test('edit of a trashed file restores it (5.3, rule 15)', () async {
      await a.run([
        op('node.trash', {'node_id': f}),
      ]);
      await b.run([
        objectAdd(net, o2),
        op('node.version', {
          'node_id': f,
          'object_id': o2,
          'base_object_id': o1,
          'modified_at': 2,
        }),
      ]);
      await both();
      final r = nodeRow(a.engine.sql, f)!;
      expect(r['trashed_at'], isNull);
      expect(r['object_id'], o2);
    });
  });

  test('object.add twice and node.create twice are empty (5.2)', () async {
    final o = net.id(), n = net.id();
    await a.run([objectAdd(net, o), fileNode(n, null, 'x', o)]);
    await b.run([objectAdd(net, o), fileNode(n, null, 'y', o)]);
    await both();
    expect(nodeRow(a.engine.sql, n)!['name'], 'x');
  });

  test(
    'GC: object.gc only from state 2; new reference revives (SYNC-7.2-b)',
    () async {
      final o = net.id(), n = net.id(), n2 = net.id();
      await a.run([objectAdd(net, o), fileNode(n, null, 'x', o)]);
      await a.run([
        op('object.gc', {'object_id': o}),
      ]);
      expect(objectState(a.engine.sql, o), 0, reason: 'referenced: gc empty');
      await a.run([
        op('node.purge', {'node_id': n}),
      ]);
      expect(objectState(a.engine.sql, o), 2);
      await b.run([fileNode(n2, null, 'dedup', o)]); // dedup ref (SYNC-4.3-b)
      expect(objectState(b.engine.sql, o), 0);
      await b.run([
        op('node.purge', {'node_id': n2}),
      ]);
      await a.run([
        op('object.gc', {'object_id': o}),
      ]);
      await both();
      expect(objectState(a.engine.sql, o), 3);
      // A reference to a deleted object stays "data lost" (5.2).
      final n3 = net.id();
      await b.run([fileNode(n3, null, 'late', o)]);
      await both();
      expect(objectState(a.engine.sql, o), 3);
    },
  );

  test(
    'previews hold their pack until the files are GC-ed (SYNC-7.1-r)',
    () async {
      final o = net.id(), n = net.id(), pack = net.id();
      await a.run([
        objectAdd(net, o),
        fileNode(n, null, 'p.jpg', o),
        objectAdd(net, pack, type: 3),
        op('thumbs.add', {
          'pack_id': pack,
          'entries': [
            {'object_id': o, 'size_class': 1, 'idx': 0},
          ],
        }),
      ]);
      expect(objectState(a.engine.sql, pack), 0);
      await a.run([
        op('node.purge', {'node_id': n}),
      ]);
      await a.run([
        op('object.gc', {'object_id': o}),
      ]);
      await both();
      expect(objectState(a.engine.sql, pack), 2);
    },
  );

  test('packs.repack replaces the entries of old packs (SYNC-7.3-a)', () async {
    final o1 = net.id(), o2 = net.id(), p1 = net.id(), p2 = net.id();
    await a.run([
      objectAdd(net, o1),
      objectAdd(net, o2),
      fileNode(net.id(), null, 'a.jpg', o1),
      fileNode(net.id(), null, 'b.jpg', o2),
      objectAdd(net, p1, type: 3),
      op('thumbs.add', {
        'pack_id': p1,
        'entries': [
          {'object_id': o1, 'size_class': 1, 'idx': 0},
          {'object_id': o2, 'size_class': 1, 'idx': 1},
        ],
      }),
      objectAdd(net, p2, type: 3),
      op('packs.repack', {
        'old_pack_ids': [p1],
        'new_pack_id': p2,
        'entries': [
          {'object_id': o2, 'idx': 0, 'size_class': 1},
        ],
      }),
    ]);
    await both();
    final thumbs = a.engine.sql.select('SELECT pack_id, object_id FROM thumbs');
    expect(thumbs, hasLength(1));
    expect(thumbs.single['pack_id'], p2);
    expect(thumbs.single['object_id'], o2);
    expect(objectState(a.engine.sql, p1), 2, reason: 'old pack unreferenced');
    expect(objectState(a.engine.sql, p2), 0);
    expect(a.hash, b.hash);
  });

  test('object.reencrypt moves every reference (CRYPTO-4.5-c)', () async {
    final o = net.id(), o2 = net.id(), n = net.id(), alb = net.id();
    await a.run([
      objectAdd(net, o),
      fileNode(n, null, 'x.jpg', o),
      op('album.create', {'album_id': alb, 'name': 'Лето'}),
      op('album.add', {
        'album_id': alb,
        'node_ids': [n],
      }),
      op('object.reencrypt', {
        'old_object_id': o,
        'new_object_id': o2,
        'fk': net.bytes(32),
        'parts': [
          {'msg_id': 9, 'part_hash': net.bytes(32)},
        ],
      }),
    ]);
    await both();
    expect(nodeRow(a.engine.sql, n)!['object_id'], o2);
    expect(objectState(a.engine.sql, o), 2);
    expect(objectState(a.engine.sql, o2), 0);
  });

  test(
    'device.send holds the object until send_done; text erased (4.2)',
    () async {
      final o = net.id(), s = net.id();
      await a.run([
        objectAdd(net, o),
        op('device.send', {
          'send_id': s,
          'to_device': b.deviceId,
          'kind': 0,
          'object_id': o,
          'name': 'фото.jpg',
        }),
      ]);
      expect(objectState(a.engine.sql, o), 0);
      await b.run([
        op('device.send_done', {'send_id': s}),
      ]);
      await both();
      final t = a.engine.sql.one('SELECT * FROM transfers')!;
      expect(t['done'], 1);
      expect(t['name'], isNull);
      expect(objectState(a.engine.sql, o), 2);
    },
  );

  test(
    'device.retire: later records of that device are ignored (5.1, 7.5)',
    () async {
      final x = net.id();
      await a.run([
        op('device.retire', {'device_id': b.deviceId}),
      ]);
      await b.run([folder(x, null, 'from retired')]);
      await both();
      expect(nodeRow(a.engine.sql, x), isNull);
    },
  );

  test('device.register only for itself (5.2)', () async {
    await a.run([
      op('device.register', {
        'device_id': b.deviceId,
        'name': 'подделка',
        'platform': 'x',
        'rules_max': 1,
      }),
    ]);
    await both();
    expect(
      a.engine.sql.one('SELECT name FROM devices WHERE device_id = ?', [
        b.deviceId,
      ])!['name'],
      'Телефон',
    );
  });

  test('mirrors: set, seen only by the owner, take (4.2, 12.5)', () async {
    final m = net.id();
    await a.run([
      op('mirror.set', {'mirror_id': m, 'kind': 0, 'enabled': true}),
    ]);
    await b.run([
      op('mirror.seen', {'mirror_id': m, 'upto_msg': 5}),
    ]);
    var r = a.engine.sql.one('SELECT * FROM mirrors')!;
    await a.pull();
    r = a.engine.sql.one('SELECT * FROM mirrors')!;
    expect(r['seen_upto_msg'], isNull, reason: 'not the owner');
    await b.run([
      op('mirror.take', {'mirror_id': m}),
      op('mirror.seen', {'mirror_id': m, 'upto_msg': 5}),
    ]);
    await both();
    r = a.engine.sql.one('SELECT * FROM mirrors')!;
    expect(r['owner_device'], b.deviceId);
    expect(r['seen_upto_msg'], 5);
  });

  test('shares: create, live revision claims, revoke (4.2)', () async {
    final s = net.id();
    await a.run([
      op('share.create', {
        'share_id': s,
        'kind': 'folder',
        'live': true,
        'mfk': net.bytes(32),
        'password': false,
        'share_msg_ids': [3, 4],
        'node_ids': [net.id()],
        'title': 'Отпуск',
        'allow_save': true,
      }),
    ]);
    await b.pull();
    a.enqueue([
      op('share.update', {'share_id': s, 'revision': 1}),
    ]);
    b.enqueue([
      op('share.update', {'share_id': s, 'revision': 1}),
    ]);
    a.push();
    b.push();
    await both();
    final r = a.engine.sql.one('SELECT * FROM shares')!;
    expect(r['revision'], 1);
    expect(r['revision_owner'], a.deviceId);
    await b.run([
      op('share.revoke', {'share_id': s}),
    ]);
    await both();
    expect(
      a.engine.sql.one('SELECT revoked_at FROM shares')!['revoked_at'],
      isNotNull,
    );
  });

  group('share changes reach every owner device (SYNC-5.3-s)', () {
    late Uint8List s;
    Map<String, Object?> row(SimDevice d) =>
        d.engine.sql.one('SELECT * FROM shares WHERE share_id = ?', [s])!;

    setUp(() async {
      s = net.id();
      await a.run([
        op('share.create', {
          'share_id': s,
          'kind': 'folder',
          'live': true,
          'mfk': net.bytes(32),
          'password': false,
          'link_key': 'k.old',
          'manifest_object': net.id(),
          'manifest_msg_id': 10,
          'invite_hash': 'inv1',
          'share_msg_ids': [8, 9, 10],
          'node_ids': [net.id()],
          'expires_at': 1900000000,
          'title': 'Отпуск',
          'note': 'Привет',
          'allow_save': true,
        }),
      ]);
      await b.pull();
    });

    test('create carries what a manifest needs; expiry in seconds', () {
      final r = row(b);
      expect(r['title'], 'Отпуск');
      expect(r['note'], 'Привет');
      expect(r['owner'], isNull);
      expect(r['allow_save'], 1);
      expect(r['expires_at'], 1900000000);
      expect(r['updated_at'], isNull);
      expect(r['revision'], 0);
      expect(r['published_revision'], 0);
      expect(r['revision_at'], isNull);
    });

    KnownOp claim(int revision) =>
        op('share.update', {'share_id': s, 'revision': revision});

    test(
      'share.set under the claimed revision: fields on their own, null clears',
      () async {
        final ma = net.id(), mb = net.id();
        // Both claim revision 1 and edit; a was first in the channel, so
        // b's claim and edit are empty (no lost update of the manifest).
        a.enqueue([
          claim(1),
          op('share.set', {
            'share_id': s,
            'revision': 1,
            'manifest_object': ma,
            'note': 'A',
            'allow_save': false,
          }),
        ]);
        b.enqueue([
          claim(1),
          op('share.set', {
            'share_id': s,
            'revision': 1,
            'manifest_object': mb,
            'note': 'B',
            'title': 'B',
            'expires_at': null,
          }),
        ]);
        a.push();
        b.push();
        await both();
        expect(a.hash, b.hash);
        var r = row(a);
        expect(r['revision_owner'], a.deviceId);
        expect(r['note'], 'A', reason: 'b lost the claim');
        expect(r['allow_save'], 0);
        expect(r['expires_at'], 1900000000, reason: 'b did not apply');
        expect(r['manifest_object'], ma, reason: 'same message, new manifest');
        expect(r['manifest_msg_id'], 10);
        expect(r['published_revision'], 1);
        expect(
          r['title'],
          'Отпуск',
          reason: 'b lost the race: its title is not applied',
        );
        // b claims the next revision and retries: null clears, signed seconds.
        await b.run([
          claim(2),
          op('share.set', {
            'share_id': s,
            'revision': 2,
            'manifest_object': mb,
            'expires_at': null,
            'owner': 'Аня',
            'title': 'Отпуск 2026',
          }),
        ]);
        await a.pull();
        r = row(a);
        expect(r['title'], 'Отпуск 2026', reason: 'renaming (SHARE-6-b)');
        expect(r['expires_at'], isNull, reason: 'null: no expiry');
        expect(r['owner'], 'Аня');
        expect(r['note'], 'A', reason: 'not in this edit');
        await a.run([
          claim(3),
          op('share.set', {
            'share_id': s,
            'revision': 3,
            'manifest_object': ma,
            'expires_at': -60,
          }),
        ]);
        await b.pull();
        expect(row(b)['title'], 'Отпуск 2026', reason: 'not in this edit');
        expect(row(b)['expires_at'], -60, reason: 'signed seconds');
        expect(row(b)['published_revision'], 3);
        expect(a.hash, b.hash);
      },
    );

    test('share.rekey under the claimed revision replaces the key group; a '
        'stale one is empty', () async {
      final m1 = net.id(), m2 = net.id();
      final k1 = net.bytes(32), k2 = net.bytes(32);
      a.enqueue([
        claim(1),
        op('share.rekey', {
          'share_id': s,
          'revision': 1,
          'mfk': k1,
          'password': true,
          'link_key': 'p.one',
          'invite_hash': 'inv2',
          'manifest_object': m1,
          'manifest_msg_id': 20,
          'share_msg_ids': [8, 9, 20],
        }),
      ]);
      b.enqueue([
        claim(1),
        op('share.rekey', {
          'share_id': s,
          'revision': 1,
          'mfk': k2,
          'password': false,
          'manifest_object': m2,
          'manifest_msg_id': 21,
          'share_msg_ids': [8, 9, 21],
        }),
      ]);
      a.push();
      b.push();
      await both();
      expect(a.hash, b.hash);
      var r = row(a);
      expect(r['mfk'], k1, reason: 'a owns revision 1');
      expect(r['password'], 1);
      expect(r['link_key'], 'p.one');
      expect(r['manifest_msg_id'], 20);
      expect(cborDecode(r['share_msg_ids']! as Uint8List), [8, 9, 20]);
      // b claims revision 2 and rekeys without a password: absent optional
      // fields become NULL.
      await b.run([
        claim(2),
        op('share.rekey', {
          'share_id': s,
          'revision': 2,
          'mfk': k2,
          'password': false,
          'manifest_object': m2,
          'manifest_msg_id': 21,
          'share_msg_ids': [8, 9, 21],
        }),
      ]);
      await a.pull();
      r = row(a);
      expect(r['mfk'], k2);
      expect(r['link_key'], isNull);
      expect(r['invite_hash'], isNull);
      expect(r['manifest_object'], m2);
      // A live-folder result of the old revision does not overwrite the new
      // keys (the rekey/publish race of the review).
      await a.run([
        op('share.publish', {
          'share_id': s,
          'revision': 1,
          'manifest_object': m1,
          'share_msg_ids': [8, 9, 20, 22],
        }),
      ]);
      await b.pull();
      expect(row(b)['manifest_object'], m2);
      expect(cborDecode(row(b)['share_msg_ids']! as Uint8List), [8, 9, 21]);
      expect(a.hash, b.hash);
    });

    test('share.publish only by the owner of the current revision; takeover '
        'is computable from the table', () async {
      // a claims revision 1; b's claim of 1 is empty.
      a.enqueue([claim(1)]);
      b.enqueue([claim(1)]);
      a.push();
      b.push();
      await both();
      var r = row(b);
      expect(r['revision'], 1);
      expect(r['revision_at'], isNotNull, reason: 'message date (5.7)');
      expect(r['published_revision'], 0, reason: 'claimed, not published');
      final late = net.id();
      // b publishes a revision it does not own: empty.
      await b.run([
        op('share.publish', {
          'share_id': s,
          'revision': 1,
          'manifest_object': late,
          'share_msg_ids': [1],
        }),
      ]);
      await a.pull();
      expect(row(a)['manifest_object'], isNot(late));
      expect(row(a)['updated_at'], isNull);
      expect(row(a)['published_revision'], 0);
      // a publishes its own revision.
      final m = net.id();
      await a.run([
        op('share.publish', {
          'share_id': s,
          'revision': 1,
          'manifest_object': m,
          'share_msg_ids': [8, 9, 10, 11],
        }),
      ]);
      await b.pull();
      r = row(b);
      expect(r['manifest_object'], m);
      expect(cborDecode(r['share_msg_ids']! as Uint8List), [8, 9, 10, 11]);
      expect(r['updated_at'], isNotNull, reason: 'message date (5.7)');
      expect(r['published_revision'], 1);
      // Takeover (SHARE-6.1-d): b claims revision 2, then a's late result
      // of revision 1 is empty and does not overwrite b's work.
      await b.run([claim(2)]);
      await a.pull();
      final stale = net.id();
      await a.run([
        op('share.publish', {
          'share_id': s,
          'revision': 1,
          'manifest_object': stale,
          'share_msg_ids': <int>[],
        }),
      ]);
      await b.pull();
      r = row(b);
      expect(r['manifest_object'], m);
      expect(r['revision_owner'], b.deviceId);
      expect(r['published_revision'], 1, reason: 'revision 2 is unfinished');
      expect(a.hash, b.hash);
    });

    test('the first change closes the revision; a bare share.set applies; '
        'a takeover of an unfinished revision', () async {
      final m1 = net.id(), m2 = net.id();
      await a.run([
        claim(1),
        op('share.set', {'share_id': s, 'revision': 1, 'manifest_object': m1}),
        op('share.publish', {
          'share_id': s,
          'revision': 1,
          'manifest_object': m2,
          'share_msg_ids': [1],
        }),
      ]);
      await b.pull();
      var r = row(b);
      expect(r['manifest_object'], m1, reason: 'bare set replaces manifest');
      expect(r['note'], 'Привет', reason: 'no fields touched');
      expect(r['updated_at'], isNull, reason: 'publish after close is empty');
      expect(r['published_revision'], 1);
      // a claims 2 and does not finish; b takes over with 3; a's late
      // result of 2 is empty, b's result of 3 applies.
      await a.run([claim(2)]);
      await b.pull();
      r = row(b);
      expect(r['published_revision'] as int, lessThan(r['revision'] as int));
      await b.run([claim(3)]);
      await a.pull();
      final late = net.id(), mine = net.id();
      await a.run([
        op('share.publish', {
          'share_id': s,
          'revision': 2,
          'manifest_object': late,
          'share_msg_ids': [2],
        }),
      ]);
      await b.run([
        op('share.publish', {
          'share_id': s,
          'revision': 3,
          'manifest_object': mine,
          'share_msg_ids': [3],
        }),
      ]);
      await a.pull();
      r = row(a);
      expect(r['manifest_object'], mine);
      expect(r['revision_owner'], b.deviceId);
      expect(r['published_revision'], 3);
      expect(a.hash, b.hash);
    });

    test('after revoke every change is empty; create again is empty', () async {
      await a.run([
        op('share.revoke', {'share_id': s}),
        claim(1),
        op('share.set', {
          'share_id': s,
          'revision': 1,
          'manifest_object': net.id(),
          'note': 'нет',
        }),
        op('share.rekey', {
          'share_id': s,
          'revision': 1,
          'mfk': net.bytes(32),
          'password': false,
          'manifest_object': net.id(),
          'manifest_msg_id': 30,
          'share_msg_ids': <int>[],
        }),
      ]);
      await b.pull();
      final r = row(b);
      expect(r['note'], 'Привет');
      expect(r['manifest_msg_id'], 10);
      expect(r['revision'], 0);
      expect(r['published_revision'], 0);
      expect(a.hash, b.hash);
    });
  });

  test(
    'media.edit keeps the original values; coordinates are integers',
    () async {
      final o = net.id();
      await a.run([
        KnownOp('object.add', {
          ...objectAdd(net, o).fields,
          'media': {'taken_at': 100, 'lat_e7': 557558000, 'lon_e7': 376173000},
        }),
        op('media.edit', {'object_id': o, 'lat_e7': null, 'lon_e7': null}),
      ]);
      await both();
      final m = a.engine.sql.one('SELECT * FROM media')!;
      expect(m['lat_e7'], isNull);
      expect(m['lat_orig_e7'], 557558000);
      expect(m['taken_at'], 100);
    },
  );

  test('history.compact drops done transfers; first wins (7.4)', () async {
    final s = net.id();
    await a.run([
      op('device.send', {
        'send_id': s,
        'to_device': b.deviceId,
        'kind': 2,
        'text': 'привет',
      }),
      op('device.send_done', {'send_id': s}),
    ]);
    final upto = a.engine.appliedUpto;
    a.enqueue([
      op('history.compact', {
        'snapshot_object': net.id(),
        'upto_msg': upto,
        'state_hash': net.bytes(32),
      }),
    ]);
    b.enqueue([
      op('history.compact', {
        'snapshot_object': net.id(),
        'upto_msg': upto,
        'state_hash': net.bytes(32),
      }),
    ]);
    a.push();
    b.push();
    await both();
    expect(a.engine.sql.select('SELECT * FROM transfers'), isEmpty);
    expect(a.engine.sql.meta('history_start_msg'), upto);
  });
}
