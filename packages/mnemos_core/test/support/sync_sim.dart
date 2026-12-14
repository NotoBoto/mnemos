/// Simulated channel and devices for journal tests (stage 2b). Stage 2d's
/// InMemoryChannelBackend replaces the channel part; the device logic here
/// is the engine contract: ingest in order, one record in flight.
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sqlite3/sqlite3.dart';

import 'crypto_env.dart';

/// A shared channel and the master keys of the storage (the "user").
final class SimNet {
  SimNet({int seed = 1}) : rnd = Random(seed) {
    storageId = bytes(16);
    masters[1] = bytes(32);
  }

  final Random rnd;
  late final Uint8List storageId;
  final List<ChannelMessage> messages = [];
  final Map<String, Uint8List> blocks = {};

  /// MK bytes by version, as the user could unlock them with the password.
  final Map<int, Uint8List> masters = {};

  /// Telegram server clock (seconds). Every message gets a later date.
  int clock = 1765700000;

  Uint8List bytes(int n) =>
      Uint8List.fromList(List<int>.generate(n, (_) => rnd.nextInt(256)));

  Uint8List id() => bytes(16);

  int get top => messages.isEmpty ? 0 : messages.last.id;

  int post(String? text, {int advance = 1}) {
    clock += advance;
    final id = top + 1 + rnd.nextInt(3); // ids grow, not always by one
    messages.add(ChannelMessage(id: id, date: clock, text: text));
    return id;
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

  /// Index of the next channel message to ingest.
  int cursor = 0;
  Stopped? stopped;

  bool get caughtUp => cursor == net.messages.length;

  /// Ingests every new message; stops at a [Stopped] result.
  Future<void> pull() async {
    stopped = null;
    while (cursor < net.messages.length) {
      final r = await engine.ingest(net.messages[cursor]);
      if (r is Stopped) {
        stopped = r;
        return;
      }
      cursor++;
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
