/// The copier of the device that leads a mirror (INDEX_SYNC_SPEC.md 12.1,
/// 12.5): copies the channel strictly by ascending `msg_id` up to what
/// this device has applied, writes a map batch after every block, removes
/// copies only after it has copied the operations that allow it, and
/// reports progress with `mirror.seen`.
///
/// It never wakes the device: the host runs it in a maintenance window or
/// on a user action (INVARIANTS.md #32, #33).
library;

import 'dart:typed_data';

import '../backend/channel_errors.dart';
import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../crypto/envelope.dart' show EnvelopeFormat;
import '../crypto/object_cipher.dart'
    show MemoryPartSource, ObjectEncryptor, ObjectLayout, partHash;
import '../db/sql.dart';
import '../format/caption.dart' show Caption;
import '../format/cbor.dart';
import '../format/container.dart' show openContainer;
import '../format/part_header.dart' show ObjectType, partFileName;
import '../sync/engine.dart';
import '../sync/object_io.dart' show openPartCaption;
import '../sync/ops.dart';
import 'mirror_dates.dart';
import 'mirror_map.dart';
import 'mirror_store.dart';
import 'mirror_view.dart';

/// Kinds of mirror (`mirrors.kind`).
abstract final class MirrorKinds {
  static const disk = 0;
  static const account = 1;
}

/// `mirror.seen` is sent at most this often (INDEX_SYNC_SPEC.md 4.2).
const int mirrorSeenEvery = 24 * 3600;

/// The filter of a mirror (`mirrors.filter`, CBOR, SYNC-12.1-a): it acts on
/// parts of files (type 1) only.
/// The store holds a mirror of an older epoch (SYNC-12.6-f): it stays the
/// last backup of the move; a new epoch needs a new folder or channel.
final class MirrorOfOlderEpoch implements Exception {
  const MirrorOfOlderEpoch();
  @override
  String toString() => 'MirrorOfOlderEpoch';
}

final class MirrorFilter {
  const MirrorFilter({this.photosOnly = false, this.folders, this.limit});

  final bool photosOnly;

  /// Only files inside these folders (`node_id`s), when set.
  final List<Uint8List>? folders;

  /// Bytes of files to copy at most, when set.
  final int? limit;

  static const all = MirrorFilter();

  Uint8List encode() => cborEncode({
    if (photosOnly) 'photos': true,
    'folders': ?folders,
    'limit': ?limit,
  });

  static MirrorFilter decode(Uint8List? bytes) {
    if (bytes == null) return all;
    final v = cborDecode(bytes);
    if (v is! Map) return all;
    final f = v['folders'];
    final l = v['limit'];
    return MirrorFilter(
      photosOnly: v['photos'] == true,
      folders: f is List ? f.whereType<Uint8List>().toList() : null,
      limit: l is int && l >= 0 ? l : null,
    );
  }

  bool get isAll => !photosOnly && folders == null && limit == null;
}

/// Result of one run of the copier.
final class MirrorRun {
  const MirrorRun({
    required this.copied,
    required this.filtered,
    required this.upto,
    required this.caughtUp,
    required this.removed,
    required this.removeFailed,
    this.kept = 0,
  });

  final int copied;
  final int filtered;
  final int upto;

  /// The mirror holds everything this device has applied.
  final bool caughtUp;
  final int removed;

  /// Copies the mirror could not remove (they stay; a warning).
  final int removeFailed;

  /// Collected objects whose copies stay, because what took their place is
  /// not in the mirror (SYNC-12.1-g).
  final int kept;
}

final class MirrorCopier {
  MirrorCopier({
    required this.engine,
    required this.source,
    required this.store,
    required this.mirrorId,
  });

  final SyncEngine engine;

  /// The storage channel (through the host's scheduler).
  final StorageChannel source;
  final MirrorStore store;
  final Uint8List mirrorId;

  Sql get _sql => engine.sql;

  Object? _state(String key) => _sql.one(
    'SELECT value FROM mirror_state WHERE mirror_id = ? AND key = ?',
    [mirrorId, key],
  )?['value'];

  void _setState(String key, Object? value) => _sql.exec(
    'INSERT OR REPLACE INTO mirror_state(mirror_id, key, value) '
    'VALUES (?, ?, ?)',
    [mirrorId, key, value],
  );

  /// Last channel message the mirror holds (SYNC-12.1-b).
  int get upto => (_state('upto') as int?) ?? 0;

  MirrorFilter get filter => MirrorFilter.decode(
    _sql.one('SELECT filter FROM mirrors WHERE mirror_id = ?', [
          mirrorId,
        ])?['filter']
        as Uint8List?,
  );

  /// The `mirror.set` that enables this mirror (or changes it).
  static KnownOp setOp({
    required Uint8List mirrorId,
    required int kind,
    required bool enabled,
    MirrorFilter filter = MirrorFilter.all,
    Uint8List? target,
  }) => KnownOp('mirror.set', {
    'mirror_id': mirrorId,
    'kind': kind,
    'enabled': enabled,
    if (!filter.isAll) 'filter': filter.encode(),
    'target': ?target,
  });

  /// Copies blocks of up to [StorageChannel.batch] messages, at most
  /// [maxBlocks] of them, then removes what the copied operations allow.
  /// Throws [MirrorOfOlderEpoch] when a mirror is started in a store that
  /// holds a map of an older epoch (SYNC-12.6-f).
  Future<MirrorRun> run({int maxBlocks = 1 << 30}) async {
    if (upto == 0 && _state('batch') == null) await _checkStoreEpoch();
    final stamp = await store.stamp();
    if (stamp != 0 && stamp != _state('stamp')) await _readStore();
    var copied = 0, filtered = 0, blocks = 0;
    var caughtUp = false;
    Future<bool> block(List<ChannelEntry> page, {bool late = false}) async {
      if (blocks++ == maxBlocks) return false;
      final (c, f) = await _copyBlock(page, late: late);
      copied += c;
      filtered += f;
      return true;
    }

    run:
    while (!caughtUp) {
      final limitTo = engine.appliedUpto;
      await _readInside();
      _bytes = _heldBytes();
      while (true) {
        final page = [
          for (final e in await source.history(afterId: upto))
            if (e.id <= limitTo) e,
        ];
        if (page.isEmpty) break;
        if (!await block(page)) break run;
      }
      // SYNC-12.1-f: after the blocks, so that a block cut short before its
      // map batch is written again first.
      _again.clear();
      final late = _lateParts();
      for (var i = 0; i < late.length; i += StorageChannel.batch) {
        final ids = late.skip(i).take(StorageChannel.batch).toList();
        final page = (await source.getMessages(ids)).nonNulls.toList();
        if (page.isNotEmpty && !await block(page, late: true)) break run;
      }
      final snapshot = await _lateSnapshot();
      if (snapshot.isNotEmpty && !await block(snapshot, late: true)) break run;
      // SYNC-12.1-b: the state that says what was collected must not be
      // ahead of the copies.
      caughtUp = engine.appliedUpto == limitTo;
    }
    var removed = 0, failed = 0, kept = 0;
    if (caughtUp) {
      await _readInside();
      (removed, failed, kept) = await _removeCollected();
    }
    _setState('stamp', await store.stamp());
    return MirrorRun(
      copied: copied,
      filtered: filtered,
      upto: upto,
      caughtUp: caughtUp,
      removed: removed,
      removeFailed: failed,
      kept: kept,
    );
  }

