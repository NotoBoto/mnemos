/// Identifiers of nodes, albums and shares: UUIDv7 (INDEX_SYNC_SPEC.md,
/// section 2): 48-bit Unix milliseconds, version 7, variant, random bits.
library;

import 'dart:typed_data';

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
