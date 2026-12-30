/// Moving a device to the channel of a new epoch (INDEX_SYNC_SPEC.md 12.6,
/// "Остальные устройства", SYNC-12.6-e): the user signed in to the account
/// that now owns the storage and chose it; this device sees the same
/// `storage_id` with a higher `channel_epoch`. The local state is replaced
/// by snapshot S', own operations the new epoch has not seen are sent
/// again, and files whose parts lie in the old channel are uploaded anew
/// from their local source or listed as «не перенесено в новый канал».
library;

import 'dart:typed_data';

import 'package:sqlite3/common.dart';

import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../db/sql.dart';
import '../format/cbor.dart';
import '../transfer/file_transfers.dart' show queueItemMaxItems;
import 'engine.dart';
import 'ids.dart';
import 'names.dart';
import 'ops.dart';
import 'seen_ops.dart';
import 'snapshot_file.dart';
import 'snapshots.dart';

/// A file whose operations could not move: its parts lie in the old
/// channel. With [assetKey] it is uploaded again from this device.
final class NotMovedFile {
  const NotMovedFile({
    required this.nodeId,
    required this.objectId,
    this.parentId,
    this.name,
    this.baseObjectId,
    this.modifiedAt = 0,
    this.assetKey,
    this.after = const [],
  });

  final Uint8List nodeId;

  /// The object that stayed in the old channel.
  final Uint8List objectId;
  final Uint8List? parentId;

  /// Name of a new file (`node.create`); null for a new version.
  final String? name;

  /// For a new version: the current object of the node in S'.
  final Uint8List? baseObjectId;
  final int modifiedAt;
  final String? assetKey;

  /// SYNC-12.6-g: operations queued right after the re-upload's
  /// `node.create` / `node.version`, in the same record: the final flags,
  /// albums and trash state of the node.
  final List<KnownOp> after;

  bool get isVersion => name == null;

  NotMovedFile _withAsset(String? asset) => NotMovedFile(
    nodeId: nodeId,
    objectId: objectId,
    parentId: parentId,
    name: name,
    baseObjectId: baseObjectId,
    modifiedAt: modifiedAt,
    assetKey: asset,
    after: after,
  );

  /// With an own hidden flag (SYNC-12.6-j).
  NotMovedFile _hidden() {
    final set = after.where((o) => o.type == 'node.set').firstOrNull;
    return NotMovedFile(
      nodeId: nodeId,
      objectId: objectId,
      parentId: parentId,
      name: name,
      baseObjectId: baseObjectId,
      modifiedAt: modifiedAt,
      assetKey: assetKey,
      after: [
        KnownOp('node.set', {
          'node_id': nodeId,
          ...?set?.fields,
          'hidden': true,
        }),
        for (final o in after)
          if (!identical(o, set)) o,
      ],
    );
  }

  Map<String, Object?> encode() => {
    'node': nodeId,
    'obj': objectId,
    'parent': ?parentId,
    'name': ?name,
    'base': ?baseObjectId,
    'mtime': modifiedAt,
    'asset': ?assetKey,
    if (after.isNotEmpty) 'after': [for (final o in after) o.toCbor()],
  };

  static NotMovedFile decode(Map<Object?, Object?> m) => NotMovedFile(
    nodeId: m['node']! as Uint8List,
    objectId: m['obj']! as Uint8List,
    parentId: m['parent'] as Uint8List?,
    name: m['name'] as String?,
    baseObjectId: m['base'] as Uint8List?,
    modifiedAt: (m['mtime'] as int?) ?? 0,
    assetKey: m['asset'] as String?,
    after: [
      for (final o in (m['after'] as List?) ?? const [])
        Op.fromCbor(o) as KnownOp,
    ],
  );
}

final class RelocationReport {
  const RelocationReport({
    required this.epoch,
    required this.resentOps,
    required this.files,
  });

  final int epoch;

  /// Own operations queued again for the new channel.
  final int resentOps;

  /// Files left in the old channel: re-upload those with an asset key;
  /// show the rest as «не перенесено в новый канал».
  final List<NotMovedFile> files;

  List<NotMovedFile> get notMoved => [
    for (final f in files)
      if (f.assetKey == null) f,
  ];
}

/// No snapshot of a newer epoch in the chosen channel: it is not the new
/// home of this storage (or the switch is not finished yet).
final class NoNewerEpoch implements Exception {
  const NoNewerEpoch();
  @override
  String toString() => 'NoNewerEpoch';
}

