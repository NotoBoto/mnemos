/// Repacking of small-file containers (INDEX_SYNC_SPEC.md 7.3,
/// `SYNC-7.3-d` … `SYNC-7.3-g`): a container whose collected files take
/// too much of it is copied without them into a new container, the new one
/// is read back from the server, and one record moves the files over.
///
/// Heavy maintenance: the caller runs it only in the maintenance window
/// (INVARIANTS.md rule 33) or before «Сжать историю» (`SYNC-7.4-d`).
library;

import 'dart:convert';
import 'dart:typed_data';

import '../backend/channel_errors.dart';
import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../crypto/dedup.dart';
import '../crypto/errors.dart';
import '../crypto/object_cipher.dart';
import '../diag/diag_log.dart';
import '../format/cbor.dart';
import '../format/container.dart';
import '../format/part_header.dart';
import '../testing/crash_point.dart';
import 'engine.dart';
import 'maintenance.dart';
import 'object_io.dart';
import 'ops.dart';
import 'packs.dart';
import 'recovery.dart' show containerSource;
import 'reencrypt.dart' show objectPath;

/// SYNC-7.3-d: a container is repacked when its collected files
/// (`state = 3`) take at least 1/[repackDeadDivisor] of its plaintext.
const int repackDeadDivisor = 4;

/// SYNC-7.3-g: attempts to repack one container in one maintenance window.
const int maxRepackAttempts = 3;

/// SYNC-7.3-f: a device that did not create the container repacks it only
/// when the owner was last seen longer ago than this.
const int repackOwnerAbsentSeconds = 7 * 24 * 3600;

/// CRYPTO-4.5-g «Между запусками»: after this many failed tries in a row a
/// container is rotated at most once per [rotationRetrySeconds].
const int maxRotationFailures = 3;
const int rotationRetrySeconds = 7 * 24 * 3600;

/// Why a container is not repacked although it is a candidate: the index
/// and the directory of the container contradict each other (SYNC-7.3-d,
/// «Записи оглавления и индекс», «Поля оглавления»). Only the code goes to
/// the diagnostic log: no names, paths or ids (INVARIANTS.md rule 25).
enum RepackRefusal {
  /// A row with `container = K` but another offset or length.
  offLen,

  /// A live row with `container = K` that the directory does not list.
  unlisted,

  /// A row with `container = K` in a state other than 0, 2 or 3.
  state,

  /// `s`, `mi` or `c` of the directory differ from the index.
  fields,

  /// A row for an object of the directory that is not in a container.
  notInContainer,

  /// The nested object of an entry that stays is not one part of type 1
  /// with the `object_id` of the entry (CRYPTO-5.7-d; item 6).
  shape,
}

/// What one call of [ContainerRepacker.repack] did.
enum RepackResult {
  /// `object.add` + `container.repack` are queued as one record.
  queued,

  /// Nothing was sent: not a candidate any more, out of attempts, already
  /// in flight, or a container this code must not repack.
  skipped,

  /// An attempt was spent: the old container did not download or open, the
  /// channel did not tell whether another container is there, or the new one did not come back from the server as uploaded
  /// (SYNC-7.3-e). Nothing is queued; the new container is deleted.
  failed,
}

/// Why an old container is not collected or not rotated (SYNC-7.2-e).
enum HoldReason {
  /// It has the last copy of a file (SYNC-10-e, «Последняя копия»).
  lastCopy,

  /// An entry of its directory has no row in the index yet.
  noRow,

  /// Its directory could not be read.
  unread,
}

final class ContainerRepacker {
  ContainerRepacker({
    required this.engine,
    required this.channel,
    required this.nowMs,
    this.log,
    this.readToEnd = _always,
  });

  static bool _always() => true;

  /// Whether the last read of the channel applied everything up to its
  /// last message (SYNC-7.3-d, «Свой новый контейнер без записи»). While
  /// it did not (an unavailable journal block, SYNC-4.4-b; a rebuild; a
  /// password wanted), an own record may lie past the stop: nothing is
  /// given up and nothing is repacked. The host tells; tests of the
  /// repacker alone read the channel themselves.

  final SyncEngine engine;
  final StorageChannel channel;
  final int Function() nowMs;
  final bool Function() readToEnd;

  /// Diagnostic log for [RepackRefusal]s; null in tests that do not look.
  final DiagLog? log;

  RepackResult _refuse(RepackRefusal why) {
    log?.warning('repack.refused', {'reason': why});
    return RepackResult.skipped;
  }

  /// New containers being built by this process: [settle] leaves them
  /// alone (a crashed run leaves none here, its job is abandoned).
  static final Set<String> _inFlight = {};

  final Map<String, int> _attempts = {};

  /// A new maintenance window begins: attempts count from zero
  /// (SYNC-7.3-g).
  void beginWindow() {
    _attempts.clear();
    _gone.clear();
  }

  /// Containers whose message was not in the channel in this window: not
  /// candidates until the next one asks again (SYNC-7.3-d).
  final Set<String> _gone = {};

  /// SYNC-7.3-d, SYNC-10-a: asks the channel for the message of container
  /// [box] (a row of `objects`). Only an empty answer means that it is gone:
  /// null, a local mark and one diagnostic line per window. A found message
  /// clears the mark. Every exception, [ChannelNotFound] too (the chat may
  /// be what was not found), means not known.
  Future<ChannelEntry?> _message(Map<String, Object?> box) async {
    final id = box['object_id']! as Uint8List;
    final msg =
        (cborDecode(box['part_msg_ids']! as Uint8List)! as List).single as int;
    final e = (await channel.getMessages([msg])).first;
    if (e != null) {
      engine.sql.exec('DELETE FROM integrity_marks WHERE object_id = ?', [id]);
      return e;
    }
    engine.sql.exec(
      'INSERT INTO integrity_marks(object_id, missing_parts, noticed_at) '
      'VALUES (?, ?, ?) ON CONFLICT(object_id) DO UPDATE SET '
      'missing_parts = excluded.missing_parts',
      [id, box['part_msg_ids'], nowMs() ~/ 1000],
    );
    if (_gone.add(hexOf(id))) log?.warning('repack.missing');
    return null;
  }

  // ====================================================== rotation tries

  static const _triesKey = 'container_rotation_tries';

  /// The failed returns of last copies (SYNC-10-e), apart: a copy that never
  /// opens must not hold the healthy files of its container.
  static const _returnTriesKey = 'container_return_tries';

  /// CRYPTO-4.5-g «Между запусками»: what earlier runs learned about a
  /// container (`c`): `wait` — an entry of its directory that had no row in
  /// the index, or `n` failed tries in a row, the last one at `at` (seconds).
  List<Map<String, Object?>> _tries(String key) => [
    for (final t in (engine.sql.local(key) as List?) ?? const [])
      (t! as Map).cast<String, Object?>(),
  ];

