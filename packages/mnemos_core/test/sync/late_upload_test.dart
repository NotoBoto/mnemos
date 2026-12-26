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

  /// With [hold] the next document does not arrive and its answer is lost;
  /// [deliver] puts it into the channel later.
  bool hold = false;
  Future<void> Function()? deliver;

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
    final bytes = b.takeBytes();
    Future<SentMessage> send() => net.sendPart(
      fileName,
      length,
      Stream.value(bytes),
      caption: () async => text,
    );
    if (hold) {
      hold = false;
      deliver = () async => await send();
      throw const NetworkError('the answer is lost');
    }
    final sent = await send();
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

  /// Runs after each of the next [lose] documents is in the channel; the
  /// answers are lost.
  int lose = 0;

  /// No document goes up: the send ends with this.
  Object? refuse;

  /// The document whose download fails, and how.
  int? broken;
  Object error = const NetworkError('no answer');

  @override
  Future<int> sendDocument(
    String name,
    Uint8List bytes, {
    String? caption,
  }) async {
    final f = during;
    during = null;
    await f?.call();
    if (refuse case final e?) throw e;
    sent++;
    final id = await net.sendDocument(name, bytes, caption: caption);
    if (lose > 0) {
      lose--;
      throw const NetworkError('the answer is lost');
    }
    return id;
  }

  @override
  Future<Uint8List> downloadDocument(int msgId) async =>
      msgId == broken ? throw error : net.downloadDocument(msgId);

  @override
  Future<List<ChannelEntry?>> getMessages(List<int> ids) =>
      net.getMessages(ids);

  @override
  Future<void> forgetLocalCopy(int msgId) => net.forgetLocalCopy(msgId);

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// SYNC-4.3-g, item 4: the id fields that name an object by reference. They
/// are replaced when the object was given up.
const _references = <String, Set<String>>{
  'object.set_cid': {'object_id'},
  'node.create': {'object_id'},
  'node.version': {'object_id', 'base_object_id'},
  'node.revert': {'object_id'},
  'conflict.resolve': {'keep', 'split.object_id'},
  'media.edit': {'object_id'},
  'thumbs.add': {'entries.object_id'},
  'texts.add': {'entries.object_id'},
  'packs.repack': {'entries.object_id'},
  'device.send': {'object_id'},
};

/// The other id fields: nodes, albums, shares, devices, packs, manifests and
/// snapshots, and the objects an operation registers, moves or collects. An
/// operation without ids is listed too, so that a new one needs a decision.
const _noReferences = <String, Set<String>>{
  'device.register': {'device_id'},
  'device.seen': {},
  'device.retire': {'device_id'},
  'object.add': {'object_id', 'in.o', 'media.live_pair_id'},
  'object.reencrypt': {'old_object_id', 'new_object_id', 'in.o'},
  'node.create': {'node_id', 'parent_id', 'target_id'},
  'node.rename': {'node_id'},
  'node.move': {'node_id', 'parent_id'},
  'node.set': {'node_id'},
  'node.version': {'node_id'},
  'node.revert': {'node_id'},
  'node.trash': {'node_id'},
  'node.untrash': {'node_id'},
  'node.purge': {'node_id'},
  'conflict.resolve': {'node_id', 'split.new_node_id'},
  'thumbs.add': {'pack_id'},
  'texts.add': {'pack_id'},
  'packs.repack': {'old_pack_ids', 'new_pack_id'},
  'container.repack': {'old_object_id', 'new_object_id', 'entries.object_id'},
  'album.create': {'album_id', 'cover'},
  'album.update': {'album_id', 'cover'},
  'album.delete': {'album_id'},
  'album.add': {'album_id', 'node_ids'},
  'album.remove': {'album_id', 'node_ids'},
  'share.create': {'share_id', 'manifest_object', 'node_ids'},
  'share.revoke': {'share_id'},
  'share.update': {'share_id'},
  'share.set': {'share_id', 'manifest_object'},
  'share.rekey': {'share_id', 'manifest_object'},
  'share.publish': {'share_id', 'manifest_object'},
  'setting.set': {},
  'object.gc': {'object_id'},
  'keys.update': {},
  'keys.rotate': {},
  'keys.reencrypt_progress': {'upto_object'},
  'checkpoint': {},
  'rules.upgrade': {},
  'history.compact': {'snapshot_object'},
  'device.send': {'send_id', 'to_device'},
  'device.send_done': {'send_id'},
  'mirror.set': {'mirror_id'},
  'mirror.seen': {'mirror_id'},
  'mirror.take': {'mirror_id'},
  'channel.switch': {'storage_id', 'snapshot_object'},
};

