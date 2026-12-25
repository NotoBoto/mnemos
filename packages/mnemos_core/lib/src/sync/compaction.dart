/// «Сжать историю» (INDEX_SYNC_SPEC.md 7.4, SYNC-7.4-a/b/c) and the
/// clean-ups it shares with the integrity check (SYNC-10-c, SYNC-10-d).
library;

import 'dart:typed_data';

import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../crypto/envelope.dart';
import '../crypto/keys_selection.dart';
import '../crypto/primitives.dart' show wipe;
import '../format/cbor.dart';
import '../format/part_header.dart';
import 'container_repack.dart';
import 'engine.dart';
import 'object_io.dart';
import 'ops.dart';
import 'snapshots.dart';

/// File name of a `keys.bin` document in the channel.
const String keysDocumentName = 'keys.bin';

/// Where a compaction stands.
enum CompactionStep {
  /// Nothing to do, or it may not run now (read-only, mismatch, no key).
  idle,

  /// `history.compact` is queued or sent but not applied yet.
  sent,

  /// Applied; waiting for every active device to read past it.
  waiting,

  /// Old journal, snapshots and copies deleted.
  done,
}

final class CompactionService {
  CompactionService({
    required this.engine,
    required this.snapshots,
    this.repacker,
  });

  final SyncEngine engine;
  final SnapshotService snapshots;

  /// SYNC-7.4-d: repacks containers before S is built; null in tests of
  /// the other steps.
  final ContainerRepacker? repacker;

  /// SYNC-7.4-d: the last [start] returned false only because repacks of
  /// containers are queued or were just made; send, read and call again.
  bool repackPending = false;

  /// Rounds of repacking used by this compaction (SYNC-7.4-d). In memory,
  /// as the attempts of the repacker (SYNC-7.3-g): a compaction that was
  /// interrupted leaves nothing for the next one.
  int _repackRounds = 0;

  /// A new «Сжать историю» begins (a user action or the scheduled one), not
  /// the continuation of one that waits for its repacks: the rounds count
  /// from zero (SYNC-7.3-g, «Окно и попытки»).
  void beginWindow() {
    _repackRounds = 0;
    repackPending = false;
  }

  /// SYNC-7.4-d: the last compaction began although containers with
  /// collected files were left after three rounds of repacking or to an
  /// unfinished rotation («Часть
  /// удалённых файлов останется в Telegram до следующего обслуживания»).
  bool get containersLeft => engine.sql.local('compact_containers_left') == 1;

  /// SYNC-7.4-d: every live container with a collected file (`state = 3`)
  /// is repacked first, whatever its share and whoever created it. When a
  /// round changed nothing that can be waited for, the next one follows at
  /// once; after [maxRepackAttempts] rounds the compaction goes on.
  /// Returns whether S may be built now.
  Future<bool> _containersReady() async {
    final r = repacker;
    if (r == null) return true;
    if (_repackRounds == 0) r.beginWindow();
    while (true) {
      r.settle();
      final left = r.candidates(0, beforeCompaction: true);
      if (r.hasJobs) return false; // queued, not applied yet
      if (left.isEmpty) {
        engine.sql.setLocal(
          'compact_containers_left',
          r.leftToRotation ? 1 : null,
        );
        return true;
      }
      final rounds = _repackRounds;
      if (rounds >= maxRepackAttempts) {
        engine.sql.setLocal('compact_containers_left', 1);
        return true;
      }
      _repackRounds = rounds + 1;
      if (await r.run(0, beforeCompaction: true) > 0) return false;
    }
  }

  StorageChannel get channel => snapshots.channel;

