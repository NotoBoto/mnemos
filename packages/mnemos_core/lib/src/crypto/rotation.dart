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
  });

  final int messageId;
  final int newVersion;
  final Uint8List keysHash;
}

/// Outcome of applying the `keys.rotate` operations seen so far.
final class RotationState {
  RotationState(this.winners);

  /// Winning `keys_hash` per `new_version`.
  final Map<int, Uint8List> winners;

  int get latestVersion => winners.keys.fold(0, (a, b) => a > b ? a : b);

  /// Whether this device's own rotation (to [newVersion] with [keysHash])
  /// won. A loser deletes its `keys.bin` and asks the user to log in again.
  bool won(int newVersion, Uint8List keysHash) {
    final w = winners[newVersion];
    return w != null && bytesEqual(w, keysHash);
  }
}

/// CRYPTO-4.5-d: the FIRST `keys.rotate` with a given `new_version` in
/// channel order (ascending message id) wins; later ones with the same
/// version are empty. Only `new_version = latest + 1` can win: a skip or a
/// repeated older version is ignored.
RotationState applyRotations(
  Iterable<RotateOp> ops, {
  required int baseVersion,
}) {
  final sorted = ops.toList()
    ..sort((a, b) => a.messageId.compareTo(b.messageId));
  final winners = <int, Uint8List>{};
  var latest = baseVersion;
  for (final op in sorted) {
    if (op.newVersion != latest + 1) continue;
    winners[op.newVersion] = op.keysHash;
    latest = op.newVersion;
  }
  return RotationState(winners);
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
