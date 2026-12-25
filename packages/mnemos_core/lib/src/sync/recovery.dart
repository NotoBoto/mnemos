/// Recovery without the journal (INDEX_SYNC_SPEC.md 6.5, SYNC-6.5-b) and
/// adoption of orphans (section 10, SYNC-10-b): files are found by the
/// captions of their parts and registered by ordinary operations of this
/// device, so every device converges on the result.
library;

import 'dart:typed_data';

import '../backend/channel_backend.dart';
import '../backend/channel_errors.dart';
import '../backend/channel_part_source.dart';
import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../crypto/errors.dart';
import '../crypto/object_cipher.dart';
import '../db/sql.dart';
import '../format/cbor.dart';
import '../format/container.dart';
import '../format/part_header.dart';
import '../transfer/file_transfers.dart' show queueItemMaxItems;
import 'engine.dart';
import 'names.dart';
import 'object_io.dart';
import 'ops.dart';
import 'packs.dart';

/// Root folder for files without a usable path (rules of recovery v1).
const String recoveredFolderName = 'Восстановленные';

/// SYNC-10-b: orphans younger than this (by message date) are left alone.
const int orphanMinAgeSeconds = 24 * 3600;

/// SYNC-10-e: how long an entry is left to a device that knows the date of
/// the rotation. Less than the 30 days of a garbage collection.
const int undecidedMaxAgeSeconds = 14 * 24 * 3600;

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

/// Captions of containers (`t = 7`, one part, CRYPTO-5.7-b) in the channel,
/// newest message first (SYNC-6.5-b: a file found in several containers is
/// taken from the one with the largest `msg_id`).
Future<List<FoundCaption>> scanContainers(
  SyncEngine engine,
  StorageChannel ch,
) async {
  final out = <FoundCaption>[];
  await for (final e in readWholeChannel(ch)) {
    final c = openPartCaption(
      crypto: engine.crypto,
      keys: engine.keys,
      entry: e,
    );
    if (c == null ||
        c.caption.type != ObjectType.container ||
        c.caption.partCount != 1 ||
        c.caption.fk == null) {
      continue;
    }
    out.add(c);
  }
  out.sort((a, b) => b.msgId.compareTo(a.msgId));
  return out;
}

/// The one part of a container read by ranges when the channel can
/// (`readRange`, CRYPTO-5.7-f), otherwise downloaded whole.
Future<PartSource> containerSource(StorageChannel ch, int msgId) async =>
    ch is ChannelBackend
    ? ChannelPartSource(ch, [msgId])
    : MemoryPartSource([await ch.downloadDocument(msgId)]);

bool _eqOpt(Uint8List? a, Uint8List? b) =>
    a == null ? b == null : b != null && bytesEqual(a, b);

/// Places files by path: existing live folders are reused by `name_key`,
/// missing ones are created with new random ids (one operation each).
final class PathPlacer {
  PathPlacer(this.engine);

  final SyncEngine engine;
  final ops = <KnownOp>[];
  final _made = <String, Uint8List>{};

  /// SYNC-10-e: the content (hex) registered with a node so far, with its
  /// paths ([_pathKey]).
  final _placed = <String, Set<String>>{};

  void _note(Uint8List? cid, String? path) {
    if (cid != null) (_placed[hexOf(cid)] ??= {}).add(_pathKey(path));
  }

  /// SYNC-10-e: whether the same file was placed already, from another
  /// orphan of this check.
  bool placed(ContainerEntry e) {
    final at = e.cid == null ? null : _placed[hexOf(e.cid!)];
    final path = _pathKey(e.path);
    return at != null && (path.isEmpty || at.contains(path));
  }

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
    final segs = _segments(path);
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
    _note(c.cid, c.pathTruncated ? null : c.path);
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

