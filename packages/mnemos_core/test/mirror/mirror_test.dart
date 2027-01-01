// Mirrors and the channel switch through the core host (INDEX_SYNC_SPEC.md
// 12): copying to a disk mirror and to the channel of a second account,
// the map, the filter, GC in the mirror, the restore drill (disk and
// second account, password and recovery key), the switch to a new channel
// with S' and the new epoch, the move of another device (relocation), the
// epoch guard and GC in the new epoch.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';

const day = 24 * 3600;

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

  Future<OpenedStorage> create() => createStorage(
    crypto: crypto,
    channel: channel,
    password: password,
    keysService: fastKeys(),
  );

  Database newDb() {
    final db = sqlite3.openInMemory();
    dbs.add(db);
    return db;
  }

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

  Future<OpenedStorage> join([InMemoryChannelBackend? on]) => openStorage(
    crypto: crypto,
    channel: on ?? channel,
    password: password,
    keysService: fastKeys(),
  );

  Future<void> upload(
    Profile p,
    String key,
    String path,
    Uint8List data, {
    String mime = 'application/octet-stream',
  }) async {
    files[key] = MemorySource(data);
    p.putFile(key, path, mime: mime);
    expect(await p.runTransfers(), 1);
  }

  Future<Uint8List> fetch(Profile p, String path) async {
    final key = 'out:${p.id}:$path';
    sinks.remove(key);
    p.download(path, key);
    await p.runTransfers();
    return Uint8List.fromList(sinks[key]!.bytes);
  }

  int count(Profile p, String sql, [List<Object?> args = const []]) =>
      p.engine.sql.one('SELECT count(*) AS n FROM ($sql)', args)!['n']! as int;

  // =========================================================== disk mirror

  group('disk mirror (SYNC-12.1-a, SYNC-12.1-b, SYNC-12.3-a)', () {
    test('copies as is, under neutral names, in order; mirror.seen reaches '
        'the other devices', () async {
      final s = await create();
      final a = await open('A', s);
      final b = await open('B', await join());
      await b.flush();
      await upload(
        a,
        'p1',
        'Фото/пляж.jpg',
        patternBytes(300000, 1),
        mime: 'image/jpeg',
      );
      await upload(a, 'd1', 'Документы/договор.txt', patternBytes(5000, 2));
      final mid = await a.setMirror(kind: MirrorKinds.disk, enabled: true);
      final fs = MemoryMirrorFileSystem();
      final run = await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      expect(run.caughtUp, isTrue);
      expect(run.filtered, 0);

      // 12.3-a: neutral names only; copies are byte-identical.
      final layout = RegExp(
        r'^(objects/[0-9a-f]{32}/\d+\.mnm(\.cap)?'
        r'|journal/\d+\.mnj'
        r'|meta/\d+(-[A-Za-z0-9._]+|\.txt)'
        r'|meta/dates/[0-9a-f]{32}\.txt'
        r'|meta/map/[0-9a-f]{32}/\d+\.mnm(\.cap)?)$',
      );
      for (final p in fs.files.keys) {
        expect(layout.hasMatch(p), isTrue, reason: p);
      }
      final plain = [
        for (final w in ['пляж', 'договор', 'Фото']) utf8.encode(w),
      ];
      for (final f in fs.files.values) {
        for (final w in plain) {
          expect(indexOf(f, w), -1, reason: 'no plaintext name in the mirror');
        }
      }
      var parts = 0;
      for (final m in channel.messages) {
        final name = m.fileName;
        if (name == null || parsePartFileName(name) == null) continue;
        final (hex, i) = parsePartFileName(name)!;
        expect(fs.files['objects/$hex/$i.mnm'], channel.documents[m.id]);
        expect(utf8.decode(fs.files['objects/$hex/$i.mnm.cap']!), m.caption);
        parts++;
      }
      expect(parts, greaterThan(1));
      // Every message up to the copy position is in the mirror (no gaps).
      final upto = run.upto;
      final entries = count(
        a,
        'SELECT 1 FROM mirror_entries WHERE mirror_id = ?',
        [mid],
      );
      expect(entries, channel.messages.where((m) => m.id <= upto).length);

      // SYNC-12.1-b: mirror.seen goes out; B reads it.
      await b.sync();
      final seen = b.engine.sql.one(
        'SELECT seen_upto_msg FROM mirrors WHERE mirror_id = ?',
        [mid],
      )!;
      expect(seen['seen_upto_msg'], upto);

      // Not again within a day; a new copy position only after a day.
      await upload(a, 'd2', 'Документы/ещё.txt', patternBytes(100, 3));
      final before = channel.messages.length;
      await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      expect(
        channel.messages.skip(before).where((m) => m.text != null),
        isEmpty,
        reason: 'no mirror.seen within a day',
      );
      nowMs += day * 1000;
      await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      await b.sync();
      expect(
        b.engine.sql.one(
          'SELECT seen_upto_msg FROM mirrors WHERE mirror_id = ?',
          [mid],
        )!['seen_upto_msg'],
        greaterThan(upto),
      );
      expect(a.engine.stateHash(), b.engine.stateHash());
    });

    test('a document named like a part that is not one is not copied '
        '(SYNC-12.1-a, review B4)', () async {
      final s = await create();
      final a = await open('A', s);
      await upload(a, 'd1', 'Документы/договор.txt', patternBytes(5000, 2));
      final real = channel.messages.firstWhere(
        (m) => m.fileName != null && parsePartFileName(m.fileName) != null,
      );
      final (hex, index) = parsePartFileName(real.fileName)!;
      // Someone with access to the channel posts a forgery under the same
      // name, and one under the name of an object nobody uploaded.
      final forged = channel.post(
        null,
        fileName: real.fileName,
        caption: real.caption,
        bytes: patternBytes(5000, 9),
      );
      final strangerId = crypto.randomBytes(16);
      final stranger = partFileName(strangerId, 0);
      channel.post(
        null,
        fileName: stranger,
        caption: 'μ1:not a caption',
        bytes: patternBytes(100, 7),
      );
      final mid = await a.setMirror(kind: MirrorKinds.disk, enabled: true);
      final fs = MemoryMirrorFileSystem();
      final run = await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      expect(run.caughtUp, isTrue);
      expect(fs.files['objects/$hex/$index.mnm'], channel.documents[real.id]);
      expect(
        fs.files.keys.where((k) => k.contains(hexOf(strangerId))),
        isEmpty,
      );
      final e = a.engine.sql.one(
        'SELECT kind, loc FROM mirror_entries WHERE mirror_id = ? '
        'AND orig_msg = ?',
        [mid, forged],
      )!;
      expect(e['loc'], isNull, reason: 'the forgery is not copied');
      // The real copy reads back.
      expect(await fetch(a, 'Документы/договор.txt'), patternBytes(5000, 2));
    });

    test('only the leading device copies an enabled mirror', () async {
      final s = await create();
      final a = await open('A', s);
      final b = await open('B', await join());
      final mid = await a.setMirror(kind: MirrorKinds.disk, enabled: true);
      await b.sync();
      final store = DiskMirrorStore(MemoryMirrorFileSystem(), source: channel);
      await expectLater(b.runMirror(mid, store), throwsStateError);
      await a.setMirror(mirrorId: mid, kind: MirrorKinds.disk, enabled: false);
      await expectLater(a.runMirror(mid, store), throwsStateError);
    });

    test('the filter: photos only, folders, a size limit; the map still '
        'lists every message', () async {
      final s = await create();
      final a = await open('A', s);
      await upload(
        a,
        'p',
        'Фото/a.jpg',
        patternBytes(4000, 1),
        mime: 'image/jpeg',
      );
      await upload(
        a,
        'q',
        'Фото/b.jpg',
        patternBytes(6000, 2),
        mime: 'image/jpeg',
      );
      await upload(a, 't', 'Текст/c.txt', patternBytes(3000, 3));
      Future<Set<String>> copiedFiles(MirrorFilter f) async {
        final mid = await a.setMirror(
          kind: MirrorKinds.disk,
          enabled: true,
          filter: f,
        );
        final fs = MemoryMirrorFileSystem();
        final run = await a.runMirror(
          mid,
          DiskMirrorStore(fs, source: channel),
        );
        expect(
          count(a, 'SELECT 1 FROM mirror_entries WHERE mirror_id = ?', [mid]),
          channel.messages.where((m) => m.id <= run.upto).length,
          reason: 'filtered messages are in the map without a location',
        );
        final names = <String>{};
        for (final path in ['Фото/a.jpg', 'Фото/b.jpg', 'Текст/c.txt']) {
          final hex = hexOf(a.stat(path)!.objectId!);
          if (fs.files.containsKey('objects/$hex/0.mnm')) {
            names.add(path.split('/').last);
          }
        }
        return names;
      }

      expect(await copiedFiles(MirrorFilter.all), {'a.jpg', 'b.jpg', 'c.txt'});
      expect(await copiedFiles(const MirrorFilter(photosOnly: true)), {
        'a.jpg',
        'b.jpg',
      });
      expect(
        await copiedFiles(MirrorFilter(folders: [a.stat('Текст')!.nodeId])),
        {'c.txt'},
      );
      expect(
        await copiedFiles(const MirrorFilter(photosOnly: true, limit: 5000)),
        {'a.jpg'},
      );
    });

    test('copying goes block by block and resumes where it stopped', () async {
      final s = await create();
      final a = await open('A', s);
      for (var i = 0; i < 150; i++) {
        a.mkdirs('папка $i');
        await a.flush();
      }
      final mid = await a.setMirror(kind: MirrorKinds.disk, enabled: true);
      final fs = MemoryMirrorFileSystem();
      final first = await a.runMirror(
        mid,
        DiskMirrorStore(fs, source: channel),
        maxBlocks: 1,
      );
      expect(first.caughtUp, isFalse);
      expect(first.copied, StorageChannel.batch);
      final rest = await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      expect(rest.caughtUp, isTrue);
      expect(
        fs.files.keys.where((k) => k.startsWith('journal/')).length,
        channel.messages
                .where((m) => m.text != null && m.id <= rest.upto)
                .length -
            1, // the notice is meta/<id>.txt
      );
    });

    test('own records are kept for re-sending only while a mirror may lack '
        'them (SYNC-12.6-e)', () async {
      final s = await create();
      final a = await open('A', s);
      a.mkdirs('без зеркала');
      await a.flush();
      expect(count(a, 'SELECT 1 FROM own_records'), 0);
      final mid = await a.setMirror(kind: MirrorKinds.disk, enabled: true);
      a.mkdirs('с зеркалом');
      await a.flush();
      expect(count(a, 'SELECT 1 FROM own_records'), greaterThan(0));
      await a.runMirror(
        mid,
        DiskMirrorStore(MemoryMirrorFileSystem(), source: channel),
      );
      // mirror.seen covers the earlier ones; only the record of mirror.seen
      // itself may remain.
      final seen =
          a.engine.sql.one(
                'SELECT seen_upto_msg FROM mirrors WHERE mirror_id = ?',
                [mid],
              )!['seen_upto_msg']!
              as int;
      expect(
        count(a, 'SELECT 1 FROM own_records WHERE msg_id <= ?', [seen]),
        0,
      );
      await a.setMirror(mirrorId: mid, kind: MirrorKinds.disk, enabled: false);
      expect(count(a, 'SELECT 1 FROM own_records'), 0);
    });
  });

  // ======================================================= restore + switch

  group('restore drill and channel switch (SYNC-12.6-a..e)', () {
    // The storage before the disaster: A and B, files, a snapshot, a disk
    // mirror filled by A. Returns the mirror's file system.
    late OpenedStorage s;
    late Profile a, b;
    late Database dbA, dbB;
    late Uint8List devA, devB;
    final contentOf = <String, Uint8List>{};

    Future<MemoryMirrorFileSystem> before({String? trashed}) async {
      s = await create();
      dbA = newDb();
      dbB = newDb();
      devA = crypto.randomBytes(16);
      devB = crypto.randomBytes(16);
      // Own keys: closing a profile wipes the keys it was given.
      a = await open('A', await join(), db: dbA, deviceId: devA, channelRef: 1);
      b = await open('B', await join(), db: dbB, deviceId: devB, channelRef: 1);
      await b.flush();
      contentOf
        ..clear()
        ..['Фото/один.jpg'] = patternBytes(2 * 1024 * 1024 + 5, 1)
        ..['Фото/два.jpg'] = patternBytes(70000, 2)
        ..['Документы/три.txt'] = patternBytes(1000, 3);
      var i = 0;
      for (final e in contentOf.entries) {
        await upload(a, 'src${i++}', e.key, e.value);
      }
      if (trashed != null) {
        a.trash(trashed);
        await a.flush();
      }
      await a.snapshotNow();
      b.mkdirs('Документы/папка B');
      await b.flush();
      await a.sync();
      final mid = await a.setMirror(kind: MirrorKinds.disk, enabled: true);
      final fs = MemoryMirrorFileSystem();
      await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      // Once more: the copy then holds the mirror.seen record too, so the
      // mirror equals A's state now.
      final again = await a.runMirror(
        mid,
        DiskMirrorStore(fs, source: channel),
      );
      expect(again.caughtUp, isTrue);
      expect(a.engine.appliedUpto, again.upto);
      return fs;
    }

    Future<(SyncEngine, Database, Uint8List, MirrorView, Uint8List)> restore(
      MirrorStore store, {
      RecoveryKey? recoveryKey,
      int lastKnownDate = 0,
    }) async {
      final (st, keysBin) = await openMirrorStorage(
        crypto: crypto,
        store: store,
        password: recoveryKey == null ? password : null,
        recoveryKey: recoveryKey,
        keysService: fastKeys(),
      );
      expect(st.storageId, s.storageId);
      final contents = await readMirror(
        crypto: crypto,
        keys: st.keys,
        store: store,
        lastKnownDate: lastKnownDate,
      );
      final view = MirrorView(store, contents);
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

    Future<void> sameFiles(Profile p) async {
      for (final e in contentOf.entries) {
        expect(await fetch(p, e.key), e.value, reason: e.key);
      }
    }

    test('from a disk mirror: the same state, a new channel of epoch 1, '
        'every file downloads intact on a new device', () async {
      final fs = await before();
      final store = DiskMirrorStore(fs);
      final (engine, db, dev, view, keysBin) = await restore(store);
      expect(engine.stateHash(), a.engine.stateHash());
      expect(engine.readOnly, isFalse);

      final fresh = InMemoryChannelBackend(random: null, chatId: -1002);
      final parts = channel.messages
          .where((m) => parsePartFileName(m.fileName ?? '') != null)
          .length;
      // A live share of the old channel (its messages stay there).
      engine.sql.exec(
        'INSERT INTO shares(share_id, kind, mfk, share_msg_ids, node_ids, '
        "created_at) VALUES (?, 'link', ?, ?, ?, 0)",
        [
          crypto.randomBytes(16),
          crypto.randomBytes(32),
          cborEncode([1]),
          cborEncode(<Object?>[]),
        ],
      );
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
      expect(r.epoch, 1);
      expect(
        engine.sql.select('SELECT 1 FROM shares WHERE lost = 1'),
        hasLength(1),
        reason: 'shares of the old channel are lost',
      );
      expect(r.outsideMirror, 0);
      expect(r.uploadedParts, greaterThanOrEqualTo(parts - 2));
      // SYNC-12.6-d: keys.bin, the notice and S' pinned; then one record.
      final ids = [for (final m in fresh.messages) m.id];
      expect(fresh.pinned, hasLength(3));
      expect(fresh.messages.last.text, isNotNull);
      expect(fresh.pinned.contains(ids.last), isFalse);
      expect(engine.channelEpoch, 1);
      expect(
        engine.sql.select('SELECT 1 FROM mirrors WHERE enabled = 1'),
        isEmpty,
        reason: 'every mirror is disabled in the new epoch',
      );

      // The restoring device goes on as a profile in the new channel.
      final rp = await open(
        'R',
        s,
        on: fresh,
        db: db,
        deviceId: dev,
        channelRef: 2,
      );
      await rp.flush();
      await sameFiles(rp);

      // A new device joins the new channel: S', not the journal.
      final d = await open('D', await join(fresh), on: fresh, channelRef: 2);
      await d.flush();
      await rp.sync();
      expect(d.engine.stateHash(), rp.engine.stateHash());
      expect(d.engine.channelEpoch, 1);
      await sameFiles(d);
    });

    test('part ids move by (object, part) (SYNC-12.6-b); an object the '
        'mirror lacks becomes state 4 and its parts are never deleted by id '
        '(SYNC-12.1-d)', () async {
      s = await create();
      final a = await open('A', await join());
      await upload(
        a,
        'p',
        'Фото/есть.jpg',
        patternBytes(70000, 1),
        mime: 'image/jpeg',
      );
      await upload(a, 't', 'Текст/нет.txt', patternBytes(3000, 2));
      final mid = await a.setMirror(
        kind: MirrorKinds.disk,
        enabled: true,
        filter: const MirrorFilter(photosOnly: true),
      );
      final fs = MemoryMirrorFileSystem();
      await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      final (engine, db, dev, view, keysBin) = await restore(
        DiskMirrorStore(fs),
      );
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
      expect(r.outsideMirror, 1);
      final photo = a.stat('Фото/есть.jpg')!.objectId!;
      final text = a.stat('Текст/нет.txt')!.objectId!;
      Map<String, Object?> obj(Uint8List id) => engine.sql.one(
        'SELECT state, part_msg_ids FROM objects WHERE object_id = ?',
        [id],
      )!;
      List<int> ids(Uint8List id) =>
          (cborDecode(obj(id)['part_msg_ids']! as Uint8List)! as List).cast();
      // 12.6-b: every part id names that very part in the new channel.
      final photoIds = ids(photo);
      expect(photoIds, isNotEmpty);
      for (var i = 0; i < photoIds.length; i++) {
        final m = fresh.messages.firstWhere((m) => m.id == photoIds[i]);
        expect(m.fileName, partFileName(photo, i));
      }
      expect(obj(photo)['state'], 0);
      // 12.1-d: missing from the mirror.
      expect(obj(text)['state'], 4);
      expect(ids(text).every((id) => id == 0), isTrue);

      final rp = await open(
        'R',
        s,
        on: fresh,
        db: db,
        deviceId: dev,
        channelRef: 2,
      );
      await rp.flush();
      expect(await fetch(rp, 'Фото/есть.jpg'), patternBytes(70000, 1));
      expect(rp.stat('Текст/нет.txt'), isNotNull, reason: 'the tree stays');
      // Deleting it never sends id 0 to the channel.
      rp.trash('Текст/нет.txt');
      await rp.flush();
      rp.purge('Текст/нет.txt');
      await rp.flush();
      fresh.clock += 31 * day;
      nowMs = fresh.clock * 1000;
      fresh.post(null);
      await rp.runMaintenance(unmeteredOrPc: true);
      await rp.runMaintenance(unmeteredOrPc: true);
      expect(
        rp.engine.sql.select('SELECT 1 FROM part_deletions WHERE msg_id <= 0'),
        isEmpty,
      );
      expect(fresh.deleted.where((id) => id <= 0), isEmpty);
    });

    test('channel switch with a container outside the mirror: the container '
        'and its files get state 4 together (SYNC-12.6-b)', () async {
      s = await create();
      final a = await open('A', await join());
      await upload(
        a,
        'p',
        'Фото/есть.jpg',
        patternBytes(70000, 1),
        mime: 'image/jpeg',
      );
      final batch = a.newUploadBatch();
      for (var i = 0; i < 3; i++) {
        files['s$i'] = MemorySource(patternBytes(900 + i, 10 + i));
        a.putFile('s$i', 'Мелкие/$i.txt', batch: batch);
      }
      await a.runTransfers();
      await a.flush();
      final box = a.stat('Мелкие/0.txt')!.objectId!;
      Uint8List boxOf(Uint8List f) =>
          a.engine.sql.one(
                'SELECT container FROM objects WHERE object_id = ?',
                [f],
              )!['container']!
              as Uint8List;
      // SYNC-12.1-e: a container with one photo passes «photos only».
      final mixed = a.newUploadBatch();
      files['m0'] = MemorySource(patternBytes(800, 30));
      a.putFile('m0', 'Смесь/a.jpg', mime: 'image/jpeg', batch: mixed);
      files['m1'] = MemorySource(patternBytes(801, 31));
      a.putFile('m1', 'Смесь/b.txt', batch: mixed);
      await a.runTransfers();
      await a.flush();
      final small = boxOf(box);
      expect(count(a, 'SELECT 1 FROM objects WHERE container = ?', [small]), 3);
      final photoBox = boxOf(a.stat('Смесь/a.jpg')!.objectId!);
      expect(photoBox, isNot(small));
      final mid = await a.setMirror(
        kind: MirrorKinds.disk,
        enabled: true,
        filter: const MirrorFilter(photosOnly: true),
      );
      final fs = MemoryMirrorFileSystem();
      await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      final (engine, db, dev, view, keysBin) = await restore(
        DiskMirrorStore(fs),
      );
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
      int state(Uint8List id) =>
          Sql(db).one('SELECT state FROM objects WHERE object_id = ?', [
                id,
              ])!['state']!
              as int;
      expect(state(small), 4);
      expect(state(photoBox), 0);
      expect(state(a.stat('Смесь/b.txt')!.objectId!), 0, reason: 'with it');
      for (var i = 0; i < 3; i++) {
        expect(state(a.stat('Мелкие/$i.txt')!.objectId!), 4, reason: '$i');
      }
      expect(state(a.stat('Фото/есть.jpg')!.objectId!), 0);
      expect(r.outsideMirror, 4, reason: 'the container and its 3 files');

      // The host goes on in the new channel: the container of the mirror is
      // read, the one outside it never sends a request for message 0.
      final rp = await open(
        'R',
        s,
        on: fresh,
        db: db,
        deviceId: dev,
        channelRef: 2,
      );
      await rp.flush();
      expect(await fetch(rp, 'Смесь/b.txt'), patternBytes(801, 31));
      for (var i = 0; i < 3; i++) {
        rp.download('Мелкие/$i.txt', 'gone$i');
      }
      await rp.runTransfers();
      expect(sinks.keys.where((k) => k.startsWith('gone')), isEmpty);
      // Uploaded again from the device: a new version in a new container.
      files['again'] = MemorySource(patternBytes(950, 40));
      rp.putFile('again', 'Мелкие/0.txt', batch: rp.newUploadBatch());
      await rp.runTransfers();
      await rp.flush();
      expect(await fetch(rp, 'Мелкие/0.txt'), patternBytes(950, 40));
      // A never comes to the new channel; GC would wait for it.
      rp.engine.enqueue([
        KnownOp('device.retire', {'device_id': a.config.deviceId}),
      ], nowMs: nowMs);
      await rp.flush();
      // Half of the kept container and a file of the lost one are deleted:
      // GC, the repack and «Сжать историю» pass by the lost container.
      for (final path in ['Мелкие/1.txt', 'Смесь/b.txt']) {
        rp.trash(path);
        await rp.flush();
        rp.purge(path);
        await rp.flush();
      }
      fresh.clock += 31 * day;
      nowMs = fresh.clock * 1000;
      fresh.post(null);
      for (var i = 0; i < 3; i++) {
        await rp.runMaintenance(unmeteredOrPc: true);
      }
      var started = false;
      for (var k = 0; k < 3 && !started; k++) {
        started = await rp.compactNow();
      }
      expect(started, isTrue);
      await rp.runMaintenance(unmeteredOrPc: true);
      expect(state(small), 4);
      expect(state(rp.stat('Мелкие/2.txt')!.objectId!), 4);
      expect(
        rp.engine.sql.one('SELECT container FROM objects WHERE object_id = ?', [
          rp.stat('Смесь/a.jpg')!.objectId,
        ])!['container'],
        isNot(photoBox),
        reason: 'repacked without b.txt',
      );
      expect(await fetch(rp, 'Смесь/a.jpg'), patternBytes(800, 30));
      expect(await fetch(rp, 'Мелкие/0.txt'), patternBytes(950, 40));
      expect(fresh.deleted.where((id) => id <= 0), isEmpty);
      // A device that joins later gets the same state.
      final late = await open('L', await join(fresh), on: fresh, channelRef: 2);
      await late.flush();
      await rp.flush();
      expect(late.engine.stateHash(), rp.engine.stateHash());
      expect(await fetch(late, 'Смесь/a.jpg'), patternBytes(800, 30));
    });

    test('channel switch: an object without one of its parts, and a file '
        'deleted for good in a container outside the mirror, get state 4 '
        '(SYNC-12.6-b)', () async {
      s = await create();
      final a = await open('A', await join());
      await upload(
        a,
        'p',
        'Фото/есть.jpg',
        patternBytes(70000, 1),
        mime: 'image/jpeg',
      );
      final batch = a.newUploadBatch();
      for (var i = 0; i < 2; i++) {
        files['s$i'] = MemorySource(patternBytes(900 + i, 10 + i));
        a.putFile('s$i', 'Мелкие/$i.txt', batch: batch);
      }
      await a.runTransfers();
      await a.flush();
      final photo = a.stat('Фото/есть.jpg')!.objectId!;
      final purged = a.stat('Мелкие/0.txt')!.objectId!;
      a.trash('Мелкие/0.txt');
      await a.flush();
      a.purge('Мелкие/0.txt');
      await a.flush();
      final mid = await a.setMirror(
        kind: MirrorKinds.disk,
        enabled: true,
        filter: const MirrorFilter(photosOnly: true),
      );
      final fs = MemoryMirrorFileSystem();
      await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      final (engine, _, _, view, keysBin) = await restore(DiskMirrorStore(fs));
      Map<String, Object?> obj(Uint8List id) => engine.sql.one(
        'SELECT state, part_msg_ids FROM objects WHERE object_id = ?',
        [id],
      )!;
      List<int> ids(Uint8List id) =>
          (cborDecode(obj(id)['part_msg_ids']! as Uint8List)! as List).cast();
      expect(obj(photo)['state'], 0);
      expect(obj(purged)['state'], 2, reason: 'waits for its GC');
      // A second part the mirror does not have: a real one starts at 2 GiB.
      engine.sql.exec(
        'UPDATE objects SET part_msg_ids = ? WHERE object_id = ?',
        [
          cborEncode([...ids(photo), 1 << 40]),
          photo,
        ],
      );
      final r = await ChannelSwitch(
        engine: engine,
        view: view,
        sqlite: sqlite3,
        newChannel: InMemoryChannelBackend(random: null, chatId: -1002),
        newChannelRef: 2,
        keysBin: keysBin,
        fromMirrorChannel: false,
        nowMs: () => nowMs,
      ).run();
      expect(ids(photo), [greaterThan(0), 0]);
      expect(obj(photo)['state'], 4);
      expect(obj(purged)['state'], 4);
      expect(r.outsideMirror, 4, reason: 'photo, the container, its 2 files');
    });

    test('drill: every local file erased, only the recovery key and the '
        'channel; the hashes of all files match', () async {
      await before();
      final hashes = {
        for (final e in contentOf.entries)
          e.key: hexOf(crypto.blake2b(e.value)),
      };
      // The device is gone with its database, keys and files.
      await host.closeProfile('A');
      final again = channel.reopen();
      final st = await openStorage(
        crypto: crypto,
        channel: again,
        recoveryKey: s.recoveryKey,
        keysService: fastKeys(),
      );
      final n = await open('new', st, on: again);
      await n.flush();
      for (final e in hashes.entries) {
        expect(
          hexOf(crypto.blake2b(await fetch(n, e.key))),
          e.value,
          reason: e.key,
        );
      }
    });

    test('an interrupted restore from disk goes on in the same channel: '
        'keys.bin first, uploaded parts kept (SYNC-12.6-d)', () async {
      final fs = await before();
      final fresh = _FailingParts(failAfter: 1);
      var (engine, _, _, view, keysBin) = await restore(DiskMirrorStore(fs));
      ChannelSwitch sw() => ChannelSwitch(
        engine: engine,
        view: view,
        sqlite: sqlite3,
        newChannel: fresh,
        newChannelRef: 2,
        keysBin: keysBin,
        fromMirrorChannel: false,
        nowMs: () => nowMs,
      );
      await expectLater(sw().run(), throwsA(isA<NetworkError>()));
      expect(fresh.messages.first.fileName, keysFileName);
      final partsBefore = fresh.messages
          .where((m) => m.fileName != null)
          .length;
      engine.dispose();
      // A rerun starts from the mirror again, in the same channel.
      fresh.failAfter = 1 << 30;
      (engine, _, _, view, keysBin) = await restore(DiskMirrorStore(fs));
      final r = await sw().run();
      final names = [
        for (final m in fresh.messages)
          if (m.fileName != null) m.fileName!,
      ];
      expect(names.where((n) => n == keysFileName), hasLength(1));
      expect(names.toSet(), hasLength(names.length)); // no part twice
      // The part uploaded before the crash is not uploaded again.
      expect(partsBefore, 2); // keys.bin and one part
      final sParts = names
          .where((n) => parsePartFileName(n)?.$1 == hexOf(r.snapshotObject))
          .length;
      expect(r.uploadedParts, names.length - 1 - sParts - 1);
      final rp = await open(
        'R',
        s,
        on: fresh,
        db: (engine.db as Database),
        deviceId: engine.deviceId,
        channelRef: 2,
      );
      await sameFiles(rp);
    });

    test('a keys.bin of another storage left in the new channel is not '
        'taken for ours (SYNC-13-a, review B6)', () async {
      final fs = await before();
      final (engine, _, _, view, keysBin) = await restore(DiskMirrorStore(fs));
      final fresh = InMemoryChannelBackend(random: null, chatId: -1003);
      fresh.post(null); // "channel created"
      fresh.post(
        null,
        fileName: keysFileName,
        bytes: crypto.randomBytes(keysBin.length),
      );
      fresh.post(storageNotice);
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
      engine.dispose();
      expect(
        fresh.messages.where(
          (m) =>
              m.fileName == keysFileName &&
              hexOf(fresh.documents[m.id]!) == hexOf(keysBin),
        ),
        hasLength(1),
      );
      final st = await openStorage(
        crypto: crypto,
        channel: fresh,
        password: password,
        keysService: fastKeys(),
      );
      expect(hexOf(st.storageId), hexOf(s.storageId));
      st.keys.dispose();
    });

    test('an old-epoch mirror stays untouched; it is never written again '
        '(SYNC-12.6-f)', () async {
      final fs = await before();
      final snapshot = Map.of(fs.files);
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
        s,
        on: fresh,
        db: db,
        deviceId: dev,
        channelRef: 2,
      );
      await rp.flush();
      await rp.runMaintenance(unmeteredOrPc: true);
      // A new mirror of the new epoch into the old folder: refused.
      final mid = await rp.setMirror(kind: MirrorKinds.disk, enabled: true);
      await expectLater(
        rp.runMirror(mid, DiskMirrorStore(fs, source: fresh)),
        throwsA(isA<MirrorOfOlderEpoch>()),
      );
      expect(fs.files.keys.toSet(), snapshot.keys.toSet());
      for (final e in snapshot.entries) {
        expect(_same(fs.files[e.key]!, e.value), isTrue, reason: e.key);
      }
      // A new folder works.
      final run = await rp.runMirror(
        mid,
        DiskMirrorStore(MemoryMirrorFileSystem(), source: fresh),
      );
      expect(run.caughtUp, isTrue);
    });

    test('the same drill with the recovery key', () async {
      final fs = await before();
      final (engine, _, _, _, _) = await restore(
        DiskMirrorStore(fs),
        recoveryKey: s.recoveryKey,
      );
      expect(engine.stateHash(), a.engine.stateHash());
    });

    test('the emergency map (SYNC-12.2-b): the map is lost, the copies are '
        'enough; the state is usable, not read-only', () async {
      final fs = await before();
      fs.files.removeWhere(
        (k, _) => k.startsWith('meta/map/') || k.startsWith('meta/dates/'),
      );
      final restoredAt = channel.clock + 3600;
      final (engine, _, _, view, _) = await restore(
        DiskMirrorStore(fs),
        lastKnownDate: restoredAt,
      );
      expect(view.contents.emergency, isTrue);
      expect(engine.readOnly, isFalse);
      // The tree and the objects are the same; dates are approximate
      // (the disk keeps none) and not below the restore time.
      Set<String> rows(SyncEngine e, String sql) => {
        for (final r in e.sql.select(sql)) r.values.toString(),
      };
      const tree =
          'SELECT node_id, parent_id, kind, name, object_id, trashed_at, '
          'purged FROM nodes';
      const objects = 'SELECT object_id, type, size, state FROM objects';
      expect(rows(engine, tree), rows(a.engine, tree));
      expect(rows(engine, objects), rows(a.engine, objects));
      expect(
        engine.sql.select(
          "SELECT 1 FROM nodes WHERE name = 'папка B' AND created_at >= ?",
          [restoredAt],
        ),
        hasLength(1),
      );
    });

    for (final restored in [true, false]) {
      test('the emergency map deletes nothing by the trash term: a file '
          '${restored ? 'restored later is live' : 'purged is in the bin'} '
          '(SYNC-12.2-b, SYNC-7.1-p, SYNC-5.3-e)', () async {
        // In the snapshot, so its date is a real one.
        final fs = await before(trashed: 'Фото/два.jpg');
        final f = a.stat('Фото/два.jpg', includeTrashed: true)!.nodeId;
        Future<void> run(Profile p, String type, Map<String, Object?> v) async {
          p.engine.enqueue([KnownOp(type, v)], nowMs: nowMs);
          await p.flush();
          await a.sync();
          await b.sync();
        }

        void days(int n) {
          channel.clock += n * day;
          nowMs = channel.clock * 1000;
        }

        Map<String, Object?> node(SyncEngine e) =>
            e.sql.one('SELECT * FROM nodes WHERE node_id = ?', [f])!;

        days(31);
        if (restored) {
          await run(a, 'setting.set', {
            'scope': 'profile',
            'key': 'trash_days',
            'value': 60,
          });
        }
        await run(b, 'node.purge', {'node_id': f, 'expired': true});
        expect(node(a.engine)['purged'], restored ? 0 : 2);
        if (restored) await run(a, 'node.untrash', {'node_id': f});
        // Nor does it revoke a share by its term.
        final share = crypto.randomBytes(16);
        await run(a, 'share.create', {
          'share_id': share,
          'kind': 'file',
          'live': false,
          'mfk': crypto.randomBytes(32),
          'password': false,
          'share_msg_ids': <int>[],
          'node_ids': <Uint8List>[],
          'expires_at': channel.clock - 10,
          'title': 'a.txt',
          'allow_save': false,
        });
        await run(b, 'share.revoke', {'share_id': share, 'expired': true});
        Object? revoked(SyncEngine e) =>
            e.sql.one('SELECT revoked_at FROM shares')!['revoked_at'];
        expect(revoked(a.engine), isNotNull);

        final mid =
            a.engine.sql.one('SELECT mirror_id FROM mirrors')!['mirror_id']!
                as Uint8List;
        await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
        fs.files.removeWhere(
          (k, _) => k.startsWith('meta/map/') || k.startsWith('meta/dates/'),
        );
        final (engine, _, _, view, _) = await restore(
          DiskMirrorStore(fs),
          lastKnownDate: channel.clock + 60 * day,
        );
        expect(view.contents.emergency, isTrue);
        expect(node(engine)['purged'], 0);
        expect(node(engine)['trashed_at'], restored ? isNull : isNotNull);
        expect(revoked(engine), isNull);
      });
    }

    test('the emergency map: a file restored after its purge by the term is '
        'live there too, and its next edit is no copy (SYNC-12.2-b, '
        'SYNC-5.3-r)', () async {
      final fs = await before(trashed: 'Фото/два.jpg');
      final n = a.stat('Фото/два.jpg', includeTrashed: true)!;
      Future<void> run(Profile p, String type, Map<String, Object?> v) async {
        p.engine.enqueue([KnownOp(type, v)], nowMs: nowMs);
        await p.flush();
        await a.sync();
        await b.sync();
      }

      channel.clock += 31 * day;
      nowMs = channel.clock * 1000;
      await run(b, 'node.purge', {'node_id': n.nodeId, 'expired': true});
      await run(a, 'node.untrash', {'node_id': n.nodeId});
      // In the bin again: only a file still deleted in the channel gives a
      // copy for an edit there.
      await run(a, 'node.trash', {'node_id': n.nodeId});
      await run(b, 'node.version', {
        'node_id': n.nodeId,
        'object_id': n.objectId,
        'base_object_id': n.objectId,
        'modified_at': 5,
      });
      List<Object?> files(SyncEngine e) => [
        for (final r in e.sql.select(
          'SELECT node_id, trashed_at, purged FROM nodes WHERE object_id = ?',
          [n.objectId],
        ))
          [hexOf(r['node_id']! as Uint8List), r['trashed_at'], r['purged']],
      ];
      expect(files(a.engine), [
        [hexOf(n.nodeId), null, 0],
      ]);
      final mid =
          a.engine.sql.one('SELECT mirror_id FROM mirrors')!['mirror_id']!
              as Uint8List;
      await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      fs.files.removeWhere(
        (k, _) => k.startsWith('meta/map/') || k.startsWith('meta/dates/'),
      );
      final (engine, _, _, view, _) = await restore(
        DiskMirrorStore(fs),
        lastKnownDate: channel.clock,
      );
      expect(view.contents.emergency, isTrue);
      expect(files(engine), files(a.engine));
    });

    test('the emergency map takes the newest snapshot by what it holds, '
        'not by the order of the files (SYNC-12.2-b)', () async {
      final fs = await before();
      final mid =
          a.engine.sql.one('SELECT mirror_id FROM mirrors')!['mirror_id']!
              as Uint8List;
      // Until the newest one is not the last by its random name.
      late String newest;
      for (var i = 0; ; i++) {
        a.mkdirs('ещё $i');
        await a.flush();
        await a.snapshotNow();
        final ids = [
          for (final r in a.engine.sql.select(
            'SELECT object_id FROM channel_snapshots GROUP BY object_id '
            'ORDER BY max(msg_id)',
          ))
            hexOf(r['object_id']! as Uint8List),
        ];
        newest = ids.last;
        if (ids.any((s) => s.compareTo(newest) > 0)) break;
      }
      await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
      fs.files.removeWhere(
        (k, _) => k.startsWith('meta/map/') || k.startsWith('meta/dates/'),
      );
      final (engine, _, _, view, _) = await restore(DiskMirrorStore(fs));
      expect(view.contents.emergency, isTrue);
      expect(hexOf(engine.sql.local('loaded_snapshot')! as Uint8List), newest);
    });

    for (final account in [false, true]) {
      test('the emergency map: a snapshot that cannot be read stops the '
          'restore and is not marked bad, a damaged one is skipped '
          '(${account ? 'second account' : 'disk'}; SYNC-12.2-b)', () async {
        final fs = await before();
        final mid =
            a.engine.sql.one('SELECT mirror_id FROM mirrors')!['mirror_id']!
                as Uint8List;
        a.mkdirs('ещё');
        await a.flush();
        await a.snapshotNow();
        await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
        fs.files.removeWhere(
          (k, _) => k.startsWith('meta/map/') || k.startsWith('meta/dates/'),
        );
        final snapshots = [
          for (final r in a.engine.sql.select(
            'SELECT object_id FROM channel_snapshots GROUP BY object_id '
            'ORDER BY max(msg_id)',
          ))
            hexOf(r['object_id']! as Uint8List),
        ];
        expect(snapshots, hasLength(2));
        final disk = _UnreadableFiles(fs);
        final copies = InMemoryChannelBackend(random: null, chatId: -1003);
        for (final m in channel.messages) {
          copies.post(
            m.text,
            fileName: m.fileName,
            caption: m.caption,
            bytes: channel.documents[m.id],
          );
        }
        bool isOf(int id, String object) =>
            copies.messages
                .firstWhere((m) => m.id == id)
                .fileName
                ?.contains(object) ??
            false;
        copies.onDownload = (id, bytes) =>
            disk.unreadable.any((o) => isOf(id, o))
            ? throw const NetworkError()
            : bytes;
        final MirrorStore store = account
            ? ChannelMirrorStore(mirror: copies)
            : DiskMirrorStore(disk);
        final (st, _) = await openMirrorStorage(
          crypto: crypto,
          store: store,
          password: password,
          keysService: fastKeys(),
        );
        final view = MirrorView(
          store,
          await readMirror(
            crypto: crypto,
            keys: st.keys,
            store: store,
            lastKnownDate: 0,
          ),
        );
        expect(view.contents.emergency, isTrue);
        final engine = SyncEngine(
          db: newDb(),
          crypto: crypto,
          keys: st.keys,
          storageId: st.storageId,
          deviceId: crypto.randomBytes(16),
          blockLoader: mirrorBlockLoader(crypto, view),
        );
        Future<RestoredState> run() =>
            restoreFromMirror(engine: engine, view: view, sqlite: sqlite3);
        for (final unread in [
          {snapshots.first}, // also when only the older one cannot be read
          {snapshots.last},
          snapshots.toSet(),
        ]) {
          disk.unreadable = unread;
          await expectLater(
            run(),
            throwsA(account ? isA<NetworkError>() : isA<_ReadError>()),
          );
          expect(engine.sql.local('bad_snapshots'), isNull);
          expect(engine.sql.local('loaded_snapshot'), isNull);
          expect(engine.appliedUpto, 0);
        }
        // The error passed: the same device goes on.
        disk.unreadable = {};
        expect(hexOf((await run()).snapshot!.objectId), snapshots.last);

        final part = fs.files.keys.singleWhere(
          (k) => k.contains(snapshots.last) && k.endsWith('.mnm'),
        );
        fs.files[part] = Uint8List(fs.files[part]!.length);
        copies.onDownload = (id, bytes) =>
            isOf(id, snapshots.last) ? Uint8List(bytes.length) : bytes;
        final (other, _, _, _, _) = await restore(store);
        expect(
          hexOf(other.sql.local('loaded_snapshot')! as Uint8List),
          snapshots.first,
        );
        expect(
          other.sql.select("SELECT 1 FROM nodes WHERE name = 'ещё'"),
          hasLength(1),
        );
      });
    }

    test('off the emergency path a read error of a snapshot is thrown '
        '(SYNC-6.4-a, SYNC-12.2-b)', () async {
      await before();
      final e = SyncEngine(
        db: newDb(),
        crypto: crypto,
        keys: s.keys,
        storageId: s.storageId,
        deviceId: crypto.randomBytes(16),
      );
      final snaps = SnapshotService(
        engine: e,
        channel: channel,
        sqlite: sqlite3,
      );
      a.mkdirs('ещё');
      await a.flush();
      await a.snapshotNow(); // the older one is readable
      channel.injectFailure(const NetworkError(), op: 'download');
      await expectLater(snaps.loadBest(), throwsA(isA<NetworkError>()));
      expect(await snaps.loadBest(), isNotNull);
    });

    test('by content, a snapshot of a later epoch is newer though it holds '
        'fewer records (SYNC-12.2-b)', () async {
      final fs = await before();
      final (engine, _, _, view, keysBin) = await restore(DiskMirrorStore(fs));
      final fresh = InMemoryChannelBackend(random: null, chatId: -1002);
      final switched = await ChannelSwitch(
        engine: engine,
        view: view,
        sqlite: sqlite3,
        newChannel: fresh,
        newChannelRef: 2,
        keysBin: keysBin,
        fromMirrorChannel: false,
        nowMs: () => nowMs,
      ).run();
      // The copies of the old epoch lie in the same channel.
      final old = a.engine.sql.select('SELECT msg_id FROM channel_snapshots');
      for (final r in old) {
        final id = r['msg_id']! as int;
        final m = channel.messages.firstWhere((m) => m.id == id);
        fresh.post(
          null,
          fileName: m.fileName,
          caption: m.caption,
          bytes: channel.documents[id],
        );
      }
      final e = SyncEngine(
        db: newDb(),
        crypto: crypto,
        keys: s.keys,
        storageId: s.storageId,
        deviceId: crypto.randomBytes(16),
      );
      final snaps = SnapshotService(engine: e, channel: fresh, sqlite: sqlite3);
      expect(await snaps.findSnapshots(scanAll: true), hasLength(2));
      final c = await snaps.loadBest(byContent: true);
      expect(hexOf(c!.objectId), hexOf(switched.snapshotObject));

      // The snapshot of the switch cannot be read: the records of the new
      // epoch do not follow the older one.
      final store = _DamagedStore(ChannelMirrorStore(mirror: fresh))
        ..unreadable = {hexOf(switched.snapshotObject)};
      await expectLater(restore(store), throwsA(isA<_ReadError>()));
      store.damaged = store.unreadable;
      store.unreadable = {};
      await expectLater(restore(store), throwsA(isA<MirrorHistoryMissing>()));
      store.damaged = {};
      final (again, _, _, _, _) = await restore(store);
      expect(again.channelEpoch, 1);
    });

    test('a history compaction in the new epoch took the record of the '
        'switch: a restore without its snapshot stops, with a snapshot of '
        'the old epoch left or without any, and also when the record of the '
        'switch is repeated after it (SYNC-12.2-c)', () async {
      final (engine, db, dev, view, keysBin) = await restore(
        DiskMirrorStore(await before()),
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
      final switchRecord = fresh.messages.lastWhere((m) => m.text != null).text;
      // The copies of the old epoch lie in the same channel.
      final old = <String>{};
      for (final r in a.engine.sql.select(
        'SELECT object_id, msg_id FROM channel_snapshots',
      )) {
        old.add(hexOf(r['object_id']! as Uint8List));
        final id = r['msg_id']! as int;
        final m = channel.messages.firstWhere((m) => m.id == id);
        fresh.post(
          null,
          fileName: m.fileName,
          caption: m.caption,
          bytes: channel.documents[id],
        );
      }
      final p = await open(
        'R',
        s,
        on: fresh,
        db: db,
        deviceId: dev,
        channelRef: 2,
      );
      await upload(p, 'new', 'new.bin', patternBytes(4000, 9));
      final dir = MemoryMirrorFileSystem();
      final copies = DiskMirrorStore(dir, source: fresh);
      final mid = await p.setMirror(kind: MirrorKinds.disk, enabled: true);
      await p.runMirror(mid, copies);
      final left = Map.of(dir.files)
        ..removeWhere((k, _) => !old.any(k.contains));
      expect(left, isNotEmpty);
      var started = false;
      for (var k = 0; k < 4 && !started; k++) {
        started = await p.compactNow();
      }
      expect(started, isTrue);
      await p.runMaintenance(unmeteredOrPc: true);
      expect((await p.runMirror(mid, copies)).removed, greaterThan(0));
      dir.files.removeWhere((k, _) => old.any(k.contains));
      final compacted = hexOf(
        (p.engine.sql.local('compact_snapshot')! as List)[1] as Uint8List,
      );

      final store = _DamagedStore(DiskMirrorStore(dir));
      for (final (withOld, repeated) in [
        (false, false),
        (true, false),
        (true, true),
      ]) {
        if (withOld) dir.files.addAll(left);
        if (repeated) {
          fresh.post(switchRecord); // needs no key
          await p.sync();
          await p.runMirror(mid, copies);
        }
        store
          ..damaged = {}
          ..unreadable = {};
        final (r, _, _, _, _) = await restore(store);
        expect(r.channelEpoch, 1);
        expect(
          r.sql.select('SELECT 1 FROM nodes WHERE kind = 2 AND purged = 0'),
          hasLength(4),
        );
        store.unreadable = {compacted};
        await expectLater(restore(store), throwsA(isA<_ReadError>()));
        store.unreadable = {};
        for (final lost in [
          {compacted},
          {compacted, ...old},
        ]) {
          store.damaged = lost;
          await expectLater(
            restore(store),
            throwsA(isA<MirrorHistoryMissing>()),
          );
        }
      }
    });

    for (final (which, onlyOld, early) in [
      ('all snapshots', false, false),
      ('only the first snapshot', true, false),
      (
        'only the first snapshot, made before the files went to the bin', //
        true, true,
      ),
    ]) {
      test('the emergency map after a purge by the term and a repack: the '
          'live file is in its new container ($which; '
          'SYNC-12.2-b, SYNC-7.3-d)', () async {
        s = await create();
        final a = await open('A', await join());
        final batch = a.newUploadBatch();
        for (var i = 0; i < 4; i++) {
          files['s$i'] = MemorySource(patternBytes(900 + i, 10 + i));
          a.putFile('s$i', 'Мелкие/$i.txt', batch: batch);
        }
        await a.runTransfers();
        await a.flush();
        final live = a.stat('Мелкие/0.txt')!.objectId!;
        final dead = [
          for (var i = 1; i < 4; i++) a.stat('Мелкие/$i.txt')!.objectId!,
        ];
        if (early) await a.snapshotNow();
        for (var i = 1; i < 4; i++) {
          a.trash('Мелкие/$i.txt');
        }
        await a.flush();
        if (!early) await a.snapshotNow();
        Set<String> snapshots() => {
          for (final r in a.engine.sql.select(
            'SELECT object_id FROM channel_snapshots',
          ))
            hexOf(r['object_id']! as Uint8List),
        };
        final first = snapshots().single;
        final mid = await a.setMirror(kind: MirrorKinds.disk, enabled: true);
        final fs = MemoryMirrorFileSystem();
        Future<void> mirror() =>
            a.runMirror(mid, DiskMirrorStore(fs, source: channel));
        await mirror();
        Map<String, Object?> obj(SyncEngine e, Uint8List id) => e.sql.one(
          'SELECT state, container FROM objects WHERE object_id = ?',
          [id],
        )!;
        final old = obj(a.engine, live)['container']! as Uint8List;
        // Purged, collected, repacked, the old container collected.
        for (var month = 0; month < 4; month++) {
          channel.clock += 31 * day;
          nowMs = channel.clock * 1000;
          channel.post(null);
          for (var k = 0; k < 3; k++) {
            await a.runMaintenance(unmeteredOrPc: true);
          }
          await mirror();
        }
        await mirror();
        final now = obj(a.engine, live)['container']! as Uint8List;
        expect(now, isNot(old));
        bool has(String hex) => fs.files.containsKey('objects/$hex/0.mnm');
        expect(
          (has(hexOf(old)), has(hexOf(now)), has(first)),
          (false, true, true),
        );
        if (onlyOld) {
          final others = snapshots()..remove(first);
          expect(others, isNotEmpty);
          fs.files.removeWhere(
            (k, _) => others.any((o) => k.startsWith('objects/$o/')),
          );
        }
        fs.files.removeWhere(
          (k, _) => k.startsWith('meta/map/') || k.startsWith('meta/dates/'),
        );
        final (engine, db, dev, view, keysBin) = await restore(
          DiskMirrorStore(fs),
          lastKnownDate: channel.clock,
        );
        expect(view.contents.emergency, isTrue);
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
        expect(obj(engine, live), {'state': 0, 'container': now});
        // The purged files: gone, or in the bin and known to have no bytes.
        for (final d in dead) {
          expect(obj(engine, d)['state'], onlyOld ? 4 : 3);
          expect(
            engine.sql.one('SELECT purged FROM nodes WHERE object_id = ?', [
              d,
            ])!['purged'],
            onlyOld ? 0 : 2,
          );
        }
        final rp = await open(
          'R',
          s,
          on: fresh,
          db: db,
          deviceId: dev,
          channelRef: 2,
        );
        expect(await fetch(rp, 'Мелкие/0.txt'), patternBytes(900, 10));
      });
    }

    test('other devices move without losing their operations; a file '
        'without its local source is reported; GC in the new epoch waits '
        'for 30 days and every active device', () async {
      final fs = await before();
      // After the mirror: accepted by the old channel only.
      a.mkdirs('после зеркала');
      await a.flush();
      await upload(a, 'late', 'Фото/позже.jpg', patternBytes(9000, 7));
      await upload(
        b,
        'lost',
        'Документы/без источника.txt',
        patternBytes(800, 8),
      );
      files.remove('lost');
      a.mkdirs('не отправлено'); // pending, never sent to the old channel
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
        s,
        on: fresh,
        db: db,
        deviceId: dev,
        channelRef: 2,
      );
      await rp.flush();
      expect(rp.stat('после зеркала'), isNull);

      // GC: R purges a file; 31 days later it is still not collected while
      // A and B have not been seen in the new epoch.
      rp.trash('Документы/три.txt');
      await rp.flush();
      rp.purge('Документы/три.txt');
      await rp.flush();
      fresh.clock += 31 * day;
      nowMs = fresh.clock * 1000;
      fresh.post(null);
      for (var run = 0; run < 2; run++) {
        // The second run follows R's own device.seen: A and B still block.
        expect(
          await rp.runMaintenance(unmeteredOrPc: true),
          isNot(contains('object.gc')),
        );
      }

      // SYNC-12.6-f: the list is known before the move, nothing written.
      final pending = b.engine.pendingOps().length;
      final hashB = b.engine.stateHash();
      final preview = await b.previewChannelMove(fresh);
      expect(preview.map((f) => f.name), ['без источника.txt']);
      expect(await a.previewChannelMove(fresh), isEmpty);
      expect(b.engine.stateHash(), hashB);
      expect(b.engine.pendingOps(), hasLength(pending));
      expect(b.engine.channelEpoch, 0);
      // A crash inside the move's transaction leaves nothing half done:
      // the re-uploads and the list are written with the new state.
      await expectLater(
        relocate(
          engine: b.engine,
          channel: fresh,
          sqlite: sqlite3,
          channelRef: 2,
          inTransaction: (_) => throw StateError('crash'),
        ),
        throwsStateError,
      );
      expect(b.engine.channelEpoch, 0);
      expect(b.engine.stateHash(), hashB);
      expect(b.engine.pendingOps(), hasLength(pending));

      // A and B move to the new channel (closing a profile closes its
      // client and wipes its keys).
      final ka = await join();
      final kb = await join();
      await host.closeProfile('A');
      await host.closeProfile('B');
      events.clear();
      final a2 = await open(
        'A',
        ka,
        on: fresh,
        db: dbA,
        deviceId: devA,
        channelRef: 2,
      );
      final b2 = await open(
        'B',
        kb,
        on: fresh,
        db: dbB,
        deviceId: devB,
        channelRef: 2,
      );
      await a2.flush();
      await b2.flush();
      await pumpEventQueue();
      final moved = events.whereType<ChannelMoved>().toList();
      expect(moved.map((e) => e.profile), containsAll(['A', 'B']));
      expect(moved.every((e) => e.epoch == 1), isTrue);
      final lost = moved.firstWhere((e) => e.profile == 'B').notMoved;
      expect(lost.single.name, 'без источника.txt');
      expect(moved.firstWhere((e) => e.profile == 'A').notMoved, isEmpty);
      await a2.runTransfers();
      await b2.runTransfers();
      await rp.sync();
      expect(rp.stat('после зеркала'), isNotNull);
      expect(rp.stat('не отправлено'), isNotNull);
      expect(await fetch(rp, 'Фото/позже.jpg'), patternBytes(9000, 7));
      expect(rp.stat('Документы/без источника.txt'), isNull);
      expect(
        rp.engine.sql.select('SELECT 1 FROM seq_gaps'),
        isEmpty,
        reason: 're-sent operations leave no sequence gaps',
      );

      // Every active device was seen in the new epoch: GC goes on.
      await a2.runMaintenance(unmeteredOrPc: true);
      await b2.runMaintenance(unmeteredOrPc: true);
      fresh.post(null);
      expect(
        await rp.runMaintenance(unmeteredOrPc: true),
        contains('object.gc'),
      );
      await a2.sync();
      await b2.sync();
      expect(a2.engine.stateHash(), rp.engine.stateHash());
      expect(b2.engine.stateHash(), rp.engine.stateHash());
    });

    test('the epoch guard (SYNC-12.6-a): a moved device does not go back; '
        'a lower-epoch snapshot is never loaded', () async {
      final fs = await before();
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
      final ka = await join();
      final ka3 = await join();
      await host.closeProfile('A');
      final a2 = await open(
        'A',
        ka,
        on: fresh,
        db: dbA,
        deviceId: devA,
        channelRef: 2,
      );
      await a2.flush();
      await host.closeProfile('A');
      // Pointed at the old channel again: nothing is read or written.
      final oldChannel = channel.reopen();
      final old = oldChannel.messages.length;
      events.clear();
      final a3 = await open(
        'A',
        ka3,
        on: oldChannel,
        db: dbA,
        deviceId: devA,
        channelRef: 1,
      );
      a3.mkdirs('в старый канал');
      await a3.flush();
      await pumpEventQueue();
      expect(oldChannel.messages.length, old);
      expect(events.whereType<ChannelOutdated>(), isNotEmpty);
      expect(await a3.runMaintenance(unmeteredOrPc: true), isEmpty);

      // A device that knows epoch 1 skips the snapshots of epoch 0.
      final e = SyncEngine(
        db: newDb(),
        crypto: crypto,
        keys: s.keys,
        storageId: s.storageId,
        deviceId: crypto.randomBytes(16),
      );
      e.noteKnownEpoch(1);
      expect(e.behindEpoch, isTrue);
      e.enqueue([
        KnownOp('node.trash', {'node_id': crypto.randomBytes(16)}),
      ], nowMs: nowMs);
      expect(e.nextOutgoing(caughtUp: true, nowMs: nowMs), isNull);
      final snaps = SnapshotService(
        engine: e,
        channel: oldChannel,
        sqlite: sqlite3,
      );
      expect(await snaps.loadBest(scanAll: true), isNull);
    });
  });

  // =================================================== GC inside the mirror

  test(
    'mirror.seen only after a run that caught up and removed all it '
    'may: a rotation never completes on a partial run (SYNC-12.1-c)',
    () async {
      final s = await create();
      final a = await open('A', s);
      await upload(a, 'f', 'f.bin', patternBytes(3000, 1));
      for (var i = 0; i < StorageChannel.batch + 20; i++) {
        channel.post(null); // more than one block of messages
      }
      final mid = await a.setMirror(kind: MirrorKinds.disk, enabled: true);
      final fs = MemoryMirrorFileSystem();
      final part = await a.runMirror(
        mid,
        DiskMirrorStore(fs, source: channel),
        forceSeen: true,
        maxBlocks: 1,
      );
      expect(part.caughtUp, isFalse);
      expect(
        count(a, 'SELECT 1 FROM mirrors WHERE seen_upto_msg IS NOT NULL'),
        0,
      );
      final full = await a.runMirror(
        mid,
        DiskMirrorStore(fs, source: channel),
        forceSeen: true,
      );
      expect(full.caughtUp, isTrue);
      expect(
        count(a, 'SELECT 1 FROM mirrors WHERE seen_upto_msg IS NOT NULL'),
        1,
      );
    },
  );

  test('the mirror removes what the channel collected: parts of collected '
      'objects and the journal before the history start; keys.bin, the '
      'notice and the map stay (SYNC-12.1-b)', () async {
    final s = await create();
    final a = await open('A', s);
    await upload(a, 'x', 'Старое/x.bin', patternBytes(5000, 1));
    await upload(a, 'y', 'Новое/y.bin', patternBytes(6000, 2));
    await a.snapshotNow(); // an older snapshot: removed after compaction
    final oldSnap = hexOf(
      a.engine.sql.one('SELECT object_id FROM channel_snapshots')!['object_id']!
          as Uint8List,
    );
    final mid = await a.setMirror(kind: MirrorKinds.disk, enabled: true);
    final fs = MemoryMirrorFileSystem();
    await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
    expect(fs.files.containsKey('objects/$oldSnap/0.mnm'), isTrue);
    final gone = hexOf(a.stat('Старое/x.bin')!.objectId!);
    final kept = hexOf(a.stat('Новое/y.bin')!.objectId!);
    expect(fs.files.containsKey('objects/$gone/0.mnm'), isTrue);

    a.trash('Старое/x.bin');
    await a.flush();
    a.purge('Старое/x.bin');
    await a.flush();
    channel.clock += 31 * day;
    nowMs = channel.clock * 1000;
    channel.post(null);
    await a.runMaintenance(unmeteredOrPc: true); // device.seen first
    expect(await a.runMaintenance(unmeteredOrPc: true), contains('object.gc'));
    // Before the copy reaches object.gc nothing is removed.
    expect(fs.files.containsKey('objects/$gone/0.mnm'), isTrue);

    // «Сжать историю»: S, then history.compact.
    var started = false;
    for (var k = 0; k < 3 && !started; k++) {
      started = await a.compactNow(); // the first asks for a checkpoint
    }
    expect(started, isTrue);
    await a.runMaintenance(unmeteredOrPc: true); // device.seen, finish
    final start = a.engine.sql.meta('history_start_msg') as int?;
    expect(start, isNotNull);

    final run = await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
    expect(run.caughtUp, isTrue);
    expect(run.removed, greaterThan(0));
    expect(run.removeFailed, 0);
    expect(fs.files.keys.where((k) => k.startsWith('objects/$gone/')), isEmpty);
    expect(fs.files.containsKey('objects/$kept/0.mnm'), isTrue);
    for (final k in fs.files.keys.where((k) => k.startsWith('journal/'))) {
      final id = int.parse(k.substring(8, k.length - 4));
      expect(id, greaterThanOrEqualTo(start!), reason: k);
    }
    // The older snapshot went although compaction emptied the channel
    // tables (the type is kept in the map table); S stays.
    expect(
      fs.files.keys.where((k) => k.startsWith('objects/$oldSnap/')),
      isEmpty,
    );
    final sHex = hexOf(
      (a.engine.sql.local('compact_snapshot')! as List)[1] as Uint8List,
    );
    expect(fs.files.containsKey('objects/$sHex/0.mnm'), isTrue);
    // A restore from the pruned mirror gives the same state (one more run
    // copies the last mirror.seen).
    await a.runMirror(mid, DiskMirrorStore(fs, source: channel));
    final store = DiskMirrorStore(fs);
    final (st, _) = await openMirrorStorage(
      crypto: crypto,
      store: store,
      password: password,
      keysService: fastKeys(),
    );
    final view = MirrorView(
      store,
      await readMirror(crypto: crypto, keys: st.keys, store: store),
    );
    expect(view.contents.emergency, isFalse);
    final r = SyncEngine(
      db: newDb(),
      crypto: crypto,
      keys: st.keys,
      storageId: st.storageId,
      deviceId: crypto.randomBytes(16),
      blockLoader: mirrorBlockLoader(crypto, view),
    );
    await restoreFromMirror(engine: r, view: view, sqlite: sqlite3);
    expect(r.stateHash(), a.engine.stateHash());
    r.dispose();
    expect(fs.files.keys.where((k) => k.endsWith('-keys.bin')), isNotEmpty);
    expect(fs.files.keys.where((k) => k.endsWith('.txt')), isNotEmpty);
    expect(fs.files.keys.where((k) => k.startsWith('meta/map/')), isNotEmpty);
    expect(
      count(a, 'SELECT 1 FROM mirror_entries WHERE removed = 1'),
      greaterThan(0),
    );
  });

  for (final (kind, rotated, repeated, again) in [
    for (final kind in [MirrorKinds.disk, MirrorKinds.account]) ...[
      (kind, false, false, false),
      (kind, true, false, false),
      (kind, true, true, false),
      (kind, true, true, true),
    ],
  ]) {
    test('a restore after a history compaction: when its snapshot '
        'cannot be read, an older one left in the mirror is not enough '
        '(${kind == MirrorKinds.disk ? 'disk' : 'second account'}'
        '${rotated ? ', the master key was changed before it' : ''}'
        '${repeated ? ', its keys.rotate repeated after it' : ''}'
        '${again ? ', then the key changed once more' : ''}; '
        'SYNC-12.2-c, SYNC-7.4-c)', () async {
      // The copies in a mirror channel have smaller ids than the originals.
      channel.lastId += 1000;
      final created = await create();
      final a = await open(
        'A',
        created,
        loginKeys: AcceptedKeys(hash: created.keysHash, keyVersion: 1),
      );
      await upload(a, 'x', 'x.bin', patternBytes(5000, 1));
      await a.snapshotNow();
      final older = hexOf(
        a.engine.sql.one(
              'SELECT object_id FROM channel_snapshots',
            )!['object_id']!
            as Uint8List,
      );
      final fs = MemoryMirrorFileSystem();
      final mirror = InMemoryChannelBackend(random: null, chatId: -1003);
      channel.peers[mirror.chatId] = mirror;
      final disk = kind == MirrorKinds.disk;
      final mid = await a.setMirror(
        kind: kind,
        enabled: true,
        target: disk ? null : cborEncode({'chat': mirror.chatId}),
      );
      final MirrorStore copies = disk
          ? DiskMirrorStore(fs, source: channel)
          : ChannelMirrorStore(
              mirror: mirror,
              source: channel,
              mirrorChatId: mirror.chatId,
            );
      await a.runMirror(mid, copies);
      final files = Map.of(fs.files)..removeWhere((k, _) => !k.contains(older));
      final posts = [
        for (final m in mirror.messages)
          if (m.fileName?.contains(older) ?? false)
            (m.fileName, m.caption, mirror.documents[m.id]),
      ];
      expect(disk ? files : posts, isNotEmpty);
      String? rotation;
      if (rotated) {
        final from = channel.lastId;
        await a.rotate(password, keysService: fastKeys());
        await a.flush();
        expect(a.engine.keyVersion, 2);
        rotation = channel.messages
            .firstWhere(
              (m) =>
                  m.id > from &&
                  (m.text?.startsWith(EnvelopeFormat.journalPrefix) ?? false),
            )
            .text;
      }
      await upload(a, 'z', 'z.bin', patternBytes(7000, 3));
      a.purge('x.bin');
      await a.flush();
      var started = false;
      for (var k = 0; k < 3 && !started; k++) {
        started = await a.compactNow(); // the first asks for a checkpoint
      }
      expect(started, isTrue);
      await a.runMaintenance(unmeteredOrPc: true); // device.seen, finish
      if (repeated) {
        channel.post(rotation); // needs no key
        await a.sync();
      }
      if (again) {
        await a.rotate(password, keysService: fastKeys());
        await a.flush();
        expect(a.engine.keyVersion, 3);
        await upload(a, 'w', 'w.bin', patternBytes(6000, 4));
      }
      expect((await a.runMirror(mid, copies)).removed, greaterThan(0));
      // The removal of the older snapshot did not get through.
      fs.files.addAll(files);
      for (final (name, caption, bytes) in posts) {
        mirror.post(null, fileName: name, caption: caption, bytes: bytes);
      }
      final compacted = hexOf(
        (a.engine.sql.local('compact_snapshot')! as List)[1] as Uint8List,
      );

      final store = _DamagedStore(copies);
      Future<(SyncEngine, RestoredState)> restore() async {
        final (st, _) = await openMirrorStorage(
          crypto: crypto,
          store: store,
          password: password,
          keysService: fastKeys(),
        );
        final view = MirrorView(
          store,
          await readMirror(
            crypto: crypto,
            keys: st.keys,
            store: store,
            lastKnownDate: channel.clock,
          ),
        );
        expect(view.contents.emergency, !store.map);
        final r = SyncEngine(
          db: newDb(),
          crypto: crypto,
          keys: st.keys,
          storageId: st.storageId,
          deviceId: crypto.randomBytes(16),
          blockLoader: mirrorBlockLoader(crypto, view),
        );
        final state = await restoreFromMirror(
          engine: r,
          view: view,
          sqlite: sqlite3,
        );
        return (r, state);
      }

      List<Object?> names(SyncEngine r) => [
        for (final n in r.sql.select(
          'SELECT name FROM nodes WHERE kind = 2 AND purged = 0',
        ))
          n['name'],
      ];

      for (final map in [true, false]) {
        store.map = map;
        final (r, state) = await restore();
        expect(names(r), unorderedEquals(['z.bin', if (again) 'w.bin']));
        expect(state.newerKeyMissing, isFalse);
        // Damaged for good; then without any snapshot at all.
        for (final lost in [
          {compacted},
          {compacted, older},
        ]) {
          store.damaged = lost;
          await expectLater(
            restore(),
            throwsA(
              anyOf(
                isA<MirrorHistoryMissing>(),
                // With the map the checkpoints may tell first.
                map ? isA<MirrorRestoreFailed>() : isA<MirrorHistoryMissing>(),
              ),
            ),
          );
        }
        store
          ..damaged = {}
          ..unreadable = {compacted};
        await expectLater(restore(), throwsA(isA<_ReadError>()));
        store.unreadable = {};
      }
      // On the emergency map any unreadable snapshot stops it.
      store.unreadable = {older};
      await expectLater(restore(), throwsA(isA<_ReadError>()));
      store.unreadable = {};
      if (!rotated || !disk || repeated) return;
      // The new keys.bin is lost: the records after the older snapshot cannot
      // be checked. They do not stop the restore, but it tells.
      final keys = fs.files.keys.where((k) => k.endsWith('keys.bin')).toList();
      expect(keys, hasLength(2));
      fs.files.remove((keys..sort()).last);
      var (r, state) = await restore();
      expect(names(r), ['x.bin']);
      expect(state.newerKeyMissing, isTrue);
      // Then only the snapshots tell.
      fs.files.removeWhere(
        (k, v) =>
            k.startsWith('journal/') &&
            journalKeyVersionOf(utf8.decode(v)) == 2,
      );
      (r, state) = await restore();
      expect(state.newerKeyMissing, isTrue);
    });
  }

  // ========================================================= second account

  test(
    'a second account (SYNC-12.4-b, SYNC-12.6-c): copies go by send_copy; '
    'the switch writes nothing until the old account is removed from the '
    'administrators, then uploads no part; a joining device takes S\'',
    () async {
      final s = await create();
      final a = await open('A', s);
      final content = {
        'Фото/большое.jpg': patternBytes(2 * 1024 * 1024 + 9, 4),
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
      // Copies as is: the same bytes and captions.
      for (final m in channel.messages.where((m) => m.fileName != null)) {
        final copy = mirror.messages.where(
          (c) =>
              c.fileName == m.fileName &&
              c.caption == m.caption &&
              _same(mirror.documents[c.id]!, channel.documents[m.id]!),
        );
        expect(copy, isNotEmpty, reason: m.fileName);
      }

      // The main account is lost; the second one restores.
      final store = ChannelMirrorStore(mirror: mirror);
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
      expect(view.contents.emergency, isFalse);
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
      expect(engine.stateHash(), a.engine.stateHash());

      ChannelSwitch sw({required bool removed}) => ChannelSwitch(
        engine: engine,
        view: view,
        sqlite: sqlite3,
        newChannel: mirror,
        newChannelRef: 3,
        keysBin: keysBin,
        fromMirrorChannel: true,
        oldAdminRemoved: removed,
        nowMs: () => nowMs,
      );
      final before = mirror.messages.length;
      await expectLater(
        sw(removed: false).run(),
        throwsA(isA<OldAdminNotRemoved>()),
      );
      expect(mirror.messages.length, before, reason: 'nothing written');
      expect(engine.channelEpoch, 0);
      final r = await sw(removed: true).run();
      expect(r.epoch, 1);
      expect(r.uploadedParts, 0, reason: 'the copies are the parts');
      expect(r.outsideMirror, 0);

      final rp = await open(
        'R',
        st,
        on: mirror,
        db: db,
        deviceId: dev,
        channelRef: 3,
      );
      await rp.flush();
      final d = await open('D', await join(mirror), on: mirror, channelRef: 3);
      await d.flush();
      await rp.sync();
      expect(d.engine.channelEpoch, 1);
      expect(d.engine.stateHash(), rp.engine.stateHash());
      for (final e in content.entries) {
        expect(await fetch(d, e.key), e.value, reason: e.key);
      }
    },
  );
}

