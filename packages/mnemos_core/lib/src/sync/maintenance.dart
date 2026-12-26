/// Automatic deletions and their preconditions (INDEX_SYNC_SPEC.md 5.7,
/// 7.1–7.3, 7.5, 8): the clock check, trash purge by its term, garbage
/// collection, expired shares, `device.seen`, deleting parts after an own
/// `object.gc`, re-uploading a lost object from a local source and the
/// conditions of «Освободить место».
///
/// The device clock only decides WHEN an operation is sent (SYNC-5.7-b);
/// what the operation does is decided by the journal.
library;

import 'dart:typed_data';

import '../backend/channel_errors.dart';
import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../crypto/object_cipher.dart';
import '../crypto/dedup.dart';
import '../crypto/errors.dart';
import '../format/cbor.dart';
import '../format/container.dart';
import '../format/part_header.dart';
import 'engine.dart';
import 'object_io.dart';
import 'ops.dart';

/// SYNC-7.2-a: an object without references waits this long before GC.
const int gcDelaySeconds = 30 * 24 * 3600;

/// SYNC-8-b: default trash term (profile setting `trash_days`).
const int defaultTrashDays = 30;

/// SYNC-8-b: the only accepted `trash_days` values; 0 = «не очищать».
const Set<int> allowedTrashDays = {0, 7, 30, 60, 90};

/// SYNC-8-b: the `trash_days` value meaning «не очищать».
const int trashNeverPurge = 0;

/// `device.seen` is sent at most this often (4.2: once a day).
const int deviceSeenEverySeconds = 24 * 3600;

/// SYNC-7.3-c: files below this size are also checked by `cid`.
const int freeSpaceCidLimit = 50 * 1024 * 1024;

/// Synchronised settings (section 8, SYNC-8-a).
final class SyncedSettings {
  SyncedSettings(this.engine);
  final SyncEngine engine;

  static const scopes = {'app', 'profile'};

  /// Current value, or null when not set (the default applies).
  Object? get(String scope, String key) {
    final r = engine.sql.one(
      'SELECT value FROM synced_settings WHERE scope = ? AND key = ?',
      [scope, key],
    );
    final v = r?['value'] as Uint8List?;
    return v == null ? null : cborDecode(v);
  }

  /// `setting.set`; a null [value] removes the setting (default again).
  /// A scope other than `app`/`profile` is refused by the operation schema.
  KnownOp setOp(String scope, String key, Object? value) =>
      KnownOp('setting.set', {'scope': scope, 'key': key, 'value': ?value});

  /// Trash term in days, or [trashNeverPurge] (SYNC-8-b). A value outside
  /// [allowedTrashDays] reads as not set: [defaultTrashDays] on every device.
  int get trashDays {
    final v = get('profile', 'trash_days');
    return v is int && allowedTrashDays.contains(v) ? v : defaultTrashDays;
  }

  /// `setting.set` of the trash term; only [allowedTrashDays] are offered.
  KnownOp trashDaysOp(int days) {
    if (!allowedTrashDays.contains(days)) {
      throw ArgumentError.value(days, 'days', 'not one of $allowedTrashDays');
    }
    return setOp('profile', 'trash_days', days);
  }
}

/// A live file whose current object was collected (SYNC-7.3-b).
final class LostFile {
  const LostFile(this.nodeId, this.objectId, this.assetKey);
  final Uint8List nodeId;
  final Uint8List objectId;

  /// Local source (`local_assets.asset_key`), or null: «данные утеряны».
  final String? assetKey;

  /// `node.version` to the re-uploaded object (base = the lost one).
  KnownOp versionOp(Uint8List newObjectId, {required int modifiedAt}) =>
      KnownOp('node.version', {
        'node_id': nodeId,
        'object_id': newObjectId,
        'base_object_id': objectId,
        'modified_at': modifiedAt,
      });
}

final class Maintenance {
  Maintenance({
    required this.engine,
    required this.channel,
    this.partsOf,
    this.mayCollect,
  });

  final SyncEngine engine;
  final StorageChannel channel;

  /// Range reads of an object's part files (`ChannelBackend.readRange`,
  /// given by the host). With it «Освободить место» reads only the first
  /// and the last segment of each part; without it (2c channels) it
  /// downloads the parts whole.
  final PartSource Function(List<int> msgIds)? partsOf;