/// Operations that carry positions or decisions of the old epoch: the new
/// epoch makes them again (SYNC-12.6-e).
const Set<String> _epochBound = {
  'checkpoint',
  'device.seen',
  'mirror.set',
  'mirror.seen',
  'mirror.take',
  'object.gc',
  'history.compact',
  'channel.switch',
};

/// Moves [engine] to [channel] of a newer epoch. [channelRef] is the new
/// channel's identity (`sync_state.channel_ref`). With [dryRun] nothing is
/// written: the report is what the move would do. [inTransaction] runs in
/// the transaction that replaces the state (the re-uploads are queued and
/// the list «не перенесено» is kept with the move, never apart from it).
Future<RelocationReport> relocate({
  required SyncEngine engine,
  required StorageChannel channel,
  required CommonSqlite3 sqlite,
  required Object channelRef,
  bool dryRun = false,
  int? nowSeconds,
  void Function(RelocationReport report)? inTransaction,
}) async {
  final now = nowSeconds ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final snapshots = SnapshotService(
    engine: engine,
    channel: channel,
    sqlite: sqlite,
  );
  OpenedSnapshot? snap;
  for (final c in await snapshots.findSnapshots(scanAll: true)) {
    try {
      final s = await snapshots.open(c);
      if (s.info.channelEpoch > engine.channelEpoch) {
        snap = s;
        break;
      }
      s.close();
    } on Object {
      continue; // unreadable or rejected: the next one
    }
  }
  if (snap == null) throw const NoNewerEpoch();
  try {
    final sql = engine.sql;
    final dev = engine.deviceId;
    final seenRaw = snap.db.select(
      "SELECT value FROM meta WHERE key = 'seen_ops'",
    );
    final seen = SeenOps.decode(
      seenRaw.isEmpty ? null : seenRaw.first['value'] as Uint8List?,
    );

    // ---- own operations the new epoch has not seen --------------------
    final ops = <KnownOp>[];
    final recordOf = Map<KnownOp, int>.identity(); // op -> own record msg
    // op -> when it was queued first (SYNC-12.6-e; SYNC-4.5-i, item 6).
    final queuedAt = Map<KnownOp, int>.identity();
    for (final r in sql.select(
      'SELECT seq, msg_id, ops, queued FROM own_records ORDER BY seq',
    )) {
      if (seen.contains(dev, r['seq']! as int)) continue;
      final msg = r['msg_id']! as int;
      final queued = switch (r['queued']) {
        final Uint8List q => cborDecode(q)! as List,
        _ => null,
      };
      for (final (i, o)
          in (cborDecode(r['ops']! as Uint8List)! as List).indexed) {
        final op = Op.fromCbor(o) as KnownOp;
        ops.add(op);
        recordOf[op] = msg;
        queuedAt[op] =
            queued?[i] as int? ?? (engine.messageDate(msg) ?? 0) * 1000;
      }
    }
    for (final r in sql.select(
      'SELECT op, seq, queued_at FROM pending_ops '
      'ORDER BY coalesce(seq, 1 << 62), local_id',
    )) {
      final seq = r['seq'] as int?;
      if (seq != null && seen.contains(dev, seq)) continue;
      final op = Op.fromCbor(cborDecode(r['op']! as Uint8List)) as KnownOp;
      ops.add(op);
      queuedAt[op] = r['queued_at']! as int;
    }

    // ---- what stays behind: parts in the old channel ------------------
    final dropped = <String>{
      for (final o in ops)
        if (o.type == 'object.add' || o.type == 'object.reencrypt')
          hexOf(o.id(o.type == 'object.add' ? 'object_id' : 'new_object_id')),
    };
    bool refersDropped(KnownOp o) {
      final refs = <String>{};
      _collectIds(o.toCbor(), refs);
      return refs.intersection(dropped).isNotEmpty;
    }

    // SYNC-12.6-g: files whose node.create stays behind move in their final
    // local state; own operations on them are not re-sent.
    final created = <String, KnownOp>{}; // node hex -> dropped node.create
    final versions = <String, KnownOp>{}; // node hex -> last dropped version
    final allVersions = <KnownOp>[];
    for (final o in ops) {
      if (_epochBound.contains(o.type) || !refersDropped(o)) continue;
      if (o.type == 'node.create' && o.integer('kind') == 2) {
        created[hexOf(o.id('node_id'))] = o;
      } else if (o.type == 'node.version') {
        versions[hexOf(o.id('node_id'))] = o;
        allVersions.add(o);
      }
    }
    // SYNC-12.6-i: a node apply made in «Потерянные» for an edit of a
    // tombstone (5.2-t), one per dropped version: lost node hex -> version.
    final lost = <String, KnownOp>{
      for (final v in allVersions)
        hexOf(
          derivedNodeId(
            engine.crypto,
            'lost',
            v.id('node_id'),
            v.id('object_id'),
          ),
        ): v,
    };
    // SYNC-12.6-j: nodes own operations put somewhere, sent again or not.
    final placed = <String>{
      for (final o in ops)
        if (_places(o)) hexOf(o.id('node_id')),
    };
    final (finalStates, hiddenHere, versionCids) = engine.optimistic(
      (q) => (
        {
          for (final hex in {...created.keys, ...versions.keys, ...lost.keys})
            hex: _FinalState.read(q, hexDecode(hex)),
        },
        {
          for (final hex in {
            ...placed,
            ...created.keys,
            ...versions.keys,
            ...lost.keys,
          })
            if (_hiddenAt(q, hexDecode(hex)).hidden) hex,
        },
        {
          for (final v in allVersions)
            hexOf(v.id('object_id')): _cidOf(q, v.id('object_id')),
        },
      ),
      nowSeconds: 0,
    );
    // A copy (SYNC-12.6-h) takes the source of its original node.
    final assetCid = <String, Uint8List?>{}; // node hex -> cid to prefer
    final assetSource = <String, Uint8List>{}; // node hex -> node of source
    for (final e in lost.entries) {
      final st = finalStates[e.key];
      if (st == null || st.purged || created.containsKey(e.key)) continue;
      // A moved node of this move, created where apply put it: same id.
      final object = e.value.id('object_id');
      created[e.key] = KnownOp('node.create', {
        'node_id': hexDecode(e.key),
        'parent_id': st.parentId,
        'kind': 2,
        'name': st.name,
        'object_id': object,
        'modified_at': st.modifiedAt,
      });
      // Its source is that of the original node, unless a later own
      // version of the lost node itself registered one of its own.
      if (!versions.containsKey(e.key)) {
        assetSource[e.key] = e.value.id('node_id');
        assetCid[e.key] = versionCids[hexOf(object)];
      }
    }
    final keep = <(KnownOp, int)>[];
    for (final o in ops) {
      if (_epochBound.contains(o.type)) continue;
      // The new epoch decides again: the file may be restored (SYNC-7.1-p),
      // the term of the share made longer (SYNC-5.3-e).
      if ((o.type == 'node.purge' || o.type == 'share.revoke') &&
          o['expired'] == true) {
        continue;
      }
      if (o.type == 'object.add' || o.type == 'object.reencrypt') continue;
      if (refersDropped(o)) continue; // node.create / node.version: below
      final kept = _withoutNodes(o, created.keys.toSet());
      if (kept != null) keep.add((kept, queuedAt[o]!));
    }

    final files = <NotMovedFile>[];
    final copyOf = <String, String>{}; // SYNC-12.6-h: copy hex -> node hex
    for (final e in created.entries) {
      final st = finalStates[e.key];
      if (st == null || st.purged) continue; // deleted by the user
      files.add(
        NotMovedFile(
          nodeId: e.value.id('node_id'),
          objectId: (versions[e.key] ?? e.value).id('object_id'),
          parentId: st.parentId,
          name: st.name,
          modifiedAt: st.modifiedAt,
          after: st.after(e.value.id('node_id'), withMetadata: true),
        ),
      );
    }
    for (final e in versions.entries) {
      if (created.containsKey(e.key)) continue; // one upload per node
      final st = finalStates[e.key];
      if (st == null || st.purged) continue;
      final node = e.value.id('node_id');
      final current = snap.db.select(
        'SELECT object_id FROM nodes WHERE node_id = ?',
        [node],
      );
      if (current.isEmpty) {
        // SYNC-12.6-h: a node another device created after the mirror; it
        // moves it itself. This version becomes a copy next to it.
        final object = e.value.id('object_id');
        final copy = newUuidV7(engine.crypto, now * 1000);
        final date = switch (recordOf[e.value]) {
          final msg? => engine.messageDate(msg) ?? now,
          null => now,
        };
        final device =
            sql.one('SELECT name FROM devices WHERE device_id = ?', [
                  dev,
                ])?['name']
                as String? ??
            '';
        assetCid[hexOf(copy)] = versionCids[hexOf(object)];
        files.add(
          NotMovedFile(
            nodeId: copy,
            objectId: object,
            parentId: st.parentId,
            name: conflictCopyName(st.name, device, date),
            modifiedAt: e.value.integer('modified_at'),
            // As a conflict copy made by apply (SYNC-5.4-h).
            after: [
              if (st.row['hidden'] != 0)
                KnownOp('node.set', {'node_id': copy, 'hidden': true}),
            ],
          ),
        );
        copyOf[hexOf(copy)] = e.key;
        assetSource[hexOf(copy)] = node;
        continue;
      }
      files.add(
        NotMovedFile(
          nodeId: node,
          objectId: e.value.id('object_id'),
          baseObjectId: current.first['object_id'] as Uint8List?,
          modifiedAt: st.modifiedAt,
          after: st.after(node, withMetadata: false),
        ),
      );
    }

    final epoch = snap.info.channelEpoch;
    final report = RelocationReport(
      epoch: epoch,
      resentOps: keep.length,
      files: [
        for (final f in files)
          f._withAsset(
            _assetOf(
              sql,
              assetSource[hexOf(f.nodeId)] ?? f.nodeId,
              assetCid[hexOf(f.nodeId)] ?? finalStates[hexOf(f.nodeId)]?.cid,
            ),
          ),
      ],
    );
    // SYNC-12.6-j is left out of a preview: it adds no file to the list.
    if (dryRun) return report;

    // ---- replace the state ---------------------------------------------
    final opened = snap;
    var done = report;
    engine.transaction(() {
      sql.exec('DELETE FROM pending_ops');
      sql.exec('DELETE FROM pending_records');
      engine.forgetChannelPositions();
      engine.loadSnapshot(opened);
      // Renumbered right after the highest own seq the new epoch saw: no
      // gap in seq (5.5), no number reused there.
      sql.setLocal('last_seq', seen.maxSeq(dev));
      engine.channelRef = channelRef;
      void queue(List<(KnownOp, int)> ops) {
        for (final (op, at) in ops) {
          engine.enqueue([op], nowMs: at);
        }
      }

      queue(keep);
      if (hiddenHere.isNotEmpty) {
        final marked = engine.optimistic(
          (q) => _toHide(q, keep, report.files, hiddenHere, copyOf),
          nowSeconds: now,
        );
        if (marked.isNotEmpty) {
          sql.exec('DELETE FROM pending_ops');
          final resent = _withHidden(keep, marked);
          queue(resent);
          done = RelocationReport(
            epoch: epoch,
            resentOps: resent.length,
            files: [
              for (final f in report.files)
                marked.contains(hexOf(f.nodeId)) ? f._hidden() : f,
            ],
          );
        }
      }
      // Unfinished uploads sent their parts to the old channel: over.
      resetUploadsForNewChannel(sql);
      inTransaction?.call(done);
    });
    return done;
  } finally {
    snap.close();
  }
}

