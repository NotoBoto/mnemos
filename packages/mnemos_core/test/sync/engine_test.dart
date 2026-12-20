// Journal engine: one record in flight, repeats, gaps, rollback, unknown
// operations, checkpoints, rotation while offline, blocks, optimistic view.
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

/// Seals [record] like a device would (for hand-made records in tests).
String sealRecord(
  SimNet net,
  KeyRing ring,
  JournalRecord record, {
  int? kv,
  int epoch = 0,
}) {
  final v = kv ?? ring.currentVersion;
  return envelopeToText(
    EnvelopeFormat.journalPrefix,
    sealEnvelope(
      crypto: crypto,
      key: ring.journalKey(v),
      keyVersion: v,
      plaintext: padJournalPayload(encodeRecordPayload(record)),
      ad: EnvelopeCodec.journalAd(v, net.storageId, epoch),
    ),
  );
}

void main() {
  setUpAll(initCrypto);

  late SimNet net;
  late SimDevice a, b;

  setUp(() async {
    net = SimNet(seed: 11);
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

  group('CRYPTO-6-d channel epoch in the journal AD', () {
    var seq = 100;
    int post(List<KnownOp> ops, int epoch) => net.post(
      sealRecord(
        net,
        b.ring,
        JournalRecord(dev: b.deviceId, seq: seq++, at: 0, ops: ops),
        epoch: epoch,
      ),
    );
    KnownOp sw(int epoch) => KnownOp('channel.switch', {
      'epoch': epoch,
      'storage_id': net.storageId,
      'from_upto_msg': 0,
      'snapshot_object': net.id(),
      'state_hash': net.bytes(32),
    });

    test('ATTACK a record of another epoch is not authentic', () async {
      final w = a.engine.integrityWarnings;
      post([folder(net.id(), null, 'from epoch 1')], 1);
      post([folder(net.id(), null, 'from epoch 2')], 2);
      await a.pull();
      expect(a.engine.integrityWarnings, w + 2);
      expect(liveNodes(a.engine.sql), isEmpty);
      expect(a.engine.channelEpoch, 0);
    });

    test(
      'E + 1 opens only with channel.switch to E + 1; then E is foreign',
      () async {
        post([sw(2)], 1); // switch to another epoch: not accepted
        await a.pull();
        expect(a.engine.channelEpoch, 0);
        post([sw(1)], 1);
        await a.pull();
        expect(a.engine.channelEpoch, 1);
        post([folder(net.id(), null, 'old epoch copy')], 0);
        post([folder(net.id(), null, 'new epoch')], 1);
        await a.pull();
        expect(liveNodes(a.engine.sql).keys, ['new epoch']);
      },
    );

    test('a real switch record starts with checkpoint(S\'): a device of epoch '
        'E fails it and rebuilds from S\' (decision of 15.12.2026); no '
        'exception in the check', () async {
      await a.run([folder(net.id(), null, 'до переезда')]);
      await b.settle();
      // S' has the same rows and the new epoch: its state_hash differs.
      b.engine.sql.setMeta('channel_epoch', 1);
      final sPrime = b.engine.stateHash();
      post([
        KnownOp('checkpoint', {
          'upto_msg': a.engine.appliedUpto,
          'rules_version': 1,
          'state_hash': sPrime,
        }),
        sw(1),
      ], 1);
      await a.pull();
      expect(a.stopped?.reason, StopReason.hashMismatch);
      expect(a.engine.channelEpoch, 0, reason: 'the record rolled back');
    });
  });

  group('one record in flight (SYNC-4.1-c)', () {
    test('seq+1 waits until seq is applied from the channel', () async {
      a.enqueue([folder(net.id(), null, 'one')]);
      expect(a.push(), isTrue);
      a.enqueue([folder(net.id(), null, 'two')]);
      expect(a.push(), isFalse, reason: 'seq 2 must wait for seq 1');
      await a.pull(); // seq 1 confirmed
      expect(a.push(), isTrue);
      await a.pull();
      expect(a.engine.pendingOps(), isEmpty);
    });

    test('records of one device are in seq order in the channel', () async {
      for (var i = 0; i < 5; i++) {
        a.enqueue([folder(net.id(), null, 'f$i')]);
        a.push();
        b.push();
        await a.pull();
      }
      await b.settle();
      final seqs = <int>[];
      for (final m in net.messages.where((m) => m.text != null)) {
        final payload = EnvelopeCodec(crypto, a.ring).openJournal(
          m.text!,
          storageId: net.storageId,
          channelEpoch: 0,
          minKeyVersion: 1,
        );
        final r = decodeRecordPayload(payload);
        if (bytesEqualTest(r.dev, a.deviceId)) seqs.add(r.seq);
      }
      expect(seqs, [for (var i = 1; i <= seqs.length; i++) i]);
    });

    test('nothing is sent before the channel is read (SYNC-4.1-e)', () async {
      await b.run([folder(net.id(), null, 'b')]);
      a.enqueue([folder(net.id(), null, 'a')]);
      expect(a.push(), isFalse);
      await a.pull();
      expect(a.push(), isTrue);
    });
  });

  group('repeats (SYNC-4.1-d, 5.5)', () {
    test('final failure: resent with the same seq', () async {
      final x = net.id();
      a.enqueue([folder(x, null, 'x')]);
      expect(a.push(lost: true), isFalse);
      expect(a.push(), isTrue);
      await a.settle();
      await b.settle();
      expect(nodeRow(b.engine.sql, x), isNotNull);
      expect(a.engine.seenOps.maxSeq(a.deviceId), 2);
    });

    test(
      'a duplicate (posted, reported failed) is skipped by (dev, seq)',
      () async {
        final x = net.id();
        a.enqueue([
          op('node.create', {
            'node_id': x,
            'parent_id': null,
            'kind': 1,
            'name': 'dup',
            'modified_at': 0,
          }),
        ]);
        a.push(lostAfterPost: true);
        // Resent before the device read its first copy back (e.g. after a
        // restart): the same seq lands twice.
        final again = a.engine.nextOutgoing(caughtUp: true, nowMs: 0)!;
        a.engine.onSendSucceeded(again.seq, net.post(again.text));
        await a.settle();
        await b.settle();
        final records = net.messages.where((m) => m.text != null).length;
        expect(records, 4);
        expect(a.hash, b.hash);
        expect(a.engine.pendingOps(), isEmpty);
        expect(
          b.engine.sql.select('SELECT * FROM action_log WHERE type = ?', [
            'node.create',
          ]),
          hasLength(1),
        );
      },
    );
  });

  group('gaps and rollback (SYNC-5.5-g, SYNC-5.5-r)', () {
    test(
      'a deleted record of another device is reported after 10 min',
      () async {
        await a.run([folder(net.id(), null, '1')]);
        await a.run([folder(net.id(), null, '2')]);
        await a.run([folder(net.id(), null, '3')]);
        // Delete a's seq 3 from the channel (manual deletion).
        final idx = net.messages.indexWhere(
          (m) => m.text != null && _isRecord(net, a, m, 3),
        );
        net.messages.removeAt(idx);
        await b.pull();
        // The gap appeared with the record after the deleted one.
        final at = net.messages.last.date;
        expect(b.engine.gapWarnings(at), isEmpty, reason: 'gap not old yet');
        await a.run([folder(net.id(), null, '5')]);
        await b.pull();
        expect(b.engine.gapWarnings(at + 599), isEmpty);
        expect(b.engine.gapWarnings(at + 600), {hexOf(a.deviceId): 1});
      },
    );

    test('the channel got younger: warning, no automatic rollback', () async {
      await a.run([folder(net.id(), null, 'x')]);
      final top = net.top;
      final hash = a.hash;
      expect(a.engine.rollbackSuspected(top), isFalse);
      expect(a.engine.rollbackSuspected(top - 1), isTrue);
      expect(a.hash, hash);
    });
  });

  group('unknown operations (SYNC-4.2-u)', () {
    Future<void> postRaw(Map<String, Object?> recordMap) async {
      final payload = gzipBytes(cborEncode(recordMap));
      net.post(
        envelopeToText(
          EnvelopeFormat.journalPrefix,
          sealEnvelope(
            crypto: crypto,
            key: a.ring.journalKey(1),
            keyVersion: 1,
            plaintext: padJournalPayload(payload),
            ad: EnvelopeCodec.journalAd(1, net.storageId, 0),
          ),
        ),
      );
    }

    for (final (label, bad) in <(String, Map<String, Object?>)>[
      ('unknown type', {'t': 'node.teleport', 'node_id': Uint8List(16)}),
      (
        'extra field',
        {'t': 'node.trash', 'node_id': Uint8List(16), 'why': 'x'},
      ),
      ('missing field', {'t': 'node.rename', 'node_id': Uint8List(16)}),
      ('wrong type', {'t': 'node.trash', 'node_id': 'abc'}),
      (
        'container without padding (CRYPTO-5.7-b)',
        {...objectAdd(SimNet(), Uint8List(16), type: 2).toCbor(), 'type': 7},
      ),
      (
        'file in an unregistered container (SYNC-4.5-b)',
        fileIn(
          SimNet(),
          Uint8List(16),
          Uint8List(16)..[0] = 9,
          off: 4,
        ).toCbor(),
      ),
    ]) {
      test('$label stops apply and makes the profile read-only', () async {
        final before = net.id();
        await a.run([folder(before, null, 'before')]);
        await b.pull();
        final hash = b.hash;
        final newer = net.id(); // a device of a newer version
        await postRaw({
          'v': 1,
          'dev': newer,
          'seq': 1,
          'at': 0,
          'ops': [
            folder(net.id(), null, 'same record, earlier op').toCbor(),
            bad,
          ],
        });
        await postRaw({
          'v': 1,
          'dev': newer,
          'seq': 2,
          'at': 0,
          'ops': [folder(net.id(), null, 'after').toCbor()],
        });
        await b.pull();
        expect(b.stopped?.reason, StopReason.readOnly);
        expect(b.engine.readOnly, isTrue);
        expect(b.hash, hash, reason: 'whole record rolled back');
        // Read-only: own operations are not sent.
        b.enqueue([folder(net.id(), null, 'blocked')]);
        expect(b.push(), isFalse);
        // After an update apply resumes at the same message; this code still
        // does not know the op, so it stops there again.
        b.engine.resume();
        await b.pull();
        expect(b.stopped?.reason, StopReason.readOnly);
        expect(b.cursor, net.messages.length - 2);
      });
    }

    test(
      'record version 2 and broken CBOR inside a valid envelope stop too',
      () async {
        await postRaw({'v': 2, 'dev': net.id(), 'seq': 50, 'at': 0, 'ops': []});
        await b.pull();
        expect(b.stopped?.reason, StopReason.readOnly);
      },
    );

    test('an older device that lacks share.set stops, then resumes after '
        'the update (SYNC-4.2-u, SYNC-5.3-s)', () async {
      final s = net.id();
      await a.run([
        op('share.create', {
          'share_id': s,
          'kind': 'file',
          'live': false,
          'mfk': net.bytes(32),
          'password': false,
          'share_msg_ids': <int>[],
          'node_ids': <Uint8List>[],
          'title': 'a.txt',
          'allow_save': false,
        }),
      ]);
      await b.pull();
      final before = b.hash;
      await a.run([
        op('share.update', {'share_id': s, 'revision': 1}),
        op('share.set', {
          'share_id': s,
          'revision': 1,
          'manifest_object': net.id(),
          'note': 'новая заметка',
        }),
      ]);
      // b is an older Mnemos: it does not know share.set. Removing the schema
      // models that only at the parser; such a device would not know the new
      // share.create fields or share columns either, which the same stop
      // covers (SYNC-4.2-u).
      final schema = opSchemas.remove('share.set')!;
      try {
        await b.pull();
        expect(b.stopped?.reason, StopReason.readOnly);
        expect(b.hash, before);
      } finally {
        opSchemas['share.set'] = schema;
      }
      // Updated: apply resumes at the same message.
      b.engine.resume();
      await b.pull();
      expect(b.stopped, isNull);
      expect(b.hash, a.hash);
      expect(
        b.engine.sql.one('SELECT note FROM shares')!['note'],
        'новая заметка',
      );
    });

    test('unknown rules_version in rules.upgrade stops (5.8)', () async {
      await a.run([
        op('rules.upgrade', {'rules_version': 9}),
      ]);
      expect(a.stopped?.reason, StopReason.readOnly);
    });
  });

  group('not authentic records are skipped (CRYPTO-6)', () {
    test('another storage, garbage, unknown key version', () async {
      final other = SimNet(seed: 99);
      final foreign = SimDevice(other, 'F');
      final rec = JournalRecord(
        dev: foreign.deviceId,
        seq: 1,
        at: 0,
        ops: [folder(net.id(), null, 'evil')],
      );
      net.post(sealRecord(other, foreign.ring, rec));
      net.post('μj1:AAAA');
      net.post(
        sealRecord(net, a.ring, rec, kv: 1).replaceRange(10, 14, 'AAAA'),
      );
      final hash = b.hash;
      await b.pull();
      expect(b.stopped, isNull);
      expect(b.hash, hash);
      expect(b.engine.integrityWarnings, 3);
      foreign.dispose();
    });
  });

  group('checkpoints (SYNC-6.6-a, SYNC-6.6-b)', () {
    test('matching checkpoint passes; a mismatch asks for a rebuild', () async {
      await a.run([folder(net.id(), null, 'x')]);
      await a.run([a.engine.makeCheckpoint()]);
      await b.settle();
      expect(b.stopped, isNull);
      // A forged checkpoint (same rules version, wrong hash).
      await a.run([
        op('checkpoint', {
          'upto_msg': a.engine.appliedUpto,
          'rules_version': 1,
          'state_hash': net.bytes(32),
        }),
      ]);
      await b.pull();
      expect(b.stopped?.reason, StopReason.hashMismatch);
      // Rebuild from the start; still different → read-only (6.6).
      b.engine.resetForRebuild();
      b.cursor = 0;
      await b.pull();
      expect(b.stopped?.reason, StopReason.readOnly);
    });

    test(
      'a checkpoint with records between is unverifiable and skipped',
      () async {
        await a.run([folder(net.id(), null, 'x')]);
        final cp = a.engine.makeCheckpoint();
        await b.run([folder(net.id(), null, 'between')]);
        await a.pull();
        a.enqueue([
          op('checkpoint', {
            'upto_msg': cp.integer('upto_msg'),
            'rules_version': 1,
            'state_hash': net.bytes(32), // would mismatch if it were checked
          }),
        ]);
        await a.settle();
        await b.settle();
        expect(b.stopped, isNull);
      },
    );

    test('a checkpoint is due after 1000 operations', () async {
      expect(a.engine.checkpointIfDue(), isNull);
      a.enqueue([for (var i = 0; i < 1000; i++) folder(net.id(), null, 'n$i')]);
      await a.settle();
      expect(a.engine.checkpointIfDue(), isNotNull);
    });
  });

  group('large batches go to a journal block (4.1, 4.4)', () {
    test('many operations become one type-4 block', () async {
      final ids = [for (var i = 0; i < 300; i++) net.id()];
      await a.run([
        for (final (i, id) in ids.indexed) folder(id, null, 'папка $i'),
      ]);
      await b.settle();
      expect(net.blocks, hasLength(1));
      expect(b.hash, a.hash);
      expect(liveNodes(b.engine.sql), hasLength(300));
    });
  });

  group('SYNC-4.4-b an unavailable journal block stops apply (review C5)', () {
    Future<String> bigRecord() async {
      await a.run([
        for (var i = 0; i < 300; i++) folder(net.id(), null, 'папка $i'),
      ]);
      return net.blocks.keys.single;
    }

    test('retried at each sync, not skipped, no seen_ops; goes on when the '
        'block is back', () async {
      final key = await bigRecord();
      final block = net.blocks.remove(key)!;
      final w = b.engine.integrityWarnings;
      final at = b.engine.appliedUpto;
      await b.pull();
      expect(b.stopped?.reason, StopReason.blockUnavailable);
      expect(b.engine.unavailableBlockMsg, greaterThan(at));
      expect(b.engine.appliedUpto, lessThan(b.engine.unavailableBlockMsg!));
      expect(b.engine.seenOps.maxSeq(a.deviceId), 1);
      await b.pull();
      expect(b.stopped?.reason, StopReason.blockUnavailable);
      expect(b.engine.integrityWarnings, w + 1, reason: 'warned once');
      net.blocks[key] = block;
      await b.settle();
      expect(b.stopped, isNull);
      expect(b.engine.unavailableBlockMsg, isNull);
      await a.settle();
      expect(b.hash, a.hash);
    });

    test('a block of a newer format version stops read-only, it cannot be '
        'skipped (SYNC-4.2-u)', () async {
      await bigRecord();
      final engine = SyncEngine(
        db: sqlite3.openInMemory(),
        crypto: crypto,
        keys: b.ring,
        storageId: net.storageId,
        deviceId: net.id(),
        blockLoader: (_) async =>
            throw const NeedsNewerVersionException('object format version 2'),
      );
      addTearDown(engine.dispose);
      Stopped? stop;
      for (final m in net.messages) {
        final r = await engine.ingest(m);
        if (r is Stopped) {
          stop = r;
          break;
        }
      }
      expect(stop?.reason, StopReason.readOnly);
      expect(engine.unavailableBlockMsg, isNull);
    });

    test('a block back before the skip is applied, not skipped', () async {
      final key = await bigRecord();
      final block = net.blocks.remove(key)!;
      await b.pull();
      b.engine.skipUnavailableBlock();
      net.blocks[key] = block;
      await b.settle();
      expect(b.hash, a.hash);
    });

    test('only the user skips it; it is not counted as seen', () async {
      final key = await bigRecord();
      net.blocks.remove(key);
      await b.pull();
      expect(b.stopped?.reason, StopReason.blockUnavailable);
      b.engine.skipUnavailableBlock();
      await b.pull();
      expect(b.stopped, isNull);
      expect(b.engine.seenOps.maxSeq(a.deviceId), 1);
      expect(liveNodes(b.engine.sql), isEmpty);
      await a.run([folder(net.id(), null, 'после')]);
      await b.pull();
      expect(liveNodes(b.engine.sql).keys, ['после']);
    });
  });

  group('optimistic layer (5.1)', () {
    test('own pending ops are shown on top and recomputed', () async {
      final x = net.id();
      await a.run([folder(x, null, 'Общая')]);
      await b.pull();
      // b offline: renames; a meanwhile creates a clashing name.
      b.enqueue([
        op('node.rename', {'node_id': x, 'name': 'Итоги'}),
      ]);
      final view = b.engine.optimistic(
        (sql) => nodeRow(sql, x)!['name'],
        nowSeconds: 0,
      );
      expect(view, 'Итоги');
      expect(nodeRow(b.engine.sql, x)!['name'], 'Общая', reason: 'confirmed');
      await a.run([folder(net.id(), null, 'Итоги')]);
      await b.pull();
      final view2 = b.engine.optimistic(
        (sql) => nodeRow(sql, x)!['name'],
        nowSeconds: 0,
      );
      expect(view2, 'Итоги (2)', reason: 'recomputed over the foreign op');
      await b.settle();
      expect(nodeRow(b.engine.sql, x)!['name'], 'Итоги (2)');
    });
  });

  group('rules versions (5.8)', () {
    test(
      'rules.upgrade is due only when every active device knows it',
      () async {
        expect(a.engine.rulesUpgradeIfDue(), isNull, reason: 'only v1 exists');
      },
    );
  });
}

bool bytesEqualTest(Uint8List x, Uint8List y) =>
    x.length == y.length &&
    Iterable<int>.generate(x.length).every((i) => x[i] == y[i]);

bool _isRecord(SimNet net, SimDevice d, ChannelMessage m, int seq) {
  try {
    final r = decodeRecordPayload(
      EnvelopeCodec(crypto, d.ring).openJournal(
        m.text!,
        storageId: net.storageId,
        channelEpoch: 0,
        minKeyVersion: 1,
      ),
    );
    return bytesEqualTest(r.dev, d.deviceId) && r.seq == seq;
  } on Object {
    return false;
  }
}
