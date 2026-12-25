/// Integrity check (INDEX_SYNC_SPEC.md 10, SYNC-10-a…d): missing parts as
/// local marks, adoption of orphans, leftover parts of collected objects,
/// pins and stale `keys.bin` copies, plus the gap and rollback warnings of
/// section 5.5.
library;

import 'dart:typed_data';

import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../format/cbor.dart';
import '../format/part_header.dart';
import 'compaction.dart';
import 'engine.dart';
import 'object_io.dart';
import 'recovery.dart';

/// Result of [IntegrityChecker.scan].
final class IntegrityReport {
  const IntegrityReport({
    required this.damaged,
    required this.adopted,
    required this.leftoverParts,
    required this.staleKeys,
    required this.keysPinned,
    required this.snapshotPinned,
    required this.seqGaps,
    required this.rollback,
  });

  /// Objects with an integrity mark («N файлов повреждены в Telegram»).
  final int damaged;
  final int adopted;
  final int leftoverParts;
  final int staleKeys;
  final bool keysPinned;
  final bool snapshotPinned;
  final int seqGaps;
  final bool rollback;
}

final class IntegrityChecker {
  IntegrityChecker({
    required this.engine,
    required this.channel,
    this.readToEnd = true,
  });

  final SyncEngine engine;
  final StorageChannel channel;

  /// Whether the last read of the channel applied everything up to its last
  /// message. While it did not, containers are left alone (SYNC-10-e): the
  /// registration or the deletion of a file may lie past the stop.
  final bool readToEnd;

  /// Step 1 (SYNC-10-a): checks that every part message of the objects
  /// with parts exists, [StorageChannel.batch] messages per request,
  /// resuming after the last checked object. Missing parts give a LOCAL
  /// mark (`integrity_marks`, not in `state_hash`); a complete object loses
  /// its mark. Files in containers have no parts: the mark of the container
  /// is theirs ([damaged]). Returns true when the pass reached the end.
  Future<bool> checkParts({
    required int nowSeconds,
    int maxRequests = 1 << 30,
    Future<void> Function()? pause,
  }) async {
    final after =
        (engine.sql.local('integrity_cursor') as Uint8List?) ?? Uint8List(0);
    final rows = engine.sql.select(
      'SELECT object_id, part_msg_ids FROM objects WHERE state IN (0, 2) '
      'AND container IS NULL AND object_id > ? ORDER BY object_id',
      [after],
    );
    var requests = 0;
    var i = 0;
    while (i < rows.length) {
      if (requests >= maxRequests) return false;
      // Whole objects per request, up to 100 messages (an object with more
      // parts gets requests of its own).
      final batch = <(Uint8List, List<int>)>[];
      var count = 0;
      while (i < rows.length) {
        final ids = (cborDecode(rows[i]['part_msg_ids']! as Uint8List)! as List)
            .cast<int>();
        if (batch.isNotEmpty && count + ids.length > StorageChannel.batch) {
          break;
        }
        batch.add((rows[i]['object_id']! as Uint8List, ids));
        count += ids.length;
        i++;
      }
      final all = [for (final (_, ids) in batch) ...ids];
      final present = <int>{};
      for (var j = 0; j < all.length; j += StorageChannel.batch) {
        final end = j + StorageChannel.batch < all.length
            ? j + StorageChannel.batch
            : all.length;
        final got = await channel.getMessages(all.sublist(j, end));
        requests++;
        for (final e in got.nonNulls) {
          present.add(e.id);
        }
        if (pause != null) await pause();
      }
      for (final (id, ids) in batch) {
        final missing = ids.where((m) => !present.contains(m)).toList();
        if (missing.isEmpty) {
          engine.sql.exec('DELETE FROM integrity_marks WHERE object_id = ?', [
            id,
          ]);
        } else {
          engine.sql.exec(
            'INSERT INTO integrity_marks(object_id, missing_parts, noticed_at) '
            'VALUES (?, ?, ?) ON CONFLICT(object_id) DO UPDATE SET '
            'missing_parts = excluded.missing_parts',
            [id, cborEncode(missing), nowSeconds],
          );
        }
        engine.sql.setLocal('integrity_cursor', id);
      }
    }
    engine.sql.setLocal('integrity_cursor', null);
    return true;
  }

  /// Objects marked as damaged by this device, with the files of marked
  /// containers (SYNC-10-e).
  List<Uint8List> damaged() => [
    for (final r in engine.sql.select(
      'SELECT object_id FROM integrity_marks UNION '
      'SELECT o.object_id FROM objects o JOIN integrity_marks m '
      'ON m.object_id = o.container WHERE o.state IN (0, 2) '
      'ORDER BY object_id',
    ))
      r['object_id']! as Uint8List,
  ];

  /// Steps 2–3 (SYNC-10-b/c/d) and the warnings of section 5.5. Orphans
  /// are adopted with ordinary operations; leftover parts and stale
  /// `keys.bin` copies are queued or deleted.
  Future<IntegrityReport> scan({
    required int nowSeconds,
    required int channelTopMsgId,
  }) async {
    // SYNC-10-c: parts of collected objects still in the channel.
    var leftovers = 0;
    final collected = {
      for (final r in engine.sql.select(
        'SELECT object_id FROM objects WHERE state = 3',
      ))
        hexOf(r['object_id']! as Uint8List),
    };
    final queue = <int>[];
    var keysPinned = false, snapPinned = false;
    await for (final e in readWholeChannel(channel)) {
      if (e.fileName == keysDocumentName && e.pinned) keysPinned = true;
      final name = parsePartFileName(e.fileName);
      if (name == null) continue;
      final (hex, _) = name;
      if (collected.contains(hex)) {
        queue.add(e.id);
        continue;
      }
      if (e.pinned) {
        final c = openPartCaption(
          crypto: engine.crypto,
          keys: engine.keys,
          entry: e,
          minKeyVersion: engine.minKeyVersionAt(e.id),
        );
        if (c?.caption.type == ObjectType.indexSnapshot) snapPinned = true;
      }
    }
    leftovers = queue.length;
    engine.queuePartDeletions(queue);
    queueLeftoverParts(engine);
    // SYNC-10-b, SYNC-10-e
    final adopted = await Recovery(
      engine: engine,
      channel: channel,
    ).adoptOrphans(nowSeconds, containers: readToEnd);
    // SYNC-10-d
    final stale = await staleKeysCopies(engine, channel);
    await deleteInBatches(channel, stale);
    return IntegrityReport(
      damaged: damaged().length,
      adopted: adopted,
      leftoverParts: leftovers,
      staleKeys: stale.length,
      keysPinned: keysPinned,
      snapshotPinned: snapPinned,
      seqGaps: engine.gapWarnings(nowSeconds).length,
      rollback: engine.rollbackSuspected(channelTopMsgId),
    );
  }
}
