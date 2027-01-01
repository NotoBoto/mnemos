/// Deterministic application of journal operations (INDEX_SYNC_SPEC.md
/// 5.1–5.4, 5.6, 5.7, 7.1, 7.2-b), rules version 1.
///
/// Inputs are only the operation, the message id and date, the author
/// device and the sealing key version (INVARIANTS.md rule 8; SYNC-5.7-a).
/// No device clock, locale or OS function is read here. Every version of
/// the rules stays in the code (SYNC-5.6-a, section 5.8): a change of
/// behaviour is a new class selected by `rules_version`, never an edit.
library;

import 'dart:typed_data';

import '../crypto/bytes.dart';
import '../crypto/object_cipher.dart' show ObjectEncryptor, ObjectLayout;
import '../crypto/primitives.dart';
import '../db/sql.dart';
import '../format/cbor.dart';
import '../format/part_header.dart' show ObjectFormat;
import 'ids.dart';
import 'names.dart';
import 'ops.dart';
import 'seen_ops.dart';

/// Rules versions this code can apply (section 5.8).
const Set<int> supportedRulesVersions = {1};

/// Highest rules version this code knows (`device.register.rules_max`).
const int maxRulesVersion = 1;

/// Fixed id of the «Потерянные» folder: "LOST" and zeros (SYNC-5.2-l).
final Uint8List lostFolderId = Uint8List.fromList([
  0x4c, 0x4f, 0x53, 0x54, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, //
]);

/// Name of the «Потерянные» folder (rules v1 text, SYNC-5.2-l).
const String lostFolderName = 'Потерянные';

/// Name of the folder [hiddenFolderId] (rules v1 text, SYNC-5.2-h).
const String recoveredHiddenFolderName = 'Восстановленные скрытые';

/// SYNC-8-b: default trash term (profile setting `trash_days`).
const int defaultTrashDays = 30;

/// SYNC-8-b: the only accepted `trash_days` values; 0 = «не очищать».
const Set<int> allowedTrashDays = {0, 7, 30, 60, 90};

/// SYNC-8-b: the `trash_days` value meaning «не очищать».
const int trashNeverPurge = 0;

/// Trash term in days, or [trashNeverPurge] (SYNC-8-b). A value outside
/// [allowedTrashDays] reads as not set: [defaultTrashDays] on every device.
/// Part of rules v1 (SYNC-7.1-p).
int trashDaysIn(Sql sql) {
  final v = sql.one(
    "SELECT value FROM synced_settings WHERE scope = 'profile' AND key = "
    "'trash_days'",
  )?['value'];
  final days = v is Uint8List ? cborDecode(v) : null;
  return days is int && allowedTrashDays.contains(days)
      ? days
      : defaultTrashDays;
}

/// SYNC-12.2-b: what the purges by the trash term, skipped on an emergency
/// mirror map, had deleted in the channel. In memory: such a restore always
/// starts from a fresh database.
final class SkippedPurges {
  /// Nodes of the skipped purges, with all that lay in them (hex ids), and
  /// the numbers of the purges that covered each.
  final Map<String, Set<int>> nodes = {};

  /// How many purges were skipped.
  int count = 0;

  /// Where else than here the channel may have a node, as each purge was
  /// empty there or not (hex ids of the node and of the folders): it is
  /// hidden with any of them, and is deleted only with the folder it is
  /// surely in.
  final Map<String, Set<String>> elsewhere = {};

  /// Nodes that may be in the bin of the channel and not here, or the other
  /// way round (hex ids).
  final Set<String> placed = {};

  /// Nodes on view here (hex ids) that a purge by the term may have deleted
  /// in the channel: a move took them out of the bin only here, or it covered
  /// a folder of [elsewhere], or they came back with their folder only here.
  final Set<String> moved = {};

  /// Copies made of [nodes] and of files the channel edited under a node
  /// unknown here, and what the user may have deleted there with a folder of
  /// [elsewhere] (hex ids).
  final Set<String> copies = {};

  /// Objects collected in the channel though held here (hex ids).
  final Set<String> collected = {};
}

/// SYNC-12.2-c: what the journal of a mirror told, while it was applied,
/// about records the mirror no longer has. In memory, like [SkippedPurges].
final class JournalGap {
  JournalGap(
    this.loadedEpoch,
    this.loadedOps, {
    required this.compare,
    required this.gone,
  });

  /// Epoch of the state the journal is applied to.
  final int loadedEpoch;

  /// `seen_ops` of that state.
  final SeenOps loadedOps;

  /// Whether checkpoints are compared: not when a record is known to be
  /// missing.
  final bool compare;

  /// Tombstones of purges by the trash term in that state (hex ids) that have
  /// not come back since.
  final Set<String> gone;

  /// Author and number of the last record read.
  (Uint8List, int)? last;

  /// Snapshots (hex ids) named by `history.compact` and `channel.switch` in
  /// the applied journal: the records before them are gone. Another
  /// snapshot stands in only if it is of the epoch and reaches the message
  /// given here; null: none does (a new epoch).
  final Map<String, (int epoch, int upto)?> startsFrom = {};

  /// Key version and epoch of the authentic records skipped before apply.
  final Set<(int, int)> unapplied = {};

  /// `history.compact` of those records: snapshot (hex id) and as in
  /// [startsFrom]; null: the record is not readable, no snapshot stands in.
  /// First the key version above which the final state must not be for it to
  /// count; null: it always counts.
  final List<(int?, String?, (int epoch, int upto)?)> unappliedStarts = [];

  /// Something of a later key version was skipped that no key held here can
  /// check.
  bool newerKeyMissing = false;
}

/// Where and by whom an operation arrived.
final class ApplyContext {
  ApplyContext({
    required this.msgId,
    required this.date,
    required this.dev,
    required this.sealedKeyVersion,
    Set<String>? addedInRecord,
    Set<String>? repeatedInRecord,
    this.skipped,
    this.gap,
  }) : addedInRecord = addedInRecord ?? {},
       repeatedInRecord = repeatedInRecord ?? {};

  /// `msg_id` of the record (all positions in state use it).
  final int msgId;

  /// Telegram message date, seconds (the only time apply uses, SYNC-5.7-a).
  final int date;

  /// Author device (`dev` of the record).
  final Uint8List dev;

  /// Authenticated `key_version` of the record envelope (CRYPTO-4.5-d).
  final int sealedKeyVersion;

  /// Objects `object.add` has registered earlier in this record (hex ids),
  /// for `container.repack` (SYNC-7.3-d). One set per record, shared by its
  /// operations and kept across `rules.upgrade` inside the record.
  final Set<String> addedInRecord;

  /// Files whose `object.add` with `in` was empty earlier in this record
  /// because the object was already registered (hex ids): a `node.create`
  /// or `node.version` of such a file in the same record is empty too
  /// (SYNC-4.5-b; the writer and an integrity check registered the same
  /// container, so its files get one node).
  final Set<String> repeatedInRecord;

  /// Set only on an emergency mirror map (SYNC-12.2-b): its stand-in dates
  /// cannot tell whether the trash term is over.
  final SkippedPurges? skipped;

  /// Set only while a mirror is read back (SYNC-12.2-c).
  final JournalGap? gap;
}

/// Apply must stop here: the operation needs a newer Mnemos (SYNC-4.2-u).
final class StopApply implements Exception {
  const StopApply(this.reason);
  final String reason;
  @override
  String toString() => 'StopApply: $reason';
}

/// Applies one operation under the rules version stored in `meta`.
abstract interface class Rules {
  /// Returns false when the operation was empty (no effect).
  bool apply(KnownOp op, ApplyContext ctx);
}

/// Rules for [version]; throws [StopApply] for a version this code lacks.
Rules rulesFor(int version, Sql sql, CryptoPrimitives crypto) {
  switch (version) {
    case 1:
      return RulesV1(sql, crypto);
    default:
      throw StopApply('rules_version $version');
  }
}

final class _Node {
  _Node(Map<String, Object?> r)
    : id = r['node_id']! as Uint8List,
      parent = r['parent_id'] as Uint8List?,
      kind = r['kind']! as int,
      name = r['name']! as String,
      objectId = r['object_id'] as Uint8List?,
      modifiedAt = r['modified_at']! as int,
      trashedAt = r['trashed_at'] as int?,
      binFrom = r['bin_from'] as int?,
      hidden = r['hidden'] == 1,
      purged = r['purged'] != 0,
      purgedByTerm = r['purged'] == 2;

  final Uint8List id;
  final Uint8List? parent;
  final int kind;
  final String name;
  final Uint8List? objectId;
  final int modifiedAt;
  final int? trashedAt;

  /// SYNC-5.3-b: the trash term counts from here, not from [trashedAt].
  final int? binFrom;

  /// Its own flag; of a tombstone also that of its folders (SYNC-5.3-p).
  final bool hidden;
  final bool purged;

  /// SYNC-5.3-r: a tombstone `node.untrash` or `node.move` brings back.
  final bool purgedByTerm;

  bool get isFolder => kind == 1;
  bool get isFile => kind == 2;
}

/// What `node.purge` records in a tombstone (SYNC-5.3-p).
typedef _Mark = ({Uint8List place, bool hidden, int? trashedAt});

final _Mark _rootMark = (place: rootPlace, hidden: false, trashedAt: null);

/// Rules version 1.
final class RulesV1 implements Rules {
  RulesV1(this._sql, this._crypto);

  final Sql _sql;
  final CryptoPrimitives _crypto;

  /// Objects whose reference count may have changed in this operation.
  final Set<String> _touched = {};

  /// Containers whose last holder may have gone by `object.gc` of a file in
  /// this operation (SYNC-7.1-r: `unref_since_msg` from their files).
  final Set<String> _collectedIn = {};

  @override
  bool apply(KnownOp op, ApplyContext ctx) {
    _touched.clear();
    _purgedFiles.clear();
    _collectedIn.clear();
    final applied = _dispatch(op, ctx);
    _recount(ctx);
    return applied;
  }

  /// SYNC-12.2-c: what purges by the trash term deleted goes back to the bin,
  /// but for what was [gone] before the journal. Its `object.gc` may have been
  /// empty in the channel: whether the bytes are there the switch of the
  /// channel finds out (SYNC-12.6-b).
  void keepInBin(Set<String> gone, ApplyContext c) {
    _touched.clear();
    _purgedFiles.clear();
    _collectedIn.clear();
    bool back(_Node n) => !gone.contains(hexOf(n.id));
    void uncollect(Uint8List? id) {
      if (id == null) return;
      _sql.exec(
        'UPDATE objects SET state = 2 WHERE object_id = ? AND state = 3',
        [id],
      );
      _touch(id);
    }

    for (final r in _sql.select(
      'SELECT n.node_id, o.object_id, o.container FROM nodes n JOIN objects o '
      'ON o.object_id = n.object_id OR o.object_id IN (SELECT object_id FROM '
      'versions WHERE node_id = n.node_id) WHERE n.purged = 2',
    )) {
      if (gone.contains(hexOf(r['node_id']! as Uint8List))) continue;
      uncollect(r['object_id']! as Uint8List);
      uncollect(r['container'] as Uint8List?);
      for (final p in _packsOf(r['object_id']! as Uint8List)) {
        uncollect(p);
      }
    }
    final tops = [
      for (final r in _sql.select(
        'SELECT n.* FROM nodes n LEFT JOIN nodes p ON p.node_id = n.parent_id '
        'WHERE n.purged = 2 AND coalesce(p.purged, 0) = 0 ORDER BY n.node_id',
      ))
        if (_Node(r) case final n when back(n) && !_erased(n.objectId)) n,
    ];
    _revive(
      [for (final n in tops) (n, parent: n.parent, above: null)],
      c,
      only: back,
    );
    _recount(c);
  }