  /// SYNC-7.2-e: asked before `object.gc` of a container (given by the
  /// host, `ContainerRepacker.mayCollect`). Without it no container is
  /// collected.
  final Future<bool> Function(Uint8List containerId)? mayCollect;

  late final SyncedSettings settings = SyncedSettings(engine);

  // ================================================== SYNC-5.7-b: clock

  /// Notes a message the device has just received (its own confirmed
  /// record, for example) with the device clock at that moment.
  void noteFreshMessage({required int date, required int nowSeconds}) =>
      engine.noteFreshMessage(date: date, nowSeconds: nowSeconds);

  /// SYNC-5.7-b, see [SyncEngine.clockTrusted].
  bool clockTrusted(int nowSeconds) => engine.clockTrusted(nowSeconds);

  // ======================================================= candidates

  Set<String> _pending(String type, String field) => {
    for (final op in engine.pendingOps())
      if (op.type == type) hexOf(op.id(field)),
  };

  /// Nodes put in the trash directly (children follow their folder) whose
  /// term has passed (7.1, SYNC-5.7-b). None with «не очищать» (SYNC-8-b).
  /// Own queued operations count: a file restored offline stays.
  List<Uint8List> purgeCandidates(int nowSeconds) {
    final days = settings.trashDays;
    if (days == trashNeverPurge) return const [];
    final limit = nowSeconds - days * 24 * 3600;
    final pending = _pending('node.purge', 'node_id');
    return [
      for (final r in engine.optimisticNodes(
        (sql) => sql.select(
          'SELECT node_id FROM nodes WHERE purged = 0 AND trashed_at IS NOT '
          'NULL AND trashed_at < ? ORDER BY node_id',
          [limit],
        ),
        nowSeconds: nowSeconds,
      ))
        if (!pending.contains(hexOf(r['node_id']! as Uint8List)))
          r['node_id']! as Uint8List,
    ];
  }

  /// Date of a journal message: from `msg_dates`, else asked from the
  /// channel (and remembered). For a message removed by the compaction the
  /// date of `history.compact` stands in. Null if the message is gone.
  Future<int?> messageDate(int msgId) async {
    final known = engine.messageDate(msgId);
    if (known != null) return known;
    final e = (await channel.getMessages([msgId])).first;
    if (e == null) {
      // Deleted by «Сжать историю»: the compaction message is later than
      // it, so its date is a safe (late) stand-in.
      final start = engine.sql.meta('history_start_msg') as int?;
      final at = engine.sql.meta('history_compact_msg') as int?;
      if (start != null && at != null && msgId <= start && msgId != at) {
        return messageDate(at);
      }
      return null;
    }
    engine.sql.exec(
      'INSERT OR REPLACE INTO msg_dates(msg_id, date) VALUES (?, ?)',
      [msgId, e.date],
    );
    return e.date;
  }

  /// SYNC-7.2-a: objects in `state = 2` unreferenced for 30 days (by the
  /// date of the message that removed the last reference) and seen as such
  /// by every active device (`device.seen` past `unref_since_msg`).
  /// [checkedAt] gets the applied position at the check of each container.
  Future<List<Uint8List>> gcCandidates(
    int nowSeconds, {
    Map<String, int>? checkedAt,
  }) async {
    final pending = _pending('object.gc', 'object_id');
    final out = <Uint8List>[];
    final minSeen = engine.sql.one(
      'SELECT min(coalesce(last_seen_msg, 0)) AS m, count(*) AS n '
      'FROM devices WHERE retired = 0',
    );
    final seenAll = (minSeen?['n'] as int? ?? 0) == 0
        ? 0
        : minSeen!['m']! as int;
    for (final r in engine.sql.select(
      'SELECT object_id, type, unref_since_msg FROM objects WHERE state = 2 '
      'AND unref_since_msg IS NOT NULL AND unref_since_msg <= ? '
      'ORDER BY object_id',
      [seenAll],
    )) {
      final id = r['object_id']! as Uint8List;
      if (pending.contains(hexOf(id))) continue;
      final date = await messageDate(r['unref_since_msg']! as int);
      if (date == null || nowSeconds - date < gcDelaySeconds) continue;
      if (r['type'] == 7) {
        final at = engine.appliedUpto;
        if (!(await mayCollect?.call(id) ?? false)) continue;
        checkedAt?[hexOf(id)] = at;
      }
      out.add(id);
    }
    return out;
  }