  /// SYNC-6.5-b, SYNC-10-e: the registration of [entries] of container [c]
  /// as records (SYNC-4.5-b): `object.add` with `in` and, unless the entry
  /// is [dropped], `node.create` by its path `p` (`modified_at` = `m`) or in
  /// the folder [beside] gives, the two always in one record. The folders of the paths go to [ops], ahead
  /// of the records. The first record begins with the `object.add` of the
  /// container, unless the index knows it already ([registered]).
  List<List<KnownOp>> containerRecords(
    FoundCaption c,
    ContainerIndex index,
    List<ContainerEntry> entries, {
    required bool registered,
    required bool Function(ContainerEntry e) dropped,
    required Uint8List? Function(ContainerEntry e) beside,
  }) {
    final box = c.caption;
    final records = <List<KnownOp>>[];
    var cost = RecordCost();
    void add(List<KnownOp> unit) {
      if (records.isEmpty || !(cost.copy()..addAll(unit)).fits) {
        records.add([]);
        cost = RecordCost();
      }
      records.last.addAll(unit);
      cost.addAll(unit);
    }

    if (!registered) {
      add([
        KnownOp('object.add', {
          'object_id': box.objectId,
          'type': ObjectType.container.code,
          'fk': box.fk!,
          'size': box.size,
          'mime': box.mime,
          'padded': true,
          'parts': [
            {'msg_id': c.msgId, 'part_hash': box.partHash},
          ],
        }),
      ]);
    }
    for (final e in entries) {
      final file = KnownOp('object.add', {
        'object_id': e.objectId,
        'type': ObjectType.file.code,
        'fk': e.fk,
        'size': e.size,
        'cid': ?e.cid,
        'mime': e.mime,
        'padded': index.padded[hexOf(e.objectId)]!,
        'parts': <Object?>[],
        'in': {'o': box.objectId, 'off': e.off, 'len': e.len},
      });
      if (dropped(e)) {
        add([file]);
        continue;
      }
      final by = beside(e);
      final (folder, name) = by == null
          ? place(e.path, false, e.objectId)
          : (by, _segments(e.path).lastOrNull ?? hexOf(e.objectId));
      add([
        file,
        KnownOp('node.create', {
          'node_id': _newId(),
          'parent_id': folder,
          'kind': 2,
          'name': name,
          'object_id': e.objectId,
          'modified_at': e.mtime,
        }),
      ]);
    }
    for (final e in entries) {
      if (!dropped(e)) _note(e.cid, e.path);
    }
    return records;
  }
}

/// SYNC-10-e, items 2 and 3: whether a file with no row in the index, with
/// the content [cid] at [path] in the directory of the container sent as
/// message [msgId] at [date], does not come back: it was deleted from that
/// place since, or it is alive and there already (or its content is, or was,
/// in a hidden folder). A file in the bin by [date] was uploaded again.
/// [twins]: the entries (hex) of the same directory with equal content; they
/// are other files and say nothing about this one. Null: only the date of a
/// `keys.rotate` this device does not know would tell.
bool? entryStaysOut(
  SyncEngine engine, {
  required Uint8List? cid,
  required String? path,
  required int msgId,
  required int date,
  required Set<String> twins,
}) {
  if (cid == null) return false;
  final sql = engine.sql;
  final keys = _segments(path).map(nameKey).toList();
  bool there(Uint8List o, {required bool purged}) =>
      _nodesOf(sql, o, purged: purged).any(
        (n) =>
            (keys.isEmpty || _isAt(sql, n, keys)) && !_binnedBy(sql, n, date),
      );
  bool other(Uint8List o) =>
      twins.isEmpty ||
      !twins.contains(hexOf(o)) &&
          !sql
              // Re-encrypted since: the version kept its date and device.
              .select(
                'SELECT t.object_id FROM versions v JOIN objects t ON '
                't.cid = ? AND t.created_at = v.created_at AND '
                't.created_by = v.created_by WHERE v.object_id = ?',
                [cid, o],
              )
              .any((t) => twins.contains(hexOf(t['object_id']! as Uint8List)));
  // The last rotation read here; a later one may have come in a snapshot.
  final last = sql.one(
    'SELECT key_version, date FROM key_rotations '
    'ORDER BY msg_id DESC LIMIT 1',
  );
  final rotation = last?['date'] as int?;
  final current = (last?['key_version'] ?? 1) == engine.keyVersion;
  var unknown = false;
  for (final r in sql.select(
    // A version stays when its file is purged and moves on when the object
    // is re-encrypted: without one the object was never a deleted file. With
    // a live node it is a file whose bytes are gone.
    'SELECT object_id, created_at, unref_since_msg FROM objects o '
    'WHERE cid = ? AND type = 1 AND state IN (2, 3) AND EXISTS '
    '(SELECT 1 FROM versions v WHERE v.object_id = o.object_id) '
    'AND NOT EXISTS (SELECT 1 FROM versions v JOIN nodes n '
    'ON n.node_id = v.node_id WHERE v.object_id = o.object_id '
    'AND n.purged = 0)',
    [cid],
  )) {
    final deletedAt = r['unref_since_msg'] as int?;
    final after = deletedAt != null && deletedAt > msgId;
    final rotated = rotation != null && r['created_at']! as int <= rotation;
    if (!after && !rotated && current) continue;
    final o = r['object_id']! as Uint8List;
    final hidden = objectIsHidden(engine, o);
    if (!hidden && !there(o, purged: true)) continue;
    if (!other(o)) continue; // last: it walks all objects with this content
    // A hidden one is not shown even when the date is unknown.
    if (after || rotated || hidden) return true;
    unknown = true;
  }
  for (final r in sql.select(
    'SELECT object_id FROM objects WHERE cid = ? AND type = 1 AND state = 0',
    [cid],
  )) {
    final o = r['object_id']! as Uint8List;
    if ((there(o, purged: false) || objectIsHidden(engine, o)) && other(o)) {
      return true;
    }
  }
  return unknown ? null : false;
}