  /// SYNC-12.1-i: the store holds something this database did not write, or
  /// not all it did: a run was cut off, the database is from a copy, another
  /// device led the mirror. What lies there goes into `mirror_entries`.
  Future<void> _readStore() async {
    final listed = await store.enumerate();
    _forgetChecked(listed);
    if (listed.every((c) => c.isDates)) return;
    var map = await readMirror(
      crypto: engine.crypto,
      keys: engine.keys,
      store: store,
      mirrorId: mirrorId,
    );
    final parts = map.parts;
    map = map.shorter ?? map;
    final named = <int, (Uint8List, int)>{};
    final first = <String, List<int>>{};
    for (final o in _sql.select(
      'SELECT object_id, part_msg_ids FROM objects',
    )) {
      final id = o['object_id']! as Uint8List;
      final ids = (cborDecode(o['part_msg_ids']! as Uint8List)! as List)
          .cast<int>();
      first[hexOf(id)] = ids;
      for (final (i, msg) in ids.indexed) {
        named[msg] = (id, i);
      }
    }
    void put(int msg, int date, MirrorKind kind, Object loc, MirrorCopy? copy) {
      final name = parsePartFileName(copy?.fileName);
      final part = name == null ? named[msg] : (hexDecode(name.$1), name.$2);
      _sql.exec(
        'INSERT INTO mirror_entries(mirror_id, orig_msg, orig_date, kind, '
        'loc, object_id, part_index, obj_type, removed) VALUES '
        '(?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT DO UPDATE SET '
        'orig_date = excluded.orig_date, kind = excluded.kind, '
        'loc = excluded.loc, object_id = excluded.object_id, '
        'part_index = excluded.part_index, obj_type = excluded.obj_type, '
        'removed = excluded.removed WHERE loc IS NULL AND '
        'excluded.orig_date <> 0',
        [
          mirrorId,
          msg,
          date,
          kind.code,
          cborEncode(loc),
          part?.$1,
          part?.$2,
          copy?.caption == null
              ? null
              : openPartCaption(
                  crypto: engine.crypto,
                  keys: engine.keys,
                  entry: ChannelEntry(
                    id: msg,
                    date: date,
                    fileName: copy!.fileName,
                    caption: copy.caption,
                  ),
                )?.caption.type.code,
          copy == null ? 1 : 0,
        ],
      );
    }

    engine.transaction(() {
      if (!map.emergency) {
        for (final e in map.entries) {
          put(e.id, e.date, e.kind, e.loc, e.copy);
        }
        final n = (_state('batch') as int?) ?? 0;
        if (map.batches > n) _setState('batch', map.batches);
      }
      // A copy the map does not list: date 0 says that it is known by its
      // name only, and its message is copied again.
      for (final c in parts.values) {
        final (hex, i) = parsePartFileName(c.fileName)!;
        final ids = first[hex];
        if (ids != null && i < ids.length) {
          put(ids[i], 0, MirrorKind.part, c.loc, c);
        }
      }
    });
  }

  /// SYNC-12.1-h: what was proven about copies that are not [listed] now, or
  /// lie under another name. A file on a disk may have been written over.
  void _forgetChecked(List<MirrorCopy> listed) {
    final names = {
      for (final c in listed)
        if (c.loc is int) c.loc: c.fileName,
    };
    for (final r in _sql.select(
      'SELECT c.orig_msg AS msg, c.loc AS loc, c.ok AS ok, e.object_id AS id, '
      'e.part_index AS part FROM mirror_checked c LEFT JOIN mirror_entries e '
      'ON e.mirror_id = c.mirror_id AND e.orig_msg = c.orig_msg WHERE '
      'c.mirror_id = ?',
      [mirrorId],
    )) {
      final loc = cborDecode(r['loc']! as Uint8List)!;
      final id = r['id'] as Uint8List?;
      if (loc is int &&
          (r['ok'] == 0 ||
              id != null &&
                  names[loc] == partFileName(id, r['part']! as int))) {
        continue;
      }
      _sql.exec(
        'DELETE FROM mirror_checked WHERE mirror_id = ? AND orig_msg = ?',
        [mirrorId, r['msg']],
      );
    }
  }

  /// SYNC-12.1-g: bytes of files the mirror holds, as [_decide] goes on.
  var _bytes = 0;

  /// Containers the limit left out that are judged again (SYNC-12.1-g).
  final _again = <String>{};

  /// Repacked containers whose directory could not be read now.
  final _unread = <String>{};

  /// Copies of `h` a mirror `?1` holds now.
  static const _held =
      'EXISTS (SELECT 1 FROM mirror_entries e WHERE e.mirror_id = ?1 AND '
      'e.object_id = h.object_id AND e.kind = 1 AND e.loc IS NOT NULL AND '
      'e.removed = 0)';

  /// No live file lies in `h` (SYNC-12.1-f). A container stays in `state` 0
  /// until the last of its files, moved or deleted, is collected.
  static String _dead(String h) =>
      '($h.type IN (1, 7) AND ($h.state IN (2, 3) OR $h.type = 7 AND NOT '
      'EXISTS (SELECT 1 FROM objects f WHERE f.container = $h.object_id AND '
      'f.state IN (0, 1))))';

  /// SYNC-12.1-h: the copy of message [orig] at [loc] is not the part it is
  /// named after. In a second account it is not downloaded again; a file on a
  /// disk may be read right the next time.
  void _wrongBytes(int orig, Object loc) {
    if (loc is int) _markRemoved(orig);
  }

  void _markRemoved(int orig) => _sql.exec(
    'UPDATE mirror_entries SET removed = 1 WHERE mirror_id = ? AND '
    'orig_msg = ?',
    [mirrorId, orig],
  );

  /// Reading the copy at [loc] failed with [e] because it is not there, and
  /// not because the store is out of reach.
  Future<bool> _gone(Object loc, Object e) async {
    if (loc is int) return e is ChannelNotFound;
    try {
      await store.length(loc);
      return false;
    } on Object {
      return _reachable();
    }
  }

