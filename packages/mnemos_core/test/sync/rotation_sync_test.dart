// Rotation while offline (SYNC-4.1-e, CRYPTO-4.5-f, CRYPTO-4.5-b,
// CRYPTO-4.5-e at the engine level): own operations are never lost.
import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

void main() {
  setUpAll(initCrypto);

  late SimNet net;
  late SimDevice a, b, c;

  setUp(() async {
    net = SimNet(seed: 23);
    a = SimDevice(net, 'A');
    b = SimDevice(net, 'B');
    c = SimDevice(net, 'C');
    for (final d in [a, b, c]) {
      await d.run([register(d)]);
    }
    for (final d in [a, b, c]) {
      await d.pull();
    }
  });

  tearDown(() {
    for (final d in [a, b, c]) {
      d.dispose();
    }
  });

  /// A starts a rotation to version 2; once its `keys.rotate` wins, its new
  /// MK enters its key ring (CRYPTO-4.5, item 5).
  Future<void> rotateOnA() async {
    net.masters[2] = net.bytes(32);
    a.enqueue([
      op('keys.rotate', {'new_version': 2, 'keys_hash': net.bytes(32)}),
    ]);
    expect(a.push(), isTrue);
    await a.pull();
    expect(a.engine.keyVersion, 2, reason: 'rotation won');
    expect(a.engine.needsPassword, isTrue);
    a.enterPassword(); // the rotating device holds its new MK
  }

  test('own record rejected after a rotate is found without its msg id (SYNC-4.1-e)', () async {
    final x = net.id();
    b.enqueue([folder(x, null, 'гонка')]);
    final out = b.engine.nextOutgoing(caughtUp: true, nowMs: 0)!;
    await rotateOnA(); // the rotation lands first
    // b's record lands after it; b crashed before onSendSucceeded, so the
    // engine does not know its msg id.
    net.post(out.text);
    await b.pull();
    expect(b.stopped?.reason, StopReason.needsPassword);
    b.enterPassword();
    await b.settle();
    await a.settle();
    expect(b.engine.pendingOps(), isEmpty, reason: 'resent and confirmed');
    expect(nodeRow(a.engine.sql, x), isNotNull);
    expect(a.engine.seenOps.contains(b.deviceId, out.seq), isTrue);
  });

  test(
    'rotation rules in apply: sealed version and two rotates (CRYPTO-4.5-d)',
    () async {
      final rules = rulesFor(1, a.engine.sql, crypto);
      ApplyContext ctx(int sealed) => ApplyContext(
        msgId: net.top + 1,
        date: net.clock,
        dev: a.deviceId,
        sealedKeyVersion: sealed,
      );
      KnownOp rot(int v) =>
          op('keys.rotate', {'new_version': v, 'keys_hash': net.bytes(32)});
      // Sealed with a version other than the current one: no effect.
      rules.apply(rot(2), ctx(2));
      expect(a.engine.keyVersion, 1);
      // The first rotate to current+1 wins; a second one to the same
      // version, or one sealed with the version it replaced, is empty.
      rules.apply(rot(2), ctx(1));
      expect(a.engine.keyVersion, 2);
      rules.apply(rot(2), ctx(1));
      rules.apply(rot(3), ctx(1));
      expect(a.engine.keyVersion, 2);
    },
  );

  test(
    'offline device with unsent ops during keys.rotate loses nothing',
    () async {
      // b goes offline with plaintext pending operations (CRYPTO-4.5-f).
      final x = net.id(), y = net.id();
      b.enqueue([folder(x, null, 'офлайн 1'), folder(y, null, 'офлайн 2')]);

      await rotateOnA();
      await a.run([folder(net.id(), null, 'после ротации')]);

      // b returns: it reads the channel first and stops at the first record of
      // the new version (CRYPTO-4.5-b), sending nothing.
      await b.pull();
      expect(b.stopped?.reason, StopReason.needsPassword);
      expect(b.push(), isFalse);
      expect(b.engine.pendingOps(), hasLength(2));

      b.enterPassword(); // the user enters the password
      await b.settle();
      expect(b.stopped, isNull);
      await c.pull();
      c.enterPassword();
      await c.settle();
      await a.settle();
      for (final d in [a, b, c]) {
        expect(nodeRow(d.engine.sql, x), isNotNull, reason: d.name);
        expect(nodeRow(d.engine.sql, y), isNotNull, reason: d.name);
      }
      expect(b.hash, a.hash);
      expect(c.hash, a.hash);
      expect(b.engine.pendingOps(), isEmpty);
    },
  );

  test(
    'a record that landed right after keys.rotate is resent with the same seq',
    () async {
      final x = net.id();
      c.enqueue([folder(x, null, 'одновременно')]);
      await rotateOnA(); // rotate lands first …
      // … c has not read it yet and seals with v1: its record lands after.
      final out = c.engine.nextOutgoing(caughtUp: true, nowMs: 0)!;
      final rejectedAt = net.post(out.text);
      c.engine.onSendSucceeded(out.seq, rejectedAt);

      // Everybody rejects it (CRYPTO-4.5-e) and does not record (dev, seq).
      await b.pull();
      b.enterPassword();
      await b.pull();
      expect(nodeRow(b.engine.sql, x), isNull);
      expect(b.engine.seenOps.contains(c.deviceId, out.seq), isFalse);
      expect(b.engine.integrityWarnings, 1);

      // c reads on, sees the rotation, asks for the password, re-seals its own
      // rejected record with v2 and sends it again with the same seq.
      await c.pull();
      expect(c.stopped?.reason, StopReason.needsPassword);
      c.enterPassword();
      await c.settle();
      await b.settle();
      await a.settle();
      expect(nodeRow(b.engine.sql, x), isNotNull);
      expect(b.engine.seenOps.contains(c.deviceId, out.seq), isTrue);
      expect(c.engine.pendingOps(), isEmpty);
      expect(a.hash, b.hash);
      expect(c.hash, b.hash);
    },
  );

  test(
    'a holder of the old MK cannot write after the rotation (CRYPTO-4.5-e)',
    () async {
      await rotateOnA();
      // The thief has MK v1 and forges a record as device b.
      final forged = JournalRecord(
        dev: b.deviceId,
        seq: 2,
        at: 0,
        ops: [folder(net.id(), null, 'вор')],
      );
      final thiefRing = net.ringFor(1);
      net.post(
        envelopeToText(
          EnvelopeFormat.journalPrefix,
          sealEnvelope(
            crypto: crypto,
            key: thiefRing.journalKey(1),
            keyVersion: 1,
            plaintext: padJournalPayload(encodeRecordPayload(forged)),
            ad: EnvelopeCodec.journalAd(1, net.storageId, 0),
          ),
        ),
      );
      thiefRing.dispose();
      await a.pull();
      expect(liveNodes(a.engine.sql).containsKey('вор'), isFalse);
      expect(a.engine.seenOps.contains(b.deviceId, 2), isFalse);
    },
  );

  test('keys.rotate sealed with an old version is rejected before apply (CRYPTO-4.5-e)', () async {
    await rotateOnA();
    // A stale device announces a rotation to 3 sealed with v1: rejected
    // before apply (older than the current version).
    final rot = JournalRecord(
      dev: c.deviceId,
      seq: 9,
      at: 0,
      ops: [
        op('keys.rotate', {'new_version': 3, 'keys_hash': net.bytes(32)}),
      ],
    );
    final ring = net.ringFor(1);
    net.post(
      envelopeToText(
        EnvelopeFormat.journalPrefix,
        sealEnvelope(
          crypto: crypto,
          key: ring.journalKey(1),
          keyVersion: 1,
          plaintext: padJournalPayload(encodeRecordPayload(rot)),
          ad: EnvelopeCodec.journalAd(1, net.storageId, 0),
        ),
      ),
    );
    ring.dispose();
    await a.pull();
    expect(a.engine.keyVersion, 2);
  });
}