/// The nodes of [object], as their current or an older version: the
/// tombstones ([purged]) or the others.
List<Uint8List> _nodesOf(Sql sql, Uint8List object, {required bool purged}) => [
  for (final r in sql.select(
    'SELECT n.node_id FROM nodes n WHERE n.purged = ?2 AND '
    '(n.object_id = ?1 OR n.node_id IN '
    '(SELECT node_id FROM versions WHERE object_id = ?1)) '
    'ORDER BY n.node_id',
    [object, purged ? 1 : 0],
  ))
    r['node_id']! as Uint8List,
];

/// SYNC-10-e, «Остаток скрытого контейнера»: the registered files of a
/// container that show where its missing ones belong.
final class _Neighbours {
  _Neighbours(this._sql, List<ContainerEntry> entries) {
    for (final e in entries) {
      final nodes = [
        for (final r in _sql.select(
          // Also on another object after a re-encryption (SYNC-4.5-i).
          'SELECT DISTINCT n.node_id FROM objects f JOIN objects o ON '
          'o.object_id = f.object_id OR '
          'o.cid = f.cid AND o.created_at > f.created_at '
          'JOIN versions v ON v.object_id = o.object_id AND '
          '(o.object_id = f.object_id OR v.created_at = f.created_at AND '
          'v.created_by = f.created_by) '
          'JOIN nodes n ON n.node_id = v.node_id AND n.purged = 0 '
          'WHERE f.object_id = ? ORDER BY n.node_id',
          [e.objectId],
        ))
          r['node_id']! as Uint8List,
      ];
      if (nodes.isEmpty) continue;
      final keys = _groups(e);
      for (final n in nodes) {
        final folder = _hiddenFolder(n);
        for (final k in keys) {
          _at.update(
            k,
            (first) => folder == null ? null : first,
            ifAbsent: () => folder,
          );
        }
      }
    }
  }

  final Sql _sql;

  /// For each group of registered entries ([_groups]) the hidden folder the
  /// missing files would go to: of its first node, null when any of its
  /// nodes is in the open tree.
  final _at = <String, Uint8List?>{};

  /// The groups of [e], nearest first: equal content, same folder, any.
  static List<String> _groups(ContainerEntry e) {
    final s = _segments(e.path);
    final dir = s.isEmpty ? null : s.sublist(0, s.length - 1).join('/');
    return [
      if (e.cid case final cid?) 'cid:${hexOf(cid)}',
      'dir:${_pathKey(dir)}',
      '',
    ];
  }

  /// The hidden folder for [e], or null: by its path.
  Uint8List? hiddenFor(ContainerEntry e) {
    // A hidden file with this content whose own bytes are gone.
    if (e.cid != null) {
      for (final o in _sql.select(
        'SELECT object_id FROM objects WHERE cid = ? AND type = 1 AND '
        'state IN (3, 4) ORDER BY object_id',
        [e.cid],
      )) {
        for (final n in _nodesOf(
          _sql,
          o['object_id']! as Uint8List,
          purged: false,
        )) {
          if (_hiddenFolder(n) case final folder?) return folder;
        }
      }
    }
    for (final k in _groups(e)) {
      if (_at.containsKey(k)) return _at[k];
    }
    return null;
  }