  /// Containers first (SYNC-7.4-d, [repackPending]). Steps 1–3: builds and uploads S, downloads it again and checks it
  /// (SYNC-7.4-a), then queues `checkpoint` + `history.compact` in one
  /// record. Returns false (nothing queued, S deleted again) if the check
  /// fails or a record was applied while S was being made; call again.
  Future<bool> start() async {
    if (!engine.snapshotAllowed) return false;
    if (engine.pendingOps().any((o) => o.type == 'history.compact')) {
      return false;
    }
    if (engine.sql.local('last_checkpoint_ok') == null) {
      // Nothing to compare S with yet (SYNC-7.4-a): ask for a checkpoint
      // first and try again once it is applied.
      if (!engine.pendingOps().any((o) => o.type == 'checkpoint')) {
        engine.enqueue([engine.makeCheckpoint()], nowMs: 0);
      }
      return false;
    }
    repackPending = !await _containersReady();
    if (repackPending) return false;
    final upto = engine.appliedUpto;
    final own = engine.stateHash();
    final gz = engine.buildSnapshot(
      snapshots.sqlite,
      appVersion: snapshots.appVersion,
    );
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
    final msgs = [for (final p in up.parts) p.msgId];
    // SYNC-7.4-a: S is read back from the channel and checked.
    final c = SnapshotCandidate(
      objectId: up.objectId,
      msgIds: msgs,
      partHashes: [for (final p in up.parts) p.partHash],
      size: up.size,
      fkWrapped: up.fkWrapped!,
    );
    var ok = false;
    try {
      final snap = await snapshots.open(c);
      final info = snap.info;
      snap.close();
      final lastOk = engine.sql.local('last_checkpoint_ok') as int?;
      ok =
          bytesEqual(info.stateHash, own) &&
          bytesEqual(engine.stateHash(), own) &&
          info.appliedUpto == upto &&
          engine.appliedUpto == upto &&
          lastOk != null &&
          engine.sql.local('mismatch_open') == null;
    } on Exception {
      ok = false;
    }
    if (!ok) {
      await channel.deleteMessages(msgs);
      return false;
    }
    await channel.setPinned(msgs.first, pinned: true);
    engine.enqueue([
      KnownOp('checkpoint', {
        'upto_msg': upto,
        'rules_version': engine.rulesVersion,
        'state_hash': own,
      }),
      KnownOp('history.compact', {
        'snapshot_object': up.objectId,
        'upto_msg': upto,
        'state_hash': own,
      }),
    ], nowMs: 0);
    _repackRounds = 0;
    engine.noteSnapshotMade();
    return true;
  }

  /// Where the last compaction stands for this device.
  CompactionStep get step {
    if (engine.pendingOps().any((o) => o.type == 'history.compact')) {
      return CompactionStep.sent;
    }
    final at = engine.sql.meta('history_compact_msg') as int?;
    if (at == null) return CompactionStep.idle;
    if (engine.sql.local('compaction_done') == at) return CompactionStep.done;
    return CompactionStep.waiting;
  }

  /// Step 4: every active device sent `device.seen` past the operation.
  bool get devicesCaughtUp {
    final at = engine.sql.meta('history_compact_msg') as int?;
    if (at == null) return false;
    return !engine.sql.exists(
      'SELECT 1 FROM devices WHERE retired = 0 '
      'AND coalesce(last_seen_msg, 0) < ?',
      [at],
    );
  }

