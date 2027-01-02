// SYNC-12.2-d: which copy a row of dates belongs to, when a text is in the
// channel more than once, keys change, or somebody posts without keys; and
// SYNC-12.2-c: a purge by the term while records are missing. Findings of
// the two reviews of PR #171.
import 'dart:convert';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/lost_map.dart';
import '../support/sync_sim.dart';

const day = 24 * 3600;

KnownOp node(String type, Uint8List n, [Map<String, Object?>? v]) =>
    op('node.$type', {'node_id': n, ...?v});

void main() {
  setUpAll(initCrypto);

  late SimNet net;
  late SimDevice a, b;
  late Uint8List d, f, o1;

  Future<void> settle() async {
    await a.settle();
    await b.settle();
  }

  /// The text of the record with [ops], sent by [x].
  Future<String> run(SimDevice x, List<KnownOp> ops) async {
    x.enqueue(ops);
    await x.settle();
    final text = net.messages.last.text!;
    await settle();
    return text;
  }

  setUp(() async {
    net = SimNet(seed: 11);
    a = SimDevice(net, 'A');
    b = SimDevice(net, 'B');
    addTearDown(a.dispose);
    addTearDown(b.dispose);
    d = net.id();
    f = net.id();
    o1 = net.id();
    await run(a, [register(a)]);
    await run(b, [register(b)]);
    await run(a, [folder(d, null, 'D'), objectAdd(net, o1)]);
    await run(a, [fileNode(f, d, 'f.txt', o1)]);
  });

  Future<KeyRing> rotate() async {
    final old = net.ringFor(1);
    addTearDown(old.dispose);
    net.masters[2] = net.bytes(32);
    await a.run([
      op('keys.rotate', {'new_version': 2, 'keys_hash': net.bytes(32)}),
    ]);
    a.enterPassword();
    b.enterPassword();
    await settle();
    return old;
  }

  /// Anyone who can post in the storage channel, without a key.
  Future<void> repeat(String text) async {
    net.post(text);
    await settle();
  }

  Future<(SimDevice, RestoredState)> restore(SimMirror m) async {
    final (e, r) = await m.restore();
    addTearDown(e.dispose);
    return (e, r);
  }

  Future<void> exact(SimMirror m) async {
    final (e, r) = await restore(m);
    expect((r.approximate, r.mayBeOlder), (false, false));
    expect(e.hash, a.hash);
  }

  Future<void> drop(SimMirror m, String text) async {
    m.fs.files.removeWhere(
      (k, v) => k.startsWith('journal/') && utf8.decode(v) == text,
    );
    await m.copies.deleteMessages([
      for (final x in m.copies.messages)
        if (x.text == text) x.id,
    ]);
  }

  String seal(
    KeyRing keys,
    List<(ChannelMessage, {int? id, int? date})> rows,
  ) => sealMirrorDates(
    crypto: crypto,
    keys: keys,
    mirrorId: Uint8List(16),
    epoch: 0,
    rows: [
      for (final (x, :id, :date) in rows)
        (
          id: id ?? x.id,
          date: date ?? x.date,
          kind: MirrorKind.journal,
          mark: mirrorMark(crypto, x.text, null),
        ),
    ],
  );

  List<ChannelMessage> journal() => [
    for (final m in net.messages)
      if (m.text?.startsWith('μj1:') ?? false) m,
  ];

  for (final account in [false, true]) {
    final where = account ? 'second account' : 'disk';
    SimMirror mirror() => SimMirror(net, a, account: account);

    for (final what in ['rename', 'hide']) {
      for (final later in ['nothing', 'a checkpoint', 'a damaged snapshot']) {
        test('a record repeated after a key change keeps its date: $what, '
            'then $later ($where)', () async {
          final m = mirror();
          final t = await run(b, [
            what == 'rename'
                ? node('rename', f, {'name': 'g.txt'})
                : node('set', f, {'hidden': true}),
          ]);
          await m.copy();
          await rotate();
          if (later == 'a checkpoint') {
            await run(a, [a.engine.makeCheckpoint()]);
          } else if (later == 'a damaged snapshot') {
            await a.snapshots.publish();
            await settle();
          }
          await repeat(t);
          await m.copy();
          if (later == 'a damaged snapshot') {
            final part = m.copies.messages.where(
              (x) => parsePartFileName(x.fileName) != null,
            );
            for (final x in part) {
              m.copies.documents[x.id] = Uint8List(9);
            }
            m.fs.files.updateAll(
              (k, v) => k.startsWith('objects/') && k.endsWith('.mnm')
                  ? Uint8List(9)
                  : v,
            );
          }
          await m.loseMap();
          await exact(m);
          final (e, _) = await restore(m);
          final row = nodeRow(e.engine.sql, f)!;
          expect(
            what == 'rename' ? row['name'] : row['hidden'],
            what == 'rename' ? 'g.txt' : 1,
          );
        });
      }
    }

    test('the genuine copy is gone, its repeat is there: the user is told '
        '($where)', () async {
      final m = mirror();
      final t = await run(b, [
        node('rename', f, {'name': 'g.txt'}),
      ]);
      await m.copy();
      final genuine = [
        for (final c in await m.store.enumerate())
          if (c.text == t) c.loc,
      ];
      await rotate();
      await repeat(t);
      await m.copy();
      await m.loseMap();
      await m.store.remove(genuine);
      final (_, r) = await restore(m);
      expect(r.approximate || r.recordsMissing, isTrue);
      expect(r.recordsMissing, isTrue);
    });

    test('records without dates repeated later are not dated by the repeat '
        '(a mirror begun before the dates, $where)', () async {
      await run(a, [node('trash', d)]);
      net.clock += 5 * day;
      await run(b, [
        node('purge', d, {'expired': true}), // empty: too early
      ]);
      await run(a, [node('untrash', d)]);
      final m = mirror();
      await m.copy();
      await m.loseDates();
      for (final (i, x) in [...journal()].indexed) {
        if (i == 5) net.clock += 31 * day;
        net.post(x.text);
      }
      await settle();
      await m.copy();
      await m.loseMap();
      final (_, r) = await restore(m);
      // On a disk the name tells the two copies apart.
      expect(r.approximate, isTrue);
    });

    test('one text twice in one block and in the next: every copy has its '
        'row ($where)', () async {
      final t = await run(b, [
        node('rename', f, {'name': 'g.txt'}),
      ]);
      await repeat(t);
      final m = mirror();
      await m.copy();
      await repeat(t);
      await run(a, [
        node('rename', d, {'name': 'E'}),
      ]);
      await m.copy();
      await m.loseMap();
      await exact(m);
    });

    test('an old key gives the id of a newer record to another text '
        '($where)', () async {
      final m = mirror();
      await m.copy();
      final old = await rotate();
      const junk = ChannelMessage(id: 1, date: 1, text: 'μj1:junk');
      await run(a, [
        node('rename', f, {'name': 'new.txt'}),
      ]);
      final victim = net.messages.last;
      if (account) {
        m.copies.post(seal(old, [(junk, id: victim.id, date: 1)]));
        m.copies.post(junk.text);
      }
      await m.copy();
      await m.loseMap();
      if (!account) {
        final text = seal(old, [(junk, id: victim.id, date: 1)]);
        m.fs.files['journal/0.mnj'] = utf8.encode('μj1:junk');
        m.fs.files[mirrorDatesPath(crypto, text)] = utf8.encode(text);
      }
      final (e, r) = await restore(m);
      expect(r.approximate, isFalse);
      expect(nodeRow(e.engine.sql, f)!['name'], 'new.txt');
      // The junk itself: on a disk its name puts it before all.
      expect(r.recordsMissing, account);
    });

    test('the last batch is lost with its records: an intact map tells by '
        'the dates, a lagging mirror does not ($where)', () async {
      final m = mirror();
      await m.copy();
      final files = {...m.fs.files.keys};
      final ids = {for (final x in m.copies.messages) x.id};
      await run(b, [
        node('rename', f, {'name': 'g.txt'}),
      ]);
      // Not copied yet: the mirror lags.
      final (e1, r1) = await restore(m);
      expect((r1.emergency, r1.mayBeOlder), (false, false));
      expect(nodeRow(e1.engine.sql, f)!['name'], 'f.txt');
      await m.copy();
      final (_, whole) = await restore(m);
      expect((whole.emergency, whole.mayBeOlder), (false, false));
      m.fs.files.removeWhere(
        (k, _) => !files.contains(k) && !k.startsWith('meta/dates/'),
      );
      await m.copies.deleteMessages([
        for (final x in m.copies.messages)
          if (!ids.contains(x.id) && !(x.text?.startsWith('μd1:') ?? false))
            x.id,
      ]);
      final (e, r) = await restore(m);
      expect((r.emergency, r.recordsMissing), (false, true));
      expect(nodeRow(e.engine.sql, f)!['name'], 'f.txt');
    });

    test('a block cut off after its dates: told until the next run, also if '
        'the record has left the channel since ($where)', () async {
      final m = mirror();
      await m.copy();
      await run(b, [
        node('rename', f, {'name': 'g.txt'}),
      ]);
      await expectLater(m.copy(OnlyDates(m.store)), throwsStateError);
      final (_, r) = await restore(m);
      expect((r.emergency, r.recordsMissing), (false, true));
      final gone = net.messages.last.id;
      await a.snapshots.publish();
      net.deleteExternally(gone);
      await settle();
      await m.copy();
      final (e, after) = await restore(m);
      expect((after.emergency, after.mayBeOlder), (false, false));
      expect(nodeRow(e.engine.sql, f)!['name'], 'g.txt');
      await m.loseMap();
      await exact(m);
    });

    test('a lost record is told after the fall back to stand-in dates too '
        '($where)', () async {
      final m = mirror();
      await m.copy();
      await m.loseDates();
      final t = await run(b, [
        node('rename', f, {'name': 'g.txt'}),
      ]);
      await m.copy();
      await m.loseMap();
      await drop(m, t);
      final (_, r) = await restore(m);
      expect((r.approximate, r.recordsMissing), (true, true));
    });

    test('a record the channel itself skipped for its old key needs no date '
        '($where)', () async {
      // B does not know of the change yet.
      b.enqueue([
        node('rename', f, {'name': 'late.txt'}),
      ]);
      final out = b.engine.nextOutgoing(caughtUp: true, nowMs: 0)!;
      await rotate();
      net.post(out.text);
      await a.settle();
      expect(nodeRow(a.engine.sql, f)!['name'], 'f.txt');
      final m = mirror();
      await m.copy();
      await m.loseDates();
      await a.snapshots.publish();
      await a.settle();
      await m.copy();
      await m.loseMap();
      await exact(m);
    });

    test('the copying was cut off after a key change: a purge by the term '
        'deletes nothing ($where; SYNC-12.2-c)', () async {
      await run(a, [node('trash', f)]);
      net.clock += 31 * day;
      await run(a, [
        node('purge', f, {'expired': true}),
      ]);
      expect(nodeRow(a.engine.sql, f)!['purged'], isNot(0));
      final m = mirror();
      await m.copy();
      final files = {...m.fs.files.keys};
      final ids = {for (final x in m.copies.messages) x.id};
      final old = await rotate();
      await m.copy();
      // The batch of the map with the new key was not written yet.
      m.fs.files.removeWhere(
        (k, _) => k.startsWith('meta/map/') && !files.contains(k),
      );
      await m.copies.deleteMessages([
        for (final x in m.copies.messages)
          if (!ids.contains(x.id) && x.text == null) x.id,
      ]);
      final (e, r, _) = await m.restoreView(keys: old);
      addTearDown(e.dispose);
      expect((r.emergency, r.recordsMissing), (false, true));
      expect(nodeRow(e.engine.sql, f)!['purged'], 0);
    });

    for (final lostMap in [false, true]) {
      final map = lostMap ? 'lost' : 'intact';
      // The user's decision of 01.01.2027: nothing tells that it was hidden.
      for (final hideLost in [false, true]) {
        test('records are missing: a hidden file purged by the term is '
            '${hideLost ? 'on view, its «hide» is the lost one' : 'hidden'} '
            'in the bin, map $map ($where; SYNC-12.2-c)', () async {
          final hide = await run(b, [
            node('set', f, {'hidden': true}),
          ]);
          final other = await run(b, [folder(net.id(), null, 'other')]);
          await run(a, [node('trash', f)]);
          net.clock += 31 * day;
          await run(a, [
            node('purge', f, {'expired': true}),
          ]);
          final there = nodeRow(a.engine.sql, f)!;
          expect((there['purged'], there['hidden']), (2, 1));
          final m = mirror();
          await m.copy();
          if (lostMap) await m.loseMap();
          await drop(m, hideLost ? hide : other);
          final (e, r, _) = await m.restoreView();
          addTearDown(e.dispose);
          expect((r.emergency, r.recordsMissing), (lostMap, true));
          final row = nodeRow(e.engine.sql, f)!;
          expect(row['purged'], 0);
          expect(row['trashed_at'], isNotNull);
          expect(row['hidden'], hideLost ? 0 : 1);
        });
      }

      test('records are missing: a purge by the term deletes nothing, map '
          '$map ($where; SYNC-12.2-c)', () async {
        await run(a, [node('trash', f)]);
        net.clock += 31 * day;
        final t = await run(b, [node('untrash', f)]);
        await run(a, [
          node('purge', f, {'expired': true}), // empty in the channel
        ]);
        await run(a, [
          op('object.gc', {'object_id': o1}), // and so is this
        ]);
        expect(nodeRow(a.engine.sql, f)!['trashed_at'], isNull);
        // A share is revoked by its date as ever.
        final share = net.id();
        await run(a, [
          op('share.create', {
            'share_id': share,
            'kind': 'file',
            'live': false,
            'password': false,
            'title': 'a',
            'allow_save': false,
            'mfk': net.bytes(32),
            'node_ids': <Uint8List>[],
            'share_msg_ids': <int>[],
            'expires_at': 1000,
          }),
        ]);
        await run(a, [
          op('share.revoke', {'share_id': share, 'expired': true}),
        ]);
        final m = mirror();
        await m.copy();
        if (lostMap) await m.loseMap();
        await drop(m, t);
        final (e, r, view) = await m.restoreView();
        addTearDown(e.dispose);
        expect((r.emergency, r.approximate), (lostMap, false));
        expect(r.recordsMissing, isTrue);
        final row = nodeRow(e.engine.sql, f)!;
        expect(row['purged'], 0);
        expect(row['trashed_at'], isNotNull);
        expect(row['object_id'], o1);
        expect(
          e.engine.sql.one('SELECT state FROM objects WHERE object_id = ?', [
            o1,
          ])!['state'],
          0,
        );
        expect(
          e.engine.sql.one('SELECT revoked_at FROM shares WHERE share_id = ?', [
            share,
          ])!['revoked_at'],
          isNotNull,
        );

        // The term starts again with the new channel, not with the old date.
        final moved = SimNet(seed: 12, movedFrom: net)..clock += 400 * day;
        Future<void> move(SimDevice e, MirrorView view) => ChannelSwitch(
          engine: e.engine,
          view: view,
          sqlite: sqlite3,
          newChannel: moved,
          newChannelRef: moved.chatId,
          keysBin: Uint8List(50),
          fromMirrorChannel: false,
        ).run();
        // Cut off at its last message, a week later begun again, as
        // `mnemos_cli` does it: from the mirror.
        moved.cutOffJournal = true;
        await expectLater(move(e, view), throwsStateError);
        moved
          ..cutOffJournal = false
          ..clock += 7 * day;
        final (e2, _, view2) = await m.restoreView();
        addTearDown(e2.dispose);
        await move(e2, view2);
        final start = moved.messages.first.date;
        final after = nodeRow(e2.engine.sql, f)!;
        expect(after['bin_from'], start);
        expect(after['trashed_at'], row['trashed_at']);
        expect(e2.engine.sql.local('restart_bin'), isNull); // once

        // Another device sees the same, and so it stays for the full term.
        final there = SimDevice(moved, 'E', id: e2.deviceId, database: e2.db);
        there.lastId = there.engine.appliedUpto;
        final c = SimDevice(moved, 'C');
        addTearDown(c.dispose);
        expect(await c.join(), isNotNull);
        expect(c.hash, there.hash);
        expect(nodeRow(c.engine.sql, f), after);
        await c.run([register(c)]);
        for (final (at, purged) in [(30 * day, 0), (30 * day + 10, 2)]) {
          moved.clock = start + at - 1; // the date of the message: start + at
          await c.run([
            node('purge', f, {'expired': true}),
          ]);
          await there.pull();
          expect(nodeRow(c.engine.sql, f)!['purged'], purged);
          expect(there.hash, c.hash);
        }
        there.engine.dispose();
        there.ring.dispose();
      });

      test('records are missing: a file purged by the term before the '
          'snapshot, restored and purged again after it is in the bin, with '
          'its previews, map $map ($where; SYNC-12.2-c)', () async {
        final pack = net.id();
        await run(a, [
          objectAdd(net, pack, type: 3),
          op('thumbs.add', {
            'pack_id': pack,
            'entries': [
              {'object_id': o1, 'size_class': 1, 'idx': 0},
            ],
          }),
        ]);
        await run(a, [node('trash', f)]);
        net.clock += 31 * day;
        await run(a, [
          node('purge', f, {'expired': true}),
        ]);
        expect(nodeRow(a.engine.sql, f)!['purged'], 2);
        await a.snapshots.publish();
        await settle();
        await run(b, [node('untrash', f)]); // late: back from the tombstone
        expect(nodeRow(a.engine.sql, f)!['purged'], 0);
        await run(a, [node('trash', f)]);
        net.clock += 31 * day;
        final t = await run(b, [node('untrash', f)]);
        // All empty in the channel.
        await run(a, [
          node('purge', f, {'expired': true}),
        ]);
        await run(a, [
          op('object.gc', {'object_id': o1}),
        ]);
        await run(a, [
          op('object.gc', {'object_id': pack}),
        ]);
        expect(nodeRow(a.engine.sql, f)!['trashed_at'], isNull);
        final m = mirror();
        await m.copy();
        if (lostMap) await m.loseMap();
        await drop(m, t);
        final (e, r) = await restore(m);
        expect((r.recordsMissing, r.approximate), (true, false));
        final row = nodeRow(e.engine.sql, f)!;
        expect((row['purged'], row['trashed_at'] == null), (0, false));
        for (final id in [o1, pack]) {
          expect(
            e.engine.sql.one('SELECT state FROM objects WHERE object_id = ?', [
              id,
            ])!['state'],
            0,
          );
        }
      });

      test('records are missing: a container repacked after a purge by the '
          'term keeps its live files, a purge that is empty by its date is '
          'empty, map $map ($where; SYNC-12.2-c)', () async {
        final box = net.id(), box2 = net.id(), p = net.id(), q = net.id();
        final op1 = net.id(), oq = net.id();
        // Deleted for good before the snapshot: stays so, also in a folder
        // deleted after it.
        final z = net.id(), y = net.id(), dir = net.id();
        await run(a, [
          folder(z, null, 'z'),
          folder(dir, null, 'dir'),
          folder(y, dir, 'y'),
        ]);
        await run(a, [node('trash', z), node('trash', y)]);
        net.clock += 31 * day;
        await run(a, [
          node('purge', z, {'expired': true}),
          node('purge', y, {'expired': true}),
        ]);
        await a.snapshots.publish();
        await settle();
        await run(a, [node('trash', dir)]);
        net.clock += 31 * day;
        await run(a, [
          node('purge', dir, {'expired': true}),
        ]);
        await run(a, [
          containerAdd(net, box),
          fileIn(net, op1, box, off: 0),
          fileIn(net, oq, box, off: 200),
          fileNode(p, null, 'p', op1),
          fileNode(q, null, 'q', oq),
        ]);
        await run(a, [node('trash', p)]);
        net.clock += 31 * day;
        await run(a, [
          node('purge', p, {'expired': true}),
        ]);
        await run(a, [
          op('object.gc', {'object_id': op1}),
        ]);
        await run(a, [
          containerAdd(net, box2),
          containerRepack(box, box2, [(oq, 0, 200)]),
        ]);
        await run(a, [
          op('object.gc', {'object_id': box}),
        ]);
        await run(a, [node('trash', d)]);
        await run(a, [
          node('purge', d, {'expired': true}), // too early
        ]);
        await run(a, [node('untrash', d)]);
        final t = await run(b, [
          node('rename', f, {'name': 'g.txt'}),
        ]);
        final m = mirror();
        await m.copy();
        if (lostMap) await m.loseMap();
        await drop(m, t);
        final (e, r) = await restore(m);
        expect((r.recordsMissing, r.approximate), (true, false));
        final sql = e.engine.sql;
        expect(
          sql.one('SELECT container FROM objects WHERE object_id = ?', [
            oq,
          ])!['container'],
          box2,
        );
        expect(nodeRow(sql, p)!['purged'], 0);
        expect(
          [
            for (final x in [z, y, dir]) nodeRow(sql, x)!['purged'],
          ],
          [2, 2, 0],
        );
        Object? state(Uint8List id) => sql.one(
          'SELECT state FROM objects WHERE object_id = ?',
          [id],
        )!['state'];
        // The switch looks for the bytes of both (SYNC-12.6-b).
        expect((state(op1), state(box)), (0, 0));
        expect(
          nodeRow(sql, d)!['parent_id'],
          nodeRow(a.engine.sql, d)!['parent_id'],
        );
      });
    }
  }

  group('second account, what is posted in the mirror channel', () {
    /// The mirror channel message by message: texts, and rows to seal.
    Future<SimMirror> posted(List<String> texts) async {
      final m = SimMirror(net, a, account: true);
      await m.copy();
      await m.loseMap();
      await m.loseDates();
      await m.copies.deleteMessages([for (final x in m.copies.messages) x.id]);
      texts.forEach(m.copies.post);
      return m;
    }

    test('whoever holds an old key cannot date a copy', () async {
      final t = await run(b, [
        node('rename', f, {'name': 'g.txt'}),
      ]);
      await run(a, [
        node('rename', f, {'name': 'h.txt'}),
      ]);
      final all = journal();
      final target = all.firstWhere((x) => x.text == t);
      final old = await rotate();
      final rest = journal().skip(all.length).toList();
      final honest = [
        seal(old, [for (final x in all) (x, id: null, date: null)]),
        for (final x in all) x.text!,
      ];
      final tail = [
        seal(a.ring, [for (final x in rest) (x, id: null, date: null)]),
        for (final x in rest) x.text!,
      ];
      // Before the mirror wrote with the new key: another date for a later
      // copy, or the id of the genuine one.
      for (final id in [1, target.id]) {
        final m = await posted([
          ...honest,
          seal(old, [(target, id: id, date: 5)]),
          t,
          ...tail,
        ]);
        final (e, r) = await restore(m);
        if (!r.approximate) expect(e.hash, a.hash);
        expect(r.approximate, id == 1);
      }
      // After that the old key counts for nothing.
      final m = await posted([
        ...honest,
        ...tail,
        seal(old, [(target, id: 1, date: 5)]),
        t,
      ]);
      await exact(m);
    });

    test('two devices led the mirror at once: a copy between their records '
        'is not dated at random', () async {
      final t = await run(b, [
        node('rename', f, {'name': 'g.txt'}),
      ]);
      await run(a, [
        node('rename', f, {'name': 'h.txt'}),
      ]);
      final first = journal();
      await repeat(t);
      final again = net.messages.last;
      final m = await posted([
        seal(a.ring, [for (final x in first) (x, id: null, date: null)]),
        for (final x in first)
          if (x.text != t) x.text!,
        seal(a.ring, [(again, id: null, date: null)]),
        t,
        t,
      ]);
      final (_, r) = await restore(m);
      expect(r.approximate, isTrue);
    });

    test(
      'a block copied again under a new key keeps the first copies',
      () async {
        await run(b, [
          node('rename', f, {'name': 'g.txt'}),
        ]);
        final all = journal();
        final old = await rotate();
        final every = journal();
        final m = await posted([
          seal(old, [for (final x in all) (x, id: null, date: null)]),
          for (final x in all) x.text!,
          seal(a.ring, [for (final x in every) (x, id: null, date: null)]),
          for (final x in every) x.text!,
        ]);
        await exact(m);
      },
    );

    test('of several documents with the name of a part the first whose '
        'caption names that part is moved with the channel', () async {
      // Two parts as an object over 2 GiB has; here they are 5 bytes each.
      final big = net.id(), n = net.id();
      final ids = <int>[];
      final bytes = [for (var i = 0; i < 2; i++) net.bytes(5)];
      for (var i = 0; i < 2; i++) {
        ids.add(
          net.post(
            null,
            fileName: partFileName(big, i),
            bytes: bytes[i],
            caption: EnvelopeCodec(crypto, a.ring).sealCaption(
              objectId: big,
              partIndex: i,
              plaintext: Caption(
                objectId: big,
                type: ObjectType.file,
                partIndex: i,
                partCount: 2,
                size: 3 << 30,
                mtime: 0,
                mime: 'video/mp4',
                fk: net.bytes(32),
                partHash: crypto.blake2b(bytes[i]),
              ).encode(),
            ),
          ),
        );
      }
      await run(a, [
        op('object.add', {
          'object_id': big,
          'type': 1,
          'fk': net.bytes(32),
          'size': 3 << 30,
          'mime': 'video/mp4',
          'padded': false,
          'parts': [
            for (final (i, id) in ids.indexed)
              {'msg_id': id, 'part_hash': crypto.blake2b(bytes[i])},
          ],
        }),
        fileNode(n, null, 'big.mp4', big),
      ]);
      final genuine = net.byId(ids[0])!.caption;
      for (final lostMap in [false, true]) {
        final m = SimMirror(net, a, account: true);
        // Part 0 shows the name of part 1 before it is there.
        await m.copies.sendDocument(
          partFileName(big, 1),
          Uint8List(7),
          caption: 'junk',
        );
        await m.copies.sendDocument(
          partFileName(big, 1),
          Uint8List(7),
          caption: genuine, // it names part 0
        );
        await m.copy();
        await m.copies.sendDocument(
          partFileName(big, 0),
          Uint8List(7),
          caption: 'junk',
        );
        if (lostMap) await m.loseMap();
        final contents = await readMirror(
          crypto: crypto,
          keys: a.ring,
          store: m.store,
          lastKnownDate: net.clock,
        );
        final e = SimDevice(net, 'E');
        addTearDown(e.dispose);
        final view = MirrorView(m.store, contents);
        final r = await restoreFromMirror(
          engine: e.engine,
          view: view,
          sqlite: sqlite3,
        );
        expect((r.emergency, r.mayBeOlder), (lostMap, false));
        await ChannelSwitch(
          engine: e.engine,
          view: view,
          sqlite: sqlite3,
          newChannel: m.copies,
          newChannelRef: -1003,
          keysBin: Uint8List(50),
          fromMirrorChannel: true,
          oldAdminRemoved: true,
        ).run();
        final at =
            cborDecode(
                  e.engine.sql.one(
                        'SELECT part_msg_ids FROM objects WHERE object_id = ?',
                        [big],
                      )!['part_msg_ids']!
                      as Uint8List,
                )!
                as List;
        expect(
          [for (final id in at) m.copies.byId(id as int)?.caption],
          [for (final id in ids) net.byId(id)!.caption],
        );
      }
    });
  });

  test('a mirror of a channel that was a mirror itself: the dates of its own '
      'epoch count, what an old epoch left needs none (SYNC-12.2-d)', () async {
    final first = SimMirror(net, a, account: true);
    final stale = await run(b, [
      node('rename', f, {'name': 'g.txt'}),
    ]);
    await first.copy();
    await drop(first, stale);
    final contents = await readMirror(
      crypto: crypto,
      keys: a.ring,
      store: first.store,
      lastKnownDate: net.clock,
    );
    final e = SimDevice(net, 'E');
    addTearDown(e.dispose);
    final view = MirrorView(first.store, contents);
    await restoreFromMirror(engine: e.engine, view: view, sqlite: sqlite3);
    final channel = first.copies;
    channel.clock = net.clock;
    await ChannelSwitch(
      engine: e.engine,
      view: view,
      sqlite: sqlite3,
      newChannel: channel,
      newChannelRef: channel.chatId,
      keysBin: Uint8List(50),
      fromMirrorChannel: true,
      oldAdminRemoved: true,
    ).run();
    Future<void> send(List<KnownOp> ops) async {
      e.engine.enqueue(ops, nowMs: 0);
      final out = e.engine.nextOutgoing(caughtUp: true, nowMs: 0)!;
      e.engine.onSendSucceeded(out.seq, channel.post(out.text));
      for (final x in channel.messages.toList()) {
        if (x.id > e.engine.appliedUpto) await e.engine.ingest(x);
      }
    }

    await send([register(e)]);
    await send([
      node('rename', f, {'name': 'new epoch'}),
    ]);
    // Records of the old epoch never applied here, after the move: one
    // mirrored, one put into the mirror without a date.
    channel.post(stale);
    await e.engine.ingest(channel.messages.last);
    final foreign = await run(b, [
      node('rename', f, {'name': 'i.txt'}),
    ]);
    for (final account in [false, true]) {
      final fs = MemoryMirrorFileSystem();
      final copies = InMemoryChannelBackend(chatId: -1004);
      channel.peers[copies.chatId] = copies;
      final store = account
          ? ChannelMirrorStore(
              mirror: copies,
              source: channel,
              mirrorChatId: copies.chatId,
            )
          : DiskMirrorStore(fs, source: channel);
      await MirrorCopier(
        engine: e.engine,
        source: channel,
        store: store,
        mirrorId: net.id(),
      ).run();
      fs.files.removeWhere((k, _) => k.startsWith('meta/map/'));
      fs.files['journal/999.mnj'] = utf8.encode(foreign);
      for (final m in copies.messages.toList()) {
        final name = parsePartFileName(m.fileName);
        if (name != null && m.id > copies.messages.last.id - 1) {
          await copies.deleteMessages([m.id]);
        }
      }
      copies.post(foreign);
      expect(
        [
          fs.files.values.map((v) => utf8.decode(v, allowMalformed: true)),
          copies.messages.map((m) => m.text),
        ].expand((x) => x).where((text) => text == stale),
        hasLength(1),
      );
      final back = await readMirror(
        crypto: crypto,
        keys: e.ring,
        store: account ? store : DiskMirrorStore(fs),
        lastKnownDate: channel.clock,
      );
      expect(back.emergency, isTrue);
      // Not the ids the old epoch gave the same texts.
      expect(back.undated, [foreign]);
      // On a disk the folder tells its own records from a copied text.
      expect(
        back.entries.any((x) => x.copy!.text?.startsWith('μd1:') ?? false),
        !account,
      );
      for (final x in back.entries) {
        if (!x.copy!.isJournal || x.copy!.text == foreign) continue;
        final real = channel.byId(x.id)!;
        expect((real.text, real.date), (x.copy!.text, x.date));
      }
      final g = SimDevice(net, 'G');
      addTearDown(g.dispose);
      final r = await restoreFromMirror(
        engine: g.engine,
        view: MirrorView(account ? store : DiskMirrorStore(fs), back),
        sqlite: sqlite3,
      );
      expect((g.engine.channelEpoch, r.approximate), (1, false));
      expect(g.hash, e.hash);
    }

    // Only the dates of the old epoch are left: nothing to tell by.
    final copies = InMemoryChannelBackend(chatId: -1005);
    channel.peers[copies.chatId] = copies;
    final store = ChannelMirrorStore(
      mirror: copies,
      source: channel,
      mirrorChatId: copies.chatId,
    );
    final mirrorId = net.id();
    await MirrorCopier(
      engine: e.engine,
      source: channel,
      store: store,
      mirrorId: mirrorId,
    ).run();
    int? epochOf(String? text) => text == null
        ? null
        : openMirrorDates(crypto: crypto, keys: e.ring, text: text)?.epoch;
    await copies.deleteMessages([
      for (final m in copies.messages)
        if (epochOf(m.text) == 1) m.id,
    ]);
    expect(copies.messages.map((m) => epochOf(m.text)), contains(0));
    final back = await readMirror(
      crypto: crypto,
      keys: e.ring,
      store: store,
      mirrorId: mirrorId,
    );
    expect(back.emergency, isFalse);
    expect(back.lost.where((l) => l.$1 == 0), isEmpty);
  });
}

/// [store] that fails right after the dates of a block.
final class OnlyDates implements MirrorStore {
  OnlyDates(this.store);
  final MirrorStore store;

  @override
  Future<void> putDates(String path, String text) => store.putDates(path, text);
  @override
  Future<int> stamp() => store.stamp();
  @override
  Future<List<MirrorCopy>> enumerate() => store.enumerate();
  @override
  Future<List<Object?>> copy(
    List<ChannelEntry> entries, {
    required Stream<List<int>> Function(ChannelEntry, Stream<List<int>>)
    checked,
  }) => throw StateError('cut off');
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}