  /// SYNC-12.1-g: the files of repacked containers the mirror holds, which
  /// the index no longer tells: read from the directories of the copies, each
  /// once. Only a container with the hash of the index is believed.
  Future<void> _readInside() async {
    _unread.clear();
    final read = <String>{};
    for (final h in _sql.select(
      'SELECT h.*, e.orig_msg AS orig, e.loc AS loc FROM objects h JOIN '
      'mirror_entries e ON e.mirror_id = ?1 AND e.object_id = h.object_id AND '
      'e.kind = 1 AND e.loc IS NOT NULL AND e.removed = 0 WHERE h.type = 7 '
      'AND h.repacked = 1 AND ${_dead('h')} AND NOT EXISTS (SELECT 1 FROM '
      'mirror_inside i WHERE i.unit = h.object_id) ORDER BY e.orig_msg',
      [mirrorId],
    )) {
      final id = h['object_id']! as Uint8List;
      if (read.contains(hexOf(id))) continue;
      final fk = engine.crypto.secureCopy(
        Uint8List.fromList(h['fk']! as Uint8List),
      );
      final hash =
          (cborDecode(h['part_hashes']! as Uint8List)! as List).single
              as Uint8List;
      final loc = cborDecode(h['loc']! as Uint8List)!;
      try {
        final bytes = await store.bytes(loc);
        if (!bytesEqual(partHash(engine.crypto, bytes), hash)) {
          _wrongBytes(h['orig']! as int, loc);
          if (loc is! int) _unread.add(hexOf(id));
          continue;
        }
        final box = await openContainer(
          engine.crypto,
          source: MemoryPartSource([bytes]),
          containerObjectId: id,
          containerFk: fk,
          containerSize: h['size']! as int,
          partHash: hash,
        );
        engine.transaction(() {
          for (final f in box.directory.entries) {
            _sql.exec('INSERT OR IGNORE INTO mirror_inside VALUES (?, ?)', [
              id,
              f.objectId,
            ]);
          }
        });
        read.add(hexOf(id));
        _unread.remove(hexOf(id));
      } on FloodWait {
        rethrow; // INVARIANTS.md #23
      } on AccountProblem {
        rethrow;
      } on Object catch (e) {
        if (await _gone(loc, e)) {
          _markRemoved(h['orig']! as int);
        } else {
          _unread.add(hexOf(id)); // the copy stays until it can be read
        }
      } finally {
        fk.dispose();
      }
    }
  }

  /// SYNC-12.1-g: the file `n` is the heir of `f`: `object.reencrypt` moved
  /// it. A deleted file keeps its versions.
  static const _heir =
      'n.type = 1 AND n.state <> 3 AND f.type = 1 AND n.object_id <> '
      'f.object_id AND NOT EXISTS (SELECT 1 FROM versions v WHERE '
      'v.object_id = f.object_id)';
  static const _noCid = '(n.cid IS NULL OR f.cid IS NULL)';

  /// The file [o] is alive or may come back (a late `node.untrash`): a file
  /// without references that has no versions was re-encrypted itself.
  static String _mayLive(String o) =>
      '$o.state <> 3 AND ($o.state <> 2 OR EXISTS (SELECT 1 FROM versions w '
      'WHERE w.object_id = $o.object_id))';

  /// For each file of the dead [unit] that is not gone: where it lies now.
  /// The key is its content: the `cid`, or the file itself without one.
  Map<String, Set<String>> _placesNow(Uint8List unit) {
    final out = <String, Set<String>>{};
    for (final r in _sql.select(
      'WITH f AS (SELECT * FROM objects WHERE object_id = ?1 OR container = '
      '?1 OR object_id IN (SELECT i.object_id FROM mirror_inside i WHERE '
      'i.unit = ?1)) '
      'SELECT coalesce(f.cid, f.object_id) AS f, coalesce(f.container, '
      'f.object_id) AS u FROM f WHERE f.type = 1 AND ${_mayLive('f')} UNION '
      'SELECT f.cid, coalesce(n.container, n.object_id) FROM f JOIN '
      'objects n ON n.cid = f.cid WHERE $_heir AND ${_mayLive('n')} UNION '
      'SELECT coalesce(f.cid, f.object_id), coalesce(n.container, '
      'n.object_id) FROM f JOIN objects n ON n.size = f.size WHERE $_noCid '
      'AND $_heir AND ${_mayLive('n')}',
      [unit],
    )) {
      (out[hexOf(r['f']! as Uint8List)] ??= {}).add(
        hexOf(r['u']! as Uint8List),
      );
    }
    final self = hexOf(unit);
    return out
      ..forEach((_, places) => places.remove(self))
      ..removeWhere((_, places) => places.isEmpty);
  }

  /// SYNC-12.1-g: of [places], what the mirror should hold and does not:
  /// (content, place). Any of them may be the one that replaced the file.
  /// A place in `state` 4 never comes: it is missing only while the content
  /// has no other place that is here, and then the old copy may be the last.
  Set<(String, String)> _missing(Map<String, Set<String>> places) => {
    for (final MapEntry(key: content, value: all) in places.entries)
      for (final p in all)
        if (_passesFilter(hexDecode(p), filter) &&
            !_whole(p) &&
            !_instead(p, content, all).any(_whole))
          (content, p),
  };

  /// The places of [all] that will do for [place]: none, unless it is in
  /// `state` 4. The size proves nothing here, only the same `cid`.
  Iterable<String> _instead(String place, String content, Set<String> all) =>
      _outside(place)
      ? all.where(
          (p) => _sql.exists(
            'SELECT 1 FROM objects WHERE ?1 IN (object_id, container) AND '
            'type = 1 AND state <> 3 AND cid = ?2',
            [hexDecode(p), hexDecode(content)],
          ),
        )
      : const [];

  /// The parts of [hex] are not in this channel (`state` 4).
  bool _outside(String hex) => _sql.exists(
    'SELECT 1 FROM objects WHERE object_id = ? AND state = 4',
    [hexDecode(hex)],
  );

  bool _isDead(String hex) => _sql.exists(
    'SELECT 1 FROM objects h WHERE h.object_id = ? AND ${_dead('h')}',
    [hexDecode(hex)],
  );

  /// Nothing proved that the copy of this message has other bytes.
  static const _notBad =
      'NOT EXISTS (SELECT 1 FROM mirror_checked c WHERE c.mirror_id = '
      'mirror_entries.mirror_id AND c.orig_msg = mirror_entries.orig_msg AND '
      'c.ok = 0)';

  /// The mirror holds every part of [hex], as the index names them. A copy
  /// known by its name only (date 0, [_readStore]) may hold anything.
  bool _whole(String hex) {
    final id = hexDecode(hex);
    final o = _sql.one('SELECT part_msg_ids FROM objects WHERE object_id = ?', [
      id,
    ]);
    if (o == null) return false;
    final ids = (cborDecode(o['part_msg_ids']! as Uint8List)! as List)
        .cast<int>();
    return ids.every(
      (msg) => _sql.exists(
        'SELECT 1 FROM mirror_entries WHERE mirror_id = ? AND orig_msg = ? '
        'AND object_id = ? AND kind = 1 AND loc IS NOT NULL AND removed = 0 '
        'AND orig_date <> 0 AND $_notBad',
        [mirrorId, msg, id],
      ),
    );
  }