  /// Shares past `expires_at` that are not revoked yet.
  List<Uint8List> expiredShares(int nowSeconds) {
    final pending = _pending('share.revoke', 'share_id');
    return [
      for (final r in engine.sql.select(
        'SELECT share_id FROM shares WHERE revoked_at IS NULL '
        'AND expires_at IS NOT NULL AND expires_at < ? ORDER BY share_id',
        [nowSeconds],
      ))
        if (!pending.contains(hexOf(r['share_id']! as Uint8List)))
          r['share_id']! as Uint8List,
    ];
  }

  /// `device.seen` up to the applied position, once a day or when [force]d
  /// (after a long break). Null when nothing new was read.
  KnownOp? deviceSeenOp(int nowSeconds, {bool force = false}) {
    final me = engine.sql.one(
      'SELECT last_seen_msg, last_seen_at FROM devices WHERE device_id = ?',
      [engine.deviceId],
    );
    if (me == null) return null;
    final upto = engine.appliedUpto;
    if (upto <= ((me['last_seen_msg'] as int?) ?? 0)) return null;
    if (engine.pendingOps().any((o) => o.type == 'device.seen')) return null;
    final at = me['last_seen_at'] as int?;
    if (!force && at != null && nowSeconds - at < deviceSeenEverySeconds) {
      return null;
    }
    return KnownOp('device.seen', {'upto_msg': upto});
  }

  /// Queues every due automatic operation. Deletions (purge, GC, expired
  /// shares) only with a trusted clock (SYNC-5.7-b) and never in read-only
  /// mode. Returns the queued operations.
  Future<List<KnownOp>> run(int nowSeconds, {bool forceSeen = false}) async {
    if (engine.readOnly) return const [];
    engine.dropCheckedGc(); // SYNC-7.2-e: checked again
    final ops = <KnownOp>[];
    final boxes = <Uint8List>[];
    final seen = deviceSeenOp(nowSeconds, force: forceSeen);
    if (seen != null) ops.add(seen);
    if (clockTrusted(nowSeconds)) {
      // First: it asks the channel, and what is chosen before an await may
      // be restored from the trash meanwhile (INVARIANTS.md rule 14).
      final checkedAt = <String, int>{};
      final collect = await gcCandidates(nowSeconds, checkedAt: checkedAt);
      for (final n in purgeCandidates(nowSeconds)) {
        ops.add(KnownOp('node.purge', {'node_id': n}));
      }
      for (final o in collect) {
        final at = checkedAt[hexOf(o)];
        // SYNC-7.2-e: something was applied since this container was checked.
        if (at != null && at != engine.appliedUpto) continue;
        ops.add(KnownOp('object.gc', {'object_id': o}));
        if (at != null) boxes.add(o);
      }
      for (final s in expiredShares(nowSeconds)) {
        ops.add(KnownOp('share.revoke', {'share_id': s}));
      }
    }
    if (ops.isNotEmpty) {
      engine.transaction(() {
        engine.noteCheckedGc(boxes);
        engine.enqueue(ops, nowMs: nowSeconds * 1000);
      });
    }
    return ops;
  }

  // ===================================================== SYNC-7.2-c

  /// Deletes queued part messages (own applied `object.gc`, 7.4-b, 10-c)
  /// in batches of 100. Returns how many were processed.
  Future<int> runDeletions({int maxBatches = 1 << 30}) async {
    var done = 0;
    for (var b = 0; b < maxBatches; b++) {
      final ids = engine.pendingPartDeletions(limit: StorageChannel.batch);
      if (ids.isEmpty) break;
      await channel.deleteMessages(ids);
      engine.markPartsDeleted(ids);
      done += ids.length;
    }
    return done;
  }

  // ===================================================== SYNC-7.3-b

  /// Live files whose current object is in `state = 3`, with a local source
  /// when this device has one (`local_assets` by node or by `cid`).
  List<LostFile> lostFiles() => [
    for (final r in engine.sql.select(
      'SELECT n.node_id, n.object_id, o.cid FROM nodes n '
      'JOIN objects o ON o.object_id = n.object_id '
      'WHERE n.kind = 2 AND n.purged = 0 AND o.state = 3 ORDER BY n.node_id',
    ))
      LostFile(
        r['node_id']! as Uint8List,
        r['object_id']! as Uint8List,
        engine.sql.one(
              'SELECT asset_key FROM local_assets WHERE node_id = ? '
              'OR (cid IS NOT NULL AND cid = ?) ORDER BY asset_key LIMIT 1',
              [r['node_id'], r['cid']],
            )?['asset_key']
            as String?,
      ),
  ];

