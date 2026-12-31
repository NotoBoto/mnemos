// Paths of the mirror and of the move to a new channel that the scenarios
// of mirror_test.dart leave out (INDEX_SYNC_SPEC.md 12): journal blocks in
// a mirror, a second-account mirror restored into a channel of a new
// account, garbage collection inside a mirror channel, the read-only
// mirror view, and what another device re-sends or re-uploads when it
// moves (SYNC-12.6-e): a new version, an upload cut off before the move,
// a record the new epoch saw but the device never confirmed.
import 'dart:async';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_core/testing.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';

void main() {
  setUpAll(initCrypto);

  late InMemoryChannelBackend channel;
  late CoreHost host;
  late int nowMs;
  late Map<String, LocalSource> files;
  late Map<String, MemorySink> sinks;
  final dbs = <Database>[];
  final events = <HostEvent>[];
  StreamSubscription<HostEvent>? sub;
  final password = pw('correct horse battery');

  setUp(() {
    channel = InMemoryChannelBackend(random: null);
    nowMs = channel.clock * 1000;
    host = CoreHost(crypto: crypto, nowMs: () => nowMs, sleep: (_) async {});
    files = {};
    sinks = {};
    events.clear();
    sub = host.events.listen(events.add);
  });

  tearDown(() async {
    await sub?.cancel();
    await host.dispose();
    for (final d in dbs) {
      d.close();
    }
    dbs.clear();
  });

  Database newDb() {
    final db = sqlite3.openInMemory();
    dbs.add(db);
    return db;
  }

  Future<OpenedStorage> join([InMemoryChannelBackend? on]) => openStorage(
    crypto: crypto,
    channel: on ?? channel,
    password: password,
    keysService: fastKeys(),
  );

  Future<Profile> open(
    String id,
    OpenedStorage s, {
    InMemoryChannelBackend? on,
    Database? db,
    Uint8List? deviceId,
    int? channelRef,
    AcceptedKeys? loginKeys,
  }) => host.openProfile(
    ProfileConfig(
      id: id,
      db: db ?? newDb(),
      sqlite: sqlite3,
      backend: on ?? channel,
      keys: s.keys,
      storageId: s.storageId,
      deviceId: deviceId ?? crypto.randomBytes(16),
      deviceName: id,
      sources: (k) => files[k],
      sinks: (k, {required resumeAt}) async =>
          sinks.putIfAbsent(k, MemorySink.new),
      batchDelay: Duration.zero,
      channelRef: channelRef,
      loginKeys: loginKeys,
    ),
  );

  Future<void> upload(
    Profile p,
    String key,
    String path,
    Uint8List data,
  ) async {
    files[key] = MemorySource(data);
    p.putFile(key, path);
    expect(await p.runTransfers(), 1);
  }

  Future<Uint8List> fetch(Profile p, String path) async {
    final key = 'out:${p.id}:$path';
    sinks.remove(key);
    p.download(path, key);
    await p.runTransfers();
    return Uint8List.fromList(sinks[key]!.bytes);
  }

  /// Opens the storage from [store] and replays the mirror into a new
  /// engine, as the restore screen does.
  Future<(SyncEngine, Database, Uint8List, MirrorView, Uint8List)> restore(
    MirrorStore store,
  ) async {
    final (st, keysBin) = await openMirrorStorage(
      crypto: crypto,
      store: store,
      password: password,
      keysService: fastKeys(),
    );
    final view = MirrorView(
      store,
      await readMirror(crypto: crypto, keys: st.keys, store: store),
    );
    final db = newDb();
    final dev = crypto.randomBytes(16);
    final engine = SyncEngine(
      db: db,
      crypto: crypto,
      keys: st.keys,
      storageId: st.storageId,
      deviceId: dev,
      blockLoader: mirrorBlockLoader(crypto, view),
    );
    await restoreFromMirror(engine: engine, view: view, sqlite: sqlite3);
    return (engine, db, dev, view, keysBin);
  }

  /// Names that do not compress: a burst of them cannot fit one text
  /// message and goes as a journal block (4.1, 4.4).
  String noise() => hexOf(crypto.randomBytes(24));

  int count(Database db, String sql) =>
      db.select('SELECT count(*) AS n FROM ($sql)').first['n'] as int;

  int blockRecords(SyncEngine e) =>
      e.sql.one('SELECT count(*) AS n FROM journal_blocks')!['n']! as int;

  // ======================================================= journal blocks

  group('journal blocks in a mirror (SYNC-12.1-a, SYNC-4.4-a)', () {
    test('a block written after the last snapshot is copied with its parts; '
        'the restore reads it by (object, part) and reaches the same '
        'state', () async {
      final s = await createStorage(
        crypto: crypto,
        channel: channel,
        password: password,
        keysService: fastKeys(),
      );
      final a = await open('A', s);
      await upload(a, 'f', 'Фото/до.jpg', patternBytes(5000, 1));
      await a.snapshotNow();
      for (var i = 0; i < 150; i++) {
        a.mkdirs('Пачка/${noise()}');
      }
      await a.flush();
      expect(blockRecords(a.engine), greaterThan(0), reason: 'a block');
      final mid = await a.setMirror(kind: MirrorKinds.disk, enabled: true);
      final fs = MemoryMirrorFileSystem();
      await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      final again = await a.runMirror(
        mid,
        DiskMirrorStore(fs, source: channel),
      );
      expect(again.caughtUp, isTrue);

      final (engine, _, _, view, _) = await restore(DiskMirrorStore(fs));
      expect(view.contents.emergency, isFalse);
      expect(engine.readOnly, isFalse);
      expect(engine.stateHash(), a.engine.stateHash());
      expect(
        engine.sql.select(
          'SELECT 1 FROM nodes WHERE parent_id IS NOT '
          'NULL AND kind = 1',
        ),
        hasLength(greaterThanOrEqualTo(150)),
      );

      // The emergency path (SYNC-12.2-b): no map, the block is still found
      // by its object and part number.
      fs.files.removeWhere((k, _) => k.startsWith('meta/map/'));
      final (e2, _, _, v2, _) = await restore(DiskMirrorStore(fs));
      expect(v2.contents.emergency, isTrue);
      expect(e2.readOnly, isFalse);
      // Dates are approximate on this path (12.2-b), so the hash may
      // differ; the tree and the objects may not.
      String rows(SyncEngine e, String sql) =>
          [for (final r in e.sql.select(sql)) r.values.toString()].join('\n');
      for (final sql in const [
        'SELECT node_id, parent_id, kind, name, object_id, trashed_at, purged '
            'FROM nodes ORDER BY node_id',
        'SELECT object_id, type, size, state FROM objects ORDER BY object_id',
      ]) {
        expect(rows(e2, sql), rows(engine, sql));
      }
    });

    test('a block part missing from the mirror stops the restore as an '
        'unavailable block, not as a crash (SYNC-4.4-b)', () async {
      final s = await createStorage(
        crypto: crypto,
        channel: channel,
        password: password,
        keysService: fastKeys(),
      );
      final a = await open('A', s);
      await a.snapshotNow();
      for (var i = 0; i < 150; i++) {
        a.mkdirs(noise());
      }
      await a.flush();
      final mid = await a.setMirror(kind: MirrorKinds.disk, enabled: true);
      final fs = MemoryMirrorFileSystem();
      await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      final partMsg =
          a.engine.sql.one('SELECT part_msg FROM journal_blocks')!['part_msg']!
              as int;
      final block = parsePartFileName(channel.byId(partMsg)!.fileName)!.$1;
      expect(fs.files.remove('objects/$block/0.mnm'), isNotNull);
      await expectLater(
        restore(DiskMirrorStore(fs)),
        throwsA(
          isA<MirrorRestoreFailed>().having(
            (e) => e.reason,
            'reason',
            startsWith(StopReason.blockUnavailable.name),
          ),
        ),
      );
    });
  });

  // ================================================ second-account mirror

  test('a second-account mirror restored into the channel of a new account '
      '(12.5 «Восстановить из копии»): parts are streamed from the mirror '
      'channel and uploaded again; the mirror channel is left as it was '
      '(SYNC-12.6-b, SYNC-12.6-f)', () async {
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      password: password,
      keysService: fastKeys(),
    );
    final a = await open('A', s);
    final content = {
      'Фото/большое.jpg': patternBytes(1024 * 1024 + 9, 4),
      'Фото/малое.jpg': patternBytes(1200, 5),
    };
    var i = 0;
    for (final e in content.entries) {
      await upload(a, 'k${i++}', e.key, e.value);
    }
    await a.snapshotNow();
    final mirror = InMemoryChannelBackend(random: null, chatId: -1003);
    channel.peers[mirror.chatId] = mirror;
    final mid = await a.setMirror(
      kind: MirrorKinds.account,
      enabled: true,
      target: cborEncode({'chat': mirror.chatId}),
    );
    ChannelMirrorStore copying() => ChannelMirrorStore(
      mirror: mirror,
      source: channel,
      mirrorChatId: mirror.chatId,
    );
    await a.runMirror(mid, copying());
    await a.runMirror(mid, copying());

    final (engine, db, dev, view, keysBin) = await restore(
      ChannelMirrorStore(mirror: mirror),
    );
    expect(engine.stateHash(), a.engine.stateHash());
    final fresh = InMemoryChannelBackend(random: null, chatId: -1004);
    final mirrorBefore = mirror.messages.length;
    final r = await ChannelSwitch(
      engine: engine,
      view: view,
      sqlite: sqlite3,
      newChannel: fresh,
      newChannelRef: 4,
      keysBin: keysBin,
      fromMirrorChannel: false,
      nowMs: () => nowMs,
    ).run();
    expect(r.epoch, 1);
    expect(r.outsideMirror, 0);
    expect(r.uploadedParts, content.length);
    expect(mirror.messages.length, mirrorBefore, reason: 'mirror untouched');
    expect(mirror.calls['readRange'] ?? 0, greaterThan(0), reason: 'streamed');

    final rp = await open(
      'R',
      await join(fresh),
      on: fresh,
      db: db,
      deviceId: dev,
      channelRef: 4,
    );
    await rp.flush();
    for (final e in content.entries) {
      expect(await fetch(rp, e.key), e.value, reason: e.key);
    }
  });

  test('a channel switch on a device with a container task sent to the '
      'old channel: the task keeps only its files, own_uploads and groups '
      'without operations are cleared (SYNC-12.6-e; adversary #108 '
      'recheck, N1)', () async {
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      password: password,
      keysService: fastKeys(),
    );
    final a = await open('A', s);
    await upload(a, 'x', 'Фото/x.jpg', patternBytes(1200, 5));
    await a.snapshotNow();
    final mid = await a.setMirror(kind: MirrorKinds.disk, enabled: true);
    final fs = MemoryMirrorFileSystem();
    await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
    await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
    final (engine, _, _, view, keysBin) = await restore(DiskMirrorStore(fs));
    // The device that runs the switch had a container sent, not registered.
    final coid = crypto.randomBytes(16);
    engine.sql.exec('INSERT INTO upload_queue(item) VALUES (?)', [
      cborEncode({
        'kind': 'container',
        'prio': 0,
        'members': [7, 8],
        'coid': coid,
        'msg': 4242,
        'date': 1700000000,
        'size': 2000,
        'inflight': crypto.randomBytes(32),
      }),
    ]);
    engine.noteOwnUpload(coid, crypto.randomBytes(32));
    engine.sql.exec(
      'INSERT INTO pending_groups(container, msg_date) VALUES (?, ?)',
      [coid, 1700000000],
    );
    final fresh = InMemoryChannelBackend(random: null, chatId: -1005);
    await ChannelSwitch(
      engine: engine,
      view: view,
      sqlite: sqlite3,
      newChannel: fresh,
      newChannelRef: 2,
      keysBin: keysBin,
      fromMirrorChannel: false,
      nowMs: () => nowMs,
    ).run();
    final item =
        cborDecode(
              engine.sql.one('SELECT item FROM upload_queue')!['item']!
                  as Uint8List,
            )!
            as Map;
    expect(item, {
      'kind': 'container',
      'prio': 0,
      'members': [7, 8],
    });
    expect(engine.sql.select('SELECT * FROM own_uploads'), isEmpty);
    expect(engine.sql.select('SELECT * FROM pending_groups'), isEmpty);
  });

  test('a mirror channel removes copies of collected parts by message id; '
      'copies it may not delete stay and are retried by the next run '
      '(SYNC-12.1-b, check 20 of stage 1)', () async {
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      password: password,
      keysService: fastKeys(),
    );
    final a = await open('A', s);
    await upload(a, 'x', 'Старое/x.bin', patternBytes(5000, 1));
    await upload(a, 'y', 'Новое/y.bin', patternBytes(6000, 2));
    final mirror = InMemoryChannelBackend(random: null, chatId: -1003);
    channel.peers[mirror.chatId] = mirror;
    final mid = await a.setMirror(
      kind: MirrorKinds.account,
      enabled: true,
      target: cborEncode({'chat': mirror.chatId}),
    );
    ChannelMirrorStore store() => ChannelMirrorStore(
      mirror: mirror,
      source: channel,
      mirrorChatId: mirror.chatId,
    );
    await a.runMirror(mid, store());
    final gone = a.stat('Старое/x.bin')!.objectId!;
    final kept = a.stat('Новое/y.bin')!.objectId!;
    Iterable<int> copiesOf(Uint8List object) => [
      for (final m in mirror.messages)
        if (parsePartFileName(m.fileName)?.$1 == hexOf(object)) m.id,
    ];
    final goneCopies = copiesOf(gone).toList();
    expect(goneCopies, isNotEmpty);

    a.trash('Старое/x.bin');
    await a.flush();
    a.purge('Старое/x.bin');
    await a.flush();
    channel.clock += 31 * 24 * 3600;
    nowMs = channel.clock * 1000;
    channel.post(null);
    await a.runMaintenance(unmeteredOrPc: true);
    expect(await a.runMaintenance(unmeteredOrPc: true), contains('object.gc'));

    // The main account may not delete in the mirror: the copies stay.
    mirror.injectFailure(
      const ChannelError(403, 'MESSAGE_DELETE_FORBIDDEN'),
      op: 'delete',
    );
    final denied = await a.runMirror(mid, store());
    expect(denied.caughtUp, isTrue);
    expect(denied.removeFailed, goneCopies.length);
    expect(copiesOf(gone), goneCopies);

    final run = await a.runMirror(mid, store());
    expect(run.removeFailed, 0);
    expect(run.removed, goneCopies.length);
    expect(copiesOf(gone), isEmpty);
    expect(mirror.deleted, containsAll(goneCopies));
    expect(copiesOf(kept), isNotEmpty);
  });

  // ============================================================ the view

  test('the mirror view is read-only and serves only what the mirror holds; '
      'the storage opens with exactly one secret (12.5)', () async {
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      password: password,
      keysService: fastKeys(),
    );
    final a = await open('A', s);
    final mid = await a.setMirror(kind: MirrorKinds.disk, enabled: true);
    final fs = MemoryMirrorFileSystem();
    await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
    final store = DiskMirrorStore(fs);

    await expectLater(
      openMirrorStorage(crypto: crypto, store: store),
      throwsArgumentError,
    );
    await expectLater(
      openMirrorStorage(
        crypto: crypto,
        store: store,
        password: password,
        recoveryKey: s.recoveryKey,
      ),
      throwsArgumentError,
    );
    await expectLater(
      openMirrorStorage(
        crypto: crypto,
        store: DiskMirrorStore(MemoryMirrorFileSystem()),
        password: password,
        keysService: fastKeys(),
      ),
      throwsStateError,
    );

    final (st, _) = await openMirrorStorage(
      crypto: crypto,
      store: store,
      password: password,
      keysService: fastKeys(),
    );
    final contents = await readMirror(
      crypto: crypto,
      keys: st.keys,
      store: store,
    );
    // Batches of another mirror are not this mirror's map.
    final other = await readMirror(
      crypto: crypto,
      keys: st.keys,
      store: store,
      mirrorId: crypto.randomBytes(16),
    );
    expect(other.emergency, isTrue);
    expect(contents.emergency, isFalse);

    final view = MirrorView(store, contents);
    final first = (await view.history()).first;
    final got = await view.getMessages([first.id, first.id + 1000000]);
    expect(got.first?.id, first.id);
    expect(got.last, isNull);
    expect(await view.pinnedMessages(), isEmpty);
    expect(() => view.downloadDocument(first.id + 1000000), throwsStateError);
    await expectLater(
      view.partBytes(hexOf(crypto.randomBytes(16)), 0),
      throwsA(isA<ChannelNotFound>()),
    );
    for (final write in <Future<void> Function()>[
      () => view.sendDocument('x', Uint8List(1)),
      () => view.editCaption(first.id, 'x'),
      () => view.setPinned(first.id, pinned: true),
      () => view.deleteMessages([first.id]),
    ]) {
      expect(write, throwsUnsupportedError);
    }
    expect(fs.files.length, greaterThan(0));
  });

  // ======================================================= the new epoch

  test('positions of the old epoch move to the start of the new one: a '
      'collected object keeps zero part ids and state 3, an unreferenced '
      'object and a conflict are dated at the new keys.bin (SYNC-12.6-b, '
      '«Начало эпохи»)', () async {
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      password: password,
      keysService: fastKeys(),
    );
    final a = await open('A', s);
    final b = await open('B', await join());
    await upload(a, 'gc', 'gc.bin', patternBytes(3000, 1));
    await upload(a, 'unref', 'unref.bin', patternBytes(3100, 2));
    await upload(a, 'w1', 'edit.bin', patternBytes(3200, 3));
    await b.flush();
    // B edits the version it knows while A writes a newer one: a conflict.
    files['wB'] = MemorySource(patternBytes(3300, 4));
    b.putFile('wB', 'edit.bin');
    await upload(a, 'wA', 'edit.bin', patternBytes(3400, 5));
    expect(await b.runTransfers(), 1);
    await a.sync();
    expect(a.engine.sql.select('SELECT 1 FROM conflicts'), isNotEmpty);

    final gc = a.stat('gc.bin')!.objectId!;
    a.trash('gc.bin');
    await a.flush();
    a.purge('gc.bin');
    await a.flush();
    channel.clock += 31 * 24 * 3600;
    nowMs = channel.clock * 1000;
    channel.post(null);
    await a.runMaintenance(unmeteredOrPc: true);
    await b.runMaintenance(unmeteredOrPc: true);
    expect(await a.runMaintenance(unmeteredOrPc: true), contains('object.gc'));
    final unref = a.stat('unref.bin')!.objectId!;
    a.trash('unref.bin');
    await a.flush();
    a.purge('unref.bin');
    await a.flush();

    final mid = await a.setMirror(kind: MirrorKinds.disk, enabled: true);
    final fs = MemoryMirrorFileSystem();
    await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
    await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
    final (engine, _, _, view, keysBin) = await restore(DiskMirrorStore(fs));
    Map<String, Object?> obj(Uint8List id) => engine.sql.one(
      'SELECT state, part_msg_ids, unref_since_msg FROM objects '
      'WHERE object_id = ?',
      [id],
    )!;
    expect(obj(gc)['state'], 3);
    expect(obj(unref)['unref_since_msg'], isNotNull);

    final fresh = InMemoryChannelBackend(random: null, chatId: -1002);
    final r = await ChannelSwitch(
      engine: engine,
      view: view,
      sqlite: sqlite3,
      newChannel: fresh,
      newChannelRef: 2,
      keysBin: keysBin,
      fromMirrorChannel: false,
      nowMs: () => nowMs,
    ).run();
    expect(r.outsideMirror, 0, reason: 'a collected object is not missing');
    final epochStart = fresh.messages
        .firstWhere((m) => m.fileName == keysFileName)
        .id;
    expect(obj(gc)['state'], 3);
    final gcIds = (cborDecode(obj(gc)['part_msg_ids']! as Uint8List)! as List)
        .cast<int>();
    expect(gcIds, isNotEmpty);
    expect(gcIds.every((id) => id == 0), isTrue);
    expect(obj(unref)['unref_since_msg'], epochStart);
    final conflicts = engine.sql.select('SELECT detected_at FROM conflicts');
    expect(conflicts, isNotEmpty);
    for (final c in conflicts) {
      expect(c['detected_at'], epochStart);
    }
  });

  test('the switch publishes only the keys.bin the restored state announces '
      '(CRYPTO-4.4-a): an older copy is refused before anything is '
      'written', () async {
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      password: password,
      keysService: fastKeys(),
    );
    final first = Uint8List.fromList(
      channel.documents[channel.messages
          .firstWhere((m) => m.fileName == keysFileName)
          .id]!,
    );
    final a = await open(
      'A',
      s,
      loginKeys: AcceptedKeys(
        hash: s.keysHash,
        keyVersion: s.keys.currentVersion,
      ),
    );
    final newPassword = pw('another horse battery');
    expect(
      await a.changePassword(newPassword, keysService: fastKeys()),
      KeysUpdateResult.done,
    );
    final mid = await a.setMirror(kind: MirrorKinds.disk, enabled: true);
    final fs = MemoryMirrorFileSystem();
    await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
    await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
    final store = DiskMirrorStore(fs);
    final (st, keysBin) = await openMirrorStorage(
      crypto: crypto,
      store: store,
      password: pw('another horse battery'),
      keysService: fastKeys(),
    );
    expect(hexOf(keysBin), isNot(hexOf(first)));
    final view = MirrorView(
      store,
      await readMirror(crypto: crypto, keys: st.keys, store: store),
    );
    final engine = SyncEngine(
      db: newDb(),
      crypto: crypto,
      keys: st.keys,
      storageId: st.storageId,
      deviceId: crypto.randomBytes(16),
      blockLoader: mirrorBlockLoader(crypto, view),
    );
    await restoreFromMirror(engine: engine, view: view, sqlite: sqlite3);
    final fresh = InMemoryChannelBackend(random: null, chatId: -1002);
    ChannelSwitch sw(Uint8List keys) => ChannelSwitch(
      engine: engine,
      view: view,
      sqlite: sqlite3,
      newChannel: fresh,
      newChannelRef: 2,
      keysBin: keys,
      fromMirrorChannel: false,
      nowMs: () => nowMs,
    );
    await expectLater(
      sw(first).run(),
      throwsA(
        isA<MirrorRestoreFailed>().having(
          (e) => '$e',
          'text',
          contains('not the announced one'),
        ),
      ),
    );
    expect(fresh.messages, isEmpty);
    expect(engine.channelEpoch, 0);
    expect((await sw(keysBin).run()).epoch, 1);
    expect(hexOf(fresh.documents[fresh.messages.first.id]!), hexOf(keysBin));
  });

  // ================================================= moving other devices

  group('another device moves to the new channel (SYNC-12.6-e)', () {
    late OpenedStorage s;
    late Database dbA;
    late Uint8List devA;
    late Profile a;

    /// A with a file, a snapshot and a disk mirror that caught up.
    Future<(Uint8List, MemoryMirrorFileSystem)> before() async {
      s = await createStorage(
        crypto: crypto,
        channel: channel,
        password: password,
        keysService: fastKeys(),
      );
      dbA = newDb();
      devA = crypto.randomBytes(16);
      a = await open('A', await join(), db: dbA, deviceId: devA, channelRef: 1);
      await upload(a, 'doc', 'Документы/отчёт.txt', patternBytes(3000, 1));
      await a.snapshotNow();
      final mid = await a.setMirror(kind: MirrorKinds.disk, enabled: true);
      final fs = MemoryMirrorFileSystem();
      await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      return (mid, fs);
    }

    /// The restore from [fs] and the switch to a fresh channel; returns
    /// the restoring device as a profile there.
    Future<(InMemoryChannelBackend, Profile)> switchTo(
      MemoryMirrorFileSystem fs,
    ) async {
      final (engine, db, dev, view, keysBin) = await restore(
        DiskMirrorStore(fs),
      );
      final fresh = InMemoryChannelBackend(random: null, chatId: -1002);
      await ChannelSwitch(
        engine: engine,
        view: view,
        sqlite: sqlite3,
        newChannel: fresh,
        newChannelRef: 2,
        keysBin: keysBin,
        fromMirrorChannel: false,
        nowMs: () => nowMs,
      ).run();
      final rp = await open(
        'R',
        await join(fresh),
        on: fresh,
        db: db,
        deviceId: dev,
        channelRef: 2,
      );
      await rp.flush();
      return (fresh, rp);
    }

    Future<Profile> moveA(InMemoryChannelBackend fresh) async {
      // Closing a profile closes the client it shares with the others.
      final keys = await join(channel.reopen());
      await host.closeProfile('A');
      events.clear();
      final a2 = await open(
        'A',
        keys,
        on: fresh,
        db: dbA,
        deviceId: devA,
        channelRef: 2,
      );
      await a2.flush();
      await pumpEventQueue();
      return a2;
    }

    test('a new version the old channel took after the mirror is uploaded '
        'again as a version over the object S\' holds', () async {
      final (_, fs) = await before();
      final old = a.stat('Документы/отчёт.txt')!.objectId!;
      final v2 = patternBytes(4100, 9);
      await upload(a, 'doc', 'Документы/отчёт.txt', v2);
      expect(a.stat('Документы/отчёт.txt')!.objectId, isNot(old));
      final (fresh, rp) = await switchTo(fs);
      expect(rp.stat('Документы/отчёт.txt')!.objectId, old);

      // The list «не перенесено» is empty: the source is still here.
      expect(await a.previewChannelMove(fresh), isEmpty);
      final report = await previewRelocation(
        engine: a.engine,
        channel: fresh,
        sqlite: sqlite3,
      );
      expect(report.files.single.isVersion, isTrue);
      expect(hexOf(report.files.single.baseObjectId!), hexOf(old));
      expect(report.files.single.assetKey, 'doc');
      final a2 = await moveA(fresh);
      final moved = events.whereType<ChannelMoved>().single;
      expect(moved.notMoved, isEmpty);
      expect(await a2.runTransfers(), 1);
      await rp.sync();
      final now = rp.stat('Документы/отчёт.txt')!;
      expect(now.objectId, isNot(old));
      expect(await fetch(rp, 'Документы/отчёт.txt'), v2);
      expect(rp.engine.stateHash(), a2.engine.stateHash());
      // The version replaced S'\'s object, not a lost one: no conflict.
      expect(rp.engine.sql.select('SELECT 1 FROM conflicts'), isEmpty);
    });

    test('an upload cut off before the move starts over in the new channel '
        'under a new object; nothing of the old attempt is used', () async {
      final (_, fs) = await before();
      final data = patternBytes(7000, 3);
      files['cut'] = MemorySource(data);
      channel.injectFailure(
        const NetworkError('connection lost'),
        op: 'sendPart',
        times: 1000,
      );
      a.putFile('cut', 'Фото/обрыв.jpg');
      await a.runTransfers();
      final item =
          cborDecode(
                a.engine.sql.one('SELECT item FROM upload_queue')!['item']!
                    as Uint8List,
              )!
              as Map;
      final cutOid = item['oid'] as Uint8List?;
      expect(cutOid, isNotNull, reason: 'the attempt had started');

      final (fresh, rp) = await switchTo(fs);
      final a2 = await moveA(fresh);
      expect(await a2.runTransfers(), 1);
      await rp.sync();
      final f = rp.stat('Фото/обрыв.jpg')!;
      expect(hexOf(f.objectId!), isNot(hexOf(cutOid!)));
      expect(await fetch(rp, 'Фото/обрыв.jpg'), data);
      expect(
        fresh.messages.where(
          (m) => parsePartFileName(m.fileName)?.$1 == hexOf(cutOid),
        ),
        isEmpty,
      );
    });

    /// Two small files of one batch: one container (SYNC-4.5-f).
    List<Uint8List> queueContainer() {
      final batch = a.newUploadBatch();
      final data = [patternBytes(3000, 21), patternBytes(4000, 22)];
      for (var i = 0; i < 2; i++) {
        files['small$i'] = MemorySource(data[i]);
        a.putFile('small$i', 'Мелочь/f$i.txt', batch: batch);
      }
      return data;
    }

    Map<Object?, Object?> containerTask() => [
      for (final r in a.engine.sql.select('SELECT item FROM upload_queue'))
        cborDecode(r['item']! as Uint8List)! as Map,
    ].singleWhere((m) => m['kind'] == 'container');

    /// After the move both files are registered in the new channel, in a
    /// container of a new object, and nothing of [oldCoid] is used.
    Future<void> containerMovedAgain(
      List<Uint8List> data,
      Uint8List oldCoid,
      InMemoryChannelBackend fresh,
      Profile rp,
    ) async {
      final a2 = await moveA(fresh);
      expect(await a2.runTransfers(), 2);
      await a2.flush();
      await rp.sync();
      for (var i = 0; i < 2; i++) {
        expect(await fetch(rp, 'Мелочь/f$i.txt'), data[i]);
      }
      final f0 = rp.stat('Мелочь/f0.txt')!.objectId!;
      final box =
          rp.engine.sql.one(
                'SELECT container FROM objects WHERE object_id = ?',
                [f0],
              )!['container']
              as Uint8List;
      expect(hexOf(box), isNot(hexOf(oldCoid)));
      final msg =
          (cborDecode(
                        rp.engine.sql.one(
                              'SELECT part_msg_ids FROM objects WHERE object_id = ?',
                              [box],
                            )!['part_msg_ids']!
                            as Uint8List,
                      )!
                      as List)
                  .single
              as int;
      expect(fresh.messages.any((m) => m.id == msg), isTrue);
      expect(
        fresh.messages.where(
          (m) => parsePartFileName(m.fileName)?.$1 == hexOf(oldCoid),
        ),
        isEmpty,
      );
      expect(rp.engine.stateHash(), a2.engine.stateHash());
    }

    test('a container whose send failed before the move is built again '
        'under new keys in the new channel (SYNC-4.5-e)', () async {
      final (_, fs) = await before();
      final data = queueContainer();
      channel.injectFailure(
        const NetworkError('connection lost'),
        op: 'sendPart',
        times: 1000,
      );
      await a.runTransfers();
      final task = containerTask();
      expect(task['kind'], 'container');
      expect(task['inflight'], isNotNull, reason: 'the send had started');
      final oldCoid = task['coid']! as Uint8List;
      final (fresh, rp) = await switchTo(fs);
      await containerMovedAgain(data, oldCoid, fresh, rp);
    });

    test('a container sent to the old channel but not registered before '
        'the move is built again in the new channel (SYNC-4.5-e)', () async {
      final (_, fs) = await before();
      final data = queueContainer();
      setCrashHook((p) {
        if (p == 'container.sent') throw StateError('killed');
      });
      try {
        await a.runTransfers();
      } on StateError {
        // killed
      } finally {
        setCrashHook(null);
      }
      final task = containerTask();
      expect(task['msg'], isNotNull, reason: 'the container was sent');
      final oldCoid = task['coid']! as Uint8List;
      final (fresh, rp) = await switchTo(fs);
      await containerMovedAgain(data, oldCoid, fresh, rp);
    });

    test('SYNC-4.5-i, item 5, SYNC-12.6-g: the queued registration of a '
        'container another device registered in the old channel moves: the '
        'files and the edits behind it arrive once', () async {
      final (_, fs) = await before();
      final data = queueContainer();
      channel.injectFailure(
        const NetworkError('connection lost'),
        op: 'sendText',
        times: 1000,
      );
      try {
        await a.runTransfers();
      } on ChannelException {
        // The container went up, its registration did not.
      }
      expect(a.engine.pendingOps(), isNotEmpty);
      a.rename('Мелочь/f0.txt', 'новое.txt');
      await host.closeProfile('A');
      channel.clearFailures();
      channel = channel.reopen();
      final b = await open('B', await join(), channelRef: 1);
      await b.flush();
      await Recovery(engine: b.engine, channel: channel).fromCaptions();
      await b.flush();
      expect(b.stat('Мелочь/f0.txt'), isNotNull);
      final (fresh, rp) = await switchTo(fs);
      final a2 = await moveA(fresh);
      await a2.runTransfers();
      await a2.flush();
      await rp.sync();
      // B has no source of these files: it moves nothing, no second file.
      expect((await b.previewChannelMove(fresh)).map((f) => f.name).toSet(), {
        'f0.txt',
        'f1.txt',
      });
      expect(
        rp.engine.sql.select('SELECT 1 FROM nodes WHERE kind = 2'),
        hasLength(3),
      );
      expect(await fetch(rp, 'Мелочь/новое.txt'), data[0]);
      expect(await fetch(rp, 'Мелочь/f1.txt'), data[1]);
      expect(rp.engine.stateHash(), a2.engine.stateHash());
    });

    test(
      'a record the new epoch saw but this device never confirmed is not '
      'sent again; an operation queued after it is, with no seq gap',
      () async {
        s = await createStorage(
          crypto: crypto,
          channel: channel,
          password: password,
          keysService: fastKeys(),
        );
        dbA = newDb();
        devA = crypto.randomBytes(16);
        final keys = await join();
        a = await open(
          'A',
          await join(),
          db: dbA,
          deviceId: devA,
          channelRef: 1,
        );
        await a.flush();
        await host.closeProfile('A');
        channel = channel.reopen(); // closing a profile closes its client

        // A is killed right after Telegram accepted its record: the record is
        // in the channel, the device never read it back (pending, state
        // "sent"). The same steps as Profile._pushOneNow, without the pull.
        SyncEngine engineA() => SyncEngine(
          db: dbA,
          crypto: crypto,
          keys: keys.keys,
          storageId: s.storageId,
          deviceId: devA,
        );
        void queue(SyncEngine e, String folder) => e.enqueue([
          KnownOp('node.create', {
            'node_id': crypto.randomBytes(16),
            'parent_id': null,
            'kind': 1,
            'name': folder,
            'modified_at': 0,
          }),
        ], nowMs: nowMs);
        Future<void> sendWithoutConfirming(String folder) async {
          final e = engineA();
          queue(e, folder);
          final out = e.nextOutgoing(caughtUp: true, nowMs: nowMs)!;
          final sent = await channel.sendText(out.text!);
          e.onSendSucceeded(out.seq, sent.id);
          e.dispose();
        }

        await sendWithoutConfirming('увидено новой эпохой');
        // B applies it and its mirror copies it before the switch.
        final b = await open('B', await join());
        await b.flush();
        final mid = await b.setMirror(kind: MirrorKinds.disk, enabled: true);
        final fs = MemoryMirrorFileSystem();
        await b.runMirror(mid, DiskMirrorStore(fs, source: channel));
        await b.runMirror(mid, DiskMirrorStore(fs, source: channel));
        // Queued after that, never sent: one record in flight (SYNC-4.1-c).
        final later = engineA();
        queue(later, 'после зеркала');
        expect(later.nextOutgoing(caughtUp: true, nowMs: nowMs), isNull);
        later.dispose();

        final (fresh, rp) = await switchTo(fs);
        expect(rp.stat('увидено новой эпохой'), isNotNull);
        expect(rp.stat('после зеркала'), isNull);
        final e = engineA();
        expect(e.pendingOps(), hasLength(2), reason: 'both unconfirmed');
        final report = await previewRelocation(
          engine: e,
          channel: fresh,
          sqlite: sqlite3,
        );
        e.dispose();
        expect(report.resentOps, 1, reason: 'only the operation never sent');
        expect(report.files, isEmpty);

        final a2 = await open(
          'A',
          await join(),
          on: fresh,
          db: dbA,
          deviceId: devA,
          channelRef: 2,
        );
        await a2.flush();
        await rp.sync();
        expect(
          rp.list('').where((n) => n.name == 'увидено новой эпохой'),
          hasLength(1),
        );
        expect(rp.stat('после зеркала'), isNotNull);
        expect(rp.engine.sql.select('SELECT 1 FROM seq_gaps'), isEmpty);
        expect(a2.engine.pendingOps(), isEmpty);
        expect(a2.engine.stateHash(), rp.engine.stateHash());
      },
    );

    // A moved and renamed a folder there, R renamed it again; then the
    // database of A is a copy from before the move, which moves too.
    for (final (how, sent) in [
      ('made again before the move is sent', true),
      ('made again and confirmed in the old channel is sent', true),
      ('made again and confirmed there by an older app is sent', true),
      (
        'of the copy, confirmed in the old channel later, is not sent twice',
        false,
      ),
    ]) {
      test('SYNC-12.6-e, SYNC-4.5-i, item 6: a database restored from a copy '
          'moves to the new channel: an edit $how', () async {
        final (_, fs) = await before();
        final folder = a.stat('Документы')!.nodeId;
        final keys = await join();
        await host.closeProfile('A');
        channel = channel.reopen();
        void rename(Database db) {
          final e = SyncEngine(
            db: db,
            crypto: crypto,
            keys: keys.keys,
            storageId: s.storageId,
            deviceId: devA,
          );
          e.enqueue([
            KnownOp('node.rename', {'node_id': folder, 'name': 'моё'}),
          ], nowMs: nowMs);
          e.dispose();
        }

        Future<Database> copyOf(Database db) async {
          final copy = newDb();
          await db.backup(copy, nPage: -1).drain<void>();
          return copy;
        }

        late final Database copy;
        if (sent) {
          copy = await copyOf(dbA);
          rename(dbA);
        } else {
          rename(dbA);
          copy = await copyOf(dbA);
        }
        nowMs += 60000;
        final (fresh, rp) = await switchTo(fs);
        Future<Profile> openA(InMemoryChannelBackend on, int ref) async {
          final p = await open(
            'A',
            await join(on),
            on: on,
            db: dbA,
            deviceId: devA,
            channelRef: ref,
          );
          await p.flush();
          return p;
        }

        await openA(fresh, 2);
        await rp.sync();
        expect(rp.stat('моё'), isNotNull);
        rp.rename('моё', 'чужое');
        await rp.flush();
        await host.closeProfile('A');

        dbA = copy;
        nowMs += 60000;
        if (sent) rename(dbA);
        if (!how.contains('before the move')) {
          channel.clock = nowMs ~/ 1000;
          final old = await openA(channel, 1);
          expect(old.stat('моё'), isNotNull);
          expect(old.engine.pendingOps(), isEmpty);
          await host.closeProfile('A');
          if (how.contains('older app')) {
            dbA.execute('UPDATE own_records SET queued = NULL');
          }
        }
        nowMs += 60000;
        final a2 = await openA(fresh.reopen(), 2);
        await a2.sync();
        expect(a2.engine.pendingOps(), isEmpty);
        expect(a2.stat(sent ? 'моё' : 'чужое'), isNotNull);
      });
    }

    Future<Database> copyOf(Database db) async {
      final copy = newDb();
      await db.backup(copy, nPage: -1).drain<void>();
      return copy;
    }

    /// The app of A starts over [db] in the old channel.
    Future<void> reopenA(Database db) async {
      await host.closeProfile('A');
      channel = channel.reopen()..clock = nowMs ~/ 1000;
      dbA = db;
      a = await open('A', await join(), db: db, deviceId: devA, channelRef: 1);
      await a.flush();
      await a.sync();
    }

    List<int> ownSeqs() => [
      for (final r in dbA.select('SELECT seq FROM own_records ORDER BY seq'))
        r['seq']! as int,
    ];

    /// How many renames by A are in the channel of [p].
    int renames(Profile p) => p.engine.sql.select(
      "SELECT 1 FROM action_log WHERE type = 'node.rename' AND dev = ?",
      [devA],
    ).length;

    for (final queued in [false, true]) {
      test('SYNC-12.6-e, SYNC-5.5-o: a database restored from a copy reads its '
          'own later records back, then moves: they are sent again once'
          '${queued ? ', also with an edit of the copy among them' : ''}, a '
          'file is listed as not moved', () async {
        final (_, fs) = await before();
        Database? copy;
        if (!queued) copy = await copyOf(dbA);
        nowMs += 60000;
        a.rename('Документы', 'Первое');
        if (queued) copy = await copyOf(dbA);
        await a.flush();
        nowMs += 60000;
        a.rename('Первое', 'Второе');
        await a.flush();
        await upload(a, 'late', 'late.txt', patternBytes(900, 3));
        await a.flush();
        // Sealed when they were queued, so even the times are the same.
        List<List<Object?>> own() => [
          for (final r in dbA.select('SELECT * FROM own_records ORDER BY seq'))
            r.values,
        ];
        final kept = own();
        expect(kept, isNotEmpty);
        nowMs += 60000;
        await reopenA(copy!);
        expect(a.stat('Второе'), isNotNull);
        expect(a.engine.pendingOps(), isEmpty);
        expect(own(), kept);
        final (fresh, rp) = await switchTo(fs);
        final a2 = await moveA(fresh);
        expect(
          events.whereType<ChannelMoved>().single.notMoved,
          hasLength(1),
          reason: 'the copy does not know the source of the file',
        );
        await a2.flush();
        await rp.sync();
        expect(rp.stat('Второе'), isNotNull);
        expect(renames(rp), 2);
      });
    }

    test('SYNC-12.6-e, SYNC-5.5-o: an own record under a number the restored '
        'database gave to another edit is kept too', () async {
      final (_, fs) = await before();
      final copy = await copyOf(dbA);
      nowMs += 60000;
      a.rename('Документы', 'Первое');
      await a.flush();
      final kept = ownSeqs();
      // The copy numbers an edit of its own before it reads the channel.
      final keys = await join();
      final e = SyncEngine(
        db: copy,
        crypto: crypto,
        keys: keys.keys,
        storageId: s.storageId,
        deviceId: devA,
      );
      e.enqueue([
        KnownOp('node.create', {
          'node_id': crypto.randomBytes(16),
          'parent_id': null,
          'kind': 1,
          'name': 'своё',
          'modified_at': 0,
        }),
      ], nowMs: nowMs);
      final out = e.nextOutgoing(caughtUp: true, nowMs: nowMs)!;
      e.onSendFailed(out.seq);
      e.dispose();
      expect(kept, contains(out.seq));
      await reopenA(copy);
      expect(a.stat('Первое'), isNotNull);
      expect(a.stat('своё'), isNotNull);
      expect(ownSeqs(), containsAll(kept));
      final (fresh, rp) = await switchTo(fs);
      final a2 = await moveA(fresh);
      await a2.flush();
      await rp.sync();
      expect(rp.stat('Первое'), isNotNull);
      expect(rp.stat('своё'), isNotNull);
      expect(renames(rp), 1);
    });

    test('SYNC-12.6-e: own records read back are kept only above what the '
        'mirror has, and not at all without a mirror', () async {
      final (mid, fs) = await before();
      final copy = await copyOf(dbA), other = await copyOf(dbA);
      nowMs += 60000;
      a.rename('Документы', 'Первое');
      await a.flush();
      final first = ownSeqs().last;
      await a.runMirror(
        mid,
        DiskMirrorStore(fs, source: channel),
        forceSeen: true,
      );
      await a.flush();
      a.rename('Первое', 'Второе');
      await a.flush();
      final kept = ownSeqs();
      expect(kept, isNot(contains(first)));
      await reopenA(copy);
      expect(ownSeqs(), kept);
      await a.setMirror(mirrorId: mid, kind: MirrorKinds.disk, enabled: false);
      await a.flush();
      expect(ownSeqs(), isEmpty);
      await reopenA(other);
      // They go with the next own record.
      a.mkdirs('ещё');
      await a.flush();
      expect(ownSeqs(), isEmpty);
    });

    // E3 of the check of #142: two edits of one record, queued before and
    // after the record they are compared with was sealed.
    test('SYNC-12.6-e, SYNC-4.5-i, item 6: a move keeps the time of each edit '
        'of a record, not of the first one', () async {
      final (_, fs) = await before();
      final folder = a.stat('Документы')!.nodeId;
      final keys = await join();
      await host.closeProfile('A');
      channel = channel.reopen();
      void queue(Database db, List<String> names) {
        final e = SyncEngine(
          db: db,
          crypto: crypto,
          keys: keys.keys,
          storageId: s.storageId,
          deviceId: devA,
        );
        for (final n in names) {
          e.enqueue([
            KnownOp('node.rename', {'node_id': folder, 'name': n}),
          ], nowMs: nowMs);
        }
        e.dispose();
      }

      Future<Profile> openA(InMemoryChannelBackend on, int ref) async {
        on.clock = nowMs ~/ 1000;
        final p = await open(
          'A',
          await join(on),
          on: on,
          db: dbA,
          deviceId: devA,
          channelRef: ref,
        );
        await p.flush();
        await p.sync();
        return p;
      }

      queue(dbA, ['раз']);
      final copy = await copyOf(dbA);
      queue(dbA, ['два']);
      nowMs += 60000;
      final (fresh, rp) = await switchTo(fs);
      await openA(fresh, 2);
      await rp.sync();
      expect(renames(rp), 2);
      await host.closeProfile('A');

      // The copy: the second edit is made again, and one record with both is
      // confirmed in the old channel before the move.
      dbA = copy;
      nowMs += 60000;
      queue(dbA, ['два']);
      channel.clock = nowMs ~/ 1000;
      await openA(channel, 1);
      await host.closeProfile('A');
      final record = dbA
          .select('SELECT ops, queued FROM own_records ORDER BY seq DESC')
          .first;
      expect(cborDecode(record['ops']! as Uint8List), hasLength(2));
      expect((cborDecode(record['queued']! as Uint8List)! as List).toSet(), [
        nowMs - 120000,
        nowMs,
      ]);
      nowMs += 60000;
      final on = fresh.reopen();
      final a2 = await openA(on, 2);
      expect(a2.engine.pendingOps(), isEmpty);
      final v = await open('V', await join(on), on: on, channelRef: 2);
      await v.sync();
      expect(renames(v), 3, reason: 'only the edit made again is sent');
    });

    // ---- SYNC-12.6-g: a re-uploaded file moves in its final state -------

    Future<void> queueOps(Profile p, List<KnownOp> ops) async {
      p.engine.enqueue(ops, nowMs: nowMs);
      await p.flush();
    }

    Future<Uint8List> fetchTrashed(Profile p, String path) async {
      final n = p.stat(path, includeTrashed: true)!;
      expect(n.trashed, isTrue);
      await queueOps(p, [
        KnownOp('node.untrash', {'node_id': n.nodeId}),
      ]);
      return fetch(p, path);
    }

    test(
      'a new file renamed, moved and trashed after the mirror arrives once, '
      'under its final name and folder, still in the trash (SYNC-12.6-g)',
      () async {
        final (_, fs) = await before();
        final data = patternBytes(5100, 6);
        await upload(a, 'late', 'Фото/поздний.jpg', data);
        a.mkdirs('Архив');
        a.rename('Фото/поздний.jpg', 'итоговый.jpg');
        a.move('Фото/итоговый.jpg', 'Архив');
        a.trash('Архив/итоговый.jpg');
        await a.flush();
        final (fresh, rp) = await switchTo(fs);

        final report = await previewRelocation(
          engine: a.engine,
          channel: fresh,
          sqlite: sqlite3,
        );
        final f = report.files.single;
        expect(f.name, 'итоговый.jpg');
        expect(f.assetKey, 'late');
        expect(f.after.map((o) => o.type), ['node.trash']);
        // Only the folders «Фото» and «Архив» are re-sent; rename, move and
        // trash are folded into the re-upload.
        expect(report.resentOps, 2);

        final a2 = await moveA(fresh);
        expect(events.whereType<ChannelMoved>().single.notMoved, isEmpty);
        expect(await a2.runTransfers(), 1);
        await rp.sync();
        expect(rp.stat('Фото/поздний.jpg', includeTrashed: true), isNull);
        expect(rp.stat('Фото/итоговый.jpg', includeTrashed: true), isNull);
        expect(rp.stat('Архив/итоговый.jpg'), isNull, reason: 'in the trash');
        expect(await fetchTrashed(rp, 'Архив/итоговый.jpg'), data);
        await a2.sync();
        expect(a2.engine.stateHash(), rp.engine.stateHash());
      },
    );

    test('a new file and its new version after the mirror: one upload of the '
        'current content, no conflict (SYNC-12.6-g)', () async {
      final (_, fs) = await before();
      await upload(a, 'late', 'Фото/версии.jpg', patternBytes(5200, 7));
      // The version comes from another local file: the source of the
      // final object is uploaded, not the first one.
      final v2 = patternBytes(5300, 8);
      await upload(a, 'late2', 'Фото/версии.jpg', v2);
      final (fresh, rp) = await switchTo(fs);
      final report = await previewRelocation(
        engine: a.engine,
        channel: fresh,
        sqlite: sqlite3,
      );
      expect(report.files, hasLength(1));
      expect(report.files.single.isVersion, isFalse);
      expect(report.files.single.assetKey, 'late2');
      final a2 = await moveA(fresh);
      expect(await a2.runTransfers(), 1);
      await rp.sync();
      expect(await fetch(rp, 'Фото/версии.jpg'), v2);
      expect(rp.engine.sql.select('SELECT 1 FROM conflicts'), isEmpty);
      expect(
        rp.engine.sql.select(
          'SELECT 1 FROM nodes WHERE conflict_of IS NOT NULL',
        ),
        isEmpty,
      );
    });

    test('a new file starred and added to an album keeps both; an album '
        'operation on several nodes keeps the others (SYNC-12.6-g)', () async {
      final (_, fs) = await before();
      await upload(a, 'late', 'Фото/в альбоме.jpg', patternBytes(5400, 9));
      final node = a.stat('Фото/в альбоме.jpg')!.nodeId;
      final old = a.stat('Документы/отчёт.txt')!.nodeId;
      final album = crypto.randomBytes(16);
      await queueOps(a, [
        KnownOp('album.create', {'album_id': album, 'name': 'Лето'}),
        KnownOp('album.add', {
          'album_id': album,
          'node_ids': [node, old],
        }),
        KnownOp('node.set', {
          'node_id': node,
          'starred': true,
          'color': 0xff2196f3,
          'description': 'море',
          'hidden': true,
          'archived': true,
        }),
      ]);
      final (fresh, rp) = await switchTo(fs);
      final a2 = await moveA(fresh);
      expect(await a2.runTransfers(), 1);
      await rp.sync();
      final members = {
        for (final r in rp.engine.sql.select(
          'SELECT node_id FROM album_items WHERE album_id = ?',
          [album],
        ))
          hexOf(r['node_id']! as Uint8List),
      };
      expect(members, {hexOf(node), hexOf(old)});
      expect(
        rp.engine.sql
            .one(
              'SELECT starred, color, description, hidden, archived '
              'FROM nodes WHERE node_id = ?',
              [node],
            )!
            .values
            .toList(),
        [1, 0xff2196f3, 'море', 1, 1],
      );
      expect(a2.engine.stateHash(), rp.engine.stateHash());
    });

    test('share operations after the mirror are re-sent in order: node_ids '
        'naming a moved file stay valid, the revision chain applies '
        '(SYNC-12.6-g, SYNC-5.3-s)', () async {
      final (_, fs) = await before();
      await upload(a, 'late', 'Фото/по ссылке.jpg', patternBytes(4100, 7));
      final node = a.stat('Фото/по ссылке.jpg')!.nodeId;
      final old = a.stat('Документы/отчёт.txt')!.nodeId;
      final share = crypto.randomBytes(16);
      final m1 = crypto.randomBytes(16), m2 = crypto.randomBytes(16);
      final k2 = crypto.randomBytes(32);
      await queueOps(a, [
        KnownOp('share.create', {
          'share_id': share,
          'kind': 'files',
          'live': false,
          'mfk': crypto.randomBytes(32),
          'password': false,
          'share_msg_ids': [5, 6],
          'node_ids': [node, old],
          'expires_at': 1900000000,
          'title': 'Ссылка',
          'allow_save': false,
        }),
        KnownOp('share.update', {'share_id': share, 'revision': 1}),
        KnownOp('share.set', {
          'share_id': share,
          'revision': 1,
          'manifest_object': m1,
          'note': 'Смотрите',
          'expires_at': null,
        }),
        KnownOp('share.update', {'share_id': share, 'revision': 2}),
        KnownOp('share.rekey', {
          'share_id': share,
          'revision': 2,
          'mfk': k2,
          'password': true,
          'link_key': 'p.new',
          'manifest_object': m2,
          'manifest_msg_id': 9,
          'share_msg_ids': [5, 6, 9],
        }),
      ]);
      final local = a.engine.sql.one(
        'SELECT * FROM shares WHERE share_id = ?',
        [share],
      )!;
      final (fresh, rp) = await switchTo(fs);
      expect(
        rp.engine.sql.select('SELECT 1 FROM shares WHERE share_id = ?', [
          share,
        ]),
        isEmpty,
        reason: 'the share came after the mirror',
      );
      final a2 = await moveA(fresh);
      expect(await a2.runTransfers(), 1);
      await rp.sync();
      final r = rp.engine.sql.one('SELECT * FROM shares WHERE share_id = ?', [
        share,
      ])!;
      for (final col in local.keys) {
        if (col == 'created_at' || col == 'revision_at') continue; // 5.7
        expect(r[col], local[col], reason: col);
      }
      expect(r['mfk'], k2);
      expect(r['note'], 'Смотрите');
      expect(r['revision'], 2);
      expect(r['published_revision'], 2);
      expect(
        (cborDecode(r['node_ids']! as Uint8List)! as List)
            .map((x) => hexOf(x as Uint8List))
            .toList(),
        [hexOf(node), hexOf(old)],
      );
      expect(
        rp.engine.sql.one('SELECT 1 FROM nodes WHERE node_id = ?', [node]),
        isNotNull,
        reason: 'the moved file came back under the same node_id',
      );
      expect(a2.engine.stateHash(), rp.engine.stateHash());
    });

    test('a new file purged after the mirror is not uploaded and not listed '
        '(SYNC-12.6-g)', () async {
      final (_, fs) = await before();
      await upload(a, 'late', 'Фото/стёрт.jpg', patternBytes(5500, 10));
      final purged = hexOf(a.stat('Фото/стёрт.jpg')!.objectId!);
      a.trash('Фото/стёрт.jpg');
      await a.flush();
      a.purge('Фото/стёрт.jpg');
      await a.flush();
      final (fresh, rp) = await switchTo(fs);
      expect(await a.previewChannelMove(fresh), isEmpty);
      final a2 = await moveA(fresh);
      expect(events.whereType<ChannelMoved>().single.notMoved, isEmpty);
      expect(await a2.runTransfers(), 0);
      await rp.sync();
      expect(rp.stat('Фото/стёрт.jpg', includeTrashed: true), isNull);
      expect(
        fresh.messages.where(
          (m) => parsePartFileName(m.fileName)?.$1 == purged,
        ),
        isEmpty,
      );
    });

    test('a purge and a revocation by the term are not sent again, those of '
        'the user are (SYNC-12.6-e, SYNC-7.1-p, SYNC-5.3-e)', () async {
      final (mid, fs) = await before();
      await upload(a, 'two', 'Документы/второй.txt', patternBytes(3100, 2));
      final ids = [
        for (final p in ['Документы/отчёт.txt', 'Документы/второй.txt'])
          a.stat(p)!.nodeId,
      ];
      a
        ..trash('Документы/отчёт.txt')
        ..trash('Документы/второй.txt');
      final shares = [crypto.randomBytes(16), crypto.randomBytes(16)];
      await queueOps(a, [
        for (final s in shares)
          KnownOp('share.create', {
            'share_id': s,
            'kind': 'file',
            'live': false,
            'mfk': crypto.randomBytes(32),
            'password': false,
            'share_msg_ids': <int>[],
            'node_ids': <Uint8List>[],
            'expires_at': channel.clock + 10,
            'title': 'a.txt',
            'allow_save': false,
          }),
      ]);
      await a.snapshotNow();
      await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      channel.clock += 31 * 24 * 3600;
      nowMs = channel.clock * 1000;
      a.engine.enqueue([
        KnownOp('node.purge', {'node_id': ids[0], 'expired': true}),
        KnownOp('node.purge', {'node_id': ids[1]}),
        KnownOp('share.revoke', {'share_id': shares[0], 'expired': true}),
        KnownOp('share.revoke', {'share_id': shares[1]}),
      ], nowMs: nowMs);
      final (fresh, rp) = await switchTo(fs);
      fresh.clock = channel.clock;
      await moveA(fresh);
      await rp.sync();
      expect(
        [
          for (final id in ids)
            rp.engine.sql.one('SELECT purged FROM nodes WHERE node_id = ?', [
              id,
            ])!['purged'],
        ],
        [0, 1],
      );
      expect(
        [
          for (final s in shares)
            rp.engine.sql.one(
              'SELECT revoked_at FROM shares WHERE share_id = ?',
              [s],
            )!['revoked_at'],
        ],
        [isNull, isNotNull],
      );
    });

    test('a move cut off after its transaction resumes on the next start: '
        'the re-upload keeps the final state, the list is shown once '
        '(SYNC-12.6-g, SYNC-12.6-e)', () async {
      final (_, fs) = await before();
      final data = patternBytes(5600, 11);
      await upload(a, 'late', 'Фото/обрыв.jpg', data);
      a.rename('Фото/обрыв.jpg', 'после обрыва.jpg');
      a.trash('Фото/после обрыва.jpg');
      await a.flush();
      final (fresh, rp) = await switchTo(fs);
      // A crash inside the transaction: nothing changes.
      await expectLater(
        relocate(
          engine: a.engine,
          channel: fresh,
          sqlite: sqlite3,
          channelRef: 2,
          inTransaction: (_) => throw StateError('crash'),
        ),
        throwsStateError,
      );
      expect(a.engine.channelEpoch, 0);
      // Moved, then killed before any upload ran (closing the profiles
      // closes the client: the channel is opened again, as after a restart).
      await moveA(fresh);
      expect(events.whereType<ChannelMoved>(), hasLength(1));
      expect(count(dbA, 'SELECT 1 FROM upload_queue'), 1);
      final keys = await join(fresh);
      await host.closeProfile('R');
      await host.closeProfile('A');
      final again = fresh.reopen();
      events.clear();
      final a3 = await open(
        'A',
        keys,
        on: again,
        db: dbA,
        deviceId: devA,
        channelRef: 2,
      );
      await a3.flush();
      await pumpEventQueue();
      expect(events.whereType<ChannelMoved>(), isEmpty, reason: 'shown once');
      expect(await a3.runTransfers(), 1);
      expect(a3.stat('Фото/обрыв.jpg', includeTrashed: true), isNull);
      expect(await fetchTrashed(a3, 'Фото/после обрыва.jpg'), data);
    });

    test('operations never confirmed by the old channel count too: the final '
        'state is the optimistic view (SYNC-12.6-g)', () async {
      final (_, fs) = await before();
      final data = patternBytes(5700, 12);
      await upload(a, 'late', 'Фото/черновик.jpg', data);
      channel.online = false; // queued, never sent
      a.rename('Фото/черновик.jpg', 'чистовик.jpg');
      a.trash('Фото/чистовик.jpg');
      await pumpEventQueue();
      expect(a.engine.pendingOps(), hasLength(2));
      final (fresh, rp) = await switchTo(fs);
      final report = await previewRelocation(
        engine: a.engine,
        channel: fresh,
        sqlite: sqlite3,
      );
      expect(report.files.single.name, 'чистовик.jpg');
      expect(report.files.single.after.map((o) => o.type), ['node.trash']);
      // Back online only to read keys.bin for the new profile; A itself
      // is closed before it could send anything.
      channel.online = true;
      final a2 = await moveA(fresh);
      expect(await a2.runTransfers(), 1);
      await rp.sync();
      expect(rp.stat('Фото/черновик.jpg', includeTrashed: true), isNull);
      expect(await fetchTrashed(rp, 'Фото/чистовик.jpg'), data);
    });

    test('a moved file without its local source is listed under its final '
        'name and folder (SYNC-12.6-g)', () async {
      final (_, fs) = await before();
      await upload(a, 'gone', 'Фото/исходник.jpg', patternBytes(5800, 13));
      a.mkdirs('Отобрано');
      a.rename('Фото/исходник.jpg', 'лучший.jpg');
      a.move('Фото/лучший.jpg', 'Отобрано');
      await a.flush();
      files.remove('gone');
      final folder = a.stat('Отобрано')!.nodeId;
      final (fresh, rp) = await switchTo(fs);
      final listed = await a.previewChannelMove(fresh);
      expect(listed.single.name, 'лучший.jpg');
      expect(hexOf(listed.single.parentId!), hexOf(folder));
      final a2 = await moveA(fresh);
      final lost = events.whereType<ChannelMoved>().single.notMoved;
      expect(lost.single.name, 'лучший.jpg');
      expect(await a2.runTransfers(), 0);
      await rp.sync();
      expect(rp.stat('Отобрано'), isNotNull, reason: 'the folder is re-sent');
      expect(rp.list('Отобрано'), isEmpty);
    });

    test('a node of S\': a new version then the trash ends in the trash with '
        'the new content; a new version then purge uploads nothing '
        '(SYNC-12.6-g)', () async {
      final (_, fs) = await before();
      final v2 = patternBytes(5900, 14);
      await upload(a, 'doc2', 'Документы/отчёт.txt', v2);
      a.trash('Документы/отчёт.txt');
      await a.flush();
      final (fresh, rp) = await switchTo(fs);
      final report = await previewRelocation(
        engine: a.engine,
        channel: fresh,
        sqlite: sqlite3,
      );
      expect(report.files.single.isVersion, isTrue);
      expect(report.files.single.after.map((o) => o.type), ['node.trash']);
      final a2 = await moveA(fresh);
      expect(await a2.runTransfers(), 1);
      await rp.sync();
      expect(await fetchTrashed(rp, 'Документы/отчёт.txt'), v2);
      expect(rp.engine.sql.select('SELECT 1 FROM conflicts'), isEmpty);
    });

    test('a node of S\' with a new version, then purged: nothing is uploaded '
        'and the purge reaches the new channel (SYNC-12.6-g)', () async {
      final (_, fs) = await before();
      await upload(a, 'doc2', 'Документы/отчёт.txt', patternBytes(6000, 15));
      a.trash('Документы/отчёт.txt');
      await a.flush();
      a.purge('Документы/отчёт.txt');
      await a.flush();
      final (fresh, rp) = await switchTo(fs);
      expect(rp.stat('Документы/отчёт.txt'), isNotNull);
      final a2 = await moveA(fresh);
      expect(events.whereType<ChannelMoved>().single.notMoved, isEmpty);
      expect(await a2.runTransfers(), 0);
      await rp.sync();
      expect(rp.stat('Документы/отчёт.txt', includeTrashed: true), isNull);
    });

    // ---- SYNC-12.6-h: another device's version of a moved node -------

    /// B on the old channel makes a new version of A's file created after
    /// the mirror, from its own local file. The folder is one S' holds.
    Future<(Database, Uint8List, Profile, Uint8List, String)>
    versionByB() async {
      await upload(a, 'late', 'Документы/поздний.jpg', patternBytes(6100, 16));
      final dbB = newDb();
      final devB = crypto.randomBytes(16);
      final b = await open(
        'B',
        await join(),
        db: dbB,
        deviceId: devB,
        channelRef: 1,
      );
      await b.flush();
      final v = patternBytes(6200, 17);
      await upload(b, 'bver', 'Документы/поздний.jpg', v);
      await a.sync();
      final msg =
          b.engine.sql.one(
                'SELECT msg_id FROM own_records ORDER BY seq DESC',
              )!['msg_id']!
              as int;
      final name = conflictCopyName(
        'поздний.jpg',
        'B',
        b.engine.messageDate(msg)!,
      );
      return (dbB, devB, b, v, name);
    }

    Future<Profile> moveB(
      InMemoryChannelBackend fresh,
      Database dbB,
      Uint8List devB,
    ) async {
      // Closing a profile closes the client it shares with the others.
      final keys = await join(channel.reopen());
      await host.closeProfile('B');
      events.clear();
      final b2 = await open(
        'B',
        keys,
        on: fresh,
        db: dbB,
        deviceId: devB,
        channelRef: 2,
      );
      await b2.flush();
      await pumpEventQueue();
      return b2;
    }

    test('a new version of a file another device created after the mirror '
        'arrives as a copy next to it under the conflict copy name; the '
        'original moves with its creator (SYNC-12.6-h)', () async {
      final (_, fs) = await before();
      final (dbB, devB, b, v, copyName) = await versionByB();
      final folder = b.stat('Документы')!.nodeId;
      final (fresh, rp) = await switchTo(fs);

      final report = await previewRelocation(
        engine: b.engine,
        channel: fresh,
        sqlite: sqlite3,
        nowSeconds: channel.clock,
      );
      final f = report.files.single;
      expect(f.isVersion, isFalse, reason: 'a new file, not a version');
      expect(f.name, copyName);
      expect(hexOf(f.parentId!), hexOf(folder));
      expect(f.assetKey, 'bver');
      expect(f.after, isEmpty);
      expect(
        hexOf(f.nodeId),
        isNot(hexOf(b.stat('Документы/поздний.jpg')!.nodeId)),
      );

      final a2 = await moveA(fresh);
      expect(await a2.runTransfers(), 1);
      final b2 = await moveB(fresh, dbB, devB);
      expect(events.whereType<ChannelMoved>().single.notMoved, isEmpty);
      expect(await b2.runTransfers(), 1);
      await rp.sync();
      expect(
        await fetch(rp, 'Документы/поздний.jpg'),
        patternBytes(6100, 16),
        reason: 'A has only the first content',
      );
      expect(await fetch(rp, 'Документы/$copyName'), v);
      expect(
        rp.engine.sql.select(
          'SELECT 1 FROM nodes WHERE conflict_of IS NOT NULL',
        ),
        isEmpty,
        reason: 'only the apply marks conflict copies (SYNC-5.4-c)',
      );
      await a2.sync();
      await b2.sync();
      expect(a2.engine.stateHash(), rp.engine.stateHash());
      expect(b2.engine.stateHash(), rp.engine.stateHash());
    });

    test(
      'the copy moves even when its device moves first and the creator '
      'has no source: the copy is the only content left (SYNC-12.6-h)',
      () async {
        final (_, fs) = await before();
        final (dbB, devB, b, v, copyName) = await versionByB();
        files.remove('late');
        final (fresh, rp) = await switchTo(fs);

        final b2 = await moveB(fresh, dbB, devB);
        expect(events.whereType<ChannelMoved>().single.notMoved, isEmpty);
        expect(await b2.runTransfers(), 1);
        channel = channel.reopen(); // B's close closed the shared client
        final a2 = await moveA(fresh);
        expect(
          events.whereType<ChannelMoved>().single.notMoved.single.name,
          'поздний.jpg',
        );
        expect(await a2.runTransfers(), 0);
        await rp.sync();
        expect(rp.stat('Документы/поздний.jpg'), isNull);
        expect(await fetch(rp, 'Документы/$copyName'), v);
        await a2.sync();
        await b2.sync();
        expect(b2.engine.stateHash(), rp.engine.stateHash());
      },
    );

    test('a version of a file its creator purged later uploads nothing and '
        'lists nothing (SYNC-12.6-h)', () async {
      final (_, fs) = await before();
      final (_, _, b, _, _) = await versionByB();
      a.trash('Документы/поздний.jpg');
      await a.flush();
      a.purge('Документы/поздний.jpg');
      await a.flush();
      await b.sync();
      final (fresh, _) = await switchTo(fs);
      final report = await previewRelocation(
        engine: b.engine,
        channel: fresh,
        sqlite: sqlite3,
      );
      expect(report.files, isEmpty);
    });

    /// Whether the node or a folder above it is hidden on [p].
    bool hiddenOn(Profile p, Uint8List node) {
      for (Uint8List? id = node; id != null;) {
        final n = p.engine.sql.one(
          'SELECT parent_id, hidden FROM nodes WHERE node_id = ?',
          [id],
        )!;
        if (n['hidden'] == 1) return true;
        id = n['parent_id'] as Uint8List?;
      }
      return false;
    }

    test('what goes into a folder another device hid after the mirror stays '
        'hidden though that device never moves (SYNC-12.6-j)', () async {
      final (_, fs) = await before();
      final docs = a.stat('Документы')!.nodeId;
      await queueOps(a, [
        KnownOp('node.set', {'node_id': docs, 'hidden': true}),
      ]);
      final dbB = newDb();
      final devB = crypto.randomBytes(16);
      final b = await open(
        'B',
        await join(),
        db: dbB,
        deviceId: devB,
        channelRef: 1,
      );
      await b.flush();
      await upload(b, 'own', 'Документы/свой.jpg', patternBytes(6300, 18));
      await upload(b, 'deep', 'Документы/Папка/г.jpg', patternBytes(64, 19));
      await upload(b, 'open', 'Открытая/о.jpg', patternBytes(65, 20));
      await b.flush();
      Uint8List id(String p) => b.stat(p)!.nodeId;
      final own = id('Документы/свой.jpg'), dir = id('Документы/Папка');
      final deep = id('Документы/Папка/г.jpg'), shown = id('Открытая/о.jpg');
      final (fresh, rp) = await switchTo(fs);
      final b2 = await moveB(fresh, dbB, devB);
      while (await b2.runTransfers() > 0) {}
      await rp.sync();
      Object? flag(Uint8List n) => rp.engine.sql.one(
        'SELECT hidden FROM nodes WHERE node_id = ?',
        [n],
      )!['hidden'];
      // The file in the own folder is hidden by the folder.
      expect([own, dir, deep, shown, docs].map(flag), [1, 1, 0, 0, 0]);
      expect(hiddenOn(rp, deep), isTrue);
    });

    // A hides «Документы» after the mirror; B puts the folder in the bin and
    // then does [how] to its file, which goes to the hidden folder of
    // SYNC-5.2-h. The new channel gets the operations of B first.
    for (final how in ['untrash', 'revert', 'version', 'upload', 'resolve']) {
      test('a file taken out of a hidden folder in the bin stays hidden '
          '($how; SYNC-12.6-j)', () async {
        final (_, fs) = await before();
        final docs = a.stat('Документы')!.nodeId;
        final f = a.stat('Документы/отчёт.txt')!;
        await queueOps(a, [
          KnownOp('node.set', {'node_id': docs, 'hidden': true}),
        ]);
        final dbB = newDb();
        final devB = crypto.randomBytes(16);
        final b = await open(
          'B',
          await join(),
          db: dbB,
          deviceId: devB,
          channelRef: 1,
        );
        await b.flush();
        if (how == 'upload') {
          await upload(b, 'v', 'Документы/отчёт.txt', patternBytes(3100, 5));
          await b.flush();
        }
        final trash = KnownOp('node.trash', {'node_id': docs});
        final same = {'node_id': f.nodeId, 'object_id': f.objectId};
        await queueOps(b, switch (how) {
          'untrash' => [
            trash,
            KnownOp('node.untrash', {'node_id': f.nodeId}),
          ],
          'revert' => [trash, KnownOp('node.revert', same)],
          'version' => [
            trash,
            KnownOp('node.version', {
              ...same,
              'base_object_id': f.objectId,
              'modified_at': 5,
            }),
          ],
          'upload' => [trash],
          // An edit of a file deleted for good: apply makes a copy.
          _ => [
            KnownOp('node.purge', {'node_id': f.nodeId}),
            KnownOp('conflict.resolve', {
              'node_id': f.nodeId,
              'keep': f.objectId,
            }),
          ],
        });
        await a.sync();
        final (fresh, rp) = await switchTo(fs);
        final b2 = await moveB(fresh, dbB, devB);
        while (await b2.runTransfers() > 0) {}
        await rp.sync();
        final node = how == 'resolve'
            ? derivedNodeId(crypto, 'lost', f.nodeId, f.objectId!)
            : f.nodeId;
        expect(hiddenOn(rp, node), isTrue);
        await moveA(fresh);
        await rp.sync();
        expect(hiddenOn(rp, node), isTrue);
      });
    }

    test('the own flag goes before what takes a file out of its place, and '
        'after what makes a node (SYNC-12.6-j)', () async {
      final (_, fs) = await before();
      final docs = a.stat('Документы')!.nodeId;
      final f = a.stat('Документы/отчёт.txt')!.nodeId;
      final open1 = a.mkdirs('Открытая')!, sub = crypto.randomBytes(16);
      await queueOps(a, [
        KnownOp('node.set', {'node_id': docs, 'hidden': true}),
      ]);
      final b = await open(
        'B',
        await join(),
        db: newDb(),
        deviceId: crypto.randomBytes(16),
        channelRef: 1,
      );
      await b.flush();
      await queueOps(b, [
        KnownOp('node.rename', {'node_id': open1, 'name': 'Другая'}),
        KnownOp('node.set', {'node_id': f, 'hidden': false, 'starred': true}),
        KnownOp('node.move', {'node_id': f, 'parent_id': docs}),
        KnownOp('node.create', {
          'node_id': sub,
          'parent_id': docs,
          'kind': 1,
          'name': 'Папка',
          'modified_at': 0,
        }),
        KnownOp('node.set', {'node_id': sub, 'starred': true}),
      ]);
      final (fresh, _) = await switchTo(fs);
      await relocate(
        engine: b.engine,
        channel: fresh,
        sqlite: sqlite3,
        channelRef: 2,
      );
      final sent = [
        for (final r in b.engine.sql.select(
          'SELECT op FROM pending_ops ORDER BY local_id',
        ))
          if (Op.fromCbor(cborDecode(r['op']! as Uint8List))
              case KnownOp(:final type, :final fields)
              when type.startsWith('node.'))
            (type, hexOf(fields['node_id']! as Uint8List), fields['hidden']),
      ];
      expect(sent, [
        ('node.set', hexOf(f), true),
        ('node.rename', hexOf(open1), null),
        ('node.set', hexOf(f), true),
        ('node.move', hexOf(f), null),
        ('node.create', hexOf(sub), null),
        ('node.set', hexOf(sub), true),
        ('node.set', hexOf(sub), null),
      ]);
    });

    /// A mirror where the folder «Работа/Проект» with a file is purged by the
    /// term.
    Future<(MemoryMirrorFileSystem, Uint8List, Uint8List, Uint8List)>
    purgedInMirror() async {
      s = await createStorage(
        crypto: crypto,
        channel: channel,
        password: password,
        keysService: fastKeys(),
      );
      dbA = newDb();
      devA = crypto.randomBytes(16);
      a = await open('A', await join(), db: dbA, deviceId: devA, channelRef: 1);
      await upload(a, 'doc', 'Работа/Проект/отчёт.txt', patternBytes(3000, 1));
      final work = a.stat('Работа')!.nodeId;
      final dir = a.stat('Работа/Проект')!.nodeId;
      final f = a.stat('Работа/Проект/отчёт.txt')!.nodeId;
      a.trash('Работа/Проект');
      await a.flush();
      channel.clock += 31 * 24 * 3600;
      nowMs = channel.clock * 1000;
      await queueOps(a, [
        KnownOp('node.purge', {'node_id': dir, 'expired': true}),
      ]);
      await a.snapshotNow();
      final mid = await a.setMirror(kind: MirrorKinds.disk, enabled: true);
      final fs = MemoryMirrorFileSystem();
      await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      return (fs, work, dir, f);
    }

    // The adversary of PR #158, B2, and its model (seeds 697, 700).
    for (final how in [
      'restored',
      'moved into a purged folder',
      'reverted',
      'moved again',
      'purged before the mirror',
      'only moved into a purged folder',
    ]) {
      test('a file taken out of a folder in the old channel is not deleted '
          'with it by the move: $how (SYNC-12.6-k, SYNC-5.3-r)', () async {
        final (mid, fs) = await before();
        final f = a.stat('Документы/отчёт.txt')!.nodeId;
        final d = a.stat('Документы')!.nodeId;
        final object = a.stat('Документы/отчёт.txt')!.objectId!;
        final other = crypto.randomBytes(16);
        KnownOp one(String type, Uint8List node, [Uint8List? to]) => KnownOp(
          type,
          {'node_id': node, if (type == 'node.move') 'parent_id': to},
        );
        KnownOp expire(Uint8List node) =>
            KnownOp('node.purge', {'node_id': node, 'expired': true});
        Future<void> later(List<KnownOp> ops) async {
          channel.clock += 31 * 24 * 3600;
          nowMs = channel.clock * 1000;
          await queueOps(a, ops);
        }

        await queueOps(a, [
          KnownOp('node.create', {
            'node_id': other,
            'parent_id': null,
            'kind': 1,
            'name': 'Старая',
            'modified_at': 0,
          }),
        ]);
        final intoPurged = how.contains('into a purged');
        final early = how == 'purged before the mirror';
        await queueOps(a, [one('node.trash', intoPurged ? other : f)]);
        if (early) {
          await later([expire(f)]);
          await queueOps(a, [one('node.trash', d)]);
        }
        await a.snapshotNow();
        for (var i = 0; i < 2; i++) {
          await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
        }
        final dbB = newDb(), devB = crypto.randomBytes(16);
        final b = await open(
          'B',
          await join(),
          db: dbB,
          deviceId: devB,
          channelRef: 1,
        );
        await b.flush();
        await later([
          expire(
            early
                ? d
                : intoPurged
                ? other
                : f,
          ),
        ]);
        for (final o in switch (how) {
          'restored' => [one('node.untrash', f), one('node.purge', d)],
          'moved again' => [
            one('node.untrash', f),
            one('node.purge', d),
            one('node.move', f, other),
          ],
          'reverted' => [
            KnownOp('node.revert', {'node_id': f, 'object_id': object}),
            one('node.purge', d),
          ],
          'purged before the mirror' => [one('node.untrash', d)],
          'only moved into a purged folder' => [one('node.move', f, other)],
          _ => [one('node.move', f, other), one('node.purge', other)],
        }) {
          await queueOps(b, [o]);
          await b.sync();
        }
        List<Object?> live(Profile p) => [
          for (final r in p.engine.sql.select(
            'SELECT n.parent_id, n.trashed_at, p.trashed_at AS above '
            'FROM nodes n JOIN nodes p ON p.node_id = n.parent_id '
            'WHERE n.object_id = ? AND n.purged = 0 AND p.purged = 0',
            [object],
          ))
            [
              hexOf(r['parent_id']! as Uint8List),
              r['trashed_at'] != null,
              r['above'] != null,
            ],
        ];
        final place = switch (how) {
          'moved again' => other,
          'purged before the mirror' => d,
          _ => lostFolderId,
        };
        final expected = [
          // SYNC-5.3-r: what was trashed on its own goes back to the bin.
          [hexOf(place), early, false],
        ];
        expect(live(b), expected, reason: 'the old channel');
        final (fresh, rp) = await switchTo(fs);
        fresh.clock = channel.clock;
        await moveB(fresh, dbB, devB);
        await rp.sync();
        expect(live(rp), expected);
      });
    }

    // plan-review of PR #158.
    for (final how in ['revert', 'version', 'keep', 'split']) {
      for (final byTerm in [false, true]) {
        test('the copy a late $how made of a file another device deleted '
            '${byTerm ? 'by the term' : 'for good'} outlives the move '
            '(SYNC-12.6-l, SYNC-5.2-t)', () async {
          final (mid, fs) = await before();
          final f = a.stat('Документы/отчёт.txt')!;
          await upload(a, 'other', 'другой.txt', patternBytes(3100, 7));
          final object = how == 'revert'
              ? f.objectId!
              : a.stat('другой.txt')!.objectId!;
          if (byTerm) {
            await queueOps(a, [
              KnownOp('node.trash', {'node_id': f.nodeId}),
            ]);
          }
          await a.snapshotNow();
          for (var i = 0; i < 2; i++) {
            await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
          }
          final dbB = newDb(), devB = crypto.randomBytes(16);
          final b = await open(
            'B',
            await join(),
            db: dbB,
            deviceId: devB,
            channelRef: 1,
          );
          await b.flush();
          if (byTerm) {
            channel.clock += 31 * 24 * 3600;
            nowMs = channel.clock * 1000;
          }
          await queueOps(a, [
            KnownOp('node.purge', {
              'node_id': f.nodeId,
              if (byTerm) 'expired': true,
            }),
          ]);
          await queueOps(b, [
            switch (how) {
              'revert' => KnownOp('node.revert', {
                'node_id': f.nodeId,
                'object_id': object,
              }),
              'version' => KnownOp('node.version', {
                'node_id': f.nodeId,
                'object_id': object,
                'base_object_id': f.objectId,
                'modified_at': 5,
              }),
              _ => KnownOp('conflict.resolve', {
                'node_id': f.nodeId,
                if (how == 'keep')
                  'keep': object
                else
                  'split': [
                    {
                      'object_id': object,
                      'new_node_id': crypto.randomBytes(16),
                    },
                  ],
              }),
            },
          ]);
          await b.sync();
          final copy = derivedNodeId(crypto, 'lost', f.nodeId, object);
          List<Object?>? state(Profile p) => p.engine.sql
              .one(
                'SELECT hex(parent_id) AS p, name, hex(object_id) AS o, '
                'modified_at, purged, trashed_at FROM nodes WHERE node_id = ?',
                [copy],
              )
              ?.values
              .toList();
          final old = state(b)!;
          expect(old[0], hexOf(lostFolderId).toUpperCase());
          expect(old.sublist(4), [0, null]);
          final (fresh, rp) = await switchTo(fs);
          fresh.clock = channel.clock;
          await moveB(fresh, dbB, devB);
          await moveA(fresh);
          await rp.sync();
          expect(state(rp), old);
          if (!byTerm) {
            expect(
              rp.engine.sql.one('SELECT purged FROM nodes WHERE node_id = ?', [
                f.nodeId,
              ])!['purged'],
              1,
            );
          }
        });
      }
    }

    for (final how in ['edited', 'split with an own upload']) {
      test('the copy of a late decision, $how: one file in the new channel '
          '(SYNC-12.6-l, SYNC-12.6-h)', () async {
        final (_, fs) = await before();
        final f = a.stat('Документы/отчёт.txt')!;
        final dbB = newDb(), devB = crypto.randomBytes(16);
        final b = await open(
          'B',
          await join(),
          db: dbB,
          deviceId: devB,
          channelRef: 1,
        );
        await b.flush();
        await queueOps(a, [
          KnownOp('node.purge', {'node_id': f.nodeId}),
        ]);
        await b.sync();
        final copy = derivedNodeId(crypto, 'lost', f.nodeId, f.objectId!);
        if (how == 'edited') {
          await queueOps(b, [
            KnownOp('node.revert', {
              'node_id': f.nodeId,
              'object_id': f.objectId,
            }),
          ]);
          await upload(
            b,
            'v2',
            '$lostFolderName/отчёт.txt',
            patternBytes(4100, 9),
          );
          await queueOps(b, [
            KnownOp('node.rename', {'node_id': copy, 'name': 'итог.txt'}),
          ]);
        } else {
          await upload(b, 'own', 'свой.txt', patternBytes(4100, 9));
          await queueOps(b, [
            KnownOp('conflict.resolve', {
              'node_id': f.nodeId,
              'split': [
                for (final o in [f.objectId, b.stat('свой.txt')!.objectId])
                  {'object_id': o, 'new_node_id': crypto.randomBytes(16)},
              ],
            }),
          ]);
        }
        final cid = b.engine.sql.one(
          'SELECT o.cid FROM nodes n JOIN objects o USING (object_id) '
          'WHERE n.node_id = ?',
          [copy],
        )!['cid'];
        final (fresh, rp) = await switchTo(fs);
        final b2 = await moveB(fresh, dbB, devB);
        while (await b2.runTransfers() > 0) {}
        await moveA(fresh);
        await rp.sync();
        final live = [
          for (final r in rp.engine.sql.select(
            'SELECT n.node_id, n.name, o.cid FROM nodes n JOIN objects o '
            'USING (object_id) WHERE n.purged = 0 AND n.parent_id = ?',
            [lostFolderId],
          ))
            (
              hexOf(r['node_id']! as Uint8List),
              r['name'],
              hexOf(r['cid']! as Uint8List),
            ),
        ];
        expect(live, [
          (
            hexOf(copy),
            how == 'edited' ? 'итог.txt' : 'отчёт.txt',
            hexOf(cid! as Uint8List),
          ),
        ]);
      });
    }

    // The adversary of PR #158, B1.
    for (final how in ['untrash', 'move']) {
      for (final what in ['file', 'folder', 'folder, its file later']) {
        for (final ownTrash in [false, true]) {
          test('a $what brought back by a late $how is not in the bin of the '
              'new channel${ownTrash ? ', trashed after the mirror' : ''} '
              '(SYNC-12.6-k, SYNC-5.3-r)', () async {
            final (mid, fs) = await before();
            final f = a.stat('Документы/отчёт.txt')!.nodeId;
            final d = a.stat('Документы')!.nodeId;
            final n = what == 'file' ? f : d;
            final trash = [
              KnownOp('node.trash', {'node_id': n}),
              // It counts as trashed with the folder and returns with it.
              if (what.contains('later')) KnownOp('node.trash', {'node_id': f}),
            ];
            if (!ownTrash) await queueOps(a, trash);
            await a.flush();
            await a.snapshotNow();
            for (var i = 0; i < 2; i++) {
              await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
            }
            final dbB = newDb(), devB = crypto.randomBytes(16);
            final b = await open(
              'B',
              await join(),
              db: dbB,
              deviceId: devB,
              channelRef: 1,
            );
            await b.flush();
            if (ownTrash) await queueOps(b, trash);
            await a.sync();
            channel.clock += 31 * 24 * 3600;
            nowMs = channel.clock * 1000;
            await queueOps(a, [
              KnownOp('node.purge', {'node_id': n, 'expired': true}),
            ]);
            await queueOps(b, [
              if (how == 'untrash')
                KnownOp('node.untrash', {'node_id': n})
              else
                KnownOp('node.move', {'node_id': n, 'parent_id': null}),
            ]);
            await b.sync();
            List<Object?> state(Profile p, Uint8List id) => p.engine.sql
                .one(
                  'SELECT purged, trashed_at, bin_from FROM nodes '
                  'WHERE node_id = ?',
                  [id],
                )!
                .values
                .toList();
            for (final id in [n, f]) {
              expect(state(b, id), [0, null, null]);
            }
            final (fresh, rp) = await switchTo(fs);
            fresh.clock = channel.clock;
            await moveB(fresh, dbB, devB);
            await rp.sync();
            for (final id in [n, f]) {
              expect(state(rp, id), [0, null, null]);
            }
            fresh.clock += 60;
            nowMs = fresh.clock * 1000;
            await queueOps(rp, [
              for (final id in {n, f})
                KnownOp('node.purge', {'node_id': id, 'expired': true}),
            ]);
            expect(state(rp, f), [0, null, null]);
          });
        }
      }
    }

    test(
      'a file restored after a purge by the term stays hidden, though its '
      'folder was hidden after the mirror (SYNC-12.6-j, SYNC-5.3-r)',
      () async {
        final (fs, work, _, f) = await purgedInMirror();
        await queueOps(a, [
          KnownOp('node.set', {'node_id': work, 'hidden': true}),
        ]);
        final dbB = newDb();
        final devB = crypto.randomBytes(16);
        final b = await open(
          'B',
          await join(),
          db: dbB,
          deviceId: devB,
          channelRef: 1,
        );
        await b.flush();
        await queueOps(b, [
          KnownOp('node.untrash', {'node_id': f}),
        ]);
        expect(hiddenOn(b, f), isTrue);
        final (fresh, rp) = await switchTo(fs);
        await moveB(fresh, dbB, devB);
        await rp.sync();
        final n = rp.engine.sql.one(
          'SELECT purged, hidden FROM nodes WHERE node_id = ?',
          [f],
        )!;
        expect([n['purged'], n['hidden']], [0, 1]);
      },
    );

    for (final how in ['untrash', 'move']) {
      test('$how of a folder purged by the term: the own flag of a file in it '
          'goes right after, though its place is the same (SYNC-12.6-j, '
          'SYNC-5.3-r)', () async {
        final (fs, _, dir, f) = await purgedInMirror();
        final b = await open(
          'B',
          await join(),
          db: newDb(),
          deviceId: crypto.randomBytes(16),
          channelRef: 1,
        );
        await b.flush();
        await queueOps(b, [
          KnownOp('node.$how', {
            'node_id': dir,
            if (how == 'move') 'parent_id': null,
          }),
          KnownOp('node.rename', {'node_id': dir, 'name': 'Другая'}),
        ]);
        // Another device hides the file: only this tells the new channel.
        await a.sync();
        await queueOps(a, [
          KnownOp('node.set', {'node_id': f, 'hidden': true}),
        ]);
        await b.sync();
        expect(hiddenOn(b, f), isTrue);
        final (fresh, _) = await switchTo(fs);
        await relocate(
          engine: b.engine,
          channel: fresh,
          sqlite: sqlite3,
          channelRef: 2,
        );
        final sent = [
          for (final r in b.engine.sql.select(
            'SELECT op FROM pending_ops ORDER BY local_id',
          ))
            if (Op.fromCbor(cborDecode(r['op']! as Uint8List))
                case KnownOp(:final type, :final fields)
                when type.startsWith('node.'))
              (type, hexOf(fields['node_id']! as Uint8List)),
        ];
        expect(sent, [
          ('node.$how', hexOf(dir)),
          ('node.set', hexOf(f)),
          ('node.rename', hexOf(dir)),
        ]);
      });
    }

    /// The operations on nodes [p] sends to the new channel.
    List<(String, String, Object?)> resent(Profile p) => [
      for (final r in p.engine.sql.select(
        'SELECT op FROM pending_ops ORDER BY local_id',
      ))
        if (Op.fromCbor(cborDecode(r['op']! as Uint8List))
            case KnownOp(:final type, :final fields)
            when type.startsWith('node.') || type == 'conflict.resolve')
          (type, hexOf(fields['node_id']! as Uint8List), fields['hidden']),
    ];

    /// B, moved to the new channel right after [own], what A did on top of
    /// it ([byA]) and [last]; its operations wait.
    Future<List<(String, String, Object?)>> movedOps(
      MemoryMirrorFileSystem fs,
      List<KnownOp> own, {
      List<KnownOp> byA = const [],
      List<KnownOp> last = const [],
      Uint8List? hidden,
    }) async {
      final b = await open(
        'B',
        await join(),
        db: newDb(),
        deviceId: crypto.randomBytes(16),
        channelRef: 1,
      );
      await b.flush();
      if (own.isNotEmpty) await queueOps(b, own);
      await a.sync();
      if (byA.isNotEmpty) await queueOps(a, byA);
      await b.sync();
      if (last.isNotEmpty) await queueOps(b, last);
      if (hidden != null) expect(hiddenOn(b, hidden), isTrue);
      final (fresh, _) = await switchTo(fs);
      await relocate(
        engine: b.engine,
        channel: fresh,
        sqlite: sqlite3,
        channelRef: 2,
      );
      return resent(b);
    }

    test('a late revert is sent as its copy once: what follows is about the '
        'file that came back '
        '(SYNC-12.6-l, SYNC-5.3-r)', () async {
      final (fs, _, _, f) = await purgedInMirror();
      final object =
          a.engine.sql.one('SELECT object_id FROM nodes WHERE node_id = ?', [
                f,
              ])!['object_id']!
              as Uint8List;
      final copy = derivedNodeId(crypto, 'lost', f, object);
      final revert = KnownOp('node.revert', {
        'node_id': f,
        'object_id': object,
      });
      KnownOp one(String type, Uint8List node) =>
          KnownOp(type, {'node_id': node});
      expect(await movedOps(fs, [revert, one('node.untrash', f), revert]), [
        ('node.create', hexOf(copy), null),
        ('node.untrash', hexOf(f), null),
        ('node.revert', hexOf(f), null),
      ]);
    });

    test('a copy deleted for good is not made again by the move '
        '(SYNC-12.6-l)', () async {
      final (fs, _, _, f) = await purgedInMirror();
      final object =
          a.engine.sql.one('SELECT object_id FROM nodes WHERE node_id = ?', [
                f,
              ])!['object_id']!
              as Uint8List;
      final copy = derivedNodeId(crypto, 'lost', f, object);
      expect(
        await movedOps(fs, [
          KnownOp('node.revert', {'node_id': f, 'object_id': object}),
          KnownOp('node.purge', {'node_id': copy}),
        ]),
        [('node.purge', hexOf(copy), null)],
      );
    });

    // The adversary of PR #158: the flag of A comes later, or never.
    for (final how in ['A moves it out', 'B moves it out', 'B shows it']) {
      for (final order in ['B', 'BA', 'AB']) {
        test('a file A hid itself stays hidden when its folder leaves a hidden '
            'one: $how, order $order (SYNC-12.6-j)', () async {
          final (mid, fs) = await before();
          final d = a.stat('Документы')!.nodeId;
          final f = a.stat('Документы/отчёт.txt')!.nodeId;
          final x = crypto.randomBytes(16), y = crypto.randomBytes(16);
          KnownOp folder(Uint8List node, Uint8List parent) =>
              KnownOp('node.create', {
                'node_id': node,
                'parent_id': parent,
                'kind': 1,
                'name': 'Папка',
                'modified_at': 0,
              });
          KnownOp move(Uint8List node, Uint8List? to) =>
              KnownOp('node.move', {'node_id': node, 'parent_id': to});
          KnownOp hide(Uint8List node, bool hidden) =>
              KnownOp('node.set', {'node_id': node, 'hidden': hidden});
          await queueOps(a, [
            folder(x, d),
            folder(y, x),
            move(f, y),
            hide(d, true),
            if (how == 'A moves it out') KnownOp('node.trash', {'node_id': d}),
          ]);
          await a.snapshotNow();
          for (var i = 0; i < 2; i++) {
            await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
          }
          final dbB = newDb(), devB = crypto.randomBytes(16);
          final b = await open(
            'B',
            await join(),
            db: dbB,
            deviceId: devB,
            channelRef: 1,
          );
          await b.flush();
          await queueOps(a, [
            hide(f, true),
            if (how == 'A moves it out') move(y, null),
          ]);
          await b.sync();
          await queueOps(b, [
            switch (how) {
              'A moves it out' => move(x, y),
              'B moves it out' => move(y, null),
              _ => hide(d, false),
            },
          ]);
          await a.sync();
          final (fresh, rp) = await switchTo(fs);
          if (order == 'AB') await moveA(fresh);
          await moveB(fresh, dbB, devB);
          if (order == 'BA') await moveA(fresh);
          await rp.sync();
          expect(hiddenOn(rp, y), isFalse);
          expect(hiddenOn(rp, f), isTrue);
        });
      }
    }

    test('what lies in «Потерянные», hidden by the user, gets its own flag '
        '(SYNC-12.6-j)', () async {
      final (fs, _, _, f) = await purgedInMirror();
      final dbB = newDb(), devB = crypto.randomBytes(16);
      final b = await open(
        'B',
        await join(),
        db: dbB,
        deviceId: devB,
        channelRef: 1,
      );
      await b.flush();
      await queueOps(b, [
        KnownOp('node.untrash', {'node_id': f}),
      ]);
      await a.sync();
      await queueOps(a, [
        KnownOp('node.set', {'node_id': lostFolderId, 'hidden': true}),
      ]);
      await b.sync();
      // Its own flag of the folder is empty in the new channel.
      await queueOps(b, [
        KnownOp('node.untrash', {'node_id': lostFolderId}),
      ]);
      expect(hiddenOn(b, f), isTrue);
      final (fresh, rp) = await switchTo(fs);
      await moveB(fresh, dbB, devB);
      await rp.sync();
      expect(
        rp.engine.sql.one('SELECT hidden FROM nodes WHERE node_id = ?', [
          f,
        ])!['hidden'],
        1,
      );
    });

    test('two late reverts make one copy (SYNC-12.6-l)', () async {
      final (fs, _, _, f) = await purgedInMirror();
      final object =
          a.engine.sql.one('SELECT object_id FROM nodes WHERE node_id = ?', [
                f,
              ])!['object_id']!
              as Uint8List;
      final revert = KnownOp('node.revert', {
        'node_id': f,
        'object_id': object,
      });
      expect(await movedOps(fs, [revert, revert]), [
        ('node.create', hexOf(derivedNodeId(crypto, 'lost', f, object)), null),
      ]);
    });

    for (final how in ['in the mirror', 'deleted']) {
      test('a revert of a file that came back is sent as it is, though it has '
          'a copy: $how (SYNC-12.6-l)', () async {
        final (mid, fs) = await before();
        final f = a.stat('Документы/отчёт.txt')!;
        final copy = derivedNodeId(crypto, 'lost', f.nodeId, f.objectId!);
        KnownOp one(String type, Uint8List node) => KnownOp(type, {
          'node_id': node,
          if (type == 'node.revert') 'object_id': f.objectId,
        });
        await queueOps(a, [one('node.trash', f.nodeId)]);
        channel.clock += 31 * 24 * 3600;
        nowMs = channel.clock * 1000;
        await queueOps(a, [
          KnownOp('node.purge', {'node_id': f.nodeId, 'expired': true}),
        ]);
        if (how == 'in the mirror') {
          await queueOps(a, [one('node.revert', f.nodeId)]);
        }
        await a.snapshotNow();
        for (var i = 0; i < 2; i++) {
          await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
        }
        final own = [
          if (how == 'deleted') ...[
            one('node.revert', f.nodeId),
            one('node.purge', copy),
          ],
          one('node.untrash', f.nodeId),
          one('node.revert', f.nodeId),
        ];
        expect(await movedOps(fs, own), [
          for (final o in own) (o.type, hexOf(o.id('node_id')), null),
        ]);
      });
    }

    test('a split of the live file is sent as it is, though a later revert '
        'made a copy (SYNC-12.6-l)', () async {
      final (mid, fs) = await before();
      final f = a.stat('Документы/отчёт.txt')!;
      await upload(a, 'x', 'икс.txt', patternBytes(3100, 7));
      await upload(a, 'y', 'игрек.txt', patternBytes(3200, 8));
      final x = a.stat('икс.txt')!.objectId!,
          y = a.stat('игрек.txt')!.objectId!;
      await queueOps(a, [
        for (final o in [x, y])
          KnownOp('node.version', {
            'node_id': f.nodeId,
            'object_id': o,
            'base_object_id': f.objectId,
            'modified_at': 0,
          }),
      ]);
      await a.snapshotNow();
      for (var i = 0; i < 2; i++) {
        await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      }
      final conflict =
          a.engine.sql.one(
                'SELECT object_id FROM conflicts WHERE node_id = ?',
                [f.nodeId],
              )!['object_id']!
              as Uint8List;
      expect(
        await movedOps(
          fs,
          [
            KnownOp('conflict.resolve', {
              'node_id': f.nodeId,
              'split': [
                {'object_id': conflict, 'new_node_id': crypto.randomBytes(16)},
              ],
            }),
          ],
          byA: [
            KnownOp('node.purge', {'node_id': f.nodeId}),
          ],
          last: [
            KnownOp('node.revert', {
              'node_id': f.nodeId,
              'object_id': conflict,
            }),
          ],
        ),
        [
          ('conflict.resolve', hexOf(f.nodeId), null),
          (
            'node.create',
            hexOf(derivedNodeId(crypto, 'lost', f.nodeId, conflict)),
            null,
          ),
        ],
      );
    });

    test('a copy the term purged goes to the bin of the new channel '
        '(SYNC-12.6-l, SYNC-12.6-g)', () async {
      final (fs, _, _, f) = await purgedInMirror();
      final object =
          a.engine.sql.one('SELECT object_id FROM nodes WHERE node_id = ?', [
                f,
              ])!['object_id']!
              as Uint8List;
      final copy = derivedNodeId(crypto, 'lost', f, object);
      final b = await open(
        'B',
        await join(),
        db: newDb(),
        deviceId: crypto.randomBytes(16),
        channelRef: 1,
      );
      await b.flush();
      await queueOps(b, [
        KnownOp('node.revert', {'node_id': f, 'object_id': object}),
      ]);
      await a.sync();
      await queueOps(a, [
        KnownOp('node.trash', {'node_id': copy}),
      ]);
      channel.clock += 31 * 24 * 3600;
      nowMs = channel.clock * 1000;
      await queueOps(a, [
        KnownOp('node.purge', {'node_id': copy, 'expired': true}),
      ]);
      await b.sync();
      final (fresh, _) = await switchTo(fs);
      await relocate(
        engine: b.engine,
        channel: fresh,
        sqlite: sqlite3,
        channelRef: 2,
      );
      expect(resent(b), [
        ('node.create', hexOf(copy), null),
        ('node.trash', hexOf(copy), null),
      ]);
    });

    test('a new version of a copy the new channel has goes on top of what it '
        'holds there (SYNC-12.6-l)', () async {
      final (mid, fs) = await before();
      final f = a.stat('Документы/отчёт.txt')!;
      final revert = KnownOp('node.revert', {
        'node_id': f.nodeId,
        'object_id': f.objectId,
      });
      await queueOps(a, [
        KnownOp('node.purge', {'node_id': f.nodeId}),
        revert,
      ]);
      const path = '$lostFolderName/отчёт.txt';
      await upload(a, 'z', path, patternBytes(3100, 7));
      await a.snapshotNow();
      for (var i = 0; i < 2; i++) {
        await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      }
      final dbB = newDb(), devB = crypto.randomBytes(16);
      final b = await open(
        'B',
        await join(),
        db: dbB,
        deviceId: devB,
        channelRef: 1,
      );
      await b.flush();
      await queueOps(b, [revert]);
      await upload(b, 'v2', path, patternBytes(4100, 9));
      final (fresh, rp) = await switchTo(fs);
      final b2 = await moveB(fresh, dbB, devB);
      while (await b2.runTransfers() > 0) {}
      await rp.sync();
      expect(rp.engine.sql.select('SELECT 1 FROM conflicts'), isEmpty);
    });

    for (final how in [
      'two purges',
      'two purges, the inner first',
      'the same purge twice',
      'a folder with its file',
      'a folder, its file elsewhere',
      'a file from the bin',
    ]) {
      test('what another device took out goes before the first purge that '
          'would delete it: $how (SYNC-12.6-k)', () async {
        final (mid, fs) = await before();
        final f = a.stat('Документы/отчёт.txt')!.nodeId;
        final d = a.stat('Документы')!.nodeId;
        final sub = crypto.randomBytes(16), other = crypto.randomBytes(16);
        KnownOp folder(Uint8List node, Uint8List? parent, String name) =>
            KnownOp('node.create', {
              'node_id': node,
              'parent_id': parent,
              'kind': 1,
              'name': name,
              'modified_at': 0,
            });
        KnownOp move(Uint8List node, Uint8List? to) =>
            KnownOp('node.move', {'node_id': node, 'parent_id': to});
        KnownOp one(String type, Uint8List node) =>
            KnownOp(type, {'node_id': node});
        final bin = how == 'a file from the bin';
        await queueOps(a, [
          folder(sub, d, 'Внутри'),
          folder(other, null, 'Другая'),
          if (!bin) move(f, sub),
          if (bin) one('node.trash', f),
        ]);
        await a.snapshotNow();
        for (var i = 0; i < 2; i++) {
          await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
        }
        final ops = await movedOps(
          fs,
          const [],
          byA: switch (how) {
            'two purges' => [move(sub, null), move(f, null)],
            'a folder with its file' => [move(sub, null)],
            'a folder, its file elsewhere' => [move(sub, null), move(f, other)],
            'a file from the bin' => [one('node.untrash', f), move(f, null)],
            _ => [move(f, null)],
          },
          last: [
            if (how == 'two purges, the inner first') one('node.purge', sub),
            one('node.purge', d),
            if (how == 'two purges') one('node.purge', sub),
            if (how == 'the same purge twice') one('node.purge', d),
          ],
        );
        expect(
          [for (final (type, node, _) in ops) (type, node)],
          [
            if (how.startsWith('a folder')) ('node.move', hexOf(sub)),
            if (how != 'a folder with its file') ('node.move', hexOf(f)),
            if (how == 'two purges, the inner first')
              ('node.purge', hexOf(sub)),
            ('node.purge', hexOf(d)),
            if (how == 'two purges') ('node.purge', hexOf(sub)),
            if (how == 'the same purge twice') ('node.purge', hexOf(d)),
            if (bin) ('node.untrash', hexOf(f)),
          ],
        );
      });
    }

    for (final first in ['A', 'B']) {
      test('a folder moved into one that lies in it in the new channel, '
          '$first moves first (SYNC-12.6-k)', () async {
        final (mid, fs) = await before();
        final d = a.stat('Документы')!.nodeId;
        final f = a.stat('Документы/отчёт.txt')!.nodeId;
        final x = crypto.randomBytes(16), y = crypto.randomBytes(16);
        KnownOp folder(Uint8List node, Uint8List parent) =>
            KnownOp('node.create', {
              'node_id': node,
              'parent_id': parent,
              'kind': 1,
              'name': 'Папка',
              'modified_at': 0,
            });
        KnownOp move(Uint8List node, Uint8List? to) =>
            KnownOp('node.move', {'node_id': node, 'parent_id': to});
        await queueOps(a, [
          folder(x, d),
          folder(y, x),
          move(f, x),
          KnownOp('node.trash', {'node_id': d}),
        ]);
        await a.snapshotNow();
        for (var i = 0; i < 2; i++) {
          await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
        }
        final dbB = newDb(), devB = crypto.randomBytes(16);
        final b = await open(
          'B',
          await join(),
          db: dbB,
          deviceId: devB,
          channelRef: 1,
        );
        await b.flush();
        await queueOps(a, [move(y, null)]);
        await b.sync();
        await queueOps(b, [move(x, y)]);
        await a.sync();
        final (fresh, rp) = await switchTo(fs);
        if (first == 'A') await moveA(fresh);
        await moveB(fresh, dbB, devB);
        if (first == 'B') await moveA(fresh);
        await rp.sync();
        final rows = {
          for (final r in rp.engine.sql.select(
            'SELECT node_id, parent_id, trashed_at, purged FROM nodes',
          ))
            hexOf(r['node_id']! as Uint8List): (
              switch (r['parent_id']) {
                final Uint8List p => hexOf(p),
                _ => null,
              },
              r['trashed_at'] != null,
              r['purged'],
            ),
        };
        expect(rows[hexOf(y)], (null, false, 0));
        expect(rows[hexOf(x)], (hexOf(y), false, 0));
        expect(rows[hexOf(f)], (hexOf(x), false, 0));
      });
    }

    // What B did not cause is left to the other device, and nothing is sent
    // that changes nothing.
    for (final (how, early, own, byA, last, added)
        in <
          (
            String,
            List<String>,
            List<String>,
            List<String>,
            List<String>,
            List<String>,
          )
        >[
          (
            'the outer folder is the one that is moved into',
            [],
            [],
            ['move y -', 'move x y'],
            ['purge d'],
            ['<', 'move y', 'move x'],
          ),
          (
            'moved from the bin into a folder the term purged',
            ['trash d', 'trash o', 'later'],
            [],
            ['expire o'],
            ['move f o'],
            ['move f'],
          ),
          (
            'trashed itself, its folder in the bin before the mirror',
            ['trash d'],
            ['trash f'],
            ['untrash f'],
            [],
            ['untrash f', 'move f'],
          ),
          (
            'moved into a folder another device took out',
            ['move f -', 'trash d'],
            [],
            ['untrash d'],
            ['move f d'],
            [],
          ),
          (
            'taken out and trashed',
            [],
            [],
            ['move f -', 'trash f'],
            ['trash d'],
            [],
          ),
          (
            'taken out into another folder in the bin',
            [],
            [],
            ['move f o', 'trash o'],
            ['trash d'],
            [],
          ),
          (
            'its folder is taken out of the bin too',
            [],
            ['trash d'],
            ['untrash d', 'move f -'],
            [],
            ['untrash d'],
          ),
          (
            'the folder in the folder is taken out too',
            ['move f x'],
            [],
            ['move x -', 'move f o'],
            ['trash d'],
            ['move x'],
          ),
          (
            'came back with its folder',
            ['move f x', 'trash x', 'later', 'expire x'],
            [],
            ['untrash x'],
            ['move d o'],
            ['untrash x', 'move x'],
          ),
          (
            'came back with its folder into a folder taken out here',
            ['move f x', 'trash x', 'later', 'expire x'],
            ['untrash d'],
            ['move x d'],
            [],
            ['untrash x', 'move x'],
          ),
          for (final to in ['-', 'o'])
            (
              'moved into a folder that lies in it there, taken out to $to',
              ['move f x', 'trash d'],
              [],
              ['move y $to'],
              ['move x y'],
              ['move y', 'move x'],
            ),
          (
            'the same, two folders the other way round',
            ['move o y', 'move f x', 'trash d'],
            [],
            ['move o -', 'move y o'],
            ['move x y'],
            ['move o', 'move y', 'move x'],
          ),
          (
            'moved into a folder in another place there, not in the file',
            ['move y o', 'trash o'],
            [],
            ['move y -', 'move f y'],
            ['trash d'],
            ['move f'],
          ),
          (
            'the same, the folder above goes to the bin here',
            ['move f x'],
            [],
            ['move y -'],
            ['move x y', 'trash d'],
            ['move y', 'move x'],
          ),
          (
            'came back with its folder and moved on',
            ['move f x', 'trash x', 'later', 'expire x'],
            [],
            ['untrash x', 'move f -'],
            ['move d o'],
            ['untrash f', 'move f', 'untrash x', 'move x'],
          ),
        ]) {
      test('what the move adds for a file taken out of the bin: $how '
          '(SYNC-12.6-k)', () async {
        final (mid, fs) = await before();
        final nodes = {
          'd': a.stat('Документы')!.nodeId,
          'f': a.stat('Документы/отчёт.txt')!.nodeId,
          // In the order of their ids `x` goes first.
          for (final (i, n) in ['x', 'y', 'o'].indexed)
            n: Uint8List(16)..fillRange(0, 16, i + 1),
        };
        KnownOp op(String text) {
          final [type, node, ...to] = text.split(' ');
          return KnownOp('node.${type == 'expire' ? 'purge' : type}', {
            'node_id': nodes[node],
            if (type == 'move') 'parent_id': nodes[to.single],
            if (type == 'expire') 'expired': true,
          });
        }

        await queueOps(a, [
          for (final (n, parent) in [('x', 'd'), ('y', 'x'), ('o', null)])
            KnownOp('node.create', {
              'node_id': nodes[n],
              'parent_id': nodes[parent],
              'kind': 1,
              'name': 'Папка $n',
              'modified_at': 0,
            }),
        ]);
        for (final o in early) {
          if (o == 'later') {
            channel.clock += 31 * 24 * 3600;
            nowMs = channel.clock * 1000;
          } else {
            await queueOps(a, [op(o)]);
          }
        }
        await a.snapshotNow();
        for (var i = 0; i < 2; i++) {
          await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
        }
        final sent = await movedOps(
          fs,
          [for (final o in own) op(o)],
          byA: [for (final o in byA) op(o)],
          last: [for (final o in last) op(o)],
        );
        (String, String) short(String o) {
          final [type, node, ...] = o.split(' ');
          return ('node.$type', hexOf(nodes[node]!));
        }

        final mine = [
          for (final o in [...own, ...last]) short(o),
        ];
        final extra = [
          for (final o in added)
            if (o != '<') short(o),
        ];
        expect(
          [for (final (type, node, _) in sent) (type, node)],
          added.firstOrNull == '<' ? [...extra, ...mine] : [...mine, ...extra],
        );
      });
    }

    // plan-review of PR #158: B's own operation puts in the bin what A took
    // out of the folder.
    for (final how in [
      'its folder trashed',
      'its folder moved into the bin',
      'trashed itself',
      'in the bin before the mirror',
    ]) {
      test('a file that another device took out is not in the bin of the new '
          'channel: $how (SYNC-12.6-k)', () async {
        final (mid, fs) = await before();
        final f = a.stat('Документы/отчёт.txt')!.nodeId;
        final d = a.stat('Документы')!.nodeId;
        final bin = crypto.randomBytes(16);
        KnownOp move(Uint8List node, Uint8List? to) =>
            KnownOp('node.move', {'node_id': node, 'parent_id': to});
        KnownOp one(String type, Uint8List node) =>
            KnownOp(type, {'node_id': node});
        final create = KnownOp('node.create', {
          'node_id': bin,
          'parent_id': null,
          'kind': 1,
          'name': 'Старая',
          'modified_at': 0,
        });
        final early = how == 'in the bin before the mirror';
        if (early) await queueOps(a, [one('node.trash', d)]);
        await a.snapshotNow();
        for (var i = 0; i < 2; i++) {
          await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
        }
        final ops = await movedOps(
          fs,
          [if (how == 'trashed itself') one('node.trash', f) else create],
          byA: [
            if (how == 'trashed itself')
              one('node.untrash', f)
            else
              move(f, null),
          ],
          last: switch (how) {
            'its folder trashed' => [one('node.trash', d)],
            'its folder moved into the bin' => [
              one('node.trash', bin),
              move(d, bin),
            ],
            _ => const [],
          },
        );
        expect(
          [for (final (type, node, _) in ops) (type, node)],
          switch (how) {
            'its folder trashed' => [
              ('node.create', hexOf(bin)),
              ('node.trash', hexOf(d)),
              ('node.move', hexOf(f)),
            ],
            'its folder moved into the bin' => [
              ('node.create', hexOf(bin)),
              ('node.trash', hexOf(bin)),
              ('node.move', hexOf(d)),
              ('node.move', hexOf(f)),
            ],
            'trashed itself' => [
              ('node.trash', hexOf(f)),
              ('node.untrash', hexOf(f)),
            ],
            // A sends its move itself.
            _ => [('node.create', hexOf(bin))],
          },
        );
      });
    }

    test(
      'a late move into a folder that is in the bin: the node itself is '
      'taken out and put back, and so is what lies in it (SYNC-12.6-k)',
      () async {
        final (mid, fs) = await before();
        final f = a.stat('Документы/отчёт.txt')!.nodeId;
        final d = a.stat('Документы')!.nodeId, bin = crypto.randomBytes(16);
        await queueOps(a, [
          KnownOp('node.create', {
            'node_id': bin,
            'parent_id': null,
            'kind': 1,
            'name': 'В корзине',
            'modified_at': 1,
          }),
          for (final id in [d, f, bin]) KnownOp('node.trash', {'node_id': id}),
        ]);
        await a.snapshotNow();
        for (var i = 0; i < 2; i++) {
          await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
        }
        channel.clock += 31 * 24 * 3600;
        nowMs = channel.clock * 1000;
        final sent = await movedOps(
          fs,
          [
            KnownOp('node.rename', {'node_id': d, 'name': 'Другая'}),
          ],
          byA: [
            KnownOp('node.purge', {'node_id': d, 'expired': true}),
          ],
          last: [
            KnownOp('node.move', {'node_id': d, 'parent_id': bin}),
          ],
        );
        expect(sent, [
          ('node.rename', hexOf(d), null),
          ('node.move', hexOf(d), null),
          for (final id in [d, f]) ...[
            ('node.untrash', hexOf(id), null),
            ('node.move', hexOf(id), null),
          ],
        ]);
      },
    );

    test('a node that stays a tombstone of the new channel gets no flag '
        '(SYNC-12.6-j)', () async {
      final (fs, work, _, f) = await purgedInMirror();
      final sent = await movedOps(
        fs,
        [
          KnownOp('node.rename', {'node_id': work, 'name': 'Другая'}),
        ],
        byA: [
          KnownOp('node.untrash', {'node_id': f}),
          KnownOp('node.set', {'node_id': f, 'hidden': true}),
        ],
        hidden: f,
      );
      expect(sent, [('node.rename', hexOf(work), null)]);
    });

    for (final how in ['lost', 'conflict', 'split']) {
      test('the own flag goes right after the operation apply makes a node '
          'for ($how, SYNC-12.6-j)', () async {
        // Everything B names is in the mirror, so its operations go as is.
        final (_, work, _, f) = await purgedInMirror();
        final (x, y) = (crypto.randomBytes(16), crypto.randomBytes(16));
        await upload(a, 'x', 'Работа/икс.txt', patternBytes(3100, 7));
        await upload(a, 'y', 'Работа/игрек.txt', patternBytes(3200, 8));
        final one = a.stat('Работа/икс.txt')!,
            two = a.stat('Работа/игрек.txt')!;
        KnownOp version(Uint8List node, Uint8List base) =>
            KnownOp('node.version', {
              'node_id': node,
              'object_id': two.objectId,
              'base_object_id': base,
              'modified_at': 0,
            });
        if (how == 'conflict') {
          await queueOps(a, [
            KnownOp('setting.set', {
              'scope': 'profile',
              'key': 'conflicts',
              'value': 'copy',
            }),
          ]);
        }
        if (how == 'split') await queueOps(a, [version(one.nodeId, x)]);
        await a.snapshotNow();
        final mid = await a.setMirror(kind: MirrorKinds.disk, enabled: true);
        final fs = MemoryMirrorFileSystem();
        await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
        await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
        final (op, made) = switch (how) {
          'lost' => (
            version(f, x),
            derivedNodeId(crypto, 'lost', f, two.objectId!),
          ),
          'conflict' => (
            version(one.nodeId, x),
            derivedNodeId(crypto, 'conflict', one.nodeId, two.objectId!),
          ),
          _ => (
            KnownOp('conflict.resolve', {
              'node_id': one.nodeId,
              'split': [
                {'object_id': two.objectId, 'new_node_id': y},
              ],
            }),
            y,
          ),
        };
        final sent = await movedOps(
          fs,
          [
            op,
            KnownOp('node.rename', {'node_id': work, 'name': 'Другая'}),
          ],
          byA: [
            KnownOp('node.set', {'node_id': made, 'hidden': true}),
          ],
          hidden: made,
        );
        expect(sent, [
          if (how == 'lost')
            ('node.create', hexOf(made), null) // SYNC-12.6-l
          else
            (op.type, hexOf(op.id('node_id')), null),
          ('node.set', hexOf(made), true),
          ('node.rename', hexOf(work), null),
        ]);
      });
    }

    test('a new file for a folder that is a tombstone of the new channel is '
        'hidden on its own, though the folder above is hidden there '
        '(SYNC-12.6-j, SYNC-5.2-h)', () async {
      final (fs, work, dir, _) = await purgedInMirror();
      final dbB = newDb();
      final devB = crypto.randomBytes(16);
      final b = await open(
        'B',
        await join(),
        db: dbB,
        deviceId: devB,
        channelRef: 1,
      );
      await b.flush();
      await queueOps(a, [
        KnownOp('node.untrash', {'node_id': dir}),
        KnownOp('node.set', {'node_id': dir, 'hidden': true}),
      ]);
      await b.sync();
      expect(b.stat('$lostFolderName/Проект')!.nodeId, dir);
      await upload(
        b,
        'new',
        '$lostFolderName/Проект/новый.txt',
        patternBytes(3300, 9),
      );
      final f = b.stat('$lostFolderName/Проект/новый.txt')!.nodeId;
      await queueOps(b, [
        KnownOp('node.set', {'node_id': work, 'hidden': true}),
      ]);
      expect(hiddenOn(b, f), isTrue);
      final (fresh, rp) = await switchTo(fs);
      final b2 = await moveB(fresh, dbB, devB);
      expect(await b2.runTransfers(), 1);
      await rp.sync();
      expect(hiddenOn(rp, f), isTrue);
    });

    test('the copy of a version whose file the term purged goes to the bin '
        '(SYNC-12.6-h, SYNC-12.6-g)', () async {
      final (_, fs) = await before();
      final (dbB, devB, b, v, copyName) = await versionByB();
      final late = a.stat('Документы/поздний.jpg')!.nodeId;
      a.trash('Документы/поздний.jpg');
      await a.flush();
      channel.clock += 31 * 24 * 3600;
      nowMs = channel.clock * 1000;
      await queueOps(a, [
        KnownOp('node.purge', {'node_id': late, 'expired': true}),
      ]);
      await b.sync();
      final (fresh, rp) = await switchTo(fs);
      final b2 = await moveB(fresh, dbB, devB);
      expect(await b2.runTransfers(), 1);
      await rp.sync();
      expect(await fetchTrashed(rp, 'Документы/$copyName'), v);
    });

    for (final erased in [false, true]) {
      test(
        'a file made after the mirror and purged by the term '
        '${erased ? 'is gone with its content' : 'goes to the bin, and a '
                  'late restore finds it'} (SYNC-12.6-g, SYNC-5.3-r)',
        () async {
          final (_, fs) = await before();
          await upload(
            a,
            'late',
            'Документы/поздний.jpg',
            patternBytes(6100, 6),
          );
          // A new version of a file of S' too.
          await upload(a, 'v', 'Документы/отчёт.txt', patternBytes(3100, 5));
          final late = a.stat('Документы/поздний.jpg')!;
          final old = a.stat('Документы/отчёт.txt')!;
          a
            ..trash('Документы/поздний.jpg')
            ..trash('Документы/отчёт.txt');
          await a.flush();
          channel.clock += 31 * 24 * 3600;
          nowMs = channel.clock * 1000;
          await queueOps(a, [
            for (final n in [late, old])
              KnownOp('node.purge', {'node_id': n.nodeId, 'expired': true}),
            if (erased)
              for (final n in [late, old])
                KnownOp('object.gc', {'object_id': n.objectId}),
          ]);
          final (fresh, rp) = await switchTo(fs);
          final a2 = await moveA(fresh);
          expect(events.whereType<ChannelMoved>().single.notMoved, isEmpty);
          while (await a2.runTransfers() > 0) {}
          await rp.sync();
          final there = rp.stat('Документы/поздний.jpg', includeTrashed: true);
          if (erased) {
            expect(there, isNull);
            return;
          }
          expect(
            await fetchTrashed(rp, 'Документы/поздний.jpg'),
            patternBytes(6100, 6),
          );
          expect(
            await fetchTrashed(rp, 'Документы/отчёт.txt'),
            patternBytes(3100, 5),
          );
        },
      );
    }

    // B hides things only by the folder «Личное» A made after the mirror.
    for (final folderFirst in [true, false]) {
      test('what only a folder of another device hides stays hidden when it '
          'arrives ${folderFirst ? 'after' : 'before'} the folder '
          '(SYNC-12.6-j)', () async {
        final (_, fs) = await before();
        await upload(
          a,
          'late',
          'Документы/поздний.jpg',
          patternBytes(6100, 16),
        );
        final secret = a.mkdirs('Личное');
        await queueOps(a, [
          KnownOp('node.set', {'node_id': secret, 'hidden': true}),
        ]);
        final dbB = newDb();
        final devB = crypto.randomBytes(16);
        final b = await open(
          'B',
          await join(),
          db: dbB,
          deviceId: devB,
          channelRef: 1,
        );
        await b.flush();
        // A new file, an own folder with a file, a file of S' moved there,
        // and a new version of a file of A moved there.
        final v = patternBytes(6200, 17);
        await upload(b, 'own', 'Личное/свой.jpg', patternBytes(6300, 18));
        await upload(
          b,
          'deep',
          'Личное/Папка/глубже.jpg',
          patternBytes(64, 19),
        );
        await upload(b, 'bver', 'Документы/поздний.jpg', v);
        b
          ..move('Документы/поздний.jpg', 'Личное')
          ..move('Документы/отчёт.txt', 'Личное');
        await b.flush();
        final moved = [
          for (final p in [
            'свой.jpg',
            'Папка',
            'Папка/глубже.jpg',
            'отчёт.txt',
          ])
            b.stat('Личное/$p')!.nodeId,
        ];
        // The user shows and hides it again: its last own flag is «shown».
        await queueOps(b, [
          KnownOp('node.set', {'node_id': moved.last, 'hidden': false}),
        ]);
        await a.sync();
        final (fresh, rp) = await switchTo(fs);
        if (folderFirst) await moveA(fresh);
        final b2 = await moveB(fresh, dbB, devB);
        while (await b2.runTransfers() > 0) {}
        await rp.sync();
        for (final id in moved) {
          expect(hiddenOn(rp, id), isTrue);
        }
        final copy = rp.engine.sql
            .select("SELECT node_id FROM nodes WHERE name LIKE 'поздний%B%'")
            .single;
        expect(hiddenOn(rp, copy['node_id']! as Uint8List), isTrue);
        // Nothing visible was marked.
        expect(hiddenOn(rp, rp.stat('Документы')!.nodeId), isFalse);
        for (final id in [moved[0], moved[1], moved[3]]) {
          final parent = rp.engine.sql.one(
            'SELECT parent_id FROM nodes WHERE node_id = ?',
            [id],
          )!['parent_id'];
          expect(parent, folderFirst ? secret : lostFolderId);
        }
        await b2.sync();
        expect(b2.engine.stateHash(), rp.engine.stateHash());
      });
    }

    test('the copy of a file hidden by its own flag is hidden, also in its '
        'caption (SYNC-12.6-h, SYNC-5.4-h)', () async {
      final (_, fs) = await before();
      final (dbB, devB, b, v, copyName) = await versionByB();
      await queueOps(a, [
        KnownOp('node.set', {
          'node_id': a.stat('Документы/поздний.jpg')!.nodeId,
          'hidden': true,
          'starred': true,
        }),
      ]);
      await b.sync();
      final (fresh, rp) = await switchTo(fs);
      final b2 = await moveB(fresh, dbB, devB);
      expect(await b2.runTransfers(), 1);
      await rp.sync();
      final copy = rp.stat('Документы/$copyName')!;
      final row = rp.engine.sql.one(
        'SELECT hidden, starred FROM nodes WHERE node_id = ?',
        [copy.nodeId],
      )!;
      expect((row['hidden'], row['starred']), (1, 0));
      expect(await fetch(rp, 'Документы/$copyName'), v);
      final sent = await scanFiles(rp.engine, fresh);
      expect(
        sent
            .singleWhere(
              (f) => hexOf(f.first.caption.objectId) == hexOf(copy.objectId!),
            )
            .hidden,
        isTrue,
      );
    });

    for (final (hidden, byTerm) in [
      (false, false),
      (true, false),
      (false, true),
    ]) {
      test('an edit made before this device learnt of the purge '
          '${byTerm ? 'by the term ' : ''}'
          '${hidden ? 'of a hidden file ' : ''}went to '
          '${hidden ? '«Восстановленные скрытые»' : '«Потерянные»'}; its device '
          'moves it there under the same node id '
          '(SYNC-12.6-i${hidden ? ', SYNC-5.2-h, SYNC-10-f' : ''})', () async {
        final home = hidden ? recoveredHiddenFolderName : lostFolderName;
        final homeId = hidden ? hiddenFolderId : lostFolderId;
        final (_, fs) = await before();
        final dbB = newDb();
        final devB = crypto.randomBytes(16);
        final b = await open(
          'B',
          await join(),
          db: dbB,
          deviceId: devB,
          channelRef: 1,
        );
        await b.flush();
        final original = b.stat('Документы/отчёт.txt')!.nodeId;
        // B starts a new version of the file; meanwhile A purges it. B's
        // record comes after the purge: apply puts the edit in «Потерянные»
        // (5.2-t), locally and in the channel.
        final v = patternBytes(6300, 18);
        files['bver'] = MemorySource(v);
        b.putFile('bver', 'Документы/отчёт.txt');
        if (hidden) {
          await queueOps(a, [
            KnownOp('node.set', {'node_id': original, 'hidden': true}),
          ]);
        }
        a.trash('Документы/отчёт.txt');
        await a.flush();
        if (byTerm) {
          channel.clock += 31 * 24 * 3600;
          nowMs = channel.clock * 1000;
          await queueOps(a, [
            KnownOp('node.purge', {'node_id': original, 'expired': true}),
          ]);
        } else {
          a.purge('Документы/отчёт.txt');
          await a.flush();
        }
        expect(await b.runTransfers(), 1);
        await b.sync();
        var lostPath = '$home/отчёт.txt';
        final lost = b.stat(lostPath)!;
        expect(b.stat('Документы/отчёт.txt', includeTrashed: true), isNull);
        expect(
          hexOf(lost.nodeId),
          hexOf(derivedNodeId(crypto, 'lost', original, lost.objectId!)),
          reason: 'apply made it by SYNC-5.2-n',
        );
        // B renames and stars it there: folded into the re-upload.
        b.rename(lostPath, 'найденный.txt');
        await b.flush();
        lostPath = '$home/найденный.txt';
        await queueOps(b, [
          KnownOp('node.set', {'node_id': lost.nodeId, 'starred': true}),
        ]);
        final (fresh, rp) = await switchTo(fs);

        final report = await previewRelocation(
          engine: b.engine,
          channel: fresh,
          sqlite: sqlite3,
        );
        final f = report.files.single;
        expect(hexOf(f.nodeId), hexOf(lost.nodeId));
        expect(f.isVersion, isFalse);
        expect(f.name, 'найденный.txt');
        expect(hexOf(f.parentId!), hexOf(homeId));
        expect(f.assetKey, 'bver');
        expect(f.after.map((o) => o.type), ['node.set']);
        // Only B's own device.register (it joined after the mirror): the
        // rename and the star are folded into the re-upload.
        expect(report.resentOps, 1);

        final a2 = await moveA(fresh);
        expect(await a2.runTransfers(), 0);
        channel = channel.reopen(); // A's close closed the shared client
        final b2 = await moveB(fresh, dbB, devB);
        expect(events.whereType<ChannelMoved>().single.notMoved, isEmpty);
        expect(await b2.runTransfers(), 1);
        await rp.sync();
        // Purged by the term it is in the bin again, with its own content.
        final old = rp.stat('Документы/отчёт.txt', includeTrashed: true);
        expect(old, byTerm ? isNotNull : isNull);
        if (byTerm) {
          expect(hexOf(old!.nodeId), hexOf(original));
          expect(
            rp.engine.sql.select('SELECT 1 FROM versions WHERE node_id = ?', [
              original,
            ]),
            hasLength(1),
          );
        }
        expect(hexOf(rp.stat(lostPath)!.nodeId), hexOf(lost.nodeId));
        expect(
          rp.engine.sql.one('SELECT starred FROM nodes WHERE node_id = ?', [
            lost.nodeId,
          ])!['starred'],
          1,
        );
        expect(await fetch(rp, lostPath), v);
        // The folder was not there yet when the caption was made.
        final object = rp.stat(lostPath)!.objectId!;
        final sent = await scanFiles(rp.engine, fresh);
        expect(
          sent
              .singleWhere(
                (f) => hexOf(f.first.caption.objectId) == hexOf(object),
              )
              .hidden,
          hidden,
        );
        await a2.sync();
        await b2.sync();
        expect(a2.engine.stateHash(), rp.engine.stateHash());
        expect(b2.engine.stateHash(), rp.engine.stateHash());
      });
    }

    test('a channel without a newer epoch is not a new home: the preview '
        'refuses it and nothing changes', () async {
      await before();
      final hash = a.engine.stateHash();
      await expectLater(
        a.previewChannelMove(channel),
        throwsA(
          isA<NoNewerEpoch>().having((e) => '$e', 'text', 'NoNewerEpoch'),
        ),
      );
      expect(a.engine.stateHash(), hash);
      expect(a.engine.channelEpoch, 0);
    });
  });
}
