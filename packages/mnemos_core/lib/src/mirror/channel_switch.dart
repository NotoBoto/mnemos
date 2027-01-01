/// Restoring from a mirror and moving the storage to a new channel
/// (INDEX_SYNC_SPEC.md 12.6): the state is rebuilt from the mirror through
/// its map (old epoch, original ids and dates), positions are translated to
/// the new channel, and the new epoch begins with `keys.bin`, the notice,
/// snapshot S' and one record `[checkpoint, channel.switch,
/// history.compact]` (SYNC-12.6-d).
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:sqlite3/common.dart';

import '../backend/channel_backend.dart';
import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../crypto/keys_selection.dart' show keysFileHash;
import '../crypto/primitives.dart';
import '../db/sql.dart';
import '../format/cbor.dart';
import '../format/part_header.dart';
import '../host/storage_setup.dart';
import '../sync/engine.dart';
import '../sync/journal_record.dart';
import '../sync/object_io.dart';
import '../sync/ops.dart';
import '../sync/relocation.dart' show resetUploadsForNewChannel;
import '../sync/snapshots.dart';
import 'documents_only_channel.dart';
import 'mirror_map.dart';
import 'mirror_store.dart';
import 'mirror_view.dart';

/// The restore could not be done (the user sees why).
final class MirrorRestoreFailed implements Exception {
  const MirrorRestoreFailed(this.reason);
  final String reason;
  @override
  String toString() => 'MirrorRestoreFailed: $reason';
}

/// SYNC-12.6-c: the old main account is still an administrator of the
/// mirror channel that is to become the main channel.
final class OldAdminNotRemoved implements Exception {
  const OldAdminNotRemoved();
  @override
  String toString() =>
      'OldAdminNotRemoved: remove the old account from the administrators '
      'of the mirror channel first';
}

/// Loads journal blocks from the mirror by object and part number, so they
/// are found on the emergency path too, where ids are stand-ins.
JournalBlockLoader mirrorBlockLoader(
  CryptoPrimitives crypto,
  MirrorView view,
) =>
    (JournalBlockRef ref) => downloadObjectWithRawKey(
      crypto: crypto,
      channel: _PartsByIndex(view, hexOf(ref.objectId)),
      fk: ref.fk,
      objectId: ref.objectId,
      type: ObjectType.journalBlock,
      size: ref.size,
      msgIds: [for (var i = 0; i < ref.partMsgIds.length; i++) i],
      partHashes: ref.partHashes,
    );

/// The journal of the mirror does not reach back to any usable snapshot in it
/// (SYNC-12.2-c): the restored state would be older than the mirror or have a
/// hole.
final class MirrorHistoryMissing implements Exception {
  const MirrorHistoryMissing();
  @override
  String toString() =>
      'MirrorHistoryMissing: the mirror lacks a part of the journal, and no '
      'usable snapshot in it holds that part';
}

/// Result of step 1.
final class RestoredState {
  const RestoredState({
    required this.snapshot,
    required this.emergency,
    required this.approximate,
    required this.appliedUpto,
    required this.newerKeyMissing,
    required this.recordsMissing,
  });

  /// The snapshot the state started from, if any.
  final SnapshotCandidate? snapshot;

  /// The map was damaged: accepted with a warning (SYNC-12.2-b).
  final bool emergency;

  /// The dates were lost too (SYNC-12.2-d): they are stand-ins, checkpoints
  /// were not compared, and what was purged by the term may be back.
  final bool approximate;

  /// Last applied message of the old epoch (`from_upto_msg`).
  final int appliedUpto;

  /// SYNC-12.2-c: the mirror holds messages of a key version not held here.
  final bool newerKeyMissing;

  /// SYNC-12.2-c: a journal record is missing or damaged, or the copying was
  /// cut off by a key change.
  final bool recordsMissing;

  /// The user is warned that the state may not be the last one, and confirms
  /// before [ChannelSwitch.run].
  bool get mayBeOlder => newerKeyMissing || recordsMissing;
}

