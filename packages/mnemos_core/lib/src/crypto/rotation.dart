/// Master-key rotation arbitration (CRYPTO_SPEC.md 4.5, CRYPTO-4.5-d) and
/// the device reaction to a rotation (CRYPTO-4.5-b).
///
/// Integration with re-encryption, progress and history compaction is in
/// stage 2c; this file is the deterministic, channel-order part.
library;

import 'dart:typed_data';

import 'bytes.dart';

/// A `keys.rotate{new_version, keys_hash}` operation in channel order.
final class RotateOp {
  const RotateOp({
    required this.messageId,
    required this.newVersion,
    required this.keysHash,
    required this.sealedWithVersion,
  });

  final int messageId;
  final int newVersion;
  final Uint8List keysHash;

  /// `key_version` of the journal envelope that carried this operation
  /// (authenticated, `journalKeyVersionOf`). CRYPTO-4.5-d: only a rotation
  /// sealed with JK of `new_version − 1` counts.
  final int sealedWithVersion;
}

/// Outcome of applying the `keys.rotate` operations seen so far.
final class RotationState {
  RotationState(this.winners, this.winnerMessageIds);

  /// Winning `keys_hash` per `new_version`.
  final Map<int, Uint8List> winners;

  /// Message id of the winning `keys.rotate` per `new_version`.
  final Map<int, int> winnerMessageIds;

  /// CRYPTO-4.5-e: the lowest `key_version` allowed for a journal record,
  /// snapshot or caption at [messageId]: the version of the last winning
  /// `keys.rotate` before it, or [baseVersion] if there is none.
  int minKeyVersionAt(int messageId, {int baseVersion = 1}) {
    var min = baseVersion;
    winnerMessageIds.forEach((v, id) {
      if (id < messageId && v > min) min = v;
    });
    return min;
  }

  int get latestVersion => winners.keys.fold(0, (a, b) => a > b ? a : b);

  /// Whether this device's own rotation (to [newVersion] with [keysHash])
  /// won. A loser deletes its `keys.bin` and asks the user to log in again.
  bool won(int newVersion, Uint8List keysHash) {
    final w = winners[newVersion];
    return w != null && constantTimeBytesEqual(w, keysHash); // CRYPTO-2-c
  }
}

/// CRYPTO-4.5-d: the FIRST `keys.rotate` with a given `new_version` in
/// channel order (ascending message id) wins; later ones with the same
/// version are empty. Only `new_version = latest + 1` can win: a skip or a
/// repeated older version is ignored. A rotation not sealed with the
/// version that was current (`new_version − 1`) is ignored too: otherwise a
/// holder of an old MK could announce its own rotation and lock everyone
/// out (decision of session 2a).
RotationState applyRotations(
  Iterable<RotateOp> ops, {
  required int baseVersion,
}) {
  final sorted = ops.toList()
    ..sort((a, b) => a.messageId.compareTo(b.messageId));
  final winners = <int, Uint8List>{};
  final ids = <int, int>{};
  var latest = baseVersion;
  for (final op in sorted) {
    if (op.newVersion != latest + 1) continue;
    if (op.sealedWithVersion != latest) continue;
    winners[op.newVersion] = op.keysHash;
    ids[op.newVersion] = op.messageId;
    latest = op.newVersion;
  }
  return RotationState(winners, ids);
}

/// CRYPTO-4.5-b: after a winning rotation to a version this device has no
/// MK for, the profile's sync and background tasks stop until the user
/// enters the password («Главный ключ хранилища изменён на другом
/// устройстве»).
bool mustAskPasswordAfterRotation(
  RotationState state,
  Iterable<int> knownVersions,
) {
  final latest = state.latestVersion;
  return latest > 0 && !knownVersions.contains(latest);
}
