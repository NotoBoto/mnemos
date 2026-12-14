/// Recovery without the journal (INDEX_SYNC_SPEC.md 6.5, SYNC-6.5-b) and
/// adoption of orphans (section 10, SYNC-10-b): files are found by the
/// captions of their parts and registered by ordinary operations of this
/// device, so every device converges on the result.
library;

import 'dart:typed_data';

import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../db/sql.dart';
import '../format/part_header.dart';
import 'engine.dart';
import 'names.dart';
import 'object_io.dart';
import 'ops.dart';

/// Root folder for files without a usable path (rules of recovery v1).
const String recoveredFolderName = 'Восстановленные';

/// SYNC-10-b: orphans younger than this (by message date) are left alone.
const int orphanMinAgeSeconds = 24 * 3600;

/// A file object put together from its part captions.
final class FoundFile {
  FoundFile(this.parts);

  /// Captions in part order.
  final List<FoundCaption> parts;

  FoundCaption get first => parts.first;
  Uint8List get objectId => first.caption.objectId;

  /// From the part header (the caption does not carry it), see
  /// [readPadded].
  bool padded = false;

  /// Date of the newest part message.
  int get date => parts.map((p) => p.date).reduce((a, b) => a > b ? a : b);
}

/// Opens every part caption of the channel with any known key version
/// (no journal: rotation positions are unknown) and returns complete type-1
/// objects: all `pc` parts with equal `t`, `s`, `k`, `m`, `mi`, `c`.
Future<List<FoundFile>> scanFiles(SyncEngine engine, StorageChannel ch) async {
  final byObject = <String, Map<int, FoundCaption>>{};
  await for (final e in readWholeChannel(ch)) {
    final c = openPartCaption(
      crypto: engine.crypto,
      keys: engine.keys,
      entry: e,
    );
    if (c == null || c.caption.type != ObjectType.file) continue;
    byObject.putIfAbsent(
      hexOf(c.caption.objectId),
      () => {},
    )[c.caption.partIndex] = c;
  }
  final out = <FoundFile>[];
  for (final key in byObject.keys.toList()..sort()) {
    final parts = byObject[key]!;
    final f = parts.values.first.caption;
    if (parts.length != f.partCount) continue;
    final ordered = <FoundCaption>[];
    var same = true;
    for (var i = 0; i < f.partCount && same; i++) {
      final p = parts[i];
      if (p == null) {
        same = false;
        break;
      }
      final c = p.caption;
      same =
          c.type == f.type &&
          c.size == f.size &&
          c.fk != null &&
          bytesEqual(c.fk!, f.fk!) &&
          c.mtime == f.mtime &&
          c.mime == f.mime &&
          _eqOpt(c.cid, f.cid);
      ordered.add(p);
    }
    if (same) out.add(FoundFile(ordered));
  }
  return out;
}

bool _eqOpt(Uint8List? a, Uint8List? b) =>
    a == null ? b == null : b != null && bytesEqual(a, b);

/// Places files by path: existing live folders are reused by `name_key`,
/// missing ones are created with new random ids (one operation each).
final class PathPlacer {
  PathPlacer(this.engine);

  final SyncEngine engine;
  final ops = <KnownOp>[];
  final _made = <String, Uint8List>{};

  Sql get _sql => engine.sql;

  Uint8List _newId() => engine.crypto.randomBytes(16);

  Uint8List _folder(Uint8List? parent, String name) {
    final key = '${parent == null ? '' : hexOf(parent)}/${nameKey(name)}';
    final made = _made[key];
    if (made != null) return made;
    final existing = _sql.one(
      'SELECT node_id FROM nodes WHERE kind = 1 AND purged = 0 '
      'AND trashed_at IS NULL AND name_key = ? AND '
      '${parent == null ? 'parent_id IS NULL' : 'parent_id = ?'} '
      'ORDER BY node_id LIMIT 1',
      [nameKey(name), ?parent],
    );
    if (existing != null) {
      return _made[key] = existing['node_id']! as Uint8List;
    }
    final id = _newId();
    ops.add(
      KnownOp('node.create', {
        'node_id': id,
        'parent_id': parent,
        'kind': 1,
        'name': name,
        'modified_at': 0,
      }),
    );
    return _made[key] = id;
  }

