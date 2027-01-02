// What the copier of a mirror takes and removes (INDEX_SYNC_SPEC.md 12.1):
// a mirror with a limit through repacks and key changes (SYNC-12.1-g,
// INVARIANTS.md #17), parts uploaded under an old key whose `object.add`
// comes after the copier has passed them (SYNC-12.1-f, SYNC-4.3-g), and
// random histories with both, compared with the channel. More histories:
// FROM=1 RUNS=500 dart test test/mirror/mirror_copier_test.dart
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:mnemos_core/src/crypto/bytes.dart' show bytesEqual;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';

const day = 24 * 3600;

/// The disk [files]; calls [onWrite] once, before the first write.
final class _HookFs implements MirrorFileSystem {
  _HookFs(this.files, this.onWrite);
  final MirrorFileSystem files;
  Future<void> Function()? onWrite;

  @override
  Future<void> write(String path, Stream<List<int>> data) async {
    final f = onWrite;
    onWrite = null;
    await f?.call();
    return files.write(path, data);
  }

  @override
  Future<Uint8List> read(String path) => files.read(path);
  @override
  Stream<List<int>> openRead(String path) => files.openRead(path);
  @override
  Future<int> length(String path) => files.length(path);
  @override
  Future<bool> exists(String path) => files.exists(path);
  @override
  Future<void> delete(String path) => files.delete(path);
  @override
  Future<List<String>> list(String dir) => files.list(dir);
}

/// The disk [files] with [room] bytes left: a write that needs more fails and
/// leaves nothing, as a temporary file and a rename do.
final class _FullFs implements MirrorFileSystem {
  _FullFs(this.files, this.room);
  final MemoryMirrorFileSystem files;
  int room;

  @override
  Future<void> write(String path, Stream<List<int>> data) async {
    final b = BytesBuilder();
    await for (final c in data) {
      b.add(c);
      if (b.length > room) throw FileSystemException('no space left', path);
    }
    room -= b.length;
    files.files[path] = b.takeBytes();
  }

  @override
  Future<void> delete(String path) async {
    room += files.files[path]?.length ?? 0;
    await files.delete(path);
  }

  @override
  Future<Uint8List> read(String path) => files.read(path);
  @override
  Stream<List<int>> openRead(String path) => files.openRead(path);
  @override
  Future<int> length(String path) => files.length(path);
  @override
  Future<bool> exists(String path) => files.exists(path);
  @override
  Future<List<String>> list(String dir) => files.list(dir);
}

/// [store]; [copied] gets every document and text it is told to copy.
class _Copied implements MirrorStore {
  _Copied(this.store, this.copied);
  final MirrorStore store;
  final List<String> copied;

  /// Whole copies read back from the mirror.
  var read = 0;

  /// Called before a part is read, with the number of it from 1.
  Future<void> Function(int)? onRead;

  @override
  Future<List<Object?>> copy(
    List<ChannelEntry> entries, {
    required Stream<List<int>> Function(ChannelEntry, Stream<List<int>>)
    checked,
  }) {
    copied.addAll([for (final e in entries) e.fileName ?? e.text ?? '']);
    return store.copy(entries, checked: checked);
  }

  @override
  Future<int> stamp() => store.stamp();
  @override
  Future<void> putDates(String path, String text) => store.putDates(path, text);
  @override
  Future<void> putMap(List<PartFile> parts) => store.putMap(parts);
  @override
  Future<List<Object>> remove(List<Object> locs) => store.remove(locs);
  @override
  Future<List<(String, String, Future<Uint8List> Function())>> mapParts() =>
      store.mapParts();
  @override
  Future<Uint8List> bytes(Object loc) {
    read++;
    return store.bytes(loc);
  }

  @override
  Future<int> length(Object loc) => store.length(loc);
  @override
  Stream<List<int>> stream(Object loc) async* {
    read++;
    await onRead?.call(read);
    yield* store.stream(loc);
  }

  @override
  Future<String?> caption(Object loc) => store.caption(loc);

  @override
  Future<List<MirrorCopy>> enumerate() => store.enumerate();
}

/// [store], whose documents cannot be reached now.
final class _Away extends _Copied {
  _Away(MirrorStore store) : super(store, []);

  @override
  Future<int> length(Object loc) =>
      throw loc is int ? const NetworkError('away') : StateError('away');
  @override
  Future<int> stamp() async => _asked++ == 0 ? await store.stamp() : 0;
  var _asked = 0;
}

/// [store], the run cut off before its first map batch.
final class _NoMap implements MirrorStore {
  _NoMap(this.store);
  final MirrorStore store;

  @override
  Future<void> putMap(List<PartFile> parts) => throw StateError('cut off');
  @override
  Future<void> putDates(String path, String text) => store.putDates(path, text);
  @override
  dynamic noSuchMethod(Invocation i) => i.memberName == #copy
      ? Function.apply(store.copy, i.positionalArguments, i.namedArguments)
      : i.memberName == #stamp
      ? (store as dynamic).stamp()
      : i.memberName == #mapParts
      ? store.mapParts()
      : i.memberName == #stream
      ? store.stream(i.positionalArguments.single as Object)
      : i.memberName == #bytes
      ? store.bytes(i.positionalArguments.single as Object)
      : store.enumerate();
}

final class World {
  World() {
    nowMs = channel.clock * 1000;
  }

  final channel = InMemoryChannelBackend(random: null);
  late int nowMs;
  late final host = CoreHost(
    crypto: crypto,
    nowMs: () => nowMs,
    sleep: (_) async {},
  );
  final files = <String, LocalSource>{};
  final dbs = <Database>[];
  final password = pw('correct horse battery');
  late final Profile a;
  late Uint8List mirror;
  final fs = MemoryMirrorFileSystem();
  var _n = 0;

  Future<void> start({int? limit, int kind = MirrorKinds.disk}) async {
    a = await open(
      'A',
      await createStorage(
        crypto: crypto,
        channel: channel,
        password: password,
        keysService: fastKeys(),
      ),
    );
    mirror = await a.setMirror(
      kind: kind,
      enabled: true,
      filter: MirrorFilter(limit: limit),
    );
  }

  Future<void> close() async {
    await host.dispose();
    for (final d in dbs) {
      d.close();
    }
  }

  Database newDb() {
    final db = sqlite3.openInMemory();
    dbs.add(db);
    return db;
  }

  Future<OpenedStorage> join() => openStorage(
    crypto: crypto,
    channel: channel,
    password: password,
    keysService: fastKeys(),
  );

  Future<Profile> open(
    String id,
    OpenedStorage s, {
    Database? db,
    Uint8List? device,
  }) => host.openProfile(
    ProfileConfig(
      id: id,
      db: db ?? newDb(),
      sqlite: sqlite3,
      backend: channel,
      keys: s.keys,
      storageId: s.storageId,
      deviceId: device ?? crypto.randomBytes(16),
      deviceName: id,
      sources: (k) => files[k],
      sinks: (k, {required resumeAt}) async => MemorySink(),
      batchDelay: Duration.zero,
      loginKeys: AcceptedKeys(
        hash: s.keysHash,
        keyVersion: s.keys.currentVersion,
      ),
    ),
  );

  Future<void> rotate() async {
    channel.clock += 60;
    nowMs = channel.clock * 1000;
    await a.rotate(password, keysService: fastKeys());
    await a.flush();
  }

  /// A key change with everything re-encrypted: the containers may wait for
  /// a second run. [whole]: nothing is missing in the channel.
  Future<void> change({bool whole = true}) async {
    await rotate();
    for (var i = 0; i < 30 && !a.rotationStatus().reencrypted; i++) {
      await a.reencrypt();
      await a.flush();
    }
    if (whole) expect(a.rotationStatus().remaining, 0);
  }

  /// [moves] as a device sees them that loads a snapshot with them: an old
  /// state, then the new one, and no operation in between.
  Future<void> insideSnapshot(
    Future<void> Function() moves, {
    bool rebuilt = false,
  }) async {
    OpenedSnapshot snap() => openSnapshotFile(
      sqlite: sqlite3,
      crypto: crypto,
      gz: a.engine.buildSnapshot(sqlite3, appVersion: 'test'),
    );
    final before = snap();
    await moves();
    final after = snap();
    a.engine.loadSnapshot(before);
    if (rebuilt) a.engine.resetForRebuild();
    a.engine.loadSnapshot(after);
    before.close();
    after.close();
  }

  /// A month passes, with a few maintenance windows.
  Future<void> month([List<Profile> others = const []]) async {
    channel.clock += 31 * day;
    nowMs = channel.clock * 1000;
    channel.post(null);
    for (var i = 0; i < 4; i++) {
      for (final p in [...others, a]) {
        await p.runMaintenance(unmeteredOrPc: true);
      }
    }
  }

  Future<MirrorRun> copy([MirrorStore? store]) =>
      a.runMirror(mirror, store ?? this.store);

  /// The mirror in a second account, when it is there and not on the disk.
  InMemoryChannelBackend? account;

  void useAccount() {
    account = InMemoryChannelBackend(random: null, chatId: -1005);
    channel.peers[-1005] = account!;
  }

  MirrorStore get store => switch (account) {
    final m? => ChannelMirrorStore(
      mirror: m,
      source: channel,
      mirrorChatId: m.chatId,
    ),
    null => DiskMirrorStore(fs, source: channel),
  };

  /// The document of [o] posted again: the same name and caption, other
  /// bytes.
  void repeat(UploadedObject o) {
    final m = channel.messages.lastWhere(
      (m) => m.fileName == partFileName(o.objectId, 0),
    );
    channel.post(
      null,
      fileName: m.fileName,
      caption: m.caption,
      bytes: patternBytes(5000, 77),
    );
  }

  /// The document of [o] is deleted by somebody who can write in the channel,
  /// with [repeated] its caption posted again over other bytes.
  Future<void> drop(UploadedObject o, {bool repeated = false}) async {
    if (repeated) repeat(o);
    await channel.deleteMessages([o.parts.single.msgId]);
  }

  /// Somebody who may edit messages of others puts other bytes of the same
  /// size into the document of [id] in the channel.
  Future<void> edit(Uint8List id) async {
    final name = partFileName(id, 0);
    final m = channel.messages.firstWhere((m) => m.fileName == name);
    await channel.replaceDocument(
      m.id,
      name,
      Uint8List.fromList(channel.documents[m.id]!)..last ^= 1,
    );
  }

  /// The caption of the copy of [id] in the mirror is [text] from now on.
  Future<void> captionInMirror(Uint8List id, String text) async {
    if (account case final m?) {
      await m.editCaption(
        m.messages.lastWhere((e) => e.fileName == partFileName(id, 0)).id,
        text,
      );
    } else {
      fs.files['objects/${hexOf(id)}/0.mnm.cap'] = Uint8List.fromList(
        text.codeUnits,
      );
    }
  }

  /// The copies of [id] in the mirror hold other bytes from now on, of the
  /// [sameSize] or not.
  void spoil(Uint8List id, {bool sameSize = false}) {
    final name = partFileName(id, 0);
    Uint8List junk(Uint8List was) =>
        patternBytes(sameSize ? was.length : 60, 5);
    if (account case final m?) {
      for (final e in m.messages.where((e) => e.fileName == name)) {
        m.documents[e.id] = junk(m.documents[e.id]!);
      }
    } else {
      fs.files.update('objects/${hexOf(id)}/0.mnm', junk);
    }
  }

  /// Somebody deletes the copies of [id] from the mirror by hand.
  Future<void> erase(Uint8List id) async {
    final name = partFileName(id, 0);
    if (account case final m?) {
      await m.deleteMessages([
        for (final e in m.messages.where((e) => e.fileName == name)) e.id,
      ]);
    } else {
      fs.files.remove('objects/${hexOf(id)}/0.mnm');
    }
  }

  int get journalCopies => switch (account) {
    final m? =>
      m.messages.where((e) => e.text?.startsWith('μj') ?? false).length,
    null => fs.files.keys.where((k) => k.startsWith('journal/')).length,
  };

  /// The caption of [o] under the keys of now, as its owner seals it again.
  Future<void> reseal(UploadedObject o, {int? partCount}) async {
    final m = channel.messages.firstWhere((m) => m.id == o.parts.single.msgId);
    final keys = a.engine.keys;
    final c = openPartCaption(
      crypto: crypto,
      keys: keys,
      entry: ChannelEntry(
        id: m.id,
        date: m.date,
        fileName: m.fileName,
        caption: m.caption,
      ),
    )!.caption;
    await channel.editCaption(
      m.id,
      EnvelopeCodec(crypto, keys).sealCaption(
        objectId: c.objectId,
        partIndex: 0,
        plaintext:
            (partCount == null
                    ? c
                    : Caption(
                        objectId: c.objectId,
                        type: c.type,
                        partIndex: 0,
                        partCount: partCount,
                        size: 3 << 30,
                        mtime: c.mtime,
                        mime: c.mime,
                        fk: c.fk,
                        fkWrapped: c.fkWrapped,
                        partHash: c.partHash,
                      ))
                .encode(),
      ),
    );
  }

