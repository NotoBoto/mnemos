/// Preview and text packs (CRYPTO_SPEC.md 5.5, INDEX_SYNC_SPEC.md 7.3-a):
/// their plaintext formats and repacking when entries are gone or a pack
/// mixes previews of hidden and visible files.
library;

import 'dart:typed_data';

import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../format/cbor.dart';
import '../format/part_header.dart';
import 'engine.dart';
import 'journal_record.dart';
import 'object_io.dart';
import 'ops.dart';

/// Largest uncompressed pack accepted when reading.
const int maxPackBytes = 256 * 1024 * 1024;

/// SYNC-7.3-a: a pack is rebuilt when more than this share of its entries
/// belongs to collected objects.
const double repackDeletedShare = 0.10;

// ================================================================ formats

/// Thumb pack plaintext: gzip of `thumb_id(16) || length(u32) || bytes`
/// records; `thumb_id` = `object_id` (CRYPTO_SPEC.md 5.5, SYNC-7.3-a).
Uint8List encodeThumbPack(List<(Uint8List, Uint8List)> entries) {
  final b = BytesBuilder(copy: false);
  for (final (id, img) in entries) {
    if (id.length != 16) throw ArgumentError('thumb_id must be 16 bytes');
    b
      ..add(id)
      ..add(u32(img.length))
      ..add(img);
  }
  return gzipBytes(b.takeBytes());
}

List<(Uint8List, Uint8List)> decodeThumbPack(Uint8List gz) {
  final r = ByteReader(gunzipBounded(gz, maxPackBytes));
  final out = <(Uint8List, Uint8List)>[];
  while (r.remaining > 0) {
    final id = r.bytes(16);
    final n = r.u32();
    out.add((id, r.bytes(n)));
  }
  return out;
}

/// Text pack plaintext: `gzip(CBOR([[object_id, text]…]))`; `idx` is the
/// element number (SYNC-7.3-a).
Uint8List encodeTextPack(List<(Uint8List, String)> entries) => gzipBytes(
  cborEncode([
    for (final (id, t) in entries) [id, t],
  ]),
);

List<(Uint8List, String)> decodeTextPack(Uint8List gz) {
  final v = cborDecode(gunzipBounded(gz, maxPackBytes));
  if (v is! List) throw const FormatException('text pack is not a list');
  return [
    for (final e in v)
      if (e case [final Uint8List id, final String t])
        (id, t)
      else
        throw const FormatException('bad text pack entry'),
  ];
}

// ================================================================ planner

/// One entry of a pack in the index.
final class PackEntry {
  const PackEntry(this.objectId, this.idx, this.sizeClass);
  final Uint8List objectId;
  final int idx;

  /// Null for a text pack.
  final int? sizeClass;
}

/// A pack that has to be rebuilt, and how (SYNC-7.3-a).
final class RepackPlan {
  const RepackPlan({
    required this.packId,
    required this.isThumbs,
    required this.keep,
    required this.keepHidden,
  });

  final Uint8List packId;
  final bool isThumbs;

  /// Entries of live objects not under a hidden folder.
  final List<PackEntry> keep;

  /// Entries of live objects under a hidden folder: they get a pack of
  /// their own, so a visible pack never carries hidden previews.
  final List<PackEntry> keepHidden;
}

/// The object has a node (also a tombstone or a version) that is hidden or
/// lies under a hidden folder (SYNC-7.3-a, SYNC-7.3-d); a tombstone, when it
/// was purged (SYNC-5.3-p).
bool objectIsHidden(SyncEngine engine, Uint8List objectId) {
  final nodes = [
    for (final r in engine.sql.select(
      'SELECT node_id FROM nodes WHERE object_id = ? UNION '
      'SELECT node_id FROM versions WHERE object_id = ?',
      [objectId, objectId],
    ))
      r['node_id']! as Uint8List,
  ];
  for (final start in nodes) {
    Uint8List? id = start;
    for (var depth = 0; id != null && depth < 10000; depth++) {
      final n = engine.sql.one(
        'SELECT parent_id, hidden, purged_place FROM nodes WHERE node_id = ?',
        [id],
      );
      if (n == null) break;
      if (n['hidden'] == 1) return true;
      if (n['purged_place'] != null) break;
      id = n['parent_id'] as Uint8List?;
    }
  }
  return false;
}

final class PackService {
  PackService({required this.engine, required this.channel});

  final SyncEngine engine;
  final StorageChannel channel;

  bool _hidden(Uint8List objectId) => objectIsHidden(engine, objectId);

