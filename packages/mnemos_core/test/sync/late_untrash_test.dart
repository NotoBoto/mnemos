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
  KnownOp show(Uint8List n) => op('node.set', {'node_id': n, 'hidden': false});
  KnownOp move(Uint8List n, Uint8List? to) =>
      op('node.move', {'node_id': n, 'parent_id': to});
  KnownOp gc(Uint8List o) => op('object.gc', {'object_id': o});
  KnownOp edit(Uint8List n, Uint8List o, Uint8List base) => op('node.version', {
    'node_id': n,
    'object_id': o,
    'base_object_id': base,
    'modified_at': 5,
  });

  Map<String, Object?> row(Uint8List n) => nodeRow(a.engine.sql, n)!;
  int state(Uint8List o) => objectState(a.engine.sql, o);

  bool hiddenHere(Uint8List node) {
    for (
      Uint8List? id = node;
      id != null;
      id = row(id)['parent_id'] as Uint8List?
    ) {
      if (row(id)['hidden'] == 1) return true;
    }
    return false;
  }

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

  test('files of a folder hidden after the purge: their erased versions are '
      'still known as hidden (SYNC-5.3-r, SYNC-10-f)', () async {
    final top = await dir(null, 'Личное'), d = await dir(top, 'Папка');
    final f = net.id(), o = net.id(), o2 = net.id(), cid = net.bytes(32);
    await a.run([
      objectAdd(net, o, cid: cid),
      fileNode(f, d, 'а.txt', o),
      objectAdd(net, o2),
      edit(f, o2, o),
      trash(d),
    ]);
    await expire([d]);
    await b.run([gc(o), hide(top)]);
    await a.run([untrash(d)]);
    expect([row(d), row(f)].map((r) => r['hidden']), [1, 0]);
    expect(contentIsHidden(a.engine, cid, size: 1), isTrue);
    await agree();
  });

  for (final how in ['untrash', 'move']) {
    test('what was done offline before the $how is not lost: name, flags; '
        'hidden stays hidden (SYNC-5.3-r, SYNC-5.2-h)', () async {
      final d = await dir(null, 'Папка');
      final (f, _) = await file(d, 'а.txt');
      final (g, _) = await file(null, 'б.txt');
      await a.run([hide(g)]);
      await a.run([trash(d), trash(g)]);
      await expire([d, g]);
      await a.run([
        op('node.rename', {'node_id': f, 'name': 'новое.txt'}),
        op('node.set', {'node_id': f, 'starred': true}),
        hide(d),
        show(g),
      ]);
      for (final n in [d, f, g]) {
        expect(row(n)['purged'], 2);
      }
      // Not found by a search while it is a tombstone.
      expect(
        a.engine.sql.select('SELECT 1 FROM fts_names WHERE node_id = ?', [f]),
        isEmpty,
      );
      await a.run([
        for (final n in [d, g]) how == 'move' ? move(n, null) : untrash(n),
      ]);
      expect(row(d)['purged'], 0);
      expect(row(d)['hidden'], 1);
      expect(row(g)['hidden'], 1, reason: 'the safe side');
      expect(row(f)['purged'], 0);
      expect(row(f)['name'], 'новое.txt');
      expect(row(f)['starred'], 1);
      await agree();
    });
  }

  // What was purged: the folder by the term, the folder by the user, only its
  // files by the user.
  for (final by in ['the term', 'the user', 'the user, only the files']) {
    for (final how in [
      'edit', 'revert', 'split', 'new file', 'new folder', 'move', 'untrash', //
    ]) {
      for (final deep in [false, true]) {
        test('a folder hidden offline after a purge by $by hides what comes '
            'out of it or goes into it ($how, '
            '${deep ? 'a folder in it' : 'itself'}, SYNC-5.2-h)', () async {
          final top = await dir(null, 'Личное');
          final d = deep ? await dir(top, 'Внутри') : top;
          final (f, o) = await file(d, 'а.txt');
          final (other, _) = await file(null, 'б.txt');
          if (by == 'the term') {
            await a.run([trash(top)]);
            await expire([top]);
          } else {
            await b.pull();
            await b.run([purge(by == 'the user' ? top : f)]);
            await a.pull();
          }
          final o2 = net.id(), added = net.id();
          await a.run([
            hide(top),
            objectAdd(net, o2),
            ...switch (how) {
              'edit' => [edit(f, o2, o)],
              'revert' => [
                op('node.revert', {'node_id': f, 'object_id': o}),
              ],
              'split' => [
                op('conflict.resolve', {
                  'node_id': f,
                  'split': [
                    {'object_id': o2, 'new_node_id': added},
                  ],
                }),
              ],
              'new file' => [fileNode(added, d, 'в.txt', o2)],
              'new folder' => [folder(added, d, 'Новая')],
              'move' => [move(other, d)],
              _ => [untrash(f)],
            },
          ]);
          final out = switch (how) {
            'edit' || 'split' => derivedNodeId(crypto, 'lost', f, o2),
            'revert' => derivedNodeId(crypto, 'lost', f, o),
            'new file' || 'new folder' => added,
            'move' => other,
            _ => f,
          };
          if (how == 'untrash' && by != 'the term') {
            expect(row(f)['purged'], 1); // does not come back
          } else {
            expect(row(out)['purged'], 0);
            expect(hiddenHere(out), isTrue);
          }
          await agree();
        });
      }
    }
  }

  for (final erased in [false, true]) {
    for (final what in ['file', if (!erased) 'folder']) {
      for (final to in ['hidden', 'in a hidden one', 'service', 'visible']) {
        test(
          'a move offline of a $what ${erased ? 'erased' : 'deleted by the '
                    'user'} into a folder ($to) leaves it deleted; a later edit '
          '${to == 'visible' ? 'is on view' : 'stays hidden'} '
          '(SYNC-5.2-h, SYNC-5.2-t)',
          () async {
            final h = await dir(null, 'Личное'),
                inside = await dir(h, 'Внутри');
            final d = await dir(null, 'Документы');
            final (f, o) = await file(d, 'а.txt');
            if (to != 'visible') await a.run([hide(h)]);
            final n = what == 'file' ? f : d;
            if (erased) {
              await a.run([trash(f)]);
              await expire([f]);
              net.clock += 31 * 24 * 3600;
              await b.run([gc(o)]);
              await a.pull();
              expect(state(o), 3);
            } else {
              await b.pull();
              await b.run([purge(n)]);
            }
            final target = switch (to) {
              'in a hidden one' => inside,
              'service' => hiddenFolderId,
              _ => h,
            };
            final o2 = net.id();
            await a.run([move(n, target), objectAdd(net, o2), edit(f, o2, o)]);
            expect(
              [row(n)['purged'], row(n)['parent_id'], row(n)['hidden']],
              [erased ? 2 : 1, n == f ? d : null, to == 'visible' ? 0 : 1],
            );
            final copy = derivedNodeId(crypto, 'lost', f, o2);
            expect(row(copy)['purged'], 0);
            expect(hiddenHere(copy), to != 'visible');
            await agree();
          },
        );
      }
    }
  }

  test('what the user deleted and then hid offline stays deleted and does not '
      'hold its content (SYNC-5.2-h, SYNC-5.3-r, SYNC-7.1-r)', () async {
    final d = await dir(null, 'Личное');
    final (f, o) = await file(d, 'а.txt');
    await b.pull();
    await b.run([purge(d)]);
    final o2 = net.id();
    await a.run([
      for (final n in [d, f]) ...[
        op('node.set', {'node_id': n, 'hidden': true, 'starred': true}),
        untrash(n),
        move(n, null),
        show(n),
      ],
      objectAdd(net, o2),
      edit(f, o2, o),
    ]);
    for (final n in [d, f]) {
      expect(
        [row(n)['purged'], row(n)['hidden'], row(n)['starred']],
        [1, 1, 0],
      );
    }
    await b.run([gc(o), gc(o2)]);
    await a.pull();
    expect([state(o), state(o2)], [3, isNot(3)]);
    await agree();
  });

  test('a rename or a flag of what the user deleted stays empty, but it can '
      'be hidden (SYNC-5.2-t, SYNC-5.2-h)', () async {
    final (f, _) = await file(null, 'а.txt');
    await a.run([purge(f)]);
    final was = row(f);
    await a.run([
      op('node.rename', {'node_id': f, 'name': 'новое.txt'}),
      op('node.set', {'node_id': f, 'starred': true}),
    ]);
    expect(row(f), was);
    await a.run([hide(f)]);
    expect(row(f), {...was, 'hidden': 1});
  });

  group('a move that arrives after the purge by the term (SYNC-5.3-r)', () {
    for (final own in [true, false]) {
      test('a file ${own ? 'in the bin itself' : 'of a folder in the bin'} is '
          'live where it was moved, and so are the next operations', () async {
        final d = await dir(null, 'Папка'), to = await dir(null, 'Куда');
        final (f, o) = await file(d, 'а.txt');
        await file(to, 'а.txt');
        await a.run([trash(own ? f : d)]);
        await expire([own ? f : d]);
        final o2 = net.id();
        await a.run([move(f, to), objectAdd(net, o2), edit(f, o2, o)]);
        expect(row(f), containsPair('purged', 0));
        expect(row(f)['parent_id'], to);
        expect(row(f)['name'], 'а (2).txt');
        for (final k in ['trashed_at', 'bin_from', 'purged_place']) {
          expect(row(f)[k], isNull);
        }
        expect(row(f)['object_id'], o2);
        expect([o, o2].map(state), [0, 0]);
        expect(row(d)['purged'], own ? 0 : 2);
        await agree();
      });
    }

    test('a folder comes back with what lay in it, not with what the user '
        'deleted or what is erased', () async {
      final to = await dir(null, 'Куда'), d = await dir(null, 'Папка');
      final (f, _) = await file(d, 'а.txt');
      final (gone, _) = await file(d, 'б.txt');
      final (erased, eo) = await file(d, 'в.txt');
      final (binned, _) = await file(d, 'г.txt');
      await a.run([purge(gone), trash(binned)]);
      net.clock += 10;
      await a.run([trash(d)]);
      await expire([d]);
      await b.run([gc(eo)]);
      await a.run([move(d, to)]);
      expect([d, f, gone, erased, binned].map((n) => row(n)['purged']), [
        0,
        0,
        1,
        2,
        0,
      ]);
      expect(row(d)['parent_id'], to);
      expect(row(f)['parent_id'], d);
      expect(row(binned)['trashed_at'], isNotNull);
      expect(row(binned)['bin_from'], net.clock);
      await agree();
    });

    test('nothing comes back after a purge by the user or without bytes, and '
        'no service folder is made', () async {
      final (f, _) = await file(null, 'а.txt');
      final (g, go) = await file(null, 'б.txt');
      await a.run([trash(f), trash(g)]);
      await expire([f, g]);
      await b.run([purge(f), gc(go)]);
      await a.run([move(f, null), move(g, net.id())]);
      expect([f, g].map((n) => row(n)['purged']), [1, 2]);
      expect(nodeRow(a.engine.sql, lostFolderId), isNull);
      await agree();
    });

    test('a target that is purged, hidden, in the folder itself or in the '
        'bin', () async {
      final gone = await dir(null, 'Нет'), secret = await dir(null, 'Личное');
      final d = await dir(null, 'Папка'), inner = await dir(d, 'Внутри');
      final bin = await dir(null, 'Корзина');
      final fs = [for (var i = 0; i < 4; i++) (await file(null, 'ф$i.txt')).$1];
      await a.run([
        hide(secret),
        hide(fs[3]),
        trash(gone),
        trash(secret),
        trash(d),
        for (final f in fs) trash(f),
      ]);
      await expire([gone, secret, d, ...fs]);
      await a.run([trash(bin)]);
      net.clock += 5 * day;
      await a.run([
        move(fs[0], gone),
        move(fs[1], secret),
        move(fs[2], bin),
        move(fs[3], null),
        move(d, inner),
      ]);
      expect(fs.map((f) => row(f)['parent_id']), [
        lostFolderId,
        hiddenFolderId,
        bin,
        null,
      ]);
      // The file in it is new there: the term starts again (SYNC-5.3-b).
      expect(row(bin)['bin_from'], net.clock);
      expect(row(fs[2])['trashed_at'], isNull);
      expect(row(fs[3])['hidden'], 1);
      expect(row(d)['parent_id'], lostFolderId);
      expect(row(inner)['parent_id'], d);
      expect(row(inner)['purged'], 0);
      await agree();
    });

    test('a file moved out of a folder hidden after the purge is visible, as '
        'without the purge (SYNC-5.2-h)', () async {
      final d = await dir(null, 'Папка');
      final (f, _) = await file(d, 'а.txt');
      await a.run([trash(f)]);
      await expire([f]);
      await b.run([hide(d)]);
      await a.run([move(f, null)]);
      expect(row(f)['hidden'], 0);
      await agree();
    });
  });

  // A map without the snapshots and dates of the channel.
  test('the very second of the term is still in time (SYNC-7.1-p)', () async {
    final (f, _) = await file(null, 'а.txt');
    await a.run([trash(f)]);
    final last = (row(f)['bin_from']! as int) + 30 * day;
    net.clock = last - 1;
    await a.run([purgeByTerm(f)]);
    expect([net.clock, row(f)['purged']], [last, 0]);
    await a.run([purgeByTerm(f)]);
    expect(row(f)['purged'], 2);
  });

  group('the emergency map (SYNC-12.2-b)', () {
    /// [snapshot]: on top of the last one published.
    Future<SimDevice> emergency({bool snapshot = false}) async {
      await a.pull();
      final e = SimDevice(net, 'E');
      addTearDown(e.dispose);
      if (snapshot) expect(await e.snapshots.loadBest(), isNotNull);
      e.engine.rewindForEmergency();
      await e.pull();
      expect(e.stopped, isNull);
      return e;
    }

    /// The live node with [object].
    Uint8List nodeWith(SimDevice x, Uint8List object) =>
        x.engine.sql.one(
              'SELECT node_id FROM nodes WHERE object_id = ? AND purged = 0',
              [object],
            )!['node_id']!
            as Uint8List;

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

    for (final deep in [false, true]) {
      test('a folder made in a folder purged too early, hidden, purged with it '
          'for real, then shown: what goes into it stays hidden '
          '(${deep ? 'deep' : 'direct'}, SYNC-5.2-h)', () async {
        final top = await dir(null, 'Папка');
        await a.run([trash(top)]);
        await b.run([purgeByTerm(top)]);
        final sub = await dir(top, 'Личное');
        final into = deep ? await dir(sub, 'Глубже') : sub;
        await a.run([hide(into)]);
        await expire([top]);
        expect(row(into)['purged'], 2);
        await a.run([show(into)]);
        final (f, _) = await file(into, 'а.txt');
        final e = await emergency();
        for (final x in [a, e]) {
          expect(hiddenOn(x, f), isTrue);
        }
        await a.run([move(into, null), show(into)]);
        // Brought back, it can be shown again.
        final e2 = await emergency();
        for (final x in [a, e2]) {
          expect(hiddenOn(x, into), isFalse);
        }
      });
    }

    test('showing or hiding a restored file on its own does not end the fate '
        'of its old folder (SYNC-5.2-h)', () async {
      final top = await dir(null, 'Личное'), d = await dir(top, 'Папка');
      final (f, _) = await file(d, 'а.txt');
      final (g, _) = await file(d, 'б.txt');
      await a.run([trash(f), trash(g)]);
      // Too early: empty in the channel.
      await b.run([purgeByTerm(f), purgeByTerm(g)]);
      await a.run([untrash(f), untrash(g), show(f), hide(g), show(g)]);
      await a.run([hide(top)]);
      final e = await emergency();
      for (final x in [a, e]) {
        expect([f, g].map((n) => hiddenOn(x, n)), [true, true]);
      }
    });

    for (final how in ['restored', 'moved']) {
      test('a folder $how brings back what the snapshot has as purged by the '
          'term, and starts the term of what is in the bin '
          '(SYNC-5.3-r)', () async {
        final d = await dir(null, 'Папка'), sub = await dir(d, 'Внутри');
        final (f, _) = await file(sub, 'а.txt');
        final (binned, _) = await file(sub, 'б.txt');
        final (gone, go) = await file(sub, 'в.txt');
        await a.run([trash(f), trash(gone)]);
        await expire([f, gone]);
        await b.run([gc(go)]);
        await b.snapshots.publish();
        await a.run([trash(binned)]);
        net.clock += 10;
        await a.run([trash(d)]);
        await expire([d]);
        await a.run([how == 'moved' ? move(d, null) : untrash(d)]);
        final back = row(f)['bin_from'];
        expect(back, isNotNull);
        final e = await emergency(snapshot: true);
        for (final x in [a, e]) {
          Map<String, Object?> at(Uint8List n) => nodeRow(x.engine.sql, n)!;
          expect([d, sub, f, binned, gone].map((n) => at(n)['purged']), [
            0,
            0,
            0,
            0,
            2,
          ]);
          expect([f, binned].map((n) => at(n)['bin_from']), [back, back]);
          expect([f, binned].map((n) => at(n)['parent_id']), [sub, sub]);
          expect(at(d)['trashed_at'], isNull);
          expect(at(d)['parent_id'], how == 'moved' ? isNull : lostFolderId);
        }
      });
    }

    test('a folder moved in the bin and purged for real later: what goes into '
        'it is hidden as in the channel (SYNC-5.2-h)', () async {
      final d = await dir(null, 'Личное');
      await a.run([hide(d), trash(d)]);
      // Too early: empty in the channel, so the move leaves it in the bin.
      await b.run([purgeByTerm(d)]);
      await a.run([move(d, null)]);
      expect(row(d)['trashed_at'], isNotNull);
      await expire([d]);
      await b.run([show(d)]);
      final (f, _) = await file(d, 'а.txt');
      final e = await emergency();
      for (final x in [a, e]) {
        expect(hiddenOn(x, f), isTrue);
      }
    });

    for (final how in ['restored', 'edited']) {
      test('a file $how in a folder that is on view only on the map outlives '
          'the folder (SYNC-5.3-k)', () async {
        final top = await dir(null, 'Верх');
        await a.run([trash(top)]);
        await b.run([purgeByTerm(top)]);
        await a.run([move(top, null)]);
        final d = await dir(null, 'Папка');
        final (f, o) = await file(d, 'а.txt');
        await a.run([move(d, top)]);
        final o2 = net.id();
        await a.run([
          if (how == 'edited') objectAdd(net, o2),
          how == 'edited' ? edit(f, o2, o) : untrash(f),
        ]);
        expect(row(f)['parent_id'], lostFolderId);
        await b.run([purge(d)]);
        final e = await emergency();
        for (final x in [a, e]) {
          expect(nodeRow(x.engine.sql, f)!['purged'], 0);
        }
      });
    }

    for (final early in [true, false]) {
      test(
        'a file moved out of a folder ${early ? 'purged too early' : 'after '
                  'its purge'} outlives it (SYNC-5.3-r)',
        () async {
          final d = await dir(null, 'Папка'), to = await dir(null, 'Куда');
          final (f, o) = await file(d, 'а.txt');
          final (own, _) = await file(to, 'б.txt');
          await a.run([trash(d), trash(own)]);
          if (early) {
            await b.run([purgeByTerm(d), purgeByTerm(own)]);
          } else {
            await expire([d, own]);
          }
          final o2 = net.id();
          await a.run([
            move(f, to),
            move(own, null),
            objectAdd(net, o2),
            edit(f, o2, o),
          ]);
          await b.run([purge(d)]);
          final e = await emergency();
          for (final x in [a, e]) {
            final r = nodeRow(x.engine.sql, f)!;
            expect([r['purged'], r['parent_id'], r['object_id']], [0, to, o2]);
          }
          final r = nodeRow(e.engine.sql, own)!;
          expect(
            [r['purged'], r['parent_id'], r['trashed_at']],
            [0, null, null],
          );
        },
      );
    }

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

    /// [live]: node → whether it is hidden, the same on both devices.
    void both(SimDevice e, Map<Uint8List, bool> live) {
      for (final x in [a, e]) {
        for (final MapEntry(key: n, value: hidden) in live.entries) {
          expect(nodeRow(x.engine.sql, n)!['purged'], 0);
          expect(hiddenOn(x, n), hidden);
        }
      }
    }

    for (final deep in [false, true]) {
      test('what goes into a folder made in a folder purged too early and then '
          'purged with it for real outlives it (${deep ? 'deep' : 'direct'}, '
          'SYNC-5.2-t)', () async {
        final top = await dir(null, 'Папка');
        await a.run([trash(top)]);
        await b.run([purgeByTerm(top)]);
        final sub = await dir(top, 'Внутри');
        final into = deep ? await dir(sub, 'Глубже') : sub;
        await expire([top]);
        final late = await dir(into, 'Новая');
        await b.run([purge(into)]);
        both(await emergency(), {late: false});
      });
    }

    test('the same, when the folder was moved into the one made in it '
        '(SYNC-5.2-t)', () async {
      final d = await dir(null, 'Папка');
      await a.run([trash(d)]);
      await expire([d]);
      final top = await dir(d, 'Верх');
      await a.run([move(d, top)]);
      net.clock += 62 * day;
      await b.run([purgeByTerm(d)]);
      final sub = await dir(d, 'Внутри');
      await a.run([trash(top)]);
      await expire([top]);
      final (f, _) = await file(sub, 'а.txt');
      await b.run([purge(sub)]);
      both(await emergency(), {f: false});
    });

    test('the same, when the later purge covers a chain of such folders '
        '(SYNC-5.2-t)', () async {
      final top = await dir(null, 'Папка');
      await a.run([trash(top)]);
      await b.run([purgeByTerm(top)]);
      final sub = await dir(top, 'Внутри');
      await a.run([trash(sub)]);
      await b.run([purgeByTerm(sub)]);
      final into = await dir(sub, 'Глубже');
      await expire([top]);
      final (f, _) = await file(into, 'а.txt');
      await b.run([purge(into)]);
      both(await emergency(), {f: false});
    });

    test('an erased file of a folder purged too early and then for real does '
        'not stop a repack (SYNC-7.3-d)', () async {
      final d = await dir(null, 'Папка');
      await a.run([trash(d)]);
      await b.run([purgeByTerm(d)]);
      final f = net.id(), o = net.id(), live = net.id(), lo = net.id();
      final box = net.id(), to = net.id();
      await a.run([
        containerAdd(net, box),
        fileIn(net, lo, box, off: 0),
        fileNode(live, null, 'живой.txt', lo),
        fileIn(net, o, box, off: 200),
        fileNode(f, d, 'а.txt', o),
      ]);
      await expire([d]);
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

    test('what was restored in the bin of the channel only outlives its '
        'folder, though that one was restored before (SYNC-5.3-k)', () async {
      final top = await dir(null, 'Верх');
      await a.run([trash(top)]);
      await expire([top]);
      await a.run([untrash(top)]);
      final mid = await dir(top, 'Папка'), d = await dir(mid, 'Внутри');
      await a.run([untrash(d)]); // nothing to restore
      final sub = await dir(d, 'Глубже');
      await a.run([trash(top)]);
      final (f, _) = await file(sub, 'а.txt');
      await a.run([untrash(f)]);
      expect(row(f)['parent_id'], lostFolderId);
      await b.run([purge(d)]);
      both(await emergency(), {f: false});
    });

    for (final how in ['restored', 'edited']) {
      test('a file $how in what is in the bin only on the map is hidden with '
          'its folder (SYNC-5.2-h)', () async {
        final top = await dir(null, 'Личное');
        await a.run([trash(top)]);
        final d = await dir(top, 'Папка');
        await expire([top]);
        await a.run([trash(d), untrash(top)]);
        expect(row(d)['trashed_at'], isNull);
        final (f, o) = await file(d, 'а.txt');
        final o2 = net.id();
        await a.run([
          if (how == 'edited') objectAdd(net, o2),
          how == 'edited' ? edit(f, o2, o) : untrash(f),
        ]);
        expect(row(f)['parent_id'], d);
        await b.run([hide(top)]);
        both(await emergency(), {f: true});
      });
    }

    test('the same, when what is in the bin only on the map was moved '
        '(SYNC-5.2-h)', () async {
      final top = await dir(null, 'Верх');
      await a.run([trash(top)]);
      final d = await dir(top, 'Личное');
      await expire([top]);
      await a.run([trash(d), untrash(top), move(d, null)]);
      expect(row(d)['trashed_at'], isNull);
      final (f, _) = await file(d, 'а.txt');
      await a.run([untrash(f), hide(d)]);
      expect(row(f)['parent_id'], d);
      both(await emergency(), {f: true});
    });

    test('a second restore does not end the fate of the first folder '
        '(SYNC-5.2-h)', () async {
      final top = await dir(null, 'Личное');
      await a.run([trash(top)]);
      await b.run([purgeByTerm(top)]);
      final (f, _) = await file(top, 'а.txt');
      await a.run([untrash(top), trash(f)]);
      await b.run([purgeByTerm(f)]);
      await a.run([untrash(f)]);
      expect(row(f)['parent_id'], top);
      await a.run([hide(top)]);
      both(await emergency(), {f: true});
    });

    for (final again in [false, true]) {
      test(
        'a file the user deleted with its folder, kept on the map, does not '
        'stop a repack${again ? ', restored once more' : ''} (SYNC-7.3-d)',
        () async {
          final top = await dir(null, 'Верх');
          await a.run([trash(top)]);
          await expire([top]);
          await a.run([untrash(top)]);
          final d = await dir(top, 'Папка');
          final f = net.id(), o = net.id(), live = net.id(), lo = net.id();
          final box = net.id(), to = net.id();
          await a.run([
            containerAdd(net, box),
            fileIn(net, lo, box, off: 0),
            fileNode(live, null, 'живой.txt', lo),
            fileIn(net, o, box, off: 200),
            fileNode(f, d, 'а.txt', o),
            untrash(f), // nothing to restore
          ]);
          await b.run([purge(d)]);
          if (again) await a.run([untrash(f)]); // empty in the channel
          await b.run([gc(o)]);
          await a.pull();
          expect(state(o), 3);
          await b.run([
            containerAdd(net, to),
            containerRepack(box, to, [(lo, 0, 200)]),
          ]);
          final e = await emergency();
          expect(nodeRow(e.engine.sql, f)!['purged'], 0);
          for (final x in [a, e]) {
            expect(objectRow(x.engine.sql, lo)['container'], to);
          }
        },
      );
    }

    for (final erased in [false, true]) {
      test('an edit of what came back only on the map '
          '(${erased ? 'erased' : 'purged before the snapshot'}) outlives the '
          'folder (SYNC-5.2-t, SYNC-5.3-r)', () async {
        final d = await dir(null, 'Папка');
        final (f, o) = await file(d, 'а.txt');
        await a.run([trash(erased ? d : f)]);
        await expire([erased ? d : f]);
        if (erased) {
          await b.run([gc(o)]);
        } else {
          await a.snapshots.publish();
          await a.run([trash(d)]);
          await b.run([purgeByTerm(d)]); // too early
        }
        final o2 = net.id();
        await a.run([untrash(d), objectAdd(net, o2), edit(f, o2, o)]);
        expect(row(f)['purged'], 2);
        await b.run([purge(d)]);
        final e = await emergency(snapshot: !erased);
        for (final x in [a, e]) {
          expect(
            x.engine.sql
                .select(
                  'SELECT parent_id FROM nodes WHERE object_id = ? AND purged = 0',
                  [o2],
                )
                .map((r) => r['parent_id']),
            [lostFolderId],
          );
        }
      });
    }

    test('what goes into a folder the user deleted, kept on the map, outlives '
        'it (SYNC-5.2-t)', () async {
      final top = await dir(null, 'Верх');
      await a.run([trash(top)]);
      await expire([top]);
      await a.run([untrash(top)]);
      final d = await dir(top, 'Папка'), sub = await dir(d, 'Внутри');
      await a.run([untrash(sub)]); // nothing to restore
      await b.run([purge(d)]);
      final (f, _) = await file(sub, 'а.txt');
      expect(row(f)['parent_id'], lostFolderId);
      await b.run([purge(sub)]);
      both(await emergency(), {f: false});
    });

    test('what goes into a folder that came back only on the map outlives it '
        '(SYNC-5.2-t, SYNC-5.3-r)', () async {
      final d = await dir(null, 'Папка'), sub = await dir(d, 'Внутри');
      await a.run([trash(d), trash(sub)]);
      net.clock += 31 * day;
      await file(d, 'б.txt'); // the term of the folder starts again
      await b.run([purgeByTerm(sub)]);
      await a.pull();
      await a.snapshots.publish();
      await b.run([purgeByTerm(d)]); // too early
      await a.run([untrash(d)]);
      expect(row(sub)['purged'], 2);
      final (f, _) = await file(sub, 'а.txt');
      await b.run([purge(d)]);
      both(await emergency(snapshot: true), {f: false});
    });

    test('an edited file in the bin outlives its folder, as its copy does '
        '(SYNC-5.3-k)', () async {
      final d = await dir(null, 'Папка');
      final (f, o) = await file(d, 'а.txt');
      final o2 = net.id();
      await a.run([trash(d)]);
      await b.run([purgeByTerm(d)]);
      await a.run([objectAdd(net, o2), edit(f, o2, o)]);
      expect(row(f)['parent_id'], lostFolderId);
      await b.run([purge(d)]);
      both(await emergency(), {f: false});
    });

    test('a folder moved into a hidden one hides what it may hold '
        '(SYNC-5.2-h)', () async {
      final d = await dir(null, 'Папка'), into = await dir(null, 'Личное');
      final (f, _) = await file(d, 'а.txt');
      await a.run([hide(into), trash(f)]);
      await b.run([purgeByTerm(f)]);
      await a.run([untrash(f), move(d, into)]);
      expect(row(f)['parent_id'], d);
      both(await emergency(), {f: true});
    });

    test(
      'the same, when the user has deleted the folder (SYNC-5.2-h)',
      () async {
        final d = await dir(null, 'Папка'), into = await dir(null, 'Личное');
        final (f, o) = await file(d, 'а.txt');
        await a.run([hide(into), trash(f)]);
        await b.run([purgeByTerm(f)]);
        await a.run([untrash(f)]);
        await b.run([purge(d)]);
        final o2 = net.id();
        await a.run([move(d, into), objectAdd(net, o2), edit(f, o2, o)]);
        final e = await emergency();
        for (final x in [a, e]) {
          expect(hiddenOn(x, nodeWith(x, o2)), isTrue);
        }
      },
    );

    test('a file taken out in the channel only does not go to the bin with '
        'its folder; then it hides with it all the same (SYNC-5.3-k, '
        'SYNC-5.2-h)', () async {
      Future<Uint8List> restoredIn(Uint8List top) async {
        final (f, _) = await file(top, 'а.txt');
        await a.run([untrash(f), trash(top)]);
        return f;
      }

      // In the bin of the channel, on view here.
      final early = await dir(null, 'Рано');
      await a.run([trash(early)]);
      await b.run([purgeByTerm(early)]);
      await a.run([move(early, null)]);
      final out = await restoredIn(early);
      // On view in both.
      final real = await dir(null, 'Верх');
      await a.run([trash(real)]);
      await expire([real]);
      await a.run([untrash(real)]);
      final inside = await restoredIn(real);
      await a.run([untrash(real), hide(real)]);
      final e = await emergency();
      both(e, {out: false, inside: true});
      for (final x in [a, e]) {
        expect(nodeRow(x.engine.sql, out)!['parent_id'], lostFolderId);
      }
    });

    for (final purged in [false, true]) {
      test('a restore ends the doubt a move left '
          '(${purged ? 'purged for real between' : 'not purged between'}, '
          'SYNC-5.3-r)', () async {
        final d = await dir(null, 'Папка');
        await a.run([trash(d)]);
        await b.run([purgeByTerm(d)]);
        await a.run([move(d, null)]);
        if (purged) await expire([d]);
        await a.run([untrash(d)]);
        await b.run([purgeByTerm(d)]); // nothing is in the bin
        await a.run([hide(d), show(d)]);
        both(await emergency(), {d: false});
      });
    }

    test('a file restored after its folder was hidden keeps an own flag '
        '(SYNC-5.3-r)', () async {
      final d = await dir(null, 'Личное');
      final (f, _) = await file(d, 'а.txt');
      await a.run([trash(f)]);
      await expire([f]);
      await a.run([hide(d), untrash(f), move(f, null)]);
      both(await emergency(), {f: true});
    });

    test('what the channel took out of a hidden folder keeps an own flag '
        '(SYNC-5.2-h)', () async {
      final top = await dir(null, 'Личное');
      await a.run([hide(top), trash(top)]);
      await b.run([purgeByTerm(top)]);
      await a.run([move(top, null)]);
      final (f, _) = await file(top, 'а.txt');
      await a.run([untrash(f)]);
      expect(row(f)['parent_id'], hiddenFolderId);
      final e = await emergency();
      // The new epoch does not know where else the file was.
      expect(nodeRow(e.engine.sql, f)!['hidden'], 1);
    });

    test('the copy an edit makes only on the map is hidden with the folder of '
        'the file (SYNC-5.2-h)', () async {
      final top = await dir(null, 'Личное');
      final (f, o) = await file(top, 'а.txt');
      final o2 = net.id();
      await a.run([trash(f)]);
      await b.run([purgeByTerm(f)]);
      await a.run([objectAdd(net, o2), edit(f, o2, o), hide(top)]);
      expect([row(f)['parent_id'], row(f)['object_id']], [top, o2]);
      final e = await emergency();
      final copy = e.engine.sql.one(
        'SELECT node_id FROM nodes WHERE object_id = ?',
        [o2],
      )!;
      expect(hiddenOn(e, copy['node_id']! as Uint8List), isTrue);
    });

    test('a file split off a conflict shares the places of the file '
        '(SYNC-5.4-c)', () async {
      final top = await dir(null, 'Верх');
      await a.run([trash(top)]);
      await b.run([purgeByTerm(top)]);
      await a.run([move(top, null)]);
      final d = await dir(null, 'Папка');
      final (f, _) = await file(d, 'а.txt');
      await a.run([move(d, top)]);
      final o2 = net.id(), split = net.id();
      await a.run([objectAdd(net, o2), edit(f, o2, net.id())]);
      await a.run([
        op('conflict.resolve', {
          'node_id': f,
          'split': [
            {'object_id': o2, 'new_node_id': split},
          ],
        }),
      ]);
      expect(row(split)['parent_id'], lostFolderId);
      await b.run([purge(d)]);
      both(await emergency(), {f: false, split: false});
    });

    test('what the channel took out to «Восстановленные скрытые» is not shown '
        'on its own (SYNC-5.2-h)', () async {
      final top = await dir(null, 'Верх');
      await a.run([trash(top)]);
      await b.run([purgeByTerm(top)]);
      await a.run([move(top, null)]);
      final d = await dir(null, 'Личное');
      final (f, _) = await file(d, 'а.txt');
      await a.run([hide(d), move(d, top), untrash(f)]);
      expect(row(f)['parent_id'], hiddenFolderId);
      await b.run([show(d), show(f)]);
      both(await emergency(), {f: true});
    });

    for (final hidden in [false, true]) {
      test('a file edited in a purged folder that was ${hidden ? '' : 'not '}'
          'hidden then is ${hidden ? 'hidden' : 'on view'} when the folder '
          'comes back (SYNC-5.2-h, SYNC-5.3-k)', () async {
        final top = await dir(null, 'Верх'), other = await dir(null, 'Личное');
        final d = await dir(top, 'Папка');
        final (f, o) = await file(d, 'а.txt');
        await a.run([trash(d)]);
        await b.run([purgeByTerm(d)]);
        final o2 = net.id();
        await a.run([
          if (hidden) hide(top),
          objectAdd(net, o2),
          edit(f, o2, o),
          hidden ? show(top) : hide(other),
          untrash(d),
        ]);
        expect(row(f)['parent_id'], hidden ? hiddenFolderId : lostFolderId);
        both(await emergency(), {f: hidden});
      });
    }

    test('a file that came back only on the map stays a possible tombstone '
        'when a folder below is restored too (SYNC-5.2-t)', () async {
      final d = await dir(null, 'Папка'), k = await dir(d, 'Внутри');
      final (f, o) = await file(k, 'а.txt');
      await a.run([trash(f)]);
      await expire([f]);
      await a.snapshots.publish();
      for (final n in [k, d]) {
        await a.run([trash(n)]);
        await b.run([purgeByTerm(n)]); // too early
      }
      final o2 = net.id();
      await a.run([untrash(d), untrash(k), objectAdd(net, o2), edit(f, o2, o)]);
      await b.run([purge(k)]);
      final e = await emergency(snapshot: true);
      // The same node, so that later operations of the channel find it.
      final copy = nodeWith(a, o2);
      expect(copy, isNot(f));
      expect(row(copy)['parent_id'], lostFolderId);
      expect(nodeWith(e, o2), copy);
    });

    test('a file edited in a folder no purge touched goes with the folder '
        '(SYNC-5.3-k)', () async {
      final d = await dir(null, 'Папка');
      final (f, o) = await file(d, 'а.txt');
      final o2 = net.id();
      await a.run([objectAdd(net, o2), edit(f, o2, o)]);
      await b.run([purge(d)]);
      final e = await emergency();
      for (final x in [a, e]) {
        expect(nodeRow(x.engine.sql, f)!['purged'], 1);
      }
    });

    test('a file restored out of a folder no purge touched is not hidden with '
        'it (SYNC-5.2-h)', () async {
      final d = await dir(null, 'Папка');
      final (f, _) = await file(d, 'а.txt');
      await a.run([trash(d), untrash(f), untrash(d), hide(d)]);
      expect(row(f)['parent_id'], lostFolderId);
      both(await emergency(), {f: false, d: true});
    });

    test('what the channel took out to «Восстановленные скрытые» outlives its '
        'folder (SYNC-5.2-h, SYNC-5.3-k)', () async {
      final top = await dir(null, 'Верх');
      await a.run([trash(top)]);
      await b.run([purgeByTerm(top)]);
      await a.run([move(top, null)]);
      final d = await dir(null, 'Личное');
      final (f, _) = await file(d, 'а.txt');
      await a.run([hide(d), move(d, top), untrash(f)]);
      await b.run([purge(d)]);
      final e = await emergency();
      both(e, {f: true});
      expect(nodeRow(e.engine.sql, f)!['parent_id'], hiddenFolderId);
    });

    test('a file split off a conflict is not hidden by a later place of the '
        'file (SYNC-5.4-c)', () async {
      final top = await dir(null, 'Верх'), other = await dir(null, 'Личное');
      await a.run([trash(top)]);
      await b.run([purgeByTerm(top)]);
      await a.run([move(top, null)]);
      final d = await dir(null, 'Папка');
      final (f, _) = await file(d, 'а.txt');
      await a.run([move(d, top)]);
      final o2 = net.id(), o3 = net.id(), split = net.id();
      await a.run([objectAdd(net, o2), edit(f, o2, net.id())]);
      await a.run([
        op('conflict.resolve', {
          'node_id': f,
          'split': [
            {'object_id': o2, 'new_node_id': split},
          ],
        }),
      ]);
      await a.run([hide(f), trash(f)]);
      await b.run([purgeByTerm(f)]);
      final now = row(f)['object_id']! as Uint8List;
      await a.run([objectAdd(net, o3), edit(f, o3, now), hide(other)]);
      both(await emergency(), {split: false});
    });

    test('a later purge covers what may lie deep in a folder it may cover: '
        'what goes into it outlives it (SYNC-5.2-t)', () async {
      final top = await dir(null, 'Папка');
      await a.run([trash(top)]);
      await b.run([purgeByTerm(top)]);
      final sub = await dir(top, 'Внутри'), deep = await dir(sub, 'Глубже');
      await a.run([trash(deep)]);
      await b.run([purgeByTerm(deep)]);
      final into = await dir(deep, 'Ещё');
      await expire([top]);
      final late = await dir(into, 'Новая');
      await b.run([purge(into)]);
      both(await emergency(), {late: false});
    });

    test('the same, when the doubt about the inner folder is older '
        '(SYNC-5.2-t)', () async {
      final top = await dir(null, 'Верх'), d = await dir(top, 'Папка');
      await a.run([trash(d)]);
      await b.run([purgeByTerm(d)]);
      final into = await dir(d, 'Внутри');
      await a.run([untrash(d), trash(top)]);
      await expire([top]);
      final late = await dir(into, 'Новая');
      await b.run([purge(into)]);
      both(await emergency(), {late: false});
    });
  });
}
