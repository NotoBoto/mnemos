/// Simulated channel and devices for journal tests (stage 2b). Stage 2d's
/// InMemoryChannelBackend replaces the channel part; the device logic here
/// is the engine contract: ingest in order, one record in flight.
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sqlite3/sqlite3.dart';

import 'crypto_env.dart';

/// A shared channel and the master keys of the storage (the "user"). It
/// is also the [StorageChannel] of the stage-2c maintenance code.
final class SimNet implements StorageChannel {
  SimNet({int seed = 1}) : rnd = Random(seed) {
    storageId = bytes(16);
    masters[1] = bytes(32);
  }

  final Random rnd;
  late final Uint8List storageId;
  final List<ChannelMessage> messages = [];
  final Map<String, Uint8List> blocks = {};

  /// Document contents by message id.
  final Map<int, Uint8List> documents = {};
  final Set<int> pinned = {};

  /// Every deleted message id (for assertions).
  final List<int> deleted = [];

  /// MK bytes by version, as the user could unlock them with the password.
  final Map<int, Uint8List> masters = {};

  /// Telegram server clock (seconds). Every message gets a later date.
  int clock = 1765700000;

  Uint8List bytes(int n) =>
      Uint8List.fromList(List<int>.generate(n, (_) => rnd.nextInt(256)));

  Uint8List id() => bytes(16);

  int get top => messages.isEmpty ? 0 : messages.last.id;

  int _lastId = 0;

  int post(
    String? text, {
    int advance = 1,
    String? fileName,
    String? caption,
    Uint8List? bytes,
  }) {
    clock += advance;
    // Ids grow, not always by one, and are never reused after a deletion.
    final id = (_lastId > top ? _lastId : top) + 1 + rnd.nextInt(3);
    _lastId = id;
    messages.add(
      ChannelMessage(
        id: id,
        date: clock,
        text: text,
        fileName: fileName,
        caption: caption,
      ),
    );
    if (bytes != null) documents[id] = bytes;
    return id;
  }

  ChannelEntry _entry(ChannelMessage m) => ChannelEntry(
    id: m.id,
    date: m.date,
    text: m.text,
    fileName: m.fileName,
    caption: m.caption,
    pinned: pinned.contains(m.id),
  );

  ChannelMessage? byId(int id) => messages.where((m) => m.id == id).firstOrNull;

  // ------------------------------------------------------- StorageChannel

  @override
  Future<int> sendDocument(
    String fileName,
    Uint8List bytes, {
    String? caption,
  }) async => post(null, fileName: fileName, caption: caption, bytes: bytes);

  /// Test hook: changes what a download returns (a damaged transfer).
  Uint8List Function(int msgId, Uint8List bytes)? onDownload;

  @override
  Future<Uint8List> downloadDocument(int msgId) async {
    final b = documents[msgId];
    if (b == null || byId(msgId) == null) {
      throw StateError('no document $msgId');
    }
    final hook = onDownload;
    return hook == null ? b : hook(msgId, Uint8List.fromList(b));
  }

  @override
  Future<void> editCaption(int msgId, String caption) async {
    final i = messages.indexWhere((m) => m.id == msgId);
    final m = messages[i];
    messages[i] = ChannelMessage(
      id: m.id,
      date: m.date,
      text: m.text,
      fileName: m.fileName,
      caption: caption,
    );
  }

  @override
  Future<void> setPinned(int msgId, {required bool pinned}) async {
    if (pinned) {
      this.pinned.add(msgId);
    } else {
      this.pinned.remove(msgId);
    }
  }

  @override
  Future<List<int>> pinnedMessages() async => [
    for (final m in messages)
      if (pinned.contains(m.id)) m.id,
  ];

  @override
  Future<List<ChannelEntry?>> getMessages(List<int> ids) async {
    if (ids.length > StorageChannel.batch) throw StateError('batch too big');
    return [
      for (final id in ids)
        if (byId(id) case final m?) _entry(m) else null,
    ];
  }

  @override
  Future<List<ChannelEntry>> history({
    int afterId = 0,
    int limit = StorageChannel.batch,
  }) async => [
    for (final m in messages.where((m) => m.id > afterId).take(limit))
      _entry(m),
  ];

