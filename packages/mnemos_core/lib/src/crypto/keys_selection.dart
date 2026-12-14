/// Which `keys.bin` is the main one and whether this device accepts it
/// (CRYPTO_SPEC.md 4.3, CRYPTO-4.3-c; INVARIANTS.md rule 3).
library;

import 'dart:typed_data';

import 'bytes.dart';
import 'errors.dart';
import 'keys_file.dart';
import 'primitives.dart';

/// A `keys.bin` document found in the channel.
final class KeysCandidate {
  KeysCandidate({
    required this.bytes,
    required this.messageId,
    required this.pinned,
  });

  final Uint8List bytes;
  final int messageId;
  final bool pinned;
}

/// What the device remembers about the last accepted `keys.bin`
/// (CRYPTO-4.3-c, item 3): its BLAKE2b-256 hash and `current_key_version`.
final class AcceptedKeys {
  const AcceptedKeys({required this.hash, required this.keyVersion});

  final Uint8List hash;
  final int keyVersion;
}

/// BLAKE2b-256 of the whole file: the `keys_hash` of `keys.update` and
/// `keys.rotate` and the hash the device stores.
Uint8List keysFileHash(CryptoPrimitives crypto, Uint8List bytes) =>
    crypto.blake2b(bytes);

/// Picks the main `keys.bin` among [candidates] (CRYPTO-4.3-c, items 1–2):
/// only files of [storageId] that parse (CRYPTO-4.3-b); the highest
/// `current_key_version`; on a tie the pinned one; among several pinned,
/// the highest message id. Unparseable files are ignored. Returns null if
/// none qualifies.
(KeysCandidate, KeysFile)? chooseMainKeys(
  List<KeysCandidate> candidates,
  Uint8List storageId,
) {
  (KeysCandidate, KeysFile)? best;
  for (final c in candidates) {
    final KeysFile f;
    try {
      f = KeysFile.parse(c.bytes);
    } on MnemosCryptoException {
      continue;
    }
    if (!bytesEqual(f.storageId, storageId)) continue; // item 1
    if (best == null || _better(c, f, best.$1, best.$2)) best = (c, f);
  }
  return best;
}

bool _better(KeysCandidate c, KeysFile f, KeysCandidate bc, KeysFile bf) {
  if (f.currentKeyVersion != bf.currentKeyVersion) {
    return f.currentKeyVersion > bf.currentKeyVersion;
  }
  if (c.pinned != bc.pinned) return c.pinned;
  return c.messageId > bc.messageId;
}

enum KeysDecision {
  /// Same file as accepted before.
  unchanged,

  /// A legitimate change: accept and remember the new hash and version.
  accept,

  /// Not accepted: «Ключи хранилища изменены не этим приложением».
  rejectRollback,
  rejectUnannounced,
}

/// CRYPTO-4.3-c item 3: a main file with a LOWER version than accepted is a
/// rollback; the same version with other content needs a `keys.update` with
/// its hash; a HIGHER version needs a `keys.rotate` with its hash
/// ([legitimateHashes] holds `keys_hash` of every applied `keys.update` and
/// winning `keys.rotate`). A device with nothing accepted yet (first
/// connection) accepts the main file.
KeysDecision decideKeysAcceptance({
  required CryptoPrimitives crypto,
  required Uint8List mainBytes,
  required KeysFile main,
  required AcceptedKeys? accepted,
  required Iterable<Uint8List> legitimateHashes,
}) {
  if (accepted == null) return KeysDecision.accept;
  final hash = keysFileHash(crypto, mainBytes);
  if (main.currentKeyVersion < accepted.keyVersion) {
    return KeysDecision.rejectRollback;
  }
  if (main.currentKeyVersion == accepted.keyVersion &&
      crypto.constantTimeEquals(hash, accepted.hash)) {
    return KeysDecision.unchanged;
  }
  for (final h in legitimateHashes) {
    if (crypto.constantTimeEquals(hash, h)) return KeysDecision.accept;
  }
  return KeysDecision.rejectUnannounced;
}
