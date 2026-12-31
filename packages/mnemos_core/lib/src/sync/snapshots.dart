/// Snapshots in the channel (INDEX_SYNC_SPEC.md 6.2, 6.4, 7.4-c):
/// when and who creates them, publishing with a checkpoint, keeping the
/// last five, finding and choosing one for a new device, and rebuilding an
/// own snapshot sealed with an old key after a rotation (SYNC-4.1-e).
library;

import 'dart:typed_data';

import 'package:sqlite3/common.dart';

import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../backend/channel_errors.dart';
import '../crypto/errors.dart';
import '../crypto/fk_wrap.dart';
import '../crypto/primitives.dart' show wipe;
import '../format/part_header.dart';
import '../testing/crash_point.dart';
import 'engine.dart';
import 'object_io.dart';
import 'ops.dart';
import 'snapshot_file.dart';

/// SYNC-6.2-a: a snapshot is due after this many operations…
const int snapshotEveryOps = 1000;

/// …or this long (seconds, by message dates) with changes.
const int snapshotEverySeconds = 24 * 3600;

/// Others than the preferred creator wait this long after it is due.
const int snapshotFallbackSeconds = 6 * 3600;

/// SYNC-6.2-b: snapshots kept in the channel.
const int snapshotsKept = 5;

/// A snapshot found in the channel: all its parts.
final class SnapshotCandidate {
  SnapshotCandidate({
    required this.objectId,
    required this.msgIds,
    required this.partHashes,
    required this.size,
    required this.fkWrapped,
  });

  final Uint8List objectId;
  final List<int> msgIds;
  final List<Uint8List> partHashes;
  final int size;
  final Uint8List fkWrapped;

  /// Position of the snapshot in the channel (its last part).
  int get msgId => msgIds.last;

  /// Key version of `fk_wrapped` (its first four bytes).
  int get wrapVersion => ByteReader(fkWrapped).u32();
}

final class SnapshotService {
  SnapshotService({
    required this.engine,
    required this.channel,
    required this.sqlite,
    this.appVersion = '0',
  });

  final SyncEngine engine;
  final StorageChannel channel;
  final CommonSqlite3 sqlite;
  final String appVersion;

  // ========================================================== 6.2: when

  /// SYNC-6.2-a: more than 1000 operations since the last snapshot, or more
  /// than 24 hours (by message dates) with changes.
  bool get isDue {
    final ops = engine.opsSinceSnapshot;
    if (ops > snapshotEveryOps) return true;
    final last = (engine.sql.local('last_snapshot_date') as int?) ?? 0;
    return ops > 0 && engine.lastAppliedDate - last > snapshotEverySeconds;
  }

  /// SYNC-6.2-a: the active device with the smallest `device_id` creates
  /// snapshots when it is on an unmetered network or a PC; the others only
  /// when none appeared for 6 hours after it was due ([dueForSeconds]).
  bool shouldCreate({required bool unmeteredOrPc, required int dueForSeconds}) {
    if (!isDue || !engine.snapshotAllowed) return false;
    final first = engine.sql.one(
      'SELECT device_id FROM devices WHERE retired = 0 ORDER BY device_id '
      'LIMIT 1',
    )?['device_id'];
    final preferred = first is Uint8List && bytesEqual(first, engine.deviceId);
    if (preferred) return unmeteredOrPc;
    return dueForSeconds > snapshotFallbackSeconds;
  }

  // ======================================================= 6.2: publish

  /// Builds, uploads and pins a snapshot of the confirmed state, unpins the
  /// previous one, queues its `checkpoint` and removes snapshots beyond the
  /// last five (SYNC-6.1-a, 6.2-b). Returns the uploaded object.
  Future<UploadedObject> publish() async {
    final upto = engine.appliedUpto;
    final hash = engine.stateHash();
    final gz = engine.buildSnapshot(sqlite, appVersion: appVersion);
    final up = await uploadObject(
      crypto: engine.crypto,
      keys: engine.keys,
      channel: channel,
      type: ObjectType.indexSnapshot,
      data: gz,
      mime: 'application/octet-stream',
      mtimeMs: engine.lastAppliedDate * 1000,
    );
    wipe(up.fk);
    final previous = await _pinnedSnapshots();
    await channel.setPinned(up.parts.first.msgId, pinned: true);
    for (final (id, object) in previous) {
      if (!_keepPinned(id, object)) await channel.setPinned(id, pinned: false);
    }
    await _repinCompactionSnapshot(previous);
    // SYNC-4.1-e, item 4: as sealed; the key may have changed meanwhile.
    final sealed = up.parts
        .map((p) => p.keyVersion)
        .reduce((x, y) => x < y ? x : y);
    _rememberOwn(up, sealed, upto);
    engine.enqueue([
      KnownOp('checkpoint', {
        'upto_msg': upto,
        'rules_version': engine.rulesVersion,
        'state_hash': hash,
      }),
    ], nowMs: 0);
    engine.noteSnapshotMade();
    return up;
  }

