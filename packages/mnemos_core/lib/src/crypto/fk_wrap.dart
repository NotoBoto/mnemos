/// `fk_wrapped` of index snapshots (type 2) and mirror maps (type 8)
/// (CRYPTO_SPEC.md, section 9).
library;

import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';

import '../format/part_header.dart';
import 'bytes.dart';
import 'envelope.dart' show checkMinKeyVersion;
import 'errors.dart';
import 'key_hierarchy.dart';
import 'primitives.dart';

/// `key_version(4) || nonce(24) || AEAD(32 + 16)`.
const fkWrappedSize = 4 + CryptoSizes.nonce + CryptoSizes.key + CryptoSizes.mac;

String _labelFor(ObjectType type) => switch (type) {
  ObjectType.indexSnapshot => 'snap', // CRYPTO-9-a
  ObjectType.mirrorMap => 'mmap', // CRYPTO-9-b
  _ => throw CryptoUsageError('fk_wrapped only for types 2 and 8'),
};

/// AD: `"snap"|"mmap" || key_version(u32) || object_id`.
Uint8List fkWrapAd(ObjectType type, int keyVersion, Uint8List objectId) =>
    concatBytes([label(_labelFor(type)), u32(keyVersion), objectId]);

/// Wraps [fk] of object [objectId] with IK of the current key version.
Uint8List wrapObjectKey({
  required CryptoPrimitives crypto,
  required KeyRing keys,
  required ObjectType type,
  required Uint8List objectId,
  required SecureKey fk,
  Uint8List? nonce,
}) {
  final kv = keys.currentVersion;
  final wrapped = crypto.wrapKey(
    kek: keys.indexKey(kv),
    key: fk,
    ad: fkWrapAd(type, kv, objectId),
    nonce: nonce,
  );
  return concatBytes([u32(kv), wrapped]);
}

/// Opens `fk_wrapped`; the IK version comes from its first 4 bytes.
/// Throws [KeyVersionUnavailableException] if that MK is not known.
SecureKey unwrapObjectKey({
  required CryptoPrimitives crypto,
  required KeyRing keys,
  required ObjectType type,
  required Uint8List objectId,
  required Uint8List fkWrapped,
  required int minKeyVersion,
}) {
  if (fkWrapped.length != fkWrappedSize) {
    throw const MalformedDataException('fk_wrapped has wrong length');
  }
  final kv = ByteReader(fkWrapped).u32();
  if (kv < 1) throw const MalformedDataException('key_version 0');
  checkMinKeyVersion(kv, minKeyVersion); // CRYPTO-4.5-e
  return crypto.unwrapKey(
    kek: keys.indexKey(kv),
    wrapped: Uint8List.sublistView(fkWrapped, 4),
    ad: fkWrapAd(type, kv, objectId),
  );
}
