/// Part header of an encrypted object (CRYPTO_SPEC.md, sections 5.2–5.4).
library;

import 'dart:typed_data';

import '../crypto/bytes.dart';
import '../crypto/errors.dart';

/// `object_type` values (CRYPTO_SPEC.md, section 5.3).
enum ObjectType {
  file(1),
  indexSnapshot(2),
  thumbPack(3),
  journalBlock(4),
  shareManifest(5),
  textPack(6),

  /// Reserved (CRYPTO-5.7-a): never written, rejected on read.
  container(7),
  mirrorMap(8);

  const ObjectType(this.code);
  final int code;

  /// Parses a type code. Type 7 and unknown codes are rejected
  /// (CRYPTO-5.3-b, CRYPTO-5.7-a).
  static ObjectType fromCode(int code) {
    if (code == container.code) {
      throw const NeedsNewerVersionException(
        'container objects (type 7) need a newer version of Mnemos',
      );
    }
    for (final t in values) {
      if (t.code == code) return t;
    }
    throw MalformedDataException('unknown object type $code');
  }

  /// Objects other than user files are always padded (CRYPTO-5.6-e).
  bool get alwaysPadded => this != file;

  /// Whether the caption carries `fk_wrapped` instead of `fk` (section 9).
  bool get hasWrappedKey => this == indexSnapshot || this == mirrorMap;
}

/// Layout constants (CRYPTO-5.1-a, CRYPTO-5.2-a, CRYPTO-5.3-b).
abstract final class ObjectFormat {
  static final magic = Uint8List.fromList('MNEMOS\x00O'.codeUnits);
  static const formatVersion = 1;
  static const chunkSize = 1048576;
  static const segmentOverhead = 16; // Poly1305 tag
  static const encryptedChunkSize = chunkSize + segmentOverhead;
  static const chunksPerPart = 1984;
  static const objectHeaderSize = 80;
  static const partHeaderSize = 96;
  static const objectIdSize = 16;
  static const noncePrefixSize = 16;
  static const keyCommitSize = 32;
  static const flagPadded = 0x01;

  /// Telegram's per-file limit; a full part must fit (CRYPTO_SPEC.md 5.2).
  static const telegramFileLimit = 4000 * 512 * 1024;

  /// Largest object we accept: 2^40 bytes (1 TiB). Keeps all arithmetic far
  /// from overflow and bounds `part_count` for untrusted headers.
  static const maxObjectSize = 1 << 40;

  /// Parts of an object of [maxObjectSize]: ⌈2^20 segments / 1984⌉ = 529
  /// (CRYPTO-5.2-a, CRYPTO-7-f).
  static const maxPartCount =
      (maxObjectSize ~/ chunkSize + chunksPerPart - 1) ~/ chunksPerPart;
}

/// First 80 bytes of every part: the same in all parts of an object and part
/// of the AD of every segment (CRYPTO-5.1-b).
final class ObjectHeader {
  ObjectHeader({
    required this.type,
    required this.padded,
    required this.objectId,
    required this.noncePrefix,
    required this.keyCommit,
  }) {
    if (objectId.length != ObjectFormat.objectIdSize ||
        noncePrefix.length != ObjectFormat.noncePrefixSize ||
        keyCommit.length != ObjectFormat.keyCommitSize) {
      throw CryptoUsageError('bad object header field length');
    }
    if (type == ObjectType.container) {
      throw const CryptoUsageError('object type 7 must not be written');
    }
  }

  final ObjectType type;
  final bool padded;
  final Uint8List objectId;
  final Uint8List noncePrefix;
  final Uint8List keyCommit;

  int get flags => padded ? ObjectFormat.flagPadded : 0;

  /// The 80 bytes of `object_header` (CRYPTO-5.3-b layout).
  Uint8List encode() => concatBytes([
    ObjectFormat.magic,
    u16(ObjectFormat.formatVersion),
    u8(type.code),
    u8(flags),
    u32(ObjectFormat.chunkSize),
    objectId,
    noncePrefix,
    keyCommit,
  ]);

  /// Parses and validates the 80-byte object header (CRYPTO-5.3-b).
  static ObjectHeader decode(Uint8List bytes) {
    if (bytes.length != ObjectFormat.objectHeaderSize) {
      throw const MalformedDataException('object header must be 80 bytes');
    }
    final r = ByteReader(bytes);
    if (!bytesEqual(r.bytes(8), ObjectFormat.magic)) {
      throw const MalformedDataException('not a Mnemos object (magic)');
    }
    final version = r.u16();
    if (version != ObjectFormat.formatVersion) {
      throw NeedsNewerVersionException('object format version $version');
    }
    final type = ObjectType.fromCode(r.u8());
    final flags = r.u8();
    if (flags & ~ObjectFormat.flagPadded != 0) {
      throw const MalformedDataException('reserved object flags are set');
    }
    if (r.u32() != ObjectFormat.chunkSize) {
      throw const MalformedDataException('unsupported chunk size');
    }
    final padded = flags & ObjectFormat.flagPadded != 0;
    // CRYPTO-5.6-e, CRYPTO-5.3-b: every type but a user file is padded; a
    // reader rejects one without the flag before decrypting (question Q5 of
    // the independent reader, strict variant).
    if (type.alwaysPadded && !padded) {
      throw const MalformedDataException('object type must be padded');
    }
    return ObjectHeader(
      type: type,
      padded: padded,
      objectId: r.bytes(16),
      noncePrefix: r.bytes(16),
      keyCommit: r.bytes(32),
    );
  }
}

/// A full 96-byte part header (CRYPTO_SPEC.md, section 5.3).
final class PartHeader {
  PartHeader({
    required this.object,
    required this.partIndex,
    required this.partCount,
    required this.firstChunkIndex,
  });

  final ObjectHeader object;
  final int partIndex;
  final int partCount;
  final int firstChunkIndex;

  Uint8List encode() => concatBytes([
    object.encode(),
    u32(partIndex),
    u32(partCount),
    u64(firstChunkIndex),
  ]);

  /// Parses and validates a part header, including the part layout rule
  /// `first_chunk_index = part_index × 1984` (CRYPTO-5.2-a, CRYPTO-5.3-b).
  /// [bytes] may be longer than 96 (the start of a part file).
  static PartHeader decode(Uint8List bytes) {
    if (bytes.length < ObjectFormat.partHeaderSize) {
      throw const MalformedDataException('part shorter than its header');
    }
    final object = ObjectHeader.decode(
      Uint8List.sublistView(bytes, 0, ObjectFormat.objectHeaderSize),
    );
    final r = ByteReader(
      Uint8List.sublistView(
        bytes,
        ObjectFormat.objectHeaderSize,
        ObjectFormat.partHeaderSize,
      ),
    );
    final partIndex = r.u32();
    final partCount = r.u32();
    final first = r.u64();
    if (partCount < 1 || partCount > ObjectFormat.maxPartCount) {
      throw const MalformedDataException('bad part_count');
    }
    if (partIndex >= partCount) {
      throw const MalformedDataException('part_index >= part_count');
    }
    if (first != partIndex * ObjectFormat.chunksPerPart) {
      throw const MalformedDataException('bad first_chunk_index');
    }
    return PartHeader(
      object: object,
      partIndex: partIndex,
      partCount: partCount,
      firstChunkIndex: first,
    );
  }
}

/// Telegram document name of a part: `<object_id hex>.<part_index>.mnm`
/// (CRYPTO-5.4-a).
String partFileName(Uint8List objectId, int partIndex) =>
    '${hexOf(objectId)}.$partIndex.mnm';