  void _rememberOwn(UploadedObject up, int wrapVersion, int upto) {
    final list = _ownSnapshots();
    list.add([
      up.objectId,
      up.parts.map((p) => p.msgId).toList(),
      wrapVersion,
      upto, // SYNC-7.4-b: the position this device built it at
    ]);
    engine.sql.setLocal('own_snapshots', list);
  }

  List<List<Object?>> _ownSnapshots() => [
    for (final e in (engine.sql.local('own_snapshots') as List?) ?? const [])
      (e as List).cast<Object?>(),
  ];

  /// Pinned snapshot messages with the object id their caption names.
  Future<List<(int, Uint8List)>> _pinnedSnapshots() async {
    final out = <(int, Uint8List)>[];
    final pinned = await channel.pinnedMessages();
    for (var i = 0; i < pinned.length; i += StorageChannel.batch) {
      final page = await channel.getMessages(
        pinned.sublist(
          i,
          i + StorageChannel.batch < pinned.length
              ? i + StorageChannel.batch
              : pinned.length,
        ),
      );
      for (final e in page.nonNulls) {
        final c = openPartCaption(
          crypto: engine.crypto,
          keys: engine.keys,
          entry: e,
        );
        if (c != null && c.caption.type == ObjectType.indexSnapshot) {
          out.add((e.id, c.caption.objectId));
        }
      }
    }
    return out;
  }

  /// The snapshot S of the last `history.compact`, when this device knows
  /// its object id (INDEX_SYNC_SPEC.md 7.4).
  /// Null when this device did not apply the winning `history.compact`
  /// itself (joined or rebuilt after it): then S is unknown here and no
  /// snapshot older than the compaction is deleted.
  Uint8List? get compactionSnapshot {
    final v = engine.sql.local('compact_snapshot') as List?;
    if (v == null) return null;
    final at = engine.sql.meta('history_compact_msg') as int?;
    return v[0] == at ? v[1] as Uint8List : null;
  }

  /// The position (`applied_upto_msg`) of a snapshot this device built or
  /// opened and checked itself; null when unknown (SYNC-7.4-b).
  int? knownPosition(Uint8List objectId) {
    for (final e in _ownSnapshots()) {
      if (e.length > 3 && bytesEqual(e[0]! as Uint8List, objectId)) {
        return e[3] as int?;
      }
    }
    final r = engine.sql.one(
      'SELECT applied_upto FROM channel_snapshots '
      'WHERE object_id = ? AND bad = 0 AND applied_upto IS NOT NULL',
      [objectId],
    );
    return r?['applied_upto'] as int?;
  }

  /// SYNC-7.4-e: S stays pinned, known by the caption of the pinned
  /// message. A device that does not know S, or knows its object id but
  /// not its message, keeps every pinned snapshot older than the last
  /// `history.compact` (S is among them: it is published before it).
  bool _keepPinned(int msgId, Uint8List objectId) {
    final s = compactionSnapshot;
    if (s != null && bytesEqual(s, objectId)) return true;
    final at = engine.sql.meta('history_compact_msg') as int?;
    if (at == null) return false;
    final messageKnown =
        s != null &&
        engine.sql.exists(
          'SELECT 1 FROM channel_snapshots WHERE object_id = ?',
          [s],
        );
    return !messageKnown && msgId < at;
  }

