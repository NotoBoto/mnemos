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
import '../format/container.dart';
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

  /// SYNC-6.5-b: `object.add` of container [c] (as written at upload,
  /// SYNC-4.5-b) and, for each of its [entries], `object.add` with `in` and
  /// `node.create` by the path `p` of the directory (`modified_at` = `m`).
  /// A container the index already knows ([registered]) gets no second
  /// `object.add`: only its missing files are added.
  void addContainer(
    FoundCaption c,
    ContainerIndex index,
    List<ContainerEntry> entries, {
    bool registered = false,
  }) {
    final box = c.caption;
    if (!registered) {
      ops.add(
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
      );
    }
    for (final e in entries) {
      final (folder, name) = place(e.path, false, e.objectId);
      ops
        ..add(
          KnownOp('object.add', {
            'object_id': e.objectId,
            'type': ObjectType.file.code,
            'fk': e.fk,
            'size': e.size,
            'cid': ?e.cid,
            'mime': e.mime,
            'padded': index.padded[hexOf(e.objectId)]!,
            'parts': <Object?>[],
            'in': {'o': box.objectId, 'off': e.off, 'len': e.len},
          }),
        )
        ..add(
          KnownOp('node.create', {
            'node_id': _newId(),
            'parent_id': folder,
            'kind': 2,
            'name': name,
            'object_id': e.objectId,
            'modified_at': e.mtime,
          }),
        );
    }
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
  /// and own uploads in progress.
  Future<int> adoptOrphans(int nowSeconds) => _adopt(nowSeconds: nowSeconds);

  Future<int> _adopt({required int? nowSeconds}) async {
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
    // Orphan containers (SYNC-10-e) are adopted by their own rules, not
    // here; this is recovery by captions only.
    if (nowSeconds == null) n += await _containers(placer, taken);
    if (placer.ops.isNotEmpty) engine.enqueue(placer.ops, nowMs: 0);
    if (_abandonedMsgs.isNotEmpty) engine.queuePartDeletions(_abandonedMsgs);
    return n;
  }

  /// SYNC-6.5-b: a container's directory stands for the captions of its
  /// files. Newest container first, so a file in several containers (a
  /// repack whose old container is not collected yet) comes from the one
  /// with the largest `msg_id`; a container none of whose entries is taken
  /// is not registered; a damaged one is skipped with a warning.
  Future<int> _containers(PathPlacer placer, Set<String> taken) async {
    var n = 0;
    for (final c in await scanContainers(engine, channel)) {
      final box = c.caption;
      // A known container is read too: files of a registration record that
      // was lost come back from its directory. Its parts are gone in
      // `state = 3`, so it is not read then.
      final row = engine.sql.one(
        'SELECT state FROM objects WHERE object_id = ?',
        [box.objectId],
      );
      if (row != null && row['state'] == 3) continue;
      if (row == null && _abandoned(box.objectId)) {
        _abandonedMsgs.add(c.msgId);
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
      final entries = [
        for (final e in index.directory.entries)
          if (!_known(e.objectId) && taken.add(hexOf(e.objectId))) e,
      ];
      if (entries.isEmpty) continue;
      placer.addContainer(c, index, entries, registered: row != null);
      n += entries.length;
    }
    return n;
  }
}