/// Paths of the id fields of [schema]: `entries.object_id`.
List<String> _idPaths(List<Field> schema) => [
  for (final f in schema)
    if (f.kind == FieldKind.id || f.kind == FieldKind.idList)
      f.name
    else
      for (final p in _idPaths(f.nested ?? const [])) '${f.name}.$p',
];

/// Every field of [schema] filled in; [id] gives the id of a path.
Map<String, Object?> _sample(
  List<Field> schema,
  Uint8List Function(String path) id, [
  String at = '',
]) => {
  for (final f in schema)
    f.name: switch (f.kind) {
      FieldKind.id => id('$at${f.name}'),
      FieldKind.idList => [id('$at${f.name}')],
      FieldKind.key || FieldKind.bytes => Uint8List(32),
      FieldKind.uint || FieldKind.any => f.min ?? 0,
      FieldKind.text => f.oneOf?.first ?? 'x',
      FieldKind.boolean => false,
      FieldKind.uintList => [1],
      FieldKind.struct => _sample(f.nested!, id, '$at${f.name}.'),
      FieldKind.structList => [_sample(f.nested!, id, '$at${f.name}.')],
    },
};

/// An operation [type] with [id] at [path], other ids from [other]. Fields
/// that exclude each other are left out (INDEX_SYNC_SPEC.md 4.4).
KnownOp _opWith(
  String type,
  String path,
  Uint8List id,
  Uint8List Function() other,
) {
  final f = _sample(opSchemas[type]!, (p) => p == path ? id : other());
  switch (type) {
    case 'object.add' || 'object.reencrypt':
      f['parts'] = const <Object?>[]; // `in` instead
    case 'node.create':
      f['kind'] = path == 'target_id' ? 3 : 2;
      f.remove(path == 'target_id' ? 'object_id' : 'target_id');
    case 'conflict.resolve':
      f.remove(path == 'keep' ? 'split' : 'keep');
    case 'device.send':
      f.remove('text');
  }
  return KnownOp(type, f);
}

