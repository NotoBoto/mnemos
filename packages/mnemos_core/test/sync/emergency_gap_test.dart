import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

/// SYNC-12.2-c: records of a mirror that are skipped before apply show a gap
/// in its journal.
void main() {
  setUpAll(initCrypto);

  late SimNet net;
  late SimDevice d;

  setUp(() {
    net = SimNet();
    net.masters[2] = net.bytes(32);
    d = SimDevice(net, 'D', keyVersion: 2)..engine.rewindForEmergency();
    addTearDown(d.dispose);
  });

  var seq = 0;
  // Posts a record of another device sealed with key [kv] in [epoch].
  void post(
    List<Op> ops, {
    int kv = 1,
    int epoch = 0,
    Uint8List? storage,
    JournalBlockRef? block,
  }) {
    final ring = net.ringFor(kv);
    net.post(
      EnvelopeCodec(crypto, ring).sealJournal(
        storageId: storage ?? net.storageId,
        channelEpoch: epoch,
        payload: encodeRecordPayload(
          JournalRecord(
            dev: Uint8List(16)..[0] = 9,
            seq: ++seq,
            at: 0,
            ops: block == null ? ops : null,
            block: block,
          ),
        ),
      ),
    );
    ring.dispose();
  }

  KnownOp seen() => op('device.seen', {'upto_msg': 1});
  KnownOp rotate() =>
      op('keys.rotate', {'new_version': 2, 'keys_hash': net.bytes(32)});
  KnownOp switchTo(int epoch, {Uint8List? snapshot}) => op('channel.switch', {
    'epoch': epoch,
    'storage_id': net.storageId,
    'state_hash': Uint8List(32),
    'from_upto_msg': 0,
    'snapshot_object': snapshot ?? net.id(),
  });
  KnownOp compact(Uint8List snapshot, int upto) => op('history.compact', {
    'snapshot_object': snapshot,
    'upto_msg': upto,
    'state_hash': Uint8List(32),
  });

  Future<bool> gap() async {
    await d.pull();
    expect(d.stopped, isNull);
    return d.engine.historyGap(null, 0);
  }

  test('a compaction skipped for its key is a gap also when a repeated '
      'keys.rotate brings the state to that key; the same rule as for an '
      'applied one (SYNC-12.2-c)', () async {
    final s = net.id(), other = net.id();
    for (var i = 0; i < 5; i++) {
      post([seen()]);
    }
    post([seen(), compact(s, 4)], kv: 2);
    post([rotate()]);
    post([seen()], kv: 2);
    expect(await gap(), isTrue);
    expect(d.engine.keyVersion, 2);
    bool at(Uint8List loaded, int upto) => d.engine.historyGap(loaded, upto);
    expect([at(s, 0), at(other, 4), at(other, 3)], [false, false, true]);
  });

  test('it stays a gap when a genuine keys.rotate then takes the state past '
      'that key (SYNC-12.2-c)', () async {
    net.masters[3] = net.bytes(32);
    final e = SimDevice(net, 'E', keyVersion: 3)..engine.watchForGap();
    addTearDown(e.dispose);
    final s = net.id();
    post([compact(s, 4)], kv: 2);
    post([rotate()]);
    post([
      op('keys.rotate', {'new_version': 3, 'keys_hash': net.bytes(32)}),
    ], kv: 2);
    await e.pull();
    expect((e.stopped, e.engine.keyVersion), (null, 3));
    expect(e.engine.historyGap(null, 0), isTrue);
    expect(e.engine.historyGap(s, 0), isFalse);
  });

  test('a skipped compaction of the epoch before, or of a key older than '
      'the final one, is not', () async {
    d.engine.sql.setMeta('channel_epoch', 1);
    d.engine.rewindForEmergency(); // loaded in epoch 1
    post([compact(net.id(), 5)], kv: 2);
    post([compact(net.id(), 5)], epoch: 2); // the holder of the old key
    post([rotate()], epoch: 1);
    expect(await gap(), isFalse);
    expect(d.engine.keyVersion, 2);
  });

  test('a skipped compaction in a journal block is found; a block or a '
      'record that cannot be read is a gap', () async {
    final s = net.id();
    final plain = encodeBlockPlaintext([seen(), compact(s, 4)]);
    JournalBlockRef block(int size) => JournalBlockRef(
      objectId: net.id(),
      fk: net.bytes(32),
      partMsgIds: [1],
      partHashes: [net.bytes(32)],
      size: size,
    );
    Future<List<bool>> gaps(JournalBlockRef? ref, {List<Op>? ops}) async {
      final e = SimDevice(net, 'E', keyVersion: 2)..lastId = net.lastId;
      addTearDown(e.dispose);
      e.engine.rewindForEmergency();
      post(ops ?? const [], block: ref, kv: 2);
      post([rotate()]);
      await e.pull();
      expect((e.stopped, e.engine.keyVersion), (null, 2));
      return [e.engine.historyGap(s, 0), e.engine.historyGap(null, 0)];
    }

    final whole = block(plain.length), short = block(plain.length + 1);
    for (final b in [whole, short]) {
      net.blocks[hexOf(b.objectId)] = plain;
    }
    expect(await gaps(whole), [false, true]);
    expect(await gaps(short), [true, true]);
    expect(await gaps(block(9)), [true, true], reason: 'no such block');
    expect(
      await gaps(
        null,
        ops: [
          Op.fromCbor(['x.new', <Object, Object?>{}]),
        ],
      ),
      [true, true],
    );
    expect(await gaps(null, ops: [seen()]), [false, false]);
  });

  test('a record of a later key version is a gap (SYNC-12.2-c)', () async {
    post([seen()], kv: 2);
    expect(await gap(), isTrue);
    expect(d.engine.newerKeyMissing, isFalse);
    d.engine.rewindForEmergency();
    expect(d.engine.historyGap(null, 0), isFalse, reason: 'a new attempt');
  });

  test('one that only came before its keys.rotate is not', () async {
    post([seen()], kv: 2);
    post([rotate()]);
    expect(await gap(), isFalse);
    expect(d.engine.keyVersion, 2);
  });

  for (final epoch in [1, 2, 7, SyncEngine.maxEpochsAhead]) {
    test('a record of epoch $epoch is a gap', () async {
      post([seen()], epoch: epoch);
      expect(await gap(), isTrue);
    });
  }

  test('the epochs are counted from the one of the state', () async {
    d.engine.sql.setMeta('channel_epoch', 5);
    post([seen()], epoch: 5 + SyncEngine.maxEpochsAhead);
    expect(await gap(), isTrue);
  });

  test('one that only came before its channel.switch is not', () async {
    final s = net.id();
    post([seen()], epoch: 1);
    post([switchTo(1, snapshot: s)], epoch: 1);
    await d.pull();
    expect(d.engine.channelEpoch, 1);
    expect(d.engine.historyGap(s, 0), isFalse);
  });

  test('a record of an earlier epoch is not', () async {
    d.engine.sql.setMeta('channel_epoch', 3);
    post([seen()], epoch: 1);
    post([seen()], epoch: 1, kv: 2);
    expect(await gap(), isFalse);
  });

  test('a later epoch under an older key is not: only the holder of an old '
      'key may have written it (CRYPTO-4.5-e)', () async {
    post([seen()], epoch: 7);
    post([rotate()]);
    post([seen()], epoch: 7);
    expect(await gap(), isFalse);
  });

  test('planted messages do not stop the restore', () async {
    post([seen()], epoch: 1, storage: net.bytes(16));
    post([seen()], kv: 2, storage: net.bytes(16));
    final good = net.messages.last.text!;
    net
      ..post('μj1:')
      ..post('μj1:AAAA')
      ..post(good.substring(0, good.length - 8))
      ..post(good.padRight(5000, 'A'));
    expect(await gap(), isFalse);
    expect(d.engine.newerKeyMissing, isFalse);
  });

  test('a record whose key is not held does not stop it either, but is '
      'told', () async {
    net.masters[3] = net.bytes(32);
    post([seen()], kv: 3);
    expect(await gap(), isFalse);
    expect(d.engine.newerKeyMissing, isTrue);
  });

  test('so is a part, a snapshot too, sealed with a key not held; a caption '
      'of a held key or a foreign one is not', () async {
    Future<bool> told(String caption) async {
      d.engine.watchForGap();
      await d.engine.ingest(
        ChannelMessage(
          id: d.engine.appliedUpto + 1,
          date: 1,
          fileName: 'x',
          caption: caption,
        ),
      );
      return d.engine.newerKeyMissing;
    }

    String caption(int kv) => envelopeToText(
      EnvelopeFormat.captionPrefix,
      Uint8List(200)
        ..[0] = EnvelopeFormat.version
        ..[4] = kv,
    );
    expect(await told(caption(3)), isTrue);
    expect(await told(caption(2)), isFalse);
    expect(await told('holiday'), isFalse);
  });

  test('with its keys.rotate in the journal the restore stops: the new key '
      'is needed (CRYPTO-4.5-b)', () async {
    final old = SimDevice(net, 'Old')..engine.rewindForEmergency();
    addTearDown(old.dispose);
    post([rotate()]);
    post([seen()], kv: 2);
    await old.pull();
    expect(old.stopped?.reason, StopReason.needsPassword);
  });

  test('off a mirror nothing is remembered', () async {
    final e = SimDevice(net, 'E', keyVersion: 2);
    addTearDown(e.dispose);
    net.masters[3] = net.bytes(32);
    post([seen()], kv: 2);
    post([seen()], kv: 3);
    post([seen()], epoch: 2);
    await e.pull();
    expect(e.engine.historyGap(null, 0), isFalse);
    expect(e.engine.newerKeyMissing, isFalse);
  });

  test('a snapshot stands in for the one of a compaction only within its '
      'epoch', () async {
    final s = net.id(), later = net.id();
    post([switchTo(1, snapshot: s)], epoch: 1);
    post([compact(later, 1)], epoch: 1);
    await d.pull();
    // Loaded in epoch 0: its positions are of another channel.
    expect(d.engine.historyGap(s, 100), isTrue);
    d.engine.rewindForEmergency(); // loaded in epoch 1
    post([compact(later, 1)], epoch: 1);
    await d.pull();
    expect(d.engine.historyGap(s, 100), isFalse);
  });

  test('a late compaction that names an older snapshot is not a gap when '
      'the newer one is loaded', () async {
    final s = net.id(), older = net.id();
    for (var i = 0; i < 5; i++) {
      post([seen()]);
    }
    post([compact(s, 4)]);
    post([compact(older, 2)]);
    await d.pull();
    expect(d.engine.historyGap(s, 4), isFalse);
    expect(d.engine.historyGap(older, 2), isTrue);
  });

  test('a repeated channel.switch alone in its record is a gap '
      '(SYNC-12.2-c)', () async {
    post([switchTo(1)], epoch: 1);
    expect(await gap(), isTrue);
  });

  test('only holes in seq above what the loaded state had count '
      '(SYNC-12.2-c, SYNC-5.5-g)', () {
    final one = net.id(), two = net.id();
    SeenOps ops(List<int> a, [List<int> b = const []]) {
      final s = SeenOps();
      for (final n in a) {
        s.add(one, n);
      }
      for (final n in b) {
        s.add(two, n);
      }
      return s;
    }

    final loaded = ops([1, 2, 4]);
    expect(ops([1, 2, 4]).hasGapSince(loaded), isFalse);
    expect(ops([1, 2, 4, 5, 6]).hasGapSince(loaded), isFalse);
    expect(ops([1, 2, 3, 4, 5]).hasGapSince(loaded), isFalse);
    expect(ops([1, 2, 4, 6]).hasGapSince(loaded), isTrue);
    expect(ops([1, 2, 3, 4, 6]).hasGapSince(loaded), isTrue);
    expect(ops([1, 2, 4], [1, 2]).hasGapSince(loaded), isFalse);
    expect(ops([1, 2, 4], [2]).hasGapSince(loaded), isTrue);
  });
}