int indexOf(List<int> hay, List<int> needle) {
  outer:
  for (var i = 0; i + needle.length <= hay.length; i++) {
    for (var j = 0; j < needle.length; j++) {
      if (hay[i + j] != needle[j]) continue outer;
    }
    return i;
  }
  return -1;
}

bool _same(List<int> x, List<int> y) {
  if (x.length != y.length) return false;
  for (var i = 0; i < x.length; i++) {
    if (x[i] != y[i]) return false;
  }
  return true;
}

/// A new channel whose uploads fail after [failAfter] parts (a crash in
/// the middle of a restore).
class _FailingParts extends InMemoryChannelBackend {
  _FailingParts({required this.failAfter}) : super(random: null, chatId: -1003);
  int failAfter;
  var _sent = 0;

  @override
  Future<SentMessage> sendPart(
    String fileName,
    int length,
    Stream<List<int>> bytes, {
    required Future<String> Function() caption,
  }) {
    if (_sent++ >= failAfter) throw const NetworkError('connection lost');
    return super.sendPart(fileName, length, bytes, caption: caption);
  }
}

/// [store], with its map lost unless [map]; the objects [unreadable] cannot be read, the
/// bytes of the [damaged] ones are wrong.
final class _DamagedStore implements MirrorStore {
  _DamagedStore(this.store);
  final MirrorStore store;
  Set<String> unreadable = {}, damaged = {};
  var map = false;