  @override
  Future<void> deleteMessages(List<int> ids) async {
    if (ids.length > StorageChannel.batch) throw StateError('batch too big');
    for (final id in ids) {
      if (messages.any((m) => m.id == id)) deleted.add(id);
      messages.removeWhere((m) => m.id == id);
      documents.remove(id);
      pinned.remove(id);
    }
  }

  /// A file part or other document (apply does not read it).
  int postDocument() => post(null);

  KeyRing ringFor(int upToVersion) {
    final ring = KeyRing(crypto, currentVersion: 1);
    for (var v = 1; v <= upToVersion; v++) {
      if (masters.containsKey(v)) {
        ring.addMaster(v, crypto.secureCopy(Uint8List.fromList(masters[v]!)));
      }
    }
    ring.switchCurrent(upToVersion);
    return ring;
  }

  Future<Uint8List> loadBlock(JournalBlockRef ref) async =>
      blocks[hexOf(ref.objectId)]!;
}

/// One device of the profile.
final class SimDevice {
  SimDevice(this.net, this.name, {Uint8List? id, int keyVersion = 1})
    : deviceId = id ?? net.id(),
      db = sqlite3.openInMemory() {
    ring = net.ringFor(keyVersion);
    engine = SyncEngine(
      db: db,
      crypto: crypto,
      keys: ring,
      storageId: net.storageId,
      deviceId: deviceId,
      blockLoader: net.loadBlock,
    );
  }

  final SimNet net;
  final String name;
  final Uint8List deviceId;
  final Database db;
  late final KeyRing ring;
  late final SyncEngine engine;

  /// Last channel message processed (deleted messages are simply gone).
  int lastId = 0;
  Stopped? stopped;

  /// Number of channel messages processed.
  int get cursor => net.messages.where((m) => m.id <= lastId).length;
  set cursor(int index) => lastId = index == 0 ? 0 : net.messages[index - 1].id;

  bool get caughtUp => !net.messages.any((m) => m.id > lastId);

  /// Ingests every new message; stops at a [Stopped] result.
  Future<void> pull() async {
    stopped = null;
    while (true) {
      final next = net.messages.where((m) => m.id > lastId).firstOrNull;
      if (next == null) return;
      final r = await engine.ingest(next);
      if (r is Stopped) {
        stopped = r;
        return;
      }
      lastId = next.id;
    }
  }

  /// Hands out at most one record and posts it. [lost]: the transport fails
  /// for good before posting; [lostAfterPost]: posted, but reported failed
  /// (a duplicate appears when it is resent). Returns whether it posted.
  bool push({bool lost = false, bool lostAfterPost = false}) {
    var out = engine.nextOutgoing(caughtUp: caughtUp, nowMs: 0);
    if (out == null) return false;
    if (out.blockPlaintext != null) {
      final ref = JournalBlockRef(
        objectId: net.id(),
        fk: net.bytes(32),
        partMsgIds: [net.postDocument()],
        partHashes: [net.bytes(32)],
        size: out.blockPlaintext!.length,
      );
      net.blocks[hexOf(ref.objectId)] = out.blockPlaintext!;
      engine.attachBlock(out.seq, ref);
      // Only our own block document arrived since: still caught up.
      out = engine.nextOutgoing(caughtUp: true, nowMs: 0);
      if (out == null) return false;
    }
    if (lost) {
      engine.onSendFailed(out.seq);
      return false;
    }
    final msgId = net.post(out.text);
    if (lostAfterPost) {
      engine.onSendFailed(out.seq);
    } else {
      engine.onSendSucceeded(out.seq, msgId);
    }
    return true;
  }

  void enqueue(List<KnownOp> ops) => engine.enqueue(ops, nowMs: 0);

  /// Enqueue, read the channel, send everything (one in flight).
  Future<void> run(List<KnownOp> ops) async {
    enqueue(ops);
    await settle();
  }

  /// Pull and push until nothing is pending or the device is stopped.
  Future<void> settle() async {
    for (var i = 0; i < 10000; i++) {
      await pull();
      if (stopped != null) return;
      if (!push()) {
        await pull();
        return;
      }
    }
    throw StateError('settle did not finish');
  }