/// The id at [path] of [op].
Object? _idAt(KnownOp op, String path) {
  Object? v = op.fields;
  for (final name in path.split('.')) {
    v = (v! as Map)[name];
    if (v is List && v is! Uint8List) v = v.single;
  }
  return v;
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

  /// Whoever kept the main key 1 posts a part of [oid] with an FK of their
  /// own.
  Future<int> forge(Uint8List oid, {ObjectType type = ObjectType.file}) {
    final caption =
        EnvelopeCodec(
          a.engine.crypto,
          KeyRing(a.engine.crypto, currentVersion: 1)
            ..addMaster(1, a.engine.crypto.secureCopy(net.masters[1]!)),
        ).sealCaption(
          objectId: oid,
          partIndex: 0,
          plaintext: Caption(
            objectId: oid,
            type: type,
            partIndex: 0,
            partCount: 1,
            size: 1000,
            mtime: 0,
            mime: type == ObjectType.container
                ? ContainerFormat.captionMime
                : 'application/octet-stream',
            partHash: net.bytes(32),
            fk: net.bytes(32),
          ).encode(),
        );
    return net.sendDocument(
      partFileName(oid, 0),
      net.bytes(64),
      caption: caption,
    );
  }

  Uint8List lastOwnUpload() =>
      rows(
            a,
            'SELECT object_id FROM own_uploads ORDER BY rowid DESC',
          ).first['object_id']!
          as Uint8List;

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
      d.engine.sql.exec(
        'UPDATE nodes SET purged = 1 WHERE object_id IN '
        '(SELECT object_id FROM objects WHERE state = 3)',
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

  test('SYNC-4.5-h: a late container is registered 13 hours later and '
      'stays in the channel (B4)', () async {
    await uploadLate(3);
    clockMs += 13 * 3600 * 1000;
    await a.settle();
    expect(a.engine.pendingOps(), isEmpty);
    expect(a.engine.pendingPartDeletions(), isEmpty);
    expect(rows(a, 'SELECT * FROM nodes WHERE kind = 2'), hasLength(3));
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
    await forge(oid);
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

  /// Three files in one container, registered before the rotation.
  Future<void> uploadContainer() async {
    final batch = t.newBatch();
    for (var i = 0; i < 3; i++) {
      files['f$i'] = MemorySource(patternBytes(1000, 1 + i));
      t.enqueueUpload(assetKey: 'f$i', name: 'f$i.bin', batch: batch);
    }
    await t.runAll();
    await both();
  }

  group('a forged part sealed under the old key (C1)', () {
    for (final registered in [false, true]) {
      test('CRYPTO-4.5-g, own_uploads: of the new container of a rotation, '
          '${registered ? 'behind its record' : 'before it is sealed'}: the '
          'rotation completes', () async {
        await uploadContainer();
        await rotate();
        await both();
        expect(remaining(a), 3);
        expect(await reenc(a).run(), 3);
        final fresh = lastOwnUpload();
        if (registered) await a.settle();
        final forged = await forge(fresh, type: ObjectType.container);
        await both();
        expect(
          rows(a, 'SELECT * FROM own_parts WHERE msg_id = $forged'),
          isEmpty,
        );
        expect(known(a, fresh), isTrue);
        expect(remaining(a), 0);
        expect(remaining(b), 0);
        expect(await reenc(a).run(), 0);
        expect(a.hash, b.hash);
      });
    }

    test('SYNC-4.3-g, item 2: the maintenance window does not take the new '
        'container again', () async {
      await uploadLate(3);
      await both();
      expect(remaining(a), 3);
      expect(await reenc(a).runHidden(), 3);
      await forge(lastOwnUpload(), type: ObjectType.container);
      await both();
      expect(remaining(a), 0);
      expect(await reenc(a).runHidden(), 0);
    });
  });

  group('SYNC-4.3-g, item 2: one object the channel fails on', () {
    /// Two late files; returns the message of the one taken first.
    Future<int> twoLate() async {
      for (final n in ['x', 'y']) {
        files[n] = MemorySource(patternBytes(1000, n.codeUnits.last));
        t.enqueueUpload(assetKey: n, name: n);
      }
      // Both sealed before A knows of the rotation.
      slow.during = rotateOnB;
      await t.runAll();
      await read(a);
      await both();
      expect(remaining(a), 2);
      final first = Reencryptor(
        engine: a.engine,
        channel: net,
      ).candidates(fromStart: true).first;
      return rows(
            a,
            'SELECT msg_id FROM own_parts WHERE hex(object_id) = '
            "'${hexOf(first).toUpperCase()}'",
          ).single['msg_id']!
          as int;
    }

    for (final e in [const NetworkError('x'), const ChannelError(400, 'x')]) {
      test('${e.runtimeType}: is left, the rest is done (C2)', () async {
        final ch = _SlowChannel(net)
          ..broken = await twoLate()
          ..error = e;
        final r = Reencryptor(engine: a.engine, channel: ch);
        expect(await r.runHidden(), 1);
        await both();
        expect(remaining(a), 1);
        ch.broken = null;
        expect(await r.runHidden(), 1);
        await both();
        expect(remaining(a), 0);
        expect(a.hash, b.hash);
      });
    }

    test('a problem of the account goes on to the caller (C2)', () async {
      final ch = _SlowChannel(net)
        ..broken = await twoLate()
        ..error = const SessionEnded();
      await expectLater(
        Reencryptor(engine: a.engine, channel: ch).runHidden(),
        throwsA(isA<AccountProblem>()),
      );
    });

    test('a keys.rotate whose key the device lacks stops the window '
        '(N7)', () async {
      await twoLate();
      final ch = _SlowChannel(net)
        ..during = () async {
          await rotateOnB(3);
          await a.pull(); // no password yet
        };
      final r = Reencryptor(engine: a.engine, channel: ch);
      expect(await r.runHidden(), 1);
      expect(ch.sent, 1, reason: 'nothing more under the old key');
    });

    test('an object below the cursor of the rotation is taken (N7)', () async {
      await twoLate();
      a.enqueue([
        op('keys.reencrypt_progress', {
          'upto_object': Uint8List(16)..fillRange(0, 16, 255),
        }),
      ]);
      await both();
      final r = Reencryptor(engine: a.engine, channel: net);
      expect(r.candidates(), isEmpty);
      expect(await r.runHidden(), 2);
    });
  });

  group('SYNC-4.3-g, item 4: a dropped object.reencrypt (C3)', () {
    for (final queued in [true, false]) {
      test('a new version ${queued ? 'queued' : 'still going up'} on top of '
          'it is current, without a conflict', () async {
        await uploadPlain(['x']);
        await rotate();
        await both();
        final ch = _SlowChannel(net)..during = () => rotateOnB(3);
        expect(await Reencryptor(engine: a.engine, channel: ch).run(), 1);
        final (node, base) = a.engine.optimistic((sql) {
          final n = sql.one("SELECT * FROM nodes WHERE name = 'x'")!;
          return (n['node_id']! as Uint8List, n['object_id']! as Uint8List);
        }, nowSeconds: clockMs ~/ 1000);
        expect(known(a, base), isFalse, reason: 'the new object');
        files['x2'] = MemorySource(patternBytes(1234, 9));
        t.enqueueUpload(
          assetKey: 'x2',
          name: 'x',
          replaceNodeId: node,
          baseObjectId: base,
        );
        if (queued) {
          await t.runAll();
          await read(a);
          await both();
        } else {
          // The operation is dropped while the task holds its base.
          slow.during = () async {
            await read(a);
            a.push();
          };
          await t.runAll();
          await both();
        }
        for (final d in [a, b]) {
          final n = rows(d, 'SELECT * FROM nodes WHERE kind = 2').single;
          expect(n['conflict_of'], isNull);
          final o = d.engine.sql.one(
            'SELECT size FROM objects WHERE object_id = ?',
            [n['object_id']],
          )!;
          expect(o['size'], 1234);
        }
        expect(a.hash, b.hash);
      });
    }

    test('of a file in a container: the queued version names the old object '
        'again (CRYPTO-4.5-g)', () async {
      await uploadContainer();
      await rotate();
      await both();
      final ch = _SlowChannel(net)..during = () => rotateOnB(3);
      final before = rows(
        a,
        "SELECT * FROM nodes WHERE name = 'f0.bin'",
      ).single;
      final r = Reencryptor(
        engine: a.engine,
        channel: ch,
        containers: ContainerRepacker(
          engine: a.engine,
          channel: ch,
          nowMs: () => clockMs,
        ),
      );
      expect(await r.run(), 3);
      final base =
          a.engine.optimistic(
                (sql) => sql.one(
                  "SELECT object_id FROM nodes WHERE name = 'f0.bin'",
                )!,
                nowSeconds: clockMs ~/ 1000,
              )['object_id']!
              as Uint8List;
      expect(base, isNot(before['object_id']));
      files['v'] = MemorySource(patternBytes(1234, 9));
      t.enqueueUpload(
        assetKey: 'v',
        name: 'f0.bin',
        replaceNodeId: before['node_id']! as Uint8List,
        baseObjectId: base,
      );
      await t.runAll();
      await read(a);
      await both();
      for (final d in [a, b]) {
        expect(fileNames(d), {'f0.bin', 'f1.bin', 'f2.bin'});
        final o = rows(
          d,
          'SELECT o.size FROM nodes n JOIN objects o USING (object_id) '
          "WHERE n.name = 'f0.bin'",
        ).single;
        expect(o['size'], 1234);
      }
      expect(a.hash, b.hash);
    });
  });

  group('SYNC-4.3-g, item 4: a given-up object that is registered after all '
      '(R1, D1)', () {
    /// A re-encrypts x, the answer is lost and A goes offline; B adopts the
    /// new object a day later as x (2). Returns that object.
    Future<Uint8List> adoptedByB() async {
      await uploadPlain(['x']);
      await rotate();
      await both();
      final ch = _SlowChannel(net)..lose = 1;
      await expectLater(
        Reencryptor(engine: a.engine, channel: ch).run(),
        throwsA(isA<NetworkError>()),
      );
      await b.settle();
      final adopted = await Recovery(
        engine: b.engine,
        channel: net,
      ).adoptOrphans(net.clock + 25 * 3600);
      expect(adopted, 1);
      await b.settle();
      await both();
      expect(fileNames(a), {'x', 'x (2)'});
      final n =
          rows(
                a,
                "SELECT object_id FROM nodes WHERE name = 'x (2)'",
              ).single['object_id']!
              as Uint8List;
      expect(
        rows(a, 'SELECT object_id FROM own_uploads WHERE abandoned = 1').single,
        containsPair('object_id', n),
      );
      return n;
    }

    /// The next rotation ends after one pass of A over [files]: [documents] go up.
    Future<void> nextRotation(int files, int documents) async {
      await rotateOnB(3);
      await read(a);
      await both();
      final before = net.documents.length;
      expect(await reenc(a).run(), files);
      await both();
      expect(remaining(a), 0);
      expect(remaining(b), 0);
      expect(await reenc(a).run(), 0, reason: 'nothing goes up again');
      expect(net.documents.length, before + documents);
      expect(a.hash, b.hash);
    }

    test('adopted by another device: the next rotation completes, one upload '
        'per object', () async {
      await adoptedByB();
      expect(await reenc(a).run(), 1);
      await both();
      await nextRotation(2, 2);
    });

    test('adopted: a new version on top of it is current, without a '
        'conflict', () async {
      final n = await adoptedByB();
      final node = rows(a, "SELECT * FROM nodes WHERE name = 'x (2)'").single;
      files['v'] = MemorySource(patternBytes(1234, 9));
      t.enqueueUpload(
        assetKey: 'v',
        name: 'x (2)',
        replaceNodeId: node['node_id']! as Uint8List,
        baseObjectId: n,
      );
      await t.runAll();
      await both();
      for (final d in [a, b]) {
        expect(fileNames(d), {'x', 'x (2)'});
        expect(rows(d, 'SELECT * FROM conflicts'), isEmpty);
        final o = rows(
          d,
          'SELECT o.size FROM nodes n JOIN objects o USING (object_id) '
          "WHERE n.name = 'x (2)'",
        ).single;
        expect(o['size'], 1234);
      }
      expect(a.hash, b.hash);
    });

    test('adopted: a new file with the same content names it, not the '
        'collected old object', () async {
      final n = await adoptedByB();
      final x = rows(a, "SELECT * FROM nodes WHERE name = 'x'").single;
      await a.run([
        op('node.trash', {'node_id': x['node_id']}),
        op('node.purge', {'node_id': x['node_id']}),
      ]);
      await a.run([
        op('object.gc', {'object_id': x['object_id']}),
      ]);
      await both();
      expect(objectState(a.engine.sql, x['object_id']! as Uint8List), 3);
      files['y'] = MemorySource(patternBytes(1000, 40 + 'x'.codeUnits.last));
      t.enqueueUpload(assetKey: 'y', name: 'y');
      final up = await t.runUpload(t.pendingUploads().single);
      expect(up!.deduplicated, isTrue);
      await both();
      for (final d in [a, b]) {
        final y = rows(d, "SELECT object_id FROM nodes WHERE name = 'y'");
        expect(y.single['object_id'], n);
        expect(objectState(d.engine.sql, n), 0);
      }
      expect(t.requeueLost(), isEmpty);
    });

    test('a container of three files whose record was applied before a '
        'reconnect queued it again, past the 12 hours (SYNC-7.5-a)', () async {
      await uploadContainer();
      await rotate();
      await both();
      expect(await reenc(a).run(), 3);
      await a.pull();
      expect(a.push(), isTrue, reason: 'in the channel, not read back');
      final old = a;
      a = SimDevice(
        net,
        'A2',
        keyVersion: 2,
        database: old.db,
        nowMs: () => clockMs,
      )..lastId = old.lastId;
      addTearDown(old.engine.dispose);
      a.enterPassword();
      expect(a.engine.prepareReconnect(register(a)), 4);
      clockMs += 13 * 3600 * 1000;
      net.clock += 13 * 3600;
      await both();
      expect(a.engine.pendingOps(), isEmpty);
      expect(rows(a, 'SELECT * FROM own_uploads WHERE abandoned = 1'), isEmpty);
      expect(fileNames(a), {'f0.bin', 'f1.bin', 'f2.bin'});
      await nextRotation(3, 1);
    });

    test('a group dropped after 12 hours whose container another device '
        'recovers by captions (SYNC-4.5-h, SYNC-6.5-b)', () async {
      await uploadContainer();
      await rotate();
      await both();
      expect(await reenc(a).run(), 3);
      clockMs += 13 * 3600 * 1000;
      await a.settle();
      expect(a.engine.pendingOps(), isEmpty);
      final given = rows(
        a,
        'SELECT object_id FROM own_uploads WHERE replaces IS NOT NULL',
      );
      expect(given, hasLength(3));
      expect(await Recovery(engine: b.engine, channel: net).fromCaptions(), 3);
      await both();
      for (final g in given) {
        expect(known(a, g['object_id']! as Uint8List), isTrue);
      }
      // A new version of a recovered file.
      final n = given.first['object_id']! as Uint8List;
      final node = rows(
        a,
        'SELECT * FROM nodes WHERE kind = 2',
      ).singleWhere((r) => hexOf(r['object_id']! as Uint8List) == hexOf(n));
      files['v'] = MemorySource(patternBytes(1234, 9));
      t.enqueueUpload(
        assetKey: 'v',
        name: node['name']! as String,
        replaceNodeId: node['node_id']! as Uint8List,
        baseObjectId: n,
      );
      await t.runAll();
      await both();
      expect(rows(a, 'SELECT * FROM conflicts'), isEmpty);
      expect(fileNames(a), hasLength(6));
      // The three files are twice there: in the old and the new container.
      expect(await reenc(a).run(), 3);
      await both();
      expect(remaining(a), 0);
      await nextRotation(7, 3); // with the old version in the history
    });

    /// A given-up re-encryption of x that nobody registered: its node, the
    /// old and the new object.
    Future<(Uint8List, Uint8List, Uint8List)> givenUp() async {
      await uploadPlain(['x']);
      final x = rows(a, 'SELECT * FROM nodes').single;
      final old = x['object_id']! as Uint8List;
      final n = net.id();
      a.engine
        ..noteOwnUpload(n, net.bytes(32), replaces: old)
        ..abandonOwnUpload(n);
      return (x['node_id']! as Uint8List, old, n);
    }

    /// Operations with every kind of reference to [n].
    List<KnownOp> references(Uint8List node, Uint8List n) => [
      fileNode(net.id(), null, 'y', n),
      op('node.version', {
        'node_id': node,
        'object_id': n,
        'base_object_id': n,
        'modified_at': 0,
      }),
      op('node.revert', {'node_id': node, 'object_id': n}),
      op('conflict.resolve', {'node_id': node, 'keep': n}),
      op('conflict.resolve', {
        'node_id': node,
        'split': [
          {'object_id': n, 'new_node_id': net.id()},
        ],
      }),
    ];

    /// The last five queued operations, those of [references], name [id].
    void expectReferences(Uint8List id) {
      final all = a.engine.pendingOps();
      final q = all.sublist(all.length - 5);
      expect(q[0].id('object_id'), id);
      expect(q[1].id('object_id'), id);
      expect(q[1].id('base_object_id'), id);
      expect(q[2].id('object_id'), id);
      expect(q[3].id('keep'), id);
      expect(q[4].structs('split').single['object_id'], id);
    }

    test('only references are replaced (R2)', () async {
      final (node, old, n) = await givenUp();
      a.engine.enqueue([
        op('object.gc', {'object_id': n}),
        op('setting.set', {'scope': 'app', 'key': 'k', 'value': n}),
        ...references(node, n),
      ], nowMs: 0);
      final q = a.engine.pendingOps();
      expect(q[0].id('object_id'), n);
      expect(q[1].fields['value'], n);
      expectReferences(old);
    });

    test('every id field of every operation is a reference to an object or '
        'is not one (M3)', () async {
      final (_, old, _) = await givenUp();
      for (final MapEntry(key: type, value: schema) in opSchemas.entries) {
        expect(
          _references.containsKey(type) || _noReferences.containsKey(type),
          isTrue,
          reason: '$type: decide which of its ids name an object (SYNC-4.3-g)',
        );
        final references = _references[type] ?? const {};
        final others = _noReferences[type] ?? const {};
        expect(references.intersection(others), isEmpty, reason: type);
        final paths = _idPaths(schema);
        expect(
          paths.toSet(),
          references.union(others),
          reason: '$type: a new id field needs a decision (SYNC-4.3-g)',
        );
        for (final path in paths) {
          final n = net.id();
          a.engine
            ..noteOwnUpload(n, net.bytes(32), replaces: old)
            ..abandonOwnUpload(n)
            ..enqueue([_opWith(type, path, n, net.id)], nowMs: 0);
          expect(
            _idAt(a.engine.pendingOps().last, path),
            references.contains(path) ? old : n,
            reason: '$type.$path',
          );
        }
      }
    });

    for (final grouped in [false, true]) {
      test('its own registration${grouped ? ' in a group' : ''} keeps the id '
          'and ends the pair: what is queued behind it names the new object '
          '(R2, M1)', () async {
        final (node, _, n) = await givenUp();
        final add = objectAdd(net, n);
        if (grouped) {
          a.engine.enqueueRegistration(
            containerId: net.id(),
            msgDate: net.clock,
            records: [
              // SYNC-4.5-b: a file and its node are in one record.
              [add, ...references(node, n)],
            ],
            nowMs: 0,
          );
        } else {
          a.engine.enqueue([add, ...references(node, n)], nowMs: 0);
        }
        expect(
          cborEncode(a.engine.pendingOps().first.toCbor()),
          cborEncode(add.toCbor()),
        );
        expectReferences(n);
        a.engine.enqueue(references(node, n), nowMs: 0);
        expectReferences(n);
      });
    }

    /// The three files of a container are re-encrypted by A; the record of
    /// the last one is a group of its own.
    Future<({Uint8List old, Uint8List now})> rotatedInTwoRecords() async {
      await uploadContainer();
      await rotate();
      await both();
      expect(await reenc(a).run(), 3);
      final last = rows(
        a,
        'SELECT local_id, grp, op FROM pending_ops ORDER BY local_id',
      ).last;
      a.engine.sql
        ..exec(
          'INSERT INTO pending_groups(container, msg_date, sent_local) '
          'SELECT container, msg_date, sent_local FROM pending_groups '
          'WHERE grp = ?',
          [last['grp']],
        )
        ..exec(
          'UPDATE pending_ops SET grp = (SELECT max(grp) FROM pending_groups) '
          'WHERE local_id = ?',
          [last['local_id']],
        );
      final o = Op.fromCbor(cborDecode(last['op']! as Uint8List)) as KnownOp;
      return (old: o.id('old_object_id'), now: o.id('new_object_id'));
    }

    /// The first record reaches the channel.
    Future<void> firstRecord() async {
      await a.pull();
      expect(a.push(), isTrue);
      await a.pull();
    }

    Future<void> expectRecovered(({Uint8List old, Uint8List now}) f) async {
      await both();
      expect(a.engine.pendingOps(), isEmpty);
      for (final d in [a, b]) {
        expect(objectState(d.engine.sql, f.now), 0);
        expect(
          rows(
            d,
            'SELECT object_id FROM nodes WHERE kind = 2',
          ).where((r) => hexOf(r['object_id']! as Uint8List) == hexOf(f.now)),
          hasLength(1),
          reason: 'the recovered file opens the object of the directory',
        );
      }
      expect(a.hash, b.hash);
    }

    for (final collected in [false, true]) {
      test(
        'a group dropped after 12 hours, then recovered by captions on '
        'this device, the old object '
        '${collected ? 'collected' : 'still there'} (M1, SYNC-6.5-b)',
        () async {
          final f = await rotatedInTwoRecords();
          await firstRecord();
          clockMs += 13 * 3600 * 1000;
          await both();
          expect(a.engine.pendingOps(), isEmpty);
          expect(known(a, f.now), isFalse);
          if (collected) {
            expect(await reenc(a).run(), 1, reason: 're-encrypted once more');
            await both();
            await a.run([
              op('object.gc', {'object_id': f.old}),
            ]);
            await both();
            expect(objectState(a.engine.sql, f.old), 3);
          }
          expect(
            await Recovery(engine: a.engine, channel: net).fromCaptions(),
            1,
          );
          await expectRecovered(f);
        },
      );
    }

    test('recovered by captions while the group is still queued, the group '
        'dropped later (M1)', () async {
      final f = await rotatedInTwoRecords();
      await firstRecord();
      expect(await Recovery(engine: a.engine, channel: net).fromCaptions(), 1);
      clockMs += 13 * 3600 * 1000;
      await expectRecovered(f);
    });
  });

  test('SYNC-4.3-g, item 2: a problem of the account while a new container '
      'goes up reaches the caller (D2)', () async {
    await uploadLate(3);
    await both();
    for (final e in [const SessionEnded(), ChannelUnfit(const [])]) {
      final ch = _SlowChannel(net)..refuse = e;
      final r = Reencryptor(
        engine: a.engine,
        channel: ch,
        containers: ContainerRepacker(
          engine: a.engine,
          channel: ch,
          nowMs: () => clockMs,
        ),
      );
      await expectLater(r.runHidden(), throwsA(same(e)));
    }
    expect(await reenc(a).runHidden(), 3, reason: 'taken by the next window');
    await both();
    expect(remaining(a), 0);
  });

  test('SYNC-4.3-g, item 3: a file adopted by its first document keeps its '
      'keys after a key change (R3)', () async {
    files['f0'] = MemorySource(patternBytes(1000, 1));
    t.enqueueUpload(assetKey: 'f0', name: 'f0.bin');
    slow.lost = () async => throw _Killed();
    await expectLater(t.runAll(), throwsA(isA<_Killed>()));
    await rotateOnB();
    expect(
      await Recovery(
        engine: b.engine,
        channel: net,
      ).adoptOrphans(net.clock + 25 * 3600),
      1,
    );
    await b.settle();
    await read(a);
    await a.settle();
    final first = rows(a, 'SELECT object_id FROM objects').single;
    await t.runAll();
    await both();
    for (final d in [a, b]) {
      expect(rows(d, 'SELECT object_id FROM objects'), [first]);
    }
    expect(
      rows(a, 'SELECT * FROM own_uploads WHERE abandoned = 1'),
      isEmpty,
      reason: 'the live object is not given up',
    );
    expect(a.hash, b.hash);
  });

  test('SYNC-4.3-g, item 3: the first document of a file, sealed under the '
      'old key, arrives after the registration (C4)', () async {
    files['f0'] = MemorySource(patternBytes(1000, 1));
    t.enqueueUpload(assetKey: 'f0', name: 'f0.bin');
    slow
      ..during = rotate
      ..hold = true;
    await t.runAll();
    await both();
    expect(a.engine.pendingPartDeletions(), isEmpty);
    await slow.deliver!();
    await both();
    final late = net.documents.keys.last;
    final fk = openPartCaption(
      crypto: a.engine.crypto,
      keys: a.engine.keys,
      entry: (await net.getMessages([late])).single!,
    )!.caption.fk!;
    for (final d in [a, b]) {
      expect(fileNames(d), {'f0.bin'});
      final o = rows(d, 'SELECT * FROM objects WHERE type = 1').single;
      expect(o['fk'], isNot(fk), reason: 'the old key opens that one');
    }
    expect(a.engine.pendingPartDeletions(), [late]);
    expect(remaining(a), 0);
  });

  group('SYNC-4.3-g, item 2: the new object is an own upload', () {
    test('lost answers leave documents to delete, not files to adopt '
        '(N3, SYNC-10-b)', () async {
      await uploadPlain(['x']);
      await rotate();
      await both();
      final ch = _SlowChannel(net)..lose = 2;
      final r = Reencryptor(engine: a.engine, channel: ch);
      for (var i = 0; i < 2; i++) {
        await expectLater(r.run(), throwsA(isA<NetworkError>()));
      }
      expect(await r.run(), 1);
      await both();
      expect(remaining(a), 0);
      expect(a.engine.pendingPartDeletions(), hasLength(2));
    });

    test('killed before the operation is queued: given up by the next run '
        '(N3)', () async {
      await uploadPlain(['x']);
      await rotate();
      await both();
      final fk = net.bytes(32), id = net.bytes(16);
      final old = rows(a, 'SELECT object_id FROM objects').single;
      a.engine.noteOwnUpload(id, fk, replaces: old['object_id']! as Uint8List);
      expect(await reenc(a).run(), 1);
      expect(
        rows(a, 'SELECT * FROM own_uploads WHERE abandoned = 1').single,
        containsPair('object_id', id),
      );
    });

    test('nothing is given up before the channel is read to the end: the '
        'operation may lie further on (N3)', () async {
      await uploadPlain(['x']);
      await rotate();
      await both();
      final old = rows(a, 'SELECT object_id FROM objects').single;
      a.engine.noteOwnUpload(
        net.bytes(16),
        net.bytes(32),
        replaces: old['object_id']! as Uint8List,
      );
      final r = Reencryptor(
        engine: a.engine,
        channel: net,
        containers: ContainerRepacker(
          engine: a.engine,
          channel: net,
          nowMs: () => clockMs,
          readToEnd: () => false,
        ),
      );
      expect(await r.run(), 0);
      expect(rows(a, 'SELECT * FROM own_uploads WHERE abandoned = 1'), isEmpty);
    });

    test('an upload another run is working on is not given up (R3)', () async {
      await uploadLate(1);
      await both();
      final ch = _SlowChannel(net);
      ch.during = () async => expect(await reenc(a).runHidden(), 0);
      final r = Reencryptor(engine: a.engine, channel: ch);
      expect(await r.run(), 1);
      expect(rows(a, 'SELECT * FROM own_uploads WHERE abandoned = 1'), isEmpty);
      await both();
      expect(remaining(a), 0);
      expect(a.engine.pendingPartDeletions(), isEmpty);
    });

    test('the rotation screen and the window at once: one upload per object '
        '(N4)', () async {
      await uploadLate(1);
      await both();
      final ch = _SlowChannel(net);
      Reencryptor r() => Reencryptor(engine: a.engine, channel: ch);
      final done = await Future.wait([r().runHidden(), r().run()]);
      expect(done.reduce((x, y) => x + y), 1);
      expect(ch.sent, 1);
      expect(await r().run(), 0, reason: 'its operation is queued');
      await both();
      expect(remaining(a), 0);
      expect(a.hash, b.hash);
    });
  });

  test('SYNC-4.3-g, item 2: the window gives up the new container an '
      'interrupted run left (N7)', () async {
    await uploadLate(3);
    await both();
    final ch = _SlowChannel(net)..lose = 1;
    final r = Reencryptor(
      engine: a.engine,
      channel: ch,
      containers: ContainerRepacker(
        engine: a.engine,
        channel: ch,
        nowMs: () => clockMs,
      ),
    );
    expect(await r.runHidden(), 0);
    final left = lastOwnUpload();
    expect(await r.runHidden(), 3);
    expect(
      rows(a, 'SELECT object_id FROM own_uploads WHERE abandoned = 1'),
      contains(containsPair('object_id', left)),
    );
    await both();
    expect(remaining(a), 0);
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
          expect(known(d, old), isFalse, reason: 'new keys');
        }
        expect(remaining(a), 0);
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
      final first = ownObject();
      await t.runAll();
      await both();
      expect(known(a, first), isFalse, reason: 'its key was visible (C4)');
      expect(fileNames(a), {'f0.bin'});
      expect(remaining(a), 0);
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