  /// SYNC-7.3-a: packs (not collected themselves) with more than 10% of
  /// entries belonging to collected objects (`state = 3`), or mixing
  /// entries of hidden and visible files.
  List<RepackPlan> plan() {
    final out = <RepackPlan>[];
    for (final isThumbs in [true, false]) {
      final table = isThumbs ? 'thumbs' : 'texts';
      final cls = isThumbs ? 'size_class' : 'NULL AS size_class';
      final packs = engine.sql.select(
        'SELECT DISTINCT t.pack_id FROM $table t JOIN objects p '
        'ON p.object_id = t.pack_id WHERE p.state != 3 ORDER BY t.pack_id',
      );
      for (final p in packs) {
        final packId = p['pack_id']! as Uint8List;
        final rows = engine.sql.select(
          'SELECT t.object_id, t.idx, $cls, coalesce(o.state, 3) AS st '
          'FROM $table t LEFT JOIN objects o ON o.object_id = t.object_id '
          'WHERE t.pack_id = ? ORDER BY t.idx',
          [packId],
        );
        final keep = <PackEntry>[], hidden = <PackEntry>[];
        var deleted = 0;
        for (final r in rows) {
          final e = PackEntry(
            r['object_id']! as Uint8List,
            r['idx']! as int,
            r['size_class'] as int?,
          );
          if (r['st'] == 3) {
            deleted++;
          } else if (_hidden(e.objectId)) {
            hidden.add(e);
          } else {
            keep.add(e);
          }
        }
        final mixed = hidden.isNotEmpty && keep.isNotEmpty;
        if (deleted > rows.length * repackDeletedShare || mixed) {
          out.add(
            RepackPlan(
              packId: packId,
              isThumbs: isThumbs,
              keep: keep,
              keepHidden: hidden,
            ),
          );
        }
      }
    }
    return out;
  }

  /// Rebuilds a pack: downloads it, uploads the new pack(s) without the
  /// collected entries and queues `object.add` + `packs.repack` for each.
  /// The old pack loses its references and goes to the normal GC (7.2).
  Future<List<Uint8List>> repack(RepackPlan plan) async {
    final o = engine.sql.one('SELECT * FROM objects WHERE object_id = ?', [
      plan.packId,
    ])!;
    final type = plan.isThumbs ? ObjectType.thumbPack : ObjectType.textPack;
    final gz = await downloadObjectWithRawKey(
      crypto: engine.crypto,
      channel: channel,
      fk: o['fk']! as Uint8List,
      objectId: plan.packId,
      type: type,
      size: o['size']! as int,
      msgIds: (cborDecode(o['part_msg_ids']! as Uint8List)! as List)
          .cast<int>(),
      partHashes: (cborDecode(o['part_hashes']! as Uint8List)! as List)
          .cast<Uint8List>(),
    );
    final ops = <KnownOp>[];
    final made = <Uint8List>[];
    final groups = [plan.keep, plan.keepHidden].where((g) => g.isNotEmpty);
    var first = true;
    for (final group in groups) {
      final Uint8List data;
      if (plan.isThumbs) {
        final all = decodeThumbPack(gz);
        data = encodeThumbPack([for (final e in group) all[e.idx]]);
      } else {
        final all = decodeTextPack(gz);
        data = encodeTextPack([for (final e in group) all[e.idx]]);
      }
      final up = await uploadObject(
        crypto: engine.crypto,
        keys: engine.keys,
        channel: channel,
        type: type,
        data: data,
        mime: 'application/octet-stream',
        mtimeMs: 0,
      );
      // Own parts: re-sealed if a rotation lands first (SYNC-4.1-e).
      engine.recordOwnParts(up.objectId, [
        for (final p in up.parts) (p.msgId, p.keyVersion),
      ]);
      ops
        ..add(up.addOp())
        ..add(
          KnownOp('packs.repack', {
            // The old pack is dropped by the first repack only: the second
            // one would otherwise delete the rows the first one just wrote.
            'old_pack_ids': first ? [plan.packId] : <Uint8List>[],
            'new_pack_id': up.objectId,
            'entries': [
              for (var i = 0; i < group.length; i++)
                {
                  'object_id': group[i].objectId,
                  'idx': i,
                  if (group[i].sizeClass != null)
                    'size_class': group[i].sizeClass,
                },
            ],
          }),
        );
      made.add(up.objectId);
      first = false;
    }
    if (ops.isEmpty) {
      // Nothing alive is left: the rows go away with an empty repack.
      // A pack needs an id: point the empty repack at the old pack, whose
      // rows it removes first.
      ops.add(
        KnownOp('packs.repack', {
          'old_pack_ids': [plan.packId],
          'new_pack_id': plan.packId,
          'entries': <Object?>[],
        }),
      );
    }
    engine.enqueue(ops, nowMs: 0);
    return made;
  }

  /// Decodes a pack this device can read, for tests and the viewer.
  Future<Uint8List> download(Uint8List packId) async {
    final o = engine.sql.one('SELECT * FROM objects WHERE object_id = ?', [
      packId,
    ])!;
    return downloadObjectWithRawKey(
      crypto: engine.crypto,
      channel: channel,
      fk: o['fk']! as Uint8List,
      objectId: packId,
      type: ObjectType.fromCode(o['type']! as int),
      size: o['size']! as int,
      msgIds: (cborDecode(o['part_msg_ids']! as Uint8List)! as List)
          .cast<int>(),
    );
  }
}
