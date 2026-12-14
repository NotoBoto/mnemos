/// Content id for deduplication (CRYPTO_SPEC.md, section 8).
library;

import 'dart:typed_data';

import 'key_hierarchy.dart';
import 'primitives.dart';

/// `cid = BLAKE2b-256(key = DupK, data = file content)` over the plaintext
/// without padding (CRYPTO-8-a). DupK comes from MK version 1, so `cid` is
/// stable across rotations (CRYPTO-3-b).
Future<Uint8List> contentId(
  CryptoPrimitives crypto,
  KeyRing keys,
  Stream<List<int>> content,
) => crypto.blake2bStream(content, key: keys.dupKey);