  /// Folder for [path] (null: the root) and the file name; files without a
  /// path or with a truncated one go to «Восстановленные».
  (Uint8List?, String) place(String? path, bool truncated, Uint8List objectId) {
    final segs = (path ?? '')
        .split('/')
        .where((s) => s.isNotEmpty && s != '.' && s != '..')
        .toList();
    if (path == null || truncated || segs.isEmpty) {
      final name = segs.isEmpty ? hexOf(objectId) : segs.last;
      return (_folder(null, recoveredFolderName), name);
    }
    Uint8List? parent;
    for (final s in segs.sublist(0, segs.length - 1)) {
      parent = _folder(parent, s);
    }
    return (parent, segs.last);
  }

  /// `object.add` + `node.create` of a found file.
  void addFile(FoundFile f) {
    final c = f.first.caption;
    final (folder, name) = place(c.path, c.pathTruncated, c.objectId);
    ops
      ..add(
        KnownOp('object.add', {
          'object_id': c.objectId,
          'type': ObjectType.file.code,
          'fk': c.fk!,
          'size': c.size,
          'cid': ?c.cid,
          'mime': c.mime,
          'padded': f.padded,
          'parts': [
            for (final p in f.parts)
              {'msg_id': p.msgId, 'part_hash': p.caption.partHash},
          ],
        }),
      )
      ..add(
        KnownOp('node.create', {
          'node_id': _newId(),
          'parent_id': folder,
          'kind': 2,
          'name': name,
          'object_id': c.objectId,
          'modified_at': c.mtime,
        }),
      );
  }
}

/// The `padded` flag is in the part header, not in the caption: read it
/// from the start of the first part.
Future<void> readPadded(StorageChannel ch, FoundFile f) async {
  final bytes = await ch.downloadDocument(f.first.msgId);
  f.padded = PartHeader.decode(bytes).object.padded;
}

final class Recovery {
  Recovery({required this.engine, required this.channel});

  final SyncEngine engine;
  final StorageChannel channel;

  bool _known(Uint8List id) =>
      engine.sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [id]);

  /// Own uploads in progress: parts recorded but no `object.add` applied,
  /// or `object.add` still pending (SYNC-10-b, `upload_queue`).
  bool _ownUploading(Uint8List id) {
    if (engine.pendingOps().any(
      (o) => o.type == 'object.add' && bytesEqual(o.id('object_id'), id),
    )) {
      return true;
    }
    return engine.sql.exists('SELECT 1 FROM own_parts WHERE object_id = ?', [
      id,
    ]);
  }

  /// SYNC-6.5-b: registers every complete file found by captions that the
  /// index does not know. Queues the operations; returns how many files.
  Future<int> fromCaptions() => _adopt(nowSeconds: null);

  /// SYNC-10-b: the same for orphans, except those younger than 24 hours
  /// and own uploads in progress.
  Future<int> adoptOrphans(int nowSeconds) => _adopt(nowSeconds: nowSeconds);

  Future<int> _adopt({required int? nowSeconds}) async {
    final placer = PathPlacer(engine);
    var n = 0;
    for (final f in await scanFiles(engine, channel)) {
      if (_known(f.objectId)) continue;
      if (nowSeconds != null) {
        if (nowSeconds - f.date < orphanMinAgeSeconds) continue;
        if (_ownUploading(f.objectId)) continue;
      }
      await readPadded(channel, f);
      placer.addFile(f);
      n++;
    }
    if (placer.ops.isNotEmpty) engine.enqueue(placer.ops, nowMs: 0);
    return n;
  }
}
