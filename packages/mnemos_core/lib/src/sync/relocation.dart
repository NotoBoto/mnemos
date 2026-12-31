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
import '../crypto/primitives.dart';
import '../db/sql.dart';
import '../format/cbor.dart';
import '../transfer/file_transfers.dart' show queueItemMaxItems;
import 'apply.dart' show lostFolderId;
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
    final (finalStates, hiddenHere, versionCids, here) = engine.optimistic(
      (q) => (
        {
          for (final hex in {
            ...created.keys,
            ...versions.keys,
            ...lost.keys,
            for (final o in ops)
              for (final id in [
                for (final (copy, _) in _lostCopies(engine.crypto, o)) copy,
                ..._splitNodes(o),
              ])
                hexOf(id),
          })
            hex: _FinalState.read(q, hexDecode(hex)),
        },
        _hiddenIn(q.select),
        {
          for (final v in allVersions)
            hexOf(v.id('object_id')): _cidOf(q, v.id('object_id')),
        },
        _placesHere(q),
      ),
      nowSeconds: 0,
    );
    // SYNC-12.6-i: a version that went to its own node is not one of its file.
    versions.clear();
    for (final MapEntry(key: copy, value: v) in lost.entries) {
      if (finalStates[copy] == null) versions[hexOf(v.id('node_id'))] = v;
    }

    // A copy (SYNC-12.6-h) takes the source of its original node.
    final assetCid = <String, Uint8List?>{}; // node hex -> cid to prefer
    final assetSource = <String, Uint8List>{}; // node hex -> node of source
    for (final e in lost.entries) {
      final st = finalStates[e.key];
      if (st == null || st.deleted || created.containsKey(e.key)) continue;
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
    // SYNC-12.6-l: the copies sent as files: hex -> object.
    final copied = <String, Uint8List>{};
    bool inNew(String table, Uint8List id) => snap!.db.select(
      'SELECT 1 FROM ${table}s WHERE ${table}_id = ?',
      [id],
    ).isNotEmpty;
    for (final o in ops) {
      if (_epochBound.contains(o.type)) continue;
      // The new epoch decides again: the file may be restored (SYNC-7.1-p),
      // the term of the share made longer (SYNC-5.3-e).
      if ((o.type == 'node.purge' || o.type == 'share.revoke') &&
          o['expired'] == true) {
        continue;
      }
      if (o.type == 'object.add' || o.type == 'object.reencrypt') continue;
      final late = [
        // A split of the live node made these.
        if (_splitNodes(o).every((id) => finalStates[hexOf(id)] == null))
          ..._lostCopies(engine.crypto, o),
      ];
      // Alive again: a later operation may be about the node itself.
      final alive = late.isNotEmpty && here.containsKey(hexOf(o.id('node_id')));
      final copies = [
        for (final (copy, object) in late)
          if (finalStates[hexOf(copy)] case final st?
              when !st.deleted &&
                  inNew('object', object) &&
                  !(alive &&
                      (copied.containsKey(hexOf(copy)) || inNew('node', copy))))
            KnownOp('node.create', {
              'node_id': copy,
              'parent_id': st.parentId,
              'kind': 2,
              'name': st.name,
              'object_id': object,
              'modified_at': st.modifiedAt,
            }),
      ];
      for (final c in copies) {
        final hex = hexOf(c.id('node_id'));
        if (copied.containsKey(hex)) continue;
        copied[hex] = c.id('object_id');
        keep.add((c, queuedAt[o]!));
        if (finalStates[hex]!.purged) {
          final trash = KnownOp('node.trash', {'node_id': c.id('node_id')});
          keep.add((trash, queuedAt[o]!));
        }
      }
      if (copies.isNotEmpty) continue;
      if (refersDropped(o)) continue; // node.create / node.version: below
      if (late.isNotEmpty &&
          !alive &&
          late.every((c) => finalStates[hexOf(c.$1)]?.deleted ?? false)) {
        continue; // the copies are deleted too
      }
      final kept = _withoutNodes(o, created.keys.toSet());
      if (kept != null) keep.add((kept, queuedAt[o]!));
    }

    final files = <NotMovedFile>[];
    final copyOf = <String, String>{}; // SYNC-12.6-h: copy hex -> node hex
    for (final e in created.entries) {
      final st = finalStates[e.key];
      if (st == null || st.deleted) continue;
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
      if (st == null || st.deleted) continue;
      final node = e.value.id('node_id');
      final current = snap.db.select(
        'SELECT object_id FROM nodes WHERE node_id = ?',
        [node],
      );
      final made = copied[e.key];
      if (current.isEmpty && made == null) {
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
              if (st.purged) KnownOp('node.trash', {'node_id': copy}),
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
          baseObjectId: current.isEmpty
              ? made
              : current.first['object_id'] as Uint8List?,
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
      if (keep.isNotEmpty) {
        // SYNC-12.6-k
        final tried = <(String, String)>{};
        for (var again = true; again;) {
          final (saved, last) = engine.optimistic((q) {
            final saved = _beforePurges(q, keep, here, tried);
            return (
              saved,
              saved.isEmpty ? _atEnd(q, opened.db, keep, here) : null,
            );
          }, nowSeconds: now);
          again = last == null;
          final resent = [
            for (final (i, (o, at)) in keep.indexed) ...[
              for (final x in saved[i] ?? const <KnownOp>[]) (x, at),
              (o, at),
            ],
            for (final x in last ?? const <KnownOp>[]) (x, keep.last.$2),
          ];
          if (resent.length == keep.length) continue;
          keep
            ..clear()
            ..addAll(resent);
          sql.exec('DELETE FROM pending_ops');
          queue(keep);
          done = RelocationReport(
            epoch: epoch,
            resentOps: keep.length,
            files: report.files,
          );
        }
      }
      if (hiddenHere.isNotEmpty) {
        final marked = engine.optimistic(
          (q) => _toHide(q, opened.db, keep, report.files, hiddenHere, copyOf),
          nowSeconds: now,
        );
        if (marked.nodes.isNotEmpty || marked.files.isNotEmpty) {
          sql.exec('DELETE FROM pending_ops');
          final resent = _withHidden(engine, opened.db, keep, marked.nodes);
          queue(resent);
          done = RelocationReport(
            epoch: epoch,
            resentOps: resent.length,
            files: [
              for (final f in report.files)
                marked.files.contains(hexOf(f.nodeId)) ? f._hidden() : f,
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

/// SYNC-12.6-j: all that is hidden, itself or with a folder (hex).
Set<String> _hiddenIn(ResultSet Function(String, [List<Object?>]) select) => {
  for (final r in select(
    'WITH RECURSIVE sub(id) AS (SELECT node_id FROM nodes WHERE '
    'hidden = 1 OR node_id = ? UNION SELECT node_id FROM nodes JOIN '
    'sub ON parent_id = sub.id) SELECT id FROM sub',
    [hiddenFolderId],
  ))
    hexOf(r['id']! as Uint8List),
};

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

/// Where the nodes that are not deleted lie: hex -> folder, and whether the
/// node itself is in the bin.
typedef _Places = Map<String, ({String? parent, bool trashed})>;

String? _hexOrNull(Object? id) => id == null ? null : hexOf(id as Uint8List);

/// SYNC-12.6-k: the final places on this device.
_Places _placesHere(Sql q) => {
  for (final r in q.select(
    'SELECT node_id, parent_id, trashed_at FROM nodes WHERE purged = 0',
  ))
    hexOf(r['node_id']! as Uint8List): (
      parent: _hexOrNull(r['parent_id']),
      trashed: r['trashed_at'] != null,
    ),
};

/// [node] and the folders above it, itself first.
Iterable<String> _upFrom(String? node, String? Function(String) parent) sync* {
  for (var at = node; at != null; at = parent(at)) {
    yield at;
  }
}

KnownOp _moveTo(String node, String? parent) => KnownOp('node.move', {
  'node_id': hexDecode(node),
  'parent_id': parent == null ? null : hexDecode(parent),
});

/// SYNC-12.6-k: the moves that go before an operation of [ops] (its index): a
/// `node.purge` of the user that in [q], the new channel with [ops], deletes
/// for good what is not deleted on this device ([here]). [tried]: the pairs of
/// a node and a purge that have their move already.
Map<int, List<KnownOp>> _beforePurges(
  Sql q,
  List<(KnownOp, int)> ops,
  _Places here,
  Set<(String, String)> tried,
) {
  final purges = <String, int>{};
  for (final (i, (o, _)) in ops.indexed) {
    if (o.type == 'node.purge') {
      purges.putIfAbsent(hexOf(o.id('node_id')), () => i);
    }
  }
  if (purges.isEmpty) return const {};
  final dead = {
    for (final r in q.select(
      'SELECT node_id, parent_id FROM nodes WHERE purged = 1',
    ))
      hexOf(r['node_id']! as Uint8List): _hexOrNull(r['parent_id']),
  };
  final moves = <(int, String)>[];
  for (final MapEntry(key: node, value: parent) in dead.entries) {
    final place = here[node];
    if (place == null) continue;
    // It goes with its folder.
    if (parent != null && place.parent == parent) continue;
    // Places of tombstones do not change, so the first purge was the one.
    String? by;
    for (final up in _upFrom(node, (n) => dead[n])) {
      if (purges[up] case final i? when by == null || i < purges[by]!) by = up;
    }
    if (by != null && tried.add((node, by))) moves.add((purges[by]!, node));
  }
  return _byDepth(moves, here);
}

/// The moves of [nodes] to their places in [here], a folder before what lies
/// in it.
Map<int, List<KnownOp>> _byDepth(List<(int, String)> nodes, _Places here) {
  final out = <int, List<KnownOp>>{};
  for (final (i, node) in _foldersFirst(nodes, (e) => e.$2, here)) {
    (out[i] ??= []).add(_moveTo(node, here[node]!.parent));
  }
  return out;
}

List<T> _foldersFirst<T>(
  Iterable<T> nodes,
  String Function(T) id,
  _Places here,
) {
  final deep = [
    for (final n in nodes) (_upFrom(id(n), (x) => here[x]?.parent).length, n),
  ]..sort((a, b) => a.$1.compareTo(b.$1));
  return [for (final (_, n) in deep) n];
}

/// SYNC-12.6-k: what follows all of [ops]: in [q], the new channel with them
/// on top of its snapshot [before], a node they brought back, placed or put in
/// the bin is there, itself or with a folder, or is a tombstone of the term,
/// and on this device ([here]) it is not.
List<KnownOp> _atEnd(
  Sql q,
  CommonDatabase before,
  List<(KnownOp, int)> ops,
  _Places here,
) {
  final back = <String>{}, placed = <String>{};
  for (final (o, _) in ops) {
    if (o.type == 'node.move' || o.type == 'node.untrash') {
      back.add(hexOf(o.id('node_id')));
    }
    if (_placing.contains(o.type)) placed.add(hexOf(o.id('node_id')));
  }
  // The new channel, with the added operations.
  final there = <String, ({String? parent, bool trashed})?>{};
  ({String? parent, bool trashed})? at(String node) => there.putIfAbsent(
    node,
    () => switch (q.one(
      'SELECT parent_id, trashed_at FROM nodes WHERE node_id = ?',
      [hexDecode(node)],
    )) {
      final r? => (
        parent: _hexOrNull(r['parent_id']),
        trashed: r['trashed_at'] != null,
      ),
      null => null,
    },
  );
  bool binAbove(
    String? parent,
    ({String? parent, bool trashed})? Function(String) at,
  ) =>
      _upFrom(parent, (n) => at(n)?.parent).any((n) => at(n)?.trashed ?? false);

  final binned = _inBin(before.select);
  final out = <KnownOp>[];
  void put(String node) {
    final to = here[node]!.parent;
    out.add(_moveTo(node, to));
    there[node] = (parent: to, trashed: at(node)!.trashed);
  }

  // SYNC-5.3-r: they come back with their folder.
  final gone = {
    for (final r in q.select('SELECT node_id FROM nodes WHERE purged = 2'))
      hexOf(r['node_id']! as Uint8List),
  };
  final nodes = {..._inBin(q.select).keys, ...gone}.where(here.containsKey);
  for (final node in _foldersFirst(nodes, (n) => n, here)) {
    final now = at(node)!, place = here[node]!;
    final dead = gone.contains(node);
    if (dead && now.parent == place.parent && gone.contains(now.parent)) {
      continue; // it goes with its folder
    }
    final untrash =
        (dead || now.trashed && !place.trashed) &&
        (!dead && !(binned[node] ?? false) ||
            _upFrom(node, (n) => at(n)?.parent).any(back.contains));
    final move =
        untrash && dead ||
        binAbove(now.parent, at) &&
            (untrash ||
                (placed.contains(node) || !dead && !binned.containsKey(node)) &&
                    now.parent != place.parent &&
                    !place.trashed &&
                    !binAbove(place.parent, (n) => here[n]));
    if (untrash) {
      out.add(KnownOp('node.untrash', {'node_id': hexDecode(node)}));
    }
    if (move) {
      // A cycle there would make the move empty: first the folders it goes
      // into, from the top.
      if (_upFrom(place.parent, (n) => at(n)?.parent).contains(node)) {
        final folders = _upFrom(place.parent, (n) => here[n]?.parent).toList();
        for (final up in folders.reversed) {
          if (at(up) case final f? when f.parent != here[up]!.parent) put(up);
        }
      }
      put(node);
    }
    if (untrash && place.trashed) {
      out.add(KnownOp('node.trash', {'node_id': hexDecode(node)}));
    }
    there[node] = (
      parent: at(node)!.parent,
      trashed: untrash ? place.trashed : now.trashed,
    );
  }
  return out;
}

/// What is in the bin, itself (true) or only with a folder (false).
Map<String, bool> _inBin(ResultSet Function(String) select) => {
  for (final r in select(
    'WITH RECURSIVE sub(id) AS (SELECT node_id FROM nodes '
    'WHERE trashed_at IS NOT NULL AND purged = 0 '
    'UNION SELECT node_id FROM nodes JOIN sub ON parent_id = sub.id '
    'WHERE purged = 0) '
    'SELECT node_id, trashed_at FROM nodes JOIN sub ON node_id = sub.id',
  ))
    hexOf(r['node_id']! as Uint8List): r['trashed_at'] != null,
};

/// Operations that may put the node they name into a folder.
const Set<String> _placing = {
  'node.create',
  'node.move',
  'node.untrash',
  'node.version',
  'node.revert',
  'conflict.resolve',
};

/// SYNC-12.6-j: the nodes (hex) that get an own hidden flag. [q] is the new
/// channel with the operations of [keep] on top of its snapshot [before]:
/// what is hidden on this device ([hiddenHere]) but not there waits for
/// operations of another device, which may come later or never. Not a node
/// under a marked folder. Apart: those of [files], uploaded later.
({Set<String> nodes, Set<String> files}) _toHide(
  Sql q,
  CommonDatabase before,
  List<(KnownOp, int)> keep,
  List<NotMovedFile> files,
  Set<String> hiddenHere,
  Map<String, String> copyOf,
) {
  // Node hex -> folders above it.
  final open = <String, List<String>>{}, uploads = <String, List<String>>{};
  final named = <String>{
    for (final (o, _) in keep)
      if (_placing.contains(o.type)) hexOf(o.id('node_id')),
  };
  final hiddenBefore = _hiddenIn(before.select);
  for (final hex in hiddenHere) {
    final id = hexDecode(hex);
    final n = q.one('SELECT parent_id, purged FROM nodes WHERE node_id = ?', [
      id,
    ]);
    if (n == null || n['purged'] != 0) continue;
    final there = _hiddenAt(q, id);
    if (there.hidden) continue;
    // By what the operations did, whatever their type.
    final was = before.select(
      'SELECT 1 FROM nodes WHERE node_id = ? AND parent_id IS ? AND purged = 0',
      [id, n['parent_id']],
    );
    // Or the operations took what hid it off or away.
    if (was.isEmpty || named.contains(hex) || hiddenBefore.contains(hex)) {
      open[hex] = there.path;
    }
  }
  for (final f in files) {
    final hex = hexOf(f.nodeId);
    if (!hiddenHere.contains(copyOf[hex] ?? hex)) continue;
    if (f.isVersion) {
      // It may leave its folder for «Потерянные», so no folder covers it.
      if (!_hiddenAt(q, f.nodeId).hidden) uploads[hex] = const [];
    } else {
      final there = _hiddenAt(q, f.parentId);
      if (!there.hidden) uploads[hex] = there.path;
    }
  }
  // «Потерянные» covers nothing: its flag is empty if it is made later.
  final lost = hexOf(lostFolderId);
  Set<String> uncovered(Map<String, List<String>> nodes) => {
    for (final MapEntry(key: node, value: path) in nodes.entries)
      if (!path.any((p) => p != node && p != lost && open.containsKey(p))) node,
  };
  return (nodes: uncovered(open), files: uncovered(uploads));
}

/// SYNC-12.6-j: [ops] with `node.set{hidden: true}` for the nodes [marked]:
/// first of all for a node alive in the snapshot [before], for others right
/// after the operation that makes them; a later own flag stays hidden.
List<(KnownOp, int)> _withHidden(
  SyncEngine engine,
  CommonDatabase before,
  List<(KnownOp, int)> ops,
  Set<String> marked,
) {
  (KnownOp, int) hide(String hex, int at) =>
      (KnownOp('node.set', {'node_id': hexDecode(hex), 'hidden': true}), at);
  final late = <String>{};
  final out = <(KnownOp, int)>[];
  for (final hex in marked) {
    final alive = before.select(
      'SELECT 1 FROM nodes WHERE node_id = ? AND purged = 0',
      [hexDecode(hex)],
    );
    if (alive.isEmpty) {
      late.add(hex);
    } else {
      out.add(hide(hex, ops.first.$2));
    }
  }
  for (final (o, at) in ops) {
    final flag = o.type == 'node.set' && o.has('hidden');
    out.add((
      flag && marked.contains(hexOf(o.id('node_id')))
          ? KnownOp(o.type, {...o.fields, 'hidden': true})
          : o,
      at,
    ));
    if (!_placing.contains(o.type)) continue;
    for (final id in _madeBy(engine, before, o)) {
      if (late.remove(hexOf(id))) out.add(hide(hexOf(id), at));
    }
  }
  // Came back after a purge that is itself among [ops].
  for (final hex in late) {
    out.add(hide(hex, ops.last.$2));
  }
  return out;
}

/// The copies [o] makes if its node is a tombstone (SYNC-5.2-t), each with its
/// object.
Iterable<(Uint8List, Uint8List)> _lostCopies(
  CryptoPrimitives crypto,
  KnownOp o,
) sync* {
  final objects = [
    if (o.type == 'node.version' || o.type == 'node.revert') o.id('object_id'),
    if (o.type == 'conflict.resolve') ...[
      if (o.has('keep')) o.id('keep'),
      if (o.has('split'))
        for (final s in o.structs('split')) s['object_id']! as Uint8List,
    ],
  ];
  for (final object in objects) {
    yield (derivedNodeId(crypto, 'lost', o.id('node_id'), object), object);
  }
}

/// The files a `conflict.resolve{split}` of a live node makes.
Iterable<Uint8List> _splitNodes(KnownOp o) => [
  if (o.type == 'conflict.resolve' && o.has('split'))
    for (final s in o.structs('split')) s['new_node_id']! as Uint8List,
];

/// The nodes [o] may create or bring back: its own with what is purged under
/// it in [before] (SYNC-5.3-r), and those apply derives from it (SYNC-5.2-n).
Iterable<Uint8List> _madeBy(
  SyncEngine engine,
  CommonDatabase before,
  KnownOp o,
) sync* {
  final node = o.id('node_id');
  if (o.type == 'node.create') yield node;
  if (o.type == 'node.untrash' || o.type == 'node.move') {
    yield node;
    for (final r in before.select(
      'WITH RECURSIVE sub(id) AS (SELECT ? UNION SELECT node_id FROM nodes '
      'JOIN sub ON parent_id = sub.id WHERE purged = 2) SELECT id FROM sub',
      [node],
    )) {
      yield r['id']! as Uint8List;
    }
  }
  for (final (_, object) in _lostCopies(engine.crypto, o)) {
    yield derivedNodeId(engine.crypto, 'conflict', node, object);
  }
  yield* _splitNodes(o);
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
  _FinalState(this.row, this.albums, this.cid, {required this.erased});
  final Map<String, Object?> row;
  final List<Uint8List> albums;

  /// `cid` of the node's current object: which local source holds it.
  final Uint8List? cid;

  /// Whether the bytes of that object are gone from the old channel.
  final bool erased;

  static _FinalState? read(Sql q, Uint8List node) {
    final r = q.one('SELECT * FROM nodes WHERE node_id = ?', [node]);
    if (r == null) return null;
    final object = r['object_id'] as Uint8List?;
    final cid = object == null ? null : _cidOf(q, object);
    return _FinalState(
      r,
      [
        for (final a in q.select(
          'SELECT i.album_id FROM album_items i JOIN albums a '
          'ON a.album_id = i.album_id WHERE i.node_id = ? AND a.deleted = 0 '
          'ORDER BY i.album_id',
          [node],
        ))
          a['album_id']! as Uint8List,
      ],
      cid,
      erased: q.exists(
        'SELECT 1 FROM objects WHERE object_id = ? AND state IN (3, 4)',
        [object],
      ),
    );
  }

  bool get purged => row['purged'] != 0;

  /// For good: by the user, or by the trash term and its bytes are gone.
  /// Otherwise the new epoch decides on the purge again (SYNC-12.6-g).
  bool get deleted => row['purged'] == 1 || purged && erased;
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
