// Files uploaded as hidden ones (INDEX_SYNC_SPEC.md 10, SYNC-10-f): what the
// writers put into `hd` (CRYPTO-7-g), and that adoption (SYNC-10-b,
// SYNC-10-e) and recovery by captions (SYNC-6.5-b) never show such a file.
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';
import 'containers_recovery_test.dart' show uploadContainer;

/// Does not give the document [unread] ([NetworkError]).
class _Net extends SimNet {
  _Net() : super(seed: 77);
  int? unread;

  @override
  Future<Uint8List> readRange(int msgId, int offset, int length) =>
      msgId == unread
      ? throw const NetworkError('no answer')
      : super.readRange(msgId, offset, length);
}

void main() {
  setUpAll(initCrypto);

  late _Net net;
  late SimDevice a, b;
  late Map<String, LocalSource> files;
  late Uint8List secret; // the hidden folder «Личное»
  var clockMs = 0;

  FileTransfers transfers(SimDevice d) => FileTransfers(
    engine: d.engine,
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

  SimDevice device(String name, {int keyVersion = 1}) {
    final d = SimDevice(
      net,
      name,
      keyVersion: keyVersion,
      nowMs: () => clockMs,
    );
    addTearDown(d.dispose);
    return d;
  }

  KnownOp hide(Uint8List node, [bool hidden = true]) =>
      op('node.set', {'node_id': node, 'hidden': hidden});

  setUp(() async {
    net = _Net();
    clockMs = net.clock * 1000;
    files = {};
    a = device('A');
    b = device('B');
    await a.run([register(a)]);
    await b.run([register(b)]);
    secret = net.id();
    await b.run([folder(secret, null, 'Личное'), hide(secret)]);
    await a.pull();
  });

  void later(int hours) {
    clockMs += hours * 3600 * 1000;
    net.clock += hours * 3600;
  }

  List<Map<String, Object?>> rows(
    SimDevice d,
    String sql, [
    List<Object?> args = const [],
  ]) => d.engine.sql.select(sql, args).toList();

  /// [d] sends the files [names] (content by [seeds]) into [parent] in one
  /// batch: a container, or a stand-alone file when there is one. Nothing is
  /// registered: the operations stay in the queue.
  Future<FileTransfers> send(
    SimDevice d,
    List<String> names, {
    Uint8List? parent,
    List<int>? seeds,
  }) async {
    final t = transfers(d);
    final batch = t.newBatch();
    for (final (i, n) in names.indexed) {
      files[n] = MemorySource(patternBytes(1000, seeds?[i] ?? n.hashCode));
      t.enqueueUpload(assetKey: n, name: n, parentId: parent, batch: batch);
    }
    await t.runAll();
    return t;
  }

  Future<Recovery> decide(SimDevice d, {bool recover = false}) async {
    await d.pull();
    final r = Recovery(engine: d.engine, channel: net);
    recover ? await r.fromCaptions() : await r.adoptOrphans(clockMs ~/ 1000);
    return r;
  }

  Future<Recovery> check(SimDevice d) async {
    final r = await decide(d);
    await d.settle();
    expect(d.stopped, isNull);
    return r;
  }

  /// Paths of the live files, with `!` for a hidden place.
  Set<String> tree(SimDevice d) => {
    for (final r in rows(
      d,
      'SELECT node_id, parent_id FROM nodes WHERE kind = 2 AND purged = 0',
    ))
      '${isHiddenPlace(d.engine.sql, r['parent_id'] as Uint8List?) ? '!' : ''}'
          '${nodePath(d.engine.sql, r['node_id']! as Uint8List)}',
  };

  Uint8List nodeNamed(SimDevice d, String name) =>
      rows(d, 'SELECT node_id FROM nodes WHERE name = ? AND purged = 0', [
            name,
          ]).single['node_id']!
          as Uint8List;

  /// Path and `hd` of every file as the channel says it: captions of
  /// stand-alone files and directories; [since]: of later messages only.
  Future<Map<String?, bool>> marks({int since = 0}) async {
    final d = device('reader', keyVersion: net.masters.length);
    final out = <String?, bool>{};
    for (final f in await scanFiles(d.engine, net)) {
      if (f.first.msgId > since) out[f.first.caption.path] = f.hidden;
    }
    for (final c in await scanContainers(d.engine, net)) {
      if (c.msgId <= since) continue;
      final fk = crypto.secureCopy(Uint8List.fromList(c.caption.fk!));
      final index = await readContainerIndex(
        crypto,
        source: await containerSource(net, c.msgId),
        containerObjectId: c.caption.objectId,
        containerFk: fk,
        containerSize: c.caption.size,
      );
      fk.dispose();
      for (final e in index.directory.entries) {
        out[e.path] = e.hidden;
      }
    }
    return out;
  }

  Future<void> rotate(SimDevice d) async {
    net.clock += 5;
    net.masters[2] = net.bytes(32);
    await d.run([
      op('keys.rotate', {'new_version': 2, 'keys_hash': net.bytes(32)}),
    ]);
    d.enterPassword();
    await d.pull();
  }

  Reencryptor reencryptor(SimDevice d) => Reencryptor(
    engine: d.engine,
    channel: net,
    containers: ContainerRepacker(
      engine: d.engine,
      channel: net,
      nowMs: () => clockMs,
    ),
  );

  /// Captions of an object of [count] parts, the first [sent] of them sent;
  /// `hd` in those of [hd], `c` in all or ([cid]) in none.
  Future<void> partly({
    required int seed,
    required String path,
    required int count,
    required int sent,
    required Set<int> hd,
    int keyVersion = 1,
    bool cid = true,
  }) async {
    final data = patternBytes(1000, seed);
    final ring = net.ringFor(keyVersion);
    addTearDown(ring.dispose);
    final fk = crypto.randomKey();
    final (h, parts) = await encryptToParts(fk, data);
    for (var i = 0; i < sent; i++) {
      final caption = Caption(
        objectId: h.objectId,
        type: ObjectType.file,
        partIndex: i,
        partCount: count,
        size: data.length,
        mtime: 0,
        mime: 'text/plain',
        partHash: partHash(crypto, parts.single),
        fk: fk.extractBytes(),
        cid: cid ? await contentId(crypto, ring, Stream.value(data)) : null,
        path: path,
        hidden: hd.contains(i),
      );
      await net.sendDocument(
        partFileName(h.objectId, i),
        parts.single,
        caption: EnvelopeCodec(crypto, ring).sealCaption(
          objectId: h.objectId,
          partIndex: i,
          plaintext: caption.encode(),
        ),
      );
    }
    fk.dispose();
  }

  group('SYNC-10-f: the writers', () {
    test('an upload under a hidden folder has hd, another one has not; the '
        'two never share a container', () async {
      final sub = net.id();
      await a.run([folder(sub, secret, 'Глубже')]);
      final t = transfers(a);
      final batch = t.newBatch();
      for (final (i, p) in [secret, sub, null, null].indexed) {
        files['$i'] = MemorySource(patternBytes(1000, i));
        t.enqueueUpload(assetKey: '$i', name: '$i', parentId: p, batch: batch);
      }
      await t.runAll();
      await send(a, ['один'], parent: sub);
      await send(a, ['видный']);
      expect(await marks(), {
        'Личное/0': true,
        'Личное/Глубже/1': true,
        '2': false,
        '3': false,
        'Личное/Глубже/один': true,
        'видный': false,
      });
    });

    test('a new version of a hidden file; a folder hidden in the queue; a '
        'file hidden by what follows its upload (SYNC-12.6-g)', () async {
      await send(a, ['x']);
      await a.settle();
      final x = rows(a, "SELECT * FROM nodes WHERE name = 'x'").single;
      a.enqueue([hide(x['node_id']! as Uint8List)]);
      files['x'] = MemorySource(patternBytes(900, 5));
      final since = net.top;
      final t = transfers(a)
        ..enqueueUpload(
          assetKey: 'x',
          name: 'x',
          replaceNodeId: x['node_id']! as Uint8List,
          baseObjectId: x['object_id']! as Uint8List,
        );
      final node = net.id();
      files['y'] = MemorySource(patternBytes(900, 6));
      t.enqueueUpload(
        assetKey: 'y',
        name: 'y',
        nodeId: node,
        then: [hide(node)],
      );
      await t.runAll();
      expect(await marks(since: since), {'x': true, 'y': true});
    });

    test('a folder still queued, though its name reads like a field of an '
        'operation', () async {
      final d = net.id();
      a.enqueue([folder(d, secret, 'object_id')]);
      await send(a, ['f'], parent: d);
      expect(await marks(), {'Личное/object_id/f': true});
    });

    test('SYNC-4.5-i: a new version of a file that another device adopted '
        'under its own node', () async {
      await send(a, ['f', 'g'], parent: secret);
      final create = a.engine.pendingOps().whereType<KnownOp>().firstWhere(
        (o) => o.type == 'node.create' && o['name'] == 'f',
      );
      later(25);
      await check(b);
      files['f'] = MemorySource(patternBytes(900, 5));
      final t = transfers(a)
        ..enqueueUpload(
          assetKey: 'f',
          name: 'f',
          replaceNodeId: create.id('node_id'),
          baseObjectId: create.id('object_id'),
        );
      await a.settle();
      final since = net.top;
      await t.runAll();
      expect((await marks(since: since)).values, [true]);
    });

    test('packing and the container task agree on a folder still queued: the '
        'files are not split without end', () async {
      final d = net.id();
      await send(a, ['v']);
      await a.settle();
      final v = rows(a, "SELECT * FROM nodes WHERE name = 'v'").single;
      a.enqueue([folder(d, secret, 'object_id')]);
      for (final (i, n) in ['f', 'g', 'v'].indexed) {
        files[n] = MemorySource(patternBytes(900, 60 + i));
      }
      var asked = 0;
      final t = FileTransfers(
        engine: a.engine,
        backend: net,
        scheduler: TransferScheduler(
          policy: const TransferPolicy(backupWifiOnly: false),
          nowMs: () => clockMs,
          sleep: (d) async => clockMs += d.inMilliseconds,
        ),
        sources: (k) => ++asked > 500 ? throw StateError('no end') : files[k],
        sinks: (k, {required resumeAt}) async => MemorySink(),
        nowMs: () => clockMs,
      );
      final batch = t.newBatch();
      t
        ..enqueueUpload(assetKey: 'f', name: 'f', parentId: d, batch: batch)
        ..enqueueUpload(assetKey: 'g', name: 'g', batch: batch)
        ..enqueueUpload(
          assetKey: 'v',
          name: 'v',
          replaceNodeId: v['node_id']! as Uint8List,
          baseObjectId: v['object_id']! as Uint8List,
          batch: batch,
        );
      final since = net.top;
      await t.runAll();
      expect(await marks(since: since), {
        'Личное/object_id/f': true,
        'g': false,
        'v': false,
      });
    });

    test('CRYPTO-4.5-c: a file hidden while its parts are encrypted anew has '
        'hd in the later ones', () async {
      final fk = crypto.randomKey();
      addTearDown(fk.dispose);
      var asked = 0;
      await sendObjectParts(
        crypto: crypto,
        keys: a.ring,
        channel: net,
        objectId: net.id(),
        type: ObjectType.file,
        files: [net.bytes(50), net.bytes(50)],
        size: 100,
        mtimeMs: 0,
        mime: 'text/plain',
        fk: fk.extractBytes(),
        hidden: () => asked++ > 0,
      );
      expect(asked, 2);
      expect((await scanFiles(a.engine, net)).single.hidden, isTrue);
    });

    test('a resumed upload asks again', () async {
      final d = net.id();
      await a.run([folder(d, null, 'Потом')]);
      net.injectFailure(const NetworkError('off'), op: 'sendPart', times: 50);
      final t = await send(a, ['f'], parent: d);
      net.clearFailures();
      await a.run([hide(d)]);
      await t.runAll();
      expect(await marks(), {'Потом/f': true});
    });

    test('SYNC-4.5-e: a container whose files were hidden before it was sent '
        'gets new keys and hd', () async {
      final d = net.id();
      await a.run([folder(d, null, 'Потом')]);
      net.injectFailure(const NetworkError('off'), op: 'sendPart', times: 50);
      final t = await send(a, ['f', 'g'], parent: d);
      net.clearFailures();
      Object? box() => rows(
        a,
        'SELECT object_id FROM own_uploads WHERE abandoned = 0',
      ).single['object_id'];
      final first = box();
      await a.run([hide(d)]);
      await t.runAll();
      expect(box(), isNot(first));
      expect(await marks(), {'Потом/f': true, 'Потом/g': true});
    });

    test(
      'SYNC-4.5-a: when only some were hidden they are split again',
      () async {
        final d = net.id();
        await a.run([folder(d, null, 'Потом')]);
        net.injectFailure(const NetworkError('off'), op: 'sendPart', times: 50);
        final t = transfers(a);
        final batch = t.newBatch();
        for (final (i, p) in [d, d, null].indexed) {
          files['$i'] = MemorySource(patternBytes(1000, i));
          t.enqueueUpload(
            assetKey: '$i',
            name: '$i',
            parentId: p,
            batch: batch,
          );
        }
        await t.runAll();
        net.clearFailures();
        await a.run([hide(d)]);
        await t.runAll();
        expect(await marks(), {'Потом/0': true, 'Потом/1': true, '2': false});
        expect(rows(a, 'SELECT 1 FROM upload_queue'), isEmpty);
      },
    );

    test('a repack copies hd', () async {
      await send(a, ['f', 'g'], parent: secret);
      await a.settle();
      final f = rows(a, "SELECT * FROM nodes WHERE name = 'f'").single;
      await a.run([
        hide(secret, false),
        op('node.purge', {'node_id': f['node_id']}),
      ]);
      later(24 * 31);
      await a.run([
        op('object.gc', {'object_id': f['object_id']}),
      ]);
      final since = net.top;
      a.engine.noteFreshMessage(date: net.clock, nowSeconds: clockMs ~/ 1000);
      await ContainerRepacker(
        engine: a.engine,
        channel: net,
        nowMs: () => clockMs,
      ).run(clockMs ~/ 1000);
      expect(await marks(since: since), {'Личное/g': true});
    });

    test('CRYPTO-4.5-g: a rotation decides anew; a file moved out keeps no '
        'name of the hidden folder', () async {
      await send(a, ['f', 'g'], parent: secret);
      await send(a, ['p', 'q']);
      await a.settle();
      final open = net.id();
      await a.run([folder(open, null, 'Фото')]);
      await rotate(a);
      // Also what still waits in the queue counts.
      a.enqueue([
        op('node.move', {'node_id': nodeNamed(a, 'f'), 'parent_id': open}),
        hide(nodeNamed(a, 'p')),
      ]);
      final since = net.top;
      await reencryptor(a).run();
      expect(await marks(since: since), {
        'Фото/f': false,
        'Личное/g': true,
        'p': true,
        'q': false,
      });
    });

    test('CRYPTO-4.5-c: the same for stand-alone files', () async {
      await send(a, ['f'], parent: secret);
      await send(a, ['g'], parent: secret);
      await send(a, ['p']);
      await a.settle();
      final v = rows(a, "SELECT * FROM nodes WHERE name = 'g'").single;
      await a.run([
        op('node.move', {'node_id': nodeNamed(a, 'f'), 'parent_id': null}),
        op('node.move', {'node_id': v['node_id'], 'parent_id': null}),
      ]);
      // The object of `g` stays only as an older version: no path at all.
      files['g'] = MemorySource(patternBytes(900, 9));
      final t = transfers(a)
        ..enqueueUpload(
          assetKey: 'g',
          name: 'g',
          replaceNodeId: v['node_id']! as Uint8List,
          baseObjectId: v['object_id']! as Uint8List,
        );
      await t.runAll();
      await a.settle();
      await rotate(a);
      a.enqueue([hide(nodeNamed(a, 'p'))]);
      final since = net.top;
      await reencryptor(a).run();
      final after = await marks(since: since);
      expect(after, {'f': false, 'g': false, null: false, 'p': true});
    });
  });

  for (final single in [false, true]) {
    final names = single ? ['f'] : ['f', 'g'];
    Set<String> at(String dir) => {for (final n in names) '!$dir$n'};
    const back = 'Восстановленные скрытые/';

    group(
      'SYNC-10-f: the writer of ${single ? 'a stand-alone file' : 'a '
                'container'} is gone',
      () {
        setUp(() => send(a, names, parent: secret));
        // A stand-alone file has only its name for a path.
        const kept = '$backЛичное/';

        for (final (what, ops) in <(String, List<KnownOp> Function())>[
          (
            'renamed',
            () => [
              op('node.rename', {'node_id': secret, 'name': 'Другое'}),
            ],
          ),
          ('made visible', () => [hide(secret, false)]),
          (
            'moved to the bin',
            () => [
              op('node.trash', {'node_id': secret}),
            ],
          ),
          (
            'deleted',
            () => [
              op('node.purge', {'node_id': secret}),
            ],
          ),
        ]) {
          test(
            'the hidden folder was $what: nothing in the open tree',
            () async {
              await b.run(ops());
              later(25);
              await check(b);
              expect(tree(b), at(kept));
              await a.pull();
              expect(a.hash, b.hash);
            },
          );
        }

        test('the hidden folder was moved', () async {
          final d = net.id();
          await b.run([
            folder(d, null, 'Архив'),
            op('node.move', {'node_id': secret, 'parent_id': d}),
          ]);
          later(25);
          await check(b);
          expect(tree(b), at(kept));
        });

        test('SYNC-6.5-b: a recovery without the journal', () async {
          await net.deleteMessages([
            for (final m in net.messages)
              if (m.text != null) m.id,
          ]);
          final e = device('E');
          await e.run([register(e)]);
          final r = Recovery(engine: e.engine, channel: net);
          expect(await r.fromCaptions(), names.length);
          // One record makes the folder, already hidden.
          expect(e.push(), isTrue);
          await e.pull();
          expect(rows(e, 'SELECT hidden FROM nodes WHERE parent_id IS NULL'), [
            {'hidden': 1},
          ]);
          await e.settle();
          expect(tree(e), at(kept));
        });

        for (final (what, op_) in [
          ('deleted', 'node.purge'),
          ('in the bin', 'node.trash'),
          ('visible', null),
        ]) {
          test('the chosen folder is $what before the record is sealed: the '
              'place is chosen again', () async {
            await b.run([
              op('node.rename', {'node_id': secret, 'name': 'Другое'}),
            ]);
            later(25);
            await check(b); // makes «Восстановленные скрытые»
            // «Восстановленные скрытые» itself stays (SYNC-5.2-h).
            final root = nodeNamed(
              b,
              op_ == null ? recoveredHiddenFolderName : 'Личное',
            );
            await send(a, [for (final n in names) '${n}2'], parent: secret);
            later(25);
            await decide(b);
            final c = device('C');
            await c.run([
              register(c),
              op_ == null ? hide(root, false) : op(op_, {'node_id': root}),
            ]);
            await b.settle();
            expect(b.stopped, isNull);
            expect(b.engine.pendingOps(), isEmpty);
            for (final n in names) {
              expect(
                tree(b).where((p) => p.endsWith('${n}2')).single,
                startsWith('!'),
              );
            }
            await c.pull();
            expect(c.hash, b.hash);
          });
        }

        test(
          'an open folder of that name is not used; two checks in a row make '
          'one hidden folder',
          () async {
            final open = net.id();
            await b.run([
              folder(open, null, recoveredHiddenFolderName),
              op('node.purge', {'node_id': secret}),
            ]);
            later(25);
            await decide(b);
            await send(a, [for (final n in names) '${n}2'], parent: secret);
            later(25);
            await decide(b); // the first one still waits in the queue
            await b.settle();
            expect(
              rows(
                b,
                'SELECT name FROM nodes WHERE parent_id IS NULL AND '
                'hidden = 1 AND purged = 0',
              ),
              [
                {'name': '$recoveredHiddenFolderName (2)'},
              ],
            );
            expect(tree(b).every((p) => p.startsWith('!')), isTrue);
            expect(tree(b), hasLength(names.length * 2));
          },
        );
      },
    );
  }

  group('SYNC-10-f: the place', () {
    test('a container goes back into the hidden folder still there', () async {
      await send(a, ['f', 'g'], parent: secret);
      later(25);
      await check(b);
      expect(tree(b), {'!Личное/f', '!Личное/g'});
      expect(rows(b, 'SELECT 1 FROM nodes WHERE kind = 1'), hasLength(1));
    });

    test('next to a hidden neighbour, though another one is visible', () async {
      await send(a, ['f', 'g', 'h'], parent: secret);
      final ops = a.engine.pendingOps();
      await b.run(ops.sublist(0, 5)); // the container, f and g
      await b.run([
        op('node.move', {'node_id': nodeNamed(b, 'f'), 'parent_id': null}),
        op('node.rename', {'node_id': secret, 'name': 'Другое'}),
      ]);
      later(25);
      await check(b);
      expect(tree(b), {'f', '!Другое/g', '!Другое/h'});
    });

    test('never into the bin; all known files deleted for good', () async {
      await send(a, ['f', 'g', 'h'], parent: secret);
      final ops = a.engine.pendingOps();
      await b.run(ops.sublist(0, 5));
      await b.run([
        op('node.purge', {'node_id': nodeNamed(b, 'f')}),
        op('node.trash', {'node_id': secret}),
      ]);
      later(25);
      await check(b);
      expect(tree(b), contains('!Восстановленные скрытые/Личное/h'));

      await b.run([
        op('node.purge', {'node_id': secret}),
      ]);
      expect(tree(b), {'!Восстановленные скрытые/Личное/h'});
    });

    test('a path into «Восстановленные скрытые» is not nested', () async {
      final e = device('E');
      final root = net.id();
      await a.run([folder(root, null, recoveredHiddenFolderName), hide(root)]);
      await send(a, ['f', 'g'], parent: root);
      await Recovery(engine: e.engine, channel: net).fromCaptions();
      await e.settle();
      // The journal of A is in the channel too: two folders of that name.
      expect(
        tree(e).every(
          (p) =>
              RegExp(r'^!Восстановленные скрытые( \(2\))?/[fg]$').hasMatch(p),
        ),
        isTrue,
      );
      expect(tree(e), hasLength(2));
    });
  });

  group('SYNC-10-f: hd of one part', () {
    test('makes the file hidden', () async {
      await partly(seed: 1, path: 'x/a', count: 2, sent: 2, hd: {1});
      later(25);
      await check(b);
      expect(tree(b), {'!Восстановленные скрытые/x/a'});
    });

    test('of an incomplete object, or of an orphan too young, hides the same '
        'content', () async {
      await partly(seed: 1, path: 'x/a', count: 1, sent: 1, hd: {});
      await partly(seed: 2, path: 'x/b', count: 1, sent: 1, hd: {});
      await partly(seed: 3, path: 'x/c', count: 1, sent: 1, hd: {});
      later(25);
      await partly(seed: 1, path: 'y/a', count: 3, sent: 1, hd: {0});
      await send(a, ['f', 'g'], parent: secret, seeds: [2, 4]);
      await check(b);
      expect(tree(b), {
        '!Восстановленные скрытые/x/a',
        '!Восстановленные скрытые/x/b',
        'x/c',
      });
    });
  });

  test('SYNC-10-f: content hidden between the check and the sealing hides a '
      'stand-alone file without hd', () async {
    await partly(seed: 1, path: 'x/a', count: 1, sent: 1, hd: {});
    later(25);
    await decide(b);
    final c = device('C');
    await c.run([register(c)]);
    await send(c, ['copy'], parent: secret, seeds: [1]);
    await c.settle();
    await b.settle();
    expect(tree(b), {'!Личное/copy', '!Восстановленные скрытые/x/a'});
  });

  for (final purge in [false, true]) {
    test('SYNC-10-f: a copy without hd and without c of a hidden file '
        '${purge ? 'deleted for good ' : ''}is not shown', () async {
      await send(a, ['f'], parent: secret, seeds: [1]);
      await a.settle();
      await b.pull();
      if (purge) {
        await b.run([
          op('node.purge', {'node_id': nodeNamed(b, 'f')}),
        ]);
      }
      await partly(seed: 1, path: 'x/a', count: 1, sent: 1, hd: {}, cid: false);
      // With c it is known to be another file, whatever its size.
      await partly(seed: 2, path: 'x/b', count: 1, sent: 1, hd: {});
      later(25);
      await check(b);
      expect(tree(b), {
        if (!purge) '!Личное/f',
        '!Восстановленные скрытые/x/a',
        'x/b',
      });
    });
  }

  test('SYNC-10-f: a copy with c but without hd of a hidden file registered '
      'without c is not shown when the size is the same', () async {
    final o = net.id();
    await b.run([
      op('object.add', {...objectAdd(net, o).fields, 'size': 1000}),
      fileNode(net.id(), secret, 'f', o),
    ]);
    await partly(seed: 1, path: 'x/a', count: 1, sent: 1, hd: {});
    later(25);
    await check(b);
    expect(tree(b), {'!Личное/f', '!Восстановленные скрытые/x/a'});
  });

  test(
    'SYNC-10-f: the same, hidden between the check and the sealing',
    () async {
      await partly(seed: 1, path: 'x/a', count: 1, sent: 1, hd: {}, cid: false);
      later(25);
      await decide(b);
      final c = device('C');
      await c.run([register(c)]);
      await send(c, ['copy'], parent: secret, seeds: [1]);
      await c.settle();
      await b.settle();
      expect(tree(b), {'!Личное/copy', '!Восстановленные скрытые/x/a'});
    },
  );

  for (final (what, single, young) in [
    ('a stand-alone file, its copy is too young', true, true),
    ('a stand-alone file, its copy is adopted with it', true, false),
    ('a file of a container, its copy is too young', false, true),
  ]) {
    test('SYNC-10-f: hidden by a copy with hd, the chosen folder is made '
        'visible before the sealing: $what', () async {
      await partly(seed: 9, path: 'x/z', count: 1, sent: 1, hd: {0});
      later(25);
      await check(b); // makes «Восстановленные скрытые»
      final root = nodeNamed(b, recoveredHiddenFolderName);
      if (single) {
        await partly(seed: 1, path: 'x/a', count: 1, sent: 1, hd: {});
      } else {
        await send(a, ['a', 'q'], seeds: [1, 2]);
      }
      if (young) later(25);
      await partly(seed: 1, path: 'y/a', count: 1, sent: 1, hd: {0});
      if (!young) later(25);
      await decide(b);
      final c = device('C');
      await c.run([register(c), hide(root, false)]);
      await b.settle();
      expect(b.stopped, isNull);
      final copies = tree(b).where((p) => p.endsWith('a'));
      expect(copies, hasLength(young ? 1 : 2));
      expect(copies, everyElement(startsWith('!')));
      if (!single) expect(tree(b), contains('q'));
    });
  }

  for (final recover in [false, true]) {
    test('SYNC-10-f: files without hd wait for a container whose directory '
        'needs a newer Mnemos (${recover ? 'recovery' : 'check'})', () async {
      await partly(seed: 1, path: 'x/a', count: 1, sent: 1, hd: {});
      await partly(seed: 5, path: 'x/h', count: 1, sent: 1, hd: {0});
      await rotate(b);
      final c = device('C', keyVersion: 2);
      final dir = cborEncode({'v': 2, 'e': <Object?>[]});
      final box = await uploadContainer(
        c,
        const [],
        plaintext: Uint8List.fromList([
          ...(ByteData(4)..setUint32(0, dir.length)).buffer.asUint8List(),
          ...dir,
        ]),
      );
      later(25);
      final r = await decide(b, recover: recover);
      expect(r.newerContainers, [box.parts.single.msgId]);
      expect(r.waiting, 1);
      await b.settle();
      expect(tree(b), {'!Восстановленные скрытые/x/h'});
    });

    test('SYNC-10-f: files without hd wait while a container of a newer key '
        'version is not read (${recover ? 'recovery' : 'check'})', () async {
      await partly(seed: 1, path: 'x/a', count: 1, sent: 1, hd: {});
      await partly(seed: 5, path: 'x/h', count: 1, sent: 1, hd: {0});
      await send(a, ['p', 'q'], seeds: [2, 6]); // an older container
      await rotate(b);
      final c = device('C', keyVersion: 2);
      await c.pull();
      await send(c, ['f', 'g'], parent: secret, seeds: [1, 2]);
      await partly(
        seed: 7,
        path: 'x/new',
        count: 1,
        sent: 1,
        hd: {},
        keyVersion: 2,
      );
      net.unread = (await scanContainers(c.engine, net)).first.msgId;
      later(25);

      // What the recovery held back is not adopted by the next check.
      var r = await decide(b, recover: recover);
      expect(r.waiting, 3);
      expect(r.unreadContainers, [net.unread]);
      await b.settle();
      expect(tree(b), {'!Восстановленные скрытые/x/h', 'x/new'});
      r = await check(b);
      expect(r.waiting, 3);
      expect(tree(b), hasLength(2));

      net.unread = null;
      r = await check(b);
      expect(r.waiting, 0);
      expect(tree(b).where((p) => !p.startsWith('!')), {'x/new', 'q'});
      for (final n in rows(
        b,
        'SELECT object_id FROM nodes WHERE kind = 2 '
        "AND name NOT IN ('new', 'q')",
      )) {
        expect(objectIsHidden(b.engine, n['object_id']! as Uint8List), isTrue);
      }
    });
  }
}
