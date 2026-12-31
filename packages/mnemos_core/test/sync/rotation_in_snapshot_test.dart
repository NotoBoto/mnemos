// The last `keys.rotate` came inside a loaded snapshot: this device knows its
// version, not its position and date, and an earlier rotation it did read is
// not taken for it (CRYPTO_SPEC.md 4.5, CRYPTO-4.5-g, limitation 2).
import 'dart:io';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_core/testing.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

/// Runs [during] once between sealing a caption and the document arriving.
class _HookNet extends SimNet {
  _HookNet({super.seed});
  Future<void> Function()? during;

  @override
  Future<int> sendDocument(String n, Uint8List b, {String? caption}) async {
    final f = during;
    during = null;
    await f?.call();
    return super.sendDocument(n, b, caption: caption);
  }
}

void main() {
  setUpAll(initCrypto);

  late _HookNet net;
  late SimDevice a, b;

  setUp(() async {
    net = _HookNet(seed: 31);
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

  /// B changes the main key to version [to]; A has not read it.
  Future<void> rotateOnB(int to) async {
    await b.settle();
    net.clock += 10;
    net.masters[to] = net.bytes(32);
    await b.run([
      op('keys.rotate', {'new_version': to, 'keys_hash': net.bytes(32)}),
    ]);
    b.enterPassword();
    await b.settle();
    expect(b.engine.keyVersion, to);
    net.clock += 10;
  }

  /// Both know the rotation to version 2 from the journal.
  Future<void> firstRotation() async {
    await rotateOnB(2);
    await a.pull();
    a.enterPassword();
    await a.settle();
    expect(a.engine.lastRotation(), b.engine.lastRotation());
  }

  /// A reads the state of B from a snapshot, not from the journal.
  OpenedSnapshot snapshotOfB() {
    final snap = openSnapshotFile(
      sqlite: sqlite3,
      crypto: a.engine.crypto,
      gz: b.engine.buildSnapshot(sqlite3, appVersion: 'test'),
    );
    addTearDown(snap.close);
    return snap;
  }

  void load(OpenedSnapshot snap) {
    a.engine.loadSnapshot(snap);
    a.lastId = snap.info.appliedUpto;
    a.enterPassword();
  }

  Reencryptor reenc(SimDevice d) => Reencryptor(engine: d.engine, channel: net);

  test('CRYPTO-4.5-g: an earlier rotation is not given for the last one: the '
      'status does not say that no old copies are left', () async {
    await firstRotation();
    await b.uploadFile('x', patternBytes(1000, 1));
    await b.settle();
    await rotateOnB(3);
    expect(reenc(b).status().remaining, 1);

    load(snapshotOfB());
    expect(a.engine.keyVersion, 3);
    expect(a.engine.lastRotation(), isNull);
    final s = reenc(a).status();
    expect(s.rotated, isTrue);
    expect(s.progressKnown, isFalse);
    expect(s.remaining, 0, reason: 'x is not known to be old here');
    expect(s.reencrypted, isFalse);
    expect(s.complete, isFalse);

    // The next one is read from the journal and is known again.
    await rotateOnB(4);
    await a.pull();
    a.enterPassword();
    await a.settle();
    expect(a.engine.lastRotation(), b.engine.lastRotation());
    expect(reenc(a).status().remaining, 1);
  });

  test('CRYPTO-4.5-g: an unfinished earlier rotation goes on after the last '
      'one came inside a snapshot; its end is not the end of the last one '
      '(adversary of PR #152, M1)', () async {
    await b.uploadFile('x', patternBytes(1000, 1));
    await b.settle();
    await firstRotation();
    expect(reenc(a).status().remaining, 1);
    await rotateOnB(3);
    load(snapshotOfB());
    expect(reenc(a).status().remaining, 1);
    expect(await reenc(a).run(), 1);
    await a.settle();
    final s = reenc(a).status();
    expect(s.progressKnown, isFalse);
    expect(s.remaining, 0);
    expect(s.reencrypted, isFalse);
    expect(s.complete, isFalse);
  });

  test('CRYPTO-4.5-g: while the state is rebuilt from the journal the status '
      'does not say that there was no rotation', () async {
    expect(reenc(a).status().rotated, isFalse);
    await firstRotation();
    a.engine.resetForRebuild();
    expect(a.engine.keyVersion, 1);
    expect(reenc(a).status().rotated, isTrue);
    expect(reenc(a).status().progressKnown, isFalse);
  });

  test(
    'CRYPTO-4.5-g: own objects sent under the old key are known after a '
    'second snapshot too, also one that lies before the first (part 2ж)',
    () async {
      final (_, early) = await a.uploadFile('early', patternBytes(1000, 1));
      await a.settle();
      await rotateOnB(2);
      // Past the rotation, before the position of the first snapshot.
      final (_, between) = await a.uploadFile('between', patternBytes(1000, 2));
      await b.run([
        op('node.create', {
          'node_id': net.id(),
          'parent_id': null,
          'kind': 1,
          'name': 'folder',
          'modified_at': 1,
        }),
      ]);
      final first = snapshotOfB();
      expect(first.info.appliedUpto, greaterThan(between.parts.single.msgId));
      final (_, late) = await a.uploadFile('late', patternBytes(1000, 3));
      final stale = await a.snapshots.publish();
      load(first);
      await a.settle();
      await b.settle();
      load(snapshotOfB());
      expect(a.engine.loadedSnapshotUpto, greaterThan(first.info.appliedUpto));
      expect(a.engine.rotationBound(), isNull);
      expect(a.engine.afterRotation, first.info.appliedUpto);
      expect(reenc(a).partsToReseal(), [late.parts.single.msgId]);
      expect(a.snapshots.ownSnapshotsToRebuild(), [
        [for (final p in stale.parts) p.msgId],
      ]);
      String hex(UploadedObject o) => hexOf(o.objectId);
      expect(a.engine.oldByUpload(hidden: true).map(hexOf).toSet(), {
        hex(between),
        hex(late),
      });
      expect(reenc(b).status().remaining, 1, reason: 'the early one');
      expect(await reenc(a).runHidden(), 2);
      await a.settle();
      await b.settle();
      expect(a.hash, b.hash);
      for (final (o, state) in [(early, 0), (between, 2), (late, 2)]) {
        expect(
          b.engine.sql.one('SELECT state FROM objects WHERE object_id = ?', [
            o.objectId,
          ])!['state'],
          state,
        );
      }
      expect(await reenc(a).runHidden(), 0);
    },
  );

  test('CRYPTO-4.5-g: an own late object another device registered before the '
      'first snapshot is known too', () async {
    await rotateOnB(2);
    final (_, late) = await a.uploadFile('late', patternBytes(1000, 1));
    final add = a.engine.pendingOps().firstWhere((o) => o.type == 'object.add');
    await b.run([add]);
    net.clock += 10;
    await b.run([
      op('node.create', {
        'node_id': net.id(),
        'parent_id': null,
        'kind': 2,
        'name': 'adopted',
        'object_id': late.objectId,
        'modified_at': 1,
      }),
    ]);
    load(snapshotOfB());
    expect(a.engine.oldByUpload(hidden: true), [late.objectId]);
    expect(reenc(b).status().remaining, 0);
    expect(await reenc(a).runHidden(), 1);
  });

  test(
    'SYNC-4.1-e, item 4: one caption the channel does not edit is left to '
    'the next window; those of collected objects are not asked for',
    () async {
      await firstRotation();
      await rotateOnB(3);
      final (_, x) = await a.uploadFile('x', patternBytes(1000, 1));
      final (_, y) = await a.uploadFile('y', patternBytes(1000, 2));
      load(snapshotOfB());
      await a.settle();
      net.injectFailure(const NetworkError('off'), op: 'editCaption');
      expect(await reenc(a).resealCaptions(), 1);
      expect(reenc(a).partsToReseal(), hasLength(1));
      a.engine.sql.exec(
        'UPDATE objects SET state = 3 WHERE object_id IN (?, ?)',
        [x.objectId, y.objectId],
      );
      expect(reenc(a).partsToReseal(), isEmpty);
    },
  );

  test(
    'SYNC-4.1-e, item 4: the rebuild of an own snapshot goes on after a '
    'failure; the snapshot of the last history.compact is never deleted',
    () async {
      await firstRotation();
      await rotateOnB(3);
      final stale = await a.snapshots.publish();
      load(snapshotOfB());
      final msgs = [for (final p in stale.parts) p.msgId];
      a.engine.sql
        ..setMeta('history_compact_msg', 5)
        ..setLocal('compact_snapshot', [5, stale.objectId]);
      expect(await a.snapshots.rebuildAfterRotation(), isFalse);
      expect(net.byId(msgs.first), isNotNull);
      a.engine.sql.setLocal('compact_snapshot', null);
      net.injectFailure(const NetworkError('off'), op: 'sendDocument');
      await expectLater(
        a.snapshots.rebuildAfterRotation(),
        throwsA(isA<ChannelException>()),
      );
      expect(a.snapshots.ownSnapshotsToRebuild(), [msgs]);
      expect(await a.snapshots.rebuildAfterRotation(), isTrue);
      expect(net.byId(msgs.first), isNull);
      expect(a.snapshots.ownSnapshotsToRebuild(), isEmpty);
    },
  );

  test('SYNC-4.3-g, item 2: an own object that went up under the old key past '
      'the rotation is still re-encrypted by this device', () async {
    await firstRotation();
    await rotateOnB(3);
    final (_, late) = await a.uploadFile('late', patternBytes(1000, 2));
    load(snapshotOfB());
    await a.settle();
    await b.settle();
    expect(reenc(b).status().remaining, 0, reason: 'known limitation 1');
    expect(await reenc(a).runHidden(), 1);
    await a.settle();
    await b.settle();
    expect(a.hash, b.hash);
    expect(
      b.engine.sql.one('SELECT state FROM objects WHERE object_id = ?', [
        late.objectId,
      ])!['state'],
      2,
    );
    expect(await reenc(a).runHidden(), 0);
  });

  test('SYNC-4.3-g, item 2: so is one of a device that read no rotation at '
      'all, and nothing that lies before the snapshot (adversary of PR #152, '
      'M3)', () async {
    final (_, early) = await a.uploadFile('early', patternBytes(1000, 1));
    await a.settle();
    await rotateOnB(2);
    final snap = snapshotOfB();
    final (_, late) = await a.uploadFile('late', patternBytes(1000, 2));
    load(snap);
    await a.settle();
    await b.settle();
    expect(a.engine.rotationBound(), isNull);
    expect(a.engine.oldByUpload(), [late.objectId]);
    expect(await reenc(a).runHidden(), 1);
    await a.settle();
    await b.settle();
    expect(a.hash, b.hash);
    for (final (o, state) in [(early, 0), (late, 2)]) {
      expect(
        b.engine.sql.one('SELECT state FROM objects WHERE object_id = ?', [
          o.objectId,
        ])!['state'],
        state,
      );
    }
    expect(await reenc(a).runHidden(), 0);
    expect(reenc(b).status().remaining, 1, reason: 'the early one');
  });

  test('CRYPTO-4.5-e: after the snapshot nothing older than its key version '
      'is accepted, though an earlier rotation is known', () async {
    await firstRotation();
    final first = a.engine.lastRotation()!.$1;
    await rotateOnB(3);
    final snap = snapshotOfB();
    load(snap);
    final upto = snap.info.appliedUpto;
    expect(a.engine.minKeyVersionAt(first), 1);
    expect(a.engine.minKeyVersionAt(first + 1), 2);
    expect(a.engine.minKeyVersionAt(upto), 2);
    expect(a.engine.minKeyVersionAt(upto + 1), 3);
  });

  test('SYNC-4.1-e, item 4: only the own parts and snapshots that lie after '
      'the loaded snapshot are sealed again', () async {
    await firstRotation();
    await a.uploadFile('early', patternBytes(1000, 1));
    await a.settle();
    await a.snapshots.publish();
    await rotateOnB(3);
    final snap = snapshotOfB();
    // A has not read the rotation: both go up under version 2.
    final (_, late) = await a.uploadFile('late', patternBytes(1000, 2));
    final stale = await a.snapshots.publish();
    load(snap);
    expect(reenc(a).partsToReseal(), [late.parts.single.msgId]);
    expect(await reenc(a).resealCaptions(), 1);
    expect(reenc(a).partsToReseal(), isEmpty);
    expect(a.snapshots.ownSnapshotsToRebuild(), [
      [for (final p in stale.parts) p.msgId],
    ]);
  });

  test('CRYPTO-4.5-g: an own object.reencrypt whose object went up under the '
      'old key is given up, the content stays in the old object', () async {
    final (_, old) = await b.uploadFile('x', patternBytes(1000, 1));
    await b.settle();
    await firstRotation();
    await rotateOnB(3);
    expect(await reenc(a).run(), 1); // has not read the second rotation
    final fresh = a.engine
        .pendingOps()
        .firstWhere((o) => o.type == 'object.reencrypt')
        .id('new_object_id');
    load(snapshotOfB());
    await a.settle();
    await b.settle();
    expect(a.stopped ?? b.stopped, isNull);
    expect(a.hash, b.hash);
    for (final d in [a, b]) {
      expect(
        d.engine.sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [
          fresh,
        ]),
        isFalse,
      );
      expect(
        d.engine.sql.one('SELECT state FROM objects WHERE object_id = ?', [
          old.objectId,
        ])!['state'],
        0,
      );
    }
    expect(await reenc(b).run(), 1);
  });

  test('CRYPTO-4.5-g: nor does a device that knows the change only from a '
      'snapshot it has rejected (review of PR #164, 2)', () async {
    await rotateOnB(2);
    load(snapshotOfB());
    expect(reenc(a).status().rotated, isTrue);
    a.engine.resetForRebuild();
    expect(a.engine.keyVersion, 1);
    expect(a.engine.rotationBound(), isNull);
    final s = reenc(a).status();
    expect(s.rotated, isTrue);
    expect(s.complete, isFalse);
  });

  test('CRYPTO-4.5-g, SYNC-7.5-a: after a reconnect what the device '
      'registered under its former id is still its own (review of PR #164, '
      '3)', () async {
    for (var i = 0; i < 3; i++) {
      await a.uploadFile('early$i', patternBytes(500, i));
    }
    await a.settle();
    await rotateOnB(2);
    final snap = snapshotOfB();
    final (_, late) = await a.uploadFile('late', patternBytes(500, 9));
    load(snap);
    await a.settle();
    expect(a.engine.oldByUpload(hidden: true), [late.objectId]);
    // Twice: every former id counts.
    for (final name in ['A2', 'A3']) {
      final old = a;
      final id = net.id();
      old.engine.prepareReconnect(
        op('device.register', {
          'device_id': id,
          'name': name,
          'platform': 'windows',
          'app_version': '1',
          'rules_max': maxRulesVersion,
        }),
      );
      a = SimDevice(net, name, id: id, keyVersion: 2, database: old.db)
        ..lastId = old.lastId;
      addTearDown(old.engine.dispose);
      await a.settle();
      expect(a.engine.oldByUpload(hidden: true), [late.objectId]);
    }
    expect(await reenc(a).runHidden(), 1);
  });

  for (final fromSnapshot in [false, true]) {
    test('SYNC-4.1-e, item 4: the key changes while an own snapshot goes up, '
        'known from ${fromSnapshot ? 'a snapshot' : 'the journal'}: it is '
        'rebuilt (adversary of PR #164, 1)', () async {
      net.during = () async {
        await rotateOnB(2);
        if (fromSnapshot) return load(snapshotOfB());
        await a.pull();
        a.enterPassword();
        await a.pull();
      };
      final up = await a.snapshots.publish();
      final msgs = [for (final p in up.parts) p.msgId];
      expect(a.engine.keyVersion, 2);
      expect(await a.snapshots.findSnapshots(), isEmpty, reason: 'rejected');
      expect(a.snapshots.ownSnapshotsToRebuild(), [msgs]);
      expect(await a.snapshots.rebuildAfterRotation(), isTrue);
      expect(net.byId(msgs.first), isNull);
      expect(await a.snapshots.findSnapshots(), hasLength(1));
      expect(a.snapshots.ownSnapshotsToRebuild(), isEmpty);
    });
  }

  test('SYNC-4.1-e, item 4: killed at any point, the rebuild of a snapshot is '
      'done by the next window', () async {
    late List<int> stale;
    await checkCrashPoints<void>(
      operations: ['snapshot.rebuild'],
      sources: [File('lib/src/sync/snapshots.dart').readAsStringSync()],
      setUp: () async {
        a.dispose();
        b.dispose();
        net = _HookNet(seed: 31);
        a = SimDevice(net, 'A');
        b = SimDevice(net, 'B');
        await a.run([register(a)]);
        await b.run([register(b)]);
        await a.pull();
        await rotateOnB(2);
        final up = await a.snapshots.publish();
        stale = [for (final p in up.parts) p.msgId];
        load(snapshotOfB());
        expect(a.snapshots.ownSnapshotsToRebuild(), [stale]);
      },
      run: (_) => a.snapshots.rebuildAfterRotation(),
      capture: () {}, // the database and the channel are left as they are
      check: (_, point) async {
        expect(
          await a.snapshots.rebuildAfterRotation(),
          point != null,
          reason: '$point',
        );
        expect(net.byId(stale.first), isNull);
        expect(a.snapshots.ownSnapshotsToRebuild(), isEmpty);
        expect(await a.snapshots.findSnapshots(), hasLength(1));
        await a.settle();
        await b.settle();
        expect(a.hash, b.hash);
      },
    );
  });

  test('SYNC-4.1-e, item 4: nothing is sealed again or rebuilt while writing '
      'is blocked or the new key is not the current one (adversary of PR '
      '#164, 3 and 4)', () async {
    await rotateOnB(2);
    final (_, x) = await a.uploadFile('x', patternBytes(500, 1));
    final up = await a.snapshots.publish();
    final before = net.byId(x.parts.single.msgId)!.caption;
    await a.pull();
    a.ring.addMaster(2, crypto.secureCopy(Uint8List.fromList(net.masters[2]!)));
    await a.pull();
    expect(a.engine.needsPassword, isFalse);
    expect(a.ring.currentVersion, 1);
    expect(await a.snapshots.rebuildAfterRotation(), isFalse);
    expect(await reenc(a).resealCaptions(), 0);

    a.enterPassword();
    a.engine.sql.setLocal('read_only', 'test');
    expect(reenc(a).partsToReseal(), isNotEmpty);
    expect(await reenc(a).resealCaptions(), 0);
    expect(await a.snapshots.rebuildAfterRotation(), isFalse);
    expect(net.byId(x.parts.single.msgId)!.caption, before);
    expect(net.byId(up.parts.first.msgId), isNotNull);

    a.engine.resume();
    expect(await reenc(a).resealCaptions(), 1);
    expect(await a.snapshots.rebuildAfterRotation(), isTrue);
  });

  group('SYNC-4.1-e, item 4, SYNC-10-f: `hd` and the path of a caption sealed '
      'again', () {
    late Uint8List dir;
    late UploadedObject x;

    Caption caption() {
      final m = net.byId(x.parts.single.msgId)!;
      final c = openPartCaption(
        crypto: crypto,
        keys: a.ring,
        entry: ChannelEntry(
          id: m.id,
          date: m.date,
          fileName: m.fileName,
          caption: m.caption,
        ),
      )!;
      expect(c.keyVersion, 2);
      return c.caption;
    }

    /// A file in `dir/x` sent under the old key past the rotation.
    Future<void> late() async {
      await rotateOnB(2);
      dir = net.id();
      await b.run([folder(dir, null, 'dir')]);
      (_, x) = await a.uploadFile(
        'x',
        patternBytes(500, 1),
        parent: dir,
        path: 'dir/x',
      );
      await a.pull();
      a.enterPassword();
      await a.settle();
    }

    test('the folder is hidden and the object could not be re-encrypted '
        '(adversary of PR #164, 2)', () async {
      await late();
      await a.run([
        op('node.set', {'node_id': dir, 'hidden': true}),
      ]);
      net.injectFailure(const NetworkError('off'), op: 'download');
      expect(await reenc(a).runHidden(), 0);
      net.clearFailures();
      expect(await reenc(a).resealCaptions(), 1);
      expect(caption().hidden, isTrue);
      // The rest is as it was.
      expect(caption().objectId, x.objectId);
      expect(caption().fk, isNotNull);
      expect(caption().partHash, x.parts.single.partHash);
    });

    test('a re-encrypted object gets no new caption: its content is hidden '
        'elsewhere; a deleted one still does (adversary, re-check)', () async {
      await late();
      await a.run([
        op('node.set', {'node_id': dir, 'hidden': true}),
      ]);
      expect(await reenc(a).runHidden(), 1);
      await a.settle();
      String? sent() => net.byId(x.parts.single.msgId)!.caption;
      final before = sent();
      expect(reenc(a).partsToReseal(), isEmpty);
      expect(await reenc(a).resealCaptions(), 0);
      expect(sent(), before);
      a.engine.sql.exec(
        "UPDATE nodes SET object_id = ?, purged = 1 WHERE name = 'x'",
        [x.objectId],
      );
      expect(await reenc(a).resealCaptions(), 1);
      expect(caption().hidden, isTrue);
    });

    test('the path is the present one; without a node both stay', () async {
      await late();
      await a.run([
        op('node.set', {'node_id': dir, 'hidden': true}),
      ]);
      expect(await reenc(a).resealCaptions(), 1);
      expect(caption().hidden, isTrue);
      await a.run([
        op('node.set', {'node_id': dir, 'hidden': false}),
      ]);
      void again() => a.engine.sql.exec('UPDATE own_parts SET key_version = 1');
      again();
      a.engine.sql.exec("UPDATE nodes SET object_id = NULL WHERE name = 'x'");
      expect(await reenc(a).resealCaptions(), 1);
      expect((caption().hidden, caption().path), (true, 'dir/x'));
      a.engine.sql.exec(
        "UPDATE nodes SET object_id = ?, name = 'y' "
        "WHERE name = 'x'",
        [x.objectId],
      );
      again();
      expect(await reenc(a).resealCaptions(), 1);
      expect((caption().hidden, caption().path), (false, 'dir/y'));
    });
  });
}
