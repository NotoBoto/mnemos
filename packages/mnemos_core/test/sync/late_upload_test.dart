// An upload that went out under the old key past a `keys.rotate`
// (CRYPTO-4.5-g, SYNC-4.3-g): registered at once, old only for the uploader,
// which re-encrypts it in its own maintenance window.
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

/// Runs [during] after the caption is sealed and before the document is in
/// the channel: a large part takes minutes to go up.
final class _SlowSend implements ChannelBackend {
  _SlowSend(this.net);
  final SimNet net;
  Future<void> Function()? during;

  /// Runs once after the document is in the channel; the answer is lost.
  Future<void> Function()? lost;

  @override
  Future<SentMessage> sendPart(
    String fileName,
    int length,
    Stream<List<int>> data, {
    required Future<String> Function() caption,
  }) async {
    final b = BytesBuilder();
    await data.forEach(b.add);
    final text = await caption();
    final f = during;
    during = null;
    await f?.call();
    final sent = await net.sendPart(
      fileName,
      length,
      Stream.value(b.takeBytes()),
      caption: () async => text,
    );
    final l = lost;
    lost = null;
    if (l == null) return sent;
    await l();
    throw const NetworkError('the answer is lost');
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// The app is killed while it waits for the answer.
final class _Killed implements Exception {}

/// The channel of a re-encryption: runs [during] once between sealing the
/// caption and the document being in the channel.
final class _SlowChannel implements StorageChannel {
  _SlowChannel(this.net);
  final SimNet net;
  Future<void> Function()? during;
  int sent = 0;

  @override
  Future<int> sendDocument(
    String name,
    Uint8List bytes, {
    String? caption,
  }) async {
    final f = during;
    during = null;
    await f?.call();
    sent++;
    return net.sendDocument(name, bytes, caption: caption);
  }

  @override
  Future<Uint8List> downloadDocument(int msgId) => net.downloadDocument(msgId);

  @override
  Future<List<ChannelEntry?>> getMessages(List<int> ids) =>
      net.getMessages(ids);

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  setUpAll(initCrypto);

  late SimNet net;
  late SimDevice a, b;
  late _SlowSend slow;
  late FileTransfers t;
  late Map<String, LocalSource> files;
  var clockMs = 0;

  setUp(() async {
    net = SimNet(seed: 11);
    clockMs = net.clock * 1000;
    a = SimDevice(net, 'A', nowMs: () => clockMs);
    b = SimDevice(net, 'B', nowMs: () => clockMs);
    await a.run([register(a)]);
    await b.run([register(b)]);
    await a.pull();
    files = {};
    slow = _SlowSend(net);
    t = FileTransfers(
      engine: a.engine,
      backend: slow,
      scheduler: TransferScheduler(
        policy: const TransferPolicy(backupWifiOnly: false),
        nowMs: () => clockMs,
        sleep: (d) async => clockMs += d.inMilliseconds,
      ),
      sources: (k) => files[k],
      sinks: (k, {required resumeAt}) async => MemorySink(),
      nowMs: () => clockMs,
    );
  });

  tearDown(() {
    a.dispose();
    b.dispose();
  });

  Future<void> read(SimDevice d) async {
    await d.pull();
    d.enterPassword();
    await d.pull();
  }

  /// B changes the main key; A has not read it.
  Future<void> rotateOnB([int to = 2]) async {
    await b.pull();
    net.masters[to] = net.bytes(32);
    b.enqueue([
      op('keys.rotate', {'new_version': to, 'keys_hash': net.bytes(32)}),
    ]);
    expect(b.push(), isTrue);
    await read(b);
    expect(b.engine.keyVersion, to);
  }

  /// B changes the main key; A reads it and enters the password.
  Future<void> rotate() async {
    await rotateOnB();
    await read(a);
  }

  List<Map<String, Object?>> rows(SimDevice d, String sql) =>
      d.engine.sql.select(sql).toList();

  Uint8List ownObject() =>
      rows(
            a,
            'SELECT object_id FROM own_parts ORDER BY msg_id',
          ).first['object_id']!
          as Uint8List;

  /// [n] files go up as one upload that ends after the rotation.
  Future<void> uploadLate(int n) async {
    final batch = n > 1 ? t.newBatch() : null;
    for (var i = 0; i < n; i++) {
      files['f$i'] = MemorySource(patternBytes(1000, 1 + i));
      t.enqueueUpload(assetKey: 'f$i', name: 'f$i.bin', batch: batch);
    }
    slow.during = rotate;
    await t.runAll();
  }

  Future<void> both() async {
    for (var i = 0; i < 3; i++) {
      await a.settle();
      await b.settle();
    }
  }

  int remaining(SimDevice d) =>
      Reencryptor(engine: d.engine, channel: net).status().remaining;

  bool known(SimDevice d, Uint8List oid) =>
      d.engine.sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [oid]);

  Set<String> fileNames(SimDevice d) => {
    for (final r in rows(d, 'SELECT name FROM nodes WHERE kind = 2'))
      r['name']! as String,
  };

  /// [names] are uploaded and registered one by one, not as a container.
  Future<void> uploadPlain(List<String> names) async {
    for (final n in names) {
      files[n] = MemorySource(patternBytes(1000, 40 + n.codeUnits.last));
      t.enqueueUpload(assetKey: n, name: n);
      await t.runAll();
    }
    await both();
  }

  ContainerRepacker repacker(SimDevice d) =>
      ContainerRepacker(engine: d.engine, channel: net, nowMs: () => clockMs);

  Reencryptor reenc(SimDevice d) =>
      Reencryptor(engine: d.engine, channel: net, containers: repacker(d));

  for (final n in [1, 3]) {
    test(
      'CRYPTO-4.5-g, SYNC-4.3-g: the key changes while ${n == 1 ? 'a file' : 'a container'} goes up: '
      'registered at once, the uploader alone re-encrypts it',
      () async {
        await uploadLate(n);
        final old = ownObject();
        final msg = rows(a, 'SELECT * FROM own_parts').single;
        expect(
          msg['key_version'],
          1,
          reason: 'the version of the caption, not of the return (A1)',
        );
        await both();
        expect(t.pendingUploads(), isEmpty);
        expect(a.engine.pendingPartDeletions(), isEmpty);
        for (final d in [a, b]) {
          expect(known(d, old), isTrue);
          expect(rows(d, 'SELECT * FROM nodes WHERE kind = 2'), hasLength(n));
        }
        expect(remaining(a), n);
        expect(remaining(b), 0, reason: 'known limitation 1');

        // SYNC-4.1-e, item 4: the caption of a container is never re-sealed.
        final id = msg['msg_id']! as int;
        await reenc(a).resealCaptions();
        final c = openPartCaption(
          crypto: a.engine.crypto,
          keys: a.engine.keys,
          entry: (await net.getMessages([id])).single!,
        )!;
        expect(c.keyVersion, n == 1 ? 2 : 1);

        expect(await reenc(b).runHidden(), 0);
        expect(await reenc(a).runHidden(), n);
        await both();
        expect(
          a.engine.pendingPartDeletions(),
          isEmpty,
          reason: 'the old copy waits for the garbage collection (rule 17)',
        );
        for (final d in [a, b]) {
          expect(remaining(d), 0);
          expect(rows(d, 'SELECT * FROM nodes WHERE kind = 2'), hasLength(n));
          expect(
            rows(d, 'SELECT * FROM objects WHERE type = 1 AND state = 0'),
            hasLength(n),
          );
          expect(d.engine.sql.meta('reencrypt_progress'), isNull);
        }
        expect(a.hash, b.hash);
        expect(await reenc(a).runHidden(), 0);
      },
    );
  }

  test('SYNC-4.3-g, item 2: objects every device sees as old are left to the '
      'rotation', () async {
    await uploadPlain(['x']);
    await uploadLate(1);
    await both();
    expect(remaining(a), 2);
    expect(await reenc(a).runHidden(), 1);
    await both();
    expect(remaining(a), 1);
    expect(remaining(b), 1);
  });

  test('SYNC-4.3-g, item 2: so is an object uploaded before the keys.rotate '
      'and registered after it', () async {
    files['f0'] = MemorySource(patternBytes(1000, 1));
    t.enqueueUpload(assetKey: 'f0', name: 'f0.bin');
    await t.runAll();
    await rotate();
    await both();
    expect(remaining(a), 1);
    expect(remaining(b), 1);
    expect(await reenc(a).runHidden(), 0);
    expect(await reenc(a).run(), 1);
  });

  test('SYNC-4.1-e, item 4, SYNC-7.3-d: another device does not repack the '
      'container, although it does not know that it is old (A2)', () async {
    await uploadLate(4);
    await both();
    final box = ownObject();
    await reenc(a).resealCaptions();
    // The state after the collection of one file.
    for (final d in [a, b]) {
      d.engine.sql.exec(
        'UPDATE objects SET state = 3 WHERE object_id = (SELECT object_id '
        'FROM objects WHERE container = ? ORDER BY object_id LIMIT 1)',
        [box],
      );
    }
    final r = repacker(b);
    expect(b.engine.isOldContainer(box), isFalse);
    expect(r.candidates(net.clock, beforeCompaction: true), [box]);
    expect(await r.repack(box), isNot(RepackResult.queued));
    expect(b.engine.pendingOps(), isEmpty);
    expect(remaining(a), 3, reason: 'the uploader still knows');
  });

  test('SYNC-10-b: a late file whose uploader is gone before the '
      'registration is adopted with its old caption', () async {
    await uploadLate(1);
    await b.settle();
    final n = await Recovery(
      engine: b.engine,
      channel: net,
    ).adoptOrphans(net.clock + 25 * 3600);
    expect(n, 1);
    await b.settle();
    expect(known(b, ownObject()), isTrue);
  });

  test('SYNC-4.5-h: a late container whose registration was dropped after 12 '
      'hours is kept in the channel for the adoption (B4)', () async {
    await uploadLate(3);
    clockMs += 13 * 3600 * 1000;
    await a.settle();
    expect(a.engine.pendingOps(), isEmpty);
    expect(a.engine.pendingPartDeletions(), isEmpty);
  });

  test('SYNC-4.3-g, item 1: a container registered late stays 13 hours later '
      '(B4)', () async {
    await uploadLate(3);
    await both();
    clockMs += 13 * 3600 * 1000;
    await both();
    expect(a.engine.pendingPartDeletions(), isEmpty);
    expect(rows(b, 'SELECT * FROM nodes WHERE kind = 2'), hasLength(3));
  });

  for (final sent in [false, true]) {
    test('SYNC-4.3-g, item 1: a newer version queued behind a late upload '
        '${sent ? 'already registered' : 'not registered yet'} stays the '
        'current one (B1)', () async {
      await uploadLate(1);
      final old = ownObject();
      final node =
          a.engine
                  .pendingOps()
                  .firstWhere((o) => o.type == 'node.create')
                  .fields['node_id']!
              as Uint8List;
      if (sent) await both();
      files['v2'] = MemorySource(patternBytes(1234, 7));
      t.enqueueUpload(
        assetKey: 'v2',
        name: 'f0.bin',
        nodeId: node,
        replaceNodeId: node,
        baseObjectId: old,
      );
      await t.runAll();
      await both();
      for (final d in [a, b]) {
        expect(
          rows(
            d,
            'SELECT o.size FROM nodes n JOIN objects o ON '
            'o.object_id = n.object_id WHERE n.kind = 2',
          ).single['size'],
          1234,
        );
      }
      expect(a.hash, b.hash);
    });
  }

  test('SYNC-4.3-g, item 1: a forged document of the same name with an old '
      'caption does not stop the registration (B2)', () async {
    await rotate();
    files['f0'] = MemorySource(patternBytes(1000, 1));
    t.enqueueUpload(assetKey: 'f0', name: 'f0.bin');
    await t.runAll();
    final oid = ownObject();
    final fk = net.bytes(32);
    final forged =
        EnvelopeCodec(
          a.engine.crypto,
          KeyRing(a.engine.crypto, currentVersion: 1)
            ..addMaster(1, a.engine.crypto.secureCopy(net.masters[1]!)),
        ).sealCaption(
          objectId: oid,
          partIndex: 0,
          plaintext: Caption(
            objectId: oid,
            type: ObjectType.file,
            partIndex: 0,
            partCount: 1,
            size: 1000,
            mtime: 0,
            mime: 'application/octet-stream',
            partHash: net.bytes(32),
            fk: fk,
          ).encode(),
        );
    await net.sendDocument(
      partFileName(oid, 0),
      net.bytes(64),
      caption: forged,
    );
    await both();
    for (final d in [a, b]) {
      expect(known(d, oid), isTrue);
      expect(fileNames(d), {'f0.bin'});
    }
    expect(t.pendingUploads(), isEmpty);
    expect(a.hash, b.hash);
  });

  group('a second keys.rotate during the re-encryption (A3)', () {
    test('CRYPTO-4.5-g: the object.reencrypt whose new object went up under '
        'the old key is not sent: both devices see the old object as old, the '
        'next run takes it', () async {
      await uploadPlain(['x']);
      await rotate();
      await both();
      final slow = _SlowChannel(net)..during = () => rotateOnB(3);
      final r = Reencryptor(engine: a.engine, channel: slow);
      expect(await r.run(), 1);
      final late = net.documents.keys.last;
      await read(a);
      await both();
      expect(a.engine.keyVersion, 3);
      expect(remaining(a), 1);
      expect(remaining(b), 1, reason: 'B must not take it for done');
      expect(a.engine.pendingPartDeletions(), contains(late));
      expect(
        rows(a, 'SELECT * FROM own_uploads WHERE abandoned = 1'),
        hasLength(1),
        reason: 'not asked about on every sealing (M1)',
      );

      expect(await r.run(), 1);
      await both();
      expect(remaining(a), 0);
      expect(remaining(b), 0);
      expect(a.hash, b.hash);
    });

    test('CRYPTO-4.5-g: the run stops once it has read a keys.rotate whose '
        'key it lacks', () async {
      await uploadPlain(['x', 'y', 'z']);
      await rotate();
      await both();
      final slow = _SlowChannel(net)
        ..during = () async {
          await rotateOnB(3);
          await a.pull(); // no password yet
        };
      final r = Reencryptor(engine: a.engine, channel: slow);
      expect(await r.run(), 1);
      expect(slow.sent, 1, reason: 'nothing more under the old key');
      await read(a);
      await both();
      expect(remaining(a), 3);
      expect(remaining(b), 3);
      expect(await r.run(), 3);
      await both();
      expect(remaining(a), 0);
      expect(remaining(b), 0);
      expect(a.hash, b.hash);
    });
  });

  for (final before in [true, false]) {
    for (final n in [1, 3]) {
      test('SYNC-4.3-g, item 3: ${n == 1 ? 'a file' : 'a container'} repeated '
          'after a lost answer, the first document '
          '${before ? 'before' : 'after'} the keys.rotate (A4)', () async {
        final batch = n > 1 ? t.newBatch() : null;
        for (var i = 0; i < n; i++) {
          files['f$i'] = MemorySource(patternBytes(1000, 1 + i));
          t.enqueueUpload(assetKey: 'f$i', name: 'f$i.bin', batch: batch);
        }
        if (!before) slow.during = rotateOnB;
        slow.lost = before ? rotate : () => read(a);
        for (var i = 0; i < 2; i++) {
          await t.runAll();
          await both();
        }
        final old = ownObject();
        for (final d in [a, b]) {
          expect(fileNames(d), {for (var i = 0; i < n; i++) 'f$i.bin'});
          expect(
            known(d, old),
            n == 1,
            reason: 'a container gets new keys, a file keeps them',
          );
        }
        expect(remaining(a), n == 1 ? 1 : 0, reason: 'the uploader knows');
        expect(remaining(b), 0);
        expect(a.hash, b.hash);
      });
    }
  }

  test(
    'SYNC-4.3-e, CRYPTO-4.5-g: a part found while reading the channel has '
    'the version of its caption, not of the device (review R4, item 3)',
    () async {
      files['f0'] = MemorySource(patternBytes(1000, 1));
      t.enqueueUpload(assetKey: 'f0', name: 'f0.bin');
      slow
        ..during = rotateOnB
        ..lost = () async => throw _Killed();
      try {
        await t.runAll();
      } on _Killed {
        // The app starts again below.
      }
      expect(rows(a, 'SELECT * FROM own_parts'), isEmpty);
      await read(a);
      expect(
        rows(a, 'SELECT key_version FROM own_parts').single['key_version'],
        1,
      );
      await t.runAll();
      await both();
      expect(remaining(a), 1, reason: 'its key was visible');
    },
  );

  group('SYNC-4.1-e, item 3: a record with a journal block (F1)', () {
    late OutgoingRecord out;
    late JournalBlockRef ref;
    setUp(() {
      a.enqueue([
        for (var i = 0; i < 300; i++) folder(net.id(), null, 'folder $i'),
      ]);
      out = a.engine.nextOutgoing(caughtUp: true, nowMs: clockMs)!;
      ref = JournalBlockRef(
        objectId: net.id(),
        fk: net.bytes(32),
        partMsgIds: [net.postDocument()],
        partHashes: [net.bytes(32)],
        size: out.blockPlaintext!.length,
      );
      net.blocks[hexOf(ref.objectId)] = out.blockPlaintext!;
      a.engine.attachBlock(out.seq, ref);
      out = a.engine.nextOutgoing(caughtUp: true, nowMs: clockMs)!;
    });

    test(
      'rejected after a keys.rotate: sent again with the same seq',
      () async {
        await rotateOnB();
        net.post(out.text);
        await read(a);
        final again = a.engine.nextOutgoing(caughtUp: true, nowMs: clockMs)!;
        expect(again.seq, out.seq);
        a.engine.onSendFailed(again.seq);
        await both();
        expect(rows(b, 'SELECT * FROM nodes WHERE kind = 1'), hasLength(300));
        expect(a.hash, b.hash);
        expect(a.engine.pendingPartDeletions(), isEmpty);
      },
    );

    test('in the channel and renumbered by a snapshot: a later keys.rotate '
        'does not delete its block', () async {
      net.post(out.text); // the answer is lost
      a.engine.onSendFailed(out.seq);
      await b.pull();
      final snap = openSnapshotFile(
        sqlite: sqlite3,
        crypto: a.engine.crypto,
        gz: b.engine.buildSnapshot(sqlite3, appVersion: 'test'),
      );
      addTearDown(snap.close);
      a.engine.loadSnapshot(snap);
      await rotate();
      expect(a.engine.pendingPartDeletions(), isEmpty);
      final c = SimDevice(net, 'C', nowMs: () => clockMs);
      addTearDown(c.dispose);
      await read(c);
      expect(c.stopped, isNull);
      expect(rows(c, 'SELECT * FROM nodes WHERE kind = 1'), hasLength(300));
    });
  });
}
