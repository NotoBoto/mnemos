// Engine edge cases from the stage 2b review: record limits (4.4), the order
// of checks (5.1), journal blocks, huge seq gaps (SYNC-5.5-g), checkpoint
// rebuild (SYNC-6.6-a) and rollback of a stopped record (SYNC-4.2-u).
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

  /// Posts a record sealed with JK v1, as any device of the storage could.
  void postRaw(Map<String, Object?> recordMap) {
    net.post(
      envelopeToText(
        EnvelopeFormat.journalPrefix,
        sealEnvelope(
          crypto: crypto,
          key: a.ring.journalKey(1),
          keyVersion: 1,
          plaintext: padJournalPayload(gzipBytes(cborEncode(recordMap))),
          ad: EnvelopeCodec.journalAd(1, net.storageId, 0),
        ),
      ),
    );
  }

  KnownOp thumbs(Uint8List pack, int n) => op('thumbs.add', {
    'pack_id': pack,
    'entries': [
      for (var i = 0; i < n; i++)
        {'object_id': net.id(), 'size_class': 1, 'idx': i},
    ],
  });

  group('record limits (4.4)', () {
    test('a batch is split so every reader can decode it', () async {
      final pack = net.id();
      a.enqueue([objectAdd(net, pack, type: 3)]);
      // 60 ops × 300 entries ≈ 126 000 CBOR items: over the decoder limit
      // in one record, so the sender must split it.
      a.enqueue([for (var i = 0; i < 60; i++) thumbs(pack, 300)]);
      await a.settle();
      await b.settle();
      expect(a.stopped, isNull);
      expect(b.stopped, isNull);
      expect(a.engine.pendingOps(), isEmpty);
      expect(net.blocks.length, greaterThan(1));
      expect(b.hash, a.hash);
      expect(b.engine.sql.one('SELECT count(*) AS n FROM thumbs')!['n'], 18000);
    });

    test('one operation too large for any record is refused', () {
      expect(
        () => a.enqueue([thumbs(net.id(), maxItemsPerRecord ~/ 7 + 10)]),
        throwsArgumentError,
      );
      expect(a.engine.pendingOps(), isEmpty);
    });

    test('item count matches the CBOR decoder', () {
      final c = thumbs(net.id(), 3).toCbor();
      // map + 3 keys + `t` + pack_id + list + 3 × (map + 3 keys + 3 values)
      expect(cborItemCount(c), 1 + 3 + 2 + 1 + 3 * 7);
    });
  });

  group('order of checks (5.1)', () {
    test('a retired device with a newer op is skipped, not a stop', () async {
      final old = net.id();
      postRaw({
        'v': 1,
        'dev': old,
        'seq': 1,
        'at': 0,
        'ops': [
          op('device.register', {
            'device_id': old,
            'name': 'старый',
            'platform': 'test',
            'rules_max': 1,
          }).toCbor(),
        ],
      });
      await b.run([
        op('device.retire', {'device_id': old}),
      ]);
      postRaw({
        'v': 1,
        'dev': old,
        'seq': 2,
        'at': 0,
        'ops': [
          {'t': 'album.share_with_friends'},
        ],
      });
      await b.pull();
      await a.pull();
      expect(b.stopped, isNull);
      expect(a.stopped, isNull);
      expect(a.hash, b.hash);
    });

    test(
      'a duplicate block record is skipped without loading the block',
      () async {
        await a.run([
          for (var i = 0; i < 300; i++) folder(net.id(), null, 'f$i'),
        ]);
        expect(net.blocks, hasLength(1));
        await b.pull();
        // The same record again (resend after a lost report)…
        final record = net.messages.lastWhere((m) => m.text != null);
        net.post(record.text);
        // …and its block is gone by now.
        net.blocks.clear();
        final hash = b.hash;
        await b.pull();
        expect(b.stopped, isNull);
        expect(b.hash, hash);
      },
    );
  });

  group('journal blocks (4.4)', () {
    test('SYNC-4.4-b a block failing its integrity check stops apply, '
        'it is not skipped', () async {
      final c = SimDevice(net, 'C');
      final failing = SimDevice(net, 'D');
      try {
        // D reads blocks through a loader whose part_hash check fails.
        final db2 = failing.db;
        final engine = SyncEngine(
          db: db2,
          crypto: crypto,
          keys: failing.ring,
          storageId: net.storageId,
          deviceId: failing.deviceId,
          blockLoader: (_) async =>
              throw const MalformedDataException('part_hash mismatch'),
        );
        await a.run([
          for (var i = 0; i < 300; i++) folder(net.id(), null, 'g$i'),
        ]);
        Stopped? stop;
        for (final m in net.messages) {
          final r = await engine.ingest(m);
          expect(r, isNot(isA<Skipped>()));
          if (r is Stopped) {
            stop = r;
            break;
          }
        }
        expect(stop?.reason, StopReason.blockUnavailable);
        expect(engine.integrityWarnings, greaterThan(0));
        expect(engine.readOnly, isFalse);
        engine.dispose();
        await c.pull();
        expect(liveNodes(c.engine.sql), hasLength(300));
      } finally {
        c.dispose();
        failing.dispose();
      }
    });

    test('a missing block does not move the position', () async {
      await a.run([
        for (var i = 0; i < 300; i++) folder(net.id(), null, 'h$i'),
      ]);
      final saved = Map.of(net.blocks);
      net.blocks.clear(); // SimNet.loadBlock throws ChannelNotFound
      await b.pull();
      expect(b.stopped?.reason, StopReason.blockUnavailable);
      final at = b.engine.appliedUpto;
      net.blocks.addAll(saved);
      await b.pull();
      expect(b.engine.appliedUpto, greaterThan(at));
      expect(b.hash, a.hash);
    });

    test('a block whose length differs from blk.s stops apply', () async {
      a.enqueue([for (var i = 0; i < 300; i++) folder(net.id(), null, 'k$i')]);
      final out = a.engine.nextOutgoing(caughtUp: true, nowMs: 0)!;
      final ref = JournalBlockRef(
        objectId: net.id(),
        fk: net.bytes(32),
        partMsgIds: [net.postDocument()],
        partHashes: [net.bytes(32)],
        size: out.blockPlaintext!.length + 1,
      );
      net.blocks[hexOf(ref.objectId)] = out.blockPlaintext!;
      a.engine.attachBlock(out.seq, ref);
      net.post(a.engine.nextOutgoing(caughtUp: true, nowMs: 0)!.text);
      await b.pull();
      expect(b.stopped?.reason, StopReason.readOnly);
    });
  });

  test('a huge seq jump does not stall ingest (SYNC-5.5-g)', () async {
    final dev = net.id();
    postRaw({
      'v': 1,
      'dev': dev,
      'seq': cborMaxInt,
      'at': 0,
      'ops': [folder(net.id(), null, 'прыжок').toCbor()],
    });
    final sw = Stopwatch()..start();
    await b.pull();
    expect(sw.elapsed.inSeconds, lessThan(20));
    expect(b.stopped, isNull);
    final warn = b.engine.gapWarnings(net.clock + gapWarningSeconds);
    expect(warn[hexOf(dev)], maxTrackedGaps);
    expect(b.engine.seenOps.gaps()[hexOf(dev)], hasLength(1000));
  });

  test(
    'the same mismatching checkpoint without a rebuild asks again (SYNC-6.6-a)',
    () async {
      await a.run([folder(net.id(), null, 'x')]);
      await a.run([
        op('checkpoint', {
          'upto_msg': a.engine.appliedUpto,
          'rules_version': 1,
          'state_hash': net.bytes(32),
        }),
      ]);
      await b.pull();
      expect(b.stopped?.reason, StopReason.hashMismatch);
      await b.pull(); // fed again, no rebuild in between
      expect(b.stopped?.reason, StopReason.hashMismatch);
      expect(b.engine.readOnly, isFalse);
    },
  );

  test(
    'a record stopped mid-apply is rolled back whole (SYNC-4.2-u)',
    () async {
      await b.pull();
      final hash = b.hash, upto = b.engine.appliedUpto;
      final x = net.id();
      a.enqueue([
        folder(x, null, 'до остановки'),
        op('rules.upgrade', {'rules_version': 9}),
      ]);
      final out = a.engine.nextOutgoing(caughtUp: true, nowMs: 0)!;
      net.post(out.text);
      await b.pull();
      expect(b.stopped?.reason, StopReason.readOnly);
      expect(b.hash, hash);
      expect(nodeRow(b.engine.sql, x), isNull);
      expect(b.engine.seenOps.contains(a.deviceId, out.seq), isFalse);
      expect(b.engine.appliedUpto, upto);
    },
  );

  test('setting.set accepts a null value (4.4)', () async {
    await a.run([
      op('setting.set', {'scope': 'profile', 'key': 'k', 'value': null}),
    ]);
    await b.pull();
    expect(b.stopped, isNull);
    expect(
      b.engine.sql.one(
        "SELECT value FROM synced_settings WHERE key = 'k'",
      )!['value'],
      cborEncode(null),
    );
  });
}