  /// The folder of node [id] when it lies in a hidden one: the nearest above
  /// that is hidden and not in the bin, otherwise its own.
  Uint8List? _hiddenFolder(Uint8List id) {
    final chain = <(Uint8List, bool, bool)>[]; // from the node's folder up
    Uint8List? at = _row(id)?['parent_id'] as Uint8List?;
    while (at != null && chain.length < 10000) {
      final n = _row(at);
      if (n == null) break;
      chain.add((at, n['hidden'] == 1, n['trashed_at'] != null));
      at = n['parent_id'] as Uint8List?;
    }
    final top = chain.lastIndexWhere((f) => f.$2); // the outermost hidden one
    if (top < 0) return null;
    final binned = chain.lastIndexWhere((f) => f.$3);
    return chain[binned < top ? binned + 1 : 0].$1;
  }

  Map<String, Object?>? _row(Uint8List id) => _sql.one(
    'SELECT parent_id, hidden, trashed_at FROM nodes WHERE node_id = ?',
    [id],
  );
}

/// Whether node [id] lies at [path] (`name_key`s from the root).
bool _isAt(Sql sql, Uint8List id, List<String> path) {
  Uint8List? at = id;
  for (final key in path.reversed) {
    if (at == null) return false;
    final n = sql.one(
      'SELECT parent_id, name_key FROM nodes WHERE node_id = ?',
      [at],
    );
    if (n == null || n['name_key'] != key) return false;
    at = n['parent_id'] as Uint8List?;
  }
  return at == null;
}

/// Whether node [id] was in the bin by [date], itself or with a folder above.
bool _binnedBy(Sql sql, Uint8List id, int date) {
  Uint8List? at = id;
  for (var depth = 0; at != null && depth < 10000; depth++) {
    final n = sql.one(
      'SELECT parent_id, trashed_at FROM nodes WHERE node_id = ?',
      [at],
    );
    if (n?['trashed_at'] case final int t when t <= date) return true;
    at = n?['parent_id'] as Uint8List?;
  }
  return false;
}

/// [path] as its `name_key`s, empty without one.
String _pathKey(String? path) => _segments(path).map(nameKey).join('/');