/// Unfinished uploads after a move to another channel (SYNC-12.5,
/// SYNC-12.6): their parts went to the old channel, so a task starts
/// again. A container task (SYNC-4.5-e) keeps only its members: its keys,
/// its message in the old channel and its send in progress are dropped,
/// the container is built and registered anew in the new channel. Groups
/// of a registration not sent yet are gone with the own queue.
void resetUploadsForNewChannel(Sql sql) {
  sql.exec('DELETE FROM own_uploads');
  sql.exec(
    'DELETE FROM pending_groups WHERE grp NOT IN '
    '(SELECT grp FROM pending_ops WHERE grp IS NOT NULL)',
  );
  for (final r in sql.select('SELECT id, item FROM upload_queue')) {
    final m =
        cborDecode(r['item']! as Uint8List, maxItems: queueItemMaxItems)!
            as Map;
    final old = <String, Object?>{
      for (final e in m.entries) e.key as String: e.value,
    };
    final Map<String, Object?> item;
    if (old['kind'] == 'container') {
      item = {
        'kind': old['kind'],
        'prio': old['prio'],
        'members': old['members'],
      };
    } else {
      item = old;
      for (final k in const ['oid', 'hdr', 'fk', 'cid', 'size']) {
        item.remove(k);
      }
      item['parts'] = <Object?>[];
    }
    sql.exec('UPDATE upload_queue SET item = ? WHERE id = ?', [
      cborEncode(item),
      r['id'],
    ]);
  }
}

