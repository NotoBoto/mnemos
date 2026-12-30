// A restore that reaches the journal after a purge by the trash term
// (INDEX_SYNC_SPEC.md 5.3, SYNC-5.3-r).
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

const day = 24 * 3600;

void main() {
  setUpAll(initCrypto);

  late SimNet net;
  late SimDevice a, b;

  setUp(() async {
    net = SimNet(seed: 21);
    a = SimDevice(net, 'A');
    b = SimDevice(net, 'B');
    await a.run([register(a)]);
    await b.run([register(b)]);
    await a.pull();
  });

  tearDown(() {
    a.dispose();
    b.dispose();
  });

  KnownOp trash(Uint8List n) => op('node.trash', {'node_id': n});
  KnownOp untrash(Uint8List n) => op('node.untrash', {'node_id': n});
  KnownOp purge(Uint8List n) => op('node.purge', {'node_id': n});
  KnownOp purgeByTerm(Uint8List n) =>
      op('node.purge', {'node_id': n, 'expired': true});
  KnownOp hide(Uint8List n) => op('node.set', {'node_id': n, 'hidden': true});
  KnownOp gc(Uint8List o) => op('object.gc', {'object_id': o});
  KnownOp edit(Uint8List n, Uint8List o, Uint8List base) => op('node.version', {
    'node_id': n,
    'object_id': o,
    'base_object_id': base,
    'modified_at': 5,
  });

  Map<String, Object?> row(Uint8List n) => nodeRow(a.engine.sql, n)!;
  int state(Uint8List o) => objectState(a.engine.sql, o);

  /// A new file in [parent]: node and object.
  Future<(Uint8List, Uint8List)> file(Uint8List? parent, String name) async {
    final n = net.id(), o = net.id();
    await a.run([objectAdd(net, o), fileNode(n, parent, name, o)]);
    return (n, o);
  }

  Future<Uint8List> dir(Uint8List? parent, String name) async {
    final d = net.id();
    await a.run([folder(d, parent, name)]);
    return d;
  }

  /// Everything of A after the term, purged by B.
  Future<void> expire(List<Uint8List> nodes) async {
    net.clock += 31 * day;
    await b.pull();
    await b.run([for (final n in nodes) purgeByTerm(n)]);
    await a.pull();
    for (final n in nodes) {
      expect(row(n)['purged'], 2);
    }
  }

  /// Both devices and one that reads the journal anew agree.
  Future<void> agree() async {
    await a.settle();
    await b.settle();
    final c = SimDevice(net, 'C');
    addTearDown(c.dispose);
    await c.pull();
    expect(b.hash, a.hash);
    expect(c.hash, a.hash);
  }

  for (final sealed in [false, true]) {
    for (final late in [false, true]) {
      test('a file restored offline, the ${sealed ? 'sealed' : 'queued'} '
          'operation ${late ? 'after' : 'before'} the purge by the term: it is '
          'live, and so are the next operations (SYNC-5.3-r)', () async {
        final (f, o) = await file(null, 'письмо.txt');
        await a.run([trash(f)]);
        await b.pull();
        net.clock += 31 * day;
        final o2 = net.id();
        a.engine.enqueue([untrash(f)], nowMs: 0);
        if (sealed) a.push(lost: true);
        if (!late) await a.settle();
        await b.run([purgeByTerm(f)]);
        if (late) expect(nodeRow(b.engine.sql, f)!['purged'], 2);
        await a.settle();
        expect(row(f), containsPair('purged', 0));
        expect(row(f)['trashed_at'], isNull);
        expect(row(f)['bin_from'], isNull);
        expect(row(f)['purged_place'], isNull);
        expect(row(f)['parent_id'], late ? lostFolderId : isNull);
        expect(state(o), 0);
        expect(
          a.engine.sql.select('SELECT 1 FROM fts_names WHERE node_id = ?', [f]),
          hasLength(1),
        );
        await a.run([
          objectAdd(net, o2),
          edit(f, o2, o),
          op('node.rename', {'node_id': f, 'name': 'новое.txt'}),
        ]);
        expect(row(f)['name'], 'новое.txt');
        expect(row(f)['object_id'], o2);
        // A collection waiting since the purge is empty.
        await b.run([gc(o)]);
        await a.pull();
        expect(state(o), 0);
        await agree();
      });
    }
  }

  test('a folder comes back whole, but not what the user deleted or what is '
      'erased; what was in the bin itself returns there with a new term '
      '(SYNC-5.3-r)', () async {
    final d = await dir(null, 'Папка'), sub = await dir(d, 'Внутри');
    final (f, fo) = await file(d, 'а.txt');
    final (deep, _) = await file(sub, 'б.txt');
    final (own, _) = await file(sub, 'в корзине.txt');
    final (byUser, _) = await file(d, 'вручную.txt');
    final (erased, eo) = await file(d, 'стёрт.txt');
    final (early, _) = await file(d, 'раньше.txt');
    final fo2 = net.id();
    await a.run([objectAdd(net, fo2), edit(f, fo2, fo)]);
    await a.run([trash(byUser), trash(early), trash(own)]);
    final ownDate = row(own)['trashed_at'];
    await a.run([purge(byUser)]);
    net.clock += 10;
    await expire([early]);
    // The folder goes to the bin much later than what lay there before it.
    await a.run([trash(d)]);
    final last = row(d)['trashed_at'];
    await b.pull();
    net.clock += 31 * day;
    // Not its own purge: it goes with the folder.
    await b.run([purgeByTerm(d)]);
    await a.pull();
    expect([d, sub, f, deep, own, early].map((n) => row(n)['purged']), [
      for (var i = 0; i < 6; i++) 2,
    ]);
    expect(last, isNot(ownDate));
    // An old version of one file and the only one of another are collected.
    await b.run([gc(fo), gc(eo)]);
    await a.run([untrash(d)]);
    expect(row(d)['parent_id'], lostFolderId);
    expect(row(sub)['parent_id'], d);
    expect(row(f)['parent_id'], d);
    expect(row(deep)['parent_id'], sub);
    for (final n in [d, sub, f, deep]) {
      expect(row(n)['purged'], 0);
      expect(row(n)['trashed_at'], isNull);
      expect(row(n)['bin_from'], isNull);
    }
    expect(row(byUser)['purged'], 1);
    expect(row(erased)['purged'], 2);
    expect(state(eo), 3);
    expect(
      a.engine.sql
          .select('SELECT object_id FROM versions WHERE node_id = ?', [f])
          .map((r) => r['object_id']),
      [fo2],
    );
    for (final n in [own, early]) {
      expect(row(n)['purged'], 0);
      expect(row(n)['bin_from'], greaterThan(last! as int));
      expect(row(n)['trashed_at'], lessThan(last as int));
    }
    expect(row(own)['trashed_at'], ownDate);
    // The new term has only begun.
    await b.run([purgeByTerm(own)]);
    // The erased file itself: nothing to bring back.
    await a.run([untrash(erased), untrash(byUser)]);
    expect(row(own)['purged'], 0);
    expect(row(erased)['purged'], 2);
    expect(row(byUser)['purged'], 1);
    await agree();
  });

  for (final (what, target) in [
    ('the file', 'file'),
    ('its purged folder', 'folder'),
    ('its live folder', 'live'),
    ('its folder in the bin', 'bin'),
  ]) {
    test('the user deletes $what for good after the purge by the term: '
        'nothing comes back (SYNC-5.3-r)', () async {
      final d = await dir(null, 'Папка');
      final (f, _) = await file(d, 'а.txt');
      final top = target == 'live' || target == 'bin' ? f : d;
      await a.run([trash(top)]);
      await expire([top]);
      final before = row(f);
      if (target == 'bin') await a.run([trash(d)]);
      await b.run([purge(target == 'file' ? f : d)]);
      await a.run([untrash(f)]);
      expect(row(f), {...before, 'purged': 1});
      await a.run([purgeByTerm(f), untrash(f)]);
      expect(row(f)['purged'], 1);
      await a.run([untrash(d)]);
      expect(row(d)['purged'], target == 'file' ? 0 : 1);
      expect(row(f)['purged'], 1);
      await agree();
    });
  }

  for (final how in ['itself', 'folder before', 'folder after']) {
    test('a hidden file ($how) comes back out of sight (SYNC-5.3-r, '
        'SYNC-5.2-h)', () async {
      final d = await dir(null, 'Личное');
      final (f, _) = await file(d, 'а.txt');
      if (how != 'folder after') await a.run([hide(how == 'itself' ? f : d)]);
      await a.run([trash(f)]);
      await expire([f]);
      if (how == 'folder after') await b.run([hide(d)]);
      await a.run([untrash(f)]);
      expect(row(f)['purged'], 0);
      expect(row(f)['parent_id'], hiddenFolderId);
      expect(row(f)['hidden'], 1);
      await agree();
    });
  }

  test('names are checked in the order of the return (SYNC-5.3-r, '
      'SYNC-5.6-a)', () async {
    final d = await dir(null, 'Папка');
    // Two files that had one name in turn, both deleted by the term.
    final (x, _) = await file(d, 'а.txt');
    await a.run([trash(x)]);
    await expire([x]);
    final (y, _) = await file(d, 'а.txt');
    await a.run([trash(d)]);
    final (z, _) = await file(null, 'Папка');
    await a.run([
      op('node.move', {'node_id': z, 'parent_id': net.id()}),
    ]);
    expect(row(z)['parent_id'], lostFolderId);
    await expire([d]);
    await a.run([untrash(d)]);
    expect(row(d)['name'], isNot('Папка'));
    expect(row(y)['name'], 'а.txt');
    // It lay in the bin itself, so it keeps its name there.
    expect(row(x)['trashed_at'], isNotNull);
    expect(row(x)['name'], 'а.txt');
    await a.run([untrash(x)]);
    expect(row(x)['name'], isNot('а.txt'));
    await agree();
  });

  test('two files of one name return visible: the second by node_id gets a '
      'suffix (SYNC-5.3-r)', () async {
    final d = await dir(null, 'Папка');
    await a.run([trash(d)]);
    final (x, _) = await file(null, 'а.txt');
    await a.run([
      op('node.move', {'node_id': x, 'parent_id': d}),
      trash(x),
    ]);
    // Names in the bin are not checked, so [y] takes the same one.
    final (y, _) = await file(null, 'а.txt');
    await a.run([
      op('node.move', {'node_id': y, 'parent_id': d}),
    ]);
    net.clock += 31 * day;
    await expire([d]);
    expect([row(x)['name'], row(y)['name']], ['а.txt', 'а.txt']);
    await a.run([untrash(d)]);
    final first = hexOf(x).compareTo(hexOf(y)) < 0 ? x : y;
    final second = identical(first, x) ? y : x;
    expect(row(first)['name'], 'а.txt');
    expect(row(second)['name'], isNot('а.txt'));
    expect([x, y].map((n) => row(n)['trashed_at']), [isNull, isNull]);
    await agree();
  });

  test('an edit of the tombstone still makes a copy; a later restore brings '
      'the file back next to it (SYNC-5.2-t, SYNC-5.3-r)', () async {
    final (f, o) = await file(null, 'а.txt');
    await a.run([trash(f)]);
    await expire([f]);
    final o2 = net.id();
    await a.run([objectAdd(net, o2), edit(f, o2, o)]);
    expect(row(f)['purged'], 2);
    await a.run([untrash(f)]);
    final names = a.engine.sql
        .select('SELECT name FROM nodes WHERE parent_id = ?', [lostFolderId])
        .map((r) => r['name'])
        .toSet();
    expect(names, hasLength(2));
    expect(row(f)['object_id'], o);
    await agree();
  });

  test('all versions with content come back alive, though a collection waits '
      '(SYNC-5.3-r, SYNC-7.1-r)', () async {
    final (f, o) = await file(null, 'а.txt');
    final o2 = net.id();
    await a.run([objectAdd(net, o2), edit(f, o2, o), trash(f)]);
    await expire([f]);
    expect([o, o2].map(state), [2, 2]);
    await a.run([untrash(f)]);
    expect([o, o2].map(state), [0, 0]);
    await b.run([gc(o), gc(o2)]);
    await a.pull();
    expect([o, o2].map(state), [0, 0]);
    await agree();
  });

  test('a file whose content is «вне зеркала» stays a tombstone '
      '(SYNC-5.3-r)', () async {
    final (f, o) = await file(null, 'а.txt');
    await a.run([trash(f)]);
    await expire([f]);
    a.engine.sql.exec('UPDATE objects SET state = 4 WHERE object_id = ?', [o]);
    await a.run([untrash(f)]);
    expect(row(f)['purged'], 2);
  });

  for (final hidden in [true, false]) {
    test('a ${hidden ? 'hidden' : 'visible'} file comes back with an erased '
        'version: that content is ${hidden ? 'still' : 'not'} known as hidden, '
        'and it cannot be chosen (SYNC-5.3-r, SYNC-10-f)', () async {
      final f = net.id(), o = net.id(), o2 = net.id(), cid = net.bytes(32);
      await a.run([
        objectAdd(net, o, cid: cid),
        fileNode(f, null, 'а.txt', o),
        if (hidden) hide(f),
        objectAdd(net, o2),
        edit(f, o2, o),
        trash(f),
      ]);
      await expire([f]);
      await b.run([gc(o)]);
      await a.run([untrash(f)]);
      expect(row(f)['purged'], 0);
      expect(state(o), 3);
      expect(contentIsHidden(a.engine, cid, size: 1), hidden);
      await a.run([
        op('node.revert', {'node_id': f, 'object_id': o}),
      ]);
      expect(row(f)['object_id'], o2);
      await agree();
    });
  }

  // A map without the snapshots and dates of the channel.
  group('the emergency map (SYNC-12.2-b)', () {
    Future<SimDevice> emergency() async {
      await a.pull();
      final e = SimDevice(net, 'E');
      addTearDown(e.dispose);
      e.engine.rewindForEmergency();
      await e.pull();
      expect(e.stopped, isNull);
      return e;
    }

    bool hiddenOn(SimDevice x, Uint8List node) {
      for (Uint8List? id = node; id != null;) {
        final r = nodeRow(x.engine.sql, id)!;
        if (r['hidden'] == 1) return true;
        id = r['parent_id'] as Uint8List?;
      }
      return false;
    }

    test('a file restored after its purge outlives its old folder '
        '(SYNC-5.3-r)', () async {
      final d = await dir(null, 'Папка');
      final (f, _) = await file(d, 'а.txt');
      await a.run([trash(f)]);
      await expire([f]);
      await a.run([untrash(f)]);
      await b.run([purge(d)]);
      final e = await emergency();
      for (final x in [a, e]) {
        expect(nodeRow(x.engine.sql, f)!['purged'], 0);
        expect(nodeRow(x.engine.sql, f)!['parent_id'], lostFolderId);
      }
    });

    for (final shown in ['after', 'before']) {
      test('what a hidden folder held stays hidden, though the folder is '
          'shown $shown the restore (SYNC-5.2-h, SYNC-5.3-r)', () async {
        final p = await dir(null, 'Личное'), d = await dir(p, 'Папка');
        final (f, _) = await file(d, 'а.txt');
        await a.run([hide(p), trash(d)]);
        await expire([d]);
        final show = [
          for (final n in [p, d])
            op('node.set', {'node_id': n, 'hidden': false}),
        ];
        if (shown == 'before') await b.run(show);
        await a.run([untrash(d)]);
        if (shown == 'after') await b.run(show);
        final e = await emergency();
        for (final x in [a, e]) {
          expect(nodeRow(x.engine.sql, d)!['parent_id'], hiddenFolderId);
          expect(nodeRow(x.engine.sql, f)!['hidden'], 1);
          expect(hiddenOn(x, d), isTrue);
        }
      });
    }

    test('a file restored after a purge that was too early is hidden with its '
        'old folder (SYNC-5.2-h)', () async {
      final top = await dir(null, 'Личное'), d = await dir(top, 'Папка');
      final (f, _) = await file(d, 'а.txt');
      final (own, _) = await file(d, 'б.txt');
      await a.run([trash(f), trash(own)]);
      await b.run([purgeByTerm(f), purgeByTerm(own)]);
      await a.run([untrash(f), untrash(own)]);
      expect(row(f)['parent_id'], d);
      // Nor does the folder count as deleted for what goes into it.
      await a.run([trash(d)]);
      await b.run([purgeByTerm(d)]);
      final (late, _) = await file(d, 'в.txt');
      await a.run([
        untrash(d),
        op('node.move', {'node_id': own, 'parent_id': null}),
        hide(top),
      ]);
      final e = await emergency();
      for (final x in [a, e]) {
        expect([f, late, own].map((n) => hiddenOn(x, n)), [true, true, false]);
      }
    });

    for (final folder in ['only in the bin', 'purged too early']) {
      test('a folder ($folder) comes back, a file in it purged before does '
          'not: a repack without that file is applied (SYNC-7.3-d)', () async {
        final d = await dir(null, 'Папка');
        final f = net.id(), o = net.id(), live = net.id(), lo = net.id();
        final box = net.id(), to = net.id();
        await a.run([
          containerAdd(net, box),
          fileIn(net, o, box, off: 0),
          fileNode(f, d, 'а.txt', o),
          fileIn(net, lo, box, off: 200),
          fileNode(live, null, 'живой.txt', lo),
          trash(f),
        ]);
        await expire([f]);
        await a.run([trash(d)]);
        if (folder == 'purged too early') await b.run([purgeByTerm(d)]);
        await a.run([untrash(d)]);
        await b.run([gc(o)]);
        await b.run([
          containerAdd(net, to),
          containerRepack(box, to, [(lo, 0, 200)]),
        ]);
        final e = await emergency();
        for (final x in [a, e]) {
          expect(objectRow(x.engine.sql, lo)['container'], to);
        }
      });
    }

    for (final moved in [false, true]) {
      test(
        'a folder purged with its file: ${moved ? 'the file, moved out '
                  'and restored,' : 'both come back, and the file'} is a holder '
        'again (SYNC-5.3-r, SYNC-7.3-d)',
        () async {
          final d = await dir(null, 'Папка');
          final f = net.id(), o = net.id(), live = net.id(), lo = net.id();
          final box = net.id(), to = net.id();
          await a.run([
            containerAdd(net, box),
            fileIn(net, o, box, off: 0),
            fileNode(f, d, 'а.txt', o),
            fileIn(net, lo, box, off: 200),
            fileNode(live, null, 'живой.txt', lo),
            trash(d),
          ]);
          await expire([d]);
          await a.run([
            if (moved) op('node.move', {'node_id': f, 'parent_id': null}),
            untrash(moved ? f : d),
          ]);
          // Empty in the channel: the file is alive.
          await b.run([gc(o)]);
          await b.run([
            containerAdd(net, to),
            containerRepack(box, to, [(o, 0, 200), (lo, 200, 200)]),
          ]);
          final e = await emergency();
          for (final x in [a, e]) {
            expect(objectRow(x.engine.sql, lo)['container'], to);
            expect(objectRow(x.engine.sql, o)['container'], to);
          }
        },
      );
    }
  });
}