  /// SYNC-7.4-e: S unpinned by a device that did not know the compaction
  /// yet is pinned again by a device that knows S and its message.
  Future<void> _repinCompactionSnapshot(List<(int, Uint8List)> pinned) async {
    final s = compactionSnapshot;
    if (s == null) return;
    if (pinned.any((p) => bytesEqual(p.$2, s))) return;
    final r = engine.sql.one(
      'SELECT msg_id FROM channel_snapshots WHERE object_id = ? '
      'AND part_index = 0',
      [s],
    );
    if (r != null) await channel.setPinned(r['msg_id']! as int, pinned: true);
  }

  /// Step 5 of 7.4 (SYNC-7.4-b, SYNC-7.4-e): S is found in the channel,
  /// downloaded, opened and checked at [upto], and pinned again if it is
  /// not. False when S is gone or does not open: nothing may be deleted.
  Future<bool> confirmCompactionSnapshot(int upto) async {
    final s = compactionSnapshot;
    if (s == null) return false;
    final c = (await findSnapshots(scanAll: true))
        .where((c) => bytesEqual(c.objectId, s))
        .firstOrNull;
    if (c == null) return false;
    try {
      final snap = await open(c);
      final at = snap.info.appliedUpto;
      snap.close();
      if (at != upto) return false;
    } on SnapshotRejected {
      return false;
    } on MnemosCryptoException {
      return false;
    }
    if (!(await channel.pinnedMessages()).contains(c.msgIds.first)) {
      await channel.setPinned(c.msgIds.first, pinned: true);
    }
    return true;
  }

  /// SYNC-6.2-b: keeps the 5 newest snapshots (by message number) and S of
  /// the last compaction; deletes the rest. A snapshot older than the last
  /// `history.compact` is kept when this device cannot tell whether it is S.
  Future<int> enforceRetention() async {
    final rows = engine.sql.select(
      'SELECT object_id, max(msg_id) AS m FROM channel_snapshots '
      'GROUP BY object_id ORDER BY m DESC',
    );
    final s = compactionSnapshot;
    final compactMsg = (engine.sql.meta('history_compact_msg') as int?) ?? 0;
    // SYNC-7.4-b: S of an own history.compact not sent yet is not ours to
    // delete (this device started the compaction).
    final ownS = [
      for (final o in engine.pendingOps())
        if (o.type == 'history.compact') o.id('snapshot_object'),
    ];
    var kept = 0;
    final delete = <int>[];
    for (final r in rows) {
      final id = r['object_id']! as Uint8List;
      final isS = s != null && bytesEqual(s, id);
      if (isS || ownS.any((o) => bytesEqual(o, id))) continue;
      if (kept < snapshotsKept) {
        kept++;
        continue;
      }
      if (s == null && (r['m']! as int) < compactMsg) continue;
      for (final p in engine.sql.select(
        'SELECT msg_id FROM channel_snapshots WHERE object_id = ?',
        [id],
      )) {
        delete.add(p['msg_id']! as int);
      }
    }
    for (var i = 0; i < delete.length; i += StorageChannel.batch) {
      final batch = delete.sublist(
        i,
        i + StorageChannel.batch < delete.length
            ? i + StorageChannel.batch
            : delete.length,
      );
      await channel.deleteMessages(batch);
      // Forgotten only once gone: an interrupted run finds them again.
      for (final m in batch) {
        engine.sql.exec('DELETE FROM channel_snapshots WHERE msg_id = ?', [m]);
      }
    }
    return delete.length;
  }

  // ============================================== SYNC-4.1-e, point 4

  /// Own snapshots that lie after the last winning rotation but were sealed
  /// with an older key: readers reject them (CRYPTO-4.5-e). Never the one
  /// of the last `history.compact`: the journal before it may be gone.
  List<List<int>> ownSnapshotsToRebuild() {
    final from = engine.afterRotation;
    final compacted = compactionSnapshot;
    final current = engine.keyVersion;
    return [
      for (final e in _ownSnapshots())
        if ((e[2]! as int) < current &&
            !(compacted != null && bytesEqual(e[0]! as Uint8List, compacted)) &&
            (e[1]! as List).cast<int>().any((m) => m > from))
          (e[1]! as List).cast<int>(),
    ];
  }