  bool _dispatch(KnownOp op, ApplyContext c) => switch (op.type) {
    'device.register' => _deviceRegister(op, c),
    'device.seen' => _deviceSeen(op, c),
    'device.retire' => _deviceRetire(op, c),
    'object.add' => _objectAdd(op, c),
    'object.set_cid' => _objectSetCid(op),
    'object.reencrypt' => _objectReencrypt(op, c),
    'node.create' => _nodeCreate(op, c),
    'node.rename' => _nodeRename(op, c),
    'node.move' => _nodeMove(op, c),
    'node.set' => _nodeSet(op, c),
    'node.version' => _nodeVersion(op, c),
    'node.revert' => _nodeRevert(op, c),
    'node.trash' => _nodeTrash(op, c),
    'node.untrash' => _nodeUntrash(op, c),
    'node.purge' => _nodePurge(op, c),
    'conflict.resolve' => _conflictResolve(op, c),
    'media.edit' => _mediaEdit(op),
    'thumbs.add' => _thumbsAdd(op),
    'texts.add' => _textsAdd(op),
    'packs.repack' => _packsRepack(op),
    'container.repack' => _containerRepack(op, c),
    'album.create' => _albumCreate(op, c),
    'album.update' => _albumUpdate(op),
    'album.delete' => _albumDelete(op),
    'album.add' => _albumAdd(op, c),
    'album.remove' => _albumRemove(op),
    'share.create' => _shareCreate(op, c),
    'share.revoke' => _shareRevoke(op, c),
    'share.update' => _shareUpdate(op, c),
    'share.set' => _shareSet(op, c),
    'share.rekey' => _shareRekey(op, c),
    'share.publish' => _sharePublish(op, c),
    'setting.set' => _settingSet(op),
    'object.gc' => _objectGc(op, c),
    'keys.update' => _keysUpdate(op),
    'keys.rotate' => _keysRotate(op, c),
    'keys.reencrypt_progress' => _reencryptProgress(op),
    'checkpoint' => false, // verified by the engine, no state change
    'rules.upgrade' => _rulesUpgrade(op),
    'history.compact' => _historyCompact(op, c),
    'device.send' => _deviceSend(op, c),
    'device.send_done' => _deviceSendDone(op, c),
    'mirror.set' => _mirrorSet(op, c),
    'mirror.seen' => _mirrorSeen(op, c),
    'mirror.take' => _mirrorTake(op, c),
    'channel.switch' => _channelSwitch(op, c),
    _ => throw StopApply('operation ${op.type}'),
  };

  // ============================================================== helpers

  _Node? _node(Uint8List id) {
    final r = _sql.one('SELECT * FROM nodes WHERE node_id = ?', [id]);
    return r == null ? null : _Node(r);
  }

  /// The folders apply makes itself (SYNC-5.2-l, SYNC-5.2-h).
  bool _isService(Uint8List id) =>
      bytesEqual(id, lostFolderId) || bytesEqual(id, hiddenFolderId);

  /// SYNC-5.2-h: whether [n] or a folder above it is hidden; of a tombstone too,
  /// with the folders above it now: one of them may have been hidden offline
  /// before the purge arrived.
  bool _isHidden(_Node n) => _markOf(n.id).hidden;

  /// A tombstone; on an emergency mirror map also a node of a skipped purge
  /// that is still in the bin, or would be but for a move (SYNC-12.2-b).
  bool _gone(_Node n, ApplyContext c) {
    if (n.purged) return true;
    final skipped = c.skipped;
    return skipped != null &&
        skipped.nodes.containsKey(hexOf(n.id)) &&
        (n.trashedAt != null ||
            _ancestorTrashed(n.parent) ||
            _isUnder(n.id, skipped.moved));
  }

  /// SYNC-12.2-b: the channel may have [node] in [folder].
  void _maybeIn(Uint8List? folder, Uint8List node, ApplyContext c) {
    final skipped = c.skipped;
    if (skipped == null || folder == null) return;
    skipped.elsewhere.putIfAbsent(hexOf(node), () => {}).add(hexOf(folder));
    skipped.placed.add(hexOf(node));
  }

  /// Whether [id] or a folder above it is one of [nodes] (hex ids).
  bool _isUnder(Uint8List? id, Set<String> nodes) {
    var at = nodes.isEmpty ? null : id;
    while (at != null && !nodes.contains(hexOf(at))) {
      at = _node(at)?.parent;
    }
    return at != null;
  }

  /// SYNC-12.2-b: a file that has or had [object], a hidden one first, or
  /// null.
  _Node? _fileWith(Uint8List object) {
    final files = [
      for (final r in _sql.select(
        'SELECT node_id FROM nodes WHERE object_id = ?1 UNION '
        'SELECT node_id FROM versions WHERE object_id = ?1',
        [object],
      ))
        _node(r['node_id']! as Uint8List)!,
    ];
    return files.where(_isHidden).firstOrNull ?? files.firstOrNull;
  }

  /// SYNC-7.1-r: objects of the files this operation deleted for good.
  final Set<String> _purgedFiles = {};

  void _touch(Uint8List? objectId) {
    if (objectId != null) _touched.add(hexOf(objectId));
  }

  /// Whether some ancestor of a node with parent [parent] is in the trash.
  bool _ancestorTrashed(Uint8List? parent) {
    var p = parent;
    for (var guard = 0; p != null && guard < 100000; guard++) {
      final r = _sql.one(
        'SELECT parent_id, trashed_at FROM nodes WHERE node_id = ?',
        [p],
      );
      if (r == null) return false;
      if (r['trashed_at'] != null) return true;
      p = r['parent_id'] as Uint8List?;
    }
    return false;
  }

  /// SYNC-5.3-b: a node was put into [folder]: the trash term of it and of
  /// the folders above, where they are in the trash themselves, starts again.
  void _restartTerm(Uint8List? folder, ApplyContext c) {
    if (folder == null) return;
    _sql.exec(
      'WITH RECURSIVE up(id) AS (SELECT ? UNION SELECT parent_id FROM nodes '
      'JOIN up ON node_id = up.id WHERE parent_id IS NOT NULL) '
      'UPDATE nodes SET bin_from = max(bin_from, ?) '
      'WHERE node_id IN (SELECT id FROM up) AND trashed_at IS NOT NULL',
      [folder, c.date],
    );
  }

  /// Whether [candidate] is [node] or one of its descendants.
  bool _isSelfOrDescendant(Uint8List candidate, Uint8List node) {
    Uint8List? p = candidate;
    for (var guard = 0; p != null && guard < 100000; guard++) {
      if (bytesEqual(p, node)) return true;
      p =
          _sql.one('SELECT parent_id FROM nodes WHERE node_id = ?', [
                p,
              ])?['parent_id']
              as Uint8List?;
    }
    return false;
  }

  /// The folder a node may live in: [parent] itself if it is a live folder
  /// (not a tombstone), root for null, otherwise «Потерянные» or, for a
  /// hidden one, «Восстановленные скрытые» (5.2, SYNC-5.2-h).
  /// [node]: which one is put there.
  Uint8List? _resolveParent(Uint8List? parent, Uint8List node, ApplyContext c) {
    if (parent == null) return null;
    final p = _node(parent);
    if (p != null && p.isFolder && !_gone(p, c)) return parent;
    if (p != null && !p.purged) _maybeIn(parent, node, c);
    return _ensureLost(c, hidden: _isHiddenTarget(parent));
  }

  /// SYNC-5.2-h: of a folder that is not there only «Восстановленные скрытые»
  /// is known to be hidden.
  bool _isHiddenTarget(Uint8List folder) => switch (_node(folder)) {
    final f? => _isHidden(f),
    null => bytesEqual(folder, hiddenFolderId),
  };

  /// SYNC-5.2-l: creates «Потерянные» on first need; [hidden]: the folder of
  /// SYNC-5.2-h instead.
  Uint8List _ensureLost(ApplyContext c, {required bool hidden}) {
    final id = hidden ? hiddenFolderId : lostFolderId;
    if (_node(id) != null) return id;
    final name = _placeName(
      id,
      null,
      hidden ? recoveredHiddenFolderName : lostFolderName,
      false,
    );
    _sql.exec(
      'INSERT INTO nodes(node_id, parent_id, kind, name, name_key, hidden, '
      'created_at, modified_at) VALUES (?, NULL, 1, ?, ?, ?, ?, ?)',
      [id, name, nameKey(name), hidden ? 1 : 0, c.date, c.date],
    );
    _ftsSet(id, name);
    return id;
  }

  bool _nameTaken(Uint8List? parent, String key, Uint8List self) => _sql.exists(
    'SELECT 1 FROM nodes WHERE parent_id IS ? AND name_key = ? '
    'AND node_id != ? AND purged = 0 AND trashed_at IS NULL',
    [parent, key, self],
  );

  /// SYNC-5.3-u, 5.6-d: a unique name for [self] in [parent].
  String _placeName(
    Uint8List self,
    Uint8List? parent,
    String name,
    bool file,
  ) =>
      uniqueName(name, isFile: file, taken: (k) => _nameTaken(parent, k, self));

  void _ftsSet(Uint8List id, String? name) {
    _sql.exec('DELETE FROM fts_names WHERE node_id = ?', [id]);
    if (name != null) {
      _sql.exec('INSERT INTO fts_names(name, node_id) VALUES (?, ?)', [
        name,
        id,
      ]);
    }
  }

  /// Puts [node] (already in the table) into [parent] with a name that does
  /// not collide; directly trashed nodes are not checked (5.3).
  void _setPlace(_Node node, Uint8List? parent, String name, {bool? trashed}) {
    final inTrash = trashed ?? node.trashedAt != null;
    final placed = inTrash
        ? name
        : _placeName(node.id, parent, name, node.isFile);
    _sql.exec(
      'UPDATE nodes SET parent_id = ?, name = ?, name_key = ? WHERE node_id = ?',
      [parent, placed, nameKey(placed), node.id],
    );
    _ftsSet(node.id, placed);
  }

  /// SYNC-5.2-n: id of a node created by apply itself.
  Uint8List _derivedId(String label, Uint8List nodeId, Uint8List objectId) =>
      derivedNodeId(_crypto, label, nodeId, objectId);

  static Uint8List utf8Label(String s) => label(s);

  void _addVersion(Uint8List node, Uint8List object, ApplyContext c) {
    _sql.exec(
      'INSERT OR IGNORE INTO versions(node_id, object_id, created_at, '
      'created_by) VALUES (?, ?, ?, ?)',
      [node, object, c.date, c.dev],
    );
    _touch(object);
  }

