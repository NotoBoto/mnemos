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
  late InMemoryChannelBackend copies;
  late CoreHost host;
  late Profile a;
  late MemoryMirrorFileSystem fs;
  late Uint8List onDisk, inAccount;
  late String older, compacted;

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

  /// The mirror of the finding: x.bin, a snapshot, the key changed, x.bin
  /// deleted for good, z.bin, the history compacted (the older snapshot is
  /// still in the mirror), q.bin. On disk and in a second account.
  setUp(() async {
    channel = _Channel();
    copies = InMemoryChannelBackend(random: null, chatId: -1003);
    channel.peers[copies.chatId] = copies;
    final nowMs = channel.clock * 1000;
    host = CoreHost(crypto: crypto, nowMs: () => nowMs, sleep: (_) async {});
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      password: password,
      keysService: fastKeys(),
    );
    a = await host.openProfile(
      ProfileConfig(
        id: 'A',
        db: sqlite3.openInMemory(),
        sqlite: sqlite3,
        backend: channel,
        keys: s.keys,
        storageId: s.storageId,
        deviceId: crypto.randomBytes(16),
        deviceName: 'A',
        sources: (k) => files[k],
        sinks: (k, {required resumeAt}) async => MemorySink(),
        batchDelay: Duration.zero,
        loginKeys: AcceptedKeys(hash: s.keysHash, keyVersion: 1),
      ),
    );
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
  /// does. An error of the first step leaves the new channel empty.
  Future<({Map<String, int> names, int uploaded, int outside})> restore(
    MirrorStore store, {
    bool? emergency,
  }) async {
    final fresh = InMemoryChannelBackend(random: null, chatId: -1002);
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
      if (!switching) expect(fresh.messages, isEmpty);
      engine?.dispose();
      db.close();
    }
  }

  void same(({Map<String, int> names, int uploaded, int outside}) r) {
    expect(r.names, whole.names);
    expect((r.uploaded, r.outside), (whole.uploaded, whole.outside));
  }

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

  test('a journal record of the map that the mirror lost stops the restore '
      '(SYNC-12.2-c)', () async {
    final records = [
      for (final k in fs.files.keys)
        if (k.startsWith('journal/')) k,
    ];
    expect(records, contains(lastRecord()));
    // Only what the snapshot does not hold is needed.
    fs.files.remove(lastRecord());
    await expectLater(
      restore(DiskMirrorStore(fs), emergency: false),
      throwsA(isA<MirrorHistoryMissing>()),
    );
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
    channel.afterDocument = () => channel.post(
      EnvelopeCodec(crypto, a.engine.keys).sealJournal(
        storageId: a.engine.storageId,
        channelEpoch: 0,
        payload: encodeRecordPayload(
          JournalRecord(
            dev: Uint8List(16)..[0] = 9,
            seq: ++seq,
            at: 0,
            ops: [
              KnownOp('device.seen', {'upto_msg': 1}),
            ],
          ),
        ),
      ),
    );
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

/// The storage channel; [afterDocument] runs after every document sent.
final class _Channel extends InMemoryChannelBackend {
  _Channel() : super(random: null);
  void Function()? afterDocument;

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
/// is gone (after [left] accesses): no such file, an empty list; only reads
/// throw. [denied]: `exists` says no though the file is there. [gone]: the
/// file is listed and then is not there.
final class _Drive implements MirrorFileSystem {
  _Drive(this.fs);
  final MemoryMirrorFileSystem fs;
  int left = 1 << 30;
  int used = 0;
  String? denied, gone;

  bool get _here => used++ < left;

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
