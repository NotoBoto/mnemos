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
import '../format/cbor.dart';
import 'engine.dart';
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

  bool get isVersion => name == null;

  Map<String, Object?> encode() => {
    'node': nodeId,
    'obj': objectId,
    'parent': ?parentId,
    'name': ?name,
    'base': ?baseObjectId,
    'mtime': modifiedAt,
    'asset': ?assetKey,
  };

  static NotMovedFile decode(Map<Object?, Object?> m) => NotMovedFile(
    nodeId: m['node']! as Uint8List,
    objectId: m['obj']! as Uint8List,
    parentId: m['parent'] as Uint8List?,
    name: m['name'] as String?,
    baseObjectId: m['base'] as Uint8List?,
    modifiedAt: (m['mtime'] as int?) ?? 0,
    assetKey: m['asset'] as String?,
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
  void Function(RelocationReport report)? inTransaction,
}) async {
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
    for (final r in sql.select(
      'SELECT seq, ops FROM own_records ORDER BY seq',
    )) {
      if (seen.contains(dev, r['seq']! as int)) continue;
      for (final o in cborDecode(r['ops']! as Uint8List)! as List) {
        ops.add(Op.fromCbor(o) as KnownOp);
      }
    }
    for (final r in sql.select(
      'SELECT op, seq FROM pending_ops ORDER BY coalesce(seq, 1 << 62), '
      'local_id',
    )) {
      final seq = r['seq'] as int?;
      if (seq != null && seen.contains(dev, seq)) continue;
      ops.add(Op.fromCbor(cborDecode(r['op']! as Uint8List)) as KnownOp);
    }

    // ---- what stays behind: parts in the old channel ------------------
    final dropped = <String>{
      for (final o in ops)
        if (o.type == 'object.add' || o.type == 'object.reencrypt')
          hexOf(o.id(o.type == 'object.add' ? 'object_id' : 'new_object_id')),
    };
    final keep = <KnownOp>[];
    final files = <NotMovedFile>[];
    for (final o in ops) {
      if (_epochBound.contains(o.type)) continue;
      if (o.type == 'object.add' || o.type == 'object.reencrypt') continue;
      final refs = <String>{};
      _collectIds(o.toCbor(), refs);
      final hit = refs.intersection(dropped);
      if (hit.isEmpty) {
        keep.add(o);
        continue;
      }
      final f = _fileOf(o, snap);
      if (f != null) files.add(f);
    }

    final epoch = snap.info.channelEpoch;
    final report = RelocationReport(
      epoch: epoch,
      resentOps: keep.length,
      files: [
        for (final f in files)
          NotMovedFile(
            nodeId: f.nodeId,
            objectId: f.objectId,
            parentId: f.parentId,
            name: f.name,
            baseObjectId: f.baseObjectId,
            modifiedAt: f.modifiedAt,
            assetKey:
                sql.one(
                      'SELECT asset_key FROM local_assets WHERE node_id = ?',
                      [f.nodeId],
                    )?['asset_key']
                    as String?,
          ),
      ],
    );
    if (dryRun) return report;

    // ---- replace the state ---------------------------------------------
    final opened = snap;
    engine.transaction(() {
      sql.exec('DELETE FROM pending_ops');
      sql.exec('DELETE FROM pending_records');
      engine.forgetChannelPositions();
      engine.loadSnapshot(opened);
      // Renumbered right after the highest own seq the new epoch saw: no
      // gap in seq (5.5), no number reused there.
      sql.setLocal('last_seq', seen.maxSeq(dev));
      engine.channelRef = channelRef;
      if (keep.isNotEmpty) engine.enqueue(keep, nowMs: 0);
      // Unfinished uploads sent their parts to the old channel: over.
      for (final r in sql.select('SELECT id, item FROM upload_queue')) {
        final m = cborDecode(r['item']! as Uint8List)! as Map;
        final item = <String, Object?>{
          for (final e in m.entries) e.key as String: e.value,
        };
        for (final k in const ['oid', 'hdr', 'fk', 'cid', 'size']) {
          item.remove(k);
        }
        item['parts'] = <Object?>[];
        sql.exec('UPDATE upload_queue SET item = ? WHERE id = ?', [
          cborEncode(item),
          r['id'],
        ]);
      }
      inTransaction?.call(report);
    });
    return report;
  } finally {
    snap.close();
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

/// The file a dropped `node.create` / `node.version` stood for.
NotMovedFile? _fileOf(KnownOp o, OpenedSnapshot snap) {
  if (o.type == 'node.create' && o.integer('kind') == 2) {
    return NotMovedFile(
      nodeId: o.id('node_id'),
      objectId: o.id('object_id'),
      parentId: o.idOrNull('parent_id'),
      name: o.textOrNull('name'),
      modifiedAt: o.integer('modified_at'),
    );
  }
  if (o.type == 'node.version') {
    final node = o.id('node_id');
    final current = snap.db.select(
      'SELECT object_id FROM nodes WHERE node_id = ?',
      [node],
    );
    return NotMovedFile(
      nodeId: node,
      objectId: o.id('object_id'),
      baseObjectId: current.isEmpty
          ? null
          : current.first['object_id'] as Uint8List?,
      modifiedAt: o.integer('modified_at'),
    );
  }
  return null;
}

/// SYNC-12.6-f: what a move to [channel] would do, without writing: the
/// list «не перенесено» is shown before the user confirms the move
/// (files with an asset key are re-uploaded only if the local file is
/// still there; the host checks that).
Future<RelocationReport> previewRelocation({
  required SyncEngine engine,
  required StorageChannel channel,
  required CommonSqlite3 sqlite,
}) => relocate(
  engine: engine,
  channel: channel,
  sqlite: sqlite,
  channelRef: 0,
  dryRun: true,
);