  Map<String, Object?>? _try(Uint8List id, String key) {
    for (final t in _tries(key)) {
      if (bytesEqual(t['c']! as Uint8List, id)) return t;
    }
    return null;
  }

  /// Replaces what is known about [id] (null: nothing); collected
  /// containers are forgotten once this device has nothing to delete.
  void _saveTry(Uint8List id, String key, Map<String, Object?>? t) {
    final deleted = {
      for (final c in engine.deletedContainers().values) hexOf(c),
    };
    final left = [
      for (final o in _tries(key))
        if (!bytesEqual(o['c']! as Uint8List, id) &&
            (deleted.contains(hexOf(o['c']! as Uint8List)) ||
                engine.sql.exists(
                  'SELECT 1 FROM objects WHERE object_id = ? AND '
                  'state IN (0, 2)',
                  [o['c']],
                )))
          o,
      if (t != null) {'c': id, ...t},
    ];
    engine.sql.setLocal(key, left.isEmpty ? null : left);
  }

  /// Whether downloading container [id] now would be for nothing.
  bool _notNow(Uint8List id, String key) {
    final t = _try(id, key);
    if (t == null) return false;
    final wait = t['wait'];
    if (wait != null) {
      return !engine.sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [
        wait,
      ]);
    }
    final since = nowMs() ~/ 1000 - (t['at']! as int);
    return (t['n']! as int) >= maxRotationFailures &&
        since >= 0 &&
        since < rotationRetrySeconds;
  }

  // ================================================================ jobs

  static const _jobsKey = 'container_repack_jobs';

  List<Map<String, Object?>> _jobs() => [
    for (final j in (engine.sql.local(_jobsKey) as List?) ?? const [])
      (j! as Map).cast<String, Object?>(),
  ];

  void _saveJobs(List<Map<String, Object?>> jobs) =>
      engine.sql.setLocal(_jobsKey, jobs.isEmpty ? null : jobs);

  void _dropJob(Uint8List newId) => _saveJobs([
    for (final j in _jobs())
      if (!bytesEqual(j['new']! as Uint8List, newId)) j,
  ]);

  /// Repacks of this device that are neither applied nor given up.
  bool get hasJobs => _jobs().isNotEmpty;

  bool _inUse(Uint8List newId) =>
      engine.sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [newId]) ||
      engine.sql.exists('SELECT 1 FROM pending_groups WHERE container = ?', [
        newId,
      ]) ||
      engine.pendingOps().any(
        (o) => o.type == 'object.add' && bytesEqual(o.id('object_id'), newId),
      );

  /// Whether the row of [newId] in the index is the registration job [j]
  /// asked for: made by this device, of the message it sent and read back,
  /// with the `part_hash` it uploaded.
  bool _ownRegistration(Uint8List newId, Map<String, Object?> j) {
    final r = engine.sql.one(
      'SELECT created_by, part_msg_ids, part_hashes FROM objects '
      'WHERE object_id = ?',
      [newId],
    );
    final hash = j['hash'];
    final msg = j['msg'];
    if (r == null || hash is! Uint8List || msg is! int) return false;
    final msgs = cborDecode(r['part_msg_ids']! as Uint8List)! as List;
    final hashes = cborDecode(r['part_hashes']! as Uint8List)! as List;
    return bytesEqual(r['created_by']! as Uint8List, engine.deviceId) &&
        msgs.length == 1 &&
        msgs.single == msg &&
        hashes.length == 1 &&
        bytesEqual(hashes.single! as Uint8List, hash);
  }

  /// Finishes what earlier repacks left. A new container that is applied:
  /// the check of SYNC-7.3-e is recorded for its files (SYNC-7.3-c); its
  /// operation may have been empty (the old container is then a candidate
  /// again). One that is neither registered nor queued (killed before the
  /// record was queued, or the record was dropped past the registration
  /// limit): its document is deleted, never an orphan.
  void settle() {
    for (final j in _jobs()) {
      final newId = j['new']! as Uint8List;
      if (_inFlight.contains(hexOf(newId))) continue;
      if (engine.sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [
        newId,
      ])) {
        // Files that opened and matched their cid (SYNC-7.3-c); a carried
        // file (item 5) that was registered in the new container later is
        // not among them.
        // A row of the new container is not yet «my record was applied»:
        // a device with the keys could have registered the document first,
        // its own way. The check of SYNC-7.3-e counts only for the
        // registration this device made — its message, its bytes, and each
        // file at the offset of the directory that was read back.
        final ids = (j['ok'] as List?) ?? const [];
        final offs = (j['ok_off'] as List?) ?? const [];
        final ok = <String, int>{
          if (_ownRegistration(newId, j) && ids.length == offs.length)
            for (var i = 0; i < ids.length; i++)
              hexOf(ids[i]! as Uint8List): offs[i]! as int,
        };
        engine.transaction(() {
          for (final r in engine.sql.select(
            'SELECT object_id, container_off FROM objects '
            'WHERE container = ? AND state = 0',
            [newId],
          )) {
            final id = r['object_id']! as Uint8List;
            final off = ok[hexOf(id)];
            if (off == null || off != r['container_off']) continue;
            engine.sql.exec(
              'INSERT OR REPLACE INTO verified_objects'
              '(object_id, at_msg, cid_ok, container) VALUES (?, ?, 1, ?)',
              [id, engine.appliedUpto, newId],
            );
          }
          _dropJob(newId);
        });
      } else if (readToEnd() && !_inUse(newId)) {
        engine.transaction(() {
          engine.abandonOwnUpload(newId);
          _dropJob(newId);
        });
      }
    }
  }

  // ========================================================== candidates

  /// SYNC-7.3-d, SYNC-7.3-f: containers this device should repack now, in
  /// the order of `object_id`. With [beforeCompaction] (SYNC-7.4-d): every
  /// live container with a collected file, whoever created it. A marked
  /// container (`repacked`) that is live (a late registration in an old
  /// one, the new one of an empty repack) is one whatever its share: files
  /// it has copies of are rows of another container, so the share does not
  /// see their bytes. A container that is
  /// old for the last rotation is never one: the rotation moves its
  /// files (CRYPTO-4.5-g).
  List<Uint8List> candidates(int nowSeconds, {bool beforeCompaction = false}) {
    final out = <Uint8List>[];
    final uploaded = _oldByUpload();
    for (final c in engine.sql.select(
      'SELECT c.object_id, c.size, c.created_by, c.repacked FROM objects c '
      'WHERE $_hasDeadBytes ORDER BY c.object_id',
    )) {
      final id = c['object_id']! as Uint8List;
      if (_gone.contains(hexOf(id))) continue;
      if (engine.isOldContainer(id, uploaded: uploaded)) continue;
      if (!beforeCompaction && c['repacked'] != 1) {
        final dead = engine.sql.select(
          'SELECT object_id, container_len FROM objects '
          'WHERE container = ? AND state = 3 AND NOT ${_needed('objects')}',
          [id],
        );
        var bytes = 0;
        for (final d in dead) {
          bytes += (d['container_len'] as int?) ?? 0;
        }
        final due =
            bytes * repackDeadDivisor >= (c['size']! as int) ||
            dead.any(
              (d) => objectIsHidden(engine, d['object_id']! as Uint8List),
            );
        if (!due) continue;
      }
      if (_mayRepack(
        c['created_by']! as Uint8List,
        nowSeconds,
        beforeCompaction,
      )) {
        out.add(id);
      }
    }
    return out;
  }

  /// A live container `c` with a collected file or a marked one. A last
  /// copy (SYNC-10-e) is not dead.
  static final _hasDeadBytes =
      'c.type = 7 AND c.state = 0 AND (c.repacked = 1 OR EXISTS '
      '(SELECT 1 FROM objects f WHERE f.container = c.object_id '
      'AND f.state = 3 AND NOT ${_needed('f')}))';

  static String _needed(String o) => SyncEngine.fileNeeded(o);

  /// SYNC-7.4-d: such a container ([_hasDeadBytes]) is left to the
  /// rotation; a compaction does not wait for it.
  bool get leftToRotation {
    final uploaded = _oldByUpload();
    return [
      for (final r in engine.sql.select(
        'SELECT c.object_id FROM objects c WHERE $_hasDeadBytes',
      ))
        r['object_id']! as Uint8List,
    ].any((id) => engine.isOldContainer(id, uploaded: uploaded));
  }

  /// The set once per pass: [SyncEngine.oldByUpload] reads every object
  /// registered since the rotation.
  Set<String> _oldByUpload() => {
    for (final id in engine.oldByUpload()) hexOf(id),
  };

  /// SYNC-7.3-f.
  bool _mayRepack(Uint8List createdBy, int nowSeconds, bool beforeCompaction) {
    bool active(Uint8List id) => engine.sql.exists(
      'SELECT 1 FROM devices WHERE device_id = ? AND retired = 0',
      [id],
    );
    if (!active(engine.deviceId)) return false;
    final owner = active(createdBy)
        ? createdBy
        : engine.sql.one(
                'SELECT device_id FROM devices WHERE retired = 0 '
                'ORDER BY device_id LIMIT 1',
              )!['device_id']!
              as Uint8List;
    if (bytesEqual(owner, engine.deviceId) || beforeCompaction) return true;
    if (!engine.clockTrusted(nowSeconds)) return false; // SYNC-5.7-b
    final o = engine.sql.one(
      'SELECT coalesce(last_seen_at, registered_at) AS at FROM devices '
      'WHERE device_id = ?',
      [owner],
    );
    return nowSeconds - (o!['at']! as int) > repackOwnerAbsentSeconds;
  }

  /// [settle], then one attempt for every candidate. Returns how many
  /// repacks were queued.
  Future<int> run(int nowSeconds, {bool beforeCompaction = false}) async {
    if (engine.readOnly || !readToEnd()) return 0;
    settle();
    var queued = 0;
    for (final id in candidates(
      nowSeconds,
      beforeCompaction: beforeCompaction,
    )) {
      if (await repack(id) == RepackResult.queued) queued++;
    }
    return queued;
  }

  // ============================================================== repack

  /// Old containers an attempt is running for. The maintenance window and
  /// «Сжать историю» share one repacker, and the job that tells a second
  /// attempt to stay away is saved only after the download and the
  /// assembly; this set closes that gap (SYNC-7.3-g).
  final Set<String> _working = {};

  /// One attempt to repack container [oldId] (SYNC-7.3-d, steps 1–4).
  /// Skipped while another attempt for the same container is running.
  Future<RepackResult> repack(Uint8List oldId) async {
    final key = hexOf(oldId);
    if (!_working.add(key)) return RepackResult.skipped;
    try {
      return await _repack(oldId);
    } finally {
      _working.remove(key);
    }
  }

  /// [_needed] for [objectId].
  bool _referenced(Uint8List objectId) => engine.sql.exists(
    'SELECT 1 FROM objects o WHERE o.object_id = ? AND ${_needed('o')}',
    [objectId],
  );

  /// SYNC-10-e, «Последняя копия»: whether the bytes container [box] has of
  /// [objectId] may be the last ones of a file that is needed: its row has
  /// no bytes in the channel (collected, outside the mirror, or in another
  /// container whose message is gone). The channel is asked now: a mark of
  /// this device may be absent or stale (INVARIANTS.md rule 17); [there]
  /// remembers its answers.
  Future<bool> _lastCopy(
    Uint8List box,
    Uint8List objectId,
    Map<String, bool> there,
  ) async {
    final r = engine.sql.one(
      'SELECT state, container FROM objects WHERE object_id = ?',
      [objectId],
    );
    if (r == null || !_referenced(objectId)) return false;
    if (r['state'] == 3 || r['state'] == 4) return true;
    final other = r['container'] as Uint8List?;
    if (other == null || bytesEqual(other, box)) return false;
    return !(there[hexOf(other)] ??=
        await _message(
          engine.sql.one(
            'SELECT object_id, part_msg_ids FROM objects WHERE object_id = ?',
            [other],
          )!,
        ) !=
        null);
  }

  /// The directory of container row [box], by range reads; once more
  /// without the local copy, which may be what is damaged.
  Future<List<ContainerEntry>> _directory(Map<String, Object?> box) async {
    try {
      return await _readDirectory(box);
    } on NeedsNewerVersionException {
      rethrow;
    } on MnemosCryptoException {
      await channel.forgetLocalCopy(
        (cborDecode(box['part_msg_ids']! as Uint8List)! as List).single as int,
      );
      return _readDirectory(box);
    }
  }

  Future<List<ContainerEntry>> _readDirectory(Map<String, Object?> box) async {
    final fk = engine.crypto.secureCopy(
      Uint8List.fromList(box['fk']! as Uint8List),
    );
    try {
      final index = await readContainerIndex(
        engine.crypto,
        source: await containerSource(
          channel,
          (cborDecode(box['part_msg_ids']! as Uint8List)! as List).single
              as int,
        ),
        containerObjectId: box['object_id']! as Uint8List,
        containerFk: fk,
        containerSize: box['size']! as int,
      );
      return index.directory.entries;
    } finally {
      fk.dispose();
    }
  }

  /// SYNC-7.2-e: whether container [id] may be collected: every entry of its
  /// directory has a row and none is the last copy of a needed file. Not
  /// known means no. A container that cannot ever be read may go, unless
  /// the index itself says that it has such a copy. The answer is kept for
  /// [holds].
  Future<bool> mayCollect(Uint8List id) async {
    final why = await _holdReason(id);
    _saveTry(id, _holdsKey, why == null ? null : {'why': why.name});
    return why == null;
  }

  static const _holdsKey = 'container_holds';

  /// SYNC-10-e, «Статус ротации»: why this device does not let a container
  /// go, by hex of its id: the last answer of [mayCollect], the wait of a
  /// rotation for an entry without a row, or a held document (SYNC-7.2-c).
  Map<String, HoldReason> holds() {
    bool inState(Object? id, int state) => engine.sql.exists(
      'SELECT 1 FROM objects WHERE object_id = ? AND state = ?',
      [id, state],
    );
    return {
      for (final t in _tries(_holdsKey))
        if (inState(t['c'], 2))
          hexOf(t['c']! as Uint8List): HoldReason.values.byName(
            t['why']! as String,
          ),
      for (final t in _tries(_triesKey))
        if (t['wait'] != null &&
            inState(t['c'], 0) &&
            _notNow(t['c']! as Uint8List, _triesKey))
          hexOf(t['c']! as Uint8List): HoldReason.noRow,
      for (final id in engine.heldContainers().values)
        hexOf(id): HoldReason.lastCopy,
    };
  }

  Future<HoldReason?> _holdReason(Uint8List id) async {
    final box = engine.sql.one('SELECT * FROM objects WHERE object_id = ?', [
      id,
    ])!;
    try {
      if (await _message(box) == null) {
        // `object.gc` would delete the copy of a mirror, maybe the only one.
        return engine.sql.exists('SELECT 1 FROM mirrors WHERE enabled = 1')
            ? HoldReason.unread
            : null;
      }
      if (engine.sql.exists(
        'SELECT 1 FROM objects o WHERE o.container = ? AND o.state IN (3, 4) '
        'AND ${_needed('o')}',
        [id],
      )) {
        return HoldReason.lastCopy;
      }
      final there = <String, bool>{};
      for (final e in await _directory(box)) {
        if (!engine.sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [
          e.objectId,
        ])) {
          return HoldReason.noRow;
        }
        if (await _lastCopy(id, e.objectId, there)) return HoldReason.lastCopy;
      }
      return null;
    } on NeedsNewerVersionException {
      return HoldReason.unread;
    } on MnemosCryptoException {
      return null;
    } on AccountProblem {
      rethrow; // SYNC-4.3-g, item 2
    } on ChannelUnfit {
      rethrow;
    } on ChannelException {
      return HoldReason.unread;
    }
  }

  /// SYNC-10-e, «Последняя копия»: files a live node needs whose rows have
  /// no bytes in the channel are looked for in the directories of the
  /// containers this device answers for (SYNC-7.3-f), or is to delete
  /// (SYNC-7.2-c), and moved, as by a rotation, to a new container. Returns
  /// how many files were queued.
  Future<int> rescue(int nowSeconds) async {
    if (engine.readOnly || !readToEnd()) return 0;
    settle();
    final queued = {
      for (final op in engine.pendingOps())
        if (op.type == 'object.reencrypt') hexOf(op.id('old_object_id')),
    };
    final lost = engine.lostInContainers();
    final searched = engine.searchedFor(lost);
    final deleted = <String>{};
    if (lost.isNotEmpty) {
      final boxes = {
        for (final e in engine.deletedContainers().entries)
          if (!searched.containsKey(hexOf(e.value))) e.key: e.value,
      };
      final msgs = boxes.keys.toList();
      try {
        for (var i = 0; i < msgs.length; i += StorageChannel.batch) {
          final part = msgs.skip(i).take(StorageChannel.batch).toList();
          for (final (k, e) in (await channel.getMessages(part)).indexed) {
            final id = boxes[part[k]]!;
            if (e == null) {
              searched[hexOf(id)] = id; // deleted already
            } else {
              deleted.add(hexOf(id));
            }
          }
        }
      } on AccountProblem {
        rethrow; // SYNC-4.3-g, item 2
      } on ChannelUnfit {
        rethrow;
      } on ChannelException {
        return 0; // the next window asks again
      }
    }
    var n = 0;
    final there = <String, bool>{};
    for (final box
        in lost.isEmpty
            ? const <Map<String, Object?>>[]
            : engine.sql.select(
                'SELECT * FROM objects WHERE type = 7 AND state IN (0, 2, 3) '
                'ORDER BY object_id',
              )) {
      final id = box['object_id']! as Uint8List;
      if (searched.containsKey(hexOf(id)) ||
          !(box['state'] == 3
              ? deleted.contains(hexOf(id))
              : _mayRepack(
                  box['created_by']! as Uint8List,
                  nowSeconds,
                  false,
                ))) {
        continue;
      }
      final here = <Uint8List>[];
      try {
        final found = [
          for (final e in await _directory(box))
            if (lost.containsKey(hexOf(e.objectId))) e.objectId,
        ];
        if (found.isEmpty) searched[hexOf(id)] = id;
        for (final f in found) {
          if (!queued.contains(hexOf(f)) && await _lastCopy(id, f, there)) {
            here.add(f);
          }
        }
      } on NeedsNewerVersionException {
        continue;
      } on MnemosCryptoException {
        // SYNC-7.2-e: never readable; held only for a file of the index.
        if (box['state'] == 3 &&
            !engine.sql.exists(
              'SELECT 1 FROM objects o WHERE o.container = ? AND '
              'o.state IN (3, 4) AND ${_needed('o')}',
              [id],
            )) {
          searched[hexOf(id)] = id;
        }
        continue;
      } on AccountProblem {
        rethrow; // SYNC-4.3-g, item 2
      } on ChannelUnfit {
        rethrow;
      } on ChannelException {
        continue; // the next window asks again
      }
      if (here.isEmpty || !_working.add(hexOf(id))) continue;
      try {
        final moved = await _rescueFrom(id, here);
        n += moved;
        if (moved > 0) queued.addAll(here.map(hexOf));
      } finally {
        _working.remove(hexOf(id));
      }
    }
    engine.noteSearched(lost, searched);
    return n;
  }

  Future<int> _rescueFrom(Uint8List id, List<Uint8List> files) async {
    if (_jobs().any((j) => bytesEqual(j['old']! as Uint8List, id)) ||
        _notNow(id, _returnTriesKey)) {
      return 0;
    }
    final box = engine.sql.one('SELECT * FROM objects WHERE object_id = ?', [
      id,
    ])!;
    if (![0, 2, 3].contains(box['state'])) return 0;
    final plain = await _open(
      box,
      spoiled: () => _failedTry(id, _returnTriesKey),
    );
    if (plain == null) return 0;
    final wanted = {for (final f in files) hexOf(f)};
    return _moveFiles(id, plain, _returnTriesKey, [
      for (final e in plain.entries)
        if (wanted.contains(hexOf(e.objectId)))
          {
            ...engine.sql.one('SELECT * FROM objects WHERE object_id = ?', [
              e.objectId,
            ])!,
            // The row names another place; the copy is here.
            'container_off': e.off,
            'container_len': e.len,
          },
    ]);
  }

  Future<RepackResult> _repack(Uint8List oldId) async {
    if (engine.readOnly) return RepackResult.skipped;
    final key = hexOf(oldId);
    if ((_attempts[key] ?? 0) >= maxRepackAttempts) {
      return RepackResult.skipped; // SYNC-7.3-g
    }
    if (_jobs().any((j) => bytesEqual(j['old']! as Uint8List, oldId))) {
      return RepackResult.skipped; // an earlier repack is not applied yet
    }
    final old = engine.sql.one('SELECT * FROM objects WHERE object_id = ?', [
      oldId,
    ]);
    if (old == null ||
        old['type'] != 7 ||
        old['state'] != 0 ||
        engine.isOldContainer(oldId)) {
      return RepackResult.skipped;
    }
    try {
      final e = await _message(old);
      if (e == null || _oldCaption(e)) return RepackResult.skipped;
    } on ChannelException {
      return RepackResult.skipped; // the age is not verified
    }
    final version = engine.keyVersion;
    final crypto = engine.crypto;
    _attempts[key] = (_attempts[key] ?? 0) + 1;

    // Step 1: the whole old container, checked against its part_hash
    // (CRYPTO-5.3-c). SYNC-7.3-g: a download that failed for any reason
    // (network, flood) is a spent attempt, as in step 3; it must not
    // end the maintenance window of the caller.
    var gone = false;
    final plain = await _open(old, missing: () => gone = true);
    if (gone) {
      try {
        if (await _message(old) == null) return RepackResult.skipped;
      } on ChannelException {
        // Not known: a failed attempt.
      }
    }
    if (plain == null) return RepackResult.failed;

    // Step 2: what stays (SYNC-7.3-d, «Записи оглавления и индекс»). Every
    // directory entry is matched with the index row of its object_id:
    final byId = <String, Map<String, Object?>>{};
    for (final e in plain.entries) {
      final r = engine.sql.one(
        'SELECT state, size, cid, mime, fk, container, container_off, '
        'container_len FROM objects WHERE object_id = ?',
        [e.objectId],
      );
      if (r != null) byId[hexOf(e.objectId)] = r;
    }
    // A live file of the index that the directory does not list: the index
    // contradicts it, nothing is repacked.
    final listed = {for (final e in plain.entries) hexOf(e.objectId)};
    for (final r in engine.sql.select(
      'SELECT object_id FROM objects WHERE container = ? AND state != 3',
      [oldId],
    )) {
      if (!listed.contains(hexOf(r['object_id']! as Uint8List))) {
        return _refuse(RepackRefusal.unlisted);
      }
    }
    final keep = <ContainerEntry>[]; // in the order of the old offsets
    final moving = <String>{}; // keep, minus carried ones (item 5)
    final ok = <Uint8List>[]; // moving files that opened and match their cid
    var dropped = 0;
    final there = <String, bool>{}; // other containers: message in the channel
    for (final e in plain.entries) {
      final r = byId[hexOf(e.objectId)];
      if (r == null) {
        // Item 5: not registered (yet): the bytes are not collected and
        // must not be dropped (INVARIANTS.md rules 16, 20). Carried as they
        // are with the same directory record, not opened, not in `entries`.
        if (!nestedShapeOk(plain, e)) return _refuse(RepackRefusal.shape);
        keep.add(e);
        continue;
      }
      if (r['container'] == null) {
        return _refuse(RepackRefusal.notInContainer); // item 4
      }
      if (!bytesEqual(r['container']! as Uint8List, oldId)) {
        // Item 2, the exception.
        final bool last;
        try {
          last = await _lastCopy(oldId, e.objectId, there);
        } on ChannelException {
          return RepackResult.failed; // not known: nothing is dropped
        }
        if (last) {
          if (!nestedShapeOk(plain, e)) return _refuse(RepackRefusal.shape);
          keep.add(e);
          continue;
        }
        dropped++; // item 2: the registered bytes are in another container
        continue;
      }
      if (r['container_off'] != e.off || r['container_len'] != e.len) {
        return _refuse(RepackRefusal.offLen); // item 3
      }
      final state = r['state'];
      if (state == 3) {
        if (_referenced(e.objectId)) {
          // Item 1, the exception: collected, but a live node came back to
          // it (SYNC-10-e, «Последняя копия»).
          if (!nestedShapeOk(plain, e)) return _refuse(RepackRefusal.shape);
          keep.add(e);
          continue;
        }
        dropped++;
        continue;
      }
      if (state != 0 && state != 2) return _refuse(RepackRefusal.state);
      // `s`, `mi` and, when both have it, `c` of the index are those of the
      // old directory: the copy is byte for byte and its row does not
      // change (CRYPTO-5.7-g). The FK is the `k` of the directory; a `k`
      // that is not the FK of the index does not stop the move.
      final cid = r['cid'] as Uint8List?;
      if (r['size'] != e.size ||
          r['mime'] != e.mime ||
          (cid != null && e.cid != null && !bytesEqual(cid, e.cid!))) {
        return _refuse(RepackRefusal.fields);
      }
      // Item 6: a writer would not put such a nested object into the new
      // container (adversary of PR #128, finding 6: before, the attempt
      // ended silently when the new container was assembled).
      if (!nestedShapeOk(plain, e)) return _refuse(RepackRefusal.shape);
      // SYNC-7.3-c: the file opens (also by its key_commit) and has its
      // `cid`; otherwise it moves all the same (never dropped) but is not
      // recorded as verified. Nor is it when its `k` is not the FK of the
      // index: a reader opens the file with `objects.fk`, so a check made
      // with another key says nothing (INVARIANTS.md rule 17).
      final indexFk = r['fk'] as Uint8List?;
      var opened = false;
      if (indexFk != null && bytesEqual(indexFk, e.fk)) {
        try {
          final f = await openContainerEntry(crypto, plain, e);
          opened =
              e.size >= freeSpaceCidLimit ||
              cid == null ||
              bytesEqual(
                await contentId(crypto, engine.keys, Stream.value(f.data)),
                cid,
              );
        } on MnemosCryptoException {
          opened = false;
        }
      }
      if (opened) ok.add(e.objectId);
      moving.add(hexOf(e.objectId));
      keep.add(e);
    }
    // A marked container goes even with nothing to drop: it would stay a
    // candidate and be downloaded in every window.
    if (moving.isEmpty || (dropped == 0 && old['repacked'] != 1)) {
      return RepackResult.skipped;
    }
    keep.sort((x, y) => x.off.compareTo(y.off));

    // The same bytes in the order of the old offsets (the keys of the items
    // are not checked: a file that did not open still moves); `p` from the old
    // directory, never the current path (SYNC-7.3-d, item 2).
    final ContainerPlaintext repacked;
    try {
      repacked = ContainerPlaintext.assemble(crypto, [
        for (final e in keep)
          (
            ContainerItem(
              objectId: e.objectId,
              fk: e.fk,
              len: e.len,
              size: e.size,
              mtime: e.mtime,
              mime: e.mime,
              path: e.path,
              cid: e.cid,
              hidden: e.hidden, // SYNC-10-f: as it was
            ),
            plain.nestedBytes(e),
          ),
      ], checkKeys: false);
      verifyRepackedCopies(
        crypto,
        sources: [plain],
        repacked: repacked,
        checkKeys: false,
      );
    } on MnemosCryptoException {
      return RepackResult.skipped;
    }

    // A new FK and object_id for the container (INVARIANTS.md rule 5).
    final sealed = await _seal(repacked);
    final newId = sealed.id;
    final flight = hexOf(newId);
    _inFlight.add(flight);
    try {
      // Step 3: upload, then read back from the server. Killed from the
      // upload on, before the record is queued: [settle] gives the new
      // container up and its document is deleted when read.
      final sent = await _upload(
        sealed,
        job: {
          'old': oldId,
          'new': newId,
          'ok': ok,
          // What [settle] compares the registration with (SYNC-7.3-c).
          'ok_off': [
            for (final id in ok)
              repacked.entries
                  .firstWhere((e) => bytesEqual(e.objectId, id))
                  .off,
          ],
          'hash': sealed.hash,
        },
        sending: () => crashPoint('repack.sending'),
        sent: () => crashPoint('repack.sent'),
      );
      // SYNC-7.3-e: no record; the new container went to own deletions.
      if (sent == null) return RepackResult.failed;
      crashPoint('repack.verified');

      // Step 4: one record (a group is sealed alone and whole).
      final ops = [
        _containerAdd(sealed, sent.msgId),
        KnownOp('container.repack', {
          'old_object_id': oldId,
          'new_object_id': newId,
          'entries': [
            for (final e in repacked.entries)
              if (moving.contains(hexOf(e.objectId)))
                {'object_id': e.objectId, 'off': e.off, 'len': e.len},
          ],
        }),
      ];
      // A rotation applied meanwhile, or known from a snapshot loaded
      // meanwhile, made the container old: an entry without a row would move
      // with its old FK into a container the rotation does not look at
      // (CRYPTO-4.5-g).
      if (!SyncEngine.fitsOneRecord(ops) || engine.keyVersion != version) {
        engine.transaction(() {
          engine.abandonOwnUpload(newId);
          _dropJob(newId);
        });
        return RepackResult.skipped;
      }
      engine.enqueueRegistration(
        containerId: newId,
        msgDate: sent.date,
        records: [ops],
        nowMs: nowMs(),
        sentLocal: sent.local,
      );
      return RepackResult.queued;
    } finally {
      _inFlight.remove(flight);
    }
  }

  // ============================================================ rotation

  /// CRYPTO-4.5-g: one container of a master key rotation. Every file of
  /// [oldId] in `state = 0` is decrypted and encrypted with a new FK,
  /// `object_id` and `nonce_prefix` into a new container, which is uploaded
  /// and read back from the server (SYNC-7.3-e); then the `object.add` of
  /// the new container and one `object.reencrypt` with `in` per file are
  /// queued as groups (SYNC-4.5-b, SYNC-4.5-h). Returns how many files were
  /// queued; 0 when nothing was sent: not a live container, a repack or a
  /// rotation of it is not settled, an own `object.reencrypt` of one of its
  /// files is queued, the channel was not read to its end, an earlier run
  /// learned that a try is for nothing now ([_notNow]), it did not
  /// download, its directory has an entry without a row in the index, no
  /// file of it opens, or the new container did not come back as uploaded
  /// (it is deleted then).
  ///
  /// Heavy maintenance, as the rest of the re-encryption (INVARIANTS.md
  /// rule 33); the caller has read the channel.
  Future<int> rotate(Uint8List oldId) async {
    final key = hexOf(oldId);
    if (!_working.add(key)) return 0;
    try {
      return await _rotate(oldId);
    } finally {
      _working.remove(key);
    }
  }

  Future<int> _rotate(Uint8List oldId) async {
    // A stale index would rotate a container whose records lie past the
    // stop: a whole upload for nothing (review of PR #136, finding 3).
    if (engine.readOnly || !readToEnd()) return 0;
    if (_jobs().any((j) => bytesEqual(j['old']! as Uint8List, oldId))) {
      return 0;
    }
    final old = engine.sql.one('SELECT * FROM objects WHERE object_id = ?', [
      oldId,
    ]);
    if (old == null || old['type'] != 7 || old['state'] != 0) return 0;
    // All live files move, not only the ones with an old FK (CRYPTO-4.5-g).
    final rows = engine.sql.select(
      'SELECT object_id, fk, size, cid, mime, padded, container_off, '
      'container_len FROM objects WHERE container = ? AND type = 1 AND '
      'state = 0 ORDER BY container_off',
      [oldId],
    );
    final queued = {
      for (final op in engine.pendingOps())
        if (op.type == 'object.reencrypt') hexOf(op.id('old_object_id')),
    };
    if (rows.isEmpty ||
        rows.any((r) => queued.contains(hexOf(r['object_id']! as Uint8List)))) {
      return 0;
    }
    if (_notNow(oldId, _triesKey)) return 0;
    final plain = await _open(old, spoiled: () => _failedTry(oldId, _triesKey));
    if (plain == null) return 0;
    // CRYPTO-4.5-g «Что переносится»: a directory entry without a row in
    // the index is a file whose registration has not come (yet). The
    // rotation would leave the old container without holders and it would
    // be collected with those bytes (INVARIANTS.md rules 16, 20): such a
    // container is not rotated at all and stays in the set, and is not
    // downloaded again before the last such entry has a row (the writer
    // registers in the order of the offsets). The integrity check gives one
    // also to a file that does not come back (SYNC-10-e); an entry that
    // waits for an unread container gets it later (SYNC-10-f).
    ContainerEntry? wait;
    for (final e in plain.entries) {
      if ((wait == null || e.off > wait.off) &&
          !engine.sql.exists('SELECT 1 FROM objects WHERE object_id = ?', [
            e.objectId,
          ])) {
        wait = e;
      }
    }
    if (wait != null) {
      _saveTry(oldId, _triesKey, {'wait': wait.objectId});
      return 0;
    }
    return _moveFiles(oldId, plain, _triesKey, rows);
  }

  void _failedTry(Uint8List id, String key) => _saveTry(id, key, {
    'n': ((_try(id, key)?['n'] as int?) ?? 0) + 1,
    'at': nowMs() ~/ 1000,
  });

  /// The files [rows] of container [oldId], opened as [plain], go to a new
  /// container under new FKs (CRYPTO-4.5-g; SYNC-10-e, «Последняя копия»).
  Future<int> _moveFiles(
    Uint8List oldId,
    ContainerPlaintext plain,
    String tries,
    List<Map<String, Object?>> rows,
  ) async {
    final crypto = engine.crypto;
    void failed() => _failedTry(oldId, tries);
    // A file moves when the directory and the index agree about it and it
    // opens with the FK of the index; another one stays in the old
    // container and keeps the rotation from completing.
    final byId = {for (final e in plain.entries) hexOf(e.objectId): e};
    // SYNC-10-f: `hd` is decided again.
    final seen = engine.optimistic(
      (sql) => {
        for (final r in rows)
          hexOf(r['object_id']! as Uint8List): (
            objectIsHidden(engine, r['object_id']! as Uint8List),
            objectPath(sql, r['object_id']! as Uint8List),
          ),
      },
      nowSeconds: nowMs() ~/ 1000,
    );
    final enc = ObjectEncryptor(crypto);
    final items = <(ContainerItem, Uint8List)>[];
    final moved = <(Uint8List, Uint8List, Uint8List)>[]; // old, new, new FK
    for (final r in rows) {
      final id = r['object_id']! as Uint8List;
      final e = byId[hexOf(id)];
      final indexFk = r['fk'] as Uint8List?;
      if (e == null ||
          e.off != r['container_off'] ||
          e.len != r['container_len'] ||
          e.size != r['size'] ||
          indexFk == null ||
          !bytesEqual(indexFk, e.fk)) {
        continue;
      }
      final Uint8List data;
      try {
        data = (await openContainerEntry(crypto, plain, e)).data;
      } on MnemosCryptoException {
        continue;
      }
      // INVARIANTS.md rule 5: a new random FK, object_id and nonce_prefix.
      final fk = crypto.randomKey();
      try {
        final header = enc.newHeader(
          fk: fk,
          type: ObjectType.file,
          padded: r['padded'] == 1,
        );
        final b = BytesBuilder(copy: false);
        await for (final piece in enc.encrypt(
          fk: fk,
          header: header,
          dataLength: data.length,
          data: Stream.value(data),
        )) {
          if (piece.partIndex != 0) {
            throw StateError('a nested object of several parts');
          }
          b.add(piece.bytes);
        }
        final bytes = b.takeBytes();
        final rawFk = fk.extractBytes();
        // `s`, `mi`, `c` as the index has them; `m` and `p` from the old
        // directory, not the current path (as a repack, SYNC-7.3-d), unless
        // `hd` goes: the old path names the hidden folder.
        final (hidden, current) = seen[hexOf(id)]!;
        final path = !e.hidden || hidden
            ? e.path
            : current != null &&
                  utf8.encode(current).length <= ContainerFormat.maxPathBytes
            ? current
            : null;
        items.add((
          ContainerItem(
            objectId: header.objectId,
            fk: rawFk,
            len: bytes.length,
            size: data.length,
            mtime: e.mtime,
            mime: (r['mime'] as String?) ?? e.mime,
            path: path,
            cid: (r['cid'] as Uint8List?) ?? e.cid,
            hidden: hidden,
          ),
          bytes,
        ));
        moved.add((id, header.objectId, rawFk));
      } finally {
        fk.dispose();
      }
    }
    if (items.isEmpty) {
      failed();
      return 0;
    }
    final ContainerPlaintext built;
    try {
      built = ContainerPlaintext.assemble(crypto, items);
    } on MnemosCryptoException {
      failed();
      return 0;
    }
    items.clear(); // memory: the nested objects are in [built] now

    final sealed = await _seal(built);
    final flight = hexOf(sealed.id);
    _inFlight.add(flight);
    try {
      // Killed from the upload on, before the groups are queued: [settle]
      // gives the new container up; everything in it is still in the old
      // one under the old ids.
      final _Sent? sent;
      try {
        sent = await _upload(
          sealed,
          job: {'old': oldId, 'new': sealed.id, 'hash': sealed.hash},
          sending: () => crashPoint('rotation.sending'),
          sent: () => crashPoint('rotation.sent'),
          spoiled: failed,
        );
      } on AccountProblem {
        rethrow; // SYNC-4.3-g, item 2
      } on ChannelUnfit {
        rethrow;
      } on ChannelException {
        // A failed try of this container, not the end of the pass of the
        // caller; [settle] gives the new container up.
        return 0;
      }
      if (sent == null) return 0; // SYNC-7.3-e: nothing is queued
      crashPoint('rotation.verified');

      // The first record begins with the container; a container of
      // thousands of files takes several records (SYNC-4.5-b).
      final place = {for (final e in built.entries) hexOf(e.objectId): e};
      final records = <List<KnownOp>>[];
      var current = <KnownOp>[_containerAdd(sealed, sent.msgId)];
      var (items0, bytes0) = _cost(current.single);
      for (final (from, to, fk) in moved) {
        final e = place[hexOf(to)]!;
        final op = KnownOp('object.reencrypt', {
          'old_object_id': from,
          'new_object_id': to,
          'fk': fk,
          'parts': const <Object?>[],
          'in': {'o': sealed.id, 'off': e.off, 'len': e.len},
        });
        final (i, b) = _cost(op);
        if (current.length > 1 &&
            (current.length + 1 > maxOpsPerRecord ||
                items0 + i > maxItemsPerRecord ||
                bytes0 + b > maxOpBytesPerRecord)) {
          records.add(current);
          current = [];
          items0 = bytes0 = 0;
        }
        current.add(op);
        items0 += i;
        bytes0 += b;
      }
      records.add(current);
      engine.transaction(() {
        engine.enqueueRegistration(
          containerId: sealed.id,
          msgDate: sent!.date,
          records: records,
          nowMs: nowMs(),
          sentLocal: sent.local,
        );
        _saveTry(oldId, tries, null);
      });
      return moved.length;
    } finally {
      _inFlight.remove(flight);
    }
  }

  static (int, int) _cost(KnownOp op) {
    final c = op.toCbor();
    return (cborItemCount(c), cborEncode(c).length);
  }

  // ======================================================== shared steps

  /// The whole container of row [old], checked against its `part_hash`
  /// (CRYPTO-5.3-c) and opened; null when it does not download or open.
  /// [spoiled] is called when it downloaded and did not open, [missing]
  /// when the channel said "not found" (of the message or of the chat).
  Future<ContainerPlaintext?> _open(
    Map<String, Object?> old, {
    void Function()? spoiled,
    void Function()? missing,
  }) async {
    final crypto = engine.crypto;
    final oldFk = crypto.secureCopy(
      Uint8List.fromList(old['fk']! as Uint8List),
    );
    try {
      final msg =
          (cborDecode(old['part_msg_ids']! as Uint8List)! as List).single
              as int;
      final part = await channel.downloadDocument(msg);
      return await openContainer(
        crypto,
        source: MemoryPartSource([part]),
        containerObjectId: old['object_id']! as Uint8List,
        containerFk: oldFk,
        containerSize: old['size']! as int,
        partHash:
            (cborDecode(old['part_hashes']! as Uint8List)! as List).single
                as Uint8List,
      );
    } on MnemosCryptoException {
      spoiled?.call();
      return null;
    } on ChannelNotFound {
      missing?.call();
      return null;
    } on ChannelException {
      return null;
    } finally {
      oldFk.dispose();
    }
  }

  /// SYNC-7.3-d, «Ротация»: whether the caption of the container message [e]
  /// has an older key version. A device that joined from a snapshot
  /// made after the rotation has no `key_rotations` and learns only here
  /// that the container is old. Not verified (no caption that opens)
  /// counts as old: it is not taken this time.
  bool _oldCaption(ChannelEntry e) {
    final c = openPartCaption(
      crypto: engine.crypto,
      keys: engine.keys,
      entry: e,
    );
    return c == null || c.keyVersion < engine.keyVersion;
  }

  /// Encrypts [plain] as a new container: a new FK and `object_id`
  /// (INVARIANTS.md rule 5).
  Future<_Sealed> _seal(ContainerPlaintext plain) async {
    final crypto = engine.crypto;
    final fk = crypto.randomKey();
    try {
      final enc = ObjectEncryptor(crypto);
      final header = enc.newHeader(
        fk: fk,
        type: ObjectType.container,
        padded: true,
      );
      final b = BytesBuilder(copy: false);
      await for (final piece in enc.encrypt(
        fk: fk,
        header: header,
        dataLength: plain.bytes.length,
        data: Stream.value(plain.bytes),
      )) {
        if (piece.partIndex != 0) {
          throw StateError('a container of several parts');
        }
        b.add(piece.bytes);
      }
      final part = b.takeBytes();
      return _Sealed(
        header.objectId,
        fk.extractBytes(),
        part,
        partHash(crypto, part),
        plain.bytes.length,
      );
    } finally {
      fk.dispose();
    }
  }

  /// Saves [job] with the own upload, sends the new container and reads it
  /// back from the server (SYNC-7.3-e). Returns what was sent, or null when
  /// it did not come back as uploaded: the container is then given up and
  /// its job dropped. [spoiled] is called when the server has other bytes.
  Future<_Sent?> _upload(
    _Sealed s, {
    required Map<String, Object?> job,
    required void Function() sending,
    required void Function() sent,
    void Function()? spoiled,
  }) async {
    engine.transaction(() {
      engine.noteOwnUpload(s.id, s.fk);
      _saveJobs([..._jobs(), job]);
    });
    sending();
    final parts = await sendObjectParts(
      crypto: engine.crypto,
      keys: engine.keys,
      channel: channel,
      objectId: s.id,
      type: ObjectType.container,
      files: [s.part],
      size: s.size,
      mtimeMs: clampUserDateMs(nowMs()),
      mime: ContainerFormat.captionMime,
      fk: s.fk,
    );
    final local = nowMs() ~/ 1000;
    final msgId = parts.single.msgId;
    engine.transaction(() {
      engine.recordOwnPart(s.id, 0, msgId, parts.single.keyVersion);
      _saveJobs([
        for (final j in _jobs())
          if (bytesEqual(j['new']! as Uint8List, s.id))
            {...j, 'msg': msgId}
          else
            j,
      ]);
    });
    sent();
    final date = await _dateOnServer(msgId, s.hash, spoiled);
    if (date == null) {
      engine.transaction(() {
        engine.abandonOwnUpload(s.id);
        _dropJob(s.id);
      });
      return null;
    }
    return (msgId: msgId, date: date, local: local);
  }

  KnownOp _containerAdd(_Sealed s, int msgId) => KnownOp('object.add', {
    'object_id': s.id,
    'type': ObjectType.container.code,
    'fk': s.fk,
    'size': s.size,
    'mime': ContainerFormat.captionMime,
    'padded': true,
    'parts': [
      {'msg_id': msgId, 'part_hash': s.hash},
    ],
  });

  /// SYNC-7.3-e: the document of [msgId] as the server has it equals what
  /// was uploaded. Returns the date of the message (the 12 hours of
  /// SYNC-4.5-h count from it), null when not verified. The local copy is
  /// dropped first: a download would otherwise return it without asking the
  /// server.
  Future<int?> _dateOnServer(
    int msgId,
    Uint8List hash,
    void Function()? spoiled,
  ) async {
    try {
      await channel.forgetLocalCopy(msgId);
      verifyPartHash(
        engine.crypto,
        await channel.downloadDocument(msgId),
        hash,
      );
      return (await channel.getMessages([msgId])).single?.date;
    } on MnemosCryptoException {
      spoiled?.call();
      return null;
    } on ChannelException {
      // Not dropped or not downloaded is not «verified».
      return null;
    }
  }
}

/// The message of a new container that was read back: its server date and
/// the device time (seconds) when the send returned (SYNC-4.5-h).
typedef _Sent = ({int msgId, int date, int local});

/// A new container ready to upload.
final class _Sealed {
  _Sealed(this.id, this.fk, this.part, this.hash, this.size);

  final Uint8List id;
  final Uint8List fk;

  /// The one part file.
  final Uint8List part;
  final Uint8List hash;

  /// Plaintext length without padding (`objects.size`).
  final int size;
}