  /// SYNC-12.1-g: what the mirror holds, without the dead copies whose files
  /// it holds in their new places.
  int _heldBytes() {
    if (filter.limit == null) return 0;
    var sum = 0;
    for (final h in _sql.select(
      'SELECT h.object_id, h.size, ${_dead('h')} AS dead FROM objects h '
      'WHERE h.type IN (1, 7) AND $_held',
      [mirrorId],
    )) {
      if (h['dead'] == 1) {
        final id = h['object_id']! as Uint8List;
        // Nobody can tell what replaced it: it must not keep that out.
        if (_unread.contains(hexOf(id))) continue;
        final places = _placesNow(id);
        if (places.isNotEmpty &&
            _missing(places).isEmpty &&
            places.values.every(
              (p) => p.any((u) => _whole(u) && !_isDead(u)),
            )) {
          continue;
        }
      }
      sum += h['size']! as int;
    }
    return sum;
  }

  /// SYNC-12.1-g: whether [unit] holds a file the mirror has ever held in
  /// another place, or takes there in this block ([decided]), and whether
  /// that copy is still there. Null: it does not.
  bool? _replaces(Uint8List unit, [Map<String, bool> decided = const {}]) {
    bool? out;
    for (final r in _sql.select(
      'WITH n AS (SELECT * FROM objects WHERE type = 1 AND state <> 3 AND '
      '(object_id = ?1 OR container = ?1)), f(id, unit) AS ('
      'SELECT object_id, ?1 FROM n UNION '
      'SELECT f.object_id, coalesce(f.container, f.object_id) FROM n JOIN '
      'objects f ON f.cid = n.cid WHERE $_heir UNION '
      'SELECT f.object_id, coalesce(f.container, f.object_id) FROM n JOIN '
      'objects f ON f.size = n.size WHERE $_noCid AND $_heir), '
      'u AS (SELECT unit FROM f UNION SELECT i.unit FROM f JOIN '
      'mirror_inside i ON i.object_id = f.id) '
      'SELECT u.unit, (SELECT min(e.removed) FROM mirror_entries e WHERE '
      'e.mirror_id = ?2 AND e.object_id = u.unit AND e.kind = 1 AND e.loc '
      'IS NOT NULL) AS removed FROM u WHERE u.unit <> ?1',
      [unit, mirrorId],
    )) {
      final now = decided[hexOf(r['unit']! as Uint8List)] ?? false;
      if (now || r['removed'] != null) {
        out = (out ?? false) || now || r['removed'] == 0;
      }
    }
    return out;
  }

  /// SYNC-12.1-f: messages put off earlier that an accepted record names, the
  /// containers the limit left out that now replace something, and the parts of
  /// live files whose copies are gone from the store ([_there]).
  List<int> _lateParts() => [
    for (final r in _sql.select(
      'SELECT e.orig_msg AS msg, e.part_index AS part, e.kind AS kind, '
      'h.object_id AS id, h.part_msg_ids AS ids '
      'FROM mirror_entries e JOIN objects h ON h.object_id = e.object_id '
      'WHERE e.mirror_id = ?1 AND e.loc IS NULL AND h.state <> 3 AND (e.kind '
      '= 3 OR e.kind = 1 AND ?2 = 0 AND h.type = 7) '
      'AND (?2 OR NOT ${_dead('h')}) UNION ALL '
      'SELECT e.orig_msg, e.part_index, 3, h.object_id, h.part_msg_ids '
      'FROM mirror_entries e JOIN objects h ON h.object_id = e.object_id '
      'WHERE e.mirror_id = ?1 AND e.kind = 1 AND e.removed = 1 AND '
      'h.type IN (1, 7) AND h.state <> 3 AND NOT ${_dead('h')} AND NOT '
      'EXISTS (SELECT 1 FROM mirror_checked c WHERE c.mirror_id = ?1 AND '
      'c.orig_msg = e.orig_msg AND c.ok = 0) UNION ALL '
      'SELECT e.orig_msg, NULL, 3, NULL, NULL FROM mirror_entries e WHERE '
      'e.mirror_id = ?1 AND e.kind = 3 AND e.loc IS NULL AND e.object_id IS '
      'NOT NULL AND e.orig_msg IN (SELECT part_msg FROM journal_blocks) '
      'ORDER BY 1',
      [mirrorId, filter.limit == null ? 1 : 0],
    ))
      if (r['id'] == null ||
          _names(r['ids'], r['part']! as int, r['msg']! as int) &&
              (r['kind'] == 3 || _judgedAgain(r['id']! as Uint8List)))
        r['msg']! as int,
  ];

  bool _judgedAgain(Uint8List box) =>
      _replaces(box) != null &&
      _passesFilter(box, filter) &&
      (_again.add(hexOf(box)) || true);

  /// The snapshot of the last accepted `history.compact`.
  Future<Uint8List?> _compactSnapshot() async {
    final at = _sql.meta('history_compact_msg');
    if (at is! int) return null;
    final s = _sql.local('compact_snapshot') as List?;
    if (s != null && s[0] == at) return s[1] as Uint8List;
    final text = (await source.getMessages([at])).single?.text;
    final ops = text == null ? null : engine.recordOf(text)?.ops;
    return ops
        ?.whereType<KnownOp>()
        .where((o) => o.type == 'history.compact')
        .lastOrNull
        ?.id('snapshot_object');
  }

  static const _partHeld =
      'EXISTS (SELECT 1 FROM mirror_entries h WHERE h.mirror_id = '
      'e.mirror_id AND h.object_id = e.object_id AND h.part_index = '
      'e.part_index AND h.kind = 1 AND h.loc IS NOT NULL AND h.removed = 0)';

  /// SYNC-12.1-f: the put-off parts of that snapshot, once their captions
  /// are sealed again.
  Future<List<ChannelEntry>> _lateSnapshot() async {
    final ids = [
      for (final r in _sql.select(
        'SELECT e.orig_msg AS m FROM mirror_entries e WHERE e.mirror_id = ? '
        'AND e.kind = 3 AND e.loc IS NULL AND e.object_id = ? AND NOT '
        '$_partHeld ORDER BY 1 LIMIT ${StorageChannel.batch}',
        [mirrorId, await _compactSnapshot()],
      ))
        r['m']! as int,
    ];
    if (ids.isEmpty) return const [];
    return [
      for (final e in await source.getMessages(ids))
        if (e != null && _authentic(e, parsePartFileName(e.fileName)!) != null)
          e,
    ];
  }

  static bool _names(Object? partMsgIds, int part, int msgId) {
    final ids = (cborDecode(partMsgIds! as Uint8List)! as List).cast<int>();
    return part < ids.length && ids[part] == msgId;
  }