/// Step 1 of 12.6: connects [engine] (a fresh database whose
/// `blockLoader` is [mirrorBlockLoader]) to the mirror like a new device
/// (6.4) — the newest usable snapshot, then the journal after it; a
/// snapshot that disagrees with a checkpoint is rejected and the next one
/// tried. If the journal does not reach back to the snapshot or lacks a
/// record (SYNC-12.2-c), the newest snapshot by content is taken; if records
/// are missing after that one too, checkpoints are not compared, purges by
/// the trash term delete nothing and the result says so. On an emergency map without dates (SYNC-12.2-d) the
/// journal is applied from the first copy without checkpoints; duplicates of
/// the snapshot fall out by `seen_ops`.
Future<RestoredState> restoreFromMirror({
  required SyncEngine engine,
  required MirrorView view,
  required CommonSqlite3 sqlite,
}) async {
  final snapshots = SnapshotService(
    engine: engine,
    channel: view,
    sqlite: sqlite,
  );
  var byContent = view.contents.emergency;
  var compare = true;
  var older = false;
  while (true) {
    final emergency = view.contents.emergency;
    final c = await snapshots.loadBest(scanAll: true, byContent: byContent);
    if (view.contents.undated?.any(engine.mayApply) ?? false) {
      view.useStandInDates();
      engine.forgetChannelPositions();
      snapshots.dropLoaded();
      continue;
    }
    final loadedUpto = engine.appliedUpto;
    view.contents.approximate
        ? engine.rewindForEmergency()
        : engine.watchForGap(compare: compare);
    final stop = await _pullAll(engine, view);
    if (engine.needsPassword && view.useShorterMap()) {
      older = true;
      byContent = false;
      engine.forgetChannelPositions();
      snapshots.dropLoaded();
      continue;
    }
    if (stop != null && stop.reason != StopReason.hashMismatch) {
      throw MirrorRestoreFailed('${stop.reason.name}: ${stop.detail}');
    }
    final missing =
        view.lostJournal(engine.channelEpoch, loadedUpto) ||
        engine.recordsMissing(view.journalAfter(loadedUpto));
    if (stop == null) {
      final hole =
          engine.historyGap(c?.objectId, loadedUpto) ||
          // Every storage has a record: device.register.
          (c == null && engine.seenOps.isEmpty);
      // Not before the journal was applied once more with nothing purged by
      // the term (SYNC-12.2-c).
      final settled =
          !(missing || older) || view.contents.approximate || !compare;
      if (!hole && settled) {
        if (older || missing || !compare) engine.restartBinTermOnSwitch();
        return RestoredState(
          snapshot: c,
          emergency: emergency,
          approximate: view.contents.approximate,
          appliedUpto: engine.appliedUpto,
          newerKeyMissing: engine.newerKeyMissing,
          recordsMissing: older || missing || !compare,
        );
      }
      if (hole && byContent) throw const MirrorHistoryMissing();
    } else if (!missing && !emergency) {
      if (c == null) throw MirrorRestoreFailed('state_hash mismatch');
      snapshots.rejectLoaded();
      continue;
    }
    // By message ids an older position may come first (SYNC-7.4-b).
    if (byContent) {
      compare = false;
    } else {
      byContent = true;
    }
    snapshots.dropLoaded();
  }
}

Future<Stopped?> _pullAll(SyncEngine engine, StorageChannel channel) async {
  while (true) {
    final page = await channel.history(afterId: engine.appliedUpto);
    if (page.isEmpty) return null;
    for (final e in page) {
      final r = await engine.ingest(ChannelMessage.of(e));
      if (r is Stopped) return r;
    }
  }
}

/// Result of the switch.
final class SwitchResult {
  const SwitchResult({
    required this.epoch,
    required this.snapshotObject,
    required this.outsideMirror,
    required this.uploadedParts,
  });

  final int epoch;
  final Uint8List snapshotObject;

  /// Objects without all parts in the mirror (SYNC-12.1-d), or with a damaged
  /// one (SYNC-12.2-c): `state = 4`.
  final int outsideMirror;

  /// Parts uploaded into the new channel (a mirror on disk).
  final int uploadedParts;
}

/// Steps 2–5 of 12.6 for [engine] restored by [restoreFromMirror].
final class ChannelSwitch {
  ChannelSwitch({
    required this.engine,
    required this.view,
    required this.sqlite,
    required this.newChannel,
    required this.newChannelRef,
    required this.keysBin,
    required this.fromMirrorChannel,
    this.oldAdminRemoved = false,
    this.oldAccountAvailable = false,
    this.appVersion = '0',
    this.nowMs = _zero,
  });

  final SyncEngine engine;
  final MirrorView view;
  final CommonSqlite3 sqlite;

  /// The channel of the new epoch: the mirror channel itself (second
  /// account) or an empty channel (restore from a mirror on disk).
  final ChannelBackend newChannel;
  final Object newChannelRef;

