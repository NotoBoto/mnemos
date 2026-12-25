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
import 'engine.dart';
import 'names.dart';
import 'object_io.dart';
import 'ops.dart';
import 'packs.dart';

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
  /// is [dropped] (then the operation goes to [bare]), `node.create` by its path `p` (`modified_at` = `m`), the
  /// two always in one record. The folders of the paths go to [ops], ahead
  /// of the records. The first record begins with the `object.add` of the
  /// container, unless the index knows it already ([registered]).
  List<List<KnownOp>> containerRecords(
    FoundCaption c,
    ContainerIndex index,
    List<ContainerEntry> entries, {
    required bool registered,
    required bool Function(ContainerEntry e) dropped,
    required Set<KnownOp> bare,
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
        bare.add(file);
        add([file]);
        continue;
      }
      final (folder, name) = place(e.path, false, e.objectId);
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
    return records;
  }
}

/// SYNC-10-e, items 2 and 3: whether the file of entry [e], which has no row
/// in the index, does not come back from a container sent as message
/// [msgId]: its content was deleted since, or it is alive and the file is
/// there already (or was moved into a hidden folder).
bool entryStaysOut(SyncEngine engine, ContainerEntry e, int msgId) {
  final cid = e.cid;
  if (cid == null) return false;
  final sql = engine.sql;
  if (sql.exists(
    // A version stays when its file is purged and moves on when the object
    // is re-encrypted: without one the object was never a deleted file.
    'SELECT 1 FROM objects o WHERE cid = ? AND type = 1 AND state IN (2, 3) '
    'AND (unref_since_msg > ? OR created_at <= ?) AND EXISTS '
    '(SELECT 1 FROM versions v WHERE v.object_id = o.object_id)',
    [cid, msgId, engine.lastRotation()?.$2 ?? -1],
  )) {
    return true;
  }
  final live = [
    for (final r in sql.select(
      'SELECT object_id FROM objects WHERE cid = ? AND type = 1 AND state = 0',
      [cid],
    ))
      r['object_id']! as Uint8List,
  ];
  if (live.isEmpty) return false;
  final path = _segments(e.path).map(nameKey).toList();
  if (path.isEmpty || live.any((x) => objectIsHidden(engine, x))) return true;
  return live.any(
    (x) => sql
        .select(
          'SELECT n.node_id FROM nodes n WHERE n.purged = 0 AND '
          '(n.object_id = ?1 OR n.node_id IN '
          '(SELECT node_id FROM versions WHERE object_id = ?1))',
          [x],
        )
        .any((n) => _isAt(sql, n['node_id']! as Uint8List, path)),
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
    if (engine.pendingOps().any(
      (o) => o.type == 'object.add' && bytesEqual(o.id('object_id'), id),
    )) {
      return true;
    }
    return engine.sql.exists('SELECT 1 FROM own_parts WHERE object_id = ?', [
          id,
        ]) ||
        engine.sql.exists('SELECT 1 FROM own_uploads WHERE object_id = ?', [
          id,
        ]);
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
    final boxes = <(FoundCaption, List<List<KnownOp>>)>[];
    final bare = <KnownOp>{};
    if (containers) {
      n += await _containers(placer, taken, boxes, bare, nowSeconds);
    }
    engine.transaction(() {
      if (placer.ops.isNotEmpty) engine.enqueue(placer.ops, nowMs: 0);
      for (final (c, records) in boxes) {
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
          bare: bare,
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
      engine.sql.select('SELECT item FROM upload_queue').any((r) {
        final coid = (cborDecode(r['item']! as Uint8List)! as Map)['coid'];
        return coid is Uint8List && bytesEqual(coid, id);
      });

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
    List<(FoundCaption, List<List<KnownOp>>)> boxes,
    Set<KnownOp> bare,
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
        if (index.directory.entries.every((e) => _known(e.objectId))) {
          whole[hex] = box.objectId;
        }
        continue;
      }
      final out = {
        for (final e in entries)
          if (orphans && entryStaysOut(engine, e, c.msgId)) e,
      };
      boxes.add((
        c,
        placer.containerRecords(
          c,
          index,
          entries,
          registered: row != null,
          dropped: out.contains,
          bare: bare,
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
