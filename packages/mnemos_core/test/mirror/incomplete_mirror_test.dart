// SYNC-12.2-c: a restore from a mirror that lost something, or whose disk
// went away, ends with an error or gives the last state, never an older or
// an empty one in silence (findings B10 and M12 of PR #156).
import 'dart:convert';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';

void main() {
  setUpAll(initCrypto);

  final password = pw('correct horse battery');
  final files = <String, LocalSource>{};
  late _Channel channel;
  late _Channel copies;
  late CoreHost host;
  late Profile a;
  late MemoryMirrorFileSystem fs;
  late Uint8List onDisk, inAccount;
  late String older, compacted;
  var told = false;

  /// What a restore gave: file names with the state of their objects, parts
  /// uploaded (z, q and x, not collected yet) and objects missing.
  const whole = (names: {'z.bin': 0, 'q.bin': 0}, uploaded: 3, outside: 0);

  Future<void> upload(String name, int seed) async {
    files[name] = MemorySource(patternBytes(3000 + seed, seed));
    a.putFile(name, name);
    expect(await a.runTransfers(), 1);
  }

  Future<void> mirrorNow() async {
    await a.runMirror(onDisk, DiskMirrorStore(fs, source: channel));
  }

  Future<void> mirrorAccount() async {
    await a.runMirror(
      inAccount,
      ChannelMirrorStore(
        mirror: copies,
        source: channel,
        mirrorChatId: copies.chatId,
      ),
    );
  }

  /// Opens a new device of [s] in the storage channel.
  Future<Profile> openDevice(String id, OpenedStorage s) => host.openProfile(
    ProfileConfig(
      id: id,
      db: sqlite3.openInMemory(),
      sqlite: sqlite3,
      backend: channel,
      keys: s.keys,
      storageId: s.storageId,
      deviceId: crypto.randomBytes(16),
      deviceName: id,
      sources: (k) => files[k],
      sinks: (k, {required resumeAt}) async => MemorySink(),
      batchDelay: Duration.zero,
      loginKeys: AcceptedKeys(hash: s.keysHash, keyVersion: 1),
    ),
  );

  /// The mirror of the finding: x.bin, a snapshot, the key changed, x.bin
  /// deleted for good, z.bin, the history compacted (the older snapshot is
  /// still in the mirror), q.bin. On disk and in a second account.
  setUp(() async {
    channel = _Channel();
    copies = _Channel(chatId: -1003);
    channel.peers[copies.chatId] = copies;
    final nowMs = channel.clock * 1000;
    host = CoreHost(crypto: crypto, nowMs: () => nowMs, sleep: (_) async {});
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      password: password,
      keysService: fastKeys(),
    );
    a = await openDevice('A', s);
    addTearDown(host.dispose);
    await upload('x.bin', 1);
    await a.snapshotNow();
    older = hexOf(
      a.engine.sql.one('SELECT object_id FROM channel_snapshots')!['object_id']!
          as Uint8List,
    );
    fs = MemoryMirrorFileSystem();
    onDisk = await a.setMirror(kind: MirrorKinds.disk, enabled: true);
    await mirrorNow();
    final left = Map.of(fs.files)..removeWhere((k, _) => !k.contains(older));
    expect(left, isNotEmpty);
    await a.rotate(password, keysService: fastKeys());
    await a.flush();
    await upload('z.bin', 2);
    a.purge('x.bin');
    await a.flush();
    var started = false;
    for (var k = 0; k < 3 && !started; k++) {
      started = await a.compactNow();
    }
    expect(started, isTrue);
    await a.runMaintenance(unmeteredOrPc: true);
    await mirrorNow();
    fs.files.addAll(left);
    compacted = hexOf(
      (a.engine.sql.local('compact_snapshot')! as List)[1] as Uint8List,
    );
    await upload('q.bin', 3);
    await a.flush();
    await mirrorNow();
    inAccount = await a.setMirror(
      kind: MirrorKinds.account,
      enabled: true,
      target: cborEncode({'chat': copies.chatId}),
    );
    await mirrorAccount();
  });

  /// Restores from [store] and moves to a new channel, as `mnemos_cli`
  /// does. An error of the first step leaves the new channel empty; so does a
  /// warning ([told]) the user does not confirm. [missing]: whether it is to
  /// be given.
  Future<({Map<String, int> names, int uploaded, int outside})> restore(
    MirrorStore store, {
    bool? emergency,
    bool? missing = false,
    InMemoryChannelBackend? into,
  }) async {
    final fresh = into ?? InMemoryChannelBackend(random: null, chatId: -1002);
    final db = sqlite3.openInMemory();
    SyncEngine? engine;
    var switching = false;
    try {
      final (st, keysBin) = await openMirrorStorage(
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
      if (emergency != null) expect(contents.emergency, emergency);
      final view = MirrorView(store, contents);
      engine = SyncEngine(
        db: db,
        crypto: crypto,
        keys: st.keys,
        storageId: st.storageId,
        deviceId: crypto.randomBytes(16),
        blockLoader: mirrorBlockLoader(crypto, view),
      );
      final restored = await restoreFromMirror(
        engine: engine,
        view: view,
        sqlite: sqlite3,
      );
      expect(restored.newerKeyMissing, isFalse);
      told = restored.recordsMissing;
      expect(restored.mayBeOlder, told);
      if (missing != null) expect(told, missing);
      if (into == null) expect(fresh.messages, isEmpty);
      switching = true;
      final r = await ChannelSwitch(
        engine: engine,
        view: view,
        sqlite: sqlite3,
        newChannel: fresh,
        newChannelRef: 2,
        keysBin: keysBin,
        fromMirrorChannel: false,
      ).run();
      return (
        names: {
          for (final n in engine.sql.select(
            'SELECT n.name, o.state FROM nodes n JOIN objects o ON '
            'o.object_id = n.object_id WHERE n.purged = 0',
          ))
            n['name']! as String: n['state']! as int,
        },
        uploaded: r.uploadedParts,
        outside: r.outsideMirror,
      );
    } finally {
      if (!switching && into == null) expect(fresh.messages, isEmpty);
      engine?.dispose();
      db.close();
    }
  }

  void same(({Map<String, int> names, int uploaded, int outside}) r) {
    expect(r.names, whole.names);
    expect((r.uploaded, r.outside), (whole.uploaded, whole.outside));
  }

  Future<void> loseMapOf(_Channel mirror) => mirror.deleteMessages([
    for (final m in mirror.messages)
      if (openPartCaption(
            crypto: crypto,
            keys: a.engine.keys,
            entry: ChannelEntry(
              id: m.id,
              date: m.date,
              fileName: m.fileName,
              caption: m.caption,
            ),
          )?.caption.type ==
          ObjectType.mirrorMap)
        m.id,
  ]);

  void loseMap() => fs.files.removeWhere((k, _) => k.startsWith('meta/map/'));

  /// Files of the last map batch.
  Future<List<String>> lastBatch() async {
    final (st, _) = await openMirrorStorage(
      crypto: crypto,
      store: DiskMirrorStore(fs),
      password: password,
      keysService: fastKeys(),
    );
    var last = -1;
    var out = <String>[];
    for (final p in await DiskMirrorStore(fs).mapParts()) {
      final b = await openMapObject(crypto: crypto, keys: st.keys, parts: [p]);
      if (b!.n > last) {
        last = b.n;
        final dir = parsePartFileName(p.$1)!.$1;
        out = [
          for (final k in fs.files.keys)
            if (k.contains(dir)) k,
        ];
      }
    }
    expect(last, greaterThan(0));
    return out;
  }

  String lastRecord() =>
      (fs.files.keys.where((k) => k.startsWith('journal/')).toList()..sort(
            (x, y) => x.length != y.length
                ? x.length.compareTo(y.length)
                : x.compareTo(y),
          ))
          .last;

  for (final lost in [false, true]) {
    final map = lost ? 'the map lost' : 'an intact map';

    test('the drive goes away after the N-th access: an error or the last '
        'state, whatever N is ($map; SYNC-12.2-c)', () async {
      if (lost) loseMap();
      final counting = _Drive(fs);
      same(await restore(DiskMirrorStore(counting), emergency: lost));
      expect(counting.used, greaterThan(20));
      for (var n = 0; n < counting.used; n++) {
        final drive = _Drive(fs)..left = n;
        try {
          same(await restore(DiskMirrorStore(drive)));
        } on TestFailure {
          fail('after access $n: not the last state');
        } on Object {
          // An error is what the user must see.
        }
      }
    });

    test('a listed file the disk calls missing is read all the same, or it '
        'is an error ($map; SYNC-12.2-c)', () async {
      final batch = await lastBatch();
      if (lost) loseMap();
      final paths = [
        for (final k in fs.files.keys)
          if (k.startsWith('objects/')) k,
        lastRecord(),
        if (!lost) ...batch,
      ];
      for (final o in [older, compacted]) {
        expect(paths, contains('objects/$o/0.mnm.cap'));
      }
      for (final p in paths) {
        same(await restore(DiskMirrorStore(_Drive(fs)..denied = p)));
        // Gone right after it was listed.
        await expectLater(
          restore(DiskMirrorStore(_Drive(fs)..gone = p)),
          p.contains(older) && !p.endsWith('.cap') && !lost
              ? completes // an older snapshot nobody needs
              : throwsA(isNot(isA<TestFailure>())),
          reason: p,
        );
      }
    });

    test('a part that really is not in the mirror gives state 4, not an '
        'error ($map; SYNC-12.1-d, SYNC-12.2-c)', () async {
      if (lost) loseMap();
      final z = hexOf(a.stat('z.bin')!.objectId!);
      final saved = Map.of(fs.files);
      for (final gone in ['0.mnm', '0.mnm.cap']) {
        fs.files
          ..clear()
          ..addAll(saved)
          ..remove('objects/$z/$gone');
        final r = await restore(DiskMirrorStore(fs), emergency: lost);
        expect(r.names, {'z.bin': 4, 'q.bin': 0});
        expect((r.uploaded, r.outside), (2, 1));
      }
    });
  }

  test('the last map batch is lost for good: the state is the last one, on '
      'the emergency map (disk; SYNC-12.2-c)', () async {
    final batch = await lastBatch();
    final saved = Map.of(fs.files);
    for (final p in batch) {
      fs.files
        ..clear()
        ..addAll(saved)
        ..remove(p);
      same(await restore(DiskMirrorStore(fs), emergency: true));
    }
  });

  test('the same in a second account; copies left before the end by an '
      'interrupted run do not matter (SYNC-12.2-c)', () async {
    final store = ChannelMirrorStore(mirror: copies);
    same(await restore(store, emergency: false));
    copies.post(
      copies.messages
          .lastWhere(
            (m) => m.text?.startsWith(EnvelopeFormat.journalPrefix) ?? false,
          )
          .text,
    );
    await upload('r.bin', 5);
    await a.flush();
    await mirrorAccount();
    final names = {...whole.names, 'r.bin': 0};
    expect((await restore(store, emergency: false)).names, names);
    final batch = copies.messages.last;
    expect(parsePartFileName(batch.fileName), isNotNull);
    await copies.deleteMessages([batch.id]);
    expect((await restore(store, emergency: true)).names, names);
  });

  List<String> records() =>
      [
        for (final k in fs.files.keys)
          if (k.startsWith('journal/')) k,
      ]..sort(
        (x, y) => x.length != y.length
            ? x.length.compareTo(y.length)
            : x.compareTo(y),
      );

  /// Ways to spoil a file; null removes it.
  final spoiled = <String, Uint8List? Function(Uint8List)>{
    'removed': (_) => null,
    'emptied': (_) => Uint8List(0),
    'cut in half': (b) => Uint8List.sublistView(b, 0, b.length ~/ 2),
    'changed': (b) => Uint8List.fromList(b)..[b.length ~/ 2] ^= 1,
  };

  void spoil(String path, Uint8List? Function(Uint8List) how) {
    final bytes = how(fs.files[path]!);
    bytes == null ? fs.files.remove(path) : fs.files[path] = bytes;
  }

  for (final lost in [false, true]) {
    for (final MapEntry(key: name, value: how) in spoiled.entries) {
      test(
        'a journal record $name: the user is told, whichever it is '
        '(${lost ? 'the map lost' : 'an intact map'}; SYNC-12.2-c)',
        () async {
          await upload('r.bin', 5);
          await upload('s.bin', 6);
          await a.flush();
          await mirrorNow();
          if (lost) loseMap();
          final all = {...whole.names, 'r.bin': 0, 's.bin': 0};
          expect(
            (await restore(DiskMirrorStore(fs), emergency: lost)).names,
            all,
          );
          final upto = a.engine.sql.metaInt('history_start_msg', 0);
          final later = [
            for (final r in records())
              if (int.parse(r.substring(8, r.length - 4)) > upto) r,
          ];
          expect(later.length, greaterThan(4));
          final saved = Map.of(fs.files);
          var fewer = 0;
          for (final r in later) {
            fs.files
              ..clear()
              ..addAll(saved);
            spoil(r, how);
            // Nothing is left of the last record without the map.
            final unseen = lost && name == 'removed' && r == later.last;
            final got = await restore(
              DiskMirrorStore(fs),
              emergency: lost,
              missing: !unseen,
            );
            if (got.names.length < all.length) fewer++;
          }
          expect(fewer, greaterThanOrEqualTo(3));
        },
      );
    }
  }

  test('records the snapshot holds are not needed (SYNC-12.2-c)', () async {
    final first = records().first;
    expect(
      int.parse(first.substring(8, first.length - 4)),
      lessThanOrEqualTo(a.engine.sql.metaInt('history_start_msg', 0)),
    );
    for (final emergency in [false, true]) {
      if (emergency) loseMap();
      fs.files[first] = Uint8List(0);
      same(await restore(DiskMirrorStore(fs), emergency: emergency));
    }
  });

  test('a record lost before a checkpoint, and the snapshot of that '
      'checkpoint damaged: the rest is restored, the user is told; a later '
      'snapshot that holds the record is enough (SYNC-12.2-c)', () async {
    await upload('r.bin', 5);
    final gone = 'journal/${channel.messages.last.id}.mnj';
    await a.flush();
    await a.snapshotNow();
    await a.flush();
    final snapshot = a.engine.sql.select(
      'SELECT object_id FROM channel_snapshots',
    );
    await upload('s.bin', 6);
    await a.flush();
    await mirrorNow();
    fs.files.remove(gone);
    final names = {...whole.names, 'r.bin': 0, 's.bin': 0};
    expect((await restore(DiskMirrorStore(fs))).names, names);
    for (final r in snapshot) {
      final hex = hexOf(r['object_id']! as Uint8List);
      if (hex == compacted || hex == older) continue;
      fs.files['objects/$hex/0.mnm'] = Uint8List(100);
    }
    final r = await restore(
      DiskMirrorStore(fs),
      emergency: false,
      missing: true,
    );
    expect(r.names.keys, containsAll(['z.bin', 'q.bin', 's.bin']));
  });

  test('one batch of the map is damaged, not the last: the others still tell '
      'which records there were (SYNC-12.2-c)', () async {
    final last = (await lastBatch()).first.split('/')[2];
    final other = fs.files.keys.firstWhere(
      (k) =>
          k.startsWith('meta/map/') && k.endsWith('.mnm') && !k.contains(last),
    );
    fs.files[other] = Uint8List(0);
    same(await restore(DiskMirrorStore(fs), emergency: true));
    fs.files.remove(lastRecord());
    await restore(DiskMirrorStore(fs), emergency: true, missing: true);
  });

  test('no journal record at all: the user is told (SYNC-12.2-c)', () async {
    loseMap();
    fs.files.removeWhere((k, _) => k.startsWith('journal/'));
    await restore(DiskMirrorStore(fs), emergency: true, missing: true);
  });

  test('a second account: a record deleted from the mirror, or a planted '
      'text: the user is told (SYNC-12.2-c)', () async {
    await upload('r.bin', 5);
    await a.flush();
    await mirrorAccount();
    final store = ChannelMirrorStore(mirror: copies);
    final journal = [
      for (final m in copies.messages)
        if (m.text?.startsWith(EnvelopeFormat.journalPrefix) ?? false) m,
    ];
    final gone = journal[journal.length - 2];
    await copies.deleteMessages([gone.id]);
    await restore(store, emergency: false, missing: true);
    await loseMapOf(copies);
    await restore(store, emergency: true, missing: true);
    copies.post(gone.text); // now everything is there again
    await restore(store, emergency: true);
    copies.post('${EnvelopeFormat.journalPrefix}junk');
    await restore(store, emergency: true, missing: true);
  });

  test('a second account, the switch cut off after its snapshot, then more '
      'copies of the old epoch and no map: the user is told '
      '(SYNC-12.2-c)', () async {
    final store = ChannelMirrorStore(mirror: copies);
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
    final db = sqlite3.openInMemory();
    addTearDown(db.close);
    final engine = SyncEngine(
      db: db,
      crypto: crypto,
      keys: st.keys,
      storageId: st.storageId,
      deviceId: crypto.randomBytes(16),
      blockLoader: mirrorBlockLoader(crypto, view),
    );
    await restoreFromMirror(engine: engine, view: view, sqlite: sqlite3);
    final before = copies.messages.length;
    copies.afterDocument = () => copies.refuseText =
        parsePartFileName(copies.messages.last.fileName) != null;
    await expectLater(
      ChannelSwitch(
        engine: engine,
        view: view,
        sqlite: sqlite3,
        newChannel: copies,
        newChannelRef: 2,
        keysBin: keysBin,
        fromMirrorChannel: true,
        oldAdminRemoved: true,
      ).run(),
      throwsStateError,
    );
    copies
      ..afterDocument = null
      ..refuseText = false;
    expect(copies.messages.length, greaterThan(before + 2));
    await loseMapOf(copies);
    await restore(store, emergency: true); // all of it is in that snapshot
    copies.post(
      EnvelopeCodec(crypto, st.keys).sealJournal(
        storageId: st.storageId,
        channelEpoch: 0,
        payload: encodeRecordPayload(
          JournalRecord(
            dev: Uint8List(16)..[0] = 9,
            seq: 1,
            at: 0,
            ops: [
              KnownOp('device.seen', {'upto_msg': 1}),
            ],
          ),
        ),
      ),
    );
    await restore(store, emergency: true, missing: true);
  });

  for (final lost in [false, true]) {
    test('a damaged part is not uploaded as a good one: state 4 and counted '
        '(${lost ? 'the map lost' : 'an intact map'}; SYNC-12.2-c)', () async {
      if (lost) loseMap();
      final z = hexOf(a.stat('z.bin')!.objectId!);
      final path = 'objects/$z/0.mnm';
      final good = fs.files[path]!;
      for (final MapEntry(key: name, value: how) in spoiled.entries) {
        fs.files[path] = good;
        spoil(path, how);
        final into = InMemoryChannelBackend(random: null, chatId: -1002);
        final r = await restore(DiskMirrorStore(fs), into: into);
        expect(r.names, {'z.bin': 4, 'q.bin': 0}, reason: name);
        expect((r.uploaded, r.outside), (2, 1), reason: name);
        expect(
          into.messages.where((m) => m.fileName == '$z.0.mnm'),
          isEmpty,
          reason: name,
        );
      }
    });
  }

  test('a part an earlier run uploaded is kept only if it is whole '
      '(SYNC-12.2-c)', () async {
    final z = hexOf(a.stat('z.bin')!.objectId!);
    final path = 'objects/$z/0.mnm';
    final good = fs.files[path]!;
    final caption = utf8.decode(fs.files['$path.cap']!);
    Future<_Channel> begun(Uint8List part) async {
      final c = _Channel(chatId: -1002);
      final keys = fs.files.keys.lastWhere((k) => k.endsWith(keysFileName));
      await c.sendDocument(keysFileName, fs.files[keys]!);
      await c.sendText(storageNotice);
      await c.sendDocument('$z.0.mnm', part, caption: caption);
      return c;
    }

    final cut = Uint8List.sublistView(good, 0, good.length ~/ 2);
    var into = await begun(cut);
    same(await restore(DiskMirrorStore(fs), into: into));
    expect(into.messages.where((m) => m.fileName == '$z.0.mnm').length, 2);
    // Whole: not uploaded again, also when the copy was damaged since then.
    into = await begun(good);
    expect((await restore(DiskMirrorStore(fs), into: into)).uploaded, 2);
    fs.files[path] = cut;
    into = await begun(good);
    var r = await restore(DiskMirrorStore(fs), into: into);
    expect(r.names, whole.names);
    expect((r.uploaded, r.outside), (2, 0));
    into = await begun(cut); // both cut alike
    r = await restore(DiskMirrorStore(fs), into: into);
    expect((r.names['z.bin'], r.outside), (4, 1));
  });

  for (final lost in [false, true]) {
    test('the drive is away for a short while: an error or the last state '
        '(${lost ? 'the map lost' : 'an intact map'}; SYNC-12.2-c)', () async {
      if (lost) loseMap();
      final counting = _Drive(fs);
      same(await restore(DiskMirrorStore(counting)));
      for (final away in [1, 2, 3, 5]) {
        for (var n = 0; n < counting.used; n++) {
          final drive = _Drive(fs)
            ..left = n
            ..away = away;
          try {
            same(await restore(DiskMirrorStore(drive)));
          } on TestFailure {
            fail('away for $away after access $n: not the last state');
          } on Object {
            // An error is what the user must see.
          }
        }
      }
    });
  }

  test('a copy cut off after two key changes: the last whole copy, and the '
      'user is told; no mirror gets impossible to restore (SYNC-12.2-c, '
      'CRYPTO-4.5-b)', () async {
    final had = fs.files.keys.toSet();
    await a.rotate(password, keysService: fastKeys());
    await a.flush();
    await a.rotate(password, keysService: fastKeys());
    await a.flush();
    await upload('r.bin', 5);
    await a.flush();
    await mirrorNow();
    final added = [
      for (final k in fs.files.keys) // in the order they were written
        if (!had.contains(k)) k,
    ];
    final keys = added.indexWhere((k) => k.endsWith(keysFileName));
    expect(keys, greaterThan(0));
    final saved = Map.of(fs.files);
    var warned = 0;
    for (var n = 1; n <= keys; n++) {
      fs.files
        ..clear()
        ..addAll(saved);
      added.skip(n).forEach(fs.files.remove);
      final newer = added.take(n).any((k) => k.startsWith('journal/'));
      same(await restore(DiskMirrorStore(fs), emergency: newer, missing: null));
      if (told) warned++; // it got as far as the first keys.rotate
    }
    expect(warned, greaterThan(0));
    fs.files.addAll(saved);
    expect((await restore(DiskMirrorStore(fs), emergency: false)).names, {
      ...whole.names,
      'r.bin': 0,
    });
  });

  test('a file named by a number no message has does not break the restore '
      '(SYNC-12.2-c)', () async {
    fs.files['journal/9999999999999999999.mnj'] = fs.files[lastRecord()]!;
    same(await restore(DiskMirrorStore(fs), emergency: false));
  });

  test('a mirror begun after the compaction, its map intact: without the '
      'snapshot the restore stops (SYNC-12.2-c)', () async {
    final late = MemoryMirrorFileSystem();
    final mid = await a.setMirror(kind: MirrorKinds.disk, enabled: true);
    await a.runMirror(mid, DiskMirrorStore(late, source: channel));
    expect(late.files.keys.where((k) => k.contains(older)), isEmpty);
    same(await restore(DiskMirrorStore(late), emergency: false));
    late.files['objects/$compacted/0.mnm'] = Uint8List(100);
    await expectLater(
      restore(DiskMirrorStore(late), emergency: false),
      throwsA(anyOf(isA<MirrorHistoryMissing>(), isA<MirrorRestoreFailed>())),
    );
  });

  test('the same when no checkpoint is compared: the gap itself stops it '
      '(SYNC-12.2-c)', () async {
    await upload('p.bin', 4);
    var seq = 0;
    channel.afterDocument = () => channel.post(foreign(a, ++seq));
    var started = false;
    for (var k = 0; k < 3 && !started; k++) {
      started = await a.compactNow();
    }
    expect(started, isTrue);
    channel.afterDocument = null;
    await a.runMaintenance(unmeteredOrPc: true);
    await a.sync();
    final s = hexOf(
      (a.engine.sql.local('compact_snapshot')! as List)[1] as Uint8List,
    );
    final late = MemoryMirrorFileSystem();
    final mid = await a.setMirror(kind: MirrorKinds.disk, enabled: true);
    await a.runMirror(mid, DiskMirrorStore(late, source: channel));
    await restore(DiskMirrorStore(late), emergency: false);
    late.files['objects/$s/0.mnm'] = Uint8List(100);
    await expectLater(
      restore(DiskMirrorStore(late), emergency: false),
      throwsA(isA<MirrorHistoryMissing>()),
    );
  });

  test('a device joined after the compaction, so records apply without the '
      'snapshot: the gap still stops it (SYNC-12.2-c)', () async {
    // No key change here: without the snapshot, records of a later key would
    // not apply, and the empty state alone would stop the restore.
    channel = _Channel();
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      password: password,
      keysService: fastKeys(),
    );
    a = await openDevice('A2', s);
    await upload('x.bin', 1);
    var seq = 0;
    channel.afterDocument = () => channel.post(foreign(a, ++seq));
    var started = false;
    for (var k = 0; k < 3 && !started; k++) {
      started = await a.compactNow();
    }
    expect(started, isTrue);
    channel.afterDocument = null;
    await a.runMaintenance(unmeteredOrPc: true);
    final b = await openDevice('B2', s);
    await b.sync();
    await b.flush();
    await a.sync();
    final object = hexOf(
      (a.engine.sql.local('compact_snapshot')! as List)[1] as Uint8List,
    );
    final late = MemoryMirrorFileSystem();
    final mid = await a.setMirror(kind: MirrorKinds.disk, enabled: true);
    await a.runMirror(mid, DiskMirrorStore(late, source: channel));
    await restore(DiskMirrorStore(late), emergency: false);
    late.files['objects/$object/0.mnm'] = Uint8List(100);
    await expectLater(
      restore(DiskMirrorStore(late), emergency: false, missing: null),
      throwsA(isA<MirrorHistoryMissing>()),
    );
  });

  test('a snapshot of an older position that came after the one of the '
      'compaction is not taken for the last: the next one is tried '
      '(SYNC-12.2-c, SYNC-7.4-b)', () async {
    await a.snapshotNow();
    final late = channel.messages.lastWhere((m) => m.fileName != null);
    final bytes = channel.documents[late.id]!;
    await upload('p.bin', 4);
    // Another device writes between a snapshot and its checkpoint, so the
    // checkpoint is not compared (SYNC-6.6-b) and tells nothing.
    var seq = 0;
    channel.afterDocument = () => channel.post(foreign(a, ++seq));
    var started = false;
    for (var k = 0; k < 3 && !started; k++) {
      started = await a.compactNow();
    }
    expect(started, isTrue);
    channel.afterDocument = null;
    expect(seq, greaterThan(0));
    await a.runMaintenance(unmeteredOrPc: true);
    await channel.deleteMessages([late.id]); // it is sent only now
    channel.post(
      null,
      fileName: late.fileName,
      caption: late.caption,
      bytes: bytes,
    );
    await a.sync();
    await mirrorNow();
    expect(
      fs.files.keys,
      contains('objects/${parsePartFileName(late.fileName)!.$1}/0.mnm'),
    );
    for (final emergency in [false, true]) {
      if (emergency) loseMap();
      final r = await restore(DiskMirrorStore(fs), emergency: emergency);
      expect(r.names, {...whole.names, 'p.bin': 0});
    }
  });

  test('nothing but keys and notices left: an error, not an empty storage '
      '(SYNC-12.2-c)', () async {
    fs.files.removeWhere((k, _) => !k.startsWith('meta/'));
    for (final emergency in [false, true]) {
      if (emergency) loseMap();
      await expectLater(
        restore(DiskMirrorStore(fs), emergency: emergency),
        throwsA(isA<MirrorHistoryMissing>()),
      );
    }
  });

  test('the new keys.bin is lost: the map stops where the new key begins, '
      'the restore does not take that for the end (SYNC-12.2-c)', () async {
    final keys = [
      for (final m in channel.messages)
        if (m.fileName == keysFileName) 'meta/${m.id}-$keysFileName',
    ];
    expect(fs.files.keys, contains(keys.last));
    fs.files.remove(keys.last);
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
    expect(view.contents.emergency, isTrue);
    final db = sqlite3.openInMemory();
    addTearDown(db.close);
    final engine = SyncEngine(
      db: db,
      crypto: crypto,
      keys: st.keys,
      storageId: st.storageId,
      deviceId: crypto.randomBytes(16),
      blockLoader: mirrorBlockLoader(crypto, view),
    );
    final r = await restoreFromMirror(
      engine: engine,
      view: view,
      sqlite: sqlite3,
    );
    expect(r.newerKeyMissing, isTrue);
    expect(utf8.decode(fs.files[lastRecord()]!), startsWith('μj1:'));
  });

  test('an empty folder is an error, also after its keys.bin was read '
      '(SYNC-12.2-c)', () async {
    final (st, _) = await openMirrorStorage(
      crypto: crypto,
      store: DiskMirrorStore(fs),
      password: password,
      keysService: fastKeys(),
    );
    await expectLater(
      readMirror(
        crypto: crypto,
        keys: st.keys,
        store: DiskMirrorStore(MemoryMirrorFileSystem()),
      ),
      throwsStateError,
    );
  });
}