  /// The legitimate `keys.bin` (its hash is `meta.keys_hash`).
  final Uint8List keysBin;

  /// The new channel is the mirror channel of a second account.
  final bool fromMirrorChannel;

  /// SYNC-12.6-c: whoever removed the old account from the administrators
  /// of the mirror channel checked it (`getChatMember`).
  final bool oldAdminRemoved;

  /// The old account still works: shares can be revoked for real before
  /// the move (`SHARING_SPEC.md`), so they are not marked lost.
  final bool oldAccountAvailable;
  final String appVersion;
  final int Function() nowMs;

  static int _zero() => 0;

  Sql get _sql => engine.sql;

  Future<SwitchResult> run() async {
    // SYNC-12.6-c: nothing is written before the old account is removed.
    if (fromMirrorChannel && !oldAdminRemoved) throw const OldAdminNotRemoved();
    if (engine.readOnly || engine.needsPassword) {
      throw const MirrorRestoreFailed('the restored state is not usable');
    }
    // The keys.bin published in the new channel is the one the restored
    // state announces (keys.update / keys.rotate), when it announces one.
    final announced = _sql.meta('keys_hash') as Uint8List?;
    if (announced != null &&
        !bytesEqual(announced, keysFileHash(engine.crypto, keysBin))) {
      throw const MirrorRestoreFailed('keys.bin is not the announced one');
    }
    final fromUpto = engine.appliedUpto;
    final epoch = engine.channelEpoch + 1;

    // A restore from disk into a new channel resumes an interrupted run:
    // its keys.bin, notice and uploaded parts are found and kept.
    final earlier = <String, ChannelEntry>{};
    int? keysId, noticeId;
    var epochDate = 0;
    if (!fromMirrorChannel) {
      await for (final e in readWholeChannel(newChannel)) {
        if (e.fileName == keysFileName) {
          // Own keys.bin by its bytes (SYNC-13-a, review B6): a keys.bin of
          // another storage or attempt is not ours.
          if (keysId == null &&
              await newChannel.documentSize(e.id) == keysBin.length &&
              bytesEqual(await newChannel.downloadDocument(e.id), keysBin)) {
            keysId = e.id;
            epochDate = e.date;
          }
        } else if (e.text == storageNotice && keysId != null) {
          noticeId ??= e.id;
        } else if (e.fileName != null && e.caption != null) {
          earlier['${e.fileName}\n${e.caption}'] = e;
        }
      }
      if (noticeId == null) keysId = null;
    }

    // ---- step 4, first: keys.bin and the notice, pinned ----------------
    if (keysId == null || noticeId == null) {
      final keys = await newChannel.sendDocumentMessage(keysFileName, keysBin);
      await newChannel.setPinned(keys.id, pinned: true);
      final notice = await newChannel.sendText(storageNotice);
      await newChannel.setPinned(notice.id, pinned: true);
      keysId = keys.id;
      epochDate = keys.date;
      noticeId = notice.id;
    }
    final int epochStart = keysId;
    final int noticeAt = noticeId;

    // ---- parts in the new channel (SYNC-12.6-b) ------------------------
    final (translation, uploaded) = await _partsInNewChannel(earlier);

    // ---- step 2: translate into the new numbering ----------------------
    var outside = 0;
    engine.transaction(() {
      engine.restartBinTerm(epochDate);
      outside = _translate(translation, epochStart, noticeAt, epoch);
    });

    // ---- step 4: S', then [checkpoint, channel.switch, history.compact] -
    final snapshots = SnapshotService(
      engine: engine,
      channel: newChannel,
      sqlite: sqlite,
      appVersion: appVersion,
    );
    final hash = engine.stateHash();
    final s = await snapshots.publish(); // pins S', queues the checkpoint
    engine.enqueue([
      KnownOp('channel.switch', {
        'epoch': epoch,
        'storage_id': engine.storageId,
        'from_upto_msg': fromUpto,
        'snapshot_object': s.objectId,
        'state_hash': hash,
      }),
      KnownOp('history.compact', {
        'snapshot_object': s.objectId,
        'upto_msg': noticeAt,
        'state_hash': hash,
      }),
    ], nowMs: nowMs());
    final out = engine.nextOutgoing(caughtUp: true, nowMs: nowMs());
    if (out == null || out.text == null) {
      throw const MirrorRestoreFailed('the switch record was not built');
    }
    final sent = await newChannel.sendText(out.text!);
    engine.onSendSucceeded(out.seq, sent.id);
    // The own record arrives like any other: confirmed by applying it.
    final stop = await _pullAll(engine, newChannel);
    if (stop != null) {
      throw MirrorRestoreFailed('${stop.reason.name}: ${stop.detail}');
    }
    return SwitchResult(
      epoch: epoch,
      snapshotObject: s.objectId,
      outsideMirror: outside,
      uploadedParts: uploaded,
    );
  }