  /// Bytes of the files the disk mirror holds.
  int get heldBytes => a.engine.sql
      .select(
        'SELECT object_id AS o, size AS s FROM objects WHERE type IN '
        '(1, 7)',
      )
      .where((r) => holds(r['o']! as Uint8List))
      .fold(0, (n, r) => n + (r['s']! as int));

  /// The same as the copier knows them: a cut run leaves spare copies in a
  /// second account that no map names.
  int get knownBytes =>
      a.engine.sql.one(
            'SELECT coalesce(sum(size), 0) AS n FROM objects WHERE type IN '
            '(1, 7) AND object_id IN (SELECT object_id FROM mirror_entries '
            'WHERE mirror_id = ? AND kind = 1 AND loc IS NOT NULL AND removed '
            '= 0)',
            [mirror],
          )!['n']!
          as int;

  Future<void> put(Profile p, Map<String, Uint8List> contents) async {
    final batch = contents.length > 1 ? p.newUploadBatch() : null;
    contents.forEach((path, data) {
      files['k${++_n}'] = MemorySource(data);
      p.putFile('k$_n', path, batch: batch);
    });
    await p.runTransfers();
    await p.flush();
  }

  Future<void> purge(String path) async {
    a.trash(path);
    await a.flush();
    a.purge(path);
    await a.flush();
  }

  // ------------------------------------------------------- bare objects

  /// Only the document of a file: no operation yet.
  Future<UploadedObject> part(
    Uint8List data, {
    KeyRing? keys,
    bool cid = true,
  }) async => uploadObject(
    crypto: crypto,
    cid: cid
        ? await contentId(crypto, a.engine.keys, Stream.value(data))
        : null,
    keys: keys ?? a.engine.keys,
    channel: channel,
    type: ObjectType.file,
    data: data,
    mime: 'application/octet-stream',
    mtimeMs: 0,
  );

  Future<void> ops(List<KnownOp> ops) async {
    a.engine.enqueue(ops, nowMs: nowMs);
    await a.flush();
  }

  List<KnownOp> registration(UploadedObject o, String name) => [
    o.addOp(),
    KnownOp('node.create', {
      'node_id': crypto.randomBytes(16),
      'parent_id': null,
      'kind': 2,
      'name': name,
      'object_id': o.objectId,
      'modified_at': 1,
    }),
  ];

  Future<UploadedObject> bare(String name, int seed, {bool cid = true}) async {
    final o = await part(patternBytes(9000, seed), cid: cid);
    await ops(registration(o, name));
    return o;
  }

  /// `object.reencrypt` of [old], as the rotation does it.
  Future<UploadedObject> again(UploadedObject old, int seed) =>
      againId(old.objectId, seed);

  Future<UploadedObject> againId(Uint8List old, int seed) async {
    final o = await part(patternBytes(9000, seed));
    await ops([
      KnownOp('object.reencrypt', {
        'old_object_id': old,
        'new_object_id': o.objectId,
        'fk': o.fk,
        'parts': o.partFields,
      }),
    ]);
    return o;
  }

  /// The parts of [o] are not in this channel: `state` 4.
  void outside(UploadedObject o) => a.engine.sql.exec(
    'UPDATE objects SET state = 4, part_msg_ids = ? WHERE object_id = ?',
    [
      cborEncode([0]),
      o.objectId,
    ],
  );

  /// A record too big for one message, its block under [keys].
  Future<UploadedObject> bigRecord(KeyRing keys) async {
    final e = a.engine;
    e.enqueue([
      for (var i = 0; i < 400; i++)
        KnownOp('node.create', {
          'node_id': crypto.randomBytes(16),
          'parent_id': null,
          'kind': 1,
          'name': 'folder with a long enough name ${_n++}',
          'modified_at': 1,
        }),
    ], nowMs: nowMs);
    final out = e.nextOutgoing(caughtUp: true, nowMs: nowMs)!;
    final block = out.blockPlaintext!;
    final up = await uploadObject(
      crypto: crypto,
      keys: keys,
      channel: channel,
      type: ObjectType.journalBlock,
      data: block,
      mime: 'application/octet-stream',
      mtimeMs: 0,
    );
    e.attachBlock(
      out.seq,
      JournalBlockRef(
        objectId: up.objectId,
        fk: up.fk,
        partMsgIds: [up.parts.single.msgId],
        partHashes: [up.parts.single.partHash],
        size: block.length,
      ),
    );
    await a.flush();
    return up;
  }

  /// A snapshot built before a key change and uploaded after it, under the
  /// key it was built with; then `history.compact` to it. [rotated] false:
  /// no key change; [uploaded] runs before the `history.compact`.
  Future<UploadedObject> compactAcrossChange({
    bool copied = true,
    bool rotated = true,
    Future<void> Function(UploadedObject)? uploaded,
  }) async {
    final e = a.engine;
    final upto = e.appliedUpto;
    final hash = e.stateHash();
    final bytes = e.buildSnapshot(sqlite3, appVersion: 't');
    final keys = (await join()).keys;
    if (rotated) await rotate();
    if (copied) await copy();
    final up = await uploadObject(
      crypto: crypto,
      keys: keys,
      channel: channel,
      type: ObjectType.indexSnapshot,
      data: bytes,
      mime: 'application/octet-stream',
      mtimeMs: 0,
    );
    e.recordOwnParts(up.objectId, [
      for (final p in up.parts) (p.msgId, p.keyVersion),
    ]);
    await uploaded?.call(up);
    await ops([
      KnownOp('checkpoint', {
        'upto_msg': upto,
        'rules_version': e.rulesVersion,
        'state_hash': hash,
      }),
      KnownOp('history.compact', {
        'snapshot_object': up.objectId,
        'upto_msg': upto,
        'state_hash': hash,
      }),
    ]);
    return up;
  }

  Future<void> gc(UploadedObject o) => ops([
    KnownOp('object.gc', {'object_id': o.objectId}),
  ]);

  // ------------------------------------------------------------ checks

  bool holds(Uint8List id) => switch (account) {
    final m? => m.messages.any((e) => e.fileName == partFileName(id, 0)),
    null => fs.files.containsKey('objects/${hexOf(id)}/0.mnm'),
  };

  /// Live files: node (hex) to the object or the container with its bytes.
  Map<String, Uint8List> liveFiles() => {
    for (final r in a.engine.sql.select(
      'SELECT n.node_id AS n, coalesce(o.container, o.object_id) AS u '
      'FROM nodes n JOIN objects o ON o.object_id = n.object_id '
      'WHERE n.purged = 0 AND o.state = 0',
    ))
      hexOf(r['n']! as Uint8List): r['u']! as Uint8List,
  };

  /// Names of the parts the mirror holds with the bytes of [documents].
  Set<String> goodCopies(Map<String, Uint8List> documents) => {
    for (final MapEntry(:key, :value) in documents.entries)
      if (switch (account) {
        final m? => m.messages.any(
          (e) => e.fileName == key && bytesEqual(m.documents[e.id]!, value),
        ),
        null => switch (fs.files['objects/${key.split('.').first}/0.mnm']) {
          final b? => bytesEqual(b, value),
          null => false,
        },
      })
        key,
  };

  /// Live files whose bytes the mirror holds.
  Set<String> held() => {
    for (final MapEntry(:key, :value) in liveFiles().entries)
      if (holds(value)) key,
  };

  /// Restores the mirror into a new channel and compares it with the old
  /// one: the same nodes, and every file of [inside] readable there, byte
  /// for byte the document of the channel. [documents] are all the channel
  /// ever had. The bytes of the [edited] ones are not looked at: a second
  /// account gives them as they are until something replaces them
  /// (SYNC-12.1-h).
  /// [into]: the new channel of a mirror on a disk, maybe with what a cut
  /// restore left there.
  Future<SwitchResult> expectRestores(
    Set<String> inside,
    Map<String, Uint8List> documents, {
    MirrorStore? from,
    String? reason,
    Set<String> edited = const {},
    InMemoryChannelBackend? into,
  }) async {
    final store = from ?? this.store;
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
    final engine = SyncEngine(
      db: db,
      crypto: crypto,
      keys: st.keys,
      storageId: st.storageId,
      deviceId: crypto.randomBytes(16),
      blockLoader: mirrorBlockLoader(crypto, view),
    );
    await restoreFromMirror(engine: engine, view: view, sqlite: sqlite3);
    List<String> tree(Sql q) => [
      for (final n in q.select(
        'SELECT node_id, parent_id, name, purged, trashed_at, object_id '
        'FROM nodes ORDER BY node_id',
      ))
        '${n.values}',
    ];
    expect(tree(engine.sql), tree(a.engine.sql), reason: reason);
    final fresh =
        account ?? into ?? InMemoryChannelBackend(random: null, chatId: -1002);
    final result = await ChannelSwitch(
      engine: engine,
      view: view,
      sqlite: sqlite3,
      newChannel: fresh,
      newChannelRef: 2,
      keysBin: keysBin,
      fromMirrorChannel: account != null,
      oldAdminRemoved: true,
      nowMs: () => nowMs,
    ).run();
    final outside = <String>{};
    for (final n in engine.sql.select(
      'SELECT n.node_id AS n, o.state AS s, u.object_id AS u, '
      'u.part_msg_ids AS p FROM nodes n JOIN objects o ON o.object_id = '
      'n.object_id JOIN objects u ON u.object_id = coalesce(o.container, '
      'o.object_id) WHERE n.purged = 0',
    )) {
      if (n['s'] != 0) {
        outside.add(hexOf(n['n']! as Uint8List));
        continue;
      }
      final id = (cborDecode(n['p']! as Uint8List)! as List).single as int;
      final name = partFileName(n['u']! as Uint8List, 0);
      if (edited.contains(name)) continue;
      expect(fresh.documents[id], documents[name], reason: reason);
    }
    expect(outside.intersection(inside), isEmpty, reason: reason);
    return result;
  }

  Map<String, Uint8List> documents() => {
    // A repeated caption comes after the real document.
    for (final m in channel.messages.reversed)
      if (m.fileName case final String f) f: ?channel.documents[m.id],
  };

  void loseMap() => fs.files.removeWhere((k, _) => k.startsWith('meta/map/'));
}