  /// Creates (or reuses, when it already exists) a file node made by apply:
  /// a lost copy (5.2-t) or a conflict copy (5.4). The node becomes a live
  /// file with [object] current.
  void _derivedFile({
    required Uint8List id,
    required Uint8List? parent,
    required String name,
    required Uint8List object,
    required int modifiedAt,
    required ApplyContext c,
    _Node? conflictOf,
  }) {
    final existing = _node(id);
    if (existing == null) {
      final placed = _placeName(id, parent, name, true);
      _sql.exec(
        'INSERT INTO nodes(node_id, parent_id, kind, name, name_key, '
        'object_id, created_at, modified_at, conflict_of, hidden) '
        'VALUES (?, ?, 2, ?, ?, ?, ?, ?, ?, ?)',
        [
          id,
          parent,
          placed,
          nameKey(placed),
          object,
          c.date,
          modifiedAt,
          conflictOf?.id, // SYNC-5.4-c
          conflictOf?.hidden ?? false ? 1 : 0, // SYNC-5.4-h
        ],
      );
      _ftsSet(id, placed);
      _restartTerm(parent, c);
      if (c.skipped?.elsewhere[hexOf(conflictOf?.id ?? id)] case final of?) {
        c.skipped!.elsewhere[hexOf(id)] = {...of};
      }
    } else if (existing.purged || !existing.isFile) {
      return; // cannot be revived; the version stays in the original's history
    } else {
      _sql.exec(
        'UPDATE nodes SET object_id = ?, modified_at = ? WHERE node_id = ?',
        [object, modifiedAt, id],
      );
      _touch(existing.objectId);
    }
    _addVersion(id, object, c);
    _touch(object);
  }

  /// SYNC-5.2-t: an edit of a tombstone becomes a new file in «Потерянные»,
  /// of a hidden one in «Восстановленные скрытые» (SYNC-5.2-h).
  /// [unknownNode]: the edit named a node that is not here.
  bool _lostCopy(
    _Node tomb,
    Uint8List object,
    int modifiedAt,
    ApplyContext c, {
    bool unknownNode = false,
  }) {
    final id = _derivedId('lost', tomb.id, object);
    // The channel made none, or another one, or (after a real purge) the
    // same: then it holds the object there but does not count as a holder
    // here (SYNC-12.2-b, item 2 of the known limit).
    if (!tomb.purged || unknownNode) c.skipped?.copies.add(hexOf(id));
    if (!tomb.purged) {
      _maybeIn(_isHidden(tomb) ? hiddenFolderId : lostFolderId, tomb.id, c);
      _maybeIn(tomb.id, id, c); // the edit may be in the file itself
    }
    _derivedFile(
      id: id,
      parent: _ensureLost(c, hidden: _isHidden(tomb)),
      name: tomb.name,
      object: object,
      modifiedAt: modifiedAt,
      c: c,
    );
    return true;
  }

  String _deviceName(Uint8List dev) =>
      _sql.one('SELECT name FROM devices WHERE device_id = ?', [dev])?['name']
          as String? ??
      '?';

  /// Profile setting `conflicts`: ask (default), copy, last (5.4).
  String _conflictMode() {
    final v = _sql.one(
      "SELECT value FROM synced_settings WHERE scope = 'profile' AND key = "
      "'conflicts'",
    )?['value'];
    if (v is Uint8List) {
      final d = cborDecode(v);
      if (d == 'copy' || d == 'last') return d! as String;
    }
    return 'ask';
  }

  void _untrash(Uint8List id) => _sql.exec(
    'UPDATE nodes SET trashed_at = NULL, bin_from = NULL WHERE node_id = ?',
    [id],
  );

  /// An edit restores a trashed file (5.3); when its parent is trashed or
  /// gone it goes to «Потерянные» (SYNC-5.2-h: if hidden, to «Восстановленные
  /// скрытые»). Returns the node as it is afterwards.
  _Node _restoreForEdit(_Node n, ApplyContext c) {
    _escape(n, c);
    final selfTrashed = n.trashedAt != null;
    final parentTrashed = _ancestorTrashed(n.parent);
    if (!selfTrashed && !parentTrashed) return n;
    _untrash(n.id);
    final restored = _node(n.id)!;
    final parent = parentTrashed ? _takeOut(n, c) : n.parent;
    _setPlace(restored, parent, restored.name, trashed: false);
    return _node(n.id)!;
  }

  // ============================================================ devices

  bool _deviceRegister(KnownOp op, ApplyContext c) {
    final id = op.id('device_id');
    if (!bytesEqual(id, c.dev)) return false; // a device registers itself
    _sql.exec(
      'INSERT INTO devices(device_id, name, platform, app_version, rules_max, '
      'registered_at) VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(device_id) DO '
      'UPDATE SET name = excluded.name, platform = excluded.platform, '
      'app_version = excluded.app_version, rules_max = excluded.rules_max',
      [
        id,
        op.text('name'),
        op.text('platform'),
        op.textOrNull('app_version'),
        op.integer('rules_max'),
        c.date,
      ],
    );
    return true;
  }

  bool _deviceSeen(KnownOp op, ApplyContext c) {
    _sql.exec(
      'UPDATE devices SET last_seen_msg = max(coalesce(last_seen_msg, 0), ?), '
      'last_seen_at = ? WHERE device_id = ?',
      [op.integer('upto_msg'), c.date, c.dev],
    );
    return _sql.changes > 0;
  }

  bool _deviceRetire(KnownOp op, ApplyContext c) {
    final id = op.id('device_id');
    _sql.exec(
      'UPDATE devices SET retired = 1 WHERE device_id = ? AND retired = 0',
      [id],
    );
    if (_sql.changes == 0) return false;
    // Transfers to a retired device count as done (4.2, device.send_done).
    for (final r in _sql.select(
      'SELECT object_id FROM transfers WHERE to_device = ? AND done = 0',
      [id],
    )) {
      _touch(r['object_id'] as Uint8List?);
    }
    _sql.exec(
      'UPDATE transfers SET done = 1, name = NULL, text = NULL '
      'WHERE to_device = ? AND done = 0',
      [id],
    );
    return true;
  }

  // ============================================================ objects