  /// [late]: [page] are messages before [upto] that were put off.
  Future<(int, int)> _copyBlock(
    List<ChannelEntry> page, {
    required bool late,
  }) async {
    final f = filter;
    final kinds = <MirrorKind>[];
    _named.clear();
    final take = <bool>[];
    final parts = <(String, int)?>[];
    final decided = <String, bool>{};
    for (final e in page) {
      final text = e.text;
      final part = text == null ? parsePartFileName(e.fileName) : null;
      parts.add(part);
      if (text != null) {
        kinds.add(
          text.startsWith(EnvelopeFormat.journalPrefix)
              ? MirrorKind.journal
              : MirrorKind.service,
        );
        take.add(true);
      } else if (part != null && (late || !_putOff(e, part, f, decided))) {
        kinds.add(MirrorKind.part);
        final hex = part.$1;
        var keep =
            decided[hex] ??
            (_again.contains(hex) ? null : _previousDecision(hex));
        if (keep == null) {
          final (k, size) = _decide(hexDecode(hex), f, decided);
          keep = k;
          if (k) _bytes += size;
        }
        decided[hex] = keep;
        take.add(keep);
      } else if (part != null) {
        // SYNC-12.1-f: not copied now, so it can never replace a real copy
        // in the mirror; [_lateParts] takes it once the index names it.
        kinds.add(MirrorKind.service);
        take.add(false);
      } else {
        kinds.add(MirrorKind.service);
        // A Telegram service message (no text, no document): nothing to
        // copy; it stays in the map without a location.
        take.add(e.fileName != null);
      }
    }
    // SYNC-12.1-i: copies the store already has.
    final have = [
      for (var i = 0; i < page.length; i++)
        if (take[i])
          switch (_sql.one(
            'SELECT loc FROM mirror_entries WHERE mirror_id = ? AND orig_msg = '
            '? AND loc IS NOT NULL AND removed = 0 AND orig_date <> 0',
            [mirrorId, page[i].id],
          )) {
            final r? => cborDecode(r['loc']! as Uint8List),
            null => null,
          }
        else
          null,
    ];
    for (var i = 0; i < page.length; i++) {
      if (have[i] != null) take[i] = false;
    }
    final toCopy = [
      for (var i = 0; i < page.length; i++)
        if (take[i]) page[i],
    ];
    // SYNC-12.2-d: before the copies, so none is ever without its date.
    if (toCopy.isNotEmpty) {
      final dates = sealMirrorDates(
        crypto: engine.crypto,
        keys: engine.keys,
        mirrorId: mirrorId,
        epoch: engine.channelEpoch,
        rows: [
          for (var i = 0; i < page.length; i++)
            if (take[i])
              (
                id: page[i].id,
                date: page[i].date,
                kind: kinds[i],
                mark: mirrorMark(engine.crypto, page[i].text, page[i].fileName),
              ),
        ],
      );
      await store.putDates(mirrorDatesPath(engine.crypto, dates), dates);
    }
    final locs = toCopy.isEmpty
        ? <Object?>[]
        : await store.copy(toCopy, checked: _checked);
    final bad = <int>{};
    final entries = <MirrorEntry>[];
    var j = 0;
    for (var i = 0; i < page.length; i++) {
      final loc = take[i] ? locs[j++] : have[i];
      if (take[i] && loc == null) {
        // SYNC-12.1-h: never read again; no decision about the object.
        bad.add(i);
        kinds[i] = MirrorKind.service;
      }
      entries.add(
        MirrorEntry(
          origMsg: page[i].id,
          origDate: page[i].date,
          kind: kinds[i],
          loc: loc,
        ),
      );
    }
    // The object type of each copied part: the removal (12.1-b) must not
    // depend on channel tables that compaction empties.
    final types = [
      for (var i = 0; i < page.length; i++)
        parts[i] == null || entries[i].loc == null
            ? null
            : openPartCaption(
                crypto: engine.crypto,
                keys: engine.keys,
                entry: page[i],
              )?.caption.type.code,
    ];
    final n = (_state('batch') as int?) ?? 0;
    final files = await sealMapBatch(
      crypto: engine.crypto,
      keys: engine.keys,
      batch: MirrorMapBatch(
        mirrorId: mirrorId,
        n: n,
        epoch: engine.channelEpoch,
        entries: entries,
      ),
    );
    await store.putMap(files);
    engine.transaction(() {
      for (var i = 0; i < page.length; i++) {
        final e = entries[i];
        final part = parts[i];
        _sql.exec(
          'INSERT OR REPLACE INTO mirror_entries(mirror_id, orig_msg, '
          'orig_date, kind, loc, object_id, part_index, obj_type) VALUES '
          '(?, ?, ?, ?, ?, ?, ?, ?)',
          [
            mirrorId,
            e.origMsg,
            e.origDate,
            e.kind.code,
            e.loc == null ? null : cborEncode(e.loc),
            part == null || bad.contains(i) ? null : hexDecode(part.$1),
            bad.contains(i) ? null : part?.$2,
            types[i],
          ],
        );
      }
      // SYNC-7.4-b (review C4): the blocks each copied record refers to,
      // so the removal keeps those a record at or after the history start
      // still needs (journal_blocks lacks records before a loaded snapshot).
      for (final e in page) {
        final text = e.text;
        if (text == null || !text.startsWith(EnvelopeFormat.journalPrefix)) {
          continue;
        }
        final ref = engine.blockRefOf(text);
        if (ref == null) continue;
        for (final m in ref.partMsgIds) {
          _sql.exec(
            'INSERT OR IGNORE INTO mirror_blocks(mirror_id, record_msg, '
            'part_msg) VALUES (?, ?, ?)',
            [mirrorId, e.id, m],
          );
        }
      }
      // SYNC-12.1-b: the position moves only after the copies and their
      // map batch are stored.
      if (!late) _setState('upto', page.last.id);
      _setState('batch', n + 1);
    });
    return (toCopy.length, page.length - toCopy.length);
  }

  /// SYNC-12.1-f: [e], named like [part], is not copied now: not authentic
  /// so far, or of an object without live files that a mirror with a limit
  /// has not taken yet.
  bool _putOff(
    ChannelEntry e,
    (String, int) part,
    MirrorFilter f,
    Map<String, bool> decided,
  ) =>
      !_authenticPart(e, part, decided) ||
      f.limit != null && _previousDecision(part.$1) == null && _isDead(part.$1);

