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
    return net.sendPart(
      fileName,
      length,
      Stream.value(b.takeBytes()),
      caption: () async => text,
    );
  }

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

  /// B changes the main key; A reads it and enters the password.
  Future<void> rotate() async {
    await b.pull();
    net.masters[2] = net.bytes(32);
    b.enqueue([
      op('keys.rotate', {'new_version': 2, 'keys_hash': net.bytes(32)}),
    ]);
    expect(b.push(), isTrue);
    for (final d in [b, a]) {
      await d.pull();
      d.enterPassword();
      await d.pull();
    }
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
}
