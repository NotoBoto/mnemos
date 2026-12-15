// SYNC-5.5-o (stage 2 review, blocker A1): a profile database restored from
// an old copy keeps its device id; its own seq numbers must never repeat,
// and its new operations must not be lost as "duplicates".
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

void main() {
  setUpAll(initCrypto);

  test('SYNC-5.5-o: restored old database does not reuse own seq', () async {
    final net = SimNet(seed: 51);
    final a = SimDevice(net, 'A');
    final b = SimDevice(net, 'B');
    await a.run([register(a)]); // seq 1
    // The backup of the profile database is taken here (last_seq = 1).
    final backup = sqlite3.copyIntoMemory(a.db);
    final backupLast = a.lastId;
    await a.run([folder(net.id(), null, 'two')]); // seq 2
    await a.run([folder(net.id(), null, 'three')]); // seq 3
    a.dispose();

    // The device is restored from the copy, same device id.
    final r = SimDevice(net, 'A', id: a.deviceId, database: backup);
    r.lastId = backupLast;
    await r.run([folder(net.id(), null, 'after restore')]);
    await b.settle();

    final names = liveNodes(b.engine.sql).keys.toSet();
    expect(names, containsAll(['two', 'three', 'after restore']));
    expect(r.engine.pendingOps(), isEmpty);
    expect(r.hash, b.hash);
    r.dispose();
    b.dispose();
  });

  test('SYNC-5.5-o: own pending ops renumbered when the channel holds another '
      'record with their seq', () async {
    final net = SimNet(seed: 52);
    final a = SimDevice(net, 'A');
    final b = SimDevice(net, 'B');
    await a.run([register(a)]); // seq 1
    // Copy with an assigned but unsent record (seq 2 = 'mine').
    a.enqueue([folder(net.id(), null, 'mine')]);
    final copyDb = sqlite3.copyIntoMemory(a.db);
    final copyLast = a.lastId;
    // The real device sends seq 2 = 'mine', then seq 3 = 'other'. Then the
    // copy gets a different seq-2 numbering: its pending ops differ.
    await a.settle();
    await a.run([folder(net.id(), null, 'other')]);
    a.dispose();

    final r = SimDevice(net, 'A', id: a.deviceId, database: copyDb);
    r.lastId = copyLast;
    // Simulate a copy whose seq 2 holds other operations than the channel.
    r.engine.sql.exec('DELETE FROM pending_ops');
    r.enqueue([folder(net.id(), null, 'restored work')]);
    expect(r.push(), isFalse); // not caught up: nothing assigned yet
    await r.settle();
    await b.settle();
    final names = liveNodes(b.engine.sql).keys.toSet();
    expect(names, containsAll(['mine', 'other', 'restored work']));
    expect(r.hash, b.hash);
    r.dispose();
    b.dispose();
  });

  test(
    'SYNC-5.5-o: pending record with a reused seq and other ops is resent',
    () async {
      final net = SimNet(seed: 53);
      final a = SimDevice(net, 'A');
      final b = SimDevice(net, 'B');
      await a.run([register(a)]); // seq 1
      final copyDb = sqlite3.copyIntoMemory(a.db);
      final copyLast = a.lastId;
      await a.run([folder(net.id(), null, 'real two')]); // seq 2 in channel
      a.dispose();

      final r = SimDevice(net, 'A', id: a.deviceId, database: copyDb);
      r.lastId = copyLast;
      // The copy numbers its own work as seq 2 without reading the channel
      // (an old copy taken while a record was being assigned).
      r.enqueue([folder(net.id(), null, 'copy two')]);
      r.engine.nextOutgoing(caughtUp: true, nowMs: 0); // assigns seq 2
      r.engine.onSendFailed(2);
      await r.settle();
      await b.settle();
      final names = liveNodes(b.engine.sql).keys.toSet();
      expect(names, containsAll(['real two', 'copy two']));
      expect(r.engine.pendingOps(), isEmpty);
      expect(r.hash, b.hash);
      r.dispose();
      b.dispose();
    },
  );

  test('SYNC-5.5-o: a snapshot holding our seq from another copy does not '
      'confirm our unsent record (review M1)', () async {
    final net = SimNet(seed: 54);
    final a = SimDevice(net, 'A');
    final b = SimDevice(net, 'B');
    await a.run([register(a)]); // seq 1
    await b.run([register(b)]);
    final copyDb = sqlite3.copyIntoMemory(a.db);
    final copyLast = a.lastId;
    // The copy assigns seq 2 to its own work; the send fails.
    final r = SimDevice(net, 'A', id: a.deviceId, database: copyDb);
    r.lastId = copyLast;
    r.enqueue([folder(net.id(), null, 'copy two')]);
    expect(r.engine.nextOutgoing(caughtUp: true, nowMs: 0)!.seq, 2);
    r.engine.onSendFailed(2);
    // The other copy sends its own seq 2; B puts it into a snapshot.
    await a.run([folder(net.id(), null, 'real two')]);
    a.dispose();
    await b.settle();
    await b.snapshots.publish();
    await b.settle();
    // The copy starts from that snapshot (a rebuild, a new start).
    r.engine.resetForRebuild();
    expect(await r.join(), isNotNull);
    await r.settle();
    await b.settle();
    final names = liveNodes(b.engine.sql).keys.toSet();
    expect(names, containsAll(['real two', 'copy two']));
    expect(r.engine.pendingOps(), isEmpty);
    expect(r.hash, b.hash);
    r.dispose();
    b.dispose();
  });
}
