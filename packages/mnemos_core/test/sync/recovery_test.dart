// «Сжать историю» (SYNC-7.4-a/b/c), rotation with re-encryption
// (CRYPTO-4.5-f, SYNC-4.1-e), recovery by captions (SYNC-6.5-b) and the
// integrity check (SYNC-10-a…d). Stage 2c test list: snapshots deleted →
// journal, journal deleted → captions, random parts deleted → warning,
// compaction with an offline device holding unsent operations, a rotation
// interrupted in the middle.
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

  Maintenance m(SimDevice d) => Maintenance(engine: d.engine, channel: net);
  CompactionService comp(SimDevice d) =>
      CompactionService(engine: d.engine, snapshots: d.snapshots);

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

  late Uint8List photos;

  setUp(() async {
    net = SimNet(seed: 21);
    a = SimDevice(net, 'A');
    b = SimDevice(net, 'B');
    await a.run([register(a)]);
    await b.run([register(b)]);
    photos = net.id();
    await a.run([folder(photos, null, 'Фото')]);
    await a.uploadFile(
      'x.jpg',
      patternBytes(3000, 1),
      parent: photos,
      path: 'Фото/x.jpg',
    );
    await a.uploadFile('y.pdf', patternBytes(5000, 2), path: 'y.pdf');
    await a.settle();
    await b.pull();
  });

  tearDown(() {
    net.onDownload = null;
    // SYNC-1-b: compaction, rotation, recovery and integrity never edit a
    // message of the channel in place (own captions after a rotation are
    // the one exception, and they use editCaption).
    expect(net.calls['replaceDocument'] ?? 0, 0);
    for (final d in [a, b, ...extra]) {
      d.dispose();
    }
    extra.clear();
  });

  group('«Сжать историю» (SYNC-7.4-a, SYNC-7.4-b, SYNC-7.4-c)', () {
    test('with an offline device holding unsent operations', () async {
      final c = device('C');
      await c.run([register(c)]);
      await allSeen([a, b, c]);
      // C goes offline with an unsent change.
      final mine = net.id();
      c.enqueue([folder(mine, null, 'с офлайна')]);
      await a.snapshots.publish();
      await a.settle();
      final journalBefore = [
        for (final x in net.messages)
          if (x.text?.startsWith('μj1:') ?? false) x.id,
      ];
      expect(await comp(a).start(), isTrue);
      await a.settle();
      await b.pull();
      expect(comp(a).step, CompactionStep.waiting);
      final upto = a.engine.sql.meta('history_start_msg')! as int;
      await allSeen([a, b]);
      expect(comp(a).devicesCaughtUp, isFalse, reason: 'C is offline');
      expect(await comp(a).finish(), 0);
      // C returns: reads on, sends its change and device.seen.
      await c.settle();
      await allSeen([a, b, c]);
      expect(comp(a).devicesCaughtUp, isTrue);
      expect(await comp(a).finish(), greaterThan(0));
      expect(comp(a).step, CompactionStep.done);
      // Journal before upto is gone; after it stays.
      for (final id in journalBefore) {
        if (id < upto) expect(net.byId(id), isNull);
      }
      expect(net.messages.where((x) => x.text != null && x.id < upto), isEmpty);
      // Only S is left of the snapshots, pinned.
      final snaps = await a.snapshots.findSnapshots(scanAll: true);
      expect(snaps.single.objectId, a.snapshots.compactionSnapshot);
      expect(net.pinned, contains(snaps.single.msgIds.first));
      // Files are not touched by the compaction.
      for (final r in a.engine.sql.select('SELECT part_msg_ids FROM objects')) {
        for (final id in cborDecode(r['part_msg_ids']! as Uint8List)! as List) {
          expect(net.byId(id as int), isNotNull);
        }
      }
      // A new device starts from S and the journal after it.
      final d = device('D');
      expect(await d.join(), isNotNull);
      await a.pull();
      expect(d.hash, a.hash);
      expect(nodeRow(d.engine.sql, mine), isNotNull);
      expect(c.hash, a.hash);
    });

    test('SYNC-7.4-b: a block whose parts lie before upto and whose record '
        'after it is kept, also by a device that joined from a later '
        'snapshot (review C4)', () async {
      await allSeen([a, b]);
      await a.snapshots.publish();
      await a.settle();
      await b.pull();
      // B's big record: the block document goes out first…
      b.enqueue([
        for (var i = 0; i < 400; i++)
          folder(net.id(), null, hexOf(net.bytes(16))),
      ]);
      final out = b.engine.nextOutgoing(caughtUp: true, nowMs: 0)!;
      expect(out.blockPlaintext, isNotNull);
      // A real block caption: the old code deleted such parts by type.
      final blockId = net.id();
      final blockHash = net.bytes(32);
      final caption = Caption(
        objectId: blockId,
        type: ObjectType.journalBlock,
        partIndex: 0,
        partCount: 1,
        size: out.blockPlaintext!.length,
        mtime: 0,
        mime: 'application/octet-stream',
        partHash: blockHash,
        fk: net.bytes(32),
      );
      final blockMsg = net.post(
        null,
        fileName: partFileName(blockId, 0),
        caption: EnvelopeCodec(crypto, b.ring).sealCaption(
          objectId: blockId,
          partIndex: 0,
          plaintext: caption.encode(),
        ),
      );
      final ref = JournalBlockRef(
        objectId: blockId,
        fk: net.bytes(32),
        partMsgIds: [blockMsg],
        partHashes: [blockHash],
        size: out.blockPlaintext!.length,
      );
      net.blocks[hexOf(ref.objectId)] = out.blockPlaintext!;
      b.engine.attachBlock(out.seq, ref);
      // …meanwhile A writes after it and makes S past the block document…
      await a.run([folder(net.id(), null, 'после блока')]);
      await a.pull();
      expect(await comp(a).start(), isTrue);
      await a.settle();
      final upto = a.engine.sql.meta('history_start_msg')! as int;
      expect(blockMsg, lessThan(upto));
      // …and the record itself lands after upto.
      await b.settle();
      final record = net.messages.last.id;
      expect(record, greaterThan(upto));
      // D joins from a snapshot after the record: it never saw the block.
      await a.pull();
      await a.snapshots.publish();
      await a.settle();
      final d = device('D');
      expect(await d.join(), isNotNull);
      await d.run([register(d)]);
      expect(
        d.engine.sql.select('SELECT * FROM journal_blocks'),
        isEmpty,
        reason: 'D joined after the record',
      );
      await allSeen([a, b, d]);
      expect(comp(d).devicesCaughtUp, isTrue);
      await comp(d).finish();
      expect(net.byId(blockMsg), isNotNull, reason: 'record $record uses it');
      // A device joining from S reads the record with its block.
      final e = device('E');
      for (final c in await e.snapshots.findSnapshots(scanAll: true)) {
        if (hexOf(c.objectId) != hexOf(a.snapshots.compactionSnapshot!)) {
          await net.deleteMessages(c.msgIds);
        }
      }
      expect(await e.join(), isNotNull);
      expect(e.stopped, isNull);
      await a.pull();
      expect(e.hash, a.hash);
    });

    test('S that does not read back is not used and nothing is sent '
        '(SYNC-7.4-a)', () async {
      net.onDownload = (id, bytes) {
        bytes[bytes.length - 1] ^= 1;
        return bytes;
      };
      // No checkpoint yet: one is asked for first.
      expect(await comp(a).start(), isFalse);
      await a.settle();
      final before = net.messages.length;
      expect(await comp(a).start(), isFalse);
      net.onDownload = null;
      expect(a.engine.pendingOps(), isEmpty);
      expect(net.messages.length, before, reason: 'S deleted again');
      expect(await comp(a).start(), isTrue);
    });

    test('two real compactions at once: the first in the channel wins, both '
        'devices take its S, the loser\'s snapshot goes, S stays pinned '
        '(SYNC-7.4-b, SYNC-7.4-e; Tele2Drive check 1.2)', () async {
      await allSeen([a, b]);
      await a.snapshots.publish();
      await a.settle();
      await b.pull();
      final both = await Future.wait([comp(a).start(), comp(b).start()]);
      expect(both, [isTrue, isTrue]);
      await a.settle(); // A's history.compact first in the channel
      final lastOfA = net.messages.last.id;
      await b.settle();
      await a.pull();
      final at = a.engine.sql.meta('history_compact_msg');
      expect(b.engine.sql.meta('history_compact_msg'), at);
      final sA = a.snapshots.compactionSnapshot;
      expect(sA, isNotNull);
      expect(b.snapshots.compactionSnapshot, sA, reason: 'both take S_A');
      expect(at! as int, lessThanOrEqualTo(lastOfA), reason: 'A\'s won');
      expect(
        net.messages.where((m) => m.id > lastOfA && m.text != null),
        isNotEmpty,
        reason: 'B\'s history.compact went too (empty)',
      );
      await allSeen([a, b]);
      // B finishes: its own S_B goes, S_A stays and stays pinned.
      expect(await comp(b).finish(), greaterThan(0));
      final snaps = await a.snapshots.findSnapshots(scanAll: true);
      expect(snaps.map((c) => hexOf(c.objectId)), [hexOf(sA!)]);
      expect(net.pinned, contains(snaps.single.msgIds.first));
      await comp(a).finish(); // repeated: harmless
      final c = device('C');
      final used = await c.join();
      expect(used!.objectId, sA);
      expect(c.hash, a.hash);
      expect(b.hash, a.hash);
    });

    test('SYNC-7.4-b: a snapshot built while step 4 waits, at or after '
        'upto, is kept; SYNC-7.4-e: a device that joined from it and does '
        'not know S never unpins S', () async {
      final c = device('C');
      await c.run([register(c)]);
      await allSeen([a, b, c]);
      await a.snapshots.publish();
      await a.settle();
      expect(await comp(a).start(), isTrue);
      await a.settle();
      final upto = a.engine.sql.meta('history_start_msg')! as int;
      final s = a.snapshots.compactionSnapshot!;
      // C is offline for days; meanwhile B works and A makes a snapshot T.
      await b.run([folder(net.id(), null, 'пока C нет')]);
      await a.pull();
      final t = await a.snapshots.publish();
      await a.settle();
      await allSeen([a, b]);
      expect(comp(a).devicesCaughtUp, isFalse);
      await c.settle();
      await allSeen([a, b, c]);
      expect(await comp(a).finish(), greaterThan(0));
      final left = {
        for (final x in await a.snapshots.findSnapshots(scanAll: true))
          hexOf(x.objectId),
      };
      expect(left, {hexOf(s), hexOf(t.objectId)});
      expect(a.snapshots.knownPosition(t.objectId), greaterThanOrEqualTo(upto));
      // D joins from T (the newest): it never applied history.compact and
      // does not know S.
      final d = device('D');
      expect((await d.join())!.objectId, t.objectId);
      expect(d.hash, a.hash);
      expect(d.snapshots.compactionSnapshot, isNull);
      final sMsg =
          a.engine.sql.one(
                'SELECT msg_id FROM channel_snapshots WHERE object_id = ? '
                'AND part_index = 0',
                [s],
              )!['msg_id']!
              as int;
      expect(net.pinned, contains(sMsg));
      await d.run([register(d)]);
      await d.snapshots.publish();
      await d.settle();
      expect(net.pinned, contains(sMsg), reason: 'S stays pinned');
      expect(net.pinned, isNot(contains(t.parts.first.msgId)));
      // A, which knows S, keeps it pinned too.
      await a.pull();
      await a.snapshots.publish();
      expect(net.pinned, contains(sMsg));
    });

    for (final finisher in ['A', 'B']) {
      test('SYNC-7.4-b (adversary #116, 1): S removed by ordinary retention '
          'before its history.compact arrives: nothing is deleted, a new '
          'device still joins (finished by $finisher)', () async {
        await allSeen([a, b]);
        await a.snapshots.publish();
        await a.settle();
        await b.pull();
        // A starts and cannot send for days.
        expect(await comp(a).start(), isTrue);
        final s = a.engine
            .pendingOps()
            .firstWhere((o) => o.type == 'history.compact')
            .id('snapshot_object');
        // B publishes a snapshot a day; S becomes the sixth and goes.
        for (var i = 0; i < 6; i++) {
          await b.run([folder(net.id(), null, 'день $i')]);
          await b.snapshots.publish();
          await b.settle();
          await b.snapshots.enforceRetention();
        }
        expect(
          (await b.snapshots.findSnapshots(scanAll: true))
              .any((c) => hexOf(c.objectId) == hexOf(s)),
          isFalse,
        );
        // A comes back: the record goes, everyone catches up.
        await a.settle();
        await b.pull();
        expect(hexOf(a.snapshots.compactionSnapshot!), hexOf(s));
        await allSeen([a, b]);
        final before = net.messages.length;
        expect(await comp(finisher == 'A' ? a : b).finish(), 0);
        expect(net.messages.length, before, reason: 'nothing deleted');
        final d = device('D');
        await d.join();
        await a.pull();
        expect(d.hash, a.hash);
        expect(d.engine.readOnly, isFalse);
      });
    }

    test('SYNC-7.4-e (adversary #116, 2): S unpinned by a snapshot published '
        'before its history.compact arrived is pinned again', () async {
      await allSeen([a, b]);
      await a.snapshots.publish();
      await a.settle();
      await b.pull();
      final pinnedBefore = Set.of(net.pinned);
      expect(await comp(a).start(), isTrue);
      final sMsg = net.pinned.difference(pinnedBefore).single;
      // B does not know of the compaction yet: its snapshot unpins S.
      await b.pull();
      await b.run([folder(net.id(), null, 'между')]);
      await b.snapshots.publish();
      await b.settle();
      expect(net.pinned, isNot(contains(sMsg)));
      await a.settle();
      await allSeen([a, b]);
      expect(await comp(a).finish(), greaterThan(0));
      expect(net.pinned, contains(sMsg));
      await a.snapshots.publish();
      expect(net.pinned, contains(sMsg));
    });

    test('SYNC-7.4-e (adversary #116, 3): a device that knows S by its id but '
        'never read its message keeps S pinned', () async {
      await allSeen([a, b]);
      await a.snapshots.publish();
      await a.settle();
      await b.pull();
      final pinnedBefore = Set.of(net.pinned);
      expect(await comp(a).start(), isTrue);
      final sMsg = net.pinned.difference(pinnedBefore).single;
      await b.pull();
      await b.run([folder(net.id(), null, 'между')]);
      final t = await b.snapshots.publish();
      await b.settle();
      await a.settle();
      await net.setPinned(sMsg, pinned: true); // as if pinned again
      // C joins from T (newer than S, before the record) and applies the
      // compaction itself: it knows S's id, not its message.
      final c = device('C');
      expect((await c.join())!.objectId, t.objectId);
      await c.run([register(c)]);
      expect(c.snapshots.compactionSnapshot, isNotNull);
      await c.snapshots.publish();
      expect(net.pinned, contains(sMsg));
    });

    test('a device behind S loads S and keeps its pending operations '
        '(SYNC-7.4-c)', () async {
      // E is restored from an old copy: it knows the storage up to here.
      final e = device('E');
      await e.run([register(e)]);
      await allSeen([a, b, e]);
      final mine = net.id();
      e.enqueue([folder(mine, null, 'из старой копии')]);
      // E disappears for long; the user retires it.
      await a.run([m(a).retireOp(e.deviceId)]);
      await b.run([folder(net.id(), null, 'пока E нет')]);
      await a.pull();
      expect(await comp(a).start(), isFalse);
      await a.settle();
      expect(await comp(a).start(), isTrue);
      await a.settle();
      await allSeen([a, b]);
      expect(await comp(a).finish(), greaterThan(0));
      await b.run([folder(net.id(), null, 'после сжатия')]);
      await a.pull();
      // E comes back: the journal it missed is gone. The checkpoint of
      // the compaction record tells; E loads S.
      await e.pull();
      expect(e.stopped?.reason, StopReason.hashMismatch);
      e.snapshots.rejectLoaded();
      final used = await e.join();
      expect(used!.objectId, a.snapshots.compactionSnapshot);
      expect(e.hash, a.hash);
      expect(e.engine.pendingOps(), isNotEmpty, reason: 'kept (7.4-c)');
    });
  });

  group('rotation (CRYPTO-4.5-f, SYNC-4.1-e)', () {
    Future<void> rotate() async {
      net.masters[2] = net.bytes(32);
      a.enqueue([
        op('keys.rotate', {'new_version': 2, 'keys_hash': net.bytes(32)}),
      ]);
      expect(a.push(), isTrue);
      await a.pull();
      a.enterPassword();
      await b.pull();
      b.enterPassword();
      await a.settle();
      await b.settle();
    }

    test('interrupted in the middle and continued on another device', () async {
      for (var i = 0; i < 5; i++) {
        await a.uploadFile('f$i.bin', patternBytes(700 + i, 30 + i));
      }
      await a.settle();
      await b.pull();
      final old = [
        for (final r in a.engine.sql.select(
          'SELECT object_id FROM objects WHERE type = 1 ORDER BY object_id',
        ))
          r['object_id']! as Uint8List,
      ];
      await rotate();
      final ra = Reencryptor(engine: a.engine, channel: net);
      expect(ra.candidates(), hasLength(old.length));
      // A does three objects and stops (app killed after sending).
      expect(await ra.run(limit: 3), 3);
      await a.settle();
      await b.pull();
      expect(b.engine.sql.meta('reencrypt_progress'), old[2]);
      // B continues from the progress mark.
      final rb = Reencryptor(engine: b.engine, channel: net);
      expect(rb.candidates(), old.sublist(3));
      expect(await rb.run(), old.length - 3);
      await b.settle();
      await a.pull();
      expect(ra.candidates(), isEmpty);
      for (final id in old) {
        expect(objectState(a.engine.sql, id), 2, reason: 'old copy to GC');
      }
      // Every file still opens through its new object.
      for (final r in a.engine.sql.select(
        'SELECT o.* FROM nodes n JOIN objects o ON o.object_id = n.object_id '
        'WHERE n.kind = 2 AND n.purged = 0',
      )) {
        expect(
          r['created_at']! as int,
          greaterThan(a.engine.lastRotation()!.$2 - 1),
        );
        final data = await downloadObjectWithRawKey(
          crypto: crypto,
          channel: net,
          fk: r['fk']! as Uint8List,
          objectId: r['object_id']! as Uint8List,
          type: ObjectType.file,
          size: r['size']! as int,
          msgIds: (cborDecode(r['part_msg_ids']! as Uint8List)! as List).cast(),
        );
        expect(data.length, r['size']);
      }
      // Not complete until the compaction and the GC of the old objects.
      var st = ra.status();
      expect(st.reencrypted, isTrue);
      expect(st.complete, isFalse);
      expect(st.oldAwaitingGc, old.length);
      if (!await comp(a).start()) {
        await a.settle(); // the checkpoint it asked for
        expect(await comp(a).start(), isTrue);
      }
      await a.settle();
      await allSeen([a, b]);
      await comp(a).finish();
      net.clock += 31 * day;
      await allSeen([a, b]);
      m(a).noteFreshMessage(date: net.clock, nowSeconds: net.clock);
      await m(a).run(net.clock);
      await a.settle();
      await m(a).runDeletions();
      st = ra.status();
      expect(st.oldAwaitingGc, 0);
      expect(st.complete, isTrue);
      await b.pull();
      expect(a.hash, b.hash);
    });

    test('an enabled mirror holds the rotation open until its mirror.seen '
        'covers the GC of the old copies (SYNC-12.1-c)', () async {
      final mid = net.bytes(16);
      final off = net.bytes(16);
      await a.run([
        MirrorCopier.setOp(
          mirrorId: mid,
          kind: MirrorKinds.disk,
          enabled: true,
        ),
        MirrorCopier.setOp(
          mirrorId: off,
          kind: MirrorKinds.disk,
          enabled: false,
        ),
      ]);
      for (var i = 0; i < 2; i++) {
        await a.uploadFile('m$i.bin', patternBytes(500 + i, 60 + i));
      }
      await a.settle();
      await b.pull();
      await rotate();
      final ra = Reencryptor(engine: a.engine, channel: net);
      await ra.run();
      await a.settle();
      if (!await comp(a).start()) {
        await a.settle();
        expect(await comp(a).start(), isTrue);
      }
      await a.settle();
      await allSeen([a, b]);
      await comp(a).finish();
      net.clock += 31 * day;
      await allSeen([a, b]);
      m(a).noteFreshMessage(date: net.clock, nowSeconds: net.clock);
      await m(a).run(net.clock);
      await a.settle();
      await m(a).runDeletions();
      var st = ra.status();
      expect(st.oldAwaitingGc, 0);
      expect(st.mirrorsWaiting.map(hexOf), [
        hexOf(mid),
      ], reason: 'the disabled mirror is not waited for');
      expect(st.complete, isFalse);

      // The mirror copied up to before the last object.gc: still waiting.
      final lastGc =
          a.engine.sql.one('SELECT max(msg_id) AS m FROM gc_msgs')!['m']!
              as int;
      await a.run([
        KnownOp('mirror.seen', {'mirror_id': mid, 'upto_msg': lastGc - 1}),
      ]);
      expect(ra.status().complete, isFalse);
      await a.run([
        KnownOp('mirror.seen', {
          'mirror_id': mid,
          'upto_msg': a.engine.appliedUpto,
        }),
      ]);
      st = ra.status();
      expect(st.mirrorsWaiting, isEmpty);
      expect(st.complete, isTrue);
      await b.pull();
      // Every device reads the same mirror.seen.
      expect(
        Reencryptor(engine: b.engine, channel: net).status().mirrorsWaiting,
        isEmpty,
      );
    });

    test('own part captions sealed with the old key after the rotation are '
        're-sealed', () async {
      // B uploads a file without having read the rotation yet.
      net.masters[2] = net.bytes(32);
      a.enqueue([
        op('keys.rotate', {'new_version': 2, 'keys_hash': net.bytes(32)}),
      ]);
      expect(a.push(), isTrue);
      final (_, obj) = await b.uploadFile('поздно.jpg', patternBytes(900, 8));
      await b.pull();
      expect(b.stopped?.reason, StopReason.needsPassword);
      a.enterPassword();
      await a.pull();
      b.enterPassword();
      final rb = Reencryptor(engine: b.engine, channel: net);
      expect(rb.partsToReseal(), [for (final p in obj.parts) p.msgId]);
      // Readers that know the rotation reject the old caption.
      FoundCaption? read(SimDevice d) => openPartCaption(
        crypto: crypto,
        keys: d.ring,
        entry: ChannelEntry(
          id: obj.parts.first.msgId,
          date: 0,
          fileName: partFileName(obj.objectId, 0),
          caption: net.byId(obj.parts.first.msgId)!.caption,
        ),
        minKeyVersion: d.engine.minKeyVersionAt(obj.parts.first.msgId),
      );
      expect(read(a), isNull);
      expect(await rb.resealCaptions(), obj.parts.length);
      expect(rb.partsToReseal(), isEmpty);
      expect(read(a), isNotNull);
      expect(read(a)!.keyVersion, 2);
      await b.settle();
      await a.pull();
      expect(a.hash, b.hash);
      expect(objectState(a.engine.sql, obj.objectId), 0);
      // CRYPTO-4.5-g, «старый по загрузке»: the old caption was in the
      // channel; the new one does not hide that from the device that sent it.
      expect(
        rb.candidates(fromStart: true).map(hexOf),
        contains(hexOf(obj.objectId)),
      );
      expect(await rb.run(), greaterThan(0));
      await b.settle();
      expect(objectState(b.engine.sql, obj.objectId), 2);
      expect(rb.status().remaining, 0);
    });

    Future<void> rotateTo(int v) async {
      net.masters[v] = net.bytes(32);
      a.enqueue([
        op('keys.rotate', {'new_version': v, 'keys_hash': net.bytes(32)}),
      ]);
      expect(a.push(), isTrue);
      await a.pull();
      a.enterPassword();
      await b.pull();
      b.enterPassword();
      await a.settle();
      await b.settle();
    }

    List<Uint8List> liveObjects(SimDevice d) => [
      for (final r in d.engine.sql.select(
        'SELECT object_id FROM objects WHERE type = 1 AND state = 0 '
        'ORDER BY object_id',
      ))
        r['object_id']! as Uint8List,
    ];

    test('a second rotation re-encrypts everything again, not only objects '
        'above the old cursor', () async {
      await rotateTo(2);
      final ra = Reencryptor(engine: a.engine, channel: net);
      await ra.run();
      await a.settle();
      expect(a.engine.sql.meta('reencrypt_progress'), isNotNull);
      net.clock += 10;
      await rotateTo(3);
      // Every live file now has a v2-era key: all are candidates again.
      expect(ra.candidates(), liveObjects(a));
      final rb = Reencryptor(engine: b.engine, channel: net);
      expect(rb.candidates(), liveObjects(b));
      await ra.run();
      await a.settle();
      expect(ra.status().remaining, 0);
      await b.pull();
      expect(a.hash, b.hash);
    });

    test(
      'an object that fails is not stepped over by the progress mark',
      () async {
        for (var i = 0; i < 4; i++) {
          await a.uploadFile('g$i.bin', patternBytes(300 + i, 50 + i));
        }
        await a.settle();
        final objs = liveObjects(a);
        await rotateTo(2);
        // The second object cannot be read right now.
        final bad = a.engine.sql.one(
          'SELECT part_msg_ids FROM objects WHERE object_id = ?',
          [objs[1]],
        )!;
        final badMsg =
            (cborDecode(bad['part_msg_ids']! as Uint8List)! as List).first
                as int;
        net.onDownload = (id, bytes) =>
            id == badMsg ? (bytes..[100] ^= 1) : bytes;
        final ra = Reencryptor(engine: a.engine, channel: net);
        expect(await ra.run(), objs.length - 1);
        await a.settle();
        expect(a.engine.sql.meta('reencrypt_progress'), objs[0]);
        expect(ra.status().remaining, 1);
        expect(ra.status().complete, isFalse);
        // Another device sees it as still to do.
        await b.pull();
        expect(Reencryptor(engine: b.engine, channel: net).candidates(), [
          objs[1],
        ]);
        net.onDownload = null;
        expect(await ra.run(), 1);
        await a.settle();
        expect(ra.status().remaining, 0);
      },
    );

    test('an old object that is live again below the progress mark is '
        'counted and re-encrypted: a reference queued by another device '
        'before the rotation lands after its object.reencrypt (CRYPTO-4.5-c '
        'items 4 and 6; adversary of PR #136, B1)', () async {
      for (var i = 0; i < 3; i++) {
        await a.uploadFile('h$i.bin', patternBytes(300 + i, 70 + i));
      }
      await a.settle();
      await b.pull();
      final objs = liveObjects(a);
      final x = objs[0];
      // B dedups a new file against X and is away with the operation.
      final again = net.id();
      b.enqueue([fileNode(again, null, 'again.bin', x)]);

      net.masters[2] = net.bytes(32);
      a.enqueue([
        op('keys.rotate', {'new_version': 2, 'keys_hash': net.bytes(32)}),
      ]);
      expect(a.push(), isTrue);
      await a.pull();
      a.enterPassword();
      await a.settle();
      final ra = Reencryptor(engine: a.engine, channel: net);
      expect(await ra.run(), objs.length);
      await a.settle();
      expect(a.engine.sql.meta('reencrypt_progress'), objs.last);
      expect(objectState(a.engine.sql, x), 2);
      expect(ra.status().remaining, 0);

      // B comes back, enters the password and sends what it had queued.
      await b.pull();
      b.enterPassword();
      await b.settle();
      await a.settle();
      expect(a.stopped ?? b.stopped, isNull);
      expect(objectState(a.engine.sql, x), 0, reason: 'referenced again');
      expect(ra.candidates(), isEmpty, reason: 'below the cursor');
      expect(ra.candidates(fromStart: true), [x]);
      expect(ra.status().remaining, 1);
      expect(ra.status().reencrypted, isFalse);
      expect(ra.status().complete, isFalse);
      // Another device sees it the same way.
      expect(Reencryptor(engine: b.engine, channel: net).status().remaining, 1);

      expect(await ra.run(), 1);
      await a.settle();
      await b.pull();
      expect(a.hash, b.hash);
      expect(objectState(a.engine.sql, x), 2);
      final moved =
          a.engine.sql.one('SELECT object_id FROM nodes WHERE node_id = ?', [
                again,
              ])!['object_id']!
              as Uint8List;
      expect(moved, isNot(x));
      expect(objectState(a.engine.sql, moved), 0);
      expect(ra.status().remaining, 0);
      expect(
        a.engine.sql.meta('reencrypt_progress'),
        objs.last,
        reason: 'the cursor does not move back',
      );
      expect(await ra.run(), 0);
    });
  });

  group('recovery', () {
    test(
      'all snapshots deleted: the journal from the start (SYNC-6.5-a)',
      () async {
        await a.snapshots.publish();
        await a.settle();
        for (final s in await a.snapshots.findSnapshots(scanAll: true)) {
          await net.deleteMessages(s.msgIds);
        }
        final c = device('C');
        expect(await c.join(), isNull);
        expect(c.hash, a.hash);
      },
    );

    test(
      'journal deleted: files come back from the captions (SYNC-6.5-b)',
      () async {
        final ids = [
          for (final x in net.messages)
            if (x.text != null) x.id,
        ];
        for (var i = 0; i < ids.length; i += 100) {
          await net.deleteMessages(
            ids.sublist(i, i + 100 < ids.length ? i + 100 : ids.length),
          );
        }
        // A file whose path was too long: «Восстановленные».
        await uploadObject(
          crypto: crypto,
          keys: a.ring,
          channel: net,
          type: ObjectType.file,
          data: patternBytes(10, 9),
          mime: 'text/plain',
          mtimeMs: 5000,
          path: '${'очень-длинная-папка/' * 60}z.txt',
        );
        final e = device('E');
        e.enqueue([register(e)]);
        final n = await Recovery(engine: e.engine, channel: net).fromCaptions();
        expect(n, 3);
        await e.settle();
        final live = liveNodes(e.engine.sql);
        expect(live.keys, containsAll(['Фото', 'x.jpg', 'y.pdf', 'z.txt']));
        final rec = live[recoveredFolderName]!;
        expect(live['z.txt']!['parent_id'], rec['node_id']);
        expect(live['x.jpg']!['parent_id'], live['Фото']!['node_id']);
        expect(live['y.pdf']!['parent_id'], isNull);
        expect(live['z.txt']!['modified_at'], 5000);
        // Another device converges on the result through the journal.
        final f = device('F');
        await f.pull();
        expect(f.hash, e.hash);
        // Files open with the recovered keys.
        final o = e.engine.sql.one(
          'SELECT * FROM objects WHERE object_id = ?',
          [live['y.pdf']!['object_id']],
        )!;
        final data = await downloadObjectWithRawKey(
          crypto: crypto,
          channel: net,
          fk: o['fk']! as Uint8List,
          objectId: o['object_id']! as Uint8List,
          type: ObjectType.file,
          size: o['size']! as int,
          msgIds: (cborDecode(o['part_msg_ids']! as Uint8List)! as List).cast(),
        );
        expect(data, patternBytes(5000, 2));
      },
    );
  });

  group('integrity (SYNC-10-a, SYNC-10-b, SYNC-10-c, SYNC-10-d)', () {
    IntegrityChecker ic(SimDevice d) =>
        IntegrityChecker(engine: d.engine, channel: net);

    test('random parts deleted: a local warning, hashes stay equal', () async {
      final x = liveNodes(a.engine.sql)['x.jpg']!['object_id']! as Uint8List;
      final row = a.engine.sql.one(
        'SELECT part_msg_ids FROM objects WHERE object_id = ?',
        [x],
      )!;
      final parts = (cborDecode(row['part_msg_ids']! as Uint8List)! as List)
          .cast<int>();
      await net.deleteMessages([parts.first]);
      var pauses = 0;
      expect(
        await ic(a)
            .checkParts(nowSeconds: net.clock, pause: () async => pauses++),
        isTrue,
      );
      expect(pauses, greaterThan(0));
      expect(ic(a).damaged(), [x]);
      expect(ic(b).damaged(), isEmpty, reason: 'B has not checked yet');
      // The mark is local: state_hash of A and B stay equal (option A).
      expect(a.hash, b.hash);
      await b.run([folder(net.id(), null, 'после проверки')]);
      await a.settle();
      expect(a.engine.readOnly, isFalse);
      expect(a.hash, b.hash);
      final rep = await ic(a)
          .scan(nowSeconds: net.clock, channelTopMsgId: net.top);
      expect(rep.damaged, 1);
    });

    test('resumes after an interruption', () async {
      for (var i = 0; i < 4; i++) {
        await a.uploadFile('k$i', patternBytes(10, i));
      }
      await a.settle();
      expect(await ic(a).checkParts(nowSeconds: 0, maxRequests: 0), isFalse);
      expect(await ic(a).checkParts(nowSeconds: 0), isTrue);
      expect(a.engine.sql.local('integrity_cursor'), isNull);
    });

    test('orphans are adopted after 24 hours, own uploads are not', () async {
      final orphan = await uploadObject(
        crypto: crypto,
        keys: a.ring,
        channel: net,
        type: ObjectType.file,
        data: patternBytes(77, 3),
        mime: 'image/jpeg',
        mtimeMs: 1,
        path: 'Фото/сирота.jpg',
      );
      // B's own upload, object.add not sent yet.
      final (_, mine) = await b.uploadFile('моё.jpg', patternBytes(66, 4));
      var rep = await ic(a)
          .scan(nowSeconds: net.clock, channelTopMsgId: net.top);
      expect(rep.adopted, 0, reason: 'younger than 24 hours');
      net.clock += day + 1;
      expect(
        (await ic(
          b,
        ).scan(nowSeconds: net.clock, channelTopMsgId: net.top)).adopted,
        1,
        reason: 'B adopts the orphan, not its own upload',
      );
      expect(
        b.engine.pendingOps().where(
          (o) =>
              o.type == 'object.add' &&
              hexOf(o.id('object_id')) == hexOf(mine.objectId),
        ),
        hasLength(1),
      );
      await b.settle();
      await a.pull();
      final adopted = a.engine.sql.one(
        'SELECT n.name, n.parent_id FROM nodes n WHERE n.object_id = ?',
        [orphan.objectId],
      )!;
      expect(adopted['name'], 'сирота.jpg');
      expect(adopted['parent_id'], photos, reason: 'existing folder reused');
      rep = await ic(a).scan(nowSeconds: net.clock, channelTopMsgId: net.top);
      expect(rep.adopted, 0);
      expect(a.hash, b.hash);
    });

    test(
      'leftover parts of collected objects and stale keys.bin copies',
      () async {
        final y = liveNodes(a.engine.sql)['y.pdf']!;
        final obj = y['object_id']! as Uint8List;
        await a.run([
          op('node.purge', {'node_id': y['node_id']}),
        ]);
        net.clock += 31 * day;
        await allSeen([a, b]);
        // B collects it and "crashes" before deleting the parts.
        m(b).noteFreshMessage(date: net.clock, nowSeconds: net.clock);
        await m(b).run(net.clock);
        await b.settle();
        b.engine.sql.exec('DELETE FROM part_deletions');
        await a.pull();
        expect(objectState(a.engine.sql, obj), 3);
        // keys.bin copies: an old one and the announced, pinned one.
        final oldKeys = net.bytes(300), newKeys = net.bytes(300);
        final oldId = await net.sendDocument(keysDocumentName, oldKeys);
        final newId = await net.sendDocument(keysDocumentName, newKeys);
        await a.run([
          op('keys.update', {
            'key_version': 1,
            'keys_hash': keysFileHash(crypto, newKeys),
          }),
        ]);
        // Not pinned yet: nothing is deleted.
        var rep = await ic(a)
            .scan(nowSeconds: net.clock, channelTopMsgId: net.top);
        expect(rep.staleKeys, 0);
        expect(rep.keysPinned, isFalse);
        expect(rep.leftoverParts, greaterThan(0));
        await m(a).runDeletions();
        final parts =
            (cborDecode(
                      a.engine.sql.one(
                            'SELECT part_msg_ids FROM objects WHERE object_id = ?',
                            [obj],
                          )!['part_msg_ids']!
                          as Uint8List,
                    )!
                    as List)
                .cast<int>();
        for (final p in parts) {
          expect(net.byId(p), isNull);
        }
        await net.setPinned(newId, pinned: true);
        rep = await ic(a).scan(nowSeconds: net.clock, channelTopMsgId: net.top);
        expect(rep.staleKeys, 1);
        expect(rep.keysPinned, isTrue);
        expect(net.byId(oldId), isNull);
        expect(net.byId(newId), isNotNull);
      },
    );

    test(
      'a lagging device never deletes a newer keys.bin (SYNC-10-d)',
      () async {
        final first = net.bytes(300);
        final firstId = await net.sendDocument(keysDocumentName, first);
        await net.setPinned(firstId, pinned: true);
        await a.run([
          op('keys.update', {
            'key_version': 1,
            'keys_hash': keysFileHash(crypto, first),
          }),
        ]);
        await b.pull();
        // A changes the password: new keys.bin pinned, old still pinned, its
        // keys.update not read by B yet.
        final second = net.bytes(300);
        final secondId = await net.sendDocument(keysDocumentName, second);
        await net.setPinned(secondId, pinned: true);
        a.enqueue([
          op('keys.update', {
            'key_version': 1,
            'keys_hash': keysFileHash(crypto, second),
          }),
        ]);
        await a.pull(); // its own keys.bin documents
        expect(a.push(), isTrue);
        final rep = await ic(b)
            .scan(nowSeconds: net.clock, channelTopMsgId: net.top);
        expect(rep.staleKeys, 0);
        expect(net.byId(secondId), isNotNull);
        // Once B applied it, the old copy goes.
        await b.pull();
        await ic(b).scan(nowSeconds: net.clock, channelTopMsgId: net.top);
        expect(net.byId(firstId), isNull);
        expect(net.byId(secondId), isNotNull);
      },
    );

    test('a device that joined after a compaction still collects garbage '
        'whose deletion message is gone, and does not know S', () async {
      final y = liveNodes(a.engine.sql)['y.pdf']!;
      final obj = y['object_id']! as Uint8List;
      await a.run([
        op('node.purge', {'node_id': y['node_id']}),
      ]);
      if (!await comp(a).start()) {
        await a.settle();
        expect(await comp(a).start(), isTrue);
      }
      await a.settle();
      await allSeen([a, b]);
      expect(await comp(a).finish(), greaterThan(0));
      // A newer snapshot: C starts from it, after the compaction record.
      await a.snapshots.publish();
      await a.settle();
      final c = device('C');
      expect(await c.join(), isNotNull);
      await c.run([register(c)]);
      expect(
        c.snapshots.compactionSnapshot,
        isNull,
        reason: 'not applied here',
      );
      net.clock += 31 * day;
      await allSeen([a, b, c]);
      m(c).noteFreshMessage(date: net.clock, nowSeconds: net.clock);
      expect(await m(c).gcCandidates(net.clock), [obj]);
      // C cannot tell S: its finish deletes no snapshot.
      final before = await c.snapshots.findSnapshots(scanAll: true);
      await comp(c).finish();
      expect(
        await c.snapshots.findSnapshots(scanAll: true),
        hasLength(before.length),
      );
    });
  });
}