void _collectIds(Object? v, Set<String> out) {
  switch (v) {
    case Uint8List():
      if (v.length == 16) out.add(hexOf(v));
    case Map():
      for (final x in v.values) {
        _collectIds(x, out);
      }
    case List():
      for (final x in v) {
        _collectIds(x, out);
      }
  }
}

/// The local source of [node]: the one whose `cid` is that of the node's
/// current object, else the one registered last (a node may have several,
/// one per uploaded version).
String? _assetOf(Sql sql, Uint8List node, Uint8List? cid) {
  final rows = sql.select(
    'SELECT asset_key, cid FROM local_assets WHERE node_id = ? '
    'ORDER BY rowid DESC',
    [node],
  );
  for (final r in rows) {
    final c = r['cid'] as Uint8List?;
    if (cid != null && c != null && bytesEqual(c, cid)) {
      return r['asset_key']! as String;
    }
  }
  return rows.isEmpty ? null : rows.first['asset_key']! as String;
}

Uint8List? _cidOf(Sql q, Uint8List object) =>
    q.one('SELECT cid FROM objects WHERE object_id = ?', [object])?['cid']
        as Uint8List?;

/// SYNC-5.2-h: whether [id] or a folder above it is hidden (of a tombstone,
/// when it was purged), and the nodes passed up to the answer (hex).
({bool hidden, List<String> path}) _hiddenAt(Sql q, Uint8List? id) {
  final path = <String>[];
  Uint8List? at = id;
  for (var depth = 0; at != null && depth < 10000; depth++) {
    // Maybe not made yet; apply makes it hidden.
    if (bytesEqual(at, hiddenFolderId)) return (hidden: true, path: path);
    final n = q.one(
      'SELECT parent_id, hidden, purged FROM nodes WHERE node_id = ?',
      [at],
    );
    if (n == null) break;
    path.add(hexOf(at));
    if (n['hidden'] == 1) return (hidden: true, path: path);
    if (n['purged'] != 0) break;
    at = n['parent_id'] as Uint8List?;
  }
  return (hidden: false, path: path);
}

