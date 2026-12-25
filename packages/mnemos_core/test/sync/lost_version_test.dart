// Operations queued behind the registration of a container that is late
// (SYNC-4.5-h) or that another device made first (SYNC-4.5-i).
//
// MNEMOS_LOST_RUNS sets the number of random histories (default 60)
// from MNEMOS_LOST_FROM on, MNEMOS_LOST_SEED runs one seed.
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_core/src/crypto/bytes.dart';
import 'package:sqlite3/sqlite3.dart';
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
  var readsToEnd = true;

  /// The app of A starts, or starts again over the same database.
  void start([SimDevice? old, Uint8List? id]) {
    a = SimDevice(
      net,
      'A',
      id: id ?? old?.deviceId,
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
      readChannel: () async {
        await a.pull();
        return readsToEnd && a.stopped == null;
      },
    );
  }

  void restart() => start(a);

  /// The app of A dies between settling a group and sealing it.
  void cutOff() {
    a.db.execute(
      'CREATE TRIGGER cut BEFORE INSERT ON pending_records '
      "BEGIN SELECT RAISE(ABORT, 'cut'); END",
    );
    try {
      a.push();
    } on SqliteException catch (_) {}
    a.db.execute('DROP TRIGGER cut');
    restart();
  }

  /// A copy of the database of A as it is now; calling the result starts A
  /// from it (SYNC-5.5-o).
  Future<void Function()> copyOfA() async {
    final copy = sqlite3.openInMemory();
    await a.db.backup(copy, nPage: -1).drain<void>();
    final lastId = a.lastId;
    return () {
      final old = a;
      a = SimDevice(
        net,
        'A',
        id: old.deviceId,
        keyVersion: old.engine.keyVersion,
        database: copy,
        nowMs: () => clockMs,
      )..lastId = lastId;
      old.dispose();
      restart();
      a.engine.resetUnconfirmedSends();
    };
  }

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
        expect(rows(b, 'SELECT * FROM conflicts'), isEmpty);
        expect(
          rows(a, 'SELECT node_id FROM local_assets').map((r) => r['node_id']),
          everyElement(anyOf([for (final m in made) equals(m)])),
        );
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

  group('found by the review of PR 142', () {
    setUp(() => begin(12));
    tearDown(end);

    List<KnownOp> ofType(List<KnownOp> ops, String type) => [
      for (final o in ops)
        if (o.type == type) o,
    ];

    Object? sizeOf(Uint8List file) => b.engine.sql.one(
      'SELECT o.size FROM nodes n JOIN objects o USING (object_id) '
      'WHERE n.node_id = ? AND o.state = 0',
      [file],
    )?['size'];

    /// Two files, applied, and a new version of each (700 and 701 bytes)
    /// packed in one container, not registered yet. Returns the files and
    /// the queue.
    Future<(List<Uint8List>, List<KnownOp>)> packedVersions() async {
      final batch = t.newBatch();
      for (var i = 0; i < 2; i++) {
        files['f$i'] = MemorySource(patternBytes(1000, 1 + i));
        t.enqueueUpload(assetKey: 'f$i', name: 'f$i.bin', batch: batch);
      }
      await t.runAll();
      final made = ofType(a.engine.pendingOps(), 'node.create');
      await both();
      final next = t.newBatch();
      for (final (i, c) in made.indexed) {
        files['v$i'] = MemorySource(patternBytes(700 + i, 40));
        t.enqueueUpload(
          assetKey: 'v$i',
          name: 'f$i.bin',
          nodeId: c.id('node_id'),
          replaceNodeId: c.id('node_id'),
          baseObjectId: c.id('object_id'),
          batch: next,
        );
      }
      await t.runAll();
      return ([for (final c in made) c.id('node_id')], a.engine.pendingOps());
    }

    /// B registers [ops] as separate files.
    Future<List<Uint8List>> adoptVersions(List<KnownOp> ops) async {
      final made = <Uint8List>[];
      await b.run([
        for (final o in ops)
          if (o.type == 'node.version')
            fileNode(
              (made..add(net.id())).last,
              null,
              'f.bin',
              o.id('object_id'),
            )
          else
            o,
      ]);
      return made;
    }

    for (final names in [
      ['LICENSE', 'LICENSE'],
      ['a.bin', 'b.bin'],
    ]) {
      test(
        'SYNC-4.5-i, item 1, SYNC-10-e: equal files $names of one container, '
        'registered in one second and re-encrypted: no edit lands on '
        'another file',
        () async {
          for (var seed = 0; seed < 8; seed++) {
            if (seed > 0) {
              end();
              await begin(100 + seed);
            }
            final dirs = [net.id(), net.id()];
            await a.run([
              folder(dirs[0], null, 'one'),
              folder(dirs[1], null, 'two'),
            ]);
            final batch = t.newBatch();
            for (var i = 0; i < 2; i++) {
              files['f$i'] = MemorySource(patternBytes(1000, 1));
              t.enqueueUpload(
                assetKey: 'f$i',
                name: names[i],
                parentId: dirs[i],
                path: '${['one', 'two'][i]}/${names[i]}',
                batch: batch,
              );
            }
            await t.runAll();
            final ops = a.engine.pendingOps();
            final own = ofType(ops, 'node.create');
            a.engine.enqueue([
              op('node.trash', {'node_id': own[0].id('node_id')}),
              op('node.rename', {
                'node_id': own[1].id('node_id'),
                'name': 'kept.txt',
              }),
            ], nowMs: clockMs);
            later(25);
            final List<Uint8List> made;
            if (seed < 4) {
              made = await adopt(ops);
            } else {
              // By the integrity check itself (SYNC-10-e).
              await b.pull();
              await Recovery(
                engine: b.engine,
                channel: net,
              ).adoptOrphans(clockMs ~/ 1000);
              await b.settle();
              made = [
                for (final o in own)
                  b.engine.sql.one(
                        'SELECT node_id FROM nodes WHERE '
                        'object_id = ?',
                        [o.id('object_id')],
                      )!['node_id']!
                      as Uint8List,
              ];
            }
            net.clock += 60;
            await b.run([for (final o in own) reencrypt(o.id('object_id'))]);
            if (seed.isOdd) {
              // Item 3: the own files name the content that is alive.
              later(24 * 31);
              await b.run([
                for (final o in own)
                  op('object.gc', {'object_id': o.id('object_id')}),
              ]);
            }
            await both();
            for (final o in own) {
              expect(sizeOf(o.id('node_id')), 1000);
            }
            // The edits are on the own files; those of B are as they were.
            for (var i = 0; i < 2; i++) {
              expect(node(made[i])['trashed_at'], isNull);
              expect(node(made[i])['name'], names[i]);
            }
            expect(node(own[0].id('node_id'))['trashed_at'], isNotNull);
            expect(node(own[1].id('node_id'))['name'], 'kept.txt');
            expect(node(own[1].id('node_id'))['trashed_at'], isNull);
          }
        },
      );
    }

    test('SYNC-4.5-i, item 1: a file deduplicated later onto an object '
        'registered without a node is not taken for the own one', () async {
      final x = await uploadThree();
      final ops = a.engine.pendingOps();
      final o = objectOf(x);
      a.engine.enqueue([
        op('node.trash', {'node_id': x}),
      ], nowMs: clockMs);
      later(25);
      await b.run(ofType(ops, 'object.add'));
      net.clock += 100;
      final other = net.id();
      await b.run([fileNode(other, null, 'report of B.bin', o)]);
      await both();
      expect(node(other)['trashed_at'], isNull);
      expect(node(x)['trashed_at'], isNotNull);
    });

    test('SYNC-4.5-i, item 1: an older file that got the object as a '
        'version in the second of its registration is not taken for the own '
        'one', () async {
      final (old, obj) = await b.uploadFile('old.bin', patternBytes(1300, 9));
      await b.settle();
      final x = await uploadThree();
      final ops = a.engine.pendingOps();
      a.engine.enqueue([
        op('node.trash', {'node_id': x}),
      ], nowMs: clockMs);
      later(25);
      await b.run([
        ...ofType(ops, 'object.add'),
        op('node.version', {
          'node_id': old,
          'object_id': objectOf(x),
          'base_object_id': obj.objectId,
          'modified_at': 0,
        }),
      ]);
      await both();
      expect(node(old)['trashed_at'], isNull);
      expect(node(x)['trashed_at'], isNotNull);
    });

    test('SYNC-4.5-i, item 1: of two equal files only one got a node, and it '
        'was re-encrypted: it is not taken for the other one', () async {
      final batch = t.newBatch();
      for (var i = 0; i < 2; i++) {
        files['f$i'] = MemorySource(patternBytes(1000, 1));
        t.enqueueUpload(assetKey: 'f$i', name: 'f$i.bin', batch: batch);
      }
      await t.runAll();
      final ops = a.engine.pendingOps();
      final own = ofType(ops, 'node.create');
      a.engine.enqueue([
        op('node.trash', {'node_id': own[0].id('node_id')}),
      ], nowMs: clockMs);
      later(25);
      final other = net.id();
      await b.run([
        ...ofType(ops, 'object.add'),
        fileNode(other, null, 'f1.bin', own[1].id('object_id')),
      ]);
      net.clock += 60;
      await b.run([reencrypt(own[1].id('object_id'))]);
      await both();
      expect(node(other)['trashed_at'], isNull);
      expect(node(own[0].id('node_id'))['trashed_at'], isNotNull);
    });

    test('SYNC-4.5-i, item 1: a file made in the second of the registration '
        'on another object, which got this one later, is not taken for the '
        'own one', () async {
      final x = await uploadThree();
      final ops = a.engine.pendingOps();
      final o = objectOf(x);
      a.engine.enqueue([
        op('node.trash', {'node_id': x}),
      ], nowMs: clockMs);
      later(25);
      await b.pull();
      final (other, obj) = await b.uploadFile('b.bin', patternBytes(1300, 9));
      await b.run(ofType(ops, 'object.add'));
      expect(
        objectRow(b.engine.sql, o)['created_at'],
        node(other)['created_at'],
      );
      net.clock += 60;
      await b.run([
        op('node.version', {
          'node_id': other,
          'object_id': o,
          'base_object_id': obj.objectId,
          'modified_at': 0,
        }),
      ]);
      await both();
      expect(node(other)['trashed_at'], isNull);
      expect(node(x)['trashed_at'], isNotNull);
    });

    test('SYNC-4.5-i, item 3: packed versions a loaded snapshot holds, '
        're-encrypted since, are not sent again by a database restored from '
        'a copy', () async {
      final (own, _) = await packedVersions();
      final copy = sqlite3.openInMemory();
      await a.db.backup(copy, nPage: -1).drain<void>();
      await both();
      net.clock += 60;
      await b.run([
        for (final x in own) reencrypt(node(x)['object_id']! as Uint8List),
      ]);
      final (_, obj) = await b.uploadFile('b.bin', patternBytes(1300, 41));
      await b.run([
        op('node.version', {
          'node_id': own[0],
          'object_id': obj.objectId,
          'base_object_id': node(own[0])['object_id'],
          'modified_at': 0,
        }),
      ]);
      await b.snapshots.publish();
      final id = a.deviceId;
      int sent() => b.engine.sql.select(
        'SELECT 1 FROM action_log WHERE dev = ?',
        [id],
      ).length;
      final before = sent();
      a.dispose();
      a = SimDevice(net, 'A', id: id, database: copy, nowMs: () => clockMs);
      await a.join();
      expect(a.engine.loadedSnapshotUpto, isNotNull);
      await both();
      expect(sent(), before);
      expect(node(own[0])['object_id'], obj.objectId);
      expect(rows(b, 'SELECT * FROM conflicts'), isEmpty);
      expect(a.engine.pendingOps(), isEmpty);
    });

    for (final reencrypted in [false, true]) {
      test('SYNC-4.5-i, item 1: of several files on the object the one made '
          'by its registration is taken; two made in that second are not '
          'told apart${reencrypted ? ' (re-encrypted since)' : ''}, and the own '
          'node is made', () async {
        final x = await uploadThree();
        final ops = a.engine.pendingOps();
        final own = ofType(ops, 'node.create');
        a.engine.enqueue([
          for (final (i, c) in own.indexed)
            op('node.rename', {'node_id': c.id('node_id'), 'name': 'new$i'}),
        ], nowMs: clockMs);
        later(25);
        final made = <Uint8List>[for (var i = 0; i < 3; i++) net.id()];
        final twin = Uint8List(16); // the smallest id
        await b.run([
          ...ofType(ops, 'object.add'),
          for (final (i, c) in own.indexed)
            fileNode(made[i], null, 'b$i', c.id('object_id')),
          fileNode(twin, null, 'twin', own[1].id('object_id')),
        ]);
        net.clock += 100;
        if (reencrypted) await b.run([reencrypt(own[1].id('object_id'))]);
        final copy = Uint8List(16)..[15] = 1;
        await b.run([fileNode(copy, null, 'copy', objectOf(x))]);
        await both();
        expect(node(made[0])['name'], 'new0');
        expect(node(copy)['name'], 'copy');
        expect(node(made[1])['name'], 'b1');
        expect(node(twin)['name'], 'twin');
        expect(node(own[1].id('node_id'))['name'], 'new1');
        expect(node(made[2])['name'], 'new2');
        expect(filesOf(b), 6);
      });
    }

    test('SYNC-4.5-i, item 2: a date edit on the screen of the own node '
        'follows the file, queued before the other registration is read or '
        'after', () async {
      final x = await uploadThree();
      final ops = a.engine.pendingOps();
      final o = objectOf(x);
      a.engine.enqueue(
        [
          op('media.edit', {'object_id': o, 'taken_at': 5000}),
        ],
        nowMs: clockMs,
        node: x,
      );
      later(25);
      final made = await adopt(ops);
      net.clock += 60;
      await b.run([reencrypt(o)]);
      await both();
      Object? taken() => b.engine.sql.one(
        'SELECT m.taken_at FROM nodes n JOIN media m USING (object_id) '
        'WHERE n.node_id = ?',
        [made[0]],
      )?['taken_at'];
      expect(taken(), 5000);
      a.engine.enqueue(
        [
          op('media.edit', {'object_id': o, 'taken_at': 6000}),
        ],
        nowMs: clockMs,
        node: x,
      );
      await both();
      expect(taken(), 6000);
    });

    test('SYNC-4.5-i, item 3, INVARIANTS rule 14: a packed version '
        'collected meanwhile is sent all the same and its source goes up '
        'again', () async {
      final (own, ops) = await packedVersions();
      later(25);
      final extra = await adoptVersions(ops);
      await b.run([
        for (final e in extra) op('node.purge', {'node_id': e}),
      ]);
      later(24 * 40);
      await b.run([
        for (final o in ofType(ops, 'node.version'))
          op('object.gc', {'object_id': o.id('object_id')}),
      ]);
      await both();
      // Shown as missing, with the earlier content in the history.
      expect(own.map(sizeOf), [null, null]);
      expect(
        rows(b, 'SELECT * FROM versions WHERE created_by IS NOT NULL'),
        hasLength(greaterThanOrEqualTo(4)),
      );
      // SYNC-7.3-b: one source for each file, that of the lost version.
      expect(t.requeueLost(), hasLength(2));
      await t.runAll();
      await both();
      expect(own.map(sizeOf), [700, 701]);
    });

    for (final how in ['ask', 'copy', 'purged']) {
      test('SYNC-4.5-i, item 3, SYNC-7.3-b, INVARIANTS rules 14, 15: a '
          'collected packed version of a file another device changed too '
          '("$how") goes up again from its source, once', () async {
        final (own, ops) = await packedVersions();
        later(25);
        final extra = await adoptVersions(ops);
        if (how == 'purged') {
          await b.run([
            op('node.purge', {'node_id': own[0]}),
          ]);
        } else {
          final (_, obj) = await b.uploadFile('b.bin', patternBytes(1300, 41));
          await b.run([
            op('setting.set', {
              'scope': 'profile',
              'key': 'conflicts',
              'value': how,
            }),
            op('node.version', {
              'node_id': own[0],
              'object_id': obj.objectId,
              'base_object_id': node(own[0])['object_id'],
              'modified_at': 0,
            }),
          ]);
        }
        await b.run([
          for (final e in extra) op('node.purge', {'node_id': e}),
        ]);
        later(24 * 40);
        await b.run([
          for (final o in ofType(ops, 'node.version'))
            op('object.gc', {'object_id': o.id('object_id')}),
        ]);
        await both();
        expect(t.requeueLost(), hasLength(2));
        await t.runAll();
        await both();
        final at = b.engine.sql.select(
          'SELECT n.node_id, n.object_id = o.object_id AS current '
          'FROM versions v JOIN objects o USING (object_id) '
          'JOIN nodes n USING (node_id) WHERE o.size = 700 AND o.state = 0',
        );
        expect(at, hasLength(1));
        expect(
          bytesEqual(at.single['node_id']! as Uint8List, own[0]),
          how == 'ask',
        );
        expect(at.single['current'], how == 'ask' ? 0 : 1);
        expect(t.requeueLost(), isEmpty);
      });
    }

    test('SYNC-7.3-b: of several sources of a file the one with the lost '
        'content goes up again; without it the last one', () async {
      final x = await uploadThree();
      final v2 = await newVersion(x, objectOf(x));
      final lost = files.keys.last;
      await newVersion(x, v2);
      // The content the file is on now is the middle one of three.
      await both();
      await b.run([
        op('node.revert', {'node_id': x, 'object_id': v2}),
      ]);
      await both();
      a.engine.sql.exec('UPDATE objects SET state = 3 WHERE object_id = ?', [
        v2,
      ]);
      String queued() {
        final id = t.requeueLost().single;
        final item =
            cborDecode(
                  a.engine.sql.one(
                        'SELECT item FROM upload_queue WHERE id = ?',
                        [id],
                      )!['item']!
                      as Uint8List,
                )!
                as Map;
        a.engine.sql.exec('DELETE FROM upload_queue');
        return item['asset']! as String;
      }

      expect(queued(), lost);
      a.engine.sql.exec('DELETE FROM local_assets WHERE asset_key = ?', [lost]);
      expect(queued(), files.keys.last);
    });

    for (final edited in [false, true]) {
      test(
        'SYNC-4.5-i, item 3, INVARIANTS rule 14: the writer was retired, '
        'its packed versions were registered as files, re-encrypted and '
        'collected (SYNC-7.2-a): after the reconnect the files get the '
        'content that is alive${edited ? ', and a later edit makes no conflict' : ''}',
        () async {
          final (own, ops) = await packedVersions();
          later(25);
          await b.settle();
          await Recovery(engine: b.engine, channel: net).fromCaptions();
          await b.settle();
          net.clock += 60;
          final olds = [
            for (final o in ofType(ops, 'node.version')) o.id('object_id'),
          ];
          await b.run([for (final o in olds) reencrypt(o)]);
          Future<List<Uint8List>> due() async {
            await b.run([
              op('device.seen', {'upto_msg': b.engine.appliedUpto}),
            ]);
            return Maintenance(
              engine: b.engine,
              channel: net,
            ).gcCandidates(net.clock);
          }

          later(24 * 31);
          expect(await due(), isEmpty, reason: 'A is active');
          await b.run([
            op('device.retire', {'device_id': a.deviceId}),
          ]);
          final collected = await due();
          expect(collected, hasLength(2));
          await b.run([
            for (final o in collected) op('object.gc', {'object_id': o}),
          ]);
          await a.pull();
          final id = net.id();
          a.engine.prepareReconnect(
            op('device.register', {
              'device_id': id,
              'name': 'A',
              'platform': 'test',
              'rules_max': 1,
            }),
          );
          start(a, id);
          files.clear();
          if (edited) {
            // A second edit on top: no false conflict with the moved object.
            files['w'] = MemorySource(patternBytes(900, 41));
            t.enqueueUpload(
              assetKey: 'w',
              name: 'f0.bin',
              nodeId: own[0],
              replaceNodeId: own[0],
              baseObjectId: olds[0],
            );
            await t.runAll();
          }
          await both();
          expect(own.map(sizeOf), [edited ? 900 : 700, 701]);
          expect(rows(b, 'SELECT * FROM conflicts'), isEmpty);
        },
      );
    }

    test('SYNC-4.5-i, item 4: a file the other device did not take from the '
        'container goes up on its own', () async {
      final batch = t.newBatch();
      for (var i = 0; i < 3; i++) {
        files['f$i'] = MemorySource(patternBytes(1000 + i, 1 + i));
        t.enqueueUpload(assetKey: 'f$i', name: 'f$i.bin', batch: batch);
      }
      net.loseAnswer = true;
      await t.runAll();
      later(25);
      await b.settle();
      await Recovery(engine: b.engine, channel: net).fromCaptions();
      final ops = b.engine.pendingOps();
      final left = ops
          .firstWhere((o) => o.type == 'object.add' && o['size'] == 1002)
          .id('object_id');
      b.engine.sql.exec('DELETE FROM pending_ops');
      await b.run([
        for (final o in ops)
          if (!o.has('object_id') || !bytesEqual(o.id('object_id'), left)) o,
      ]);
      restart();
      await t.runAll();
      expect(t.pendingUploads(), hasLength(1));
      await t.runAll();
      await both();
      expect(t.pendingUploads(), isEmpty);
      expect(filesOf(b), 3);
      expect(
        rows(
          b,
          'SELECT size FROM objects WHERE type = 1 AND container IS NULL',
        ),
        [
          {'size': 1002},
        ],
      );
    });

    test('SYNC-4.5-i, item 2: versions on their way in a container when the '
        'own nodes are replaced: they and their sources go to the '
        'files', () async {
      await uploadThree();
      final ops = a.engine.pendingOps();
      final own = ofType(ops, 'node.create');
      final batch = t.newBatch();
      for (var i = 0; i < 2; i++) {
        files['v$i'] = MemorySource(patternBytes(700 + i, 40));
        t.enqueueUpload(
          assetKey: 'v$i',
          name: 'f$i.bin',
          nodeId: own[i].id('node_id'),
          replaceNodeId: own[i].id('node_id'),
          baseObjectId: own[i].id('object_id'),
          batch: batch,
        );
      }
      net.loseAnswer = true;
      await t.runAll();
      later(25);
      final made = await adopt(ops);
      await both();
      await t.runAll();
      expect(rows(a, 'SELECT * FROM pending_groups'), hasLength(1));
      await both();
      expect(made.take(2).map(sizeOf), [700, 701]);
      expect(filesOf(b), 3);
      expect(
        rows(a, 'SELECT node_id FROM local_assets').map((r) => r['node_id']),
        everyElement(anyOf([for (final m in made) equals(m)])),
      );
    });

    test(
      'SYNC-4.5-i, item 4: the channel is read before a container whose '
      'answer was lost is resumed; until it is read the task waits',
      () async {
        final batch = t.newBatch();
        for (var i = 0; i < 3; i++) {
          files['f$i'] = MemorySource(patternBytes(1000, 1 + i));
          t.enqueueUpload(assetKey: 'f$i', name: 'f$i.bin', batch: batch);
        }
        net.loseAnswer = true;
        await t.runAll();
        expect(a.engine.pendingOps(), isEmpty);
        later(25);
        await b.settle();
        await Recovery(engine: b.engine, channel: net).fromCaptions();
        await b.settle();
        files.remove('f2');
        restart();
        final before = net.messages.length;
        readsToEnd = false;
        addTearDown(() => readsToEnd = true);
        await t.runAll();
        expect(net.messages, hasLength(before));
        expect(t.pendingUploads(), hasLength(4));
        readsToEnd = true;
        await t.runAll();
        await both();
        expect(t.pendingUploads(), isEmpty);
        expect(filesOf(b), 3);
      },
    );

    for (final mode in ['ask', 'copy']) {
      test('SYNC-4.5-i, item 6, SYNC-5.5-o: a database restored from a copy '
          'taken before the registration went out sends no edit twice, '
          'conflicts "$mode"', () async {
        await b.run([
          op('setting.set', {
            'scope': 'profile',
            'key': 'conflicts',
            'value': mode,
          }),
        ]);
        await a.pull();
        final x = await uploadThree();
        final ops = a.engine.pendingOps();
        await newVersion(x, objectOf(x));
        a.engine.enqueue([
          op('node.rename', {'node_id': x, 'name': 'mine.bin'}),
        ], nowMs: clockMs);
        final copy = sqlite3.openInMemory();
        await a.db.backup(copy, nPage: -1).drain<void>();
        final lastId = a.lastId;
        later(25);
        final made = await adopt(ops);
        await both();
        expect(node(made[0])['name'], 'mine.bin');
        // Life goes on: B edits and renames the file.
        final (_, obj) = await b.uploadFile('b.bin', patternBytes(1300, 41));
        await b.run([
          op('node.version', {
            'node_id': made[0],
            'object_id': obj.objectId,
            'base_object_id': node(made[0])['object_id'],
            'modified_at': 0,
          }),
          op('node.rename', {'node_id': made[0], 'name': 'theirs.bin'}),
        ]);
        await both();
        final hash = b.hash;
        final id = a.deviceId;
        a.dispose();
        a = SimDevice(net, 'A', id: id, database: copy, nowMs: () => clockMs)
          ..lastId = lastId;
        a.engine.resetUnconfirmedSends();
        await both();
        expect(b.hash, hash, reason: 'nothing was sent again');
        expect(node(made[0])['name'], 'theirs.bin');
        expect(a.engine.pendingOps(), isEmpty);
      });
    }

    group('SYNC-4.5-i, item 6, SYNC-5.5-o, a restored copy:', () {
      late List<Uint8List> own;
      late List<KnownOp> ops;
      late void Function() restore;

      KnownOp rename(String name) =>
          op('node.rename', {'node_id': own[0], 'name': name});

      /// Two packed versions and the renames [queued] behind them; a copy is
      /// taken; B registers the versions as files; [since] is queued by the
      /// original, which is cut off after settling, so that all of it goes
      /// into one record.
      Future<void> oneRecord({
        List<String> queued = const [],
        List<String> since = const [],
      }) async {
        (own, ops) = await packedVersions();
        a.engine.enqueue([for (final n in queued) rename(n)], nowMs: clockMs);
        restore = await copyOfA();
        later(25);
        a.engine.enqueue([for (final n in since) rename(n)], nowMs: clockMs);
        await adoptVersions(ops);
        await a.pull();
        cutOff();
        final before = net.messages.length;
        expect(a.push(), isTrue);
        expect(a.push(), isFalse, reason: 'one record');
        expect(net.messages, hasLength(before + 1));
        await both();
        expect(own.map(sizeOf), [700, 701]);
      }

      Future<void> byB(String name) async {
        await b.run([rename(name)]);
        clockMs += 1000;
      }

      test('a record of settled versions and the edit behind them is '
          'recognized', () async {
        await oneRecord(queued: ['mine.bin']);
        expect(node(own[0])['name'], 'mine.bin');
        await byB('theirs.bin');
        final messages = net.messages.length;
        restore();
        await both();
        expect(node(own[0])['name'], 'theirs.bin');
        expect(net.messages, hasLength(messages), reason: 'nothing is sent');
        expect(a.engine.pendingOps(), isEmpty);
      });

      for (final early in [false, true]) {
        test(
          'a record with a version sent under the live object of a collected '
          'one is recognized${early ? ', the group settled before the copy' : ''}',
          () async {
            (own, ops) = await packedVersions();
            if (!early) restore = await copyOfA();
            later(25);
            await adoptVersions(ops);
            if (early) {
              await a.pull();
              cutOff();
              restore = await copyOfA();
            }
            final o = ofType(ops, 'node.version')[1].id('object_id');
            await b.run([reencrypt(o)]);
            later(24 * 31);
            await b.run([
              op('object.gc', {'object_id': o}),
            ]);
            await both();
            expect(own.map(sizeOf), [700, 701]);
            final (_, obj) = await b.uploadFile(
              'b.bin',
              patternBytes(1300, 41),
            );
            await b.run([
              op('node.version', {
                'node_id': own[1],
                'object_id': obj.objectId,
                'base_object_id': node(own[1])['object_id'],
                'modified_at': 0,
              }),
            ]);
            final messages = net.messages.length;
            restore();
            await both();
            expect(sizeOf(own[1]), 1300);
            expect(rows(b, 'SELECT * FROM conflicts'), isEmpty);
            expect(
              net.messages,
              hasLength(messages),
              reason: 'nothing is sent',
            );
          },
        );
      }

      test('another edit made after the restore is sent, though the record '
          'has the same versions', () async {
        await oneRecord(since: ['original.bin']);
        restore();
        a.engine.enqueue([rename('restored.bin')], nowMs: clockMs);
        await both();
        expect(node(own[0])['name'], 'restored.bin');
        expect(a.engine.pendingOps(), isEmpty);
      });

      test('the same edit made again after the restore is sent', () async {
        await oneRecord(since: ['mine.bin']);
        await byB('theirs.bin');
        restore();
        a.engine.enqueue([rename('mine.bin')], nowMs: clockMs);
        await both();
        expect(node(own[0])['name'], 'mine.bin');
      });

      test('the same edit made again behind the one that was sent is sent, '
          'the first one not again', () async {
        await oneRecord(queued: ['mine.bin']);
        await byB('theirs.bin');
        restore();
        a.engine.enqueue([rename('mine.bin')], nowMs: clockMs);
        final sent = net.messages.length;
        await both();
        expect(node(own[0])['name'], 'mine.bin');
        expect(net.messages, hasLength(sent + 1));
      });

      test('a record that has only the first of two edits: the other one is '
          'sent', () async {
        (own, ops) = await packedVersions();
        a.engine.enqueue([rename('one.bin')], nowMs: clockMs);
        a.engine.enqueue([
          op('node.trash', {'node_id': own[1]}),
        ], nowMs: clockMs);
        restore = await copyOfA();
        // The record of the original ends before the second edit.
        a.engine.sql.exec(
          'DELETE FROM pending_ops WHERE local_id = '
          '(SELECT max(local_id) FROM pending_ops)',
        );
        later(25);
        await adoptVersions(ops);
        await a.pull();
        cutOff();
        expect(a.push(), isTrue);
        await both();
        await byB('theirs.bin');
        restore();
        await both();
        expect(node(own[0])['name'], 'theirs.bin');
        expect(node(own[1])['trashed_at'], isNotNull);
      });

      test('an edit in front of the edit the record has is not passed over: '
          'both are sent', () async {
        await oneRecord(since: ['two.bin']);
        await byB('theirs.bin');
        await b.run([
          op('node.trash', {'node_id': own[1]}),
        ]);
        restore();
        // As if queued before the record was sealed, but not in it.
        a.engine.enqueue([
          op('node.untrash', {'node_id': own[1]}),
          rename('two.bin'),
        ], nowMs: 0);
        await both();
        expect(node(own[1])['trashed_at'], isNull);
        expect(node(own[0])['name'], 'two.bin');
      });

      test('a record that also has edits made after the copy: the edits of '
          'the copy are recognized', () async {
        await oneRecord(queued: ['mine.bin'], since: ['later.bin']);
        final messages = net.messages.length;
        restore();
        await both();
        expect(node(own[0])['name'], 'later.bin');
        expect(net.messages, hasLength(messages), reason: 'nothing is sent');
        expect(a.engine.pendingOps(), isEmpty);
      });

      test('a record that also has edits made after the copy: one of them made '
          'again after the restore is sent', () async {
        await oneRecord(queued: ['mine.bin'], since: ['later.bin']);
        await byB('theirs.bin');
        restore();
        a.engine.enqueue([rename('later.bin')], nowMs: clockMs);
        final messages = net.messages.length;
        await both();
        expect(node(own[0])['name'], 'later.bin');
        expect(net.messages, hasLength(messages + 1));
      });

      test('the record of the versions alone leaves the edit behind them in '
          'the queue', () async {
        (own, ops) = await packedVersions();
        a.engine.enqueue([rename('mine.bin')], nowMs: clockMs);
        restore = await copyOfA();
        later(25);
        await adoptVersions(ops);
        await a.pull();
        expect(a.push(), isTrue);
        restore();
        await both();
        expect(node(own[0])['name'], 'mine.bin');
        expect(own.map(sizeOf), [700, 701]);
      });
    });

    /// Two containers with two files each: [versions] of files that are
    /// there, or new files. Returns the operations queued.
    Future<List<KnownOp>> twoContainers({required bool versions}) async {
      var made = const <KnownOp>[];
      if (versions) {
        final batch = t.newBatch();
        for (var i = 0; i < 4; i++) {
          files['f$i'] = MemorySource(patternBytes(1000 + i, 1 + i));
          t.enqueueUpload(assetKey: 'f$i', name: 'f$i.bin', batch: batch);
        }
        await t.runAll();
        made = ofType(a.engine.pendingOps(), 'node.create');
        await both();
      }
      for (var g = 0; g < 2; g++) {
        final batch = t.newBatch();
        for (final i in [2 * g, 2 * g + 1]) {
          files['v$i'] = MemorySource(patternBytes(700 + i, 40));
          final node = versions ? made[i].id('node_id') : null;
          t.enqueueUpload(
            assetKey: 'v$i',
            name: 'f$i.bin',
            nodeId: node,
            replaceNodeId: node,
            baseObjectId: versions ? made[i].id('object_id') : null,
            batch: batch,
          );
        }
        await t.runAll();
      }
      expect(rows(a, 'SELECT * FROM pending_groups'), hasLength(2));
      return a.engine.pendingOps();
    }

    /// The contents of the files B shows.
    List<Object?> shown() => [
      for (final r in rows(
        b,
        'SELECT o.size FROM nodes n JOIN objects o USING (object_id) '
        'WHERE n.purged = 0 AND o.state = 0 ORDER BY o.size',
      ))
        r['size'],
    ];

    for (final versions in [true, false]) {
      for (final sent in [0, 1, 2]) {
        test('SYNC-4.5-i, items 3 and 6, INVARIANTS rule 14: two groups of '
            '${versions ? 'new versions' : 'new files'} settled early by a '
            'database restored from a copy, $sent of their records sent '
            'before: nothing is dropped', () async {
          final ops = await twoContainers(versions: versions);
          final restore = await copyOfA();
          later(25);
          if (versions) {
            await adoptVersions(ops);
          } else {
            await b.run(ofType(ops, 'object.add'));
          }
          for (var i = 0; i < sent; i++) {
            await a.pull();
            expect(a.push(), isTrue);
          }
          restore();
          await both();
          if (versions) {
            // The files, and what B made of the versions (item 5).
            expect(shown(), [
              for (var i = 700; i < 704; i++) ...[i, i],
            ]);
          } else {
            expect(shown(), [700, 701, 702, 703]);
          }
          expect(a.engine.pendingOps(), isEmpty);
          expect(rows(b, 'SELECT * FROM conflicts'), isEmpty);
        });
      }

      test('SYNC-4.5-i, item 3, INVARIANTS rule 14: cut off again and again '
          'between settling and sealing, '
          '${versions ? 'new versions' : 'new files'}: nothing is '
          'dropped', () async {
        final ops = await twoContainers(versions: versions);
        later(25);
        if (versions) {
          await adoptVersions(ops);
        } else {
          await b.run(ofType(ops, 'object.add'));
        }
        await a.pull();
        for (var i = 0; i < 3; i++) {
          cutOff();
        }
        await both();
        expect(shown().toSet(), {700, 701, 702, 703});
        expect(shown(), hasLength(versions ? 8 : 4));
        expect(a.engine.pendingOps(), isEmpty);
      });
    }

    test('SYNC-4.5-i, item 3, INVARIANTS rule 14: a group settled when only '
        'one of its files was registered, cut off, and the other one '
        'registered since: nothing is dropped', () async {
      await uploadThree();
      final adds = ofType(a.engine.pendingOps(), 'object.add');
      later(25);
      await b.run(adds.take(2).toList()); // the container and one file
      await a.pull();
      cutOff();
      await b.run(adds.skip(2).toList());
      await both();
      expect(filesOf(b), 3);
    });

    test('SYNC-4.5-i, item 3, INVARIANTS rule 14: node operations of a group '
        'without their registrations are sent, not dropped', () async {
      await uploadThree();
      final adds = ofType(a.engine.pendingOps(), 'object.add');
      await b.run(adds);
      for (final r in rows(a, 'SELECT local_id, op FROM pending_ops')) {
        final op = Op.fromCbor(cborDecode(r['op']! as Uint8List));
        if (op.type != 'object.add') continue;
        a.engine.sql.exec('DELETE FROM pending_ops WHERE local_id = ?', [
          r['local_id'],
        ]);
      }
      await both();
      expect(filesOf(b), 3);
    });

    test('SYNC-4.5-i, items 1 and 3, SYNC-7.5-a: a settled operation sealed '
        'with another live object and queued again by a reconnect is not '
        'settled again: it is sent, and no edit lands on the file of that '
        'object', () async {
      final x = await uploadThree();
      final ops = a.engine.pendingOps();
      a.engine.enqueue([
        op('node.trash', {'node_id': x}),
      ], nowMs: clockMs);
      final o = objectOf(x);
      later(25);
      // B registers the content without a node; it is collected, and the
      // same content is in a file of its own.
      await b.run(ofType(ops, 'object.add'));
      final copy = net.id();
      await b.run([fileNode(copy, null, 'tmp.bin', o)]);
      await b.run([
        op('node.purge', {'node_id': copy}),
      ]);
      later(24 * 31);
      await b.run([
        op('object.gc', {'object_id': o}),
      ]);
      expect(state(o), 3);
      final (other, _) = await b.uploadFile('b.bin', patternBytes(1000, 1));
      await b.settle();
      await a.pull();
      expect(a.push(lost: true), isFalse); // sealed, never arrived
      await b.run([
        op('device.retire', {'device_id': a.deviceId}),
      ]);
      await a.pull();
      final id = net.id();
      a.engine.prepareReconnect(
        op('device.register', {
          'device_id': id,
          'name': 'A',
          'platform': 'test',
          'rules_max': 1,
        }),
      );
      start(a, id);
      await both();
      expect(node(other)['trashed_at'], isNull);
      expect(node(x)['trashed_at'], isNotNull);
      expect(sizeOf(x), 1000);
      expect(filesOf(b), 4);
    });

    test('SYNC-4.5-i, items 3 and 6, SYNC-5.5-o: a file sent under the live '
        'object of a collected one, and its new version: a database restored '
        'from a copy recognizes both', () async {
      final x = await uploadThree();
      final adds = ofType(a.engine.pendingOps(), 'object.add');
      final o = objectOf(x);
      await newVersion(x, o);
      final restore = await copyOfA();
      later(25);
      // B registers the contents without nodes; the one of the file is
      // collected, and a file of B has the same content.
      await b.run(adds);
      final tmp = net.id();
      await b.run([fileNode(tmp, null, 'tmp.bin', o)]);
      await b.run([
        op('node.purge', {'node_id': tmp}),
      ]);
      later(24 * 31);
      await b.run([
        op('object.gc', {'object_id': o}),
      ]);
      expect(state(o), 3);
      final (_, live) = await b.uploadFile('b.bin', patternBytes(1000, 1));
      await b.settle();
      await both();
      expect(sizeOf(x), 1234);
      expect(
        b.engine.sql.select(
          'SELECT 1 FROM versions WHERE node_id = ? AND object_id = ?',
          [x, live.objectId],
        ),
        hasLength(1),
        reason: 'sent under the live object',
      );
      final (_, obj) = await b.uploadFile('c.bin', patternBytes(1300, 41));
      await b.run([
        op('node.version', {
          'node_id': x,
          'object_id': obj.objectId,
          'base_object_id': node(x)['object_id'],
          'modified_at': 0,
        }),
      ]);
      final messages = net.messages.length;
      restore();
      await both();
      expect(net.messages, hasLength(messages), reason: 'nothing is sent');
      expect(sizeOf(x), 1300);
      expect(rows(b, 'SELECT * FROM conflicts'), isEmpty);
      expect(a.engine.pendingOps(), isEmpty);
    });

    test('SYNC-12.6-e, SYNC-5.5-o: an own record confirmed by a loaded '
        'snapshot is kept for a move, with its time', () async {
      await a.run([
        op('mirror.set', {'mirror_id': net.id(), 'kind': 0, 'enabled': true}),
      ]);
      a.engine.enqueue([folder(net.id(), null, 'папка')], nowMs: clockMs);
      final queued = clockMs;
      later(1);
      final out = a.engine.nextOutgoing(caughtUp: true, nowMs: clockMs)!;
      final msg = net.post(out.text);
      a.engine.onSendSucceeded(out.seq, msg);
      await b.pull();
      final snap = openSnapshotFile(
        sqlite: sqlite3,
        crypto: a.engine.crypto,
        gz: b.engine.buildSnapshot(sqlite3, appVersion: 'test'),
      );
      addTearDown(snap.close);
      a.engine.loadSnapshot(snap);
      expect(a.engine.pendingOps(), isEmpty);
      final r = rows(a, 'SELECT * FROM own_records').last;
      expect(r['seq'], out.seq);
      expect(r['msg_id'], msg);
      expect(cborDecode(r['ops']! as Uint8List), hasLength(1));
      expect(cborDecode(r['queued']! as Uint8List), [queued]);
      // Reading the channel again does not change what is kept.
      final kept = rows(a, 'SELECT * FROM own_records');
      a.engine.resetForRebuild();
      a.lastId = 0;
      await a.pull();
      expect(a.hash, b.hash);
      expect(rows(a, 'SELECT * FROM own_records'), kept);
    });

    // Two live objects have the content of the collected one: the record
    // names one of them, the other one has the lower id.
    for (final (how, version) in [
      ('a file; the other object came between sealing and sending', false),
      ('a file; the other object is in the loaded snapshot too', false),
      ('a new version; the other object came before sending', true),
    ]) {
      test('SYNC-4.5-i, item 6, SYNC-5.5-o: two live objects with the content '
          'of a collected one, and a database restored from a copy: '
          '$how', () async {
        final List<Uint8List> own, collected;
        final Uint8List content;
        final List<KnownOp> adds;
        if (version) {
          final (nodes, ops) = await packedVersions();
          own = nodes;
          adds = ops;
          collected = [
            for (final o in ofType(ops, 'node.version')) o.id('object_id'),
          ];
          content = patternBytes(700, 40);
        } else {
          final x = await uploadThree();
          own = [x];
          adds = ofType(a.engine.pendingOps(), 'object.add');
          collected = [objectOf(x)];
          content = patternBytes(1000, 1);
          await newVersion(x, collected.first);
        }
        final restore = await copyOfA();
        later(25);
        if (version) {
          for (final n in await adoptVersions(adds)) {
            await b.run([
              op('node.purge', {'node_id': n}),
            ]);
          }
        } else {
          await b.run(adds);
          final tmp = net.id();
          await b.run([fileNode(tmp, null, 'tmp.bin', collected.first)]);
          await b.run([
            op('node.purge', {'node_id': tmp}),
          ]);
        }
        later(24 * 31);
        await b.run([
          for (final o in collected) op('object.gc', {'object_id': o}),
        ]);
        expect(collected.map(state), everyElement(3));
        final (_, live) = await b.uploadFile('b.bin', content);
        await b.settle();

        final snapshot = how.contains('snapshot');
        await a.pull();
        final out = a.engine.nextOutgoing(caughtUp: true, nowMs: clockMs)!;
        if (snapshot) a.engine.onSendSucceeded(out.seq, net.post(out.text));
        await b.settle();
        while (true) {
          final (n, o) = await b.uploadFile('lower.bin', content);
          await b.settle();
          if (hexOf(o.objectId).compareTo(hexOf(live.objectId)) < 0) break;
          await b.run([
            op('node.purge', {'node_id': n}),
          ]);
        }
        if (snapshot) {
          await b.snapshots.publish();
        } else {
          a.engine.onSendSucceeded(out.seq, net.post(out.text));
        }
        await both();
        expect(
          b.engine.sql.select(
            'SELECT 1 FROM versions WHERE node_id = ? AND object_id = ?',
            [own.first, live.objectId],
          ),
          hasLength(1),
          reason: 'sent under the first live object',
        );
        // Another device goes on from there.
        final (_, obj) = await b.uploadFile('c.bin', patternBytes(1300, 41));
        await b.run([
          op('node.version', {
            'node_id': own.first,
            'object_id': obj.objectId,
            'base_object_id': node(own.first)['object_id'],
            'modified_at': 0,
          }),
        ]);
        final messages = net.messages.length;
        restore();
        if (snapshot) await a.join();
        await both();
        expect(net.messages, hasLength(messages), reason: 'nothing is sent');
        expect(sizeOf(own.first), 1300);
        expect(rows(b, 'SELECT * FROM conflicts'), isEmpty);
        expect(a.engine.pendingOps(), isEmpty);
      });
    }

    // The version of the record has the node, the base and the time of the
    // queued one.
    for (final (how, collected) in [
      ('other content, the queued one is collected', true),
      ('the same content, the queued one is not collected', false),
    ]) {
      test('SYNC-4.5-i, item 6, SYNC-5.5-o: a version in an own record does '
          'not take a queued one of the same node and base with it: '
          '$how', () async {
        final (x, base) = await b.uploadFile('x.bin', patternBytes(900, 1));
        final (n, mine) = await b.uploadFile('q.bin', patternBytes(700, 2));
        final (_, sent) = await b.uploadFile(
          'p.bin',
          collected ? patternBytes(800, 3) : patternBytes(700, 2),
        );
        await b.settle();
        if (collected) {
          await b.run([
            op('node.purge', {'node_id': n}),
          ]);
          later(24 * 31);
          await b.run([
            op('object.gc', {'object_id': mine.objectId}),
          ]);
        }
        await both();
        expect(state(mine.objectId), collected ? 3 : 0);
        KnownOp version(Uint8List object) => op('node.version', {
          'node_id': x,
          'object_id': object,
          'base_object_id': base.objectId,
          'modified_at': 0,
        });
        final restore = await copyOfA();
        await a.run([version(sent.objectId)]);
        restore();
        a.engine.enqueue([version(mine.objectId)], nowMs: clockMs);
        await a.pull();
        expect(a.engine.pendingOps().map((o) => hexOf(o.id('object_id'))), [
          hexOf(mine.objectId),
        ]);
        await both();
        expect(
          b.engine.sql.select(
            'SELECT 1 FROM versions WHERE node_id = ? AND object_id = ?',
            [x, mine.objectId],
          ),
          hasLength(1),
        );
      });
    }

    test('SYNC-4.5-i, item 6: a file of another node with the same content in '
        'an own record does not change which object an edit is based '
        'on', () async {
      final x = await uploadThree();
      final adds = ofType(a.engine.pendingOps(), 'object.add');
      final o = objectOf(x);
      final restore = await copyOfA();
      later(25);
      await b.run(adds);
      final tmp = net.id();
      await b.run([fileNode(tmp, null, 'tmp.bin', o)]);
      await b.run([
        op('node.purge', {'node_id': tmp}),
      ]);
      later(24 * 31);
      await b.run([
        op('object.gc', {'object_id': o}),
      ]);
      expect(state(o), 3);
      final (_, live) = await b.uploadFile('b.bin', patternBytes(1000, 1));
      await b.settle();
      await both();
      expect(node(x)['object_id'], live.objectId);
      final (_, other) = await b.uploadFile('c.bin', patternBytes(1000, 1));
      await b.settle();
      await b.snapshots.publish();
      await both();
      await a.run([fileNode(net.id(), null, 'again.bin', other.objectId)]);
      restore();
      // Edited before the channel is read; the record above comes after the
      // snapshot.
      readsToEnd = false;
      await newVersion(x, o);
      readsToEnd = true;
      await a.join();
      await both();
      expect(sizeOf(x), 1234);
      expect(rows(b, 'SELECT * FROM conflicts'), isEmpty);
    });

    test('SYNC-4.5-i, item 3: collected between settling and sealing: the '
        'version names the live object with the content', () async {
      final (own, ops) = await packedVersions();
      later(25);
      await adoptVersions(ops);
      await a.pull();
      cutOff();
      files.clear();
      final objects = [
        for (final o in ofType(ops, 'node.version')) o.id('object_id'),
      ];
      await b.run([for (final o in objects) reencrypt(o)]);
      later(24 * 31);
      await b.run([
        for (final o in objects) op('object.gc', {'object_id': o}),
      ]);
      expect(objects.map(state), [3, 3]);
      await both();
      expect(own.map(sizeOf), [700, 701]);
    });

    test('SYNC-7.3-b: a lost conflict version, the mode changed from "ask" to '
        '"copy" before its source went up: it comes back as one copy, and '
        'later syncs add nothing to the journal', () async {
      final (own, ops) = await packedVersions();
      later(25);
      final extra = await adoptVersions(ops);
      for (final o in own) {
        final (_, obj) = await b.uploadFile('b.bin', patternBytes(1300, 41));
        await b.run([
          op('node.version', {
            'node_id': o,
            'object_id': obj.objectId,
            'base_object_id': node(o)['object_id'],
            'modified_at': 0,
          }),
        ]);
      }
      await b.run([
        for (final e in extra) op('node.purge', {'node_id': e}),
      ]);
      later(24 * 31);
      await b.run([
        for (final o in ofType(ops, 'node.version'))
          op('object.gc', {'object_id': o.id('object_id')}),
      ]);
      await both();
      expect(rows(b, 'SELECT * FROM conflicts'), hasLength(2));
      await b.run([
        op('setting.set', {
          'scope': 'profile',
          'key': 'conflicts',
          'value': 'copy',
        }),
      ]);
      await both();
      expect(t.requeueLost(), hasLength(2));
      await t.runAll();
      await both();
      expect(shown().where((s) => s == 700 || s == 701), [700, 701]);
      final messages = net.messages.length, count = filesOf(b);
      for (var i = 0; i < 3; i++) {
        expect(t.requeueLost(), isEmpty);
        await t.runAll();
        await both();
      }
      expect(net.messages, hasLength(messages));
      expect(filesOf(b), count);
    });

    test('SYNC-4.5-i, item 1: a file a third device made on the object in the '
        'second of its registration is not taken for the own one', () async {
      final c = SimDevice(net, 'C', nowMs: () => clockMs);
      addTearDown(c.dispose);
      await c.run([register(c)]);
      final x = await uploadThree();
      final ops = a.engine.pendingOps();
      final o = objectOf(x);
      a.engine.enqueue([
        op('node.trash', {'node_id': x}),
      ], nowMs: clockMs);
      later(25);
      await b.run(ofType(ops, 'object.add'));
      final date =
          b.engine.sql.one(
                'SELECT created_at FROM objects WHERE object_id = ?',
                [o],
              )!['created_at']!
              as int;
      final other = net.id();
      await c.pull();
      c.enqueue([fileNode(other, null, 'c.bin', o)]);
      net.clock = date - 1;
      expect(c.push(), isTrue);
      await b.settle();
      expect(node(other)['created_at'], date);
      await both();
      expect(node(other)['trashed_at'], isNull);
      expect(node(x)['trashed_at'], isNotNull);
    });
  });

  // ------------------------------------------------------- random histories

  /// [gc]: files are deleted for good and collected, without waiting for A
  /// to read (harsher than SYNC-7.2-a). A stand-alone version that was
  /// adopted, re-encrypted and collected then stays on the adopted file:
  /// SYNC-4.5-i is about containers.
  Future<String?> history(int seed, {required bool gc}) async {
    final rnd = Random(seed);
    final dirs = [net.id(), net.id()];
    await a.run([folder(dirs[0], null, 'one'), folder(dirs[1], null, 'two')]);
    var key = 1, n = 0;
    // Every content has its own size, except the pairs of equal files.
    final folderOf = <int, String?>{}; // size -> folder; null: a pair
    final own = <Uint8List>[]; // file nodes as A made them
    final parentOf = <String, String>{}; // hex own node -> hex folder
    final names = <String, String>{}; // hex own node -> last name A gave
    final base = <String, Uint8List>{}; // hex own node -> its last object
    final sizesOf = <String, Set<int>>{}; // hex own node -> its contents
    final gone = <int>{}; // contents B deleted for good
    final alone = <int>{}; // contents uploaded without a container
    final bare = <int>{}; // contents B registered without a file

    void note() {
      final ops = a.engine.pendingOps();
      final size = {
        for (final o in ops)
          if (o.type == 'object.add' && o.integer('type') == 1)
            hexOf(o.id('object_id')): o.integer('size'),
      };
      for (final o in ops) {
        if (o.type == 'object.add' && !o.has('in')) {
          alone.add(o.integer('size'));
        }
        if (o.type == 'node.create' && o.integer('kind') == 2) {
          final id = o.id('node_id'), x = hexOf(id);
          if (parentOf.containsKey(x)) continue;
          own.add(id);
          parentOf[x] = hexOf(o.id('parent_id'));
          base[x] = o.id('object_id');
          (sizesOf[x] ??= {}).add(size[hexOf(o.id('object_id'))] ?? -1);
        }
        if (o.type == 'node.version' &&
            base.containsKey(hexOf(o.id('node_id')))) {
          base[hexOf(o.id('node_id'))] = o.id('object_id');
        }
      }
    }

    void put(int batch, Uint8List dir, String name, LocalSource data) {
      final k = 'n${n++}';
      files[k] = data;
      t.enqueueUpload(assetKey: k, name: name, parentId: dir, batch: batch);
    }

    /// The renames and new versions queued by [d], by name and by size.
    Set<String> edits(SimDevice d, String where) {
      final ops = [
        for (final r in rows(d, 'SELECT op FROM pending_ops WHERE $where'))
          Op.fromCbor(cborDecode(r['op']! as Uint8List)) as KnownOp,
      ];
      return {
        for (final o in ops)
          if (o.type == 'node.rename')
            o.text('name')
          else if (o.type == 'node.version')
            // Not registered yet: queued with its object.
            'version of ${d.engine.sql.one('SELECT size FROM objects WHERE '
                'object_id = ?', [o.id('object_id')])?['size'] ?? ops.firstWhere((p) => p.type == 'object.add' && bytesEqual(p.id('object_id'), o.id('object_id'))).integer('size')}',
      };
    }

    /// Passwords are entered at once after a change of the main key.
    Future<void> read(SimDevice d) async {
      await d.pull();
      d.enterPassword();
      await d.pull();
    }

    Uint8List? any(String sql) {
      final all = rows(b, sql);
      return all.isEmpty
          ? null
          : all[rnd.nextInt(all.length)].values.first! as Uint8List;
    }

    for (var step = 0; step < 35; step++) {
      switch (rnd.nextInt(22)) {
        case 0 || 1: // new small files, one container, maybe equal ones
          final batch = t.newBatch();
          for (var i = 2 + rnd.nextInt(3); i > 0; i--) {
            final dir = dirs[rnd.nextInt(2)], size = 300 + n;
            folderOf[size] = hexOf(dir);
            put(batch, dir, '$n.bin', MemorySource(patternBytes(size, n)));
          }
          if (rnd.nextBool()) {
            final data = MemorySource(patternBytes(300 + n, n));
            folderOf[300 + n] = null;
            for (final dir in dirs) {
              put(batch, dir, 'LICENSE', data);
            }
          }
          net.loseAnswer = rnd.nextInt(5) == 0;
          await t.runAll();
          net.loseAnswer = false;
        case 2 || 3 || 4 when own.isNotEmpty: // new versions
          final batch = rnd.nextBool() ? t.newBatch() : null;
          for (var i = 0; i < 2; i++) {
            final id = own[rnd.nextInt(own.length)], x = hexOf(id);
            final size = 300 + n, k = 'v$n';
            files[k] = MemorySource(patternBytes(size, n++));
            folderOf[size] = parentOf[x];
            (sizesOf[x] ??= {}).add(size);
            t.enqueueUpload(
              assetKey: k,
              name: '$k.bin',
              nodeId: id,
              replaceNodeId: id,
              baseObjectId: base[x],
              batch: batch,
            );
          }
          await t.runAll();
        case 5 when own.isNotEmpty:
          final id = own[rnd.nextInt(own.length)];
          final name = names[hexOf(id)] = 'r${n++}';
          a.engine.enqueue([
            op('node.rename', {'node_id': id, 'name': name}),
          ], nowMs: clockMs);
        case 6:
          later(1 + rnd.nextInt(30));
        case 7: // sealed; the send fails before or after the channel
          await read(a);
          final lost = rnd.nextBool();
          a.push(lost: lost, lostAfterPost: !lost);
        case 8 || 9:
          await read(a);
          await a.settle();
        case 10 || 11: // B registers whatever it finds
          await b.settle();
          await Recovery(engine: b.engine, channel: net).fromCaptions();
          await b.settle();
        case 12:
          restart();
        case 13: // B re-encrypts one file or all
          await b.settle();
          const live =
              'SELECT object_id FROM objects WHERE state = 0 AND type = 1';
          final one = any(live);
          if (one == null) break;
          later(1);
          await b.run([
            for (final o
                in rnd.nextBool()
                    ? [one]
                    : [
                        for (final r in rows(b, live))
                          r['object_id']! as Uint8List,
                      ])
              reencrypt(o),
          ]);
        case 14 when key < 4: // the main key changes
          await b.settle();
          key++;
          net.masters[key] = net.bytes(32);
          await b.run([
            op('keys.rotate', {'new_version': key, 'keys_hash': net.bytes(32)}),
          ]);
          await read(b);
        case 15 when gc: // B deletes a file for good
          await b.settle();
          final x = any(
            'SELECT node_id FROM nodes WHERE kind = 2 AND purged = 0',
          );
          if (x == null) break;
          gone.addAll([
            for (final r in b.engine.sql.select(
              'SELECT o.size FROM versions v JOIN objects o USING (object_id) '
              'WHERE v.node_id = ?',
              [x],
            ))
              r['size']! as int,
          ]);
          await b.run([
            op('node.purge', {'node_id': x}),
          ]);
        case 16 when gc:
          await b.settle();
          later(24 * 31);
          await b.run([
            for (final r in rows(
              b,
              'SELECT object_id, unref_since_msg m FROM objects '
              'WHERE state = 2',
            ))
              if ((b.engine.messageDate(r['m']! as int) ?? 0) + 30 * 86400 <
                  net.clock)
                op('object.gc', {'object_id': r['object_id']}),
          ]);
        case 17: // B repacks a container
          await b.settle();
          final from = any(
            'SELECT DISTINCT container FROM objects '
            'WHERE container IS NOT NULL AND state IN (0, 2)',
          );
          if (from == null) break;
          final to = net.id();
          final entries = <(Uint8List, int, int)>[];
          var off = 0;
          for (final r in b.engine.sql.select(
            'SELECT object_id, container_len FROM objects '
            'WHERE container = ? AND state IN (0, 2)',
            [from],
          )) {
            final len = r['container_len']! as int;
            entries.add((r['object_id']! as Uint8List, off, len));
            off += len;
          }
          await b.run([
            containerAdd(net, to),
            containerRepack(from, to, entries),
          ]);
        case 18: // A starts from a snapshot of B
          await b.settle();
          await b.snapshots.publish();
          await a.join();
          a.enterPassword();
          await a.pull();
          if (rnd.nextBool()) a.engine.resetUnconfirmedSends();
        case 19: // A is retired and connects again
          await b.settle();
          await b.run([
            op('device.retire', {'device_id': a.deviceId}),
          ]);
          await read(a);
          final id = net.id();
          a.engine.prepareReconnect(
            op('device.register', {
              'device_id': id,
              'name': 'A',
              'platform': 'test',
              'rules_max': 1,
            }),
          );
          start(a, id);
          a.enterPassword();
        case 20: // cut off between settling a group and sealing it
          await b.settle();
          if (rnd.nextBool()) {
            // B registers what is queued, without the nodes.
            final adds = [
              for (final o in a.engine.pendingOps())
                if (o.type == 'object.add' &&
                    (o.has('in') || o.integer('type') == 7) &&
                    state(o.id('object_id')) == null)
                  o,
            ];
            bare.addAll([
              for (final o in adds)
                if (o.has('in')) o.integer('size'),
            ]);
            await b.run(adds);
          }
          await read(a);
          cutOff();
          a.enterPassword();
        case 21: // several groups; some go out; then a copy is restored
          for (var g = 1 + rnd.nextInt(3); g > 0; g--) {
            final batch = t.newBatch();
            for (var i = 0; i < 2; i++) {
              final dir = dirs[rnd.nextInt(2)], size = 300 + n;
              folderOf[size] = hexOf(dir);
              put(batch, dir, '$n.bin', MemorySource(patternBytes(size, n)));
            }
            await t.runAll();
          }
          if (own.isNotEmpty) {
            // New versions in a container, and an edit behind the groups.
            final batch = t.newBatch();
            for (var i = 0; i < 2; i++) {
              final id = own[rnd.nextInt(own.length)], x = hexOf(id);
              final size = 300 + n, k = 'v$n';
              files[k] = MemorySource(patternBytes(size, n++));
              folderOf[size] = parentOf[x];
              (sizesOf[x] ??= {}).add(size);
              t.enqueueUpload(
                assetKey: k,
                name: '$k.bin',
                nodeId: id,
                replaceNodeId: id,
                baseObjectId: base[x],
                batch: batch,
              );
            }
            await t.runAll();
            final id = own[rnd.nextInt(own.length)];
            final name = names[hexOf(id)] = 'r${n++}';
            a.engine.enqueue([
              op('node.rename', {'node_id': id, 'name': name}),
            ], nowMs: clockMs);
          }
          note();
          final restore = await copyOfA();
          later(1 + rnd.nextInt(30));
          if (rnd.nextBool()) {
            await b.settle();
            await Recovery(engine: b.engine, channel: net).fromCaptions();
            await b.settle();
          }
          final sent = <String>{};
          // Edits that only the original makes, and the same ones made again
          // after the restore.
          void star() {
            if (own.isEmpty) return;
            a.engine.enqueue([
              op('node.set', {'node_id': own.first, 'starred': true}),
            ], nowMs: clockMs);
          }

          for (var i = rnd.nextInt(6); i > 0; i--) {
            if (rnd.nextBool()) star();
            await read(a);
            if (rnd.nextBool()) {
              cutOff();
              a.enterPassword();
            }
            if (a.push()) sent.addAll(edits(a, 'seq IS NOT NULL'));
          }
          restore();
          a.enterPassword();
          clockMs += 1000;
          int queue() => rows(
            a,
            'SELECT 1 FROM pending_ops WHERE seq IS NULL AND queued_at = $clockMs',
          ).length;
          for (var i = rnd.nextInt(3); i > 0; i--) {
            star();
          }
          final made = queue();
          await read(a);
          final again = sent.intersection(edits(a, 'seq IS NULL'));
          if (again.isNotEmpty) return 'sent again: $again';
          if (queue() != made) return 'an edit made after the restore is gone';
      }
      note();
    }
    restart();
    await read(a);
    await t.runAll();
    note();
    a.engine.resetUnconfirmedSends();
    for (var i = 0; i < 4; i++) {
      await read(a);
      await a.settle();
      await read(b);
      await b.settle();
    }
    await both();
    if (gc) {
      // SYNC-7.3-b, as the app does after every sync: once is enough.
      for (var i = 0; i < 2; i++) {
        t.requeueLost();
        await t.runAll();
        await both();
      }
      if (t.requeueLost().isNotEmpty) return 'uploaded again and again';
    }
    if (a.engine.pendingOps().isNotEmpty) return 'the queue is not empty';
    if (t.pendingUploads().isNotEmpty) return 'uploads are left';

    final held = <int, Set<String?>>{}; // size -> folders with it
    for (final r in rows(
      b,
      'SELECT o.size, n.parent_id FROM objects o JOIN versions v '
      'ON v.object_id = o.object_id JOIN nodes n ON n.node_id = v.node_id '
      'WHERE o.state = 0 AND n.purged = 0',
    )) {
      final parent = r['parent_id'] as Uint8List?;
      (held[r['size']! as int] ??= {}).add(
        parent == null ? null : hexOf(parent),
      );
    }
    // Contents of a file B deleted for good may be in «Потерянные» or gone.
    final deleted = {
      ...gone,
      for (final v in sizesOf.values)
        if (v.any(gone.contains)) ...v,
    };
    for (final MapEntry(key: size, value: folder) in folderOf.entries) {
      if (gone.contains(size)) continue;
      final at = held[size];
      if (at == null) {
        // Collected while no file had it: still an older version of its
        // file. A current one or one of a conflict goes up again
        // (SYNC-7.3-b).
        final left = [
          for (final v in b.engine.sql.select(
            'SELECT n.object_id = v.object_id OR EXISTS (SELECT 1 FROM '
            'conflicts c WHERE c.node_id = v.node_id AND '
            'c.object_id = v.object_id) AS needed '
            'FROM versions v JOIN objects o USING (object_id) '
            'JOIN nodes n USING (node_id) WHERE o.size = ? AND o.state = 3',
            [size],
          ))
            v['needed'],
        ];
        if (gc &&
            bare.contains(size) &&
            left.isNotEmpty &&
            left.every((needed) => needed == 0)) {
          continue;
        }
        return 'the content $size is lost';
      }
      if (folder == null || deleted.contains(size)) continue;
      if (gc && alone.contains(size)) continue;
      if (!at.contains(folder) && !at.contains(hexOf(lostFolderId))) {
        return 'the content $size is in another file';
      }
    }
    final shown = {
      for (final r in rows(b, 'SELECT name FROM nodes')) r['name'],
    };
    for (final MapEntry(key: x, value: name) in names.entries) {
      if (!shown.contains(name) && !sizesOf[x]!.any(gone.contains)) {
        return 'the name $name is lost';
      }
    }
    return null;
  }

  final one = int.tryParse(Platform.environment['MNEMOS_LOST_SEED'] ?? '');
  final runs = int.parse(Platform.environment['MNEMOS_LOST_RUNS'] ?? '60');
  final from = int.parse(Platform.environment['MNEMOS_LOST_FROM'] ?? '0');

  for (final gc in [false, true]) {
    test('SYNC-4.5-h, SYNC-4.5-i: random histories with edits behind a late '
        'or overtaken registration, main key changes, repacks, snapshots and '
        'reconnects${gc ? ', deletions and garbage collection' : ''}: no '
        'content and no name is lost or in another file', () async {
      final failed = <String>[];
      for (final seed
          in one != null ? [one] : List.generate(runs, (i) => from + i)) {
        await begin(1000 + seed);
        try {
          final r = await history(seed, gc: gc);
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
}