  @override
  Future<List<(String, String, Future<Uint8List> Function())>>
  mapParts() async => map ? store.mapParts() : const [];

  @override
  Future<Uint8List> bytes(Object loc) async {
    if (unreadable.contains(_objects[loc])) throw const _ReadError();
    final b = await store.bytes(loc);
    return damaged.contains(_objects[loc]) ? Uint8List(b.length) : b;
  }

  final _objects = <Object, String?>{};

  @override
  Future<List<MirrorCopy>> enumerate() async {
    final copies = await store.enumerate();
    for (final c in copies) {
      _objects[c.loc] = parsePartFileName(c.fileName)?.$1;
    }
    return copies;
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// The mirror folder [fs], where the objects [unreadable] cannot be read.
final class _UnreadableFiles implements MirrorFileSystem {
  _UnreadableFiles(this.fs);
  final MirrorFileSystem fs;
  Set<String> unreadable = {};

  @override
  Future<Uint8List> read(String path) async =>
      path.endsWith('.mnm') && unreadable.any(path.contains)
      ? throw const _ReadError()
      : fs.read(path);

  @override
  Future<List<String>> list(String dir) => fs.list(dir);
  @override
  Future<int> length(String path) => fs.length(path);

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

final class _ReadError implements Exception {
  const _ReadError();
}