bool _places(KnownOp o) => o.type == 'node.create' || o.type == 'node.move';

/// SYNC-12.6-j: the nodes (hex) that get an own hidden flag. [q] is the new
/// channel with the operations of [keep] on top: what is hidden on this
/// device ([hiddenHere]) but not there waits for operations of another
/// device, which may come later or never. Not a node under a marked folder.
Set<String> _toHide(
  Sql q,
  List<(KnownOp, int)> keep,
  List<NotMovedFile> files,
  Set<String> hiddenHere,
  Map<String, String> copyOf,
) {
  final open = <String, List<String>>{}; // node hex -> folders above it
  void check(String node, String here, Uint8List? from) {
    if (!hiddenHere.contains(here)) return;
    final there = _hiddenAt(q, from);
    if (!there.hidden) open[node] = there.path;
  }

  for (final (o, _) in keep) {
    if (!_places(o)) continue;
    final id = o.id('node_id');
    check(hexOf(id), hexOf(id), id);
  }
  for (final f in files) {
    if (f.isVersion) continue; // a node of S' stays where it is
    final hex = hexOf(f.nodeId);
    check(hex, copyOf[hex] ?? hex, f.parentId);
  }
  return {
    for (final MapEntry(key: node, value: path) in open.entries)
      if (!path.any((p) => p != node && open.containsKey(p))) node,
  };
}

