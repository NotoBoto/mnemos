import 'dart:io';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';

/// TEMPORARY STREAM encryption for checks 5 and 6 of stage 1
/// (CRYPTO_SPEC.md, sections 5.1–5.3). The real one is written in stage 2 in
/// `mnemos_core` with test vectors; this one only measures speed and seeking.
/// One part per object (files up to ~1.94 GiB).
final class LabStream {
  LabStream(this.sodium, this.fk)
    : ck = sodium.crypto.kdf.deriveFromKey(
        masterKey: fk,
        context: 'mnms_fil',
        subkeyId: BigInt.one,
        subkeyLen: 32,
      ),
      cmk = sodium.crypto.kdf.deriveFromKey(
        masterKey: fk,
        context: 'mnms_cmt',
        subkeyId: BigInt.one,
        subkeyLen: 32,
      );

  static const chunkSize = 1048576;
  static const tagSize = 16;
  static const sealedChunk = chunkSize + tagSize;
  static const headerSize = 96;
  static const objectHeaderSize = 80;

  final SodiumSumo sodium;
  final SecureKey fk;
  final SecureKey ck;
  final SecureKey cmk;

  /// Builds the 96-byte part header for a single-part object.
  Uint8List header({
    required Uint8List objectId,
    required Uint8List noncePrefix,
    int objectType = 1,
  }) {
    final h = Uint8List(headerSize);
    final b = ByteData.sublistView(h);
    h.setAll(0, 'MNEMOS\u0000O'.codeUnits);
    b.setUint16(8, 1); // format_version
    h[10] = objectType;
    h[11] = 0; // flags
    b.setUint32(12, chunkSize);
    h.setAll(16, objectId);
    h.setAll(32, noncePrefix);
    h.setAll(48, keyCommit(objectId, noncePrefix));
    b.setUint32(80, 0); // part_index
    b.setUint32(84, 1); // part_count
    b.setUint64(88, 0); // first_chunk_index
    return h;
  }

  /// CRYPTO-5.3-a: key_commit = BLAKE2b-256(CmK, "mnms_cmt" || id || prefix).
  Uint8List keyCommit(Uint8List objectId, Uint8List noncePrefix) =>
      sodium.crypto.genericHash(
        message: Uint8List.fromList([
          ...'mnms_cmt'.codeUnits,
          ...objectId,
          ...noncePrefix,
        ]),
        key: cmk,
        outLen: 32,
      );

  /// Checks key_commit of [header] in constant time.
  bool checkCommit(Uint8List header) {
    final expected = keyCommit(header.sublist(16, 32), header.sublist(32, 48));
    return _constantTimeEquals(expected, header.sublist(48, 80));
  }

  static bool _constantTimeEquals(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  Uint8List _nonce(Uint8List header, int index) {
    final n = Uint8List(24);
    n.setAll(0, header.sublist(32, 48));
    ByteData.sublistView(n).setUint64(16, index);
    return n;
  }

  Uint8List _ad(Uint8List header, int index, bool isFinal) {
    final ad = Uint8List(objectHeaderSize + 9);
    ad.setAll(0, header.sublist(0, objectHeaderSize));
    ByteData.sublistView(ad).setUint64(objectHeaderSize, index);
    ad[objectHeaderSize + 8] = isFinal ? 1 : 0;
    return ad;
  }

  Uint8List encryptChunk(
    Uint8List header,
    int index,
    bool isFinal,
    Uint8List plain,
  ) => sodium.crypto.aeadXChaCha20Poly1305IETF.encrypt(
    message: plain,
    nonce: _nonce(header, index),
    key: ck,
    additionalData: _ad(header, index, isFinal),
  );

  Uint8List decryptChunk(
    Uint8List header,
    int index,
    bool isFinal,
    Uint8List sealed,
  ) => sodium.crypto.aeadXChaCha20Poly1305IETF.decrypt(
    cipherText: sealed,
    nonce: _nonce(header, index),
    key: ck,
    additionalData: _ad(header, index, isFinal),
  );

  /// Number of segments for [plainSize] bytes (an empty file has one).
  static int chunkCount(int plainSize) =>
      plainSize == 0 ? 1 : (plainSize + chunkSize - 1) ~/ chunkSize;

  /// Offset of sealed segment [index] in the part file.
  static int chunkOffset(int index) => headerSize + index * sealedChunk;

  /// Encrypts [input] into [output] (one part). Returns the header.
  Future<Uint8List> encryptFile(File input, File output) async {
    final size = await input.length();
    final header = this.header(
      objectId: sodium.randombytes.buf(16),
      noncePrefix: sodium.randombytes.buf(16),
    );
    final count = chunkCount(size);
    // One part holds at most 1984 segments (CRYPTO_SPEC.md 5.2).
    if (count > 1984) throw ArgumentError('more than one part: $size bytes');
    final src = await input.open();
    final dst = await output.open(mode: FileMode.write);
    try {
      await dst.writeFrom(header);
      for (var i = 0; i < count; i++) {
        final plain = await src.read(chunkSize);
        await dst.writeFrom(encryptChunk(header, i, i == count - 1, plain));
      }
    } finally {
      await src.close();
      await dst.close();
    }
    return header;
  }
}
