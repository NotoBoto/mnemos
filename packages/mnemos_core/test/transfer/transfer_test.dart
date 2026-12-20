// Transfer queues (docs/ARCHITECTURE.md 4, INDEX_SYNC_SPEC.md 3.2, 4.3):
// streaming upload (SYNC-4.3-a), one pass for cid and encryption
// (SYNC-4.3-c), deduplication with a re-check (SYNC-4.3-b), resuming after
// a restart (SYNC-4.3-d), priorities, FLOOD_WAIT for the whole account,
// network type and traffic.
import 'dart:async';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

/// A source that counts how often it is read.
final class CountingSource extends MemorySource {
  CountingSource(super.bytes);
  int opens = 0;
  @override
  Stream<List<int>> open([int offset = 0]) {
    opens++;
    return super.open(offset);
  }
}

/// A channel that keeps every part attempt that reached the server, even
/// when the send is then reported failed (SYNC-4.3-e).
final class TapNet extends SimNet {
  TapNet({super.seed});
  final List<(String, Uint8List)> attempts = [];

  @override
  Future<SentMessage> sendPart(
    String fileName,
    int length,
    Stream<List<int>> bytes, {
    required Future<String> Function() caption,
  }) {
    final b = BytesBuilder();
    final tapped = bytes.map((x) {
      b.add(x);
      return x;
    });
    Stream<List<int>> recorded() async* {
      try {
        yield* tapped;
      } finally {
        // Also a send cut off in the middle: those bytes may have arrived.
        attempts.add((fileName, b.toBytes()));
      }
    }

    return super.sendPart(fileName, length, recorded(), caption: caption);
  }
}