/// SYNC-12.6-j: [ops] with `node.set{hidden: true}` for the nodes [marked]
/// at the last operation that places each; a later own flag stays hidden.
List<(KnownOp, int)> _withHidden(List<(KnownOp, int)> ops, Set<String> marked) {
  final last = <String, int>{
    for (final (i, (o, _)) in ops.indexed)
      if (_places(o)) hexOf(o.id('node_id')): i,
  };
  final out = <(KnownOp, int)>[];
  for (final (i, (o, at)) in ops.indexed) {
    final node = _places(o) || o.type == 'node.set' ? o.id('node_id') : null;
    final hex = node == null ? null : hexOf(node);
    if (!marked.contains(hex)) {
      out.add((o, at));
    } else if (last[hex] == i) {
      final hide = KnownOp('node.set', {'node_id': node, 'hidden': true});
      // A moved node exists: hidden before it leaves its place.
      out.addAll(
        o.type == 'node.move' ? [(hide, at), (o, at)] : [(o, at), (hide, at)],
      );
    } else if (o.has('hidden') && i > last[hex]!) {
      out.add((KnownOp(o.type, {...o.fields, 'hidden': true}), at));
    } else {
      out.add((o, at));
    }
  }
  return out;
}

/// Operations whose `node_id` names one node (SYNC-12.6-g).
const Set<String> _nodeOps = {
  'node.rename',
  'node.move',
  'node.set',
  'node.trash',
  'node.untrash',
  'node.purge',
  'node.version',
  'node.revert',
  'conflict.resolve',
};

/// [o] without the moved nodes [moved] (hex): null when nothing is left.
KnownOp? _withoutNodes(KnownOp o, Set<String> moved) {
  if (moved.isEmpty) return o;
  if (_nodeOps.contains(o.type)) {
    return moved.contains(hexOf(o.id('node_id'))) ? null : o;
  }
  if (o.type == 'album.add' || o.type == 'album.remove') {
    final ids = o.ids('node_ids');
    final rest = [
      for (final id in ids)
        if (!moved.contains(hexOf(id))) id,
    ];
    if (rest.length == ids.length) return o;
    if (rest.isEmpty) return null;
    return KnownOp(o.type, {...o.fields, 'node_ids': rest});
  }
  return o;
}

/// The final local state of a node before the move (SYNC-12.6-g).
final class _FinalState {
  _FinalState(this.row, this.albums, this.cid);
  final Map<String, Object?> row;
  final List<Uint8List> albums;

  /// `cid` of the node's current object: which local source holds it.
  final Uint8List? cid;

  static _FinalState? read(Sql q, Uint8List node) {
    final r = q.one('SELECT * FROM nodes WHERE node_id = ?', [node]);
    if (r == null) return null;
    final object = r['object_id'] as Uint8List?;
    final cid = object == null ? null : _cidOf(q, object);
    return _FinalState(r, [
      for (final a in q.select(
        'SELECT i.album_id FROM album_items i JOIN albums a '
        'ON a.album_id = i.album_id WHERE i.node_id = ? AND a.deleted = 0 '
        'ORDER BY i.album_id',
        [node],
      ))
        a['album_id']! as Uint8List,
    ], cid);
  }

  bool get purged => row['purged'] != 0;
  bool get trashed => row['trashed_at'] != null;
  String get name => row['name']! as String;
  Uint8List? get parentId => row['parent_id'] as Uint8List?;
  int get modifiedAt => row['modified_at']! as int;

  /// What follows the re-upload: flags and albums for a new node (a node
  /// in S' keeps its own; its operations are re-sent), then the trash.
  List<KnownOp> after(Uint8List node, {required bool withMetadata}) => [
    if (withMetadata) ...[
      if (_flags case final f when f.isNotEmpty)
        KnownOp('node.set', {'node_id': node, ...f}),
      for (final a in albums)
        KnownOp('album.add', {
          'album_id': a,
          'node_ids': [node],
        }),
    ],
    if (trashed) KnownOp('node.trash', {'node_id': node}),
  ];

  Map<String, Object?> get _flags => {
    if (row['starred'] != 0) 'starred': true,
    if (row['color'] != null) 'color': row['color'],
    if (row['description'] != null) 'description': row['description'],
    if (row['hidden'] != 0) 'hidden': true,
    if (row['archived'] != 0) 'archived': true,
  };
}

/// SYNC-12.6-f: what a move to [channel] would do, without writing: the
/// list «не перенесено» is shown before the user confirms the move
/// (files with an asset key are re-uploaded only if the local file is
/// still there; the host checks that).
Future<RelocationReport> previewRelocation({
  required SyncEngine engine,
  required StorageChannel channel,
  required CommonSqlite3 sqlite,
  int? nowSeconds,
}) => relocate(
  engine: engine,
  channel: channel,
  sqlite: sqlite,
  channelRef: 0,
  dryRun: true,
  nowSeconds: nowSeconds,
);