  /// Deletes own rejected snapshots and publishes a new one. Interrupted
  /// before the end, it is done again as a whole.
  Future<bool> rebuildAfterRotation() async {
    final stale = ownSnapshotsToRebuild();
    if (stale.isEmpty || engine.writesBlocked || !engine.snapshotAllowed) {
      return false;
    }
    // The new one would be rejected as well.
    if (engine.keys.currentVersion != engine.keyVersion) return false;
    for (final msgs in stale) {
      await channel.deleteMessages(msgs);
    }
    crashPoint('snapshot.rebuild.deleted');
    await publish();
    crashPoint('snapshot.rebuild.published');
    final keep = [
      for (final e in _ownSnapshots())
        if (!stale.any((s) => s.first == ((e[1]! as List).cast<int>()).first))
          e,
    ];
    engine.sql.setLocal('own_snapshots', keep);
    return true;
  }

  // ======================================================== 6.4: choose

  /// Snapshots in the channel, newest first (SYNC-6.4-a): the pinned ones,
  /// or all of them with [scanAll]. Only complete snapshots are returned.
  Future<List<SnapshotCandidate>> findSnapshots({bool scanAll = false}) async {
    final found = <String, Map<int, FoundCaption>>{};
    void take(ChannelEntry e) {
      final c = openPartCaption(
        crypto: engine.crypto,
        keys: engine.keys,
        entry: e,
        minKeyVersion: engine.minKeyVersionAt(e.id),
      );
      if (c == null || c.caption.type != ObjectType.indexSnapshot) return;
      found.putIfAbsent(
        hexOf(c.caption.objectId),
        () => {},
      )[c.caption.partIndex] = c;
    }

    if (scanAll) {
      await for (final e in readWholeChannel(channel)) {
        take(e);
      }
    } else {
      final pinned = await channel.pinnedMessages();
      final entries = await channel.getMessages(pinned);
      for (final e in entries.nonNulls) {
        take(e);
      }
      // Parts after the first one of a pinned snapshot are not pinned.
      for (final parts in found.values.toList()) {
        final first = parts.values.first;
        final count = first.caption.partCount;
        if (parts.length == count) continue;
        final more = await channel.history(
          afterId: first.msgId,
          limit: StorageChannel.batch,
        );
        for (final e in more) {
          take(e);
        }
      }
    }
    final out = <SnapshotCandidate>[];
    for (final parts in found.values) {
      final any = parts.values.first.caption;
      if (parts.length != any.partCount) continue;
      final ordered = [for (var i = 0; i < any.partCount; i++) parts[i]];
      if (ordered.any((p) => p == null)) continue;
      out.add(
        SnapshotCandidate(
          objectId: any.objectId,
          msgIds: [for (final p in ordered) p!.msgId],
          partHashes: [for (final p in ordered) p!.caption.partHash],
          size: any.size,
          fkWrapped: any.fkWrapped!,
        ),
      );
    }
    out.sort((a, b) => b.msgId.compareTo(a.msgId));
    return out;
  }

  /// Downloads, decrypts and checks a candidate (SYNC-6.1-b, 6.4-a).
  /// Throws [SnapshotRejected] or [MnemosCryptoException].
  Future<OpenedSnapshot> open(SnapshotCandidate c) async {
    final fk = unwrapObjectKey(
      crypto: engine.crypto,
      keys: engine.keys,
      type: ObjectType.indexSnapshot,
      objectId: c.objectId,
      fkWrapped: c.fkWrapped,
      minKeyVersion: engine.minKeyVersionAt(c.msgId),
    );
    final Uint8List gz;
    try {
      gz = await downloadObject(
        crypto: engine.crypto,
        channel: channel,
        fk: fk,
        objectId: c.objectId,
        type: ObjectType.indexSnapshot,
        size: c.size,
        msgIds: c.msgIds,
        partHashes: c.partHashes,
      );
    } finally {
      fk.dispose();
    }
    final snap = openSnapshotFile(
      sqlite: sqlite,
      crypto: engine.crypto,
      gz: gz,
    );
    if (snap.info.keyVersion > c.wrapVersion) {
      snap.close();
      throw const SnapshotRejected('state key version above its wrapping');
    }
    // Opened and checked by this device (SYNC-7.3-c).
    engine.sql.exec(
      'UPDATE channel_snapshots SET applied_upto = ? WHERE object_id = ?',
      [snap.info.appliedUpto, c.objectId],
    );
    return snap;
  }