  // ===================================================== SYNC-7.3-c

  /// Downloads and decrypts at least the first and the last segment of
  /// every part of [objectId] and, for files below 50 MB, compares the
  /// `cid` (which needs every byte). Records the check with the current
  /// position. Returns whether it passed.
  Future<bool> verifyForFreeSpace(Uint8List objectId) async {
    final o = engine.sql.one('SELECT * FROM objects WHERE object_id = ?', [
      objectId,
    ]);
    if (o == null || o['state'] != 0) return false;
    final size = o['size']! as int;
    if (o['container'] != null) return _verifyNested(o);
    if (partsOf != null) {
      if (!await _probeByRanges(o, objectId, size)) return false;
      _recordVerified(objectId);
      return true;
    }
    final Uint8List data;
    try {
      data = await downloadObjectWithRawKey(
        crypto: engine.crypto,
        channel: channel,
        fk: o['fk']! as Uint8List,
        objectId: objectId,
        type: ObjectType.fromCode(o['type']! as int),
        size: size,
        msgIds: (cborDecode(o['part_msg_ids']! as Uint8List)! as List)
            .cast<int>(),
        partHashes: (cborDecode(o['part_hashes']! as Uint8List)! as List)
            .cast<Uint8List>(),
      );
    } on MnemosCryptoException {
      return false;
    } on ChannelNotFound {
      return false; // a part is gone
    }
    var cidOk = true;
    final cid = o['cid'] as Uint8List?;
    if (size < freeSpaceCidLimit && cid != null) {
      final got = await contentId(
        engine.crypto,
        engine.keys,
        Stream.value(data),
      );
      cidOk = bytesEqual(got, cid);
    }
    if (!cidOk) return false;
    _recordVerified(objectId);
    return true;
  }

  void _recordVerified(Uint8List objectId, {Uint8List? container}) =>
      engine.sql.exec(
        'INSERT OR REPLACE INTO verified_objects'
        '(object_id, at_msg, cid_ok, container) VALUES (?, ?, 1, ?)',
        [objectId, engine.appliedUpto, container],
      );

  /// SYNC-7.3-c for a file in a container: the whole container is read
  /// from the server (the local copy is dropped first, as in SYNC-7.3-e),
  /// checked against its `part_hash` (CRYPTO-5.3-c) and decrypted; the
  /// nested object opens and has the `cid` of the index. The check is
  /// recorded with the container it was made in.
  Future<bool> _verifyNested(Map<String, Object?> o) async {
    final objectId = o['object_id']! as Uint8List;
    final boxId = o['container']! as Uint8List;
    final box = engine.sql.one('SELECT * FROM objects WHERE object_id = ?', [
      boxId,
    ]);
    if (box == null || box['type'] != 7 || box['state'] != 0) return false;
    final fk = engine.crypto.secureCopy(
      Uint8List.fromList(box['fk']! as Uint8List),
    );
    try {
      final msg =
          (cborDecode(box['part_msg_ids']! as Uint8List)! as List).single
              as int;
      await channel.forgetLocalCopy(msg);
      final plain = await openContainer(
        engine.crypto,
        source: MemoryPartSource([await channel.downloadDocument(msg)]),
        containerObjectId: boxId,
        containerFk: fk,
        containerSize: box['size']! as int,
        partHash:
            (cborDecode(box['part_hashes']! as Uint8List)! as List).single
                as Uint8List,
      );
      ContainerEntry? entry;
      for (final e in plain.entries) {
        if (bytesEqual(e.objectId, objectId)) entry = e;
      }
      if (entry == null ||
          entry.off != o['container_off'] ||
          entry.len != o['container_len'] ||
          entry.size != o['size'] ||
          !bytesEqual(entry.fk, o['fk']! as Uint8List)) {
        return false;
      }
      final file = await openContainerEntry(engine.crypto, plain, entry);
      final cid = o['cid'] as Uint8List?;
      if (entry.size < freeSpaceCidLimit && cid != null) {
        final got = await contentId(
          engine.crypto,
          engine.keys,
          Stream.value(file.data),
        );
        if (!bytesEqual(got, cid)) return false;
      }
    } on MnemosCryptoException {
      return false;
    } on ChannelException {
      // Gone, or the local copy could not be dropped or the container
      // read: not checked.
      return false;
    } finally {
      fk.dispose();
    }
    // The file may have moved while the container was read.
    final now = engine.sql.one(
      'SELECT container, state FROM objects WHERE object_id = ?',
      [objectId],
    );
    final at = now?['container'] as Uint8List?;
    if (now?['state'] != 0 || at == null || !bytesEqual(at, boxId)) {
      return false;
    }
    _recordVerified(objectId, container: boxId);
    return true;
  }