  /// `(object hex, part) → msg_id` in the new channel: the copies in the
  /// mirror channel, or parts uploaded from the mirror on disk.
  Future<(Map<String, int>, int)> _partsInNewChannel(
    Map<String, ChannelEntry> earlier,
  ) async {
    final out = <String, int>{};
    var uploaded = 0;
    for (final r in _sql.select(
      // SYNC-12.6-b: containers too (type 7); a file in a container has
      // no parts of its own (empty `part_msg_ids`).
      'SELECT object_id, part_msg_ids, part_hashes FROM objects WHERE type IN '
      '(1, 3, 6, 7) AND state IN (0, 1, 2) ORDER BY object_id',
    )) {
      final hex = hexOf(r['object_id']! as Uint8List);
      final count =
          (cborDecode(r['part_msg_ids']! as Uint8List)! as List).length;
      final hashes = cborDecode(r['part_hashes']! as Uint8List)! as List;
      for (var i = 0; i < count; i++) {
        final copy = view.partCopy(hex, i);
        if (copy == null) continue;
        final loc = copy.loc;
        if (fromMirrorChannel) {
          if (loc is int) out['$hex.$i'] = loc;
          continue;
        }
        final caption = copy.caption;
        if (caption == null) continue;
        final hash = hashes[i]! as Uint8List;
        final length = await view.store.length(loc);
        final done = earlier['${copy.fileName}\n$caption'];
        if (done != null && await _isPart(done.id, length, loc, hash)) {
          out['$hex.$i'] = done.id;
          continue;
        }
        final SentMessage sent;
        try {
          sent = await newChannel.sendPart(
            copy.fileName!,
            length,
            _checked(view.store.stream(loc), hash),
            caption: () async => caption,
          );
        } on _DamagedPart {
          continue; // nothing was sent
        }
        out['$hex.$i'] = sent.id;
        uploaded++;
      }
    }
    return (out, uploaded);
  }

  /// SYNC-12.2-c: whether document [id] an earlier run uploaded is the part
  /// with [hash]. No upload with another hash ever ends ([_checked]), so the
  /// size of a good copy at [loc] is enough; else it is read itself.
  Future<bool> _isPart(int id, int length, Object loc, Uint8List hash) async =>
      (await newChannel.documentSize(id) == length &&
          await _hasHash(view.store.stream(loc), hash)) ||
      await _hasHash(ChannelMirrorStore(mirror: newChannel).stream(id), hash);

  Future<bool> _hasHash(Stream<List<int>> bytes, Uint8List hash) async =>
      bytesEqual(await engine.crypto.blake2bStream(bytes), hash);

  /// [bytes], ending with [_DamagedPart] if they do not have [hash]
  /// (CRYPTO-5.3-c): the upload that reads them then fails too.
  Stream<List<int>> _checked(Stream<List<int>> bytes, Uint8List hash) async* {
    final copy = StreamController<List<int>>();
    final digest = engine.crypto.blake2bStream(copy.stream);
    try {
      await for (final chunk in bytes) {
        copy.add(chunk);
        yield chunk;
      }
    } finally {
      unawaited(copy.close());
    }
    if (!bytesEqual(await digest, hash)) throw const _DamagedPart();
  }

