// The last `keys.rotate` came inside a loaded snapshot: this device knows its
// version, not its position and date, and an earlier rotation it did read is
// not taken for it (CRYPTO_SPEC.md 4.5, CRYPTO-4.5-g, limitation 2).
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
    net = SimNet(seed: 31);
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
    expect(s.rotated, isFalse);

    // The next one is read from the journal and is known again.
    await rotateOnB(4);
    await a.pull();
    a.enterPassword();
    await a.settle();
    expect(a.engine.lastRotation(), b.engine.lastRotation());
    expect(reenc(a).status().remaining, 1);
  });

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
}