  /// SYNC-7.3-c by range reads: the header of every part, its first and
  /// last segment; below 50 MB the whole content streams into the `cid`.
  Future<bool> _probeByRanges(
    Map<String, Object?> o,
    Uint8List objectId,
    int size,
  ) async {
    final msgIds = (cborDecode(o['part_msg_ids']! as Uint8List)! as List)
        .cast<int>();
    final fk = engine.crypto.secureCopy(
      Uint8List.fromList(o['fk']! as Uint8List),
    );
    ObjectReader? reader;
    try {
      reader = await ObjectReader.open(
        crypto: engine.crypto,
        fk: fk,
        source: partsOf!(msgIds),
        dataLength: size,
        partCount: msgIds.length,
        expectedObjectId: objectId,
        expectedType: ObjectType.fromCode(o['type']! as int),
      );
      final layout = reader.layout;
      for (var p = 0; p < layout.partCount; p++) {
        final first = p * ObjectFormat.chunksPerPart;
        await reader.readChunk(first);
        final last = first + layout.chunksInPart(p) - 1;
        if (last != first) await reader.readChunk(last);
      }
      final cid = o['cid'] as Uint8List?;
      if (size < freeSpaceCidLimit && cid != null) {
        final got = await contentId(
          engine.crypto,
          engine.keys,
          reader.readAll(),
        );
        if (!bytesEqual(got, cid)) return false;
      } else {
        await reader.verifyTail();
      }
      return true;
    } on MnemosCryptoException {
      return false;
    } on ChannelNotFound {
      return false; // a part is gone
    } finally {
      reader?.close();
      fk.dispose();
    }
  }

  /// SYNC-7.3-c: the local original of [objectId] may be deleted: its
  /// `object.add` is confirmed (the object is in the confirmed index),
  /// `state = 0`, no integrity mark, it was verified, and a snapshot made
  /// at or after that check exists in the channel and was opened by this
  /// device (`channel_snapshots.applied_upto`, set when opened). A file in
  /// a container: the container is in `state = 0` without a mark, and the
  /// check was made in the container the file lies in now.
  bool canFreeSpace(Uint8List objectId) {
    final o = engine.sql.one(
      'SELECT state, container FROM objects WHERE object_id = ?',
      [objectId],
    );
    if (o == null || o['state'] != 0) return false;
    final box = o['container'] as Uint8List?;
    if (box != null) {
      final b = engine.sql.one(
        'SELECT state FROM objects WHERE object_id = ?',
        [box],
      );
      if (b == null || b['state'] != 0) return false;
      if (engine.sql.exists(
        'SELECT 1 FROM integrity_marks WHERE object_id = ?',
        [box],
      )) {
        return false;
      }
    }
    if (engine.sql.exists('SELECT 1 FROM integrity_marks WHERE object_id = ?', [
      objectId,
    ])) {
      return false;
    }
    final v = engine.sql.one(
      'SELECT at_msg, container FROM verified_objects '
      'WHERE object_id = ? AND cid_ok = 1',
      [objectId],
    );
    if (v == null) return false;
    final checkedIn = v['container'] as Uint8List?;
    if ((box == null) != (checkedIn == null) ||
        (box != null && !bytesEqual(box, checkedIn!))) {
      return false; // SYNC-7.3-c: checked in another container
    }
    return engine.sql.exists(
      'SELECT 1 FROM channel_snapshots WHERE bad = 0 AND applied_upto >= ?',
      [v['at_msg']],
    );
  }

  // ========================================================= 7.5

  /// «Потеряно или украдено» (7.5): the operation that retires [deviceId].
  /// Ending its Telegram session, the key rotation offer and the mirror
  /// hand-over are steps of the app (stage 2d/2e).
  KnownOp retireOp(Uint8List deviceId) =>
      KnownOp('device.retire', {'device_id': deviceId});
}