void main() {
  setUpAll(initCrypto);

  late World w;
  setUp(() => w = World());
  tearDown(() => w.close());

  group('the limit (SYNC-12.1-g, INVARIANTS.md #17)', () {
    test('two key changes between runs, the limit full and a new file in the '
        'way: every mirrored file stays', () async {
      await w.start(limit: 30000);
      final old = [for (var i = 0; i < 3; i++) await w.bare('f$i', i)];
      await w.copy();
      expect([for (final o in old) w.holds(o.objectId)], [true, true, true]);
      final now = <UploadedObject>[];
      await w.bare('new', 9);
      for (final (i, o) in old.indexed) {
        final once = await w.again(o, 10 + i);
        final twice = await w.again(once, 20 + i);
        await w.gc(o);
        await w.gc(once);
        now.add(twice);
      }
      final run = await w.copy();
      expect(run.caughtUp, isTrue);
      expect([for (final o in now) w.holds(o.objectId)], [true, true, true]);
      expect([for (final o in old) w.holds(o.objectId)], [false, false, false]);
      final docs = w.documents();
      await w.expectRestores(w.held(), docs);
      w.loseMap();
      await w.expectRestores(w.held(), docs, reason: 'by the dates');
    });

    test('counts what the mirror holds now: the room of a removed file is '
        'used, the limit still holds', () async {
      await w.start(limit: 10000);
      await w.put(w.a, {'0': patternBytes(9000, 0)});
      await w.copy();
      final first = w.a.stat('0')!.objectId!;
      expect(w.holds(first), isTrue);
      await w.put(w.a, {'1': patternBytes(9000, 1)});
      await w.copy();
      expect(w.holds(w.a.stat('1')!.objectId!), isFalse);
      await w.purge('0');
      await w.put(w.a, {'2': patternBytes(9000, 2)});
      await w.copy();
      expect(w.holds(first), isTrue, reason: 'waits for its 30 days');
      expect(w.holds(w.a.stat('2')!.objectId!), isFalse);
      final dates = w.fs.files.keys.where((k) => k.startsWith('meta/dates/'));
      final before = dates.toSet();
      await w.month();
      await w.copy();
      await w.copy();
      expect(w.holds(first), isFalse);
      for (final (i, (name, taken)) in [('3', true), ('4', false)].indexed) {
        await w.put(w.a, {name: patternBytes(9000, 3 + i)});
        await w.copy();
        expect(w.holds(w.a.stat(name)!.objectId!), taken);
      }
      // SYNC-12.2-d: the records of dates are neither counted nor removed.
      expect(dates.toSet(), containsAll(before));
    });

    test('what replaces a file left out is left out too', () async {
      await w.start(limit: 10000);
      await w.bare('in', 0);
      final out = await w.bare('out', 1);
      await w.copy();
      expect(w.holds(out.objectId), isFalse);
      final again = await w.again(out, 2);
      await w.copy();
      expect(w.holds(again.objectId), isFalse);
    });

    test(
      'a repacked container, then two rotations of it, the limit full',
      () async {
        // The limit is set when the size of the container is known.
        await w.start(limit: 0);
        await w.put(w.a, {
          for (var i = 0; i < 4; i++) '$i': patternBytes(9000 + i, i),
        });
        int size() =>
            w.a.engine.sql.one(
                  'SELECT max(size) AS s FROM objects WHERE type = 7 AND '
                  'state = 0',
                )!['s']!
                as int;
        w.mirror = await w.a.setMirror(
          kind: MirrorKinds.disk,
          enabled: true,
          filter: MirrorFilter(limit: size() + 100),
        );
        await w.copy();
        final first = w.liveFiles().values.first;
        expect(w.held(), hasLength(4));
        await w.purge('2');
        await w.purge('3');
        Future<void> changed(String what) async {
          for (var k = 0; k < 3; k++) {
            await w.month();
            // Takes the room before what replaces the container does.
            if (k == 1) await w.put(w.a, {'$what$k': patternBytes(15000, k)});
            await w.copy();
            final mine = {
              for (final p in ['0', '1']) hexOf(w.a.stat(p)!.nodeId),
            };
            expect(w.held(), containsAll(mine), reason: '$what $k');
            await w.expectRestores(w.held(), w.documents(), reason: '$what $k');
          }
        }

        await changed('repack');
        expect(w.holds(first), isFalse, reason: 'repacked and collected');
        for (var turn = 0; turn < 2; turn++) {
          final box = w.liveFiles()[hexOf(w.a.stat('0')!.nodeId)]!;
          await w.change();
          expect(
            w.liveFiles()[hexOf(w.a.stat('0')!.nodeId)],
            isNot(box),
            reason: 'another container',
          );
          await changed('rotation $turn ');
        }
      },
    );

    test('the old copy of a replaced file does not take the room of a new '
        'one', () async {
      await w.start(limit: 20000);
      final old = await w.bare('f', 0);
      await w.copy();
      final now = await w.again(old, 1);
      final added = await w.bare('g', 2);
      final over = await w.bare('h', 3);
      await w.copy();
      expect(
        [
          for (final o in [old, now, added, over]) w.holds(o.objectId),
        ],
        [true, true, true, false],
      );
    });

    test(
      'a file moved out of a container that is copied in the same block',
      () async {
        await w.start(limit: 0);
        await w.put(w.a, {
          for (var i = 0; i < 3; i++) '$i': patternBytes(9000, i),
        });
        final box = w.liveFiles().values.first;
        final f = w.a.engine.sql.one(
          'SELECT object_id, size FROM objects WHERE object_id = ?',
          [w.a.stat('0')!.objectId],
        )!;
        final size =
            w.a.engine.sql.one('SELECT size FROM objects WHERE object_id = ?', [
                  box,
                ])!['size']!
                as int;
        w.mirror = await w.a.setMirror(
          kind: MirrorKinds.disk,
          enabled: true,
          filter: MirrorFilter(limit: size + 100),
        );
        final alone = await w.part(patternBytes(9000, 0));
        await w.ops([
          KnownOp('object.reencrypt', {
            'old_object_id': f['object_id'],
            'new_object_id': alone.objectId,
            'fk': alone.fk,
            'parts': alone.partFields,
          }),
        ]);
        expect((await w.copy()).caughtUp, isTrue);
        expect((w.holds(box), w.holds(alone.objectId)), (true, true));
      },
    );

    for (final known in [true, false]) {
      test('a container after a key change stays in state 0 until its files '
          'are collected: ${known ? 'it takes no room' : 'a move that came '
                    'inside a snapshot is still seen'}', () async {
        await w.start(limit: 0);
        await w.put(w.a, {
          for (var i = 0; i < 3; i++) '$i': patternBytes(9000, i),
        });
        final box = w.liveFiles().values.first;
        Map<String, Object?> row(Uint8List id) => w.a.engine.sql.one(
          'SELECT state, size FROM objects WHERE object_id = ?',
          [id],
        )!;
        w.mirror = await w.a.setMirror(
          kind: MirrorKinds.disk,
          enabled: true,
          filter: MirrorFilter(limit: (row(box)['size']! as int) + 9500),
        );
        await w.copy();
        known ? await w.change() : await w.insideSnapshot(w.change);
        final now = w.liveFiles().values.first;
        expect(now, isNot(box));
        expect(row(box)['state'], 0);
        await w.put(w.a, {'new': patternBytes(9000, 9)});
        await w.copy();
        expect((w.holds(box), w.holds(now)), (true, true));
        expect(w.holds(w.a.stat('new')!.objectId!), isTrue);
      });
    }

    test('an object without live files does not take the room; it is copied '
        'when it is live again', () async {
      await w.start(limit: 10000);
      final dead = await w.part(patternBytes(9000, 0));
      await w.ops([dead.addOp()]); // registered without a node
      final state = w.a.engine.sql.one(
        'SELECT state FROM objects WHERE object_id = ?',
        [dead.objectId],
      )!['state'];
      expect(state, 2);
      await w.copy();
      expect(w.holds(dead.objectId), isFalse);
      await w.ops([w.registration(dead, 'again').last]);
      await w.copy();
      expect(w.holds(dead.objectId), isTrue);
    });

    test('a file replaced while its copy is being written', () async {
      await w.start(limit: 10000);
      final old = await w.bare('f', 0);
      late UploadedObject now;
      final store = DiskMirrorStore(
        _HookFs(w.fs, () async {
          await w.bare('new', 1);
          now = await w.again(old, 2);
          await w.gc(old);
        }),
        source: w.channel,
      );
      await w.copy(store);
      expect(w.holds(now.objectId), isTrue);
      await w.expectRestores(w.held(), w.documents());
    });

    test('moves inside a loaded snapshot: the limit leaves out nothing they '
        'moved, also through later moves', () async {
      await w.start(limit: 40000);
      final old = [for (var i = 0; i < 4; i++) await w.bare('f$i', i)];
      await w.copy();
      late UploadedObject once, twice, mid;
      final pair = await w.again(old[3], 16); // before it, not copied
      late UploadedObject chained;
      await w.insideSnapshot(() async {
        await w.bare('new', 9);
        await w.bare('new2', 19);
        await w.bare('new3', 20);
        await w.bare('new4', 21);
        once = await w.again(old[0], 10);
        twice = await w.again(await w.again(old[1], 11), 12);
        mid = await w.again(old[2], 13);
        chained = await w.again(pair, 17);
      });
      final last = await w.again(mid, 14);
      final after = await w.bare('after', 15);
      for (final o in old) {
        await w.gc(o);
      }
      await w.copy();
      expect(
        [
          for (final o in [...old, once, twice, last, chained, after])
            w.holds(o.objectId),
        ],
        [false, false, false, false, true, true, true, true, false],
      );
    });

    for (final readable in [true, false]) {
      test(
        'a repack inside a loaded snapshot'
        '${readable ? '' : ', the old copy cannot be read at first'}',
        () async {
          await w.start(limit: 0);
          await w.put(w.a, {
            for (var i = 0; i < 4; i++) '$i': patternBytes(9000, i),
          });
          final box = w.liveFiles().values.first;
          final size =
              w.a.engine.sql.one(
                    'SELECT size FROM objects WHERE object_id = ?',
                    [box],
                  )!['size']!
                  as int;
          await w.a.setMirror(
            mirrorId: w.mirror,
            kind: MirrorKinds.disk,
            enabled: true,
            filter: MirrorFilter(limit: size + 100),
          );
          await w.copy();
          await w.insideSnapshot(() async {
            for (var i = 10; i < 14; i++) {
              await w.bare('new$i', i); // takes the room
            }
            await w.purge('2');
            await w.purge('3');
            await w.month();
          });
          final now = w.liveFiles()[hexOf(w.a.stat('0')!.nodeId)]!;
          expect(now, isNot(box));
          if (!readable) {
            final path = 'objects/${hexOf(box)}/0.mnm';
            final bytes = w.fs.files[path]!;
            w.fs.files[path] = Uint8List(bytes.length);
            await w.month(); // the channel collects it
            await w.copy();
            expect((w.holds(box), w.holds(now)), (true, false));
            w.fs.files[path] = bytes;
          }
          await w.copy();
          expect(w.holds(now), isTrue);
        },
      );
    }

    for (final rebuilt in [false, true]) {
      test('a container whose files left one by one, the first inside a '
          'snapshot${rebuilt ? ' loaded for a rebuild' : ''}', () async {
        await w.start(limit: 0);
        await w.put(w.a, {
          for (var i = 0; i < 2; i++) '$i': patternBytes(9000, i),
        });
        final box = w.liveFiles().values.first;
        final size =
            w.a.engine.sql.one('SELECT size FROM objects WHERE object_id = ?', [
                  box,
                ])!['size']!
                as int;
        w.mirror = await w.a.setMirror(
          kind: MirrorKinds.disk,
          enabled: true,
          filter: MirrorFilter(limit: size + 100),
        );
        await w.copy();
        late UploadedObject first;
        await w.insideSnapshot(() async {
          // Takes the room: the container no longer counts.
          await w.bare('new', 8);
          await w.bare('new2', 9);
          first = await w.againId(w.a.stat('0')!.objectId!, 0);
        }, rebuilt: rebuilt);
        final second = await w.againId(w.a.stat('1')!.objectId!, 1);
        final after = await w.bare('after', 5);
        await w.copy();
        expect(
          [
            for (final o in [first, second, after]) w.holds(o.objectId),
          ],
          [true, true, false],
        );
      });
    }

    test('a container that replaced another and lost its files replaces '
        'nothing: both copies take room', () async {
      await w.start(limit: 0);
      await w.put(w.a, {
        for (var i = 0; i < 2; i++) '$i': patternBytes(9000, i),
      });
      final box = w.liveFiles().values.first;
      final size =
          w.a.engine.sql.one('SELECT size FROM objects WHERE object_id = ?', [
                box,
              ])!['size']!
              as int;
      w.mirror = await w.a.setMirror(
        kind: MirrorKinds.disk,
        enabled: true,
        filter: MirrorFilter(limit: 2 * size + 100),
      );
      await w.copy();
      await w.change();
      await w.copy();
      final now = w.liveFiles().values.first;
      await w.purge('0');
      await w.purge('1');
      final added = await w.bare('g', 2);
      await w.copy();
      expect(
        [
          for (final o in [box, now, added.objectId]) w.holds(o),
        ],
        [true, true, false],
      );
    });

    test('what the device applies during a run is copied before anything is '
        'removed for it (SYNC-12.1-b)', () async {
      await w.start();
      final old = await w.bare('f', 0);
      await w.copy();
      await w.bare('g', 1);
      late UploadedObject now;
      MirrorStore store() => DiskMirrorStore(
        _HookFs(w.fs, () async {
          now = await w.again(old, 2);
          await w.gc(old);
        }),
        source: w.channel,
      );
      final cut = await w.a.runMirror(w.mirror, store(), maxBlocks: 1);
      expect((cut.caughtUp, cut.removed), (false, 0));
      expect(w.holds(old.objectId), isTrue);
      expect(w.holds(now.objectId), isFalse);
      await w.copy();
      expect(w.holds(old.objectId), isFalse);
      expect(w.holds(now.objectId), isTrue);
    });
  });

  group('a part under an old key (SYNC-12.1-f, SYNC-4.3-g)', () {
    for (final account in [false, true]) {
      test('its object.add comes after the copier has passed it: copied then, '
          'a forgery never; ${account ? 'second account' : 'disk'}', () async {
        await w.start(kind: account ? MirrorKinds.account : MirrorKinds.disk);
        final copies = InMemoryChannelBackend(random: null, chatId: -1003);
        w.channel.peers[copies.chatId] = copies;
        final store = account
            ? ChannelMirrorStore(
                mirror: copies,
                source: w.channel,
                mirrorChatId: copies.chatId,
              )
            : DiskMirrorStore(w.fs, source: w.channel);
        List<Uint8List?> copiesOf(UploadedObject o) => account
            ? [
                for (final m in copies.messages)
                  if (m.fileName == partFileName(o.objectId, 0))
                    copies.documents[m.id],
              ]
            : [
                if (w.holds(o.objectId))
                  w.fs.files['objects/${hexOf(o.objectId)}/0.mnm'],
              ];
        final leaked = (await w.join()).keys; // opened before the change
        await w.rotate();
        final late = await w.part(patternBytes(9000, 1), keys: leaked);
        final real = w.channel.messages.last;
        // The owner of the old key repeats the name with other bytes, and
        // makes an object nobody registers.
        w.channel.post(
          null,
          fileName: real.fileName,
          caption: real.caption,
          bytes: patternBytes(5000, 7),
        );
        final stranger = await w.part(patternBytes(9000, 8), keys: leaked);
        await w.ops(w.registration(await w.part(patternBytes(900, 3)), 'x'));
        await w.copy(store);
        expect((await w.copy(store)).caughtUp, isTrue);
        expect(copiesOf(late), isEmpty);

        await w.ops(w.registration(late, 'late'));
        final forged = w.channel.post(
          null,
          fileName: real.fileName,
          caption: real.caption,
          bytes: patternBytes(5000, 7),
        );
        await w.ops([
          KnownOp('node.create', {
            'node_id': crypto.randomBytes(16),
            'parent_id': null,
            'kind': 1,
            'name': 'after',
            'modified_at': 1,
          }),
        ]);
        expect((await w.copy(store)).caughtUp, isTrue);
        final upto = w.a.engine.sql.one(
          'SELECT max(orig_msg) AS m FROM mirror_entries WHERE loc IS NOT NULL',
        )!['m']!;
        expect(upto, greaterThan(forged));
        expect(copiesOf(late), [w.channel.documents[real.id]]);
        // Copied once, and the position did not go back.
        final again = await w.copy(store);
        expect(again.copied, lessThanOrEqualTo(1)); // `mirror.seen`
        expect(copiesOf(late), hasLength(1));
        expect(copiesOf(stranger), isEmpty);
        // The forgeries are not looked at, and written down, in every run.
        final idle = await w.copy(store);
        expect((idle.copied, idle.filtered), (0, 0));

        final docs = {
          ...w.documents(),
          real.fileName!: w.channel.documents[real.id]!,
        };
        final all = w.liveFiles().keys.toSet();
        await w.expectRestores(all, docs, from: store);
        if (account) {
          await copies.deleteMessages([
            for (final m in copies.messages)
              if (m.fileName != null &&
                  openPartCaption(
                        crypto: crypto,
                        keys: w.a.engine.keys,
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
        } else {
          w.loseMap();
        }
        await w.expectRestores(all, docs, from: store, reason: 'map lost');
      });
    }

    test(
      'a part put off says nothing about the other parts of its object',
      () async {
        await w.start();
        final o = crypto.randomBytes(16);
        Future<int> doc(int i) async => w.channel.post(
          null,
          fileName: partFileName(o, i),
          caption: 'x',
          bytes: patternBytes(500, i),
        );
        final first = await doc(0);
        await w.bare('x', 1);
        await w.copy();
        final second = await doc(1);
        await w.ops([
          KnownOp('object.add', {
            'object_id': o,
            'type': 1,
            'fk': crypto.randomBytes(32),
            'size': 3000 << 20,
            'mime': 'application/octet-stream',
            'padded': false,
            'parts': [
              for (final (i, m) in [first, second].indexed)
                {
                  'msg_id': m,
                  'part_hash': partHash(crypto, patternBytes(500, i)),
                },
            ],
          }),
        ]);
        await w.copy();
        for (var i = 0; i < 2; i++) {
          expect(
            w.fs.files['objects/${hexOf(o)}/$i.mnm'],
            patternBytes(500, i),
            reason: 'part $i',
          );
        }
      },
    );

    test('the filter judges it then, and a message gone from the channel is '
        'not waited for', () async {
      await w.start(limit: 10000);
      final leaked = (await w.join()).keys;
      await w.rotate();
      final a = await w.part(patternBytes(9000, 1), keys: leaked);
      final b = await w.part(patternBytes(9000, 2), keys: leaked);
      final c = await w.part(patternBytes(500, 3), keys: leaked);
      await w.ops(w.registration(await w.part(patternBytes(10, 4)), 'x'));
      await w.copy();
      for (final (i, o) in [a, b, c].indexed) {
        await w.ops(w.registration(o, 'late$i'));
      }
      await w.channel.deleteMessages([c.parts.single.msgId]);
      expect((await w.copy()).caughtUp, isTrue);
      expect(
        [
          for (final o in [a, b, c]) w.holds(o.objectId),
        ],
        [true, false, false],
      );
    });
  });

  group('the store of the mirror and not the database tells what it holds '
      '(SYNC-12.1-g, SYNC-12.1-i)', () {
    /// Limit for two of three files: f1 and f2 in the mirror, x left out.
    Future<List<UploadedObject>> three() async {
      final out = [
        for (final (i, n) in ['f1', 'f2', 'x'].indexed) await w.bare(n, i),
      ];
      await w.copy();
      expect(out.map((o) => w.holds(o.objectId)), [true, true, false]);
      return out;
    }

    /// The key changes for all three, the one left out first.
    Future<List<UploadedObject>> moved(List<UploadedObject> old) async {
      final x = await w.again(old[2], 12);
      return [await w.again(old[0], 10), await w.again(old[1], 11), x];
    }

    Future<void> after(List<UploadedObject> now) async {
      for (var i = 0; i < 3; i++) {
        await w.copy();
        await w.month();
      }
      await w.copy();
      expect(now.map((o) => w.holds(o.objectId)), [true, true, false]);
      await w.expectRestores(w.held(), w.documents());
    }

    for (final account in [false, true]) {
      final where = account ? 'second account' : 'disk';
      test('$where: a run cut before its map batch', () async {
        if (account) w.useAccount();
        await w.start(limit: 20000);
        final old = [
          for (final (i, n) in ['f1', 'f2', 'x'].indexed) await w.bare(n, i),
        ];
        await expectLater(w.copy(_NoMap(w.store)), throwsStateError);
        await after(await moved(old));
      });

      test('$where: the database is from before the run', () async {
        if (account) w.useAccount();
        await w.start(limit: 20000);
        final sql = w.a.engine.sql;
        final old = await three();
        sql.exec('DELETE FROM mirror_entries');
        sql.exec('DELETE FROM mirror_state');
        sql.exec('DELETE FROM mirror_blocks');
        await after(await moved(old));
      });

      test('$where: with an old database nothing is copied twice, and the '
          'new map batch does not take the number of another', () async {
        if (account) w.useAccount();
        await w.start(limit: 20000);
        final sql = w.a.engine.sql;
        await three();
        sql.exec('DELETE FROM mirror_entries');
        sql.exec('DELETE FROM mirror_state');
        sql.exec('DELETE FROM mirror_blocks');
        final there = {
          for (final c in await w.store.enumerate()) c.fileName ?? c.text,
        };
        final copied = <String>[];
        await w.a.runMirror(w.mirror, _Copied(w.store, copied));
        expect(there.intersection(copied.toSet()), isEmpty);
        final numbers = <int>[];
        for (final part in await w.store.mapParts()) {
          final batch = await openMapObject(
            crypto: crypto,
            keys: w.a.engine.keys,
            parts: [part],
          );
          if (batch != null) numbers.add(batch.n);
        }
        expect(numbers, hasLength(greaterThan(1)));
        expect(numbers.toSet(), hasLength(numbers.length));
      });

      test('$where: another device takes the mirror after a key change, '
          'having joined from a snapshot', () async {
        if (account) w.useAccount();
        await w.start(limit: 20000);
        final now = await moved(await three());
        await w.a.snapshotNow();
        final b = await w.open('B', await w.join());
        await b.sync();
        b.engine.enqueue([
          KnownOp('mirror.take', {'mirror_id': w.mirror}),
        ], nowMs: w.nowMs);
        await b.flush();
        for (var i = 0; i < 3; i++) {
          await b.runMirror(w.mirror, w.store);
          await w.month([b]);
        }
        await b.runMirror(w.mirror, w.store);
        await w.a.sync();
        expect(now.map((o) => w.holds(o.objectId)), [true, true, false]);
      });
    }

    test('a copy no map lists is made again: nothing vouches for its '
        'bytes', () async {
      await w.start();
      final o = await w.bare('f', 0);
      await expectLater(w.copy(_NoMap(w.store)), throwsStateError);
      final path = 'objects/${hexOf(o.objectId)}/0.mnm';
      w.fs.files[path] = patternBytes(w.fs.files[path]!.length, 99);
      await w.copy();
      expect(w.fs.files[path], w.documents()[partFileName(o.objectId, 0)]);
    });

    test('a document with the name of a file left out does not make it '
        'held', () async {
      w.useAccount();
      await w.start(limit: 20000);
      final old = await three();
      final x = w.channel.messages.firstWhere(
        (m) => m.fileName == partFileName(old[2].objectId, 0),
      );
      w.account!.post(
        null,
        fileName: x.fileName,
        caption: x.caption,
        bytes: patternBytes(5000, 77),
      );
      await w.copy();
      final now = await w.again(old[2], 12);
      await w.copy();
      expect(w.holds(now.objectId), isFalse);
    });

    test('the same content once more, after its old copy was removed, takes '
        'room', () async {
      await w.start(limit: 20000);
      final o = await w.bare('f', 0);
      await w.copy();
      final now = await w.again(o, 1);
      await w.copy();
      await w.month();
      await w.copy();
      expect((w.holds(o.objectId), w.holds(now.objectId)), (false, true));
      final twin = await w.bare('twin', 0), more = await w.bare('more', 2);
      await w.copy();
      expect((w.holds(twin.objectId), w.holds(more.objectId)), (true, false));
    });

    test('the content of a deleted file uploaded anew is a new file for the '
        'limit', () async {
      await w.start(limit: 20000);
      final f = await w.bare('f', 0);
      await w.bare('g', 1);
      await w.copy();
      await w.purge('f');
      await w.month();
      await w.copy();
      expect(w.holds(f.objectId), isFalse);
      final h = await w.bare('h', 2), again = await w.bare('again', 0);
      await w.copy();
      expect((w.holds(h.objectId), w.holds(again.objectId)), (true, false));
    });

    test('files without a cid are found by their size', () async {
      await w.start(limit: 20000);
      final old = [
        for (final (i, n) in ['f1', 'f2', 'x'].indexed)
          await w.bare(n, i, cid: false),
      ];
      await w.copy();
      expect(old.map((o) => w.holds(o.objectId)), [true, true, false]);
      final inside = w.held();
      for (final (i, o) in old.indexed) {
        await w.again(o, 10 + i);
      }
      for (var i = 0; i < 3; i++) {
        await w.copy();
        await w.month();
      }
      await w.copy();
      expect(w.held(), containsAll(inside));
    });

    test(
      'the old copy of a file that left the folders of the mirror goes',
      () async {
        await w.start();
        final o = await w.bare('f', 0);
        w.a.move('f', 'in');
        await w.a.flush();
        await w.a.setMirror(
          mirrorId: w.mirror,
          kind: MirrorKinds.disk,
          enabled: true,
          filter: MirrorFilter(folders: [w.a.stat('in')!.nodeId]),
        );
        await w.copy();
        expect(w.holds(o.objectId), isTrue);
        w.a.move('in/f', 'out');
        await w.a.flush();
        final now = await w.again(o, 1);
        await w.gc(o);
        final run = await w.copy();
        expect((w.holds(o.objectId), w.holds(now.objectId)), (false, false));
        expect(run.kept, 0);
      },
    );

    test('the room after each key change is the room before', () async {
      for (final batch in [false, true]) {
        if (batch) {
          await w.close();
          w = World();
        }
        await w.start(limit: 20000);
        for (var i = 0; i < 12; i += batch ? 2 : 1) {
          await w.put(w.a, {
            for (var j = i; j < i + (batch ? 2 : 1); j++)
              'f$j': patternBytes(batch ? 4500 : 9000, j),
          });
        }
        await w.copy();
        final had = w.heldBytes;
        expect(had, inInclusiveRange(17000, 20000));
        for (var i = 0; i < 4; i++) {
          final files = w.held();
          await w.change();
          for (var j = 0; j < 3; j++) {
            await w.copy();
            await w.month();
          }
          await w.copy();
          expect(w.held(), containsAll(files));
          expect(w.heldBytes, lessThanOrEqualTo(20000), reason: '$batch $i');
        }
      }
    });

    for (final room in [0, 3000, 12000, 21000, 30000]) {
      test('the disk is full after a key change ($room bytes left): the run '
          'stops and loses nothing, and goes on when there is room', () async {
        await w.start(limit: 30000);
        for (var i = 0; i < 4; i++) {
          await w.put(w.a, {'f$i': patternBytes(9000, i)});
        }
        await w.copy();
        final inside = w.held();
        expect(inside, hasLength(3));
        Map<String, Uint8List> parts() => {
          for (final MapEntry(:key, :value) in w.fs.files.entries)
            if (key.startsWith('objects/')) key: value,
        };
        final had = parts();
        await w.change();
        final disk = _FullFs(w.fs, room);
        final store = DiskMirrorStore(disk, source: w.channel);
        // The channel collects the old objects while the disk stays full.
        for (var i = 0; i < 3; i++) {
          await expectLater(
            w.copy(store),
            throwsA(isA<FileSystemException>()),
            reason: 'run $i',
          );
          final now = parts();
          for (final MapEntry(:key, :value) in had.entries) {
            expect(now[key], value, reason: 'run $i');
          }
          await w.month();
        }
        disk.room = 1 << 30;
        await w.copy(store);
        await w.copy(store);
        expect(w.held(), containsAll(inside));
        expect(w.heldBytes, lessThanOrEqualTo(30000));
        await w.expectRestores(inside, w.documents());
      });
    }

    for (final between in [false, true]) {
      test('a file purged by the term comes back after its old copy was '
          'collected${between ? ', its room taken' : ''}', () async {
        await w.start(limit: 10000);
        final o = await w.bare('f', 0);
        await w.copy();
        final node = w.a.stat('f')!.nodeId;
        await w.ops([
          KnownOp('node.trash', {'node_id': node}),
        ]);
        final now = await w.again(o, 1);
        w.channel.clock += 31 * day;
        w.nowMs = w.channel.clock * 1000;
        await w.ops([
          KnownOp('node.purge', {'node_id': node, 'expired': true}),
        ]);
        await w.copy();
        await w.gc(o);
        await w.copy();
        expect(w.holds(o.objectId), isTrue, reason: 'no copy of the new one');
        if (between) await w.bare('new', 2);
        await w.copy();
        await w.ops([
          KnownOp('node.untrash', {'node_id': node}),
        ]);
        await w.copy();
        expect(w.holds(now.objectId), isTrue);
        expect(w.holds(o.objectId), isFalse);
      });
    }

    test(
      'a container left out earlier that a mirrored file moved into',
      () async {
        await w.start(limit: 0);
        await w.put(w.a, {
          for (var i = 0; i < 3; i++) '$i': patternBytes(9000, i),
        });
        final box = w.liveFiles().values.first;
        await w.copy();
        await w.a.setMirror(
          mirrorId: w.mirror,
          kind: MirrorKinds.disk,
          enabled: true,
          filter: const MirrorFilter(limit: 10000),
        );
        final f = await w.bare('f', 7);
        await w.copy();
        expect((w.holds(box), w.holds(f.objectId)), (false, true));
        final at = w.a.engine.sql.one(
          'SELECT container_off AS o, container_len AS l FROM objects '
          'WHERE container = ? LIMIT 1',
          [box],
        )!;
        await w.ops([
          KnownOp('object.reencrypt', {
            'old_object_id': f.objectId,
            'new_object_id': crypto.randomBytes(16),
            'fk': crypto.randomBytes(32),
            'parts': <Object?>[],
            'in': {'o': box, 'off': at['o'], 'len': at['l']},
          }),
        ]);
        await w.gc(f);
        await w.copy();
        expect((w.holds(box), w.holds(f.objectId)), (true, false));
      },
    );

    test(
      'the replacement is gone from the channel: the old copy stays',
      () async {
        await w.start();
        final o = await w.bare('f', 0);
        await w.copy();
        final now = await w.again(o, 1);
        await w.channel.deleteMessages([now.parts.single.msgId]);
        await w.gc(o);
        expect((await w.copy()).caughtUp, isTrue);
        expect(w.holds(o.objectId), isTrue);
      },
    );
  });

  group('a genuine caption repeated over other bytes (SYNC-12.1-h)', () {
    for (final account in [false, true]) {
      final where = account ? 'second account' : 'disk';
      for (final order in ['after the copy', 'in the same run']) {
        test('$where: a part not registered yet, $order', () async {
          if (account) w.useAccount();
          await w.start();
          final o = await w.part(patternBytes(9000, 2));
          if (order == 'after the copy') await w.a.sync();
          if (order == 'after the copy') await w.copy();
          w.repeat(o);
          await w.ops([]);
          await w.bare('x', 1);
          await w.copy();
          await w.ops(w.registration(o, 'victim'));
          await w.copy();
          if (account) {
            expect(
              w.account!.messages.where(
                (m) => m.fileName == partFileName(o.objectId, 0),
              ),
              hasLength(1),
              reason: 'a repeat does not fill the mirror',
            );
          }
          await w.expectRestores(
            w.liveFiles().keys.toSet(),
            w.documents()
              ..[partFileName(o.objectId, 0)] =
                  w.channel.documents[o.parts.single.msgId]!,
          );
        });
      }

      test(
        '$where: sealed again after it was put off, then repeated',
        () async {
          if (account) w.useAccount();
          await w.start();
          final old = (await w.join()).keys;
          await w.rotate();
          final o = await w.part(patternBytes(9000, 2), keys: old);
          await w.bare('x', 1);
          await w.copy();
          expect(w.holds(o.objectId), isFalse);
          await w.reseal(o);
          w.repeat(o);
          await w.bare('y', 3);
          await w.copy();
          await w.ops(w.registration(o, 'victim'));
          await w.copy();
          await w.expectRestores(
            w.liveFiles().keys.toSet(),
            w.documents()
              ..[partFileName(o.objectId, 0)] =
                  w.channel.documents[o.parts.single.msgId]!,
          );
        },
      );
    }

    test(
      'a part whose bytes are wrong is not written and not read again',
      () async {
        await w.start();
        final o = await w.bare('f', 0);
        final id = o.parts.single.msgId;
        w.channel.documents[id] = patternBytes(
          w.channel.documents[id]!.length,
          77,
        );
        await w.copy();
        expect(w.holds(o.objectId), isFalse);
        final copied = <String>[];
        await w.bare('x', 1);
        await w.a.runMirror(w.mirror, _Copied(w.store, copied));
        expect(copied, isNotEmpty);
        expect(copied, isNot(contains(partFileName(o.objectId, 0))));
      },
    );

    /// A document with the caption of file `f` and other bytes, copied before
    /// `f` is registered with the document after it.
    Future<UploadedObject> foreignFirst() async {
      w.useAccount();
      await w.start();
      final up = await w.part(patternBytes(9000, 2));
      final first = up.parts.single;
      final m = w.channel.byId(first.msgId)!;
      final real = w.channel.documents[first.msgId]!;
      w.channel.documents[first.msgId] = patternBytes(real.length, 77);
      await w.a.sync();
      await w.copy();
      await w.bare('x', 1);
      final id = w.channel.post(
        null,
        fileName: m.fileName,
        caption: m.caption,
        bytes: real,
      );
      await w.ops([
        KnownOp('object.add', {
          ...up.addOp().fields,
          'parts': [
            {'msg_id': id, 'part_hash': first.partHash},
          ],
        }),
        w.registration(up, 'f').last,
      ]);
      await w.copy();
      return up;
    }

    List<int> copies(UploadedObject o) => [
      for (final m in w.account!.messages)
        if (m.fileName == partFileName(o.objectId, 0)) m.id,
    ]..sort();

    Set<String> without(String name) =>
        w.liveFiles().keys.toSet()..remove(hexOf(w.a.stat(name)!.nodeId));

    Map<String, Uint8List> real(UploadedObject o) => w.documents()
      ..[partFileName(o.objectId, 0)] =
          w.channel.documents[w.channel.messages
              .lastWhere((m) => m.fileName == partFileName(o.objectId, 0))
              .id]!;

    test(
      'second account: of two copies the one with the hash is taken',
      () async {
        final o = await foreignFirst();
        expect(copies(o), hasLength(2));
        await w.expectRestores(w.liveFiles().keys.toSet(), real(o));
      },
    );

    test('second account: a foreign copy alone is not taken', () async {
      final o = await foreignFirst();
      await w.account!.deleteMessages([copies(o).last]);
      await w.expectRestores(without('f'), real(o));
    });

    test('second account: of two damaged copies none is taken', () async {
      final o = await foreignFirst();
      final ids = copies(o);
      await w.account!.deleteMessages([ids.first]);
      w.account!.documents[ids.last] = patternBytes(
        w.account!.documents[ids.last]!.length,
        78,
      );
      final m = w.account!.byId(ids.last)!;
      w.account!.post(
        null,
        fileName: m.fileName,
        caption: m.caption,
        bytes: patternBytes(5000, 79),
      );
      await w.expectRestores(without('f'), real(o));
    });

    for (final map in [true, false]) {
      test(
        'snapshots and journal blocks${map ? '' : ', the map lost'}',
        () async {
          await w.start();
          await w.put(w.a, {
            for (var i = 0; i < 60; i++)
              'a file with quite a long name $i': patternBytes(300 + i, i),
          });
          await w.a.snapshotNow();
          await w.copy();
          for (final m in [...w.channel.messages]) {
            final c = m.caption == null
                ? null
                : openPartCaption(
                    crypto: crypto,
                    keys: w.a.engine.keys,
                    entry: ChannelEntry(
                      id: m.id,
                      date: m.date,
                      fileName: m.fileName,
                      caption: m.caption,
                    ),
                  )?.caption;
            if (c == null || c.type == ObjectType.file) continue;
            w.channel.post(
              null,
              fileName: m.fileName,
              caption: m.caption,
              bytes: patternBytes(50, 7),
            );
          }
          final docs = w.fs.files.entries
              .where((e) => e.key.endsWith('.mnm') && e.key.startsWith('obj'))
              .map((e) => (e.key, [...e.value]))
              .toList();
          await w.bare('after', 1);
          await w.copy();
          for (final (path, bytes) in docs) {
            expect(w.fs.files[path], bytes);
          }
          if (!map) w.loseMap();
          await w.a.sync();
        },
      );
    }
  });

  group('service objects uploaded under an old key (SYNC-12.1-f)', () {
    test('a journal block', () async {
      await w.start();
      await w.bare('x', 1);
      final old = (await w.join()).keys;
      await w.rotate();
      final up = await w.bigRecord(old);
      await w.copy();
      expect(w.holds(up.objectId), isTrue);
      await w.expectRestores(w.held(), w.documents());
    });

    test('the snapshot of history.compact: the journal stays until the '
        'mirror holds it', () async {
      await w.start();
      await w.bare('x', 1);
      await w.copy();
      int journal() =>
          w.fs.files.keys.where((k) => k.startsWith('journal/')).length;
      final before = journal();
      final s = await w.compactAcrossChange();
      await w.copy();
      expect(w.holds(s.objectId), isFalse);
      expect(journal(), greaterThan(before));
      await w.expectRestores(w.held(), w.documents());
      final oldest = w.fs.files.keys.firstWhere(
        (k) => k.startsWith('journal/'),
      );
      expect(
        await Reencryptor(
          engine: w.a.engine,
          channel: w.channel,
        ).resealCaptions(),
        greaterThan(0),
      );
      w.repeat(s);
      await w.bare('later', 9);
      await w.copy();
      expect(w.holds(s.objectId), isTrue);
      expect(w.fs.files, isNot(contains(oldest)));
      await w.expectRestores(w.held(), w.documents());
    });
  });

  test('a mirror begun after a compaction whose snapshot it does not hold does '
      'not pass for a whole journal', () async {
    await w.start();
    await w.bare('x', 1);
    await w.compactAcrossChange(copied: false);
    final start = w.a.engine.sql.meta('history_start_msg')! as int;
    await w.channel.deleteMessages([
      for (final m in w.channel.messages)
        if (m.id < start && (m.text?.startsWith('μj') ?? false)) m.id,
    ]);
    await w.copy();
    await expectLater(
      w.expectRestores(const {}, w.documents()),
      throwsA(isNot(isA<TestFailure>())),
    );
  });

  for (final hole in [false, true]) {
    test('the journal goes on from a snapshot before the history start'
        '${hole ? ', but not when the snapshot itself lacks a number' : ''} '
        '(SYNC-12.2-c)', () async {
      await w.start();
      await w.bare('x', 1);
      final b = await w.open('B', await w.join());
      await b.flush();
      w.channel.liveEvents = false;
      final before = w.channel.messages.last.id;
      b.mkdirs('one');
      await b.flush();
      final lost = [
        for (final m in w.channel.messages)
          if (m.id > before) m.id,
      ];
      b.mkdirs('two');
      await b.flush();
      if (hole) await w.channel.deleteMessages(lost);
      await w.a.flush();
      expect(w.a.engine.seenOps.gaps(), hole ? hasLength(1) : isEmpty);
      await w.a.snapshotNow();
      final s = await w.compactAcrossChange();
      await w.copy();
      expect(w.holds(s.objectId), isFalse);
      final restore = w.expectRestores(w.held(), w.documents());
      await (hole
          ? expectLater(restore, throwsA(isA<MirrorHistoryMissing>()))
          : restore);
    });
  }

  test('a snapshot of history.compact without one of its parts does not let '
      'the journal go', () async {
    await w.start();
    await w.bare('x', 1);
    await w.copy();
    final s = await w.compactAcrossChange();
    await Reencryptor(engine: w.a.engine, channel: w.channel).resealCaptions();
    // The caption tells of a second part, which is not in the channel.
    await w.reseal(s, partCount: 2);
    final oldest = w.fs.files.keys.firstWhere((k) => k.startsWith('journal/'));
    await w.bare('later', 9);
    await w.copy();
    expect(w.holds(s.objectId), isTrue);
    expect(w.fs.files, contains(oldest));
  });

  test('a live file sent into a collected container stays; the rotation is '
      'not complete until the file moves into one that is there '
      '(SYNC-4.5-c)', () async {
    await w.start();
    await w.put(w.a, {for (var i = 0; i < 2; i++) '$i': patternBytes(3000, i)});
    final box = w.liveFiles().values.first;
    await w.rotate();
    final file = w.a.engine.sql.one(
      'SELECT object_id, container_off, container_len FROM objects '
      'WHERE object_id = ?',
      [w.a.stat('0')!.objectId],
    )!;
    // A container of the same size that is gone.
    final gone = crypto.randomBytes(16);
    w.a.engine.sql.exec(
      'INSERT INTO objects SELECT ?, type, fk, size, cid, mime, padded, '
      'part_msg_ids, part_hashes, container, container_off, container_len, '
      'created_at, created_by, 3, 1, 0 FROM objects WHERE object_id = ?',
      [gone, box],
    );
    await w.ops([
      KnownOp('object.reencrypt', {
        'old_object_id': file['object_id'],
        'new_object_id': crypto.randomBytes(16),
        'fk': crypto.randomBytes(32),
        'parts': <Object?>[],
        'in': {
          'o': gone,
          'off': file['container_off'],
          'len': file['container_len'],
        },
      }),
    ]);
    expect(w.a.stat('0')!.objectId, file['object_id']);
    expect(w.a.rotationStatus().reencrypted, isFalse);
    for (var i = 0; i < 5 && !w.a.rotationStatus().reencrypted; i++) {
      await w.a.reencrypt();
      await w.a.flush();
    }
    expect(w.a.rotationStatus().remaining, 0);
    expect(w.liveFiles(), hasLength(2));
    expect(w.liveFiles().values.map(hexOf), isNot(contains(hexOf(box))));
  });

  group('the last copy waits for proven bytes (SYNC-12.1-b, SYNC-12.1-g, '
      'SYNC-12.1-h)', () {
    for (final account in [false, true]) {
      final where = account ? 'second account' : 'disk';
      Future<void> begin({int? limit}) async {
        if (account) w.useAccount();
        await w.start(
          limit: limit,
          kind: account ? MirrorKinds.account : MirrorKinds.disk,
        );
      }

      test('$where: the snapshot of history.compact deleted and its caption '
          'repeated', () async {
        await begin();
        await w.bare('x', 1);
        await w.copy();
        final before = w.journalCopies;
        final s = await w.compactAcrossChange(rotated: false);
        await w.drop(s, repeated: true);
        final run = await w.copy();
        expect(run.removed, 0);
        expect(w.journalCopies, greaterThan(before));
        // The false copy is read once.
        final again = _Copied(w.store, []);
        await w.copy(again);
        expect(again.read, 0);
        await w.expectRestores(w.held(), w.documents());
      });

      test('$where: the copy of that snapshot went bad before the journal '
          'goes', () async {
        await begin();
        await w.bare('x', 1);
        final s = await w.compactAcrossChange(
          rotated: false,
          uploaded: (s) async {
            await w.bare('y', 2);
            await w.copy();
            expect(w.holds(s.objectId), isTrue);
            w.spoil(s.objectId);
          },
        );
        final before = w.journalCopies;
        await w.copy();
        expect(w.holds(s.objectId), isTrue);
        expect(w.journalCopies, greaterThan(before));
        // A file on the disk may be read right the next time.
        final again = _Copied(w.store, []);
        await w.copy(again);
        expect(again.read, account ? 0 : 1);
        await w.expectRestores(w.held(), w.documents());
      });

      test('$where: a good snapshot is read back once, and the journal '
          'goes', () async {
        await begin();
        for (var i = 0; i < 4; i++) {
          await w.bare('x$i', i);
        }
        await w.copy();
        final before = w.journalCopies;
        await w.compactAcrossChange(rotated: false);
        final first = _Copied(w.store, []), second = _Copied(w.store, []);
        await w.copy(first);
        expect(w.journalCopies, lessThan(before));
        await w.copy(second);
        expect((first.read, second.read), (1, 0));
        await w.expectRestores(w.held(), w.documents());
      });

      test('$where: a false copy of that snapshot does not keep the real one '
          'out', () async {
        await begin();
        await w.bare('x', 1);
        final s = await w.compactAcrossChange();
        await w.copy();
        expect(w.holds(s.objectId), isFalse);
        await w.reseal(s);
        w.repeat(s);
        await w.bare('later', 9);
        await w.copy();
        final before = w.journalCopies;
        await w.copy();
        if (account) expect(w.journalCopies, lessThan(before));
        await w.expectRestores(w.held(), w.documents());
      });

      for (final cid in [false, true]) {
        test('$where: the heir is gone from the channel, another file has the '
            'same ${cid ? 'content' : 'size and no cid'}', () async {
          await begin();
          final f = await w.bare('f', 1, cid: cid);
          await w.bare('other', cid ? 1 : 2, cid: cid);
          await w.copy();
          final n = await w.again(f, 1);
          await w.drop(n);
          for (var i = 0; i < 3; i++) {
            await w.copy();
            await w.month();
          }
          final run = await w.copy();
          expect(
            w.a.engine.sql.one(
              'SELECT state FROM objects WHERE object_id = ?',
              [f.objectId],
            )!['state'],
            3,
          );
          expect((w.holds(f.objectId), run.kept), (true, 1));
        });
      }

      test('$where: a heir deleted for good may come back: the old copy '
          'waits for it, not for what was moved on', () async {
        await begin(limit: 40000);
        final f = await w.bare('f', 1), g = await w.bare('g', 2);
        await w.bare('other', 1);
        await w.copy();
        final n = await w.again(f, 1);
        await w.again(await w.again(g, 2), 2);
        await w.purge('f');
        await w.drop(n);
        await w.gc(f);
        await w.gc(g);
        final run = await w.copy();
        expect((w.holds(f.objectId), w.holds(g.objectId)), (true, false));
        expect(run.kept, 1);
      });

      test('$where: a file gone from the channel does not make the mirror '
          'grow with each key change of another with its content', () async {
        await begin();
        var f = await w.bare('f', 1);
        await w.drop(await w.bare('gone', 1));
        await w.copy();
        for (var i = 0; i < 4; i++) {
          f = await w.again(f, 1);
          await w.copy();
          await w.month();
          final run = await w.copy();
          expect(w.holds(f.objectId), isTrue);
          expect((run.kept, w.heldBytes), (1, 18000), reason: '$i');
        }
      });

      test('$where: a file the limit left out, with the content of a moved '
          'one, does not keep the old copy for ever', () async {
        await begin(limit: 10000);
        final f = await w.bare('f', 1);
        final twin = await w.bare('twin', 1);
        await w.copy();
        expect(w.holds(twin.objectId), isFalse);
        final n = await w.again(f, 1);
        await w.copy();
        await w.month();
        await w.copy();
        final run = await w.copy();
        expect(
          [
            for (final o in [f, n, twin]) w.holds(o.objectId),
          ],
          [false, true, true],
        );
        expect(run.kept, 0);
      });

      test('$where: the room of an old copy counts while a place of its file '
          'is missing', () async {
        await begin(limit: 20000);
        final f = await w.bare('f', 1);
        await w.bare('other', 1);
        await w.copy();
        await w.drop(await w.again(f, 1));
        await w.copy();
        final after = await w.bare('after', 3);
        await w.copy();
        expect(w.holds(f.objectId), isTrue);
        expect(w.holds(after.objectId), isFalse);
      });

      test('$where: a copy known by its name only is not the new '
          'place', () async {
        await begin();
        final f = await w.bare('f', 1);
        await w.copy();
        final n = await w.part(patternBytes(9000, 1));
        await w.drop(n, repeated: true);
        await w.bare('later', 2);
        await expectLater(w.copy(_NoMap(w.store)), throwsStateError);
        await w.ops([
          KnownOp('object.reencrypt', {
            'old_object_id': f.objectId,
            'new_object_id': n.objectId,
            'fk': n.fk,
            'parts': n.partFields,
          }),
        ]);
        for (var i = 0; i < 3; i++) {
          await w.copy();
          await w.month();
        }
        final run = await w.copy();
        expect((w.holds(f.objectId), run.kept), (true, 1));
      });

      test('$where: the copy of the new place was deleted by hand: the old one '
          'stays until it is made again', () async {
        await begin(limit: 20000);
        final f = await w.bare('f', 1);
        await w.copy();
        final n = await w.again(f, 1);
        await w.copy();
        await w.month();
        await w.erase(n.objectId);
        var run = await w.copy();
        expect((w.holds(f.objectId), run.kept), (true, 1));
        final again = _Copied(w.store, []), after = _Copied(w.store, []);
        run = await w.copy(again);
        expect((w.holds(f.objectId), w.holds(n.objectId)), (false, true));
        expect((run.kept, w.heldBytes), (0, 9000));
        await w.copy(after);
        final name = partFileName(n.objectId, 0);
        expect(again.copied.where((c) => c == name), hasLength(1));
        expect(after.copied, isNot(contains(name)));
        await w.expectRestores(w.held(), w.documents());
      });

      test('$where: an old copy deleted by hand does not stand for the next '
          'one', () async {
        await begin();
        final f = await w.bare('f', 1);
        await w.drop(await w.bare('gone', 1));
        await w.copy();
        final n = await w.again(f, 1);
        await w.copy();
        await w.month();
        await w.copy();
        expect(w.holds(f.objectId), isTrue);
        await w.erase(f.objectId);
        await w.again(n, 1);
        await w.copy();
        await w.month();
        final run = await w.copy();
        expect((w.holds(n.objectId), run.kept), (true, 1));
      });

      test('$where: a new place out of reach now keeps the old copy and is not '
          'copied twice', () async {
        await begin();
        final f = await w.bare('f', 1);
        await w.copy();
        final n = await w.again(f, 1);
        await w.copy();
        await w.month();
        final away = _Away(w.store);
        expect((await w.copy(away)).kept, 1);
        expect(w.holds(f.objectId), isTrue);
        final back = _Copied(w.store, []);
        expect((await w.copy(back)).kept, 0);
        expect((w.holds(f.objectId), w.holds(n.objectId)), (false, true));
        expect(back.copied, isNot(contains(partFileName(n.objectId, 0))));
      });

      test('$where: a new place without a live file, deleted by hand, is made '
          'again when the file comes back', () async {
        await begin(limit: 40000);
        final f = await w.bare('f', 1);
        final node = hexDecode(w.liveFiles().keys.single);
        await w.copy();
        await w.ops([
          KnownOp('node.trash', {'node_id': node}),
        ]);
        final n = await w.again(f, 1);
        await w.copy();
        w.channel.clock += 31 * day;
        w.nowMs = w.channel.clock * 1000;
        await w.ops([
          KnownOp('node.purge', {'node_id': node, 'expired': true}),
        ]);
        await w.erase(n.objectId);
        await w.gc(f);
        for (var i = 0; i < 2; i++) {
          expect((await w.copy()).kept, 1);
          expect((w.holds(f.objectId), w.holds(n.objectId)), (true, false));
        }
        await w.ops([
          KnownOp('node.untrash', {'node_id': node}),
        ]);
        await w.copy();
        expect((w.holds(f.objectId), w.holds(n.objectId)), (false, true));
      });

      test('$where: an old database, and the copy of a live file was deleted '
          'by hand: it is made again', () async {
        await begin();
        final f = await w.bare('f', 1);
        final db = w.newDb();
        await w.dbs.first.backup(db, nPage: -1).drain<void>();
        await w.copy();
        await w.erase(f.objectId);
        final p = await w.open(
          'A again',
          await w.join(),
          db: db,
          device: w.a.engine.deviceId,
        );
        await p.runMirror(w.mirror, w.store);
        expect(w.holds(f.objectId), isTrue);
      });

      test('$where: the hash and not the size in the index tells a whole '
          'place', () async {
        await begin();
        final f = await w.bare('f', 1);
        await w.copy();
        final n = await w.again(f, 1);
        await w.copy();
        w.a.engine.sql.exec(
          'UPDATE objects SET padded = 1 - padded WHERE object_id = ?',
          [n.objectId],
        );
        await w.gc(f);
        expect((await w.copy()).kept, 0);
        expect(w.holds(f.objectId), isFalse);
      });

      if (!account) {
        test('disk: a new place without its caption is not one', () async {
          await begin();
          final f = await w.bare('f', 1);
          await w.copy();
          final n = await w.again(f, 1);
          await w.copy();
          await w.gc(f);
          final path = 'objects/${hexOf(n.objectId)}/0.mnm.cap';
          final caption = w.fs.files.remove(path);
          expect((await w.copy()).kept, 1);
          expect(w.holds(f.objectId), isTrue);
          expect((await w.copy()).kept, 0);
          expect(w.holds(f.objectId), isFalse);
          expect(w.fs.files[path], caption);
        });

        test('disk: a new place cut short is not one', () async {
          await begin();
          final f = await w.bare('f', 1);
          await w.copy();
          final n = await w.again(f, 1);
          await w.copy();
          await w.month();
          final path = 'objects/${hexOf(n.objectId)}/0.mnm';
          final whole = w.fs.files[path]!;
          w.fs.files[path] = Uint8List.sublistView(whole, 0, 100);
          expect((await w.copy()).kept, 1);
          expect(w.holds(f.objectId), isTrue);
          await w.copy();
          expect(w.holds(f.objectId), isFalse);
          expect(w.fs.files[path], whole);
        });
      }

      for (final batch in [false, true]) {
        test('$where: the document of the new ${batch ? 'container' : 'object'}'
            ' was replaced in the channel: the old copy stays, and the false '
            'one is taken once', () async {
          await begin();
          if (batch) {
            await w.put(w.a, {
              for (var i = 0; i < 3; i++) '$i': patternBytes(3000, i),
            });
          } else {
            await w.bare('f', 1);
          }
          final docs = w.documents();
          await w.copy();
          final old = w.liveFiles().values.first;
          await w.change();
          final now = w.liveFiles().values.first;
          await w.edit(now);
          await w.copy();
          await w.month();
          expect((await w.copy()).kept, 1);
          final name = partFileName(old, 0);
          expect(w.goodCopies({name: docs[name]!}), {name});
          expect(w.holds(now), isFalse);
          for (var i = 0; i < 2; i++) {
            final s = _Copied(w.store, []);
            expect((await w.copy(s)).kept, 1);
            expect(s.read, 0);
            expect(s.copied, isNot(contains(partFileName(now, 0))));
          }
          // The restore says that the file is not in the mirror.
          await w.expectRestores({}, w.documents());
        });
      }

      test('$where: a file with other bytes in the channel does not make the '
          'mirror grow with each key change of its content', () async {
        await begin();
        var f = await w.bare('f', 1);
        await w.copy();
        final twin = await w.bare('twin', 1);
        await w.edit(twin.objectId);
        for (var i = 0; i < 4; i++) {
          f = await w.again(f, 1);
          await w.copy();
          await w.month();
          final run = await w.copy();
          expect(w.holds(f.objectId), isTrue);
          expect((run.kept, w.heldBytes), (1, 18000), reason: '$i');
        }
      });

      test('$where: an old copy stands for the next one only with the right '
          'bytes, read once', () async {
        await begin();
        final f = await w.bare('f', 1);
        await w.drop(await w.bare('gone', 1));
        await w.copy();
        Future<(UploadedObject, int)> next(UploadedObject o) async {
          final n = await w.again(o, 1);
          await w.copy();
          await w.month();
          final s = _Copied(w.store, []);
          await w.copy(s);
          return (n, s.read);
        }

        final (n1, _) = await next(f);
        final (n2, first) = await next(n1);
        // In a second account the new place is read as well.
        expect(first, account ? 2 : 1);
        expect((w.holds(f.objectId), w.holds(n1.objectId)), (true, false));
        final (n3, second) = await next(n2);
        expect(second, account ? 1 : 0);
        expect(w.holds(n2.objectId), isFalse);
        if (account) return;
        // The folder was written to by somebody else: read again.
        w.spoil(f.objectId, sameSize: true);
        w.fs.files['meta/other'] = Uint8List(1);
        final (_, third) = await next(n3);
        expect(third, 1);
        expect(w.holds(n3.objectId), isTrue);
        expect(w.a.engine.sql.select('SELECT * FROM mirror_checked'), [
          containsPair('ok', 0),
        ]);
      });

      test('$where: an old copy with other bytes does not stand for the next '
          'one', () async {
        await begin();
        final f = await w.bare('f', 1);
        await w.drop(await w.bare('gone', 1));
        await w.copy();
        w.spoil(f.objectId, sameSize: true);
        final n = await w.again(f, 1);
        await w.copy();
        await w.month();
        await w.copy();
        await w.again(n, 1);
        await w.copy();
        await w.month();
        // The bad file on a disk stays, and is not read again.
        for (var i = 0; i < 2; i++) {
          final s = _Copied(w.store, []);
          expect((await w.copy(s)).kept, account ? 1 : 2);
          expect(w.holds(n.objectId), isTrue);
          if (i == 1) expect(s.read, 0);
        }
      });

      for (final text in ['', 'x']) {
        test('$where: the caption of the copy of the snapshot of '
            'history.compact is "$text": the journal stays', () async {
          await begin();
          await w.bare('x', 1);
          await w.compactAcrossChange(
            rotated: false,
            uploaded: (s) async {
              await w.bare('y', 2);
              await w.copy();
              expect(w.holds(s.objectId), isTrue);
              await w.captionInMirror(s.objectId, text);
            },
          );
          final before = w.journalCopies;
          await w.copy();
          expect(w.journalCopies, greaterThan(before));
          await w.expectRestores(w.held(), w.documents());
        });
      }

      test('$where: a snapshot of the state after a key change, wrapped under '
          'the old key, does not let the journal go', () async {
        await begin();
        await w.bare('x', 1);
        final keys = (await w.join()).keys;
        await w.rotate();
        await w.copy();
        final e = w.a.engine;
        final upto = e.appliedUpto;
        final hash = e.stateHash();
        final s = await uploadObject(
          crypto: crypto,
          keys: keys,
          channel: w.channel,
          type: ObjectType.indexSnapshot,
          data: e.buildSnapshot(sqlite3, appVersion: 't'),
          mime: 'application/octet-stream',
          mtimeMs: 0,
        );
        await w.ops([
          KnownOp('checkpoint', {
            'upto_msg': upto,
            'rules_version': e.rulesVersion,
            'state_hash': hash,
          }),
          KnownOp('history.compact', {
            'snapshot_object': s.objectId,
            'upto_msg': upto,
            'state_hash': hash,
          }),
        ]);
        await w.reseal(s);
        final before = w.journalCopies;
        await w.copy();
        expect(w.holds(s.objectId), isTrue);
        expect(w.journalCopies, greaterThan(before));
        await w.expectRestores(w.held(), w.documents());
      });

      test('$where: a part whose caption was emptied in the channel is '
          'restored by the index (SYNC-12.2-c)', () async {
        await begin();
        final f = await w.bare('f', 1);
        await w.channel.editCaption(f.parts.single.msgId, '');
        await w.copy();
        if (account) {
          await w.expectRestores(w.held(), w.documents());
          return;
        }
        final into = InMemoryChannelBackend(random: null, chatId: -1002)
          ..injectFailure(const NetworkError('cut'), op: 'pinned');
        await expectLater(
          w.expectRestores(w.held(), w.documents(), into: into),
          throwsA(isA<NetworkError>()),
        );
        // The part is there: the second attempt finds it.
        final r = await w.expectRestores(w.held(), w.documents(), into: into);
        expect(r.uploadedParts, 0);
      });

      for (final gone in [false, true]) {
        test('$where: the copy of a repacked container is '
            '${gone ? 'gone' : 'not readable'}: the limit lets its '
            'replacement in', () async {
          await begin(limit: 15000);
          await w.put(w.a, {
            for (var i = 0; i < 4; i++) '$i': patternBytes(3000, i),
          });
          await w.copy();
          final box = w.liveFiles().values.first;
          await w.purge('0');
          await w.purge('1');
          await w.month();
          final now = w.liveFiles().values.first;
          expect(hexOf(now), isNot(hexOf(box)));
          gone ? await w.erase(box) : w.spoil(box);
          await w.copy();
          expect(w.holds(now), isTrue);
          if (gone) {
            expect(
              w.a.engine.sql.select(
                'SELECT removed FROM mirror_entries WHERE object_id = ?',
                [box],
              ),
              [
                {'removed': 1},
              ],
            );
          }
        });
      }

      for (final live in [true, false]) {
        test('$where: a file of `state` 4 keeps an old copy of its content '
            '${live ? 'no longer than another place is missing' : 'while there '
                      'is no other place, and only one'}', () async {
          await begin(limit: 20000);
          w.outside(await w.bare('lost', 1));
          final f = await w.bare('f', 1);
          await w.copy();
          final n = await w.again(f, 1);
          await w.copy();
          if (!live) await w.purge('f');
          await w.gc(f);
          if (!live) await w.gc(n);
          expect((await w.copy()).kept, live ? 0 : 1);
          expect((w.holds(f.objectId), w.holds(n.objectId)), (!live, live));
          final after = await w.bare('after', 5);
          await w.copy();
          expect(w.holds(after.objectId), isTrue);
        });
      }

      for (final cid in [true, false]) {
        test('$where: a file of the same size is no place instead of one of '
            '`state` 4, the old copy ${cid ? 'has' : 'has no'} cid', () async {
          await begin(limit: 20000);
          final f = await w.bare('f', 1, cid: cid);
          await w.bare('other', 2, cid: !cid);
          await w.copy();
          w.outside(await w.again(f, 1));
          await w.gc(f);
          expect((await w.copy()).kept, 1);
          expect(w.holds(f.objectId), isTrue);
          // Its room is not free. Without a cid `after` may be its heir.
          if (!cid) return;
          final after = await w.bare('after', 5);
          await w.copy();
          expect(w.holds(after.objectId), isFalse);
        });
      }

      for (final collected in [false, true]) {
        test('$where: a container with the same content is a place instead of '
            'one of `state` 4${collected ? ', not when that file is '
                      'collected' : ''}', () async {
          await begin();
          await w.put(w.a, {
            'x': patternBytes(9000, 1),
            'y': patternBytes(9000, 2),
          });
          final x = w.a.stat('x')!.objectId!, y = w.a.stat('y')!.objectId!;
          final sql = w.a.engine.sql;
          expect(
            sql.select(
              'SELECT DISTINCT container FROM objects WHERE container IS NOT '
              'NULL AND object_id IN (?, ?)',
              [x, y],
            ),
            hasLength(1),
          );
          // Found by its size.
          sql.exec('UPDATE objects SET cid = NULL WHERE object_id = ?', [y]);
          final f = await w.bare('f', 1);
          await w.copy();
          w.outside(await w.again(f, 1));
          if (collected) {
            sql.exec('UPDATE objects SET state = 3 WHERE object_id = ?', [x]);
          }
          await w.gc(f);
          expect((await w.copy()).kept, collected ? 1 : 0);
          expect(w.holds(f.objectId), collected);
        });
      }

      for (final harm in ['none', 'erased', 'spoiled']) {
        test('$where: the place instead of one of `state` 4 is looked at, '
            'also outside the folders of the mirror: $harm', () async {
          await begin();
          final lost = await w.bare('lost', 1), f = await w.bare('f', 1);
          w.a.move('lost', 'in');
          w.a.move('f', 'in');
          await w.a.flush();
          await w.a.setMirror(
            mirrorId: w.mirror,
            kind: account ? MirrorKinds.account : MirrorKinds.disk,
            enabled: true,
            filter: MirrorFilter(folders: [w.a.stat('in')!.nodeId]),
          );
          w.outside(lost);
          await w.copy();
          final n = await w.again(f, 1);
          await w.copy();
          expect(w.holds(n.objectId), isTrue);
          w.a.move('in/f', 'out');
          await w.a.flush();
          await w.gc(f);
          if (harm == 'erased') await w.erase(n.objectId);
          if (harm == 'spoiled') w.spoil(n.objectId);
          expect((await w.copy()).kept, harm == 'none' ? 0 : 1);
          expect(w.holds(f.objectId), harm != 'none');
        });
      }

      test('$where: a proven copy deleted while another was being read keeps '
          'the old one', () async {
        await begin();
        final f = await w.bare('f', 1), g = await w.bare('g', 2);
        await w.copy();
        final n = await w.again(f, 1);
        await w.again(g, 2);
        await w.copy();
        await w.gc(f);
        await w.gc(g);
        final s = _Copied(w.store, [])
          ..onRead = (i) async {
            if (i == 2) await w.erase(n.objectId);
          };
        expect((await w.copy(s)).kept, account ? 1 : 0);
        expect(w.holds(f.objectId), account);
      });

      if (account) {
        // Both are places of the content of f.
        Future<UploadedObject> two() async {
          await begin();
          final f = await w.bare('f', 1);
          await w.bare('twin', 1);
          await w.copy();
          await w.again(f, 1);
          await w.copy();
          await w.gc(f);
          return f;
        }

        for (final error in <ChannelException>[
          const NetworkError('away'),
          const FloodWait(30),
          const AccountRestricted(RestrictionKind.spam),
        ]) {
          test('second account: reading the new places is cut by '
              '${error.runtimeType}: nothing is read twice', () async {
            final f = await two();
            final cut = _Copied(w.store, [])
              ..onRead = (i) async => i >= 2 ? throw error : null;
            if (error is NetworkError) {
              expect((await w.copy(cut)).kept, 1);
            } else {
              await expectLater(w.copy(cut), throwsA(error));
            }
            expect(w.holds(f.objectId), isTrue);
            // The mirror has a new message, and the process starts again.
            w.account!.post('hello');
            final db = w.newDb();
            await w.dbs.first.backup(db, nPage: -1).drain<void>();
            final p = await w.open(
              'A again',
              await w.join(),
              db: db,
              device: w.a.engine.deviceId,
            );
            final next = _Copied(w.store, []);
            expect((await p.runMirror(w.mirror, next)).kept, 0);
            expect((w.holds(f.objectId), next.read), (false, 1));
          });
        }

        for (final box in [true, false]) {
          test('second account: a flood pause while '
              '${box ? 'a container' : 'the snapshot of history.compact'} is '
              'read ends the run', () async {
            await begin();
            await w.put(w.a, {
              for (var i = 0; i < 4; i++) '$i': patternBytes(3000, i),
            });
            await w.copy();
            if (box) {
              await w.purge('0');
              await w.purge('1');
              await w.month();
            } else {
              await w.compactAcrossChange(rotated: false);
            }
            w.account!.injectFailure(
              const FloodWait(30),
              op: box ? 'download' : 'readRange',
            );
            await expectLater(w.copy(), throwsA(isA<FloodWait>()));
          });
        }

        test('second account: a database from before the check reads the new '
            'places', () async {
          final f = await two();
          w.a.engine.sql.exec('DROP TABLE mirror_checked');
          final db = w.newDb();
          await w.dbs.first.backup(db, nPage: -1).drain<void>();
          final p = await w.open(
            'A again',
            await w.join(),
            db: db,
            device: w.a.engine.deviceId,
          );
          final s = _Copied(w.store, []);
          await p.runMirror(w.mirror, s);
          expect((w.holds(f.objectId), s.read), (false, 2));
        });

        test('second account: a new copy is read from the server, and no local '
            'copy of it is left', () async {
          await two();
          w.account!.forgotten.clear();
          await w.copy();
          final seen = w.account!.forgotten;
          expect(seen, hasLength(4));
          expect(seen.toSet(), hasLength(2));
        });

        test('second account: a false copy that may not be deleted is not read '
            'again and is no place', () async {
          await begin();
          final f = await w.bare('f', 1);
          await w.copy();
          final n = await w.again(f, 1);
          await w.edit(n.objectId);
          await w.copy();
          await w.gc(f);
          w.account!.injectFailure(
            const ChannelError(400, 'no right'),
            op: 'delete',
            times: 9,
          );
          for (var i = 0; i < 3; i++) {
            final s = _Copied(w.store, []);
            expect((await w.copy(s)).kept, 1);
            expect((s.read, w.holds(f.objectId)), (i == 0 ? 1 : 0, true));
            expect(w.holds(n.objectId), isTrue);
          }
          w.account!.clearFailures();
          expect((await w.copy()).kept, 1);
          expect((w.holds(f.objectId), w.holds(n.objectId)), (true, false));
        });
      }

      for (final old in [false, true]) {
        test('$where: a repacked container is read back once, also after a '
            'restart${old ? ' with a database of before' : ''}', () async {
          await begin();
          await w.put(w.a, {
            for (var i = 0; i < 4; i++) '$i': patternBytes(3000, i),
          });
          await w.copy();
          for (var i = 0; i < 3; i++) {
            await w.purge('$i');
          }
          await w.month();
          final reads = <int>[];
          Future<void> run(Profile p) async {
            final s = _Copied(w.store, []);
            await p.runMirror(w.mirror, s);
            reads.add(s.read);
          }

          await run(w.a);
          final db = w.newDb();
          await w.dbs.first.backup(db, nPage: -1).drain<void>();
          if (old) db.execute('DROP TABLE mirror_inside');
          final p = await w.open(
            'A again',
            await w.join(),
            db: db,
            device: w.a.engine.deviceId,
          );
          await run(p);
          await run(p);
          expect(reads, [1, old ? 1 : 0, 0]);
        });
      }

      test('$where: a repacked container with other bytes in the mirror tells '
          'nothing', () async {
        await begin();
        await w.put(w.a, {
          for (var i = 0; i < 4; i++) '$i': patternBytes(3000, i),
        });
        await w.copy();
        final box = w.liveFiles().values.first;
        for (var i = 0; i < 3; i++) {
          await w.purge('$i');
        }
        await w.month();
        w.spoil(box);
        final reads = <int>[];
        for (var i = 0; i < 2; i++) {
          final s = _Copied(w.store, []);
          await w.copy(s);
          reads.add(s.read);
        }
        // A file on the disk may be read right the next time.
        if (account) expect(reads.last, 0);
        expect(reads.first, greaterThan(0));
        expect(w.a.engine.sql.select('SELECT * FROM mirror_inside'), isEmpty);
      });
    }
  });

  final from = int.tryParse(Platform.environment['FROM'] ?? '') ?? 1;
  final runs = int.tryParse(Platform.environment['RUNS'] ?? '') ?? 20;
  for (var seed = from; seed < from + runs; seed++) {
    test('random history $seed: nothing mirrored is lost (SYNC-12.1-f, '
        'SYNC-12.1-g, SYNC-12.2-d)', () async {
      final rnd = Random(seed);
      final limit = rnd.nextInt(3) == 0 ? null : 3000 + rnd.nextInt(20000);
      final account = rnd.nextInt(3) == 0;
      if (account) w.useAccount();
      await w.start(
        limit: limit,
        kind: account ? MirrorKinds.account : MirrorKinds.disk,
      );
      // In every other history messages disappear from the channel.
      var losing = rnd.nextBool();
      final gone = <String>{}, edited = <String>{};
      // Its keys stay old after a rotation: uploads under the old key.
      final leaked = <KeyRing>[];
      final waiting = <UploadedObject>[];
      final docs = <String, Uint8List>{};
      final log = <String>['limit $limit, account $account, losing $losing'];
      final names = <String>[];
      var n = 0;
      // Files the mirror ever held; its tables as a database copied then has
      // them, and no tables at all for a device that takes the mirror.
      final ever = <String>{};
      const tables = [
        'mirror_entries',
        'mirror_blocks',
        'mirror_state',
        'mirror_checked',
      ];
      final saved = <Map<String, List<List<Object?>>>>[
        {for (final t in tables) t: []},
      ];
      final binned = <Uint8List>[];
      // Where the bytes of a file have ever been, and the files of which the
      // mirror had the right ones.
      final homes = <String, Set<String>>{};
      final safe = <String>{};
      void look() {
        w.documents().forEach((k, v) => docs.putIfAbsent(k, () => v));
        final good = w.goodCopies(docs);
        w.liveFiles().forEach((node, unit) {
          (homes[node] ??= {}).add(partFileName(unit, 0));
          if (homes[node]!.any(good.contains)) {
            safe.add(node);
          } else {
            expect(safe, isNot(contains(node)), reason: 'lost, $log');
          }
        });
      }

      // The message of a file, or of the last snapshot, is deleted, maybe
      // with its caption posted again over other bytes; or its document is
      // replaced.
      Future<void> lose() async {
        look();
        final snapshot = w.a.engine.sql.local('compact_snapshot') as List?;
        final names = {
          for (final u in w.liveFiles().values) partFileName(u, 0),
          if (snapshot != null) partFileName(snapshot[1] as Uint8List, 0),
        }.toList();
        if (names.isEmpty) return;
        final name = names[rnd.nextInt(names.length)];
        final m = w.channel.messages
            .where((m) => m.fileName == name)
            .firstOrNull;
        if (m == null) return;
        if (rnd.nextInt(3) == 0) {
          log.add('edited');
          gone.add(name);
          edited.add(name);
          await w.edit(hexDecode(name.split('.').first));
          return;
        }
        final again = rnd.nextBool();
        log.add('lost${again ? ' and repeated' : ''}');
        gone.add(name);
        final bytes = Uint8List.fromList(w.channel.documents[m.id]!)..last ^= 1;
        await w.channel.deleteMessages([m.id]);
        if (again) {
          w.channel.post(
            null,
            fileName: m.fileName,
            caption: m.caption,
            bytes: bytes,
          );
        }
      }

      Future<void> mirror({bool last = false}) async {
        look();
        if (losing && rnd.nextInt(3) == 0) await lose();
        ever.addAll(w.held());
        if (!last && rnd.nextInt(4) == 0) {
          log.add('cut');
          try {
            await w.copy(_NoMap(w.store));
          } on StateError {
            // its copies stay
          }
          ever.addAll(w.held());
          return;
        }
        var run = await w.copy();
        if (!last && rnd.nextInt(4) == 0) return;
        for (var i = 0; i < 3 && !run.caughtUp; i++) {
          run = await w.copy();
        }
        expect(run.caughtUp, isTrue, reason: '$log');
        look();
        final live = {
          for (final MapEntry(:key, :value) in w.liveFiles().entries)
            if (!gone.contains(partFileName(value, 0))) key,
        };
        ever.addAll(w.held());
        expect(w.held(), containsAll(ever.intersection(live)), reason: '$log');
        if (limit == null) expect(w.held(), containsAll(live), reason: '$log');
      }

      // The maintenance stops when the last snapshot is not in the channel.
      Future<void> month() async {
        try {
          await w.month();
        } on ChannelNotFound {
          if (gone.isEmpty) rethrow;
        }
      }

      Future<void> change() async {
        leaked.add((await w.join()).keys);
        await w.change(whole: gone.isEmpty);
        look();
      }

      await w.put(w.a, {names.also('f${n++}'): patternBytes(700, seed)});
      if (rnd.nextBool()) await change();
      final steps = 12 + rnd.nextInt(14);
      for (var i = 0; i < steps; i++) {
        switch (rnd.nextInt(28)) {
          case 0 || 1 || 2:
            log.add('put');
            await w.put(w.a, {
              names.also('f${n++}'): patternBytes(
                300 + rnd.nextInt(4000),
                seed * 100 + n,
              ),
            });
          case 3 || 4:
            log.add('batch');
            await w.put(w.a, {
              for (var j = 0; j < 3; j++)
                names.also('f${n++}'): patternBytes(
                  300 + rnd.nextInt(2000),
                  seed * 100 + n,
                ),
            });
          case 5 || 6:
            if (names.isEmpty) break;
            log.add('purge');
            await w.purge(names.removeAt(rnd.nextInt(names.length)));
          case 7 || 8 || 9:
            if (leaked.isEmpty) break;
            log.add('old part');
            waiting.add(
              await w.part(
                patternBytes(300 + rnd.nextInt(3000), seed * 100 + n++),
                keys: leaked[rnd.nextInt(leaked.length)],
              ),
            );
          case 10 || 11:
            if (waiting.isEmpty) break;
            log.add('registered');
            final o = waiting.removeAt(rnd.nextInt(waiting.length));
            await w.ops(w.registration(o, names.also('f${n++}')));
          case 12:
            final inside = rnd.nextBool();
            log.add('rotate${inside ? ' inside a snapshot' : ''}');
            inside ? await w.insideSnapshot(change) : await change();
          case 13:
            log.add('month');
            await month();
          case 18 || 19:
            if (names.isEmpty) break;
            log.add('purged by the term');
            final node = w.a
                .stat(names.removeAt(rnd.nextInt(names.length)))!
                .nodeId;
            await w.ops([
              KnownOp('node.trash', {'node_id': node}),
            ]);
            if (rnd.nextBool()) await change();
            w.channel.clock += 31 * day;
            w.nowMs = w.channel.clock * 1000;
            await w.ops([
              KnownOp('node.purge', {'node_id': node, 'expired': true}),
            ]);
            binned.add(node);
          case 20 || 21:
            if (binned.isEmpty) break;
            log.add('late untrash');
            await w.ops([
              KnownOp('node.untrash', {
                'node_id': binned.removeAt(rnd.nextInt(binned.length)),
              }),
            ]);
          case 22:
            if (leaked.isEmpty) break;
            log.add('old block');
            await w.bigRecord(leaked.last);
          case 23:
            log.add('compacted across a key change');
            leaked.add((await w.join()).keys);
            await w.compactAcrossChange();
            if (rnd.nextBool()) {
              await Reencryptor(
                engine: w.a.engine,
                channel: w.channel,
              ).resealCaptions();
            }
          case 24:
            log.add('database copied');
            saved.add({
              for (final t in tables)
                t: [
                  for (final r in w.a.engine.sql.select('SELECT * FROM $t'))
                    r.values,
                ],
            });
          case 25:
            final back = saved[rnd.nextInt(saved.length)];
            log.add('database of then, ${back['mirror_entries']!.length}');
            back.forEach((t, rows) {
              w.a.engine.sql.exec('DELETE FROM $t');
              for (final r in rows) {
                w.a.engine.sql.exec(
                  'INSERT INTO $t VALUES (${r.map((_) => '?').join(',')})',
                  r,
                );
              }
            });
          case 26 || 27:
            log.add('captions repeated');
            final own = [
              for (final m in w.channel.messages)
                // Not of an orphan: its adoption (SYNC-10) may take the
                // repeated document for the real one.
                if (m.caption != null &&
                    !waiting.any(
                      (o) => m.fileName == partFileName(o.objectId, 0),
                    ))
                  m,
            ];
            for (var j = 0; j < 3 && own.isNotEmpty; j++) {
              final m = own[rnd.nextInt(own.length)];
              w.channel.post(
                null,
                fileName: m.fileName,
                caption: m.caption,
                // The header stays: a check of the channel expects one.
                bytes: Uint8List.fromList(w.channel.documents[m.id]!)
                  ..last ^= 1,
              );
            }
          default:
            log.add('mirror');
            await mirror();
        }
        look();
      }
      // Every history ends with a full limit, three key changes and GC: the
      // mirror is not larger after any of them.
      await mirror();
      losing = false;
      var size = 1 << 60;
      for (var i = 0; i < 3; i++) {
        await change();
        w.documents().forEach((k, v) => docs.putIfAbsent(k, () => v));
        if (rnd.nextBool()) await mirror();
        await month();
        w.documents().forEach((k, v) => docs.putIfAbsent(k, () => v));
        await mirror(last: true);
        await month();
        await mirror(last: true);
        expect(
          w.knownBytes,
          lessThanOrEqualTo(max(size, limit ?? size)),
          reason: '$log',
        );
        size = w.knownBytes;
      }
      await mirror(last: true);
      await w.a.sync();
      look();
      final good = w.goodCopies(docs);
      final inside = {
        for (final MapEntry(:key, :value) in w.liveFiles().entries)
          if (good.contains(partFileName(value, 0))) key,
      };
      await w.expectRestores(
        inside,
        docs,
        edited: account ? edited : const {},
        reason: '$log',
      );
      if (account) return; // restored into the mirror channel itself
      w.loseMap();
      await w.expectRestores(inside, docs, reason: 'map lost, $log');
    });
  }
}

extension on List<String> {
  String also(String s) {
    add(s);
    return s;
  }
}
