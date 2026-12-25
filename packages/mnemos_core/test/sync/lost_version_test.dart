// Operations queued behind the registration of a container that is late
// (SYNC-4.5-h) or that another device made first (SYNC-4.5-i).
//
// MNEMOS_LOST_RUNS sets the number of random histories (default 100),
// MNEMOS_LOST_SEED runs one seed.
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_core/src/crypto/bytes.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

/// The next document arrives, its answer is lost.
final class _Net extends SimNet {
  _Net({super.seed});
  bool loseAnswer = false;

  @override
  Future<SentMessage> sendPart(
    String fileName,
    int length,
    Stream<List<int>> data, {
    required Future<String> Function() caption,
  }) async {
    final sent = await super.sendPart(fileName, length, data, caption: caption);
    if (!loseAnswer) return sent;
    loseAnswer = false;
    throw const ChannelNotFound('reported failed after it arrived');
  }
}

void main() {
  setUpAll(initCrypto);

  late _Net net;
  late SimDevice a, b;
  late FileTransfers t;
  late Map<String, LocalSource> files;
  var clockMs = 0;

  /// The app of A starts, or starts again over the same database.
  void start([SimDevice? old]) {
    a = SimDevice(
      net,
      'A',
      id: old?.deviceId,
      keyVersion: old?.engine.keyVersion ?? 1,
      database: old?.db,
      nowMs: () => clockMs,
    )..lastId = old?.lastId ?? 0;
    t = FileTransfers(
      engine: a.engine,
      backend: net,
      scheduler: TransferScheduler(
        policy: const TransferPolicy(backupWifiOnly: false),
        nowMs: () => clockMs,
        sleep: (d) async => clockMs += d.inMilliseconds,
      ),
      sources: (k) => files[k],
      sinks: (k, {required resumeAt}) async => MemorySink(),
      nowMs: () => clockMs,
    );
  }

  void restart() => start(a);

  Future<void> begin(int seed) async {
    net = _Net(seed: seed);
    clockMs = net.clock * 1000;
    files = {};
    start();
    b = SimDevice(net, 'B', nowMs: () => clockMs);
    await a.run([register(a)]);
    await b.run([register(b)]);
    await a.pull();
  }

  void end() {
    a.dispose();
    b.dispose();
  }

  List<Map<String, Object?>> rows(SimDevice d, String sql) =>
      d.engine.sql.select(sql).toList();

  /// Three files go up as one container; its registration is queued.
  /// Returns the own node of `f0.bin`.
  Future<Uint8List> uploadThree() async {
    final batch = t.newBatch();
    for (var i = 0; i < 3; i++) {
      files['f$i'] = MemorySource(patternBytes(1000, 1 + i));
      t.enqueueUpload(assetKey: 'f$i', name: 'f$i.bin', batch: batch);
    }
    await t.runAll();
    expect(rows(a, 'SELECT * FROM pending_groups'), hasLength(1));
    return a.engine
        .pendingOps()
        .firstWhere((o) => o.fields['name'] == 'f0.bin')
        .id('node_id');
  }

  var edits = 0;
  Future<Uint8List> newVersion(Uint8List node, Uint8List base) async {
    final k = 'v${edits++}';
    files[k] = MemorySource(patternBytes(1234, 7 + edits));
    t.enqueueUpload(
      assetKey: k,
      name: 'f0.bin',
      nodeId: node,
      replaceNodeId: node,
      baseObjectId: base,
    );
    await t.runAll();
    return a.engine
        .pendingOps()
        .lastWhere((o) => o.type == 'node.version')
        .id('object_id');
  }

  Uint8List objectOf(Uint8List node) => a.engine
      .pendingOps()
      .firstWhere(
        (o) => o.type == 'node.create' && bytesEqual(o.id('node_id'), node),
      )
      .id('object_id');

  void later(int hours) {
    clockMs += hours * 3600 * 1000;
    net.clock += hours * 3600;
  }

  Future<void> both() async {
    for (var i = 0; i < 3; i++) {
      await a.settle();
      await b.settle();
    }
    await a.pull();
    expect(a.stopped, isNull);
    expect(b.stopped, isNull);
    expect(a.hash, b.hash);
  }

  int? state(Uint8List o) =>
      b.engine.sql.one('SELECT state FROM objects WHERE object_id = ?', [
            o,
          ])?['state']
          as int?;

  Map<String, Object?> node(Uint8List id) => nodeRow(b.engine.sql, id)!;

  int filesOf(SimDevice d) =>
      rows(d, 'SELECT * FROM nodes WHERE kind = 2 AND purged = 0').length;

  /// B registers [ops] of A with nodes of its own, in one record.
  Future<List<Uint8List>> adopt(List<KnownOp> ops) async {
    final made = <Uint8List>[];
    await b.run([
      for (final o in ops)
        if (o.type == 'node.create')
          op('node.create', {
            ...o.fields,
            'node_id': (made..add(net.id())).last,
          })
        else
          o,
    ]);
    return made;
  }

  KnownOp reencrypt(Uint8List old) => op('object.reencrypt', {
    'old_object_id': old,
    'new_object_id': net.id(),
    'fk': net.bytes(32),
    'parts': [
      {'msg_id': net.postDocument(), 'part_hash': net.bytes(32)},
    ],
  });

  group('one file', () {
    setUp(() => begin(11));
    tearDown(end);

    for (final gone in [false, true]) {
      test('SYNC-4.5-h: a registration 13 hours old and a new version behind '
          'it arrive${gone ? ' without the sources' : ''}', () async {
        final x = await uploadThree();
        final v2 = await newVersion(x, objectOf(x));
        if (gone) files.clear();
        later(13);
        restart();
        await both();
        expect(state(v2), 0);
        expect(node(x)['object_id'], v2);
        expect(rows(b, 'SELECT * FROM versions'), hasLength(4));
        expect(filesOf(b), 3);
        expect(a.engine.pendingOps(), isEmpty);
      });
    }

    test('SYNC-4.5-h: rename, trash and date behind a registration 13 hours '
        'old arrive', () async {
      final x = await uploadThree();
      final o = objectOf(x);
      final own = [
        for (final o in a.engine.pendingOps())
          if (o.type == 'node.create') o.id('node_id'),
      ];
      a.engine.enqueue([
        op('node.rename', {'node_id': own[0], 'name': 'new.bin'}),
        op('node.trash', {'node_id': own[1]}),
        op('media.edit', {'object_id': o, 'taken_at': 5000}),
      ], nowMs: clockMs);
      later(13);
      await both();
      expect(filesOf(b), 3);
      expect(node(own[0])['name'], 'new.bin');
      expect(node(own[1])['trashed_at'], isNotNull);
      expect(
        rows(b, 'SELECT * FROM media WHERE taken_at = 5000'),
        hasLength(1),
      );
    });

    test('SYNC-4.5-h: the main key changed before the late registration: the '
        'file and its new version arrive', () async {
      final x = await uploadThree();
      final v2 = await newVersion(x, objectOf(x));
      later(13);
      await b.pull();
      net.masters[2] = net.bytes(32);
      await b.run([
        op('keys.rotate', {'new_version': 2, 'keys_hash': net.bytes(32)}),
      ]);
      await b.pull();
      b.enterPassword();
      await a.pull();
      a.enterPassword();
      await both();
      expect(node(x)['object_id'], v2);
      expect(state(v2), 0);
      expect(filesOf(b), 3);
    });

    test('SYNC-4.5-i, item 5: the same content uploaded by another device '
        'meanwhile and placed by its check: a second file, nothing '
        'lost', () async {
      final x = await uploadThree();
      final v2 = await newVersion(x, objectOf(x));
      later(25);
      final (_, obj) = await b.uploadFile('other.bin', patternBytes(1000, 1));
      // SYNC-10-e, item 3: a node on the live object, not a registration.
      b.enqueue([fileNode(net.id(), null, 'f0.bin', obj.objectId)]);
      await b.settle();
      await both();
      expect(filesOf(b), 5);
      expect(node(x)['object_id'], v2);
      expect(node(x)['name'], 'f0 (2).bin');
      expect(rows(b, 'SELECT * FROM objects WHERE state <> 0'), isEmpty);
    });

    test('SYNC-4.5-h, INVARIANTS rule 15: an own packed version already '
        'applied as a conflict copy is not sent again', () async {
      final x = await uploadThree();
      await both();
      await b.run([
        op('setting.set', {
          'scope': 'profile',
          'key': 'conflicts',
          'value': 'copy',
        }),
      ]);
      await a.pull();
      final batch = t.newBatch();
      for (var i = 0; i < 2; i++) {
        files['p$i'] = MemorySource(patternBytes(700 + i, 40));
        t.enqueueUpload(
          assetKey: 'p$i',
          name: 'f0.bin',
          nodeId: x,
          replaceNodeId: x,
          baseObjectId: net.id(),
          batch: batch,
        );
      }
      await t.runAll();
      await a.pull();
      expect(a.push(), isTrue);
      await a.pull();
      expect(a.engine.pendingOps(), isEmpty);
    });

    test('SYNC-4.5-i, item 4: the answer to the container was lost and '
        'another device registered it: the task settles its nodes and '
        'nothing goes up again', () async {
      final x = await uploadThree();
      await both();
      net.loseAnswer = true;
      final batch = t.newBatch();
      for (final (i, replace) in [true, false].indexed) {
        files['q$i'] = MemorySource(patternBytes(800 + i, 50));
        t.enqueueUpload(
          assetKey: 'q$i',
          name: 'q$i.bin',
          nodeId: replace ? x : null,
          replaceNodeId: replace ? x : null,
          baseObjectId: replace ? node(x)['object_id']! as Uint8List : null,
          batch: batch,
        );
      }
      await t.runAll();
      expect(a.engine.pendingOps(), isEmpty);
      expect(t.pendingUploads(), isNotEmpty);
      later(25);
      await b.settle();
      await Recovery(engine: b.engine, channel: net).fromCaptions();
      await b.settle();
      await a.pull();
      final docs = rows(a, 'SELECT * FROM own_parts').length;
      restart();
      await t.runAll();
      await both();
      expect(t.pendingUploads(), isEmpty);
      expect(rows(a, 'SELECT * FROM own_parts').length, docs);
      final size = b.engine.sql.one(
        'SELECT o.size FROM nodes n JOIN objects o USING (object_id) '
        'WHERE n.node_id = ?',
        [x],
      )!['size'];
      expect(size, 800);
      expect(filesOf(b), 5);
      expect(a.engine.pendingPartDeletions(), isEmpty);
    });

    for (final sealed in [false, true]) {
      final how = 'own registration ${sealed ? 'sealed' : 'queued'}';
      void seal() {
        if (sealed) a.engine.nextOutgoing(caughtUp: true, nowMs: clockMs);
        later(25);
      }

      void unseal() {
        if (sealed) a.engine.resetUnconfirmedSends();
      }

      test('SYNC-4.5-i: another device registered the container first, $how: '
          'what is queued behind goes on with its nodes, also after a '
          'restart', () async {
        final x = await uploadThree();
        final ops = a.engine.pendingOps();
        final own = [
          for (final o in ops)
            if (o.type == 'node.create') o.id('node_id'),
        ];
        final album = net.id();
        a.engine.enqueue([
          op('node.rename', {'node_id': own[1], 'name': 'new.bin'}),
          op('node.trash', {'node_id': own[2]}),
          op('album.create', {'album_id': album, 'name': 'album'}),
          op('album.add', {
            'album_id': album,
            'node_ids': [own[1]],
          }),
        ], nowMs: clockMs);
        final v2 = await newVersion(x, objectOf(x));
        seal();
        final made = await adopt(ops);
        restart();
        unseal();
        await both();
        expect(filesOf(b), 3);
        expect(node(made[0])['object_id'], v2);
        expect(rows(b, 'SELECT * FROM conflicts'), isEmpty);
        expect(node(made[1])['name'], 'new.bin');
        expect(node(made[2])['trashed_at'], isNotNull);
        expect(
          rows(b, 'SELECT node_id FROM album_items').single['node_id'],
          made[1],
        );
        expect(
          rows(a, 'SELECT node_id FROM local_assets').map((r) => r['node_id']),
          everyElement(anyOf([for (final m in made) equals(m)])),
        );

        // A screen opened before still names the own node.
        restart();
        a.engine.enqueue([
          op('node.rename', {'node_id': x, 'name': 'late.bin'}),
        ], nowMs: clockMs);
        final v3 = await newVersion(x, v2);
        await both();
        expect(node(made[0])['name'], 'late.bin');
        expect(node(made[0])['object_id'], v3);
        expect(filesOf(b), 3);
      });

      for (final mode in ['ask', 'copy']) {
        test('SYNC-4.5-i, item 3: new versions packed in a container another '
            'device registered as new files, $how, conflicts "$mode": the '
            'files get them, once', () async {
          final x = await uploadThree();
          final o = objectOf(x);
          await both();
          await b.run([
            op('setting.set', {
              'scope': 'profile',
              'key': 'conflicts',
              'value': mode,
            }),
          ]);
          await a.pull();
          final batch = t.newBatch();
          for (final (i, base) in [o, net.id()].indexed) {
            files['p$i'] = MemorySource(patternBytes(700 + i, 40));
            t.enqueueUpload(
              assetKey: 'p$i',
              name: 'f0.bin',
              nodeId: x,
              replaceNodeId: x,
              baseObjectId: base, // the second one is a conflict
              batch: batch,
            );
          }
          await t.runAll();
          final ops = a.engine.pendingOps();
          seal();
          await b.run([
            for (final o in ops)
              if (o.type == 'node.version')
                fileNode(net.id(), null, 'f0.bin', o.id('object_id'))
              else
                o,
          ]);
          unseal();
          await both();
          final v = [
            for (final o in ops)
              if (o.type == 'node.version') o.id('object_id'),
          ];
          expect(node(x)['object_id'], v[0]);
          expect(
            rows(b, 'SELECT object_id FROM conflicts').map((r) => r.values),
            mode == 'ask'
                ? [
                    [v[1]],
                  ]
                : isEmpty,
          );
          // Three files, two of the other device, the conflict copy.
          expect(filesOf(b), mode == 'ask' ? 5 : 6);
          expect(a.engine.pendingOps(), isEmpty);
        });
      }

      test('SYNC-4.5-i, item 1: the adopted file was re-encrypted since, '
          '$how: the new version is current, no conflict', () async {
        final x = await uploadThree();
        final ops = a.engine.pendingOps();
        final o = objectOf(x);
        final v2 = await newVersion(x, o);
        seal();
        final made = await adopt(ops);
        net.clock += 60;
        await b.run([reencrypt(o)]);
        unseal();
        await both();
        expect(node(made[0])['object_id'], v2);
        expect(rows(b, 'SELECT * FROM conflicts'), isEmpty);
        expect(filesOf(b), 3);
      });

      test('SYNC-4.5-i, item 2, INVARIANTS rule 14: the adopted file was '
          'deleted for good, $how: the new version is kept in '
          '«Потерянные»', () async {
        final x = await uploadThree();
        final ops = a.engine.pendingOps();
        final v2 = await newVersion(x, objectOf(x));
        seal();
        final made = await adopt(ops);
        await b.run([
          op('node.purge', {'node_id': made[0]}),
        ]);
        unseal();
        await both();
        expect(state(v2), 0);
        final lost = rows(
          b,
          'SELECT * FROM nodes WHERE purged = 0 AND kind = 2',
        ).where((r) => bytesEqual(r['object_id']! as Uint8List, v2));
        expect(lost.single['parent_id'], lostFolderId);
      });

      test('SYNC-4.5-i, item 3: the other device registered the files '
          'without nodes, $how: the own nodes are made and the new version '
          'is current', () async {
        final x = await uploadThree();
        final ops = a.engine.pendingOps();
        final v2 = await newVersion(x, objectOf(x));
        seal();
        await b.run([
          for (final o in ops)
            if (o.type == 'object.add') o,
        ]);
        unseal();
        await both();
        expect(node(x)['object_id'], v2);
        expect(filesOf(b), 3);
        expect(rows(b, 'SELECT * FROM objects WHERE state = 2'), isEmpty);
      });

      test('SYNC-4.5-i, item 2: the adoption arrives in a snapshot, '
          '$how', () async {
        final x = await uploadThree();
        final ops = a.engine.pendingOps();
        final v2 = await newVersion(x, objectOf(x));
        seal();
        final made = await adopt(ops);
        await b.snapshots.publish();
        await a.join();
        expect(a.engine.loadedSnapshotUpto, isNotNull);
        unseal();
        await both();
        expect(node(made[0])['object_id'], v2);
        expect(filesOf(b), 3);
      });
    }
  });

  // ------------------------------------------------------- random histories

  Future<String?> history(int seed) async {
    final rnd = Random(seed);
    final contents = <int>{}; // sizes of finished uploads, all different
    final own = <Uint8List>[]; // file nodes as A made them
    final names = <String, String>{}; // hex own node -> last name A gave
    final base = <String, Uint8List>{}; // hex own node -> its last object
    var n = 0;
    void note() {
      for (final o in a.engine.pendingOps()) {
        if (o.type == 'object.add' && o.integer('type') == 1) {
          contents.add(o.integer('size'));
        }
        if (o.type == 'node.create' && o.integer('kind') == 2) {
          final id = o.id('node_id');
          if (own.any((e) => bytesEqual(e, id))) continue;
          own.add(id);
          base[hexOf(id)] = o.id('object_id');
        }
        if (o.type == 'node.version') {
          base[hexOf(o.id('node_id'))] = o.id('object_id');
        }
      }
    }

    for (var step = 0; step < 30; step++) {
      switch (rnd.nextInt(11)) {
        case 0 || 1: // new small files, one container
          final batch = t.newBatch();
          for (var i = 2 + rnd.nextInt(3); i > 0; i--) {
            final k = 'n${n++}';
            files[k] = MemorySource(patternBytes(300 + n, seed + n));
            t.enqueueUpload(assetKey: k, name: '$k.bin', batch: batch);
          }
          await t.runAll();
        case 2 || 3 when own.isNotEmpty: // new versions, alone or packed
          final batch = rnd.nextBool() ? t.newBatch() : null;
          for (var i = 0; i < 2; i++) {
            final x = own[rnd.nextInt(own.length)];
            final k = 'v${n++}';
            files[k] = MemorySource(patternBytes(300 + n, seed + n));
            t.enqueueUpload(
              assetKey: k,
              name: '$k.bin',
              nodeId: x,
              replaceNodeId: x,
              baseObjectId: base[hexOf(x)],
              batch: batch,
            );
          }
          await t.runAll();
        case 4 when own.isNotEmpty:
          final x = own[rnd.nextInt(own.length)];
          final name = names[hexOf(x)] = 'r${n++}';
          a.engine.enqueue([
            op('node.rename', {'node_id': x, 'name': name}),
          ], nowMs: clockMs);
        case 5:
          later(1 + rnd.nextInt(30));
        case 6: // sealed; the send fails before or after the channel
          await a.pull();
          final lost = rnd.nextBool();
          a.push(lost: lost, lostAfterPost: !lost);
        case 7:
          await a.settle();
        case 8: // B registers whatever it finds
          await b.settle();
          await Recovery(engine: b.engine, channel: net).fromCaptions();
          await b.settle();
        case 9:
          restart();
        case 10: // B re-encrypts a file
          await b.settle();
          final live = rows(
            b,
            'SELECT object_id FROM objects WHERE state = 0 AND type = 1',
          );
          if (live.isEmpty) break;
          net.clock += 1;
          clockMs += 1000;
          await b.run([
            reencrypt(
              live[rnd.nextInt(live.length)]['object_id']! as Uint8List,
            ),
          ]);
      }
      note();
    }
    restart();
    await t.runAll();
    note();
    await both();
    if (a.engine.pendingOps().isNotEmpty) return 'the queue is not empty';
    final held = {
      for (final r in rows(
        b,
        'SELECT o.size FROM objects o JOIN versions v '
        'ON v.object_id = o.object_id WHERE o.state = 0',
      ))
        r['size'],
    };
    final lost = contents.difference(held).length;
    if (lost > 0) return '$lost contents lost';
    final shown = {
      for (final r in rows(b, 'SELECT name FROM nodes')) r['name'],
    };
    for (final name in names.values) {
      if (!shown.contains(name)) return 'the name $name is lost';
    }
    return null;
  }

  final one = int.tryParse(Platform.environment['MNEMOS_LOST_SEED'] ?? '');
  final runs = int.parse(Platform.environment['MNEMOS_LOST_RUNS'] ?? '100');

  test('SYNC-4.5-h, SYNC-4.5-i: random histories with edits behind a late or '
      'overtaken registration lose no content and no name', () async {
    final failed = <String>[];
    for (final seed in one != null ? [one] : List.generate(runs, (i) => i)) {
      await begin(1000 + seed);
      try {
        final r = await history(seed);
        if (r != null) failed.add('$seed: $r');
      } on TestFailure catch (e) {
        failed.add('$seed: ${e.message}');
      } finally {
        end();
      }
    }
    expect(failed, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 5)));
}