  /// Step 5 (SYNC-7.4-b), by any device once [devicesCaughtUp]: deletes the
  /// journal before `upto_msg` (records and the blocks only they use),
  /// snapshots other than S (and other than checked ones at or after
  /// `upto_msg`), `keys.bin` copies other than the announced
  /// one (when a pinned announced copy exists) and leftover parts of
  /// collected objects. Packs and files are NOT deleted here: replaced
  /// packs go through the normal GC (INVARIANTS.md rule 16).
  Future<int> finish() async {
    final at = engine.sql.meta('history_compact_msg') as int?;
    final upto = engine.sql.meta('history_start_msg') as int?;
    if (at == null || upto == null || !devicesCaughtUp) return 0;
    final s = snapshots.compactionSnapshot;
    // SYNC-7.4-b: nothing is deleted unless S is in the channel and opens
    // at upto (ordinary retention elsewhere may have removed it before the
    // history.compact arrived); S is pinned again if needed (7.4-e).
    if (!await snapshots.confirmCompactionSnapshot(upto)) return 0;
    // SYNC-7.4-b (review C4): blocks referenced by records at or after upto
    // stay. They are read from the channel itself: a device that joined
    // from a snapshot does not know the blocks of records before it.
    final keepBlocks = {
      for (final r in engine.sql.select(
        'SELECT part_msg FROM journal_blocks WHERE record_msg >= ?',
        [upto],
      ))
        r['part_msg']! as int,
    };
    final oldBlocks = {
      for (final r in engine.sql.select(
        'SELECT part_msg FROM journal_blocks WHERE record_msg < ?',
        [upto],
      ))
        r['part_msg']! as int,
    };
    final candidates = <int>[];
    await for (final e in readWholeChannel(channel)) {
      final text = e.text;
      final isRecord =
          text != null && text.startsWith(EnvelopeFormat.journalPrefix);
      if (e.id >= upto) {
        if (isRecord) {
          final ref = engine.blockRefOf(text);
          if (ref != null) keepBlocks.addAll(ref.partMsgIds);
        }
        continue;
      }
      if (isRecord || oldBlocks.contains(e.id)) {
        candidates.add(e.id);
      } else if (e.fileName != null) {
        // Block parts this device never saw used (it joined later): known
        // by their caption type.
        final c = openPartCaption(
          crypto: engine.crypto,
          keys: engine.keys,
          entry: e,
          minKeyVersion: engine.minKeyVersionAt(e.id),
        );
        if (c?.caption.type == ObjectType.journalBlock) candidates.add(e.id);
      }
    }
    final delete = [
      for (final id in candidates)
        if (!keepBlocks.contains(id)) id,
    ];
    // Snapshots other than S. If this device does not know S (it did not
    // apply the compaction itself), none is deleted. SYNC-7.4-b: a snapshot
    // this device built, or opened and checked, whose state is at or after
    // `upto` is kept (one published while step 4 waited); its message
    // number alone proves nothing (a lagging device may publish an older
    // state late).
    final snapMsgs = <int>[];
    if (s != null) {
      for (final r in engine.sql.select(
        'SELECT object_id, msg_id FROM channel_snapshots',
      )) {
        final id = r['object_id']! as Uint8List;
        if (bytesEqual(id, s)) continue;
        final pos = snapshots.knownPosition(id);
        if (pos != null && pos >= upto) continue;
        snapMsgs.add(r['msg_id']! as int);
      }
    }
    delete
      ..addAll(snapMsgs)
      ..addAll(await staleKeysCopies(engine, channel));
    queueLeftoverParts(engine);
    await deleteInBatches(channel, delete.toSet().toList()..sort());
    // Forgotten only after the channel deletion (an interrupted run finds
    // them again).
    for (final m in snapMsgs) {
      engine.sql.exec('DELETE FROM channel_snapshots WHERE msg_id = ?', [m]);
    }
    engine.sql.exec('DELETE FROM journal_blocks WHERE record_msg < ?', [upto]);
    engine.sql.setLocal('compaction_done', at);
    return delete.length;
  }
}

/// SYNC-10-c / 7.4-b: parts of objects in `state = 3` still listed in the
/// index are queued for deletion (repeated deletion is harmless).
void queueLeftoverParts(SyncEngine engine) {
  final ids = <int>[];
  for (final r in engine.sql.select(
    'SELECT part_msg_ids FROM objects WHERE state = 3',
  )) {
    ids.addAll((cborDecode(r['part_msg_ids']! as Uint8List)! as List).cast());
  }
  // 0: a part a channel switch did not find in the mirror (SYNC-12.1-d).
  engine.queuePartDeletions(ids.where((id) => id > 0));
}

/// SYNC-10-d / 7.4-b: `keys.bin` copies whose hash differs from
/// `meta.keys_hash`, only when a pinned copy with that hash exists, and only
/// copies OLDER than it: a newer copy may belong to a `keys.update` or
/// `keys.rotate` this device has not applied yet (INVARIANTS rule 3), so
/// the newest `keys.bin` is never deleted.
Future<List<int>> staleKeysCopies(
  SyncEngine engine,
  StorageChannel channel,
) async {
  final announced = engine.sql.meta('keys_hash') as Uint8List?;
  if (announced == null || engine.needsPassword) return const [];
  final others = <int>[];
  int? legit;
  await for (final e in readWholeChannel(channel)) {
    if (e.fileName != keysDocumentName) continue;
    final h = keysFileHash(engine.crypto, await channel.downloadDocument(e.id));
    if (bytesEqual(h, announced)) {
      if (e.pinned && (legit == null || e.id > legit)) legit = e.id;
    } else {
      others.add(e.id);
    }
  }
  if (legit == null) return const [];
  return [
    for (final id in others)
      if (id < legit) id,
  ];
}

Future<void> deleteInBatches(StorageChannel channel, List<int> ids) async {
  for (var i = 0; i < ids.length; i += StorageChannel.batch) {
    final end = i + StorageChannel.batch < ids.length
        ? i + StorageChannel.batch
        : ids.length;
    await channel.deleteMessages(ids.sublist(i, end));
  }
}