/// A record of another device that changes nothing.
String foreign(Profile a, int seq) =>
    EnvelopeCodec(crypto, a.engine.keys).sealJournal(
      storageId: a.engine.storageId,
      channelEpoch: 0,
      payload: encodeRecordPayload(
        JournalRecord(
          dev: Uint8List(16)..[0] = 9,
          seq: seq,
          at: 0,
          ops: [
            KnownOp('device.seen', {'upto_msg': 1}),
          ],
        ),
      ),
    );

/// The storage channel; [afterDocument] runs after every document sent.
final class _Channel extends InMemoryChannelBackend {
  _Channel({super.chatId}) : super(random: null);
  void Function()? afterDocument;
  bool refuseText = false;

  @override
  Future<SentMessage> sendText(String text) =>
      refuseText ? throw StateError('cut off') : super.sendText(text);

  @override
  Future<SentMessage> sendDocumentMessage(
    String fileName,
    Uint8List bytes, {
    String? caption,
  }) async {
    final m = await super.sendDocumentMessage(
      fileName,
      bytes,
      caption: caption,
    );
    afterDocument?.call();
    return m;
  }
}

/// The folder [fs] on a drive that answers like `dart:io` on Windows once it
/// is gone (after [left] accesses, for [away] of them): no such file, an empty list; only reads
/// throw. [denied]: `exists` says no though the file is there. [gone]: the
/// file is listed and then is not there.
final class _Drive implements MirrorFileSystem {
  _Drive(this.fs);
  final MemoryMirrorFileSystem fs;
  int left = 1 << 30;
  int away = 1 << 30;
  int used = 0;
  String? denied, gone;

  bool get _here {
    final n = used++;
    return n < left || n >= left + away;
  }

  void _open(String path) {
    if (!_here || path == gone) throw StateError('no such file: $path');
  }

  @override
  Future<List<String>> list(String dir) async => _here ? fs.list(dir) : [];
  @override
  Future<bool> exists(String path) async =>
      _here && path != denied && path != gone && await fs.exists(path);
  @override
  Future<Uint8List> read(String path) async {
    _open(path);
    return fs.read(path);
  }

  @override
  Stream<List<int>> openRead(String path) {
    _open(path);
    return fs.openRead(path);
  }

  @override
  Future<int> length(String path) async {
    _open(path);
    return fs.length(path);
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}