void main() {
  setUpAll(initCrypto);

  late SimNet net;
  late SimDevice a, b;
  late Map<String, LocalSource> files;
  late Map<String, MemorySink> sinks;
  var clockMs = 0;

  setUp(() async {
    net = SimNet(seed: 21);
    a = SimDevice(net, 'A');
    b = SimDevice(net, 'B');
    await a.run([register(a)]);
    await b.run([register(b)]);
    await a.pull();
    files = {};
    sinks = {};
    clockMs = 1765700000000;
  });

  tearDown(() {
    a.dispose();
    b.dispose();
  });

  TransferScheduler scheduler({
    TransferPolicy? policy,
    List<Duration>? slept,
  }) => TransferScheduler(
    policy: policy ?? const TransferPolicy(),
    nowMs: () => clockMs,
    sleep: (d) async {
      slept?.add(d);
      clockMs += d.inMilliseconds;
    },
  );

  FileTransfers transfers(SimDevice d, {TransferScheduler? s}) => FileTransfers(
    engine: d.engine,
    backend: net,
    scheduler: s ?? scheduler(),
    sources: (k) => files[k],
    sinks: (k, {required resumeAt}) async =>
        sinks.putIfAbsent(k, MemorySink.new),
    nowMs: () => clockMs,
  );

  Uint8List file(int n, [int seed = 1]) => patternBytes(n, seed);

  Future<UploadResult> upload(
    SimDevice d,
    String key,
    Uint8List data, {
    String? name,
  }) async {
    files[key] = files[key] ?? CountingSource(data);
    final t = transfers(d);
    final id = t.enqueueUpload(assetKey: key, name: name ?? key);
    final r = await t.runUpload(id);
    await d.settle();
    return r!;
  }

  Map<String, Object?> objectRow(SimDevice d, Uint8List id) => Map.of(
    d.engine.sql.one('SELECT * FROM objects WHERE object_id = ?', [id])!,
  );

  test('upload streams parts with real part hashes in captions, another '
      'device downloads the same bytes (SYNC-4.3-a)', () async {
    final data = file(3 * 1024 * 1024 + 17);
    final r = await upload(a, 'f1', data, name: 'photo.jpg');
    expect(r.deduplicated, isFalse);
    final o = objectRow(a, r.objectId);
    expect(o['state'], 0);
    expect(o['cid'], isNotNull);
    expect(o['cid'], await contentId(crypto, a.ring, Stream.value(data)));
    // The caption of the part opens and holds the hash of its own bytes.
    final msgIds = (cborDecode(o['part_msg_ids']! as Uint8List)! as List)
        .cast<int>();
    final hashes = (cborDecode(o['part_hashes']! as Uint8List)! as List)
        .cast<Uint8List>();
    final entry = (await net.getMessages(msgIds)).single!;
    final cap = openPartCaption(crypto: crypto, keys: a.ring, entry: entry)!;
    expect(cap.caption.partHash, hashes.single);
    expect(partHash(crypto, net.documents[msgIds.single]!), hashes.single);
    expect(cap.caption.path, 'photo.jpg');
    // Own part recorded as soon as it was sent (orphan adoption skips it).
    expect(
      a.engine.sql.exists('SELECT 1 FROM own_parts WHERE msg_id = ?', [
        msgIds.single,
      ]),
      isTrue,
    );

    await b.pull();
    final tb = transfers(b);
    final id = tb.enqueueDownload(nodeId: r.nodeId, destKey: 'out');
    expect(await tb.runDownload(id), isTrue);
    expect(sinks['out']!.finished, isTrue);
    expect(Uint8List.fromList(sinks['out']!.bytes), data);
    expect(tb.pendingDownloads(), isEmpty);
  });

  test('one pass for cid and encryption unless a live object of the same '
      'size exists; dedup refers to the live object (SYNC-4.3-c, '
      'SYNC-4.3-b)', () async {
    final data = file(200000, 3);
    await upload(a, 'x', data);
    expect((files['x']! as CountingSource).opens, 1); // one pass

    // Same size, other content: cid first (second pass), then upload.
    final other = file(200000, 4);
    final r2 = await upload(a, 'y', other);
    expect(r2.deduplicated, isFalse);
    expect((files['y']! as CountingSource).opens, 2);

    // Same content on another device: no upload at all.
    await b.pull();
    final sendsBefore = net.calls['sendPart'] ?? 0;
    final r3 = await upload(b, 'z', Uint8List.fromList(data), name: 'copy');
    expect(r3.deduplicated, isTrue);
    expect(net.calls['sendPart'] ?? 0, sendsBefore);
    final first = liveNodes(b.engine.sql)['x']!;
    expect(liveNodes(b.engine.sql)['copy']!['object_id'], first['object_id']);
  });

  test('a dedup reference that lost the race with GC is uploaded again '
      '(SYNC-4.3-b)', () async {
    final data = file(70000, 5);
    final r = await upload(a, 'p', data);
    // The object is lost (state 3) while the node still refers to it.
    a.engine.sql.exec('UPDATE objects SET state = 3 WHERE object_id = ?', [
      r.objectId,
    ]);
    // Re-uploads are backup work: they wait for an unmetered network.
    final t = transfers(a, s: scheduler()..setNetwork(NetworkType.wifi));
    final ids = t.requeueLost();
    expect(ids, hasLength(1));
    expect(t.requeueLost(), isEmpty); // not twice
    final r2 = await t.runUpload(ids.single);
    expect(r2!.deduplicated, isFalse); // no live object to refer to
    await a.settle();
    expect(nodeRow(a.engine.sql, r.nodeId)!['object_id'], r2.objectId);
  });

  test('an upload that failed goes on after a restart with the same object '
      '(SYNC-4.3-d)', () async {
    final data = file(1500000, 6);
    files['big'] = CountingSource(data);
    final s = scheduler(policy: const TransferPolicy(networkRetries: 1));
    final t = transfers(a, s: s);
    final id = t.enqueueUpload(assetKey: 'big', name: 'big.bin');
    net.injectFailure(const NetworkError(), op: 'sendPart', times: 2);
    await expectLater(t.runUpload(id), throwsA(isA<NetworkError>()));
    final item1 = t.list().single;
    expect(item1.upload, isTrue);
    // "Restart": a new FileTransfers over the same database.
    final t2 = transfers(a);
    final r = await t2.runUpload(id);
    expect(r, isNotNull);
    await a.settle();
    expect(liveNodes(a.engine.sql)['big.bin'], isNotNull);
    expect(t2.list(), isEmpty);
  });

  test('a changed source starts a new object (SYNC-4.3-d)', () async {
    final src = CountingSource(file(100000, 7));
    files['c'] = src;
    final t = transfers(a);
    final id = t.enqueueUpload(assetKey: 'c', name: 'c.bin');
    net.injectFailure(const ChannelError(400, 'X'), op: 'sendPart');
    await expectLater(t.runUpload(id), throwsA(isA<ChannelError>()));
    src.bytes = file(120000, 8); // edited meanwhile
    final r = await t.runUpload(id);
    await a.settle();
    final o = objectRow(a, r!.objectId);
    expect(o['size'], 120000);
  });

  test('SYNC-4.3-e: a part that reached the server is never encrypted again '
      'over a changed file with the same key and nonces (review B1)', () async {
    final tap = TapNet(seed: 22);
    final d = SimDevice(tap, 'T');
    await d.run([register(d)]);
    final src = CountingSource(file(300000, 9));
    files['db'] = src;
    FileTransfers mk() => FileTransfers(
      engine: d.engine,
      backend: tap,
      scheduler: scheduler(),
      sources: (k) => files[k],
      sinks: (k, {required resumeAt}) async =>
          sinks.putIfAbsent(k, MemorySink.new),
      nowMs: () => clockMs,
    );
    final t = mk();
    final id = t.enqueueUpload(assetKey: 'db', name: 'db.sqlite');
    // The part is streamed to the server, then the send fails for good.
    tap.injectFailure(const ChannelError(400, 'X'), op: 'sendPart');
    await expectLater(t.runUpload(id), throwsA(isA<ChannelError>()));
    expect(tap.attempts, hasLength(1));
    // Edited in place, same size (a database, a VM image).
    src.bytes = file(300000, 10);
    final r = await mk().runUpload(id);
    await d.settle();
    expect(tap.attempts, hasLength(2));
    final (n1, c1) = tap.attempts[0];
    final (n2, c2) = tap.attempts[1];
    // Same object header (object_id, nonce_prefix) ⇒ same bytes.
    final h1 = c1.sublist(0, ObjectFormat.objectHeaderSize);
    final h2 = c2.sublist(0, ObjectFormat.objectHeaderSize);
    if (hexOf(h1) == hexOf(h2)) {
      expect(c2, c1, reason: 'same key and nonces over other plaintext');
    }
    expect(n2, isNot(n1), reason: 'a changed file is a new object');
    expect(hexOf(r!.objectId), isNot(n1.split('.').first));
    d.dispose();
  });

  test('SYNC-4.3-e: a file that changes during the resend, after the check, '
      'is caught block by block before encryption (review H1)', () async {
    final tap = TapNet(seed: 24);
    final d = SimDevice(tap, 'T');
    await d.run([register(d)]);
    final src = _SwitchingSource(file(300000, 12), file(300000, 13), at: 3);
    files['log'] = src;
    FileTransfers mk() => FileTransfers(
      engine: d.engine,
      backend: tap,
      scheduler: scheduler(),
      sources: (k) => files[k],
      sinks: (k, {required resumeAt}) async =>
          sinks.putIfAbsent(k, MemorySink.new),
      nowMs: () => clockMs,
    );
    final id = mk().enqueueUpload(assetKey: 'log', name: 'app.log');
    tap.injectFailure(const ChannelError(400, 'X'), op: 'sendPart');
    await expectLater(mk().runUpload(id), throwsA(isA<ChannelError>()));
    // Open 2 is the check (still the old bytes), open 3 the resend.
    try {
      await mk().runUpload(id);
    } on Object {
      // The aborted resend may surface as an error; a later run goes on.
    }
    await mk().runUpload(id);
    await d.settle();
    expect(src.opens, greaterThanOrEqualTo(3));
    // No two attempts with the same object header carry other bytes.
    final h = ObjectFormat.objectHeaderSize;
    for (final (n1, c1) in tap.attempts) {
      for (final (n2, c2) in tap.attempts) {
        if (n1 != n2 || c1.length < h || c2.length < h) continue;
        final k = c1.length < c2.length ? c1.length : c2.length;
        expect(
          hexOf(c1.sublist(0, k)) == hexOf(c2.sublist(0, k)),
          isTrue,
          reason: 'same key and nonces over other plaintext',
        );
      }
    }
    d.dispose();
  });

  test(
    'SYNC-4.3-e: an unchanged file resends the in-flight part as is',
    () async {
      final tap = TapNet(seed: 23);
      final d = SimDevice(tap, 'T');
      await d.run([register(d)]);
      files['same'] = CountingSource(file(200000, 11));
      FileTransfers mk() => FileTransfers(
        engine: d.engine,
        backend: tap,
        scheduler: scheduler(),
        sources: (k) => files[k],
        sinks: (k, {required resumeAt}) async =>
            sinks.putIfAbsent(k, MemorySink.new),
        nowMs: () => clockMs,
      );
      final t = mk();
      final id = t.enqueueUpload(assetKey: 'same', name: 'same.bin');
      tap.injectFailure(const ChannelError(400, 'X'), op: 'sendPart');
      await expectLater(t.runUpload(id), throwsA(isA<ChannelError>()));
      await mk().runUpload(id);
      await d.settle();
      expect(tap.attempts, hasLength(2));
      expect(tap.attempts[1].$1, tap.attempts[0].$1);
      expect(tap.attempts[1].$2, tap.attempts[0].$2);
      d.dispose();
    },
  );

  test('a download goes on from the first segment not written', () async {
    final data = file(3 * 1024 * 1024 + 5, 9);
    final r = await upload(a, 'd', data);
    await b.pull();
    final s = scheduler(policy: const TransferPolicy(networkRetries: 0));
    final tb = transfers(b, s: s);
    final id = tb.enqueueDownload(nodeId: r.nodeId, destKey: 'dl');
    var reads = 0;
    net.onDownload = (msg, bytes) {
      if (++reads == 4) throw const NetworkError('dropped');
      return bytes;
    };
    await expectLater(tb.runDownload(id), throwsA(isA<NetworkError>()));
    final written = tb.list().single.done;
    expect(written, greaterThan(0));
    expect(written % (1024 * 1024), 0);
    net.onDownload = null;
    expect(await transfers(b).runDownload(id), isTrue);
    expect(Uint8List.fromList(sinks['dl']!.bytes), data);
  });

  group('CRYPTO-5.3-c: a twin part is caught on a whole download (review '
      'B2)', () {
    /// Replaces the only part of [r]'s object with a twin: the same header
    /// and FK, other content, so every segment still opens.
    Future<void> swapForTwin(UploadResult r, int size) async {
      final o = objectRow(a, r.objectId);
      final msg = (cborDecode(o['part_msg_ids']! as Uint8List)! as List)
          .cast<int>()
          .single;
      final h = ObjectHeader.decode(
        Uint8List.sublistView(
          net.documents[msg]!,
          0,
          ObjectFormat.objectHeaderSize,
        ),
      );
      final fk = crypto.secureCopy(Uint8List.fromList(o['fk']! as Uint8List));
      addTearDown(fk.dispose);
      final b = BytesBuilder();
      await for (final c in ObjectEncryptor(crypto).encrypt(
        fk: fk,
        header: h,
        dataLength: size,
        data: Stream.value(file(size, 77)),
      )) {
        b.add(c.bytes);
      }
      final twin = b.takeBytes();
      expect(twin.length, net.documents[msg]!.length);
      net.documents[msg] = twin;
    }

    test('from the start', () async {
      const size = 200000;
      final r = await upload(a, 't', file(size, 5));
      await swapForTwin(r, size);
      await b.pull();
      final tb = transfers(b);
      final id = tb.enqueueDownload(nodeId: r.nodeId, destKey: 'tw');
      await expectLater(tb.runDownload(id), throwsA(isA<IntegrityException>()));
      expect(sinks['tw']!.finished, isFalse);
    });

    test('resumed in the middle of the part: the bytes before it are read '
        'again for the hash', () async {
      final size = 3 * 1024 * 1024 + 5;
      final r = await upload(a, 't', file(size, 6));
      await b.pull();
      final s = scheduler(policy: const TransferPolicy(networkRetries: 0));
      final id = transfers(
        b,
        s: s,
      ).enqueueDownload(nodeId: r.nodeId, destKey: 'tw');
      var reads = 0;
      net.onDownload = (msg, bytes) {
        if (++reads == 4) throw const NetworkError('dropped');
        return bytes;
      };
      await expectLater(
        transfers(b, s: s).runDownload(id),
        throwsA(isA<NetworkError>()),
      );
      net.onDownload = null;
      expect(transfers(b).list().single.done, greaterThan(0));
      await swapForTwin(r, size);
      await expectLater(
        transfers(b).runDownload(id),
        throwsA(isA<IntegrityException>()),
      );
      expect(sinks['tw']!.finished, isFalse);
    });
  });

  test('priorities: interactive before backup before maintenance', () async {
    final s = scheduler(policy: const TransferPolicy(maxParallel: 1))
      ..setNetwork(NetworkType.wifi);
    final order = <String>[];
    final gate = Completer<void>();
    final first = s.run(TransferPriority.maintenance, () => gate.future);
    final fs = [
      s.run(TransferPriority.maintenance, () async => order.add('m')),
      s.run(TransferPriority.backup, () async => order.add('b1')),
      s.run(TransferPriority.interactive, () async => order.add('i')),
      s.run(TransferPriority.backup, () async => order.add('b2')),
    ];
    gate.complete();
    await first;
    await Future.wait(fs);
    expect(order, ['i', 'b1', 'b2', 'm']);
  });

  test('backup waits for Wi-Fi; interactive goes on mobile', () async {
    final s = scheduler()..setNetwork(NetworkType.mobile);
    var backupRan = false, interactiveRan = false;
    final bf = s.run(TransferPriority.backup, () async => backupRan = true);
    await s.run(
      TransferPriority.interactive,
      () async => interactiveRan = true,
    );
    await Future<void>.delayed(Duration.zero);
    expect(interactiveRan, isTrue);
    expect(backupRan, isFalse);
    s.setNetwork(NetworkType.wifi);
    await bf;
    expect(backupRan, isTrue);
  });

  test('FLOOD_WAIT pauses every transfer of the account', () async {
    final slept = <Duration>[];
    final s = scheduler(slept: slept);
    var calls = 0;
    final r1 = await s.request(() async {
      if (calls++ == 0) throw const FloodWait(30);
      return 'ok';
    });
    expect(r1, 'ok');
    expect(slept.single, const Duration(seconds: 30));
    // Another task right after a new flood wait waits for the same pause.
    slept.clear();
    var c2 = 0;
    final f = s.request(() async {
      if (c2++ == 0) throw const FloodWait(10);
      return 1;
    });
    await f;
    final other = await s.request(() async => 2);
    expect(other, 2);
    expect(s.floodWaits, 2);
    expect(slept.first, const Duration(seconds: 10));
  });

  test('SYNC-13-f: a pause of a day (86 400 s) is kept whole: no request '
      'goes before it ends', () async {
    final slept = <Duration>[];
    final s = scheduler(slept: slept);
    final callsAt = <int>[];
    final start = clockMs;
    final r = await s.request(() async {
      callsAt.add(clockMs);
      if (callsAt.length == 1) throw const FloodWait(86400);
      return 'ok';
    });
    expect(r, 'ok');
    expect(slept, [const Duration(seconds: 86400)]);
    expect(callsAt, [start, start + 86400 * 1000]);
    expect(s.floodToMap(), {'u': start + 86400 * 1000, 'n': 86400});
  });

  test('SYNC-13-f: the pause is reported before the wait and restored by a '
      'new scheduler; the rest never exceeds the wait (a clock set back); '
      'damaged data is no pause', () async {
    Map<String, Object?>? stored;
    var waitedBeforeStore = false;
    late final TransferScheduler s2;
    s2 = TransferScheduler(
      nowMs: () => clockMs,
      sleep: (d) async {
        if (stored == null) waitedBeforeStore = true;
        clockMs += d.inMilliseconds;
      },
    )..onFlood = () => stored = s2.floodToMap();
    var calls = 0;
    await s2.request(() async {
      if (calls++ == 0) throw const FloodWait(3600);
      return 0;
    });
    expect(waitedBeforeStore, isFalse);
    final t0 = clockMs - 3600 * 1000;
    expect(stored, {'u': t0 + 3600 * 1000, 'n': 3600});

    // A new process 60 s after the answer: 3540 s left.
    clockMs = t0 + 60 * 1000;
    final fresh = scheduler()..restoreFlood(stored);
    expect(fresh.floodRemainingMs, 3540 * 1000);
    // The clock set back by two hours: still no more than the wait.
    clockMs = t0 - 2 * 3600 * 1000;
    final back = scheduler()..restoreFlood(stored);
    expect(back.floodRemainingMs, 3600 * 1000);
    // Over: nothing left.
    clockMs = t0 + 3601 * 1000;
    expect((scheduler()..restoreFlood(stored)).floodRemainingMs, 0);
    for (final bad in <Object?>[
      null,
      'x',
      {'u': 'x', 'n': 5},
      {'u': clockMs + 5000, 'n': 0},
      {'u': clockMs + 5000},
    ]) {
      expect((scheduler()..restoreFlood(bad)).floodRemainingMs, 0);
    }
  });

  test('SYNC-13-f: a 429 without a number waits 1, 2, 4… s up to 5 minutes; '
      'a success or a numbered answer resets the growth', () async {
    final slept = <Duration>[];
    final s = scheduler(slept: slept);
    var n = 0;
    await s.request(() async {
      if (n++ < 12) throw const FloodWait.unknown();
      return 0;
    });
    expect(slept.map((d) => d.inSeconds), [
      1, 2, 4, 8, 16, 32, 64, 128, 256, 300, 300, 300, //
    ]);
    slept.clear();
    n = 0;
    await s.request(() async {
      if (n++ < 1) throw const FloodWait.unknown();
      return 0;
    });
    expect(slept.map((d) => d.inSeconds), [1]);
    slept.clear();
    n = 0;
    await s.request(() async {
      switch (n++) {
        case 0 || 1:
          throw const FloodWait.unknown();
        case 2:
          throw const FloodWait(3);
        case 3:
          throw const FloodWait.unknown();
      }
      return 0;
    });
    expect(slept.map((d) => d.inSeconds), [1, 2, 3, 1]);
  });

  test('SYNC-13-f (adversary #116, 4): a capped end is stored at once, so '
      'restarts count down: in sum never more than the wait', () async {
    Map<String, Object?>? stored;
    TransferScheduler start() {
      late final TransferScheduler t;
      t = scheduler()..onFlood = () => stored = t.floodToMap();
      return t..restoreFlood(stored);
    }

    // The clock ran a month ahead when Telegram asked for an hour.
    stored = {'u': clockMs + 30 * 86400 * 1000 + 3600 * 1000, 'n': 3600};
    expect(start().floodRemainingMs, 3600 * 1000);
    var waited = 0;
    for (var i = 0; i < 6; i++) {
      clockMs += 50 * 60 * 1000; // a new process every 50 minutes
      waited += 50 * 60 * 1000;
      final left = start().floodRemainingMs;
      expect(
        left + (waited < 3600 * 1000 ? waited : 3600 * 1000),
        lessThanOrEqualTo(3600 * 1000),
      );
    }
    expect(start().floodRemainingMs, 0);
  });

  test('SYNC-13-f (adversary #116, 5): a clock set back inside a running '
      'process never makes a wait longer than Telegram asked', () async {
    final slept = <Duration>[];
    final s = scheduler(slept: slept);
    var n = 0;
    await s.request(() async {
      if (n++ == 0) {
        throw const FloodWait(30);
      }
      return 0;
    });
    // Another flood, then the clock goes back by 30 days.
    slept.clear();
    n = 0;
    final f = s.request(() async {
      if (n++ == 0) {
        clockMs -= 30 * 86400 * 1000;
        throw const FloodWait(30);
      }
      return 0;
    });
    await f;
    expect(slept, isNotEmpty);
    expect(slept.every((d) => d <= const Duration(seconds: 30)), isTrue);
    clockMs -= 30 * 86400 * 1000;
    expect(s.floodRemainingMs, lessThanOrEqualTo(30 * 1000));
  });

  test(
    'SYNC-13-f (adversary #116, 6): the growth of a 429 without a number '
    'belongs to the request: successes of other requests do not reset it',
    () async {
      final slept = <Duration>[];
      late final TransferScheduler s;
      s = TransferScheduler(
        nowMs: () => clockMs,
        sleep: (d) async {
          slept.add(d);
          clockMs += d.inMilliseconds;
          // Another transfer of the profile succeeds between the attempts.
          await s.request(() async => 0);
        },
      );
      var n = 0;
      await s.request(() async {
        if (n++ < 6) throw const FloodWait.unknown();
        return 0;
      });
      expect(slept.map((d) => d.inSeconds), [1, 2, 4, 8, 16, 32]);
    },
  );

  test('INVARIANTS.md #23 (adversary #116, 7): FLOOD_WAIT_0 is never a '
      'retry without a pause', () async {
    final slept = <Duration>[];
    final s = scheduler(slept: slept);
    var n = 0;
    await s.request(() async {
      if (n++ < 3) throw const FloodWait(0);
      return 0;
    });
    expect(slept.map((d) => d.inSeconds), [1, 2, 4]);
  });

  test('SYNC-13-f (review А #116, 2): a request that slept through a short '
      'pause does not leave inside a longer one another request met '
      'meanwhile', () async {
    final pending = <Completer<void>>[];
    final slept = <Duration>[];
    final s = TransferScheduler(
      nowMs: () => clockMs,
      sleep: (d) {
        slept.add(d);
        final c = Completer<void>();
        pending.add(c);
        return c.future;
      },
    );
    final bInFlight = Completer<void>();
    var bCalls = 0;
    final fb = s.request(() async {
      if (bCalls++ == 0) {
        await bInFlight.future;
        throw const FloodWait(86400);
      }
      return 0;
    });
    var aCalls = 0;
    final fa = s.request(() async {
      if (aCalls++ == 0) throw const FloodWait(10);
      return 0;
    });
    await Future<void>.delayed(Duration.zero);
    expect(slept, [const Duration(seconds: 10)]);
    clockMs += 1000;
    bInFlight.complete(); // B meets a day while A sleeps
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    clockMs += 9000;
    pending.first.complete(); // A's 10 s are over
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(aCalls, 1, reason: 'A waits for the rest of the day');
    expect(slept.last, const Duration(seconds: 86391));
    clockMs += 86391 * 1000;
    for (final c in pending.skip(1)) {
      c.complete();
    }
    await Future.wait([fa, fb]);
    expect(aCalls, 2);
  });

  test(
    'SYNC-13-f: a stored wait above a year is damaged data, not a pause',
    () {
      final s = scheduler()
        ..restoreFlood({'u': clockMs + 400 * 86400 * 1000, 'n': 400 * 86400});
      expect(s.floodRemainingMs, 0);
      final ok = scheduler()
        ..restoreFlood({'u': clockMs + 1000 * 1000, 'n': 1000});
      expect(ok.floodRemainingMs, 1000 * 1000);
    },
  );

  test('requirements 3.9: 2 parallel transfers by default, never more than '
      '4 whatever the setting; gentle mode: one', () async {
    expect(const TransferPolicy().parallel, 2);
    expect(const TransferPolicy(maxParallel: 4).parallel, 4);
    expect(const TransferPolicy(maxParallel: 10).parallel, 4);
    expect(const TransferPolicy(maxParallel: 0).parallel, 1);
    expect(const TransferPolicy(maxParallel: 4, gentle: true).parallel, 1);

    final s = scheduler(policy: const TransferPolicy(maxParallel: 10));
    var running = 0, peak = 0;
    final gate = Completer<void>();
    final fs = [
      for (var i = 0; i < 8; i++)
        s.run(TransferPriority.interactive, () async {
          running++;
          if (running > peak) peak = running;
          await gate.future;
          running--;
        }),
    ];
    await Future<void>.delayed(Duration.zero);
    expect(peak, 4);
    // A new setting applies on the fly.
    s.setPolicy(const TransferPolicy(maxParallel: 1));
    gate.complete();
    await Future.wait(fs);
    expect(peak, 4);
  });

  test('speed limits from the settings hold for the whole profile', () async {
    final slept = <Duration>[];
    final s = scheduler(
      slept: slept,
      policy: const TransferPolicy(
        uploadBytesPerSecond: 125000, // 1 Mbit/s
        downloadBytesPerSecond: 250000,
      ),
    );
    final start = clockMs;
    await s.pace(upload: true, bytes: 250000, startedMs: clockMs);
    await s.pace(upload: true, bytes: 125000, startedMs: clockMs);
    expect(clockMs - start, 3000); // 375 000 bytes at 125 000 B/s
    await s.pace(upload: false, bytes: 500000, startedMs: clockMs);
    expect(slept.last, const Duration(seconds: 2));
    // The time the transfer itself took counts (review M3): 1 s of
    // sending at exactly the limit needs no extra wait.
    slept.clear();
    final sent = clockMs;
    clockMs += 1000;
    await s.pace(upload: true, bytes: 125000, startedMs: sent);
    expect(slept, isEmpty);
    // No limit: no wait.
    s.setPolicy(const TransferPolicy());
    await s.pace(upload: true, bytes: 1 << 30, startedMs: clockMs);
    expect(slept, isEmpty);

    // Through a real upload: 3 parts' worth of bytes take their time.
    final t = transfers(
      a,
      s: scheduler(
        slept: slept,
        policy: const TransferPolicy(uploadBytesPerSecond: 100000),
      ),
    );
    files['p'] = MemorySource(file(300000, 9));
    final before = clockMs;
    await t.runUpload(t.enqueueUpload(assetKey: 'p', name: 'p'));
    expect(clockMs - before, greaterThanOrEqualTo(3000));
  });

  test('traffic is counted by network type', () async {
    final s = scheduler()..setNetwork(NetworkType.mobile);
    files['t'] = MemorySource(file(50000, 10));
    final t = transfers(a, s: s);
    await t.runUpload(t.enqueueUpload(assetKey: 't', name: 't'));
    final stats = t.trafficSince(1);
    expect(stats[NetworkType.mobile], greaterThanOrEqualTo(50000));
    expect(stats[NetworkType.wifi], isNull);
  });
}

/// Serves [before] for the first `at - 1` opens, then [after] (a file that
/// changes between two reads).
final class _SwitchingSource extends MemorySource {
  _SwitchingSource(super.before, this.after, {required this.at});
  final Uint8List after;
  final int at;
  int opens = 0;
  @override
  Stream<List<int>> open([int offset = 0]) {
    if (++opens == at) bytes = after;
    return super.open(offset);
  }
}