  /// SYNC-12.1-f / 12.3-a (review B4): a document is copied as a part only
  /// when it is one: its message is a part of that object by the index, or
  /// (object not in the index yet: an own upload going on, an orphan) its
  /// caption is authentic and names the same object and part, and no other
  /// copy of it was ever made: anyone can repeat a caption (SYNC-12.1-h).
  bool _authenticPart(
    ChannelEntry e,
    (String, int) part,
    Map<String, bool> decided,
  ) {
    final o = _sql.one('SELECT part_msg_ids FROM objects WHERE object_id = ?', [
      hexDecode(part.$1),
    ]);
    if (o != null) return _names(o['part_msg_ids'], part.$2, e.id);
    if (_sql.exists(
      'SELECT 1 FROM mirror_entries WHERE mirror_id = ? AND object_id = ? AND '
      'part_index = ? AND kind = 1 AND loc IS NOT NULL AND orig_msg <> ?',
      [mirrorId, hexDecode(part.$1), part.$2, e.id],
    )) {
      return false;
    }
    return _authentic(e, part) != null && _named.add('${part.$1}.${part.$2}');
  }

  /// Parts without an object in the index taken in this block.
  final _named = <String>{};

  /// SYNC-12.1-h: [bytes] of [e], which must have the hash of the part: by
  /// the index, or by the caption while the index does not know the object.
  Stream<List<int>> _checked(ChannelEntry e, Stream<List<int>> bytes) {
    final part = parsePartFileName(e.fileName);
    if (part == null) return bytes;
    final o = _sql.one('SELECT part_hashes FROM objects WHERE object_id = ?', [
      hexDecode(part.$1),
    ]);
    final hash = o != null
        ? (cborDecode(o['part_hashes']! as Uint8List)! as List)[part.$2]
              as Uint8List
        : openPartCaption(
            crypto: engine.crypto,
            keys: engine.keys,
            entry: e,
          )?.caption.partHash;
    return hash == null ? bytes : checkedPart(engine.crypto, bytes, hash);
  }

  /// The caption of [e] if it is authentic and names [part].
  Caption? _authentic(ChannelEntry e, (String, int) part) {
    final c = openPartCaption(
      crypto: engine.crypto,
      keys: engine.keys,
      entry: e,
      minKeyVersion: engine.minKeyVersionAt(e.id),
    )?.caption;
    return c != null && hexOf(c.objectId) == part.$1 && c.partIndex == part.$2
        ? c
        : null;
  }

  /// The earlier decision for an object whose first parts were in an
  /// earlier block: copied or left out.
  bool? _previousDecision(String hex) {
    final r = _sql.one(
      'SELECT loc FROM mirror_entries WHERE mirror_id = ? AND object_id = ? '
      'AND kind = 1 ORDER BY orig_msg LIMIT 1',
      [mirrorId, hexDecode(hex)],
    );
    return r == null ? null : r['loc'] != null;
  }

  /// SYNC-12.1-a: the filter acts on files only; an object the index does
  /// not know (an upload in progress, an orphan) is copied. SYNC-12.1-e: a
  /// container passes when one of its files in `state` 0 or 2 passes; the
  /// limit counts the size of the container; a container whose files are
  /// not all registered yet (SYNC-4.5-b, several records) passes `photos`
  /// and `folders`, not the limit. SYNC-12.1-g: what replaces a copy the
  /// mirror holds passes the limit.
  (bool, int) _decide(
    Uint8List objectId,
    MirrorFilter f,
    Map<String, bool> decided,
  ) {
    final o = _sql.one('SELECT type, size FROM objects WHERE object_id = ?', [
      objectId,
    ]);
    if (o == null || f.isAll) return (true, 0);
    if (o['type'] != 1 && o['type'] != 7) return (true, 0);
    if (!_passesFilter(objectId, f)) return (false, 0);
    final size = o['size']! as int;
    final limit = f.limit;
    if (limit == null) return (true, size);
    // What it replaces is counted until the replacement is here.
    final old = _replaces(objectId, decided);
    if (old != null) return (true, old ? 0 : size);
    return _bytes + size > limit ? (false, 0) : (true, size);
  }

  /// File or container [id] passes `photos` and `folders`. A container not
  /// registered as a whole cannot be judged yet, and passes.
  bool _passesFilter(Uint8List id, MirrorFilter f) {
    final o = _sql.one(
      'SELECT type, size, mime FROM objects WHERE object_id = ?',
      [id],
    )!;
    if (o['type'] == 1) return _passes(id, o['mime'] as String?, f);
    return !_complete(id, o['size']! as int) ||
        _sql
            .select(
              'SELECT object_id, mime FROM objects WHERE container = ? AND '
              'state IN (0, 2)',
              [id],
            )
            .any(
              (r) => _passes(
                r['object_id']! as Uint8List,
                r['mime'] as String?,
                f,
              ),
            );
  }

  /// SYNC-12.1-e: every file of container [objectId] is in the index: the
  /// ranges of its files (any `state`) follow one another without gaps and
  /// the last ends at the container [size] (CRYPTO-5.7-c).
  bool _complete(Uint8List objectId, int size) {
    int? end;
    for (final r in _sql.select(
      'SELECT container_off AS off, container_len AS len FROM objects '
      'WHERE container = ? ORDER BY container_off',
      [objectId],
    )) {
      final off = r['off']! as int;
      if (end != null && off != end) return false;
      end = off + (r['len']! as int);
    }
    return end == size;
  }

  /// A file passes the `photos` and `folders` parts of the filter.
  bool _passes(Uint8List objectId, String? mime, MirrorFilter f) {
    if (f.photosOnly) {
      final m = mime ?? '';
      final media = _sql.exists('SELECT 1 FROM media WHERE object_id = ?', [
        objectId,
      ]);
      if (!media && !m.startsWith('image/') && !m.startsWith('video/')) {
        return false;
      }
    }
    final folders = f.folders;
    return folders == null || _inFolders(objectId, folders);
  }

  bool _inFolders(Uint8List objectId, List<Uint8List> folders) {
    final wanted = {for (final f in folders) hexOf(f)};
    final nodes = [
      for (final r in _sql.select(
        'SELECT node_id FROM nodes WHERE object_id = ? AND purged = 0 UNION '
        'SELECT v.node_id FROM versions v JOIN nodes n ON n.node_id = '
        'v.node_id WHERE v.object_id = ? AND n.purged = 0',
        [objectId, objectId],
      ))
        r['node_id']! as Uint8List,
    ];
    for (final start in nodes) {
      Uint8List? id = start;
      for (var depth = 0; id != null && depth < 10000; depth++) {
        if (wanted.contains(hexOf(id))) return true;
        id =
            _sql.one('SELECT parent_id FROM nodes WHERE node_id = ?', [
                  id,
                ])?['parent_id']
                as Uint8List?;
      }
    }
    return false;
  }

  /// SYNC-12.6-f: a mirror of an older epoch is never written again (its
  /// file names would be reused and its copies removed): the first map
  /// batch that opens tells the epoch of the store.
  Future<void> _checkStoreEpoch() async {
    final byObject =
        <String, List<(String, String, Future<Uint8List> Function())>>{};
    for (final p in await store.mapParts()) {
      final name = parsePartFileName(p.$1);
      if (name == null) continue;
      byObject.putIfAbsent(name.$1, () => []).add(p);
    }
    for (final parts in byObject.values) {
      final b = await openMapObject(
        crypto: engine.crypto,
        keys: engine.keys,
        parts: parts,
      );
      if (b == null) continue;
      if (b.epoch < engine.channelEpoch) throw const MirrorOfOlderEpoch();
      return;
    }
  }

