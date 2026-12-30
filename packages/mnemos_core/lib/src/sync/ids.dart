/// Identifiers of nodes, albums and shares: UUIDv7 (INDEX_SYNC_SPEC.md,
/// section 2): 48-bit Unix milliseconds, version 7, variant, random bits.
library;

import 'dart:convert';
import 'dart:typed_data';

import '../crypto/bytes.dart';
import '../crypto/primitives.dart';

Uint8List newUuidV7(CryptoPrimitives crypto, int nowMs) {
  final b = crypto.randomBytes(16);
  final ms = nowMs < 0 ? 0 : nowMs;
  for (var i = 0; i < 6; i++) {
    b[i] = (ms >> (8 * (5 - i))) & 0xff;
  }
  b[6] = 0x70 | (b[6] & 0x0f); // version 7
  b[8] = 0x80 | (b[8] & 0x3f); // RFC 9562 variant
  return b;
}

/// SYNC-5.2-n: id of a node that apply creates itself (label `"lost"` for
/// an edit of a tombstone, `"conflict"` for a conflict copy), from the
/// original node and the version's object.
Uint8List derivedNodeId(
  CryptoPrimitives crypto,
  String kind,
  Uint8List nodeId,
  Uint8List objectId,
) => Uint8List.sublistView(
  crypto.blake2b(
    concatBytes([label('mnemos-node'), label(kind), nodeId, objectId]),
  ),
  0,
  16,
);

/// SYNC-5.3-p: the place of the root in the tree of folders.
final Uint8List rootPlace = Uint8List(16).asUnmodifiableView();

/// SYNC-5.3-p: the place of a node with [nameKey] in the folder at [parent].
Uint8List placeIn(CryptoPrimitives crypto, Uint8List parent, String nameKey) =>
    crypto
        .blake2b(
          concatBytes([label('mnemos-place'), parent, utf8.encode(nameKey)]),
        )
        .sublist(0, 16);

/// Fixed id of the folder for hidden files that lost their own: "HIDD" and
/// zeros. Always hidden (SYNC-5.2-h).
final Uint8List hiddenFolderId = Uint8List.fromList([
  0x48, 0x49, 0x44, 0x44, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, //
]);