  int _translate(
    Map<String, int> parts,
    int epochStart,
    int noticeId,
    int epoch,
  ) {
    // Journal records of the old epoch that lie in the new channel (a
    // mirror channel): their copies keep the positions.
    final records = <int, int>{
      if (fromMirrorChannel)
        for (final e in view.entries)
          if (e.kind == MirrorKind.journal &&
              e.loc is int &&
              !view.contents.emergency)
            e.id: e.loc as int,
    };
    int pos(int? old) => records[old] ?? epochStart;

    var outside = 0;
    for (final r in _sql.select(
      'SELECT object_id, part_msg_ids, state FROM objects WHERE type IN '
      '(1, 3, 6, 7)',
    )) {
      final id = r['object_id']! as Uint8List;
      final hex = hexOf(id);
      final old = (cborDecode(r['part_msg_ids']! as Uint8List)! as List);
      final collected = r['state'] == 3;
      // A collected object has no parts anywhere: zeros, so nothing in the
      // new channel is ever deleted for it (SYNC-10-c).
      final ids = [
        for (var i = 0; i < old.length; i++)
          collected ? 0 : parts['$hex.$i'] ?? 0,
      ];
      if (collected) {
        _sql.exec('UPDATE objects SET part_msg_ids = ? WHERE object_id = ?', [
          cborEncode(ids),
          id,
        ]);
        continue;
      }
      final missing = ids.contains(0);
      if (missing) outside++;
      _sql.exec(
        'UPDATE objects SET part_msg_ids = ?, state = ? WHERE object_id = ?',
        [cborEncode(ids), missing ? 4 : r['state'], id],
      );
    }
    // SYNC-12.6-b: a file in a container has no parts of its own, so the
    // rule above leaves it as it was; it gets `state = 4` exactly when its
    // container did.
    final nested =
        _sql.one(
              'SELECT count(*) AS n FROM objects WHERE state IN (0, 1, 2) AND '
              'container IN (SELECT object_id FROM objects WHERE type = 7 AND '
              'state = 4)',
            )!['n']!
            as int;
    outside += nested;
    _sql.exec(
      'UPDATE objects SET state = 4 WHERE state IN (0, 1, 2) AND container '
      'IN (SELECT object_id FROM objects WHERE type = 7 AND state = 4)',
    );
    for (final r in _sql.select(
      'SELECT object_id, unref_since_msg FROM objects WHERE unref_since_msg '
      'IS NOT NULL',
    )) {
      _sql.exec('UPDATE objects SET unref_since_msg = ? WHERE object_id = ?', [
        pos(r['unref_since_msg'] as int?),
        r['object_id'],
      ]);
    }
    for (final r in _sql.select(
      'SELECT node_id, object_id, detected_at FROM conflicts',
    )) {
      _sql.exec(
        'UPDATE conflicts SET detected_at = ? WHERE node_id = ? AND '
        'object_id = ?',
        [pos(r['detected_at'] as int?), r['node_id'], r['object_id']],
      );
    }
    for (final r in _sql.select(
      'SELECT mirror_id, seen_upto_msg FROM mirrors',
    )) {
      final seen = r['seen_upto_msg'] as int?;
      _sql.exec(
        'UPDATE mirrors SET enabled = 0, seen_upto_msg = ? WHERE mirror_id = ?',
        [seen == null ? null : pos(seen), r['mirror_id']],
      );
    }
    _sql.exec('UPDATE devices SET last_seen_msg = NULL, last_seen_at = NULL');
    if (!oldAccountAvailable) {
      _sql.exec('UPDATE shares SET lost = 1 WHERE revoked_at IS NULL');
    }
    final start = _sql.meta('history_start_msg') as int?;
    if (start != null) _sql.setMeta('history_start_msg', pos(start));
    _sql.exec("DELETE FROM meta WHERE key = 'history_compact_msg'");
    _sql.setMeta('channel_epoch', epoch);
    _sql.setMeta('applied_upto_msg', noticeId);

    // Local facts about the old channel mean nothing in the new one.
    engine.forgetChannelPositions();
    // SYNC-12.6-e: unfinished uploads start over; a container task keeps
    // only its files (its message is in the old channel).
    resetUploadsForNewChannel(_sql);
    _sql.setLocal('last_journal_msg', noticeId);
    _sql.setLocal('ops_since_checkpoint', 0);
    _sql.setLocal('snapshot_upto', noticeId);
    _sql.setLocal('snapshot_key_version', engine.keyVersion);
    engine.noteKnownEpoch(epoch);
    engine.channelRef = newChannelRef;
    engine.adoptSeqFromSeen();
    return outside;
  }
}

/// A copy in the mirror does not have the hash of its part.
final class _DamagedPart implements Exception {
  const _DamagedPart();
}

/// Serves the parts of one object from the mirror by their number.
final class _PartsByIndex extends DocumentsOnlyChannel {
  _PartsByIndex(this.view, this.objectHex);
  final MirrorView view;
  final String objectHex;

  @override
  Future<Uint8List> downloadDocument(int msgId) =>
      view.partBytes(objectHex, msgId);
}