  /// SYNC-12.1-g: of the collected [units], oldest first, those whose copies
  /// stay. Reading the new copies back may take hours, so after it everything
  /// is looked at once more (INVARIANTS.md #17).
  Future<Set<String>> _kept(Iterable<String> units) async {
    while (true) {
      _read = false;
      final kept = await _keptNow(units);
      if (!_read) return kept;
    }
  }

  /// Something was read back from the mirror and compared.
  var _read = false;

  /// A unit stays while a place where a file of it may live now is not in the
  /// mirror. One whole copy of a content is enough to wait for a place, or
  /// each key change would leave one more.
  Future<Set<String>> _keptNow(Iterable<String> units) async {
    final kept = <String>{};
    final waits = <(String, String), List<String>>{};
    final seen = <String, bool>{};
    Future<bool> there(String hex, {bool old = false}) async =>
        seen[hex] ??= await _there(hex, old: old);
    // An older copy may turn out to be the last one: its bytes must be right.
    Future<bool> waited(Set<(String, String)> missing) async {
      for (final m in missing) {
        var found = false;
        for (final old in waits[m] ?? const <String>[]) {
          if (found = await there(old, old: true)) break;
        }
        if (!found) return false;
      }
      return true;
    }

    for (final unit in units) {
      if (_unread.contains(unit)) {
        kept.add(unit);
        continue;
      }
      final places = _placesNow(hexDecode(unit));
      final missing = _missing(places);
      if (await waited(missing)) {
        // The last look before the copy goes (INVARIANTS.md #17).
        for (final MapEntry(key: content, value: all) in places.entries) {
          for (final p in all) {
            if (!_passesFilter(hexDecode(p), filter)) continue;
            var found = await there(p);
            for (final other in _instead(p, content, all)) {
              if (found) break;
              found = await there(other); // the filter may not let it in
            }
            if (!found) missing.add((content, p));
          }
        }
        if (await waited(missing)) continue;
      }
      kept.add(unit);
      for (final m in missing) {
        (waits[m] ??= []).add(unit);
        // Left out before it replaced anything: the next run judges it again.
        _sql.exec(
          'UPDATE mirror_entries SET kind = 3 WHERE mirror_id = ? AND '
          'object_id = ? AND kind = 1 AND loc IS NULL',
          [mirrorId, hexDecode(m.$2)],
        );
      }
    }
    return kept;
  }

  /// SYNC-12.1-g: [hex] is [_whole], its copies still lie in the store, and
  /// their bytes are right. In a second account the server copied them, so
  /// each is read back, once (SYNC-12.1-h); on a disk they were compared when
  /// written, and only the [old] copy that lets another one go is read.
  /// A copy that is gone is marked as removed, and [_lateParts] makes it again.
  Future<bool> _there(String hex, {required bool old}) async {
    if (!_whole(hex)) return false;
    final id = hexDecode(hex);
    final o = _sql.one('SELECT * FROM objects WHERE object_id = ?', [id])!;
    final ids = (cborDecode(o['part_msg_ids']! as Uint8List)! as List)
        .cast<int>();
    final hashes = (cborDecode(o['part_hashes']! as Uint8List)! as List)
        .cast<Uint8List>();
    final layout = ObjectLayout(
      ObjectEncryptor.totalLengthFor(
        o['size']! as int,
        padded: o['type'] == 7 || o['padded'] == 1,
      ),
    );
    var all = true;
    for (final (i, msg) in ids.indexed) {
      final bytes =
          _sql.one(
                'SELECT loc FROM mirror_entries WHERE mirror_id = ? AND '
                'orig_msg = ?',
                [mirrorId, msg],
              )!['loc']!
              as Uint8List;
      final loc = cborDecode(bytes)!;
      try {
        final length = await store.length(loc);
        // The size in the index is only a hint, the hash decides.
        final sized =
            loc is int ||
            i < layout.partCount && length == layout.partLength(i);
        final proven = _sql.exists(
          'SELECT 1 FROM mirror_checked WHERE mirror_id = ? AND orig_msg = ? '
          'AND loc = ? AND ok = 1',
          [mirrorId, msg, bytes],
        );
        if (sized && (proven || loc is! int && !old)) continue;
        final ok = await partHasHash(
          engine.crypto,
          store.stream(loc),
          hashes[i],
        );
        _read = _read || !proven;
        if (ok || loc is int || old) {
          _sql.exec(
            'INSERT OR REPLACE INTO mirror_checked(mirror_id, orig_msg, loc, '
            'ok) VALUES (?, ?, ?, ?)',
            [mirrorId, msg, bytes, ok ? 1 : 0],
          );
        }
        if (ok) continue;
        all = false;
        // [_dropFalse] has the rest. The [old] file on a disk just stays.
        if (loc is int || old) continue;
      } on FloodWait {
        rethrow; // INVARIANTS.md #23; what was proven is kept
      } on AccountProblem {
        rethrow;
      } on Object catch (e) {
        all = false;
        // Only a copy that is gone is made again, not one out of reach now.
        if (loc is int ? e is! ChannelNotFound : !await _reachable()) continue;
      }
      all = false;
      _markRemoved(msg);
    }
    return all;
  }

  /// SYNC-12.1-h: copies in a second account with proven wrong bytes go, or a
  /// restore would give them for the files. One that could not be deleted is
  /// tried again in the next run.
  Future<void> _dropFalse() async {
    final wrong = {
      for (final r in _sql.select(
        'SELECT orig_msg, loc FROM mirror_entries WHERE mirror_id = ? AND loc '
        'IS NOT NULL AND removed = 0 AND NOT $_notBad',
        [mirrorId],
      ))
        if (cborDecode(r['loc']! as Uint8List) case final int loc)
          loc: r['orig_msg']! as int,
    };
    if (wrong.isEmpty) return;
    final failed = await store.remove(wrong.keys.toList());
    wrong.forEach((loc, msg) {
      if (!failed.contains(loc)) _markRemoved(msg);
    });
  }

  Future<bool> _reachable() async {
    try {
      return await store.stamp() != 0;
    } on Object {
      return false;
    }
  }

