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
  const AcceptedKeys({
    required this.hash,
    required this.keyVersion,
    this.flags = 0,
  });

  final Uint8List hash;
  final int keyVersion;

  /// `flags` of the accepted file (CRYPTO-4.3-g): trusted only here, on the
  /// file this device accepted, never on a candidate. 0 for a record made
  /// before the flags existed (every such storage had a password).
  final int flags;

  /// No storage password yet (CRYPTO-4.1-f).
  bool get passwordUnset => flags & KeysFormat.flagPwUnset != 0;

  /// Nobody has seen the recovery key (CRYPTO-4.2-e).
  bool get recoveryKeyUnseen => flags & KeysFormat.flagRkUnseen != 0;
}

/// BLAKE2b-256 of the whole file: the `keys_hash` of `keys.update` and
/// `keys.rotate` and the hash the device stores.
Uint8List keysFileHash(CryptoPrimitives crypto, Uint8List bytes) =>
    crypto.blake2b(bytes);

/// Picks the main `keys.bin` among [candidates] (CRYPTO-4.3-c, items 1–2):
/// only files of [storageId] that parse (CRYPTO-4.3-b). If one of them has
/// the hash announced by the LAST `keys.update`/`keys.rotate` of the journal
/// ([latestAnnouncedHash]), it is the main one: a planted file with a huge
/// `current_key_version` cannot displace it (decision of session 2a).
/// Otherwise (no journal yet): the highest `current_key_version`; on a tie
/// the pinned one; among several pinned, the highest message id.
/// Unparseable files are ignored. Returns null if none qualifies.
(KeysCandidate, KeysFile)? chooseMainKeys(
  List<KeysCandidate> candidates,
  Uint8List storageId, {
  CryptoPrimitives? crypto,
  Uint8List? latestAnnouncedHash,
}) {
  if (latestAnnouncedHash != null && crypto == null) {
    throw const CryptoUsageError('latestAnnouncedHash needs crypto');
  }
  (KeysCandidate, KeysFile)? best;
  for (final c in candidates) {
    final KeysFile f;
    try {
      f = KeysFile.parse(c.bytes);
    } on MnemosCryptoException {
      continue;
    }
    if (!bytesEqual(f.storageId, storageId)) continue; // item 1
    if (latestAnnouncedHash != null &&
        crypto!.constantTimeEquals(
          keysFileHash(crypto, c.bytes),
          latestAnnouncedHash,
        )) {
      return (c, f);
    }
    if (best == null || _better(c, f, best.$1, best.$2)) best = (c, f);
  }
  return best;
}

/// CRYPTO-4.3-f: every candidate that parses, best first by the order of
/// CRYPTO-4.3-c item 2. Not filtered by `storage_id` at login: the storage
/// is the one of the file that opens (a planted file of another storage
/// with a huge version must not hide the real ones).
List<(KeysCandidate, KeysFile)> orderKeysCandidates(
  List<KeysCandidate> candidates,
) {
  final parsed = <(KeysCandidate, KeysFile)>[];
  for (final c in candidates) {
    try {
      parsed.add((c, KeysFile.parse(c.bytes)));
    } on MnemosCryptoException {
      continue;
    }
  }
  parsed.sort((x, y) {
    if (_better(x.$1, x.$2, y.$1, y.$2)) return -1;
    if (_better(y.$1, y.$2, x.$1, x.$2)) return 1;
    return 0;
  });
  return parsed;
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

/// CRYPTO-4.3-c item 3. [latestAnnouncedHash] is the `keys_hash` of the
/// LAST `keys.update` or winning `keys.rotate` in channel order (null if the
/// journal has none). Only that hash is legitimate: a hash announced earlier
/// and then replaced is a rollback to an old password or recovery key
/// (decision of session 2a). A main file with a LOWER version than accepted
/// is a rollback too. A device with nothing accepted and no journal yet
/// (first connection) accepts the main file.
KeysDecision decideKeysAcceptance({
  required CryptoPrimitives crypto,
  required Uint8List mainBytes,
  required KeysFile main,
  required AcceptedKeys? accepted,
  required Uint8List? latestAnnouncedHash,
}) => decideKeysAcceptanceOf(
  crypto: crypto,
  main: AcceptedKeys(
    hash: keysFileHash(crypto, mainBytes),
    keyVersion: main.currentKeyVersion,
    flags: main.flags,
  ),
  accepted: accepted,
  latestAnnouncedHash: latestAnnouncedHash,
);

/// [decideKeysAcceptance] by the hash and `current_key_version` of the main
/// file (the device keeps no bytes of the file it logged in with).
KeysDecision decideKeysAcceptanceOf({
  required CryptoPrimitives crypto,
  required AcceptedKeys main,
  required AcceptedKeys? accepted,
  required Uint8List? latestAnnouncedHash,
}) {
  final hash = main.hash;
  final mainVersion = main.keyVersion;
  if (accepted != null && mainVersion < accepted.keyVersion) {
    return KeysDecision.rejectRollback;
  }
  final sameAsAccepted =
      accepted != null &&
      mainVersion == accepted.keyVersion &&
      crypto.constantTimeEquals(hash, accepted.hash);
  if (latestAnnouncedHash != null) {
    if (crypto.constantTimeEquals(hash, latestAnnouncedHash)) {
      return sameAsAccepted ? KeysDecision.unchanged : KeysDecision.accept;
    }
    // Something newer was announced: an older file (even the one accepted
    // before) is a rollback; anything else is unannounced.
    return sameAsAccepted
        ? KeysDecision.rejectRollback
        : KeysDecision.rejectUnannounced;
  }
  if (accepted == null) return KeysDecision.accept;
  return sameAsAccepted
      ? KeysDecision.unchanged
      : KeysDecision.rejectUnannounced;
}