  /// The user enters the password: every MK known to the net is unlocked.
  void enterPassword() {
    for (final MapEntry(:key, :value) in net.masters.entries) {
      if (!ring.hasVersion(key)) {
        ring.addMaster(key, crypto.secureCopy(Uint8List.fromList(value)));
      }
    }
    ring.switchCurrent(net.masters.keys.reduce(max));
  }

  Uint8List get hash => engine.stateHash();

  late final SnapshotService snapshots = SnapshotService(
    engine: engine,
    channel: net,
    sqlite: sqlite3,
    appVersion: 'test',
  );

  /// Uploads a user file and queues `object.add` + `node.create`.
  Future<(Uint8List node, UploadedObject obj)> uploadFile(
    String name,
    Uint8List data, {
    Uint8List? parent,
    String? path,
    int mtimeMs = 0,
  }) async {
    final cid = await contentId(crypto, ring, Stream.value(data));
    final obj = await uploadObject(
      crypto: crypto,
      keys: ring,
      channel: net,
      type: ObjectType.file,
      data: data,
      mime: 'application/octet-stream',
      mtimeMs: mtimeMs,
      path: path ?? name,
      cid: cid,
    );
    engine.recordOwnParts(obj.objectId, [
      for (final p in obj.parts) (p.msgId, p.keyVersion),
    ]);
    final node = net.id();
    enqueue([obj.addOp(), fileNode(node, parent, name, obj.objectId)]);
    return (node, obj);
  }

  /// Joins like a new device (INDEX_SYNC_SPEC.md 6.4): the newest usable
  /// snapshot, then the journal after it; a snapshot that disagrees with a
  /// checkpoint is rejected and the next one tried.
  Future<SnapshotCandidate?> join({bool scanAll = true}) async {
    for (var attempt = 0; attempt < 20; attempt++) {
      final c = await snapshots.loadBest(scanAll: scanAll);
      lastId = c == null ? 0 : engine.appliedUpto;
      await pull();
      if (stopped?.reason == StopReason.hashMismatch) {
        snapshots.rejectLoaded();
        lastId = 0;
        continue;
      }
      return c;
    }
    throw StateError('join did not finish');
  }

  void dispose() {
    engine.dispose();
    db.close();
    ring.dispose();
  }
}

// ------------------------------------------------------------ op builders

KnownOp register(SimDevice d, {int rulesMax = 1}) =>
    KnownOp('device.register', {
      'device_id': d.deviceId,
      'name': d.name,
      'platform': 'test',
      'rules_max': rulesMax,
    });

KnownOp folder(Uint8List id, Uint8List? parent, String name) =>
    KnownOp('node.create', {
      'node_id': id,
      'parent_id': parent,
      'kind': 1,
      'name': name,
      'modified_at': 0,
    });

KnownOp fileNode(Uint8List id, Uint8List? parent, String name, Uint8List obj) =>
    KnownOp('node.create', {
      'node_id': id,
      'parent_id': parent,
      'kind': 2,
      'name': name,
      'object_id': obj,
      'modified_at': 0,
    });

KnownOp objectAdd(SimNet net, Uint8List obj, {int type = 1, Uint8List? cid}) =>
    KnownOp('object.add', {
      'object_id': obj,
      'type': type,
      'fk': net.bytes(32),
      'size': 100,
      'cid': ?cid,
      'mime': 'application/octet-stream',
      'padded': false,
      'parts': [
        {'msg_id': 1, 'part_hash': net.bytes(32)},
      ],
    });

KnownOp op(String type, Map<String, Object?> fields) => KnownOp(type, fields);

/// Rows of nodes as `name → row` for assertions (live nodes only).
Map<String, Map<String, Object?>> liveNodes(Sql sql) => {
  for (final r in sql.select('SELECT * FROM nodes WHERE purged = 0'))
    r['name']! as String: Map<String, Object?>.of(r),
};

Map<String, Object?>? nodeRow(Sql sql, Uint8List id) {
  final r = sql.one('SELECT * FROM nodes WHERE node_id = ?', [id]);
  return r == null ? null : Map<String, Object?>.of(r);
}

int objectState(Sql sql, Uint8List id) =>
    sql.one('SELECT state FROM objects WHERE object_id = ?', [id])!['state']!
        as int;