  /// The mirror holds every part of the snapshot [s], each with the hash of
  /// its caption (SYNC-12.1-h): in a second account the server copied it, and
  /// anyone can repeat a caption. The caption in the mirror must open too: a
  /// restore has the key of [s] from there only, and refuses one wrapped
  /// under a key older than the state at [start] (SYNC-6.4-a). Reads [s] back,
  /// so it is asked only before something is removed.
  Future<bool> _holdsSnapshot(Uint8List s, int start) async {
    final copies = <(int, Object, Caption)>[];
    for (final r in _sql.select(
      'SELECT orig_msg, part_index, loc FROM mirror_entries WHERE mirror_id = '
      '? AND object_id = ? AND kind = 1 AND loc IS NOT NULL AND removed = 0 '
      'ORDER BY orig_msg',
      [mirrorId, s],
    )) {
      final msg = r['orig_msg']! as int;
      final e = (await source.getMessages([msg])).single;
      final c = e == null
          ? null
          : _authentic(e, (hexOf(s), r['part_index']! as int));
      if (c != null) {
        copies.add((msg, cborDecode(r['loc']! as Uint8List)!, c));
      }
    }
    if (copies.isEmpty) return false;
    bool all(Set<int> parts) => parts.length == copies.first.$3.partCount;
    if (!all({for (final (_, _, c) in copies) c.partIndex})) return false;
    final good = <int>{};
    for (final (msg, loc, c) in copies) {
      if (good.contains(c.partIndex)) continue;
      try {
        final own = _authentic(
          ChannelEntry(
            id: msg,
            date: 0,
            fileName: partFileName(s, c.partIndex),
            caption: await store.caption(loc),
          ),
          (hexOf(s), c.partIndex),
        );
        if (own == null ||
            !bytesEqual(own.partHash, c.partHash) ||
            ByteReader(own.fkWrapped!).u32() <
                engine.minKeyVersionAt(start + 1)) {
          continue;
        }
        if (await partHasHash(engine.crypto, store.stream(loc), c.partHash)) {
          good.add(c.partIndex);
        } else {
          _wrongBytes(msg, loc);
        }
      } on FloodWait {
        rethrow; // INVARIANTS.md #23
      } on AccountProblem {
        rethrow;
      } on Object {
        return false; // the journal stays until it can be read
      }
    }
    return all(good);
  }

  /// SYNC-12.1-b: once caught up, the mirror removes copies of collected
  /// objects, of the journal before the history start and of snapshots
  /// older than the snapshot S of the last compaction. `keys.bin`, the
  /// notice and the map are never removed.
  Future<(int, int, int)> _removeCollected() async {
    final rows = <Map<String, Object?>>[
      ..._sql.select(
        'SELECT orig_msg, loc, o.object_id AS id FROM mirror_entries e JOIN '
        'objects o ON o.object_id = e.object_id WHERE e.mirror_id = ? AND '
        'e.removed = 0 AND e.loc IS NOT NULL AND e.kind = 1 AND o.state = 3 '
        'ORDER BY orig_msg',
        [mirrorId],
      ),
    ];
    String unit(Map<String, Object?> r) => hexOf(r['id']! as Uint8List);
    final kept = await _kept({for (final r in rows) unit(r)});
    rows.removeWhere((r) => kept.contains(unit(r)));
    await _dropFalse();
    // One whose last copy was just found gone or false is not there to keep.
    kept.removeWhere(
      (u) => !_sql.exists(
        'SELECT 1 FROM mirror_entries WHERE mirror_id = ? AND object_id = ? '
        'AND kind = 1 AND loc IS NOT NULL AND removed = 0',
        [mirrorId, hexDecode(u)],
      ),
    );
    final start = _sql.meta('history_start_msg') as int?;
    final s = start == null ? null : await _compactSnapshot();
    if (start != null && s != null) {
      final old = <Map<String, Object?>>[];
      // As compaction (5.7): the journal before the history start; block
      // parts before it unless a record at or after it still uses them.
      old.addAll(
        _sql.select(
          'SELECT orig_msg, loc FROM mirror_entries WHERE mirror_id = ? AND '
          'removed = 0 AND loc IS NOT NULL AND orig_msg < ? AND (kind = 2 '
          'OR (obj_type = ? AND orig_msg NOT IN (SELECT part_msg FROM '
          'journal_blocks WHERE record_msg >= ?) AND orig_msg NOT IN (SELECT '
          'part_msg FROM mirror_blocks WHERE mirror_id = ? AND record_msg >= '
          '?)))',
          [
            mirrorId,
            start,
            ObjectType.journalBlock.code,
            start,
            mirrorId,
            start,
          ],
        ),
      );
      // Snapshots older than S of the last compaction, found by the type
      // kept in the map table (channel_snapshots is emptied by finish).
      old.addAll(
        _sql.select(
          'SELECT orig_msg, loc FROM mirror_entries WHERE mirror_id = ?1 '
          'AND removed = 0 AND loc IS NOT NULL AND obj_type = ?2 AND '
          'object_id <> ?3 AND orig_msg < (SELECT min(orig_msg) FROM '
          'mirror_entries WHERE mirror_id = ?1 AND object_id = ?3 AND kind = '
          '1 AND loc IS NOT NULL)',
          [mirrorId, ObjectType.indexSnapshot.code, s],
        ),
      );
      if (old.isNotEmpty && await _holdsSnapshot(s, start)) {
        rows.addAll(old);
        // Block references of records before the start protect nothing now.
        _sql.exec(
          'DELETE FROM mirror_blocks WHERE mirror_id = ? AND record_msg < ?',
          [mirrorId, start],
        );
      }
    }
    if (rows.isEmpty) return (0, 0, kept.length);
    final byMsg = {for (final r in rows) r['orig_msg']! as int: r['loc']!};
    final ids = byMsg.keys.toList()..sort();
    final locs = [for (final id in ids) cborDecode(byMsg[id]! as Uint8List)!];
    final failedLocs = await store.remove(locs);
    final failed = {for (final l in failedLocs) cborEncode(l).join(',')};
    var done = 0;
    engine.transaction(() {
      for (var i = 0; i < ids.length; i++) {
        if (failed.contains(cborEncode(locs[i]).join(','))) continue;
        done++;
        final id = ids[i];
        _sql.exec(
          'UPDATE mirror_entries SET removed = 1 WHERE mirror_id = ? AND '
          'orig_msg = ?',
          [mirrorId, id],
        );
      }
    });
    return (done, failedLocs.length, kept.length);
  }

  /// `mirror.seen` when the mirror moved past what the others know, at
  /// most once a day ([force]: the user asked, or a rotation waits).
  KnownOp? seenOp({required int nowSeconds, bool force = false}) {
    final known =
        _sql.one('SELECT seen_upto_msg FROM mirrors WHERE mirror_id = ?', [
              mirrorId,
            ])?['seen_upto_msg']
            as int?;
    final u = upto;
    if (u == 0 || (known != null && known >= u)) return null;
    final last = (_state('seen_sent_at') as int?) ?? 0;
    if (!force && last != 0 && nowSeconds - last < mirrorSeenEvery) {
      return null;
    }
    _setState('seen_sent_at', nowSeconds);
    return KnownOp('mirror.seen', {'mirror_id': mirrorId, 'upto_msg': u});
  }
}