  /// Downloads and checks the newest snapshot again without loading it
  /// (SYNC-7.3-c, 7.4-a). Returns it with its info, or null.
  Future<(SnapshotCandidate, SnapshotInfo)?> confirmLatest() async {
    for (final c in await findSnapshots(scanAll: true)) {
      try {
        final snap = await open(c);
        final info = snap.info;
        snap.close();
        return (c, info);
      } on SnapshotRejected {
        _markBad(c.objectId);
      } on MnemosCryptoException {
        _markBad(c.objectId);
      }
    }
    return null;
  }

  /// SYNC-6.4-a: loads the newest usable snapshot that was not rejected
  /// before. Returns its candidate, or null when none can be used (the
  /// device then applies the journal from the start of history,
  /// SYNC-6.5-a). A device behind the last compaction loads S here too
  /// (SYNC-7.4-c). [byContent]: message ids are stand-ins (an emergency
  /// mirror map), so every snapshot is opened to tell the newest; a read
  /// error of any of them is thrown, no other one stands in (SYNC-12.2-b).
  Future<SnapshotCandidate?> loadBest({
    bool scanAll = true,
    bool byContent = false,
  }) async {
    var candidates = await findSnapshots(scanAll: scanAll);
    if (byContent) candidates = await _newestByContent(candidates);
    final bad = _bad();
    for (final c in candidates) {
      if (bad.contains(hexOf(c.objectId))) continue;
      final snap = await _openUsable(c);
      if (snap == null) continue;
      // SYNC-12.6-a: an authentic snapshot tells the epoch of the channel
      // even if it is not the one loaded (newest first: S' of a switch is
      // seen before the old copies, and a later rejection keeps the epoch).
      engine.noteKnownEpoch(snap.info.channelEpoch);
      if (snap.info.channelEpoch < engine.knownEpoch) {
        // A copy of an older epoch (a mirror that became the main channel
        // holds the old snapshots too).
        snap.close();
        _markBad(c.objectId);
        continue;
      }
      try {
        engine.loadSnapshot(snap);
        engine.sql.setLocal('loaded_snapshot', c.objectId);
      } finally {
        snap.close();
      }
      return c;
    }
    return null;
  }

  /// [open], or null for a snapshot that cannot be used: it is marked bad.
  Future<OpenedSnapshot?> _openUsable(SnapshotCandidate c) async {
    try {
      return await open(c);
    } on SnapshotRejected {
      _markBad(c.objectId);
    } on MnemosCryptoException {
      _markBad(c.objectId);
    } on ChannelNotFound {
      // A part was deleted (outside Mnemos, or by a compaction since the
      // list was made): not usable, try the next one.
      _markBad(c.objectId);
    }
    return null;
  }

  /// SYNC-12.2-b: the usable ones of [all], by epoch, then by the last
  /// record they hold, the newest first.
  Future<List<SnapshotCandidate>> _newestByContent(
    List<SnapshotCandidate> all,
  ) async {
    final found = <(SnapshotCandidate, SnapshotInfo)>[];
    for (final c in all) {
      final snap = await _openUsable(c);
      if (snap == null) continue;
      found.add((c, snap.info));
      snap.close();
    }
    found.sort((a, b) {
      final epoch = b.$2.channelEpoch.compareTo(a.$2.channelEpoch);
      return epoch != 0 ? epoch : b.$2.appliedUpto.compareTo(a.$2.appliedUpto);
    });
    return [for (final f in found) f.$1];
  }

  /// SYNC-6.4-a: the loaded snapshot disagreed with a checkpoint. It is
  /// marked bad and the synchronised state is dropped; call [loadBest]
  /// again (or apply the journal from the start).
  void rejectLoaded() {
    final id = engine.sql.local('loaded_snapshot') as Uint8List?;
    if (id != null) _markBad(id);
    dropLoaded();
  }

  /// Drops the synchronised state; the loaded snapshot may be tried again.
  void dropLoaded() {
    engine.sql.setLocal('loaded_snapshot', null);
    engine.resetForRebuild();
  }

  Set<String> _bad() => {
    for (final e in (engine.sql.local('bad_snapshots') as List?) ?? const [])
      e as String,
  };

  void _markBad(Uint8List id) {
    engine.sql.exec(
      'UPDATE channel_snapshots SET bad = 1 WHERE object_id = ?',
      [id],
    );
    final s = _bad()..add(hexOf(id));
    engine.sql.setLocal('bad_snapshots', s.toList()..sort());
  }
}