/// The names of a caption or directory path.
List<String> _segments(String? path) => [
  for (final s in (path ?? '').split('/'))
    if (s.isNotEmpty && s != '.' && s != '..') s,
];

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

  /// SYNC-10-b: an object this device gave up for new keys
  /// (`own_uploads.abandoned`, SYNC-4.3-e, SYNC-4.5-e) is never registered.
  bool _abandoned(Uint8List id) => engine.sql.exists(
    'SELECT 1 FROM own_uploads WHERE object_id = ? AND abandoned = 1',
    [id],
  );

  /// Messages of abandoned objects found by captions: queued for own
  /// deletion (SYNC-10-b).
  final List<int> _abandonedMsgs = [];

  /// Own uploads in progress: parts recorded but no `object.add` applied,
  /// or `object.add` still pending (SYNC-10-b, `upload_queue`), or a send
  /// begun (`own_uploads`).
  bool _ownUploading(Uint8List id) {
    if (_queuedAdds.contains(hexOf(id))) return true;
    return engine.sql.exists('SELECT 1 FROM own_parts WHERE object_id = ?', [
          id,
        ]) ||
        engine.sql.exists('SELECT 1 FROM own_uploads WHERE object_id = ?', [
          id,
        ]);
  }

  /// The queues of this device as one pass finds them (hex ids): objects with
  /// an own `object.add`, and containers of upload tasks.
  Set<String> _queuedAdds = const {}, _queuedBoxes = const {};

  void _readQueues() {
    _queuedAdds = {
      for (final o in engine.pendingOps())
        if (o.type == 'object.add') hexOf(o.id('object_id')),
    };
    _queuedBoxes = {
      for (final r in engine.sql.select('SELECT item FROM upload_queue'))
        if ((cborDecode(r['item']! as Uint8List, maxItems: queueItemMaxItems)!
                as Map)['coid']
            case final Uint8List id)
          hexOf(id),
    };
  }

  /// Message ids of containers skipped because their directory could not be
  /// read (SYNC-6.5-b: skipped with an integrity warning).
  final List<int> damagedContainers = [];

  /// Message ids of containers whose directory needs a newer Mnemos
  /// (CRYPTO-13: «обновите приложение», not an integrity warning).
  final List<int> newerContainers = [];

  /// Message ids of containers the channel did not give (a network or
  /// server error): worth another recovery later; the rest goes on.
  final List<int> unreadContainers = [];

  /// SYNC-6.5-b: registers every complete file found by captions that the
  /// index does not know, and the files of containers by their directories
  /// read by ranges. Queues the operations; returns how many files.
  Future<int> fromCaptions() => _adopt(nowSeconds: null);

  /// SYNC-10-b: the same for orphans, except those younger than 24 hours
  /// and own uploads in progress. [containers]: the files of containers too
  /// (SYNC-10-e), only when the channel was read to the end.
  Future<int> adoptOrphans(int nowSeconds, {bool containers = true}) =>
      _adopt(nowSeconds: nowSeconds, containers: containers);

  Future<int> _adopt({required int? nowSeconds, bool containers = true}) async {
    final placer = PathPlacer(engine);
    _abandonedMsgs.clear();
    if (nowSeconds != null) _readQueues();
    var n = 0;
    final taken = <String>{};
    for (final f in await scanFiles(engine, channel)) {
      if (_known(f.objectId)) continue;
      if (_abandoned(f.objectId)) {
        _abandonedMsgs.addAll(f.parts.map((p) => p.msgId));
        continue;
      }
      if (nowSeconds != null) {
        if (nowSeconds - f.date < orphanMinAgeSeconds) continue;
        if (_ownUploading(f.objectId)) continue;
      }
      await readPadded(channel, f);
      placer.addFile(f);
      taken.add(hexOf(f.objectId));
      n++;
    }
    final boxes = <(FoundCaption, List<List<KnownOp>>, Adoption)>[];
    if (containers) {
      n += await _containers(placer, taken, boxes, nowSeconds);
    }
    engine.transaction(() {
      if (placer.ops.isNotEmpty) engine.enqueue(placer.ops, nowMs: 0);
      for (final (c, records, adoption) in boxes) {
        if (records.first.length == 1 && !records.first.single.has('in')) {
          // Nothing to register in it (SYNC-10-e): a group without a file
          // is not sent.
          engine.enqueue(records.first, nowMs: 0);
          continue;
        }
        engine.enqueueRegistration(
          containerId: c.caption.objectId,
          msgDate: c.date,
          records: records,
          nowMs: 0,
          adoption: adoption,
        );
      }
    });
    if (_abandonedMsgs.isNotEmpty) engine.queuePartDeletions(_abandonedMsgs);
    return n;
  }

  /// SYNC-10-e: containers whose files all have rows, not read again.
  static const _wholeKey = 'whole_containers';

  /// SYNC-10-e: the upload or the registration of container [id] still
  /// waits on this device.
  bool _ownBox(Uint8List id) =>
      engine.sql.exists('SELECT 1 FROM pending_groups WHERE container = ?', [
        id,
      ]) ||
      _queuedBoxes.contains(hexOf(id));

  /// SYNC-6.5-b: a container's directory stands for the captions of its
  /// files. Newest container first, so a file in several containers (a
  /// repack whose old container is not collected yet) comes from the one
  /// with the largest `msg_id`; a container none of whose entries is taken
  /// is not registered; a damaged one is skipped with a warning.
  ///
  /// SYNC-10-e ([nowSeconds] given): only containers older than 24 hours
  /// that no upload or registration of this device waits for; an unknown one
  /// is always registered, and an entry that must not come back
  /// ([entryStaysOut]) is registered without a node.
  Future<int> _containers(
    PathPlacer placer,
    Set<String> taken,
    List<(FoundCaption, List<List<KnownOp>>, Adoption)> boxes,
    int? nowSeconds,
  ) async {
    final orphans = nowSeconds != null;
    final whole = {
      for (final id in (engine.sql.local(_wholeKey) as List?) ?? const [])
        hexOf(id! as Uint8List): id,
    };
    final wholeBefore = whole.length;
    final read = <String>{};
    var n = 0;
    for (final c in await scanContainers(engine, channel)) {
      final box = c.caption;
      final hex = hexOf(box.objectId);
      if (read.contains(hex)) continue; // a second document of it
      // A known container is read too: files of a registration record that
      // was lost come back from its directory. Its parts are gone in
      // `state = 3`, so it is not read then.
      final row = engine.sql.one(
        'SELECT state, fk, part_msg_ids FROM objects WHERE object_id = ?',
        [box.objectId],
      );
      if (row != null) {
        if (row['state'] == 3 || orphans && row['state'] == 4) continue;
        // Its own part only, not another document of the same name.
        final parts = cborDecode(row['part_msg_ids']! as Uint8List)! as List;
        if (!parts.contains(c.msgId) ||
            !bytesEqual(row['fk']! as Uint8List, box.fk!)) {
          continue;
        }
      } else if (_abandoned(box.objectId)) {
        _abandonedMsgs.add(c.msgId);
        continue;
      }
      if (orphans &&
          (nowSeconds - c.date < orphanMinAgeSeconds ||
              whole.containsKey(hex) ||
              _ownBox(box.objectId) ||
              row == null && _ownUploading(box.objectId))) {
        continue;
      }
      final ContainerIndex index;
      final fk = engine.crypto.secureCopy(Uint8List.fromList(box.fk!));
      try {
        index = await readContainerIndex(
          engine.crypto,
          source: await containerSource(channel, c.msgId),
          containerObjectId: box.objectId,
          containerFk: fk,
          containerSize: box.size,
        );
      } on NeedsNewerVersionException {
        newerContainers.add(c.msgId);
        continue;
      } on MnemosCryptoException {
        damagedContainers.add(c.msgId);
        continue;
      } on ChannelException {
        unreadContainers.add(c.msgId);
        continue;
      } finally {
        fk.dispose();
      }
      read.add(hex);
      final entries = [
        for (final e in index.directory.entries)
          if (!_known(e.objectId) && taken.add(hexOf(e.objectId))) e,
      ];
      if (entries.isEmpty && (row != null || !orphans)) {
        if (row != null &&
            index.directory.entries.every((e) => _known(e.objectId))) {
          whole[hex] = box.objectId;
        }
        continue;
      }
      final count = <String, int>{};
      for (final e in index.directory.entries) {
        if (e.cid case final c?) {
          count.update(hexOf(c), (n) => n + 1, ifAbsent: () => 1);
        }
      }
      final twins = {
        for (final e in index.directory.entries)
          if (e.cid != null && count[hexOf(e.cid!)]! > 1) hexOf(e.objectId),
      };
      final out = <ContainerEntry>{}, left = <ContainerEntry>{};
      for (final e in orphans ? entries : const <ContainerEntry>[]) {
        final stays = placer.placed(e)
            ? true
            : entryStaysOut(
                engine,
                cid: e.cid,
                path: e.path,
                msgId: c.msgId,
                date: c.date,
                twins: twins,
              );
        if (stays == null && nowSeconds! - c.date < undecidedMaxAgeSeconds) {
          left.add(e);
        }
        if (stays ?? false) out.add(e);
      }
      entries.removeWhere(left.contains);
      // Left to a device that knows the date; a container without a file would be
      // collected with what is left in it.
      if (left.isNotEmpty &&
          (entries.isEmpty || row == null && entries.length == out.length)) {
        continue;
      }
      final near = orphans
          ? _Neighbours(engine.sql, index.directory.entries)
          : null;
      boxes.add((
        c,
        placer.containerRecords(
          c,
          index,
          entries,
          registered: row != null,
          dropped: out.contains,
          beside: (e) => near?.hiddenFor(e),
        ),
        Adoption(
          msgId: orphans ? c.msgId : null,
          date: c.date,
          paths: {for (final e in entries) hexOf(e.objectId): e.path},
          twins: orphans ? twins : const {},
        ),
      ));
      n += entries.length - out.length;
    }
    if (whole.length != wholeBefore) {
      engine.sql.setLocal(_wholeKey, whole.values.toList());
    }
    return n;
  }
}
