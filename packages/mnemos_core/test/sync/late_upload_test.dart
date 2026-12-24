// An upload that went out under the old key past a `keys.rotate`
// (CRYPTO-4.5-g, SYNC-4.3-g): uploaded again under new keys, the old copy
// is registered only without the source.
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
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

  for (final n in [1, 3]) {
    test(
      'CRYPTO-4.5-g, SYNC-4.3-g: the key changes while ${n == 1 ? 'a file' : 'a container'} goes up: '
      'new keys, the old copy is never registered',
      () async {
        await uploadLate(n);
        final old = ownObject();
        expect(
          rows(a, 'SELECT key_version FROM own_parts').single['key_version'],
          1,
          reason: 'the version of the caption, not of the return (A1)',
        );
        // The user renames the file before anything is sent.
        final node =
            a.engine
                    .pendingOps()
                    .firstWhere((o) => o.type == 'node.create')
                    .fields['node_id']!
                as Uint8List;
        a.enqueue([
          op('node.rename', {'node_id': node, 'name': 'renamed.bin'}),
        ]);

        await both(); // sealing: the late object goes back to the upload queue
        expect(rows(b, 'SELECT * FROM objects WHERE type IN (1, 7)'), isEmpty);
        expect(t.pendingUploads(), hasLength(n));
        expect(a.engine.pendingPartDeletions(), isEmpty, reason: 'kept so far');

        await t.runAll();
        await both();
        for (final d in [a, b]) {
          expect(rows(d, 'SELECT * FROM nodes WHERE kind = 2'), hasLength(n));
          expect(
            rows(d, "SELECT * FROM nodes WHERE name = 'renamed.bin'"),
            hasLength(1),
          );
          expect(
            d.engine.sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [
              old,
            ]),
            isFalse,
          );
          expect(remaining(d), 0);
        }
        expect(a.hash, b.hash);
        // The old copy goes only after the new one is applied.
        a.enqueue([
          op('node.set', {'node_id': node, 'starred': true}),
        ]);
        await both();
        expect(a.engine.pendingPartDeletions(), hasLength(1));
      },
    );

    for (final changed in [false, true]) {
      test(
        'SYNC-4.3-g: the source of ${n == 1 ? 'a file' : 'a file of a container'} is '
        '${changed ? 'edited' : 'gone'} before the new upload: the old copy is registered',
        () async {
          await uploadLate(n);
          final old = ownObject();
          await both();
          changed
              ? files['f0'] = MemorySource(patternBytes(1000, 99))
              : files.remove('f0');
          await t.runAll();
          await both();
          await t.runAll();
          await both();
          for (final d in [a, b]) {
            expect(rows(d, 'SELECT * FROM nodes WHERE kind = 2'), hasLength(n));
            expect(
              d.engine.sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [
                old,
              ]),
              isTrue,
            );
          }
          expect(a.hash, b.hash);
          expect(remaining(a), greaterThan(0), reason: 'old for the uploader');
          final parts = [
            for (final r in a.engine.sql.select(
              'SELECT msg_id FROM own_parts WHERE object_id = ?',
              [old],
            ))
              r['msg_id'],
          ];
          expect(
            a.engine.pendingPartDeletions().where(parts.contains),
            isEmpty,
          );
        },
      );
    }
  }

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
    group('SYNC-4.3-g: an upload repeated after a lost answer, the first '
        'document ${before ? 'before' : 'after'} the keys.rotate (A4)', () {
      late Uint8List old;

      setUp(() async {
        files['f0'] = MemorySource(patternBytes(1000, 1));
        t.enqueueUpload(assetKey: 'f0', name: 'f0.bin');
        if (!before) slow.during = rotateOnB;
        slow.lost = before ? rotate : () => read(a);
        await t.runAll();
        final parts = rows(a, 'SELECT * FROM own_parts ORDER BY msg_id');
        expect([for (final p in parts) p['key_version']], [1, 2]);
        expect({
          for (final p in parts) hexOf(p['object_id']! as Uint8List),
        }, hasLength(1));
        old = ownObject();
        await both();
        expect(t.pendingUploads(), hasLength(1));
        expect(known(b, old), isFalse);
      });

      test('uploaded again under new keys', () async {
        await t.runAll();
        await both();
        for (final d in [a, b]) {
          expect(fileNames(d), {'f0.bin'});
          expect(known(d, old), isFalse);
          expect(remaining(d), 0);
        }
        expect(a.hash, b.hash);
      });

      test(
        'waits at most 12 hours, then the old object is registered',
        () async {
          clockMs += (containerRegistrationLimitSeconds - 60) * 1000;
          await both();
          expect(t.pendingUploads(), hasLength(1));
          expect(known(b, old), isFalse);
          clockMs += 60 * 1000;
          await both();
          await t.runAll();
          await both();
          expect(t.pendingUploads(), isEmpty);
          for (final d in [a, b]) {
            expect(fileNames(d), {'f0.bin'});
            expect(known(d, old), isTrue);
          }
          expect(a.hash, b.hash);
          expect(remaining(a), 1, reason: 'the uploader knows it is old');
        },
      );
    });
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
      final old = ownObject();
      await t.runAll();
      await both();
      for (final d in [a, b]) {
        expect(fileNames(d), {'f0.bin'});
        expect(known(d, old), isFalse, reason: 'its key was visible');
        expect(remaining(d), 0);
      }
      expect(a.hash, b.hash);
    },
  );

  for (final gone in [false, true]) {
    test('SYNC-4.3-g, item 3: album operations are split between the files'
        '${gone ? ', one of which has lost its source' : ''}', () async {
      await uploadPlain(['x', 'y']);
      Uint8List id(SimDevice d, String name) =>
          rows(
                d,
                "SELECT node_id FROM nodes WHERE name = '$name'",
              ).single['node_id']!
              as Uint8List;
      final x = id(a, 'x'), y = id(a, 'y');
      await uploadLate(3);
      final old =
          rows(
                a,
                'SELECT object_id FROM own_parts ORDER BY msg_id',
              ).last['object_id']!
              as Uint8List;
      final f = {
        for (final o in a.engine.pendingOps())
          if (o.type == 'node.create') o.fields['name']: o.id('node_id'),
      };
      final album = net.id();
      a.enqueue([
        op('album.create', {'album_id': album, 'name': 'album'}),
        op('album.add', {
          'album_id': album,
          'node_ids': [x, f['f0.bin'], f['f1.bin'], y, f['f2.bin']],
        }),
        op('album.remove', {
          'album_id': album,
          'node_ids': [y, f['f1.bin']],
        }),
      ]);
      Set<String> members(SimDevice d) => {
        for (final r in rows(
          d,
          'SELECT n.name FROM album_items i JOIN nodes n ON '
          'n.node_id = i.node_id',
        ))
          r['name']! as String,
      };
      await both();
      expect(members(b), {'x'}, reason: 'the others wait for their upload');
      expect(t.pendingUploads(), hasLength(3));

      if (gone) files.remove('f0');
      for (var i = 0; i < 2; i++) {
        await t.runAll();
        await both();
      }
      expect(a.engine.pendingOps(), isEmpty);
      for (final d in [a, b]) {
        expect(fileNames(d), {'x', 'y', 'f0.bin', 'f1.bin', 'f2.bin'});
        expect(members(d), {'x', 'f0.bin', 'f2.bin'});
        expect(known(d, old), gone);
      }
      expect(a.hash, b.hash);
    });
  }

  group('SYNC-4.1-e, item 3: a record in flight during a keys.rotate', () {
    /// A's record with the late object is handed to the transport.
    /// A has not read the `keys.rotate` B may have sent meanwhile.
    Future<OutgoingRecord> seal() async {
      files['f0'] = MemorySource(patternBytes(1000, 1));
      t.enqueueUpload(assetKey: 'f0', name: 'f0.bin');
      await t.runAll();
      return a.engine.nextOutgoing(caughtUp: true, nowMs: clockMs)!;
    }

    Future<void> finish(OutgoingRecord out) async {
      for (var i = 0; i < 2; i++) {
        await both();
        await t.runAll();
      }
      await both();
      expect(a.stopped ?? b.stopped, isNull);
      expect(a.engine.pendingOps(), isEmpty);
      expect(t.pendingUploads(), isEmpty);
      for (final d in [a, b]) {
        expect(fileNames(d), {'f0.bin'});
        expect(
          rows(d, "SELECT * FROM nodes WHERE name = 'next'"),
          hasLength(1),
        );
        expect(d.engine.seenOps.contains(a.deviceId, out.seq), isTrue);
        expect(remaining(d), 0);
      }
      expect(a.hash, b.hash);
    }

    for (final answer in ['received', 'lost', 'late']) {
      test('landed after it, the answer is $answer: rejected by everyone; the '
          'next record has the same seq and other operations', () async {
        // The object went up after the rotation too.
        slow.during = rotateOnB;
        final out = await seal();
        final old = ownObject();
        if (answer == 'received') {
          a.engine.onSendSucceeded(out.seq, net.post(out.text));
        } else if (answer == 'lost') {
          net.post(out.text);
          a.engine.onSendFailed(out.seq);
        }
        a.enqueue([folder(net.id(), null, 'next')]);
        await read(a);
        expect(known(a, old), isFalse);
        final again = a.engine.nextOutgoing(caughtUp: true, nowMs: clockMs)!;
        expect(again.seq, out.seq, reason: 'nobody took the number');
        expect(t.pendingUploads(), hasLength(1));
        final id = net.post(again.text);
        // The transport delivers the old message only now.
        if (answer == 'late') net.post(out.text);
        a.engine.onSendSucceeded(again.seq, id);
        await finish(out);
        for (final d in [a, b]) {
          expect(known(d, old), isFalse);
        }
      });
    }

    test('landed before it, the answer is lost: applied and confirmed, not '
        'sent or uploaded again', () async {
      final out = await seal();
      final old = ownObject();
      net.post(out.text);
      a.engine.onSendFailed(out.seq);
      a.enqueue([folder(net.id(), null, 'next')]);
      await rotateOnB();
      await read(a);
      expect(t.pendingUploads(), isEmpty);
      expect(
        [for (final o in a.engine.pendingOps()) o.type],
        ['node.create'],
        reason: 'only the folder is left',
      );
      await both();
      for (final d in [a, b]) {
        expect(fileNames(d), {'f0.bin'});
        expect(known(d, old), isTrue);
        expect(
          rows(d, "SELECT * FROM nodes WHERE name = 'next'"),
          hasLength(1),
        );
        expect(d.engine.seenOps.maxSeq(a.deviceId), out.seq + 1);
        expect(remaining(d), 1, reason: 'registered before: old for everyone');
      }
      expect(a.hash, b.hash);
    });

    test(
      'the journal block of a rejected record goes to own deletions',
      () async {
        a.enqueue([
          for (var i = 0; i < 300; i++) folder(net.id(), null, 'folder $i'),
        ]);
        final out = a.engine.nextOutgoing(caughtUp: true, nowMs: clockMs)!;
        final ref = JournalBlockRef(
          objectId: net.id(),
          fk: net.bytes(32),
          partMsgIds: [net.postDocument()],
          partHashes: [net.bytes(32)],
          size: out.blockPlaintext!.length,
        );
        net.blocks[hexOf(ref.objectId)] = out.blockPlaintext!;
        a.engine.attachBlock(out.seq, ref);
        final text = a.engine
            .nextOutgoing(caughtUp: true, nowMs: clockMs)!
            .text;
        await rotateOnB();
        net.post(text);
        await read(a);
        expect(a.engine.pendingPartDeletions(), ref.partMsgIds);
        await both();
        expect(rows(b, 'SELECT * FROM nodes WHERE kind = 1'), hasLength(300));
        expect(a.hash, b.hash);
        expect(a.engine.pendingPartDeletions(), ref.partMsgIds);
      },
    );
  });
}
