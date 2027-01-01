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

import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../crypto/envelope.dart' show EnvelopeFormat;
import '../db/sql.dart';
import '../format/cbor.dart';
import '../format/part_header.dart' show ObjectType;
import '../sync/engine.dart';
import '../sync/object_io.dart' show openPartCaption;
import '../sync/ops.dart';
import 'mirror_dates.dart';
import 'mirror_map.dart';
import 'mirror_store.dart';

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
  });

  final int copied;
  final int filtered;
  final int upto;

  /// The mirror holds everything this device has applied.
  final bool caughtUp;
  final int removed;

  /// Copies the mirror could not remove (they stay; a warning).
  final int removeFailed;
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
      final late = _lateParts();
      for (var i = 0; i < late.length; i += StorageChannel.batch) {
        final ids = late.skip(i).take(StorageChannel.batch).toList();
        final page = (await source.getMessages(ids)).nonNulls.toList();
        if (page.isNotEmpty && !await block(page, late: true)) break run;
      }
      // SYNC-12.1-b: the state that says what was collected must not be
      // ahead of the copies.
      caughtUp = engine.appliedUpto == limitTo;
    }
    var removed = 0, failed = 0;
    if (caughtUp) (removed, failed) = await _removeCollected();
    return MirrorRun(
      copied: copied,
      filtered: filtered,
      upto: upto,
      caughtUp: caughtUp,
      removed: removed,
      removeFailed: failed,
    );
  }

  /// SYNC-12.1-g: bytes of files the mirror holds, as [_decide] goes on.
  var _bytes = 0;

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

  /// Something live took the place of `h`.
  static final _replaced =
      'EXISTS (SELECT 1 FROM mirror_moves m JOIN objects n ON n.object_id = '
      'm.new_id WHERE m.old_id = h.object_id AND n.state IN (0, 1) AND NOT '
      '${_dead('n')})';

  int _heldBytes() =>
      _sql.one(
            'SELECT coalesce(sum(size), 0) AS n FROM objects h WHERE '
            'type IN (1, 7) AND $_held AND NOT (${_dead('h')} AND $_replaced)',
            [mirrorId],
          )!['n']!
          as int;

  /// SYNC-12.1-g: [objectId] is in place of a copy the mirror holds or takes
  /// in this block ([decided]).
  bool _replaces(Uint8List objectId, Map<String, bool> decided) =>
      _sql
          .select('SELECT old_id FROM mirror_moves WHERE new_id = ?', [
            objectId,
          ])
          .any((r) => decided[hexOf(r['old_id']! as Uint8List)] ?? false) ||
      _sql.exists(
        'SELECT 1 FROM mirror_moves m JOIN objects h ON h.object_id = '
        'm.old_id WHERE m.new_id = ?2 AND $_held',
        [mirrorId, objectId],
      );

  /// SYNC-12.1-f: messages put off earlier that the index now names.
  List<int> _lateParts() => [
    for (final r in _sql.select(
      'SELECT e.orig_msg AS msg, e.part_index AS part, h.part_msg_ids AS ids '
      'FROM mirror_entries e JOIN objects h ON h.object_id = e.object_id '
      'WHERE e.mirror_id = ? AND e.kind = 3 AND h.state <> 3 '
      'AND (? OR NOT ${_dead('h')}) ORDER BY e.orig_msg',
      [mirrorId, filter.limit == null ? 1 : 0],
    ))
      if (_names(r['ids'], r['part']! as int, r['msg']! as int))
        r['msg']! as int,
  ];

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
      } else if (part != null && !_putOff(e, part, f)) {
        kinds.add(MirrorKind.part);
        final hex = part.$1;
        var keep = decided[hex] ?? _previousDecision(hex);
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
    final locs = toCopy.isEmpty ? <Object>[] : await store.copy(toCopy);
    final entries = <MirrorEntry>[];
    var j = 0;
    for (var i = 0; i < page.length; i++) {
      entries.add(
        MirrorEntry(
          origMsg: page[i].id,
          origDate: page[i].date,
          kind: kinds[i],
          loc: take[i] ? locs[j++] : null,
        ),
      );
    }
    // The object type of each copied part: the removal (12.1-b) must not
    // depend on channel tables that compaction empties.
    final types = [
      for (var i = 0; i < page.length; i++)
        parts[i] == null || !take[i]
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
            part == null ? null : hexDecode(part.$1),
            part?.$2,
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
  bool _putOff(ChannelEntry e, (String, int) part, MirrorFilter f) =>
      !_authenticPart(e, part) ||
      f.limit != null &&
          _previousDecision(part.$1) == null &&
          _sql.exists(
            'SELECT 1 FROM objects h WHERE object_id = ? AND ${_dead('h')}',
            [hexDecode(part.$1)],
          );

  /// SYNC-12.1-f / 12.3-a (review B4): a document is copied as a part only
  /// when it is one: its message is a part of that object by the index, or
  /// (object not in the index yet: an own upload going on, an orphan) its
  /// caption is authentic and names the same object and part.
  bool _authenticPart(ChannelEntry e, (String, int) part) {
    final o = _sql.one('SELECT part_msg_ids FROM objects WHERE object_id = ?', [
      hexDecode(part.$1),
    ]);
    if (o != null) return _names(o['part_msg_ids'], part.$2, e.id);
    final c = openPartCaption(
      crypto: engine.crypto,
      keys: engine.keys,
      entry: e,
      minKeyVersion: engine.minKeyVersionAt(e.id),
    )?.caption;
    return c != null && hexOf(c.objectId) == part.$1 && c.partIndex == part.$2;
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
    final o = _sql.one(
      'SELECT type, size, mime FROM objects WHERE object_id = ?',
      [objectId],
    );
    if (o == null || f.isAll) return (true, 0);
    final type = o['type'];
    if (type == 7) {
      // Incomplete: `photos` and `folders` cannot judge it yet; the limit
      // still holds.
      if (_complete(objectId, o['size']! as int)) {
        final files = [
          for (final r in _sql.select(
            'SELECT object_id, mime FROM objects WHERE container = ? AND '
            'state IN (0, 2)',
            [objectId],
          ))
            r,
        ];
        if (!files.any(
          (r) => _passes(r['object_id']! as Uint8List, r['mime'] as String?, f),
        )) {
          return (false, 0);
        }
      }
    } else if (type != 1) {
      return (true, 0);
    } else if (!_passes(objectId, o['mime'] as String?, f)) {
      return (false, 0);
    }
    final size = o['size']! as int;
    final limit = f.limit;
    if (limit != null &&
        _bytes + size > limit &&
        !_replaces(objectId, decided)) {
      return (false, 0);
    }
    return (true, size);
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

  /// SYNC-12.1-b: once caught up, the mirror removes copies of collected
  /// objects, of the journal before the history start and of snapshots
  /// older than the snapshot S of the last compaction. `keys.bin`, the
  /// notice and the map are never removed.
  Future<(int, int)> _removeCollected() async {
    final rows = <Map<String, Object?>>[
      ..._sql.select(
        'SELECT orig_msg, loc FROM mirror_entries e JOIN objects o ON '
        'o.object_id = e.object_id WHERE e.mirror_id = ? AND e.removed = 0 '
        'AND e.loc IS NOT NULL AND e.kind = 1 AND o.state = 3',
        [mirrorId],
      ),
    ];
    final start = _sql.meta('history_start_msg') as int?;
    if (start != null) {
      // Block references of records before the start protect nothing now.
      _sql.exec(
        'DELETE FROM mirror_blocks WHERE mirror_id = ? AND record_msg < ?',
        [mirrorId, start],
      );
      // As compaction (5.7): the journal before the history start; block
      // parts before it unless a record at or after it still uses them.
      rows.addAll(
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
      final s = _sql.local('compact_snapshot') as List?;
      if (s != null) {
        final first = _sql.one(
          'SELECT min(orig_msg) AS m FROM mirror_entries WHERE mirror_id = ? '
          'AND object_id = ?',
          [mirrorId, s[1]],
        )?['m'];
        if (first is int) {
          rows.addAll(
            _sql.select(
              'SELECT orig_msg, loc FROM mirror_entries WHERE mirror_id = ? '
              'AND removed = 0 AND loc IS NOT NULL AND obj_type = ? AND '
              'orig_msg < ? AND object_id != ?',
              [mirrorId, ObjectType.indexSnapshot.code, first, s[1]],
            ),
          );
        }
      }
    }
    if (rows.isEmpty) return (0, 0);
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
    return (done, failedLocs.length);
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