  bool _objectAdd(KnownOp op, ApplyContext c) {
    final id = op.id('object_id');
    final place = _place(
      op.structOrNull('in'),
      op.integer('size'),
      op.flag('padded'),
    );
    // A node or a version may name an object before its `object.add`; then
    // it must still be a file (as `_requireFile` for the other order).
    if (op.integer('type') != 1) _requireUnnamed(id);
    if (_sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [id])) {
      // Repeated object.add (5.2); for a file in a container its node
      // operation in this record is empty too (SYNC-4.5-b).
      if (place != null) c.repeatedInRecord.add(hexOf(id));
      return false;
    }
    final parts = op.structs('parts');
    _sql.exec(
      'INSERT INTO objects(object_id, type, fk, size, cid, mime, padded, '
      'part_msg_ids, part_hashes, container, container_off, container_len, '
      'created_at, created_by, state) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        id,
        op.integer('type'),
        op.id('fk'),
        op.integer('size'),
        op.idOrNull('cid'),
        op.text('mime'),
        op.flag('padded') ? 1 : 0,
        cborEncode([for (final p in parts) p['msg_id']]),
        cborEncode([for (final p in parts) p['part_hash']]),
        place?.container,
        place?.off,
        place?.len,
        c.date,
        c.dev,
        place?.initialState ?? 0,
      ],
    );
    c.addedInRecord.add(hexOf(id));
    if (place != null) _touch(place.container);
    if (op.has('media')) {
      final m = (op['media']! as Map).cast<String, Object?>();
      _sql.exec(
        'INSERT INTO media(object_id, taken_at, taken_at_orig, width, height, '
        'duration_ms, orientation, lat_e7, lon_e7, lat_orig_e7, lon_orig_e7, '
        'camera, live_pair_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        [
          id,
          m['taken_at'],
          m['taken_at'],
          m['width'],
          m['height'],
          m['duration_ms'],
          m['orientation'],
          m['lat_e7'],
          m['lon_e7'],
          m['lat_e7'],
          m['lon_e7'],
          m['camera'],
          m['live_pair_id'],
        ],
      );
    }
    _touch(id);
    return true;
  }

  /// `in` of `object.add` and `object.reencrypt` (SYNC-4.5-b, SYNC-4.5-c):
  /// container `o` is registered with `type = 7`, `off + len` fits its size
  /// and `len` is the length of a one-part object of the file's [size] and
  /// [padded] (CRYPTO-5.6-a, CRYPTO-5.7-d), otherwise the operation is not
  /// understood (SYNC-4.2-u). A file in a collected container is registered
  /// collected (`state = 3`, SYNC-7.3-b), in a container outside the mirror
  /// outside it (`state = 4`).
  _Place? _place(
    Map<String, Object?>? inside,
    int size,
    bool padded, {
    bool checkLength = true,
  }) {
    if (inside == null) return null;
    final o = inside['o']! as Uint8List;
    final off = inside['off']! as int;
    final len = inside['len']! as int;
    if (checkLength && len != nestedObjectLength(size, padded: padded)) {
      throw const StopApply('nested object of a wrong length');
    }
    final box = _sql.one(
      'SELECT type, size, state FROM objects WHERE object_id = ?',
      [o],
    );
    if (box == null || box['type'] != 7 || off + len > (box['size']! as int)) {
      throw const StopApply('file outside a registered container');
    }
    final state = box['state']! as int;
    return _Place(o, off, len, state == 3 || state == 4 ? state : 0);
  }

  /// A content id is a file's (SYNC-4.3-b): on an object of another type
  /// the operation is not understood (SYNC-4.2-u).
  bool _objectSetCid(KnownOp op) {
    _requireFile(op.id('object_id'));
    _sql.exec('UPDATE objects SET cid = ? WHERE object_id = ?', [
      op.id('cid'),
      op.id('object_id'),
    ]);
    return _sql.changes > 0;
  }

  /// An object not a file must not be named by a node or a version that
  /// came before its registration (`_requireFile` for the other order).
  void _requireUnnamed(Uint8List id) {
    if (_sql.exists(
      'SELECT 1 FROM nodes WHERE object_id = ? UNION ALL '
      'SELECT 1 FROM versions WHERE object_id = ?',
      [id, id],
    )) {
      throw const StopApply('a file node names an object of another type');
    }
  }

  /// A registered object a node, a version or a content id points at must be
  /// a file (type 1): a container, a pack or anything else there is only a
  /// broken writer's (SYNC-4.2-u). An object not registered (yet) is left to
  /// the operation's own rules.
  void _requireFile(Uint8List? objectId) {
    if (objectId == null) return;
    final row = _sql.one('SELECT type FROM objects WHERE object_id = ?', [
      objectId,
    ]);
    if (row != null && row['type'] != 1) {
      throw const StopApply('a file operation on an object of another type');
    }
  }

  /// `object.reencrypt` (CRYPTO_SPEC.md 4.5): every reference moves to the
  /// new object; the old one loses its references and goes to GC.
  bool _objectReencrypt(KnownOp op, ApplyContext c) {
    final oldId = op.id('old_object_id');
    final newId = op.id('new_object_id');
    final old = _sql.one('SELECT * FROM objects WHERE object_id = ?', [oldId]);
    if (old == null) {
      _place(op.structOrNull('in'), 0, false, checkLength: false);
      return false;
    }
    // A container moves to a new one by `container.repack` and its files by
    // `object.reencrypt` with `in`, never itself (CRYPTO-4.5-g, SYNC-4.5-c).
    if (old['type'] == 7) {
      throw const StopApply('object.reencrypt of a container');
    }
    if (old['type'] != 1) _requireUnnamed(newId);
    final place = _place(
      op.structOrNull('in'),
      old['size']! as int,
      old['padded'] == 1,
    );
    if (_sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [newId])) {
      return false;
    }
    // `in` is a file's (SYNC-4.5-c, as `object.add` with `in`).
    if (place != null && old['type'] != 1) {
      throw const StopApply('object.reencrypt of a non-file into a container');
    }
    // SYNC-4.5-c, INVARIANTS.md #14: a file whose bytes are there, also one a
    // late `node.untrash` can bring back (state 2), never moves into a
    // container whose bytes are gone (state 3, 4).
    if (const [0, 2].contains(old['state']) &&
        (place?.initialState ?? 0) != 0) {
      return false;
    }
    final parts = op.structs('parts');
    // The earliest the old copies can go is 30 days after the last one
    // (CRYPTO_SPEC.md 4.5, item 6): the progress screen shows it. Local:
    // outside `state_hash` and snapshots (unknown after loading one).
    final last = (_sql.local('last_reencrypt_date') as int?) ?? 0;
    if (c.date > last) _sql.setLocal('last_reencrypt_date', c.date);
    _sql.exec(
      'INSERT INTO objects(object_id, type, fk, size, cid, mime, padded, '
      'part_msg_ids, part_hashes, container, container_off, container_len, '
      'created_at, created_by, state) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        newId,
        old['type'],
        op.id('fk'),
        old['size'],
        old['cid'],
        old['mime'],
        old['padded'],
        cborEncode([for (final p in parts) p['msg_id']]),
        cborEncode([for (final p in parts) p['part_hash']]),
        // The new object lies where `in` says, or on its own (its parts).
        place?.container,
        place?.off,
        place?.len,
        c.date,
        c.dev,
        place?.initialState ?? 0,
      ],
    );
    if (place != null) _touch(place.container);
    _sql.exec(
      'INSERT INTO media SELECT ?, taken_at, taken_at_orig, width, height, '
      'duration_ms, orientation, lat_e7, lon_e7, lat_orig_e7, lon_orig_e7, '
      'camera, live_pair_id FROM media WHERE object_id = ?',
      [newId, oldId],
    );
    _sql.exec('UPDATE nodes SET object_id = ? WHERE object_id = ?', [
      newId,
      oldId,
    ]);
    _sql.exec(
      'INSERT OR IGNORE INTO versions(node_id, object_id, created_at, '
      'created_by) SELECT node_id, ?, created_at, created_by FROM versions '
      'WHERE object_id = ?',
      [newId, oldId],
    );
    _sql.exec('DELETE FROM versions WHERE object_id = ?', [oldId]);
    _sql.exec(
      'INSERT OR IGNORE INTO conflicts(node_id, object_id, detected_at) '
      'SELECT node_id, ?, detected_at FROM conflicts WHERE object_id = ?',
      [newId, oldId],
    );
    _sql.exec('DELETE FROM conflicts WHERE object_id = ?', [oldId]);
    _sql.exec(
      'INSERT OR IGNORE INTO thumbs(object_id, size_class, pack_id, idx) '
      'SELECT ?, size_class, pack_id, idx FROM thumbs WHERE object_id = ?',
      [newId, oldId],
    );
    _sql.exec('DELETE FROM thumbs WHERE object_id = ?', [oldId]);
    _sql.exec(
      'INSERT OR IGNORE INTO texts(object_id, pack_id, idx) '
      'SELECT ?, pack_id, idx FROM texts WHERE object_id = ?',
      [newId, oldId],
    );
    _sql.exec('DELETE FROM texts WHERE object_id = ?', [oldId]);
    _sql.exec('UPDATE thumbs SET pack_id = ? WHERE pack_id = ?', [
      newId,
      oldId,
    ]);
    _sql.exec('UPDATE texts SET pack_id = ? WHERE pack_id = ?', [newId, oldId]);
    _sql.exec('UPDATE transfers SET object_id = ? WHERE object_id = ?', [
      newId,
      oldId,
    ]);
    _touch(oldId);
    _touch(newId);
    return true;
  }

  /// SYNC-7.2-b: only an object still without references becomes deleted.
  /// A file in a container has no messages: its bytes stay in the container
  /// until a repack or the container's own GC (SYNC-7.2-d).
  bool _objectGc(KnownOp op, ApplyContext c) {
    final id = op.id('object_id');
    _sql.exec(
      'UPDATE objects SET state = 3 WHERE object_id = ? AND state = 2',
      [id],
    );
    if (_sql.changes == 0) {
      final skipped = c.skipped;
      if (skipped != null && _heldOnlyBy(id, skipped)) {
        skipped.collected.add(hexOf(id));
      }
      return false;
    }
    final box =
        _sql.one('SELECT container FROM objects WHERE object_id = ?', [
              id,
            ])!['container']
            as Uint8List?;
    if (box != null) {
      _touch(box);
      _collectedIn.add(hexOf(box));
    }
    // Packs holding its previews or text may lose their last live entry.
    _packsOf(id).forEach(_touch);
    return true;
  }

  List<Uint8List> _packsOf(Uint8List object) => [
    for (final r in _sql.select(
      'SELECT pack_id FROM thumbs WHERE object_id = ? UNION '
      'SELECT pack_id FROM texts WHERE object_id = ?',
      [object, object],
    ))
      r['pack_id']! as Uint8List,
  ];

  /// SYNC-12.2-b: whether file [id] has holders and the channel may have
  /// deleted all of them.
  bool _heldOnlyBy(Uint8List id, SkippedPurges skipped) {
    final holders = _sql.select(
      'SELECT node_id FROM nodes WHERE object_id = ?1 AND purged = 0 UNION '
      'SELECT v.node_id FROM versions v JOIN nodes n ON n.node_id = v.node_id '
      'WHERE v.object_id = ?1 AND n.purged = 0',
      [id],
    );
    return holders.isNotEmpty &&
        holders.every((r) {
          final node = hexOf(r['node_id']! as Uint8List);
          return skipped.nodes.containsKey(node) ||
              skipped.copies.contains(node);
        }) &&
        !_sql.exists(
          'SELECT 1 FROM transfers WHERE object_id = ? AND done = 0',
          [id],
        );
  }

  // ============================================================== nodes

  /// SYNC-4.5-b: the file's `object.add` with `in` was empty earlier in
  /// this record because the file was already registered.
  bool _repeatedNested(Uint8List? object, ApplyContext c) =>
      object != null && c.repeatedInRecord.contains(hexOf(object));

  bool _nodeCreate(KnownOp op, ApplyContext c) {
    _requireFile(op.idOrNull('object_id'));
    if (_repeatedNested(op.idOrNull('object_id'), c)) return false;
    final id = op.id('node_id');
    if (_isService(id)) return false; // reserved id
    if (_node(id) != null) return false; // repeated create (5.2)
    final kind = op.integer('kind');
    final parent = _resolveParent(op.idOrNull('parent_id'), id, c);
    final name = _placeName(
      id,
      parent,
      sanitizeName(op.text('name'), isFile: kind == 2),
      kind == 2,
    );
    final object = op.idOrNull('object_id');
    _sql.exec(
      'INSERT INTO nodes(node_id, parent_id, kind, name, name_key, object_id, '
      'target_id, created_at, modified_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        id,
        parent,
        kind,
        name,
        nameKey(name),
        object,
        op.idOrNull('target_id'),
        c.date,
        op.integer('modified_at'),
      ],
    );
    _ftsSet(id, name);
    if (object != null) _addVersion(id, object, c);
    _restartTerm(parent, c);
    return true;
  }

  bool _nodeRename(KnownOp op, ApplyContext c) {
    final n = _node(op.id('node_id'));
    if (n == null || n.purged && !n.purgedByTerm) return false;
    final name = sanitizeName(op.text('name'), isFile: n.isFile);
    if (n.purged) {
      // SYNC-5.3-r: it may come back; its name is checked then.
      _sql.exec('UPDATE nodes SET name = ?, name_key = ? WHERE node_id = ?', [
        name,
        nameKey(name),
        n.id,
      ]);
      return true;
    }
    _setPlace(n, n.parent, name);
    return true;
  }

  bool _nodeMove(KnownOp op, ApplyContext c) {
    final n = _node(op.id('node_id'));
    if (n == null || _isService(n.id)) return false;
    final target = op.idOrNull('parent_id');
    if (n.purged && !_mayReturn(n)) {
      // SYNC-5.2-h: it stays deleted, but a late edit of it stays hidden.
      if (target == null || !_isHiddenTarget(target)) return false;
      _sql.exec('UPDATE nodes SET hidden = 1 WHERE node_id = ?', [n.id]);
      _hideElsewhere(c);
      return true;
    }
    if (target != null) {
      final t = _node(target);
      final live = t != null && t.isFolder && !_gone(t, c);
      // A folder inside itself or its descendant: empty (5.2).
      if (live && _isSelfOrDescendant(target, n.id)) return false;
    }
    c.skipped?.elsewhere.remove(hexOf(n.id));
    // SYNC-12.2-b: it takes along whether it is in the bin of the channel.
    if (c.skipped?.placed case final placed? when _isUnder(n.id, placed)) {
      placed.add(hexOf(n.id));
    }
    // Before a return: a target inside a purged folder is a tombstone too.
    final parent = _resolveParent(target, n.id, c);
    if (n.purged) {
      _returnPurged(n, parent, c, hidden: n.hidden);
    } else if (c.skipped case final skipped?
        when skipped.nodes.containsKey(hexOf(n.id))) {
      _returnSkipped(n, parent, skipped, c, hidden: n.hidden);
      skipped.moved.add(hexOf(n.id));
    } else {
      _setPlace(n, parent, n.name);
    }
    _restartTerm(parent, c);
    _hideElsewhere(c);
    return true;
  }

  bool _nodeSet(KnownOp op, ApplyContext c) {
    final id = op.id('node_id');
    final n = _node(id);
    if (n == null) return false;
    // SYNC-5.3-r: a tombstone of the term may come back; what the user deleted
    // can only be hidden, for late edits (SYNC-5.2-h).
    final deleted = n.purged && !n.purgedByTerm;
    const cols = {
      'starred': 'starred',
      'color': 'color',
      'description': 'description',
      'hidden': 'hidden',
      'archived': 'archived',
    };
    var any = false;
    for (final MapEntry(:key, :value) in cols.entries) {
      if (!op.has(key)) continue;
      // SYNC-5.2-h: that folder stays hidden.
      if (key == 'hidden' && bytesEqual(id, hiddenFolderId)) continue;
      final v = op[key];
      // SYNC-5.3-r: a tombstone stays hidden; SYNC-12.2-b: the channel may
      // have one.
      if (key == 'hidden' && v == false && _gone(n, c)) {
        continue;
      }
      if (deleted && key != 'hidden') continue;
      _sql.exec('UPDATE nodes SET $value = ? WHERE node_id = ?', [
        v is bool ? (v ? 1 : 0) : v,
        id,
      ]);
      any = true;
    }
    if (op.has('hidden')) _hideElsewhere(c);
    return any;
  }

  bool _nodeVersion(KnownOp op, ApplyContext c) {
    final object = op.id('object_id');
    _requireFile(object);
    if (_repeatedNested(object, c)) return false;
    final n = _node(op.id('node_id'));
    final modifiedAt = op.integer('modified_at');
    final base = op.id('base_object_id');
    if (n == null) {
      // SYNC-12.2-b: a copy only the channel made (a skipped purge).
      final from = c.skipped == null ? null : _fileWith(base);
      return from != null &&
          _lostCopy(from, object, modifiedAt, c, unknownNode: true);
    }
    if (_gone(n, c)) return _lostCopy(n, object, modifiedAt, c); // SYNC-5.2-t
    if (!n.isFile) return false;
    final cur = _restoreForEdit(n, c);
    final current = cur.objectId;
    if (current != null && bytesEqual(current, object)) {
      _addVersion(cur.id, object, c);
      return true;
    }
    final stale = current == null || !bytesEqual(base, current);
    final mode = stale ? _conflictMode() : 'last';
    switch (mode) {
      case 'ask':
        _addVersion(cur.id, object, c);
        _sql.exec(
          'INSERT OR IGNORE INTO conflicts(node_id, object_id, detected_at) '
          'VALUES (?, ?, ?)',
          [cur.id, object, c.msgId],
        );
      case 'copy':
        _derivedFile(
          id: _derivedId('conflict', cur.id, object),
          parent: cur.parent,
          name: conflictCopyName(cur.name, _deviceName(c.dev), c.date),
          object: object,
          modifiedAt: modifiedAt,
          c: c,
          conflictOf: cur,
        );
      default: // 'last' or a fresh edit
        _sql.exec(
          'UPDATE nodes SET object_id = ?, modified_at = ? WHERE node_id = ?',
          [object, modifiedAt, cur.id],
        );
        _addVersion(cur.id, object, c);
        _touch(current);
    }
    return true;
  }

  bool _nodeRevert(KnownOp op, ApplyContext c) {
    final object = op.id('object_id');
    _requireFile(object);
    final n = _node(op.id('node_id'));
    if (n == null) return false;
    if (_gone(n, c)) return _lostCopy(n, object, n.modifiedAt, c);
    if (!n.isFile) return false;
    // A version without bytes may stay in the history (SYNC-5.3-r).
    if (!_sql.exists(
      'SELECT 1 FROM versions v JOIN objects o ON o.object_id = v.object_id '
      'WHERE v.node_id = ? AND v.object_id = ? AND o.state != 3',
      [n.id, object],
    )) {
      return false;
    }
    final cur = _restoreForEdit(n, c); // revert is an edit (rule 15)
    _sql.exec('UPDATE nodes SET object_id = ? WHERE node_id = ?', [
      object,
      cur.id,
    ]);
    _touch(cur.objectId);
    _touch(object);
    return true;
  }

  bool _nodeTrash(KnownOp op, ApplyContext c) {
    final n = _node(op.id('node_id'));
    if (n == null || n.purged || _isService(n.id) || n.trashedAt != null) {
      return false;
    }
    _rescue(n, c);
    _sql.exec(
      'UPDATE nodes SET trashed_at = ?, bin_from = ? WHERE node_id = ?',
      [c.date, c.date, n.id],
    );
    return true;
  }

  /// SYNC-5.3-k: untrash; a child whose folder is still in the trash goes to
  /// «Потерянные» (SYNC-5.2-h: if hidden, to «Восстановленные скрытые»).
  bool _nodeUntrash(KnownOp op, ApplyContext c) {
    final n = _node(op.id('node_id'));
    if (n == null) return false;
    if (n.purged) {
      if (!_mayReturn(n)) return false;
      // Its folder may have been hidden since.
      final hidden = _markOf(n.id).hidden;
      _returnPurged(n, _ensureLost(c, hidden: hidden), c, hidden: hidden);
      return true;
    }
    if (c.skipped case final skipped?
        when skipped.nodes.containsKey(hexOf(n.id))) {
      final hidden = _isHidden(n);
      final lost = _ensureLost(c, hidden: hidden);
      _returnSkipped(n, lost, skipped, c, hidden: hidden);
      _maybeIn(n.parent, n.id, c);
      skipped.moved.remove(hexOf(n.id));
      return true;
    }
    c.skipped?.moved.remove(hexOf(n.id));
    _escape(n, c);
    final parentTrashed = _ancestorTrashed(n.parent);
    if (n.trashedAt == null && !parentTrashed) return false;
    _untrash(n.id);
    final parent = parentTrashed ? _takeOut(n, c) : n.parent;
    _setPlace(_node(n.id)!, parent, n.name, trashed: false);
    return true;
  }

  /// SYNC-5.3-r: the tombstone [n] is of a purge by the term, and its bytes
  /// are in the channel.
  bool _mayReturn(_Node n) => n.purgedByTerm && !_erased(n.objectId);

  /// SYNC-5.3-r: the file or folder [n] was restored or moved before a purge
  /// by the term, but the operation came after it: it goes to [parent] with
  /// all that lay in it and is still in the channel.
  void _returnPurged(
    _Node n,
    Uint8List? parent,
    ApplyContext c, {
    required bool hidden,
  }) {
    if (hidden) {
      _sql.exec('UPDATE nodes SET hidden = 1 WHERE node_id = ?', [n.id]);
    }
    _revive([(_node(n.id)!, parent: parent, above: n.trashedAt)], c);
  }

  /// Tombstones of a purge by the term under the folder [id].
  List<_Node> _purgedIn(Uint8List id) => [
    for (final r in _sql.select(
      'SELECT * FROM nodes WHERE parent_id = ? AND purged = 2 '
      'ORDER BY node_id',
      [id],
    ))
      if (_Node(r) case final n when !_erased(n.objectId)) n,
  ];

  /// SYNC-5.3-r: makes the tombstones of [queue] and those under them live, a
  /// folder before what lies in it, neighbours by node_id; `above`: since
  /// when the tombstone of the folder is in the bin.
  void _revive(
    List<(_Node, {Uint8List? parent, int? above})> queue,
    ApplyContext c, {
    bool Function(_Node)? only,
  }) {
    for (var i = 0; i < queue.length; i++) {
      final (t, :parent, :above) = queue[i];
      final trashedAt = t.trashedAt == above ? null : t.trashedAt;
      _sql.exec(
        'UPDATE nodes SET purged = 0, purged_place = NULL, trashed_at = ?, '
        'bin_from = ? WHERE node_id = ?',
        [trashedAt, trashedAt == null ? null : c.date, t.id],
      );
      c.gap?.gone.remove(hexOf(t.id));
      _setPlace(t, parent, t.name, trashed: trashedAt != null);
      // Of a hidden file they stay: they tell that content was hidden.
      if (t.isFile && !_markOf(t.id).hidden) {
        _sql.exec(
          'DELETE FROM versions WHERE node_id = ? AND object_id IN '
          '(SELECT object_id FROM objects WHERE state = 3)',
          [t.id],
        );
      }
      for (final v in _sql.select(
        'SELECT object_id FROM versions WHERE node_id = ?',
        [t.id],
      )) {
        _touch(v['object_id']! as Uint8List);
      }
      for (final child in _purgedIn(t.id)) {
        if (only != null && !only(child)) continue;
        queue.add((child, parent: t.id, above: t.trashedAt));
      }
    }
  }

  /// Whether the bytes of [object] are gone from the channel.
  bool _erased(Uint8List? object) => _sql.exists(
    'SELECT 1 FROM objects WHERE object_id = ? AND state IN (3, 4)',
    [object],
  );

  /// SYNC-12.2-b: [n] of a skipped purge goes to [parent], where the channel
  /// put it by SYNC-5.3-r. It is alive there, and so is what only the same
  /// purges deleted; but not files without bytes, nor what another purge
  /// deleted.
  void _returnSkipped(
    _Node n,
    Uint8List? parent,
    SkippedPurges skipped,
    ApplyContext c, {
    required bool hidden,
  }) {
    final purges = {...skipped.nodes[hexOf(n.id)]!};
    // What the snapshot has as purged by the term.
    final purged = <(_Node, {Uint8List? parent, int? above})>[];
    for (final r in _sql.select(
      '$_subtree SELECT node_id, object_id, purged FROM nodes JOIN sub ON '
      'node_id = sub.id',
      [n.id],
    )) {
      if (r['purged'] != 0) continue;
      final id = r['node_id']! as Uint8List, hex = hexOf(id);
      // Before [n] leaves the bin.
      final above = _markOf(id).trashedAt;
      for (final t in _purgedIn(id)) {
        purged.add((t, parent: id, above: above));
      }
      final o = r['object_id'] as Uint8List?;
      if (o != null && skipped.collected.contains(hexOf(o))) continue;
      if (skipped.nodes[hex]?.every(purges.contains) ?? false) {
        skipped.nodes.remove(hex);
      }
    }
    skipped.placed.add(hexOf(n.id));
    _untrash(n.id);
    if (hidden) _hide(n.id);
    _setPlace(n, parent, n.name, trashed: false);
    _sql.exec(
      '$_subtree UPDATE nodes SET bin_from = ? WHERE node_id IN '
      '(SELECT id FROM sub) AND purged = 0 AND trashed_at IS NOT NULL',
      [n.id, c.date],
    );
    if (purged.isEmpty) return;
    _revive(purged, c);
    // Tombstones there if the purge of [n] was empty.
    final purge = skipped.count++;
    for (final (t, parent: _, above: _) in purged) {
      skipped.nodes[hexOf(t.id)] = {purge};
      skipped.moved.add(hexOf(t.id));
    }
  }

  /// SYNC-12.2-b: [n] is restored or edited; the channel took it out to
  /// «Потерянные» if a folder above it is in the bin there.
  void _escape(_Node n, ApplyContext c) {
    final skipped = c.skipped;
    if (skipped == null || !_isUnder(n.parent, skipped.placed)) return;
    final hidden = _isHidden(n);
    // Out of sight there too, whatever happens to the folder here.
    if (hidden) _hide(n.id);
    _maybeIn(hidden ? hiddenFolderId : lostFolderId, n.id, c);
  }

  /// SYNC-5.3-k: the folder for [n], restored or edited in a folder that is
  /// in the bin.
  Uint8List _takeOut(_Node n, ApplyContext c) {
    // SYNC-12.2-b: if that folder is in the bin only here, it stayed there.
    if (c.skipped case final skipped? when _isUnder(n.parent, skipped.placed)) {
      _maybeIn(n.parent, n.id, c);
    }
    return _ensureLost(c, hidden: _isHidden(n));
  }

  /// SYNC-12.2-b: the user deletes the folder [n]: what the channel may have
  /// taken out of it does not go with it.
  void _rescue(_Node n, ApplyContext c) {
    final elsewhere = c.skipped?.elsewhere;
    if (elsewhere == null || elsewhere.isEmpty) return;
    final out = {hexOf(lostFolderId), hexOf(hiddenFolderId)};
    for (final r in _sql.select(
      '$_subtree SELECT nodes.* FROM nodes JOIN sub ON node_id = sub.id '
      'WHERE purged = 0',
      [n.id],
    )) {
      final e = _Node(r);
      if (bytesEqual(e.id, n.id) ||
          !(elsewhere[hexOf(e.id)]?.any(out.contains) ?? false)) {
        continue;
      }
      _setPlace(e, _ensureLost(c, hidden: _isHidden(e)), e.name);
      // If the purge was not empty, it stayed there.
      _maybeIn(e.parent, e.id, c);
    }
  }

  /// SYNC-12.2-b: what was hidden or moved may hide a folder a node may be
  /// in: then it hides the node too.
  void _hideElsewhere(ApplyContext c) {
    final elsewhere = c.skipped?.elsewhere;
    if (elsewhere == null) return;
    // One of them may lie in another.
    for (var any = true; any;) {
      any = false;
      for (final MapEntry(key: id, value: folders) in elsewhere.entries) {
        if (!folders.any(_hiddenPlace)) continue;
        _hide(hexDecode(id));
        any |= _sql.changes > 0;
      }
    }
  }

  bool _hiddenPlace(String folder) =>
      folder == hexOf(hiddenFolderId) || _markOf(hexDecode(folder)).hidden;

  void _hide(Uint8List id) => _sql.exec(
    'UPDATE nodes SET hidden = 1 WHERE node_id = ? AND purged = 0 AND '
    'hidden = 0',
    [id],
  );

  /// The node `?` and all below it as `sub(id)`, a folder before its content.
  static const _subtree =
      'WITH RECURSIVE sub(id) AS (SELECT ? UNION ALL SELECT node_id FROM '
      'nodes JOIN sub ON nodes.parent_id = sub.id)';

  /// SYNC-5.3-p: what a tombstone made of [node] records, given the same of
  /// its folder: the place, whether it is hidden and since when in the bin.
  _Mark _markIn(_Mark above, Map<String, Object?> node) {
    final own = node['trashed_at'] as int?;
    final bin = above.trashedAt;
    return (
      place: placeIn(_crypto, above.place, node['name_key']! as String),
      hidden: above.hidden || node['hidden'] == 1,
      trashedAt: own == null || (bin != null && bin < own) ? bin : own,
    );
  }

  /// SYNC-5.3-p: [_markIn] for [id] by the present folders.
  _Mark _markOf(Uint8List id) {
    final chain = <Map<String, Object?>>[];
    Uint8List? at = id;
    while (at != null) {
      final n = _sql.one(
        'SELECT parent_id, name_key, hidden, trashed_at FROM nodes '
        'WHERE node_id = ?',
        [at],
      );
      if (n == null) break;
      chain.add(n);
      at = n['parent_id'] as Uint8List?;
    }
    return chain.reversed.fold(_rootMark, _markIn);
  }

  /// SYNC-7.1-p: whether [n] is in the trash longer than the term allows by
  /// the date of the message: it may have been restored, or the term made
  /// longer, or its folder got a new node (SYNC-5.3-b), while the operation
  /// waited to be sent. On an emergency mirror map the dates say nothing
  /// (SYNC-12.2-b).
  bool _binExpired(_Node n, ApplyContext c) {
    final at = n.binFrom, days = trashDaysIn(_sql);
    if (days == trashNeverPurge) return false;
    if (c.skipped case final skipped?) {
      return at != null || skipped.moved.contains(hexOf(n.id));
    }
    return at != null && c.date - at > days * 24 * 3600;
  }

  /// SYNC-12.2-b: what lies outside the folder with the nodes [ids] here but
  /// maybe in it in the channel, with all below: a purge of the folder may
  /// have deleted it there.
  List<Uint8List> _mayLieIn(List<Uint8List> ids, SkippedPurges skipped) {
    final covered = {...ids.map(hexOf)};
    final also = <Uint8List>[];
    // One of them may lie in another.
    for (var size = 0; size != covered.length;) {
      size = covered.length;
      for (final MapEntry(key: id, value: from) in skipped.elsewhere.entries) {
        if (covered.contains(id) ||
            !from.any((f) => _isUnder(hexDecode(f), covered))) {
          continue;
        }
        covered.add(id);
        skipped.moved.add(id);
        for (final r in _sql.select('$_subtree SELECT id FROM sub', [
          hexDecode(id),
        ])) {
          also.add(r['id']! as Uint8List);
        }
      }
    }
    return also;
  }

  /// SYNC-5.3-k: a folder and all its descendants become tombstones: 2 by
  /// the trash term, 1 by the user, also those the term made (SYNC-5.3-r).
  bool _nodePurge(KnownOp op, ApplyContext c) {
    final n = _node(op.id('node_id'));
    if (n == null || _isService(n.id)) return false;
    final expired = op['expired'] == true;
    if (n.purged && (expired || !n.purgedByTerm)) return false;
    if (expired && !_binExpired(n, c)) return false;
    if (!expired) _rescue(n, c);
    final ids = <Uint8List>[
      for (final r in _sql.select('$_subtree SELECT id FROM sub', [n.id]))
        r['id']! as Uint8List,
    ];
    if (!expired) {
      for (final id in ids) {
        _sql.exec(
          'UPDATE nodes SET purged = 1 WHERE node_id = ? AND purged = 2',
          [id],
        );
      }
      if (n.purged) return true;
    }
    if (c.skipped case final skipped?) {
      final also = _mayLieIn(ids, skipped);
      final purge = skipped.count++;
      for (final id in [if (expired) ...ids, ...also]) {
        (skipped.nodes[hexOf(id)] ??= {}).add(purge);
        // As the tombstone would record it (SYNC-5.3-p).
        if (_markOf(id).hidden) _hide(id);
      }
      if (expired) return false;
      skipped.copies.addAll(also.map(hexOf));
    }
    final marks = {if (n.parent case final p?) hexOf(p): _markOf(p)};
    for (final id in ids) {
      final row = _sql.one(
        'SELECT object_id, parent_id, name_key, hidden, trashed_at, purged '
        'FROM nodes WHERE node_id = ?',
        [id],
      )!;
      // A tombstone below held nothing: its file was deleted earlier.
      final held = row['purged'] == 0;
      if (row['object_id'] case final Uint8List o) {
        _touch(o);
        if (held) _purgedFiles.add(hexOf(o));
      }
      final parent = row['parent_id'] as Uint8List?;
      final mark = _markIn(
        parent == null ? _rootMark : marks[hexOf(parent)]!,
        row,
      );
      marks[hexOf(id)] = mark;
      for (final v in _sql.select(
        'SELECT object_id FROM versions WHERE node_id = ?',
        [id],
      )) {
        final o = v['object_id']! as Uint8List;
        _touch(o);
        if (held) _purgedFiles.add(hexOf(o));
      }
      // SYNC-5.3-p: a tombstone below keeps what it recorded when purged.
      _sql.exec(
        'UPDATE nodes SET purged = ?, purged_place = ?, hidden = ?, '
        'trashed_at = ?, bin_from = NULL WHERE node_id = ? AND purged = 0',
        [expired ? 2 : 1, mark.place, mark.hidden ? 1 : 0, mark.trashedAt, id],
      );
      _sql.exec('DELETE FROM conflicts WHERE node_id = ?', [id]);
      _sql.exec('DELETE FROM album_items WHERE node_id = ?', [id]);
      _ftsSet(id, null);
    }
    return true;
  }

  /// 5.4: keep one version or split versions into separate files.
  bool _conflictResolve(KnownOp op, ApplyContext c) {
    final n = _node(op.id('node_id'));
    if (n == null) return false;
    if (_gone(n, c)) {
      // SYNC-5.2-t: the decision is not lost — copies as above.
      if (op.has('keep')) return _lostCopy(n, op.id('keep'), n.modifiedAt, c);
      for (final s in op.structs('split')) {
        _lostCopy(n, s['object_id']! as Uint8List, n.modifiedAt, c);
      }
      return true;
    }
    if (!n.isFile) return false;
    if (!_sql.exists('SELECT 1 FROM conflicts WHERE node_id = ?', [n.id])) {
      return false; // already resolved by an earlier decision
    }
    bool inConflict(Uint8List o) => _sql.exists(
      'SELECT 1 FROM conflicts WHERE node_id = ? AND object_id = ?',
      [n.id, o],
    );
    if (op.has('keep')) {
      final keep = op.id('keep');
      final isCurrent = n.objectId != null && bytesEqual(n.objectId!, keep);
      if (!isCurrent && !inConflict(keep)) return false;
      _sql.exec('UPDATE nodes SET object_id = ? WHERE node_id = ?', [
        keep,
        n.id,
      ]);
      _sql.exec('DELETE FROM conflicts WHERE node_id = ?', [n.id]);
      _touch(n.objectId);
      _touch(keep);
      return true;
    }
    var any = false;
    for (final s in op.structs('split')) {
      final o = s['object_id']! as Uint8List;
      final newId = s['new_node_id']! as Uint8List;
      if (!inConflict(o) || _isService(newId) || _node(newId) != null) continue;
      final author = _sql.one(
        'SELECT created_by, created_at FROM versions WHERE node_id = ? AND '
        'object_id = ?',
        [n.id, o],
      );
      final dev = author?['created_by'] as Uint8List? ?? c.dev;
      final date = author?['created_at'] as int? ?? c.date;
      _derivedFile(
        id: newId,
        parent: n.parent,
        name: conflictCopyName(n.name, _deviceName(dev), date),
        object: o,
        modifiedAt: n.modifiedAt,
        c: c,
        conflictOf: n,
      );
      _sql.exec('DELETE FROM conflicts WHERE node_id = ? AND object_id = ?', [
        n.id,
        o,
      ]);
      any = true;
    }
    return any;
  }

  // ============================================================== media

  bool _mediaEdit(KnownOp op) {
    final id = op.id('object_id');
    if (!_sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [id])) {
      return false;
    }
    _sql.exec('INSERT OR IGNORE INTO media(object_id) VALUES (?)', [id]);
    var any = false;
    for (final f in const ['taken_at', 'lat_e7', 'lon_e7']) {
      if (!op.has(f)) continue;
      _sql.exec('UPDATE media SET $f = ? WHERE object_id = ?', [op[f], id]);
      any = true;
    }
    return any;
  }

  bool _thumbsAdd(KnownOp op) {
    final pack = op.id('pack_id');
    for (final e in op.structs('entries')) {
      final obj = e['object_id']! as Uint8List;
      final old = _sql.one(
        'SELECT pack_id FROM thumbs WHERE object_id = ? AND size_class = ?',
        [obj, e['size_class']],
      );
      _touch(old?['pack_id'] as Uint8List?);
      _sql.exec(
        'INSERT INTO thumbs(object_id, size_class, pack_id, idx) VALUES '
        '(?, ?, ?, ?) ON CONFLICT(object_id, size_class) DO UPDATE SET '
        'pack_id = excluded.pack_id, idx = excluded.idx',
        [obj, e['size_class'], pack, e['idx']],
      );
    }
    _touch(pack);
    return true;
  }

  bool _textsAdd(KnownOp op) {
    final pack = op.id('pack_id');
    for (final e in op.structs('entries')) {
      final obj = e['object_id']! as Uint8List;
      final old = _sql.one('SELECT pack_id FROM texts WHERE object_id = ?', [
        obj,
      ]);
      _touch(old?['pack_id'] as Uint8List?);
      _sql.exec(
        'INSERT INTO texts(object_id, pack_id, idx) VALUES (?, ?, ?) '
        'ON CONFLICT(object_id) DO UPDATE SET pack_id = excluded.pack_id, '
        'idx = excluded.idx',
        [obj, pack, e['idx']],
      );
    }
    _touch(pack);
    return true;
  }

  /// SYNC-7.3-a: entries of the old packs are replaced by the new pack.
  bool _packsRepack(KnownOp op) {
    final pack = op.id('new_pack_id');
    for (final old in op.ids('old_pack_ids')) {
      _sql.exec('DELETE FROM thumbs WHERE pack_id = ?', [old]);
      _sql.exec('DELETE FROM texts WHERE pack_id = ?', [old]);
      _touch(old);
    }
    for (final e in op.structs('entries')) {
      final obj = e['object_id']! as Uint8List;
      if (e.containsKey('size_class')) {
        _sql.exec(
          'INSERT INTO thumbs(object_id, size_class, pack_id, idx) VALUES '
          '(?, ?, ?, ?) ON CONFLICT(object_id, size_class) DO UPDATE SET '
          'pack_id = excluded.pack_id, idx = excluded.idx',
          [obj, e['size_class'], pack, e['idx']],
        );
      } else {
        _sql.exec(
          'INSERT INTO texts(object_id, pack_id, idx) VALUES (?, ?, ?) '
          'ON CONFLICT(object_id) DO UPDATE SET pack_id = excluded.pack_id, '
          'idx = excluded.idx',
          [obj, pack, e['idx']],
        );
      }
    }
    _touch(pack);
    return true;
  }

  /// SYNC-7.3-d: files of container `old` move to container `new` with the
  /// same bytes, and `old` is marked (`repacked`). `new` is a registered
  /// container and every entry fits it, otherwise not understood
  /// (SYNC-4.2-u). Empty when `new` was registered before this record (by
  /// another device, while the sealed record waited) or already holds a
  /// file, when `old` is not live, or when the entries are not exactly its
  /// files in `state` 0 or 2 (a concurrent repack or a file collected
  /// since; files the channel has collected do not count on an emergency
  /// mirror map, SYNC-12.2-b). An empty one marks `new` instead, whatever
  /// the reason and its state. The order of the checks is part of the rules.
  bool _containerRepack(KnownOp op, ApplyContext c) {
    final oldId = op.id('old_object_id');
    final newId = op.id('new_object_id');
    final entries = op.structs('entries');
    final box = _sql.one('SELECT type, size FROM objects WHERE object_id = ?', [
      newId,
    ]);
    if (box == null || box['type'] != 7) {
      throw const StopApply('container.repack into an unregistered container');
    }
    // The copies in `new` have rows elsewhere: no threshold sees them.
    bool empty() {
      _sql.exec('UPDATE objects SET repacked = 1 WHERE object_id = ?', [newId]);
      return false;
    }

    // A second repack or a file `in` `new` would mix two sets of offsets in
    // one container.
    if (!c.addedInRecord.contains(hexOf(newId)) ||
        _sql.exists('SELECT 1 FROM objects WHERE container = ?', [newId])) {
      return empty();
    }
    final size = box['size']! as int;
    for (final e in entries) {
      if ((e['off']! as int) + (e['len']! as int) > size) {
        throw const StopApply('container.repack entry outside the container');
      }
      // Nested objects move with the same bytes (SYNC-7.3-d, item 2).
      final row = _sql.one(
        'SELECT container_len FROM objects WHERE object_id = ?',
        [e['object_id']],
      );
      final had = row?['container_len'] as int?;
      if (had != null && had != e['len']) {
        throw const StopApply('container.repack changes a nested length');
      }
    }
    final old = _sql.one('SELECT state FROM objects WHERE object_id = ?', [
      oldId,
    ]);
    if (old == null || old['state'] != 0) return empty();
    final live = {
      for (final r in _sql.select(
        'SELECT object_id FROM objects WHERE container = ? AND state IN (0, 2)',
        [oldId],
      ))
        hexOf(r['object_id']! as Uint8List),
    }..removeAll(c.skipped?.collected ?? const {});
    final moving = {
      for (final e in entries) hexOf(e['object_id']! as Uint8List),
    };
    if (live.length != moving.length || !live.containsAll(moving)) {
      return empty();
    }
    for (final e in entries) {
      _sql.exec(
        'UPDATE objects SET container = ?, container_off = ?, '
        'container_len = ? WHERE object_id = ?',
        [newId, e['off'], e['len'], e['object_id']],
      );
    }
    _sql.exec('UPDATE objects SET repacked = 1 WHERE object_id = ?', [oldId]);
    _touch(oldId);
    _touch(newId);
    return true;
  }

  // ============================================================= albums

  bool _albumLive(Uint8List id) => _sql.exists(
    'SELECT 1 FROM albums WHERE album_id = ? AND deleted = 0',
    [id],
  );

  bool _albumCreate(KnownOp op, ApplyContext c) {
    final id = op.id('album_id');
    if (_sql.exists('SELECT 1 FROM albums WHERE album_id = ?', [id])) {
      return false;
    }
    _sql.exec(
      'INSERT INTO albums(album_id, name, cover_node, sort, created_at) '
      'VALUES (?, ?, ?, ?, ?)',
      [
        id,
        op.text('name'),
        op.idOrNull('cover'),
        op.intOrNull('sort') ?? 0,
        c.date,
      ],
    );
    return true;
  }

  bool _albumUpdate(KnownOp op) {
    final id = op.id('album_id');
    if (!_albumLive(id)) return false;
    const cols = {'name': 'name', 'cover': 'cover_node', 'sort': 'sort'};
    var any = false;
    for (final MapEntry(:key, :value) in cols.entries) {
      if (!op.has(key)) continue;
      _sql.exec('UPDATE albums SET $value = ? WHERE album_id = ?', [
        op[key],
        id,
      ]);
      any = true;
    }
    return any;
  }

  bool _albumDelete(KnownOp op) {
    final id = op.id('album_id');
    if (!_albumLive(id)) return false;
    _sql.exec('UPDATE albums SET deleted = 1 WHERE album_id = ?', [id]);
    _sql.exec('DELETE FROM album_items WHERE album_id = ?', [id]);
    return true;
  }

  bool _albumAdd(KnownOp op, ApplyContext c) {
    final id = op.id('album_id');
    if (!_albumLive(id)) return false;
    var any = false;
    for (final node in op.ids('node_ids')) {
      final n = _node(node);
      if (n == null || n.purged) continue; // 5.2: tombstone → empty
      _sql.exec(
        'INSERT OR IGNORE INTO album_items(album_id, node_id, added_at) '
        'VALUES (?, ?, ?)',
        [id, node, c.date],
      );
      any = true;
    }
    return any;
  }

  bool _albumRemove(KnownOp op) {
    final id = op.id('album_id');
    if (!_albumLive(id)) return false;
    for (final node in op.ids('node_ids')) {
      _sql.exec('DELETE FROM album_items WHERE album_id = ? AND node_id = ?', [
        id,
        node,
      ]);
    }
    return true;
  }

  // ============================================================= shares

  /// SYNC-5.3-s: a repeated `share.create` is empty.
  bool _shareCreate(KnownOp op, ApplyContext c) {
    final id = op.id('share_id');
    if (_sql.exists('SELECT 1 FROM shares WHERE share_id = ?', [id])) {
      return false;
    }
    _sql.exec(
      'INSERT INTO shares(share_id, kind, live, mfk, password, link_key, '
      'manifest_object, manifest_msg_id, invite_hash, share_msg_ids, node_ids, '
      'created_at, expires_at, title, note, owner, allow_save) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        id,
        op.text('kind'),
        op.flag('live') ? 1 : 0,
        op.id('mfk'),
        op.flag('password') ? 1 : 0,
        op.textOrNull('link_key'),
        op.idOrNull('manifest_object'),
        op.intOrNull('manifest_msg_id'),
        op.textOrNull('invite_hash'),
        cborEncode(op['share_msg_ids']),
        cborEncode(op['node_ids']),
        c.date,
        op.intOrNull('expires_at'),
        op.text('title'),
        op.textOrNull('note'),
        op.textOrNull('owner'),
        op.flag('allow_save') ? 1 : 0,
      ],
    );
    return true;
  }

  /// SYNC-5.3-s: a manifest change applies only under the current, still
  /// open revision claimed by its author; the first one closes it.
  bool _shareClaimed(KnownOp op, ApplyContext c) {
    _sql.exec(
      'UPDATE shares SET published_revision = revision WHERE share_id = ? '
      'AND revoked_at IS NULL AND revision = ? AND revision_owner = ? '
      'AND published_revision < revision',
      [op.id('share_id'), op.integer('revision'), c.dev],
    );
    return _sql.changes > 0;
  }

  /// SYNC-5.3-s: new manifest in the same message, fields on their own,
  /// `null` clears.
  bool _shareSet(KnownOp op, ApplyContext c) {
    if (!_shareClaimed(op, c)) return false;
    final id = op.id('share_id');
    _sql.exec('UPDATE shares SET manifest_object = ? WHERE share_id = ?', [
      op.id('manifest_object'),
      id,
    ]);
    const cols = ['expires_at', 'title', 'note', 'owner', 'allow_save'];
    for (final col in cols) {
      if (!op.has(col)) continue;
      final v = op[col];
      _sql.exec('UPDATE shares SET $col = ? WHERE share_id = ?', [
        v is bool ? (v ? 1 : 0) : v,
        id,
      ]);
    }
    return true;
  }

  /// SYNC-5.3-s: a password change replaces the whole key group.
  bool _shareRekey(KnownOp op, ApplyContext c) {
    if (!_shareClaimed(op, c)) return false;
    _sql.exec(
      'UPDATE shares SET mfk = ?, password = ?, link_key = ?, invite_hash = ?, '
      'manifest_object = ?, manifest_msg_id = ?, share_msg_ids = ? '
      'WHERE share_id = ?',
      [
        op.id('mfk'),
        op.flag('password') ? 1 : 0,
        op.textOrNull('link_key'),
        op.textOrNull('invite_hash'),
        op.id('manifest_object'),
        op.integer('manifest_msg_id'),
        cborEncode(op['share_msg_ids']),
        op.id('share_id'),
      ],
    );
    return true;
  }

  /// SYNC-5.3-s: the result of a live-folder update; a taken-over revision
  /// is empty.
  bool _sharePublish(KnownOp op, ApplyContext c) {
    if (!_shareClaimed(op, c)) return false;
    _sql.exec(
      'UPDATE shares SET manifest_object = ?, share_msg_ids = ?, '
      'updated_at = ? WHERE share_id = ?',
      [
        op.id('manifest_object'),
        cborEncode(op['share_msg_ids']),
        c.date,
        op.id('share_id'),
      ],
    );
    return true;
  }

  /// SYNC-5.3-e: a revocation by the term only while the term is over by the
  /// date of the message; the dates of an emergency mirror map say nothing.
  bool _shareRevoke(KnownOp op, ApplyContext c) {
    final expired = op['expired'] == true;
    if (expired && c.skipped != null) return false;
    _sql.exec(
      'UPDATE shares SET revoked_at = ?1 WHERE share_id = ?2 AND revoked_at '
      'IS NULL AND (?3 = 0 OR expires_at < ?1)',
      [c.date, op.id('share_id'), expired ? 1 : 0],
    );
    return _sql.changes > 0;
  }

  /// SYNC-5.3-s, SHARING_SPEC.md 6.1: the first claim of revision N+1 wins.
  bool _shareUpdate(KnownOp op, ApplyContext c) {
    _sql.exec(
      'UPDATE shares SET revision = ?, revision_owner = ?, revision_at = ? '
      'WHERE share_id = ? AND revoked_at IS NULL AND revision + 1 = ?',
      [
        op.integer('revision'),
        c.dev,
        c.date,
        op.id('share_id'),
        op.integer('revision'),
      ],
    );
    return _sql.changes > 0;
  }

  // ======================================================= settings, keys

  bool _settingSet(KnownOp op) {
    final scope = op.text('scope'), key = op.text('key');
    if (op.has('value')) {
      _sql.exec(
        'INSERT INTO synced_settings(scope, key, value) VALUES (?, ?, ?) '
        'ON CONFLICT(scope, key) DO UPDATE SET value = excluded.value',
        [scope, key, cborEncode(op['value'])],
      );
    } else {
      _sql.exec('DELETE FROM synced_settings WHERE scope = ? AND key = ?', [
        scope,
        key,
      ]);
    }
    return true;
  }

  /// CRYPTO-4.3-c: only the hash of the last `keys.update`/`keys.rotate` of
  /// the current key version is legitimate.
  bool _keysUpdate(KnownOp op) {
    if (op.integer('key_version') != _sql.metaInt('key_version', 1)) {
      return false;
    }
    _sql.setMeta('keys_hash', op.id('keys_hash'));
    return true;
  }

  /// CRYPTO-4.5-d: the first `keys.rotate{v+1}` sealed with version v wins.
  bool _keysRotate(KnownOp op, ApplyContext c) {
    final current = _sql.metaInt('key_version', 1);
    final v = op.integer('new_version');
    if (v != current + 1 || c.sealedKeyVersion != current) return false;
    _sql.setMeta('key_version', v);
    _sql.setMeta('keys_hash', op.id('keys_hash'));
    return true;
  }

  bool _reencryptProgress(KnownOp op) {
    _sql.setMeta('reencrypt_progress', op.id('upto_object'));
    return true;
  }

  /// Section 5.8: a known higher version takes effect from the next
  /// operation; an unknown one stops apply (read-only).
  bool _rulesUpgrade(KnownOp op) {
    final v = op.integer('rules_version');
    if (v <= _sql.metaInt('rules_version', 1)) return false;
    if (!supportedRulesVersions.contains(v)) {
      throw StopApply('rules_version $v');
    }
    _sql.setMeta('rules_version', v);
    return true;
  }

  /// 7.4: a compaction beyond the current history start wins; done
  /// transfers are removed with it.
  bool _historyCompact(KnownOp op, ApplyContext c) {
    final upto = op.integer('upto_msg');
    c.gap?.startsFrom.putIfAbsent(
      hexOf(op.id('snapshot_object')),
      () => (_sql.metaInt('channel_epoch', 0), upto),
    );
    if (upto >= c.msgId) return false;
    final start = _sql.meta('history_start_msg') as int?;
    if (start != null && upto <= start) return false;
    _sql.setMeta('history_start_msg', upto);
    _sql.setMeta('history_compact_msg', c.msgId);
    _sql.exec('DELETE FROM transfers WHERE done = 1');
    return true;
  }

  /// 12.6 (stage 2e): the next epoch is accepted; the rest of the procedure
  /// is outside apply.
  bool _channelSwitch(KnownOp op, ApplyContext c) {
    c.gap?.startsFrom[hexOf(op.id('snapshot_object'))] = null;
    final epoch = op.integer('epoch');
    if (epoch != _sql.metaInt('channel_epoch', 0) + 1) return false;
    _sql.setMeta('channel_epoch', epoch);
    return true;
  }

  // ========================================================== transfers

  bool _deviceSend(KnownOp op, ApplyContext c) {
    final id = op.id('send_id');
    if (_sql.exists('SELECT 1 FROM transfers WHERE send_id = ?', [id])) {
      return false;
    }
    final to = op.id('to_device');
    final retired = _sql.exists(
      'SELECT 1 FROM devices WHERE device_id = ? AND retired = 1',
      [to],
    );
    _sql.exec(
      'INSERT INTO transfers(send_id, from_device, to_device, kind, object_id, '
      'name, text, sent_at, done) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        id,
        c.dev,
        to,
        op.integer('kind'),
        op.idOrNull('object_id'),
        retired ? null : op.textOrNull('name'),
        retired ? null : op.textOrNull('text'),
        c.date,
        retired ? 1 : 0,
      ],
    );
    _touch(op.idOrNull('object_id'));
    return true;
  }

  bool _deviceSendDone(KnownOp op, ApplyContext c) {
    final id = op.id('send_id');
    final r = _sql.one(
      'SELECT from_device, to_device, object_id FROM transfers WHERE send_id = '
      '? AND done = 0',
      [id],
    );
    if (r == null) return false;
    final party =
        bytesEqual(r['from_device']! as Uint8List, c.dev) ||
        bytesEqual(r['to_device']! as Uint8List, c.dev);
    if (!party) return false;
    _sql.exec(
      'UPDATE transfers SET done = 1, name = NULL, text = NULL WHERE send_id = ?',
      [id],
    );
    _touch(r['object_id'] as Uint8List?);
    return true;
  }

  // ============================================================ mirrors

  bool _mirrorSet(KnownOp op, ApplyContext c) {
    _sql.exec(
      'INSERT INTO mirrors(mirror_id, kind, owner_device, enabled, target, '
      'filter) VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(mirror_id) DO UPDATE SET '
      'kind = excluded.kind, enabled = excluded.enabled, target = '
      'excluded.target, filter = excluded.filter',
      [
        op.id('mirror_id'),
        op.integer('kind'),
        c.dev,
        op.flag('enabled') ? 1 : 0,
        op['target'],
        op['filter'],
      ],
    );
    return true;
  }

  bool _mirrorSeen(KnownOp op, ApplyContext c) {
    _sql.exec(
      'UPDATE mirrors SET seen_upto_msg = max(coalesce(seen_upto_msg, 0), ?), '
      'seen_at = ? WHERE mirror_id = ? AND owner_device = ?',
      [op.integer('upto_msg'), c.date, op.id('mirror_id'), c.dev],
    );
    return _sql.changes > 0;
  }

  bool _mirrorTake(KnownOp op, ApplyContext c) {
    _sql.exec('UPDATE mirrors SET owner_device = ? WHERE mirror_id = ?', [
      c.dev,
      op.id('mirror_id'),
    ]);
    return _sql.changes > 0;
  }

  // ======================================================== ref counting

  /// SYNC-7.1-r: state 2 and `unref_since_msg` for files and packs; states
  /// 3 and 4 are not changed by references.
  void _recount(ApplyContext c) {
    if (_touched.isEmpty) return;
    final ids = _touched.toList()..sort();
    for (final hex in ids) {
      final id = hexDecode(hex);
      final o = _sql.one(
        'SELECT type, state FROM objects WHERE object_id = ?',
        [id],
      );
      if (o == null) continue;
      final type = o['type']! as int;
      if (type != 1 && type != 3 && type != 6 && type != 7) continue;
      final before = o['state']! as int;
      final referenced = switch (type) {
        1 => _fileReferenced(id),
        7 => _containerHeld(id),
        _ => _packReferenced(id),
      };
      if (referenced && before == 2) {
        _sql.exec(
          'UPDATE objects SET state = 0, unref_since_msg = NULL WHERE '
          'object_id = ?',
          [id],
        );
      } else if (!referenced && (before == 0 || before == 1)) {
        // State 4 («вне зеркала», no parts) is final: there is nothing to
        // collect, and 4 → 2 → 0 would make it "live" without parts
        // (SYNC-7.1-r as revised before the v1 freeze, review R1).
        _sql.exec(
          'UPDATE objects SET state = 2, unref_since_msg = ? WHERE '
          'object_id = ?',
          [_collectedIn.contains(hex) ? _diedWithFiles(id, c) : c.msgId, id],
        );
      } else if (!referenced && _purgedFiles.contains(hex)) {
        // A file without bytes (state 3 or 4) deleted for good: the state
        // stays, the date tells an orphaned return of it (SYNC-10-e) that
        // the file was deleted later.
        _sql.exec(
          'UPDATE objects SET unref_since_msg = ? WHERE object_id = ? AND '
          'state IN (3, 4)',
          [c.msgId, id],
        );
      }
    }
  }

  bool _fileReferenced(Uint8List id) =>
      _sql.exists('SELECT 1 FROM nodes WHERE object_id = ? AND purged = 0', [
        id,
      ]) ||
      _sql.exists(
        'SELECT 1 FROM versions v JOIN nodes n ON n.node_id = v.node_id '
        'WHERE v.object_id = ? AND n.purged = 0',
        [id],
      ) ||
      _sql.exists('SELECT 1 FROM transfers WHERE object_id = ? AND done = 0', [
        id,
      ]);

  /// SYNC-7.1-r: a container is held by its files in `state` 0 or 2.
  bool _containerHeld(Uint8List box) => _sql.exists(
    'SELECT 1 FROM objects WHERE container = ? AND state IN (0, 2)',
    [box],
  );

  /// SYNC-7.1-r, SYNC-7.2-d: a container whose last file was collected is
  /// unreferenced since the latest `unref_since_msg` of its files (they
  /// waited 30 days and every `device.seen` already), or since this
  /// `object.gc` when none has one.
  int _diedWithFiles(Uint8List box, ApplyContext c) =>
      (_sql.one(
            'SELECT max(unref_since_msg) AS m FROM objects WHERE container = ?',
            [box],
          )!['m']
          as int?) ??
      c.msgId;

  bool _packReferenced(Uint8List pack) => _sql.exists(
    'SELECT 1 FROM (SELECT object_id FROM thumbs WHERE pack_id = ? UNION ALL '
    'SELECT object_id FROM texts WHERE pack_id = ?) e LEFT JOIN objects o ON '
    'o.object_id = e.object_id WHERE o.state IS NULL OR o.state != 3',
    [pack, pack],
  );
}

/// Where a file lies in a container and the state it is registered with.
final class _Place {
  const _Place(this.container, this.off, this.len, this.initialState);
  final Uint8List container;
  final int off;
  final int len;
  final int initialState;
}

/// Length of the one-part object holding [size] bytes of a file, [padded] or
/// not (CRYPTO-5.6-a, CRYPTO-5.7-d): what `len` of a nested file must be.
/// `-1` when such a file does not fit one part (it cannot be nested).
int nestedObjectLength(int size, {required bool padded}) {
  if (size < 0 || size > ObjectFormat.maxContainerSize) return -1;
  final layout = ObjectLayout(
    ObjectEncryptor.totalLengthFor(size, padded: padded),
  );
  return layout.partCount == 1 ? layout.partLength(0) : -1;
}
