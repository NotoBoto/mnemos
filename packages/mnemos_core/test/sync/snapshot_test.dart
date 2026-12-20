// Snapshots (INDEX_SYNC_SPEC.md 6, stage 2c): the file and its checks
// (SYNC-6.1-a, SYNC-6.1-b), migrations (SYNC-9-a), when and who
// (SYNC-6.2-a), retention (SYNC-6.2-b), joining from a snapshot and falling
// back (SYNC-6.4-a, SYNC-6.5-a), and the own snapshot after a rotation
// (SYNC-4.1-e point 4, CRYPTO-4.5-f).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';
import 'package:typed_data/typed_buffers.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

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
    net = SimNet(seed: 5);
    a = SimDevice(net, 'A');
    b = SimDevice(net, 'B');
    await a.run([register(a)]);
    await b.run([register(b)]);
    final f = net.id();
    await a.run([folder(f, null, 'Фото')]);
    await a.uploadFile('x.jpg', patternBytes(5000, 1), parent: f);
    await a.settle();
    await b.uploadFile('y.pdf', patternBytes(70000, 2));
    await b.settle();
    await a.pull();
  });

  tearDown(() {
    // SYNC-1-b: snapshots are always new messages, never edited in place.
    expect(net.calls['replaceDocument'] ?? 0, 0);
    expect(net.calls['editCaption'] ?? 0, 0);
    for (final d in [a, b, ...extra]) {
      d.dispose();
    }
    extra.clear();
  });

  group('file (SYNC-6.1-a, SYNC-6.1-b)', () {
    test('round trip keeps every synced row and the hash', () {
      final gz = a.engine.buildSnapshot(sqlite3, appVersion: 'test');
      final snap = openSnapshotFile(sqlite: sqlite3, crypto: crypto, gz: gz);
      try {
        expect(snap.info.stateHash, a.hash);
        expect(snap.info.appliedUpto, a.engine.appliedUpto);
        expect(snap.info.createdBy, a.deviceId);
        expect(snap.info.createdAt, a.engine.lastAppliedDate);
        expect(snap.info.schemaVersion, schemaVersion);
        expect(snap.info.appVersion, 'test');
        // Local tables are not in the file.
        expect(
          snap.db.select(
            "SELECT name FROM sqlite_master WHERE name = 'pending_ops'",
          ),
          isEmpty,
        );
        final c = device('C');
        c.engine.loadSnapshot(snap);
        expect(c.hash, a.hash);
      } finally {
        snap.close();
      }
    });

    test('tables that do not match the recorded hash are rejected', () {
      final gz = a.engine.buildSnapshot(sqlite3, appVersion: 'test');
      final file = gunzipBounded(gz, 1 << 30);
      final vfs = InMemoryFileSystem(name: 'tamper-${hexOf(net.id())}');
      sqlite3.registerVirtualFileSystem(vfs);
      vfs.fileData['/t.db'] = Uint8Buffer()..addAll(file);
      final t = sqlite3.open('/t.db', vfs: vfs.name);
      t.execute('PRAGMA journal_mode = MEMORY');
      t.execute("UPDATE nodes SET name = 'подмена' WHERE kind = 1");
      t.close();
      final tampered = gzipBytes(Uint8List.fromList(vfs.fileData['/t.db']!));
      sqlite3.unregisterVirtualFileSystem(vfs);
      expect(
        () => openSnapshotFile(sqlite: sqlite3, crypto: crypto, gz: tampered),
        throwsA(isA<SnapshotRejected>()),
      );
      expect(
        () => openSnapshotFile(
          sqlite: sqlite3,
          crypto: crypto,
          gz: Uint8List.fromList([1, 2, 3]),
        ),
        throwsA(isA<SnapshotRejected>()),
      );
    });

    test('SYNC-6.1-a UTF-8 only; gzip of exactly one member, nothing after '
        '(review F, before the freeze)', () {
      final gz = a.engine.buildSnapshot(sqlite3, appVersion: 'test');
      openSnapshotFile(sqlite: sqlite3, crypto: crypto, gz: gz).close();
      final file = gunzipBounded(gz, 1 << 30);
      for (final bad in [
        Uint8List.fromList([...gz, ...gzipBytes(Uint8List(0))]),
        Uint8List.fromList([...gzipBytes(Uint8List(0)), ...gz]),
        Uint8List.fromList([
          ...gzipBytes(file.sublist(0, 4096)),
          ...gzipBytes(file.sublist(4096)),
        ]),
        Uint8List.fromList([...gz, 0]),
      ]) {
        expect(
          () => gunzipBounded(bad, 1 << 30),
          throwsA(isA<RecordFormatException>()),
        );
        expect(
          () => openSnapshotFile(sqlite: sqlite3, crypto: crypto, gz: bad),
          throwsA(isA<SnapshotRejected>()),
        );
      }
      // Members of other encoders are accepted: FEXTRA, FNAME and FCOMMENT
      // in the header, and gzip of nothing.
      final plain = gzipBytes(Uint8List.fromList(utf8.encode('μνήμη')));
      final flagged = Uint8List.fromList([
        0x1f, 0x8b, 8, 0x1c, ...plain.sublist(4, 10), //
        2, 0, 0xaa, 0xbb, // FEXTRA
        ...utf8.encode('f.db'), 0, // FNAME
        ...utf8.encode('note'), 0, // FCOMMENT
        ...plain.sublist(10),
      ]);
      expect(utf8.decode(gunzipBounded(flagged, 100)), 'μνήμη');
      expect(gunzipBounded(gzipBytes(Uint8List(0)), 100), isEmpty);
      // A UTF-16 database is refused before anything is read from it.
      final dir = Directory.systemTemp.createTempSync('mnemos-utf16-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/u.db';
      final t = sqlite3.open(path);
      t.execute("PRAGMA encoding = 'UTF-16le'");
      t.execute('CREATE TABLE meta (key TEXT PRIMARY KEY, value BLOB)');
      t.close();
      final utf16 = gzipBytes(File(path).readAsBytesSync());
      expect(
        () => openSnapshotFile(sqlite: sqlite3, crypto: crypto, gz: utf16),
        throwsA(
          isA<SnapshotRejected>().having(
            (e) => e.toString(),
            'reason',
            contains('encoding'),
          ),
        ),
      );
    });

    test('a newer schema is not opened; older ones migrate (SYNC-9-a)', () {
      final gz = a.engine.buildSnapshot(sqlite3, appVersion: 'test');
      // This code is "version 0": the snapshot is newer.
      expect(
        () => openSnapshotFile(
          sqlite: sqlite3,
          crypto: crypto,
          gz: gz,
          targetSchema: 0,
        ),
        throwsA(isA<SnapshotRejected>()),
      );
      // Code of version 2 without a 1 → 2 step refuses it…
      expect(
        () => openSnapshotFile(
          sqlite: sqlite3,
          crypto: crypto,
          gz: gz,
          targetSchema: 2,
        ),
        throwsA(isA<SnapshotRejected>()),
      );
      // …and with the step reads it: snapshot of version N read by N+1.
      var ran = false;
      final snap = openSnapshotFile(
        sqlite: sqlite3,
        crypto: crypto,
        gz: gz,
        targetSchema: 2,
        migrations: {
          1: (db) {
            ran = true;
            db.execute('CREATE TABLE future_table (x INTEGER)');
          },
        },
      );
      try {
        expect(ran, isTrue);
        expect(snap.info.schemaVersion, 2);
        expect(snap.info.stateHash, a.hash);
      } finally {
        snap.close();
      }
    });
  });

  group('publish and join (SYNC-6.2-b, SYNC-6.4-a, SYNC-6.5-a)', () {
    test(
      'a new device joins from the pinned snapshot and the journal after it',
      () async {
        final up = await a.snapshots.publish();
        await a.settle(); // the checkpoint goes out
        await b.run([folder(net.id(), null, 'после снапшота')]);
        await a.pull();
        expect(net.pinned, contains(up.parts.first.msgId));
        final c = device('C');
        final used = await c.join(scanAll: false);
        expect(used, isNotNull);
        expect(used!.objectId, up.objectId);
        expect(c.engine.loadedSnapshotUpto, isNotNull);
        expect(c.hash, a.hash);
        // The checkpoint right after the snapshot was verified (6.4 step 2).
        expect(
          c.engine.sql.local('last_checkpoint_ok'),
          c.engine.loadedSnapshotUpto,
        );
        // Own pending operations of a device survive a snapshot load.
        final d = device('D');
        final mine = net.id();
        d.enqueue([register(d), folder(mine, null, 'моё')]);
        await d.join();
        await d.settle();
        await a.pull();
        expect(nodeRow(a.engine.sql, mine), isNotNull);
        expect(d.hash, a.hash);
      },
    );

    test('SYNC-6.2-b, SYNC-6.6-b: two devices publish at the same time from '
        'the same pin, with a record of the other between them: no fresh '
        'snapshot is lost, the newer state is joined, the older checkpoint '
        'is only unverifiable (Tele2Drive check 1.1)', () async {
      // Four older snapshots, so retention has something to cut.
      for (var i = 0; i < 4; i++) {
        await a.run([folder(net.id(), null, 'old$i')]);
        await a.snapshots.publish();
        await a.settle();
        await a.snapshots.enforceRetention();
      }
      await b.pull();
      final p = net.pinned.single;
      // B adds a record A has not read yet; then both publish at once.
      await b.run([folder(net.id(), null, 'между')]);
      final uptoA = a.engine.appliedUpto;
      final uptoB = b.engine.appliedUpto;
      expect(uptoB, greaterThan(uptoA));
      final ups = await Future.wait([
        a.snapshots.publish(),
        b.snapshots.publish(),
      ]);
      final sa = ups[0], sb = ups[1];
      await a.settle();
      await b.settle();
      await a.pull();
      expect(net.pinned, isNot(contains(p)));
      expect(net.pinned, isNotEmpty);
      expect(
        net.pinned.every(
          (m) => m == sa.parts.first.msgId || m == sb.parts.first.msgId,
        ),
        isTrue,
      );
      // Retention on both keeps both fresh ones (six known, five stay).
      expect(await a.snapshots.enforceRetention(), greaterThan(0));
      await b.snapshots.enforceRetention();
      final left = {
        for (final c in await a.snapshots.findSnapshots(scanAll: true))
          hexOf(c.objectId),
      };
      expect(left, containsAll([hexOf(sa.objectId), hexOf(sb.objectId)]));
      expect(left, hasLength(5));

      // A new device joins the newer state; the checkpoint of the older
      // snapshot lies before its position: unverifiable, no mismatch.
      final c = device('C');
      final used = await c.join();
      expect(hexOf(used!.objectId), hexOf(sb.objectId));
      expect(c.engine.loadedSnapshotUpto, uptoB);
      expect(c.stopped, isNull);
      expect(c.engine.readOnly, isFalse);
      expect(c.hash, a.hash);
      expect(b.hash, a.hash);
      // Only the pins: the same state, whichever stayed pinned.
      final cp = device('Cp');
      expect(await cp.join(scanAll: false), isNotNull);
      expect(cp.hash, a.hash);

      // The newer one is gone: the older one and the journal after it.
      await net.deleteMessages(sb.parts.map((x) => x.msgId).toList());
      final d = device('D');
      final used2 = await d.join();
      expect(hexOf(used2!.objectId), hexOf(sa.objectId));
      expect(d.stopped, isNull);
      expect(d.hash, a.hash);
    });

    test('only the last five snapshots stay (SYNC-6.2-b)', () async {
      final made = <Uint8List>[];
      for (var i = 0; i < 7; i++) {
        await a.run([folder(net.id(), null, 'f$i')]);
        made.add((await a.snapshots.publish()).objectId);
        await a.settle();
        // The device sees its snapshot in the channel, then trims.
        await a.snapshots.enforceRetention();
      }
      final left = await a.snapshots.findSnapshots(scanAll: true);
      expect(left, hasLength(5));
      expect(
        left.map((c) => hexOf(c.objectId)).toSet(),
        made.skip(2).map(hexOf).toSet(),
      );
      expect(net.pinned.length, 1, reason: 'only the newest is pinned');
    });

    test(
      'all snapshots deleted: the journal from the start (SYNC-6.5-a)',
      () async {
        await a.snapshots.publish();
        await a.settle();
        for (final c in await a.snapshots.findSnapshots(scanAll: true)) {
          await net.deleteMessages(c.msgIds);
        }
        final c = device('C');
        expect(await c.join(), isNull);
        expect(c.hash, a.hash);
        expect(c.engine.loadedSnapshotUpto, isNull);
      },
    );

    test(
      'a snapshot that disagrees with its checkpoint is rejected (SYNC-6.4-a)',
      () async {
        final good = await a.snapshots.publish();
        await a.settle();
        await b.run([folder(net.id(), null, 'ещё')]);
        await a.pull();
        // A forged snapshot of the same position: consistent inside (its own
        // hash matches its tables), but not the state the journal gives.
        final upto = a.engine.appliedUpto;
        a.db.execute('SAVEPOINT forge');
        a.db.execute("UPDATE nodes SET name = 'подделка' WHERE kind = 1");
        final gz = a.engine.buildSnapshot(sqlite3, appVersion: 'forged');
        a.db.execute('ROLLBACK TO forge');
        a.db.execute('RELEASE forge');
        final bad = await uploadObject(
          crypto: crypto,
          keys: a.ring,
          channel: net,
          type: ObjectType.indexSnapshot,
          data: gz,
          mime: 'application/octet-stream',
          mtimeMs: 0,
        );
        await a.run([
          op('checkpoint', {
            'upto_msg': upto,
            'rules_version': 1,
            'state_hash': a.hash,
          }),
        ]);
        // The checkpoint lies after the forged snapshot: still verifiable
        // because no record was applied in between.
        final c = device('C');
        final used = await c.join();
        expect(hexOf(used!.objectId), isNot(hexOf(bad.objectId)));
        expect(hexOf(used.objectId), hexOf(good.objectId));
        expect(c.hash, a.hash);
        expect(c.engine.readOnly, isFalse);
      },
    );
  });

  group('when and who (SYNC-6.2-a)', () {
    test('due after 1000 operations or 24 hours with changes', () async {
      expect(a.snapshots.isDue, isTrue, reason: 'changes and no snapshot yet');
      await a.snapshots.publish();
      await a.settle();
      expect(a.snapshots.isDue, isFalse, reason: 'only the checkpoint since');
      await b.run([folder(net.id(), null, 'z')]);
      await a.pull();
      expect(a.snapshots.isDue, isFalse);
      net.clock += 24 * 3600 + 1;
      await b.run([folder(net.id(), null, 'z2')]);
      await a.pull();
      expect(a.snapshots.isDue, isTrue);
    });

    test(
      'the smallest active device id creates; others wait 6 hours',
      () async {
        final ids = [a, b]
          ..sort((x, y) => hexOf(x.deviceId).compareTo(hexOf(y.deviceId)));
        final first = ids.first, second = ids.last;
        await first.pull();
        await second.pull();
        expect(
          first.snapshots.shouldCreate(unmeteredOrPc: true, dueForSeconds: 0),
          isTrue,
        );
        expect(
          first.snapshots.shouldCreate(unmeteredOrPc: false, dueForSeconds: 0),
          isFalse,
        );
        expect(
          second.snapshots.shouldCreate(
            unmeteredOrPc: true,
            dueForSeconds: 3600,
          ),
          isFalse,
        );
        expect(
          second.snapshots.shouldCreate(
            unmeteredOrPc: true,
            dueForSeconds: 6 * 3600 + 1,
          ),
          isTrue,
        );
        // A read-only device never creates one.
        second.engine.sql.setLocal('read_only', 'test');
        expect(
          second.snapshots.shouldCreate(
            unmeteredOrPc: true,
            dueForSeconds: 1 << 30,
          ),
          isFalse,
        );
      },
    );
  });

  test('own snapshot sealed with the old key after a rotation is rebuilt '
      '(SYNC-4.1-e, CRYPTO-4.5-f)', () async {
    // A builds a snapshot, but before it is uploaded B's rotation wins.
    net.masters[2] = net.bytes(32);
    b.enqueue([
      op('keys.rotate', {'new_version': 2, 'keys_hash': net.bytes(32)}),
    ]);
    expect(b.push(), isTrue);
    // A has not read the rotation yet: its snapshot uses key version 1.
    final stale = await a.snapshots.publish();
    await a.pull();
    expect(a.stopped?.reason, StopReason.needsPassword);
    a.enterPassword();
    b.enterPassword();
    await a.settle();
    await b.settle();
    // Readers that know the rotation reject the old-key snapshot at that
    // position (CRYPTO-4.5-e).
    final found = await b.snapshots.findSnapshots(scanAll: true);
    expect(
      found.map((x) => hexOf(x.objectId)),
      isNot(contains(hexOf(stale.objectId))),
    );
    expect(a.snapshots.ownSnapshotsToRebuild(), hasLength(1));
    expect(await a.snapshots.rebuildAfterRotation(), isTrue);
    await a.settle();
    expect(a.snapshots.ownSnapshotsToRebuild(), isEmpty);
    expect(net.byId(stale.parts.first.msgId), isNull, reason: 'deleted');
    final d = device('D');
    d.enterPassword();
    final used = await d.join();
    expect(used, isNotNull);
    expect(used!.wrapVersion, 2);
    await a.pull();
    expect(d.hash, a.hash);
  });
}
