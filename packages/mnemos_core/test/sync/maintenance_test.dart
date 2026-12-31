// Automatic deletions and their conditions (INDEX_SYNC_SPEC.md 5.7, 7.1–7.3,
// 7.5, 8): clock check (SYNC-5.7-b), trash term, GC (SYNC-7.2-a/b/c),
// packs (SYNC-7.3-a), lost objects (SYNC-7.3-b), «Освободить место»
// (SYNC-7.3-c), settings (SYNC-8-a).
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
  final extra = <SimDevice>[];

  SimDevice device(String name) {
    final d = SimDevice(net, name);
    extra.add(d);
    return d;
  }

  setUp(() async {
    net = SimNet(seed: 9);
    a = SimDevice(net, 'A');
    b = SimDevice(net, 'B');
    await a.run([register(a)]);
    await b.run([register(b)]);
    await a.pull();
  });

  tearDown(() {
    for (final d in [a, b, ...extra]) {
      d.dispose();
    }
    extra.clear();
  });

  Maintenance m(SimDevice d) => Maintenance(engine: d.engine, channel: net);

  /// Automatic deletions queued by [Maintenance.run] (without device.seen).
  Future<List<String>> deletions(SimDevice d, int now) async => [
    for (final o in await m(d).run(now))
      if (o.type != 'device.seen') o.type,
  ];

  /// Every device reports what it read (device.seen) and settles.
  Future<void> allSeen(List<SimDevice> ds) async {
    for (final d in ds) {
      await d.pull();
      await m(d).run(net.clock, forceSeen: true);
      await d.settle();
    }
    for (final d in ds) {
      await d.pull();
    }
  }

  void trust(SimDevice d) =>
      m(d).noteFreshMessage(date: net.clock, nowSeconds: net.clock);

  group('clock and trash term (SYNC-5.7-b, SYNC-8-a)', () {
    test('deletions wait for a trusted clock; the term is a setting', () async {
      final f = net.id();
      await a.run([
        folder(f, null, 'старое'),
        folder(net.id(), f, 'внутри'),
        op('node.trash', {'node_id': f}),
      ]);
      final trashedAt = nodeRow(a.engine.sql, f)!['trashed_at']! as int;
      // 29 days: not yet.
      net.clock = trashedAt + 29 * day;
      trust(a);
      expect(await deletions(a, net.clock), isEmpty);
      // 31 days, but no fresh message seen within the last hour.
      final now = trashedAt + 31 * day;
      expect(m(a).clockTrusted(now), isFalse);
      expect(await deletions(a, now), isEmpty);
      // The device clock is 2 hours ahead of the message date.
      m(a).noteFreshMessage(date: now - 2 * 3600, nowSeconds: now);
      expect(m(a).clockTrusted(now), isFalse);
      net.clock = now;
      trust(a);
      expect(await deletions(a, now), ['node.purge']);
      await a.settle();
      expect(nodeRow(a.engine.sql, f)!['purged'], 2);
      // Tombstones keep a date in the bin (SYNC-5.3-p) and are not purged again.
      expect(await deletions(a, now), isEmpty);
      // A shorter term from the profile setting (SYNC-8-a, SYNC-8-b).
      final g = net.id();
      await b.run([
        SyncedSettings(b.engine).trashDaysOp(7),
        folder(g, null, 'ещё'),
        op('node.trash', {'node_id': g}),
      ]);
      await a.pull();
      expect(m(a).settings.trashDays, 7);
      net.clock += 6 * day;
      trust(a);
      expect(await deletions(a, net.clock), isEmpty);
      net.clock += 2 * day;
      trust(a);
      expect(await deletions(a, net.clock), ['node.purge']);
      await a.settle();
      await b.pull();
      expect(a.hash, b.hash);
    });

    for (final sealed in [false, true]) {
      test('a purge by the term that waited ${sealed ? 'sealed' : 'queued'} '
          'deletes only what is still due (SYNC-7.1-p)', () async {
        final ids = {
          for (final n in ['restored', 'again', 'due']) n: net.id(),
        };
        await a.run([
          for (final e in ids.entries) folder(e.value, null, e.key),
          for (final id in ids.values) op('node.trash', {'node_id': id}),
        ]);
        await b.pull();
        net.clock += 31 * day;
        trust(b);
        expect(await deletions(b, net.clock), hasLength(3));
        if (sealed) b.push(lost: true); // the send fails
        await a.run([
          op('node.untrash', {'node_id': ids['restored']}),
          op('node.untrash', {'node_id': ids['again']}),
          op('node.trash', {'node_id': ids['again']}),
        ]);
        await b.settle();
        await a.settle();
        int purged(String n) =>
            nodeRow(a.engine.sql, ids[n]!)!['purged']! as int;
        expect(purged('restored'), 0);
        expect(purged('again'), 0);
        expect(purged('due'), 2);
        expect(a.hash, b.hash);
        // The user deletes at any time.
        await a.run([
          op('node.purge', {'node_id': ids['again']}),
        ]);
        expect(purged('again'), 1);
      });
    }

    // Adversary of PR 156, B1: B, offline all the time, puts a node into a
    // folder whose term is over; the purge of A is queued or sealed already.
    for (final how in ['create', 'move', 'split']) {
      for (final sealed in [false, true]) {
        for (final first in [true, false]) {
          test('$how into an expired folder ${first ? 'before' : 'after'} its '
              '${sealed ? 'sealed' : 'queued'} purge: nothing is deleted '
              'unnoticed (SYNC-5.3-b, SYNC-7.1-p)', () async {
            final top = net.id(), d = net.id(), f = net.id();
            final o = [net.id(), net.id(), net.id()];
            KnownOp edit(int i) => op('node.version', {
              'node_id': f,
              'object_id': o[i],
              'base_object_id': o[0],
              'modified_at': 1,
            });
            await a.run([
              folder(top, null, 'top'),
              folder(d, top, 'd'),
              if (how != 'create') ...[
                objectAdd(net, o[0]),
                fileNode(f, how == 'split' ? d : null, 'f', o[0]),
              ],
              if (how == 'split') ...[
                objectAdd(net, o[1]),
                objectAdd(net, o[2]),
                edit(1),
                edit(2),
              ],
              op('node.trash', {'node_id': top}),
            ]);
            await b.pull();
            net.clock += 31 * day;
            trust(a);
            expect(await deletions(a, net.clock), ['node.purge']);
            if (sealed) a.push(lost: true); // the send fails
            if (!first) await a.settle();
            final copy = net.id();
            await b.run([
              ...switch (how) {
                'create' => [objectAdd(net, o[0]), fileNode(f, d, 'f', o[0])],
                'move' => [
                  op('node.move', {'node_id': f, 'parent_id': d}),
                ],
                _ => [
                  op('conflict.resolve', {
                    'node_id': f,
                    'split': [
                      {'object_id': o[2], 'new_node_id': copy},
                    ],
                  }),
                ],
              },
            ]);
            await a.settle();
            await b.settle();
            expect(a.hash, b.hash);
            final kept = how == 'split' ? o[2] : o[0];
            final live = a.engine.sql.select(
              'SELECT parent_id FROM nodes WHERE object_id = ? AND '
              'purged = 0',
              [kept],
            ).single;
            expect(live['parent_id'], first ? d : lostFolderId);
            expect(objectState(a.engine.sql, kept), 0);
            if (!first) return;
            // The term starts again, for the whole folder.
            net.clock += 29 * day;
            trust(a);
            expect(await deletions(a, net.clock), isEmpty);
            net.clock += 2 * day;
            trust(a);
            expect(await deletions(a, net.clock), ['node.purge']);
            await a.settle();
            expect(nodeRow(a.engine.sql, d)!['purged'], 2);
          });
        }
      }
    }

    test('what sets, moves and clears the start of the trash term '
        '(SYNC-5.3-b)', () async {
      // top (bin) / mid / d (bin) / {below (bin), f}; side (bin) in top.
      final ids = {
        for (final n in ['top', 'mid', 'd', 'below', 'side', 'x']) n: net.id(),
      };
      final f = net.id(), o = net.id(), o2 = net.id();
      Uint8List id(String n) => ids[n]!;
      KnownOp trash(String n) => op('node.trash', {'node_id': id(n)});
      KnownOp move(Uint8List n, String? to) => op('node.move', {
        'node_id': n,
        'parent_id': to == null ? null : id(to),
      });
      Map<String, int?> starts() => {
        for (final n in ids.keys)
          n: nodeRow(a.engine.sql, id(n))!['bin_from'] as int?,
      };
      // Runs [ops] and returns the date of their message.
      Future<int> at(List<KnownOp> ops) async {
        net.clock += day;
        await a.run(ops);
        return net.messages.last.date;
      }

      await a.run([
        folder(id('top'), null, 'top'),
        folder(id('mid'), id('top'), 'mid'),
        folder(id('d'), id('mid'), 'd'),
        folder(id('below'), id('d'), 'below'),
        folder(id('side'), id('top'), 'side'),
        folder(id('x'), null, 'x'),
        objectAdd(net, o),
        fileNode(f, null, 'f', o),
      ]);
      expect(starts().values, everyElement(isNull));
      final t0 = await at([
        for (final n in ['below', 'side', 'd', 'top', 'x']) trash(n),
      ]);
      final all = {
        'top': t0, 'mid': null, 'd': t0, 'below': t0, 'side': t0, 'x': t0, //
      };
      expect(starts(), all);
      await at([trash('d')]); // in the bin already: empty
      expect(starts(), all);
      // The folder and those above, not the ones next to it or below.
      final t1 = await at([move(f, 'd')]);
      expect(starts(), {...all, 'top': t1, 'd': t1});
      // Out again: nothing goes back. Another operation in it: nothing.
      await at([
        move(f, null),
        op('node.rename', {'node_id': id('below'), 'name': 'b'}),
      ]);
      expect(starts(), {...all, 'top': t1, 'd': t1});
      // A node that is in the bin itself keeps its own start.
      final t2 = await at([move(id('x'), 'mid')]);
      expect(starts(), {...all, 'top': t2, 'd': t1});
      expect(nodeRow(a.engine.sql, id('top'))!['trashed_at'], t0);
      // A message with an earlier date never moves the start back.
      net.clock -= 5 * day;
      await a.run([move(id('x'), 'mid')]);
      expect(net.messages.last.date, lessThan(t2));
      expect(starts(), {...all, 'top': t2, 'd': t1});
      net.clock += 5 * day;
      // Restored and in the bin again: a new start.
      await at([
        op('node.untrash', {'node_id': id('top')}),
      ]);
      expect(starts(), {...all, 'top': null, 'd': t1});
      final t3 = await at([trash('top')]);
      expect(starts(), {...all, 'top': t3, 'd': t1});
      // An edit restores a file; a tombstone has no start.
      await at([
        op('node.trash', {'node_id': f}),
        objectAdd(net, o2),
        op('node.version', {
          'node_id': f,
          'object_id': o2,
          'base_object_id': o,
          'modified_at': 1,
        }),
      ]);
      expect(nodeRow(a.engine.sql, f)!['bin_from'], isNull);
      await at([
        op('node.purge', {'node_id': id('top')}),
      ]);
      expect(starts().values, everyElement(isNull));
      expect(nodeRow(a.engine.sql, id('d'))!['trashed_at'], t0);
    });

    test('a purge by the term sent before the term was made longer deletes '
        'nothing (SYNC-7.1-p, SYNC-8-b)', () async {
      for (final days in [60, trashNeverPurge]) {
        await a.run([SyncedSettings(a.engine).trashDaysOp(30)]);
        final f = net.id();
        await a.run([
          folder(f, null, 'x'),
          op('node.trash', {'node_id': f}),
        ]);
        await b.pull();
        net.clock += 31 * day;
        trust(b);
        expect(await deletions(b, net.clock), ['node.purge']);
        await a.run([SyncedSettings(a.engine).trashDaysOp(days)]);
        await b.settle();
        expect(nodeRow(b.engine.sql, f)!['purged'], 0);
        await b.run([
          op('node.untrash', {'node_id': f}),
        ]);
        await a.pull();
      }
    });

    test('trash term: only 7/30/60/90 or «не очищать»; anything else reads '
        'as 30 everywhere (SYNC-8-b)', () async {
      final s = SyncedSettings(a.engine);
      expect(s.trashDays, defaultTrashDays);
      for (final bad in [2, -1, 31, 1000]) {
        expect(() => s.trashDaysOp(bad), throwsArgumentError);
      }
      final f = net.id();
      await a.run([
        s.trashDaysOp(trashNeverPurge),
        folder(f, null, 'навсегда'),
        op('node.trash', {'node_id': f}),
      ]);
      expect(s.trashDays, trashNeverPurge);
      // «не очищать»: no purge by term even after a year.
      net.clock += 400 * day;
      trust(a);
      expect(await deletions(a, net.clock), isEmpty);
      // Manual delete forever still works.
      final g = net.id();
      await a.run([
        folder(g, null, 'вручную'),
        op('node.trash', {'node_id': g}),
        op('node.purge', {'node_id': g}),
      ]);
      expect(nodeRow(a.engine.sql, g)!['purged'], 1);
      // A value outside the list (an older or foreign client) is stored by
      // apply as is but read as the default on every device.
      for (final odd in <Object>[45, '30', true]) {
        await b.run([
          SyncedSettings(b.engine).setOp('profile', 'trash_days', odd),
        ]);
        await a.pull();
        expect(s.trashDays, defaultTrashDays);
        expect(SyncedSettings(b.engine).trashDays, defaultTrashDays);
        expect(a.hash, b.hash);
      }
      // Back to «не очищать», then to a real term: what waits in the trash
      // longer than the term goes at once (counted from bin_from).
      await b.run([SyncedSettings(b.engine).trashDaysOp(trashNeverPurge)]);
      await a.pull();
      trust(a);
      expect(await deletions(a, net.clock), isEmpty);
      await b.run([SyncedSettings(b.engine).trashDaysOp(60)]);
      await a.pull();
      expect(s.trashDays, 60);
      trust(a);
      expect(await deletions(a, net.clock), ['node.purge']);
      await a.settle();
      expect(nodeRow(a.engine.sql, f)!['purged'], 2);
    });

    test('«не очищать» keeps GC of deleted files working (SYNC-8-b)', () async {
      await a.run([SyncedSettings(a.engine).trashDaysOp(trashNeverPurge)]);
      final (node, obj) = await a.uploadFile('x.bin', patternBytes(500, 6));
      await a.settle();
      await a.run([
        op('node.purge', {'node_id': node}),
      ]);
      await b.pull();
      net.clock += 31 * day;
      await allSeen([a, b]);
      trust(a);
      expect(await deletions(a, net.clock), ['object.gc']);
      await a.settle();
      expect(objectState(a.engine.sql, obj.objectId), 3);
    });

    test('settings: only app/profile, last wins, no value = default', () async {
      final s = SyncedSettings(a.engine);
      expect(() => s.setOp('device', 'x', 1), throwsA(anything));
      await a.run([s.setOp('app', 'theme', 'dark')]);
      await b.run([SyncedSettings(b.engine).setOp('app', 'theme', 'light')]);
      await a.pull();
      expect(s.get('app', 'theme'), 'light');
      await a.run([s.setOp('profile', 'trash_days', 7)]);
      expect(s.trashDays, 7);
      await a.run([s.setOp('profile', 'trash_days', null)]);
      expect(s.get('profile', 'trash_days'), isNull);
      expect(s.trashDays, defaultTrashDays);
      await b.pull();
      expect(a.hash, b.hash);
    });

    test('an expired share is revoked', () async {
      final share = net.id();
      await a.run([
        op('share.create', {
          'share_id': share,
          'kind': 'file',
          'live': false,
          'mfk': net.bytes(32),
          'password': false,
          'share_msg_ids': <int>[],
          'node_ids': <Uint8List>[],
          // Unix seconds, like the clock (SYNC-5.3-s, SHARE-7-a).
          'expires_at': net.clock + 10,
          'title': 'a.txt',
          'allow_save': false,
        }),
      ]);
      trust(a);
      expect(await deletions(a, net.clock), isEmpty);
      net.clock += 3600;
      trust(a);
      expect(await deletions(a, net.clock), ['share.revoke']);
      await a.settle();
      final row = a.engine.sql.one('SELECT revoked_at FROM shares');
      expect(row!['revoked_at'], isNotNull);
    });

    // B changes the term while the revocation of A waits to be sent.
    for (final sealed in [false, true]) {
      for (final first in [true, false]) {
        for (final longer in [true, false]) {
          test('a term made ${longer ? 'longer' : 'endless'} '
              '${first ? 'before' : 'after'} a ${sealed ? 'sealed' : 'queued'} '
              'revocation by the term (SYNC-5.3-e)', () async {
            final share = net.id();
            await a.run([
              op('share.create', {
                'share_id': share,
                'kind': 'file',
                'live': false,
                'mfk': net.bytes(32),
                'password': false,
                'share_msg_ids': <int>[],
                'node_ids': <Uint8List>[],
                'expires_at': net.clock + 10,
                'title': 'a.txt',
                'allow_save': false,
              }),
            ]);
            await b.pull();
            net.clock += 3600;
            trust(a);
            expect(await deletions(a, net.clock), ['share.revoke']);
            if (sealed) a.push(lost: true); // the send fails
            if (!first) await a.settle();
            await b.run([
              op('share.update', {'share_id': share, 'revision': 1}),
              op('share.set', {
                'share_id': share,
                'revision': 1,
                'manifest_object': net.id(),
                'expires_at': longer ? net.clock + day : null,
              }),
            ]);
            await a.settle();
            await b.settle();
            expect(a.hash, b.hash);
            Object? revoked() => a.engine.sql.one(
              'SELECT revoked_at FROM shares',
            )!['revoked_at'];
            expect(revoked(), first ? isNull : isNotNull);
            if (!first) return;
            trust(a);
            expect(await deletions(a, net.clock), isEmpty);
            if (longer) {
              net.clock += 2 * day;
              trust(a);
              expect(await deletions(a, net.clock), ['share.revoke']);
              await a.settle();
            } else {
              // The user revokes at any time.
              await a.run([
                op('share.revoke', {'share_id': share}),
              ]);
            }
            expect(revoked(), isNotNull);
          });
        }
      }
    }
  });

  group('garbage collection (SYNC-7.2-a, SYNC-7.2-b, SYNC-7.2-c)', () {
    test(
      '30 days and every active device; parts go after the own gc',
      () async {
        final (node, obj) = await a.uploadFile('x.bin', patternBytes(3000, 3));
        await a.settle();
        await a.run([
          op('node.purge', {'node_id': node}),
        ]);
        expect(objectState(a.engine.sql, obj.objectId), 2);
        await b.pull();
        net.clock += 31 * day;
        trust(a);
        // B has not reported device.seen past the deletion.
        expect(await m(a).gcCandidates(net.clock), isEmpty);
        await allSeen([a, b]);
        trust(a);
        final ops = await m(a).run(net.clock);
        expect(ops.map((o) => o.type), contains('object.gc'));
        // Not deleted before the own gc is applied.
        expect(await m(a).runDeletions(), 0);
        expect(net.byId(obj.parts.first.msgId), isNotNull);
        await a.settle();
        expect(objectState(a.engine.sql, obj.objectId), 3);
        expect(await m(a).runDeletions(), obj.parts.length);
        expect(net.byId(obj.parts.first.msgId), isNull);
        await b.pull();
        expect(a.hash, b.hash);
      },
    );

    test('a retired device is not waited for; a new reference wins', () async {
      final c = device('C');
      await c.run([register(c)]);
      final (node, obj) = await a.uploadFile('y.bin', patternBytes(100, 4));
      await a.settle();
      await a.run([
        op('node.purge', {'node_id': node}),
      ]);
      net.clock += 31 * day;
      await allSeen([a, b]);
      trust(a);
      expect(await m(a).gcCandidates(net.clock), isEmpty, reason: 'C silent');
      await a.run([m(a).retireOp(c.deviceId)]);
      trust(a);
      expect(await m(a).gcCandidates(net.clock), [obj.objectId]);
      // B references the object again before A's gc is applied.
      await b.pull();
      b.enqueue([fileNode(net.id(), null, 'снова.bin', obj.objectId)]);
      expect(b.push(), isTrue);
      await m(a).run(net.clock);
      await a.settle();
      expect(objectState(a.engine.sql, obj.objectId), 0, reason: '7.2-b');
      expect(a.engine.pendingPartDeletions(), isEmpty);
      await b.pull();
      expect(a.hash, b.hash);
    });

    test('an offline device returns after GC: reupload from the local '
        'source (SYNC-7.3-b)', () async {
      final data = patternBytes(4000, 7);
      final (node, obj) = await a.uploadFile('фото.jpg', data);
      await a.settle();
      await b.pull();
      // B keeps a local copy of the file (its backup folder).
      b.engine.sql.exec(
        'INSERT INTO local_assets(asset_key, cid, node_id) VALUES (?, ?, ?)',
        ['DCIM/фото.jpg', obj.cid, null],
      );
      await a.run([
        op('node.purge', {'node_id': node}),
      ]);
      await allSeen([a, b]);
      // B goes offline with an operation made from what it saw before.
      final copy = net.id();
      b.enqueue([fileNode(copy, null, 'копия.jpg', obj.objectId)]);
      net.clock += 31 * day;
      trust(a);
      await m(a).run(net.clock);
      await a.settle();
      await m(a).runDeletions();
      expect(objectState(a.engine.sql, obj.objectId), 3);
      // B comes back: its node points at a collected object.
      await b.settle();
      await a.pull();
      final lostA = m(a).lostFiles();
      expect(lostA.single.assetKey, isNull, reason: 'A: «данные утеряны»');
      final lost = m(b).lostFiles().single;
      expect(lost.assetKey, 'DCIM/фото.jpg');
      final (_, again) = await b.uploadFile('tmp', data);
      // uploadFile queued a node of its own; keep only the object.
      b.engine.sql.exec('DELETE FROM pending_ops');
      b.enqueue([again.addOp(), lost.versionOp(again.objectId, modifiedAt: 1)]);
      await b.settle();
      await a.pull();
      expect(m(a).lostFiles(), isEmpty);
      expect(nodeRow(a.engine.sql, copy)!['object_id'], again.objectId);
      expect(a.hash, b.hash);
    });
  });

  group('packs (SYNC-7.3-a)', () {
    Future<(Uint8List, List<Uint8List>)> thumbsFor(List<Uint8List> objs) async {
      final imgs = [for (var i = 0; i < objs.length; i++) patternBytes(50, i)];
      final up = await uploadObject(
        crypto: crypto,
        keys: a.ring,
        channel: net,
        type: ObjectType.thumbPack,
        data: encodeThumbPack([
          for (var i = 0; i < objs.length; i++) (objs[i], imgs[i]),
        ]),
        mime: 'application/octet-stream',
        mtimeMs: 0,
      );
      await a.run([
        up.addOp(),
        op('thumbs.add', {
          'pack_id': up.objectId,
          'entries': [
            for (var i = 0; i < objs.length; i++)
              {'object_id': objs[i], 'size_class': 1, 'idx': i},
          ],
        }),
      ]);
      return (up.objectId, imgs);
    }

    test('codecs round-trip', () {
      final id = net.id();
      final t = encodeThumbPack([
        (id, Uint8List.fromList([1, 2, 3])),
      ]);
      expect(decodeThumbPack(t).single.$2, [1, 2, 3]);
      final x = encodeTextPack([(id, 'текст')]);
      expect(decodeTextPack(x).single.$2, 'текст');
      expect(
        () => decodeTextPack(gzipBytes(cborEncode([1]))),
        throwsFormatException,
      );
    });

    test('a pack with >10% collected entries is rebuilt', () async {
      final nodes = <Uint8List>[], objs = <Uint8List>[];
      for (var i = 0; i < 3; i++) {
        final (n, o) = await a.uploadFile('p$i.jpg', patternBytes(200, 10 + i));
        nodes.add(n);
        objs.add(o.objectId);
      }
      await a.settle();
      final (pack, imgs) = await thumbsFor(objs);
      final packs = PackService(engine: a.engine, channel: net);
      expect(packs.plan(), isEmpty);
      await a.run([
        op('node.purge', {'node_id': nodes[1]}),
      ]);
      await b.pull();
      net.clock += 31 * day;
      await allSeen([a, b]);
      trust(a);
      await m(a).run(net.clock);
      await a.settle();
      expect(objectState(a.engine.sql, objs[1]), 3);
      final plan = packs.plan().single;
      expect(plan.packId, pack);
      expect(plan.keep.map((e) => e.objectId), [objs[0], objs[2]]);
      final made = await packs.repack(plan);
      await a.settle();
      final newPack = made.single;
      final content = decodeThumbPack(await packs.download(newPack));
      expect(content.map((e) => e.$1), [objs[0], objs[2]]);
      expect(content.map((e) => e.$2), [imgs[0], imgs[2]]);
      final rows = a.engine.sql.select(
        'SELECT object_id, idx FROM thumbs WHERE pack_id = ? ORDER BY idx',
        [newPack],
      );
      expect(rows.map((r) => r['idx']), [0, 1]);
      // The old pack goes to the normal GC (INVARIANTS rule 16).
      expect(objectState(a.engine.sql, pack), 2);
      expect(packs.plan(), isEmpty);
      await b.pull();
      expect(a.hash, b.hash);
    });

    test('a pack mixing hidden and visible previews is split', () async {
      final hidden = net.id();
      await a.run([folder(hidden, null, 'личное')]);
      final (_, o1) = await a.uploadFile('a.jpg', patternBytes(10, 1));
      final (_, o2) = await a.uploadFile(
        'b.jpg',
        patternBytes(10, 2),
        parent: hidden,
      );
      await a.settle();
      await thumbsFor([o1.objectId, o2.objectId]);
      final packs = PackService(engine: a.engine, channel: net);
      expect(packs.plan(), isEmpty);
      await a.run([
        op('node.set', {'node_id': hidden, 'hidden': true}),
      ]);
      final plan = packs.plan().single;
      expect(plan.keepHidden.single.objectId, o2.objectId);
      final made = await packs.repack(plan);
      await a.settle();
      expect(made, hasLength(2));
      for (final (i, id) in [(0, o1.objectId), (1, o2.objectId)]) {
        final r = a.engine.sql.one(
          'SELECT pack_id FROM thumbs WHERE object_id = ?',
          [id],
        )!;
        expect(r['pack_id'], made[i]);
      }
      await b.pull();
      expect(a.hash, b.hash);
    });
  });

  test('«Освободить место» needs a check and a newer opened snapshot '
      '(SYNC-7.3-c)', () async {
    final (_, obj) = await a.uploadFile('big.mov', patternBytes(9000, 5));
    final mt = m(a);
    expect(mt.canFreeSpace(obj.objectId), isFalse, reason: 'not confirmed');
    await a.settle();
    expect(await mt.verifyForFreeSpace(obj.objectId), isTrue);
    expect(mt.canFreeSpace(obj.objectId), isFalse, reason: 'no snapshot yet');
    await a.snapshots.publish();
    await a.settle();
    expect(mt.canFreeSpace(obj.objectId), isFalse, reason: 'not opened');
    expect(await a.snapshots.confirmLatest(), isNotNull);
    expect(mt.canFreeSpace(obj.objectId), isTrue);
    // A local damage mark blocks it (SYNC-10-a).
    a.engine.sql.exec(
      'INSERT INTO integrity_marks(object_id, missing_parts, noticed_at) '
      'VALUES (?, ?, 0)',
      [
        obj.objectId,
        cborEncode([1]),
      ],
    );
    expect(mt.canFreeSpace(obj.objectId), isFalse);
    // A part that fails to decrypt fails the check.
    net.documents[obj.parts.first.msgId]![200] ^= 1;
    expect(await mt.verifyForFreeSpace(obj.objectId), isFalse);
  });
}
