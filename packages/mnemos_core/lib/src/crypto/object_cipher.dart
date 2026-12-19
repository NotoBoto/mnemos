/// Encrypted objects: STREAM over XChaCha20-Poly1305 with 1 MiB segments,
/// split into Telegram parts (CRYPTO_SPEC.md, section 5).
///
/// Encryption streams from `Stream<List<int>>` and keeps at most one segment
/// in memory; decryption reads any segment on its own (random access) and
/// any byte range `[from, to)`.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';

import '../format/part_header.dart';
import 'bytes.dart';
import 'errors.dart';
import 'key_hierarchy.dart';
import 'padme.dart';
import 'primitives.dart';

/// Sizes of segments and parts of an object whose plaintext (including
/// padding) is [totalLength] bytes long (CRYPTO-5.1-a, CRYPTO-5.2-a).
final class ObjectLayout {
  ObjectLayout(this.totalLength) {
    if (totalLength < 0 || totalLength > ObjectFormat.maxObjectSize) {
      throw const MalformedDataException('object size out of range');
    }
  }

  /// Rebuilds the layout from the number of parts and the byte length of the
  /// last part file (how a reader learns the padded length, CRYPTO-5.6-a).
  factory ObjectLayout.fromParts(int partCount, int lastPartLength) {
    if (partCount < 1 || partCount > ObjectFormat.maxPartCount) {
      throw const MalformedDataException('bad part count');
    }
    final payload = lastPartLength - ObjectFormat.partHeaderSize;
    if (payload < ObjectFormat.segmentOverhead) {
      throw const MalformedDataException('last part too short');
    }
    final full = payload ~/ ObjectFormat.encryptedChunkSize;
    final rem = payload % ObjectFormat.encryptedChunkSize;
    if (rem != 0 && rem < ObjectFormat.segmentOverhead) {
      throw const MalformedDataException('last part has a broken segment');
    }
    final chunksInLast = full + (rem == 0 ? 0 : 1);
    if (chunksInLast > ObjectFormat.chunksPerPart ||
        (partCount > 1 && chunksInLast == 0)) {
      throw const MalformedDataException('bad last part length');
    }
    final lastPlain = rem == 0
        ? ObjectFormat.chunkSize
        : rem - ObjectFormat.segmentOverhead;
    final chunkCount =
        (partCount - 1) * ObjectFormat.chunksPerPart + chunksInLast;
    final layout = ObjectLayout(
      (chunkCount - 1) * ObjectFormat.chunkSize + lastPlain,
    );
    // A total that is a multiple of 1 MiB uses a full final segment, never an
    // extra empty one (CRYPTO-5.1-a); so an empty last segment is only valid
    // for an empty object.
    if (layout.chunkCount != chunkCount || layout.partCount != partCount) {
      throw const MalformedDataException('non-canonical segment layout');
    }
    return layout;
  }

  final int totalLength;

  /// `max(1, ⌈T / 1 MiB⌉)` (CRYPTO-5.1-a).
  int get chunkCount => totalLength == 0
      ? 1
      : (totalLength + ObjectFormat.chunkSize - 1) ~/ ObjectFormat.chunkSize;

  int get lastChunk => chunkCount - 1;

  /// `⌈chunks / 1984⌉` (CRYPTO-5.2-a).
  int get partCount =>
      (chunkCount + ObjectFormat.chunksPerPart - 1) ~/
      ObjectFormat.chunksPerPart;

  int chunkLength(int i) {
    _checkChunk(i);
    if (i < lastChunk) return ObjectFormat.chunkSize;
    return totalLength - lastChunk * ObjectFormat.chunkSize;
  }

  int partOfChunk(int i) {
    _checkChunk(i);
    return i ~/ ObjectFormat.chunksPerPart;
  }

  int chunksInPart(int p) {
    final first = p * ObjectFormat.chunksPerPart;
    final end = (first + ObjectFormat.chunksPerPart).clamp(0, chunkCount);
    return end - first;
  }

  /// Byte offset of encrypted segment [i] inside its part file.
  int chunkOffsetInPart(int i) =>
      ObjectFormat.partHeaderSize +
      (i - partOfChunk(i) * ObjectFormat.chunksPerPart) *
          ObjectFormat.encryptedChunkSize;

  int partLength(int p) {
    final n = chunksInPart(p);
    final lastIndex = p * ObjectFormat.chunksPerPart + n - 1;
    return ObjectFormat.partHeaderSize +
        (n - 1) * ObjectFormat.encryptedChunkSize +
        chunkLength(lastIndex) +
        ObjectFormat.segmentOverhead;
  }

  void _checkChunk(int i) {
    if (i < 0 || i >= chunkCount) {
      throw CryptoUsageError('segment index out of range');
    }
  }
}

/// A piece of encrypted output: bytes to append to part file [partIndex].
/// Pieces arrive in order: the 96-byte header of a part, then its segments.
final class PartChunk {
  const PartChunk(this.partIndex, this.bytes);

  final int partIndex;
  final Uint8List bytes;
}

/// Nonce of segment [index]: `nonce_prefix(16) || chunk_index(u64)`
/// (CRYPTO-5.1-b).
Uint8List segmentNonce(Uint8List noncePrefix, int index) =>
    concatBytes([noncePrefix, u64(index)]);

/// AD of segment [index]: `object_header(80) || chunk_index(u64) ||
/// is_final(u8)` (CRYPTO-5.1-b). The header carries the `padded` flag, so
/// removing it breaks every segment (CRYPTO-5.6-d).
Uint8List segmentAd(Uint8List objectHeader, int index, bool isFinal) =>
    concatBytes([objectHeader, u64(index), u8(isFinal ? 1 : 0)]);

/// `key_commit = BLAKE2b-256(key = CmK, "mnms_cmt" || object_id ||
/// nonce_prefix)` (CRYPTO-5.3-a).
/// `part_hash` (CRYPTO-5.3-c): BLAKE2b-256 of a whole part file. It commits
/// to the ciphertext, which `key_commit` does not: anyone holding FK can
/// build a different object with the same header ("twin").
Uint8List partHash(CryptoPrimitives crypto, Uint8List partFile) =>
    crypto.blake2b(partFile);

/// CRYPTO-5.3-c: checks a fully downloaded part against the `part_hash`
/// from the index, the caption or the share manifest. Throws
/// [IntegrityException] on mismatch; the part must not be used.
void verifyPartHash(
  CryptoPrimitives crypto,
  Uint8List partFile,
  Uint8List expected,
) {
  if (expected.length != 32 ||
      !crypto.constantTimeEquals(partHash(crypto, partFile), expected)) {
    throw const IntegrityException('part_hash does not match');
  }
}

Uint8List computeKeyCommit(
  CryptoPrimitives crypto,
  SecureKey commitKey,
  Uint8List objectId,
  Uint8List noncePrefix,
) => crypto.blake2b(
  concatBytes([label(KdfContext.commit), objectId, noncePrefix]),
  key: commitKey,
);

/// Writes encrypted objects.
final class ObjectEncryptor {
  ObjectEncryptor(this.crypto);

  final CryptoPrimitives crypto;

  /// A header for a new object: fresh random `object_id` and `nonce_prefix`
  /// (INVARIANTS.md rule 5) and `key_commit` for [fk].
  ObjectHeader newHeader({
    required SecureKey fk,
    required ObjectType type,
    required bool padded,
  }) {
    // CRYPTO-5.6-e: everything except user files is always padded.
    final pad = type.alwaysPadded || padded;
    final objectId = crypto.randomBytes(ObjectFormat.objectIdSize);
    final noncePrefix = crypto.randomBytes(ObjectFormat.noncePrefixSize);
    final keys = FileKeys.derive(crypto, fk);
    try {
      return ObjectHeader(
        type: type,
        padded: pad,
        objectId: objectId,
        noncePrefix: noncePrefix,
        keyCommit: computeKeyCommit(
          crypto,
          keys.commitKey,
          objectId,
          noncePrefix,
        ),
      );
    } finally {
      keys.dispose();
    }
  }

  /// Total plaintext length (with padding) of an object with [dataLength]
  /// bytes of data.
  static int totalLengthFor(int dataLength, {required bool padded}) =>
      padded ? paddedTotalLength(dataLength) : dataLength;

  /// Encrypts [data] (exactly [dataLength] bytes) as object [header].
  ///
  /// The stream fails with [CryptoUsageError] if [data] is longer or shorter
  /// than [dataLength]; the output is then incomplete and must be discarded.
  /// With [fromPart] > 0 only parts from that one on are produced and
  /// [data] starts at plaintext offset `fromPart × 1984 MiB`; the bytes are
  /// the same as in a full run (resuming an upload, SYNC-4.3-d). The part
  /// must start inside the data, not in the padding.
  /// [totalLengthOverride] exists only to build the split-tail test vector
  /// (CRYPTO-5.6-b); production code never passes it.
  Stream<PartChunk> encrypt({
    required SecureKey fk,
    required ObjectHeader header,
    required int dataLength,
    required Stream<List<int>> data,
    int? totalLengthOverride,
    int fromPart = 0,
  }) async* {
    if (header.type.alwaysPadded && !header.padded) {
      // CRYPTO-5.6-e: non-file types are always padded.
      throw const CryptoUsageError('this object type must be padded');
    }
    // CRYPTO-5.7-b: a container holds at most 128 MiB of data, one part.
    if (header.type == ObjectType.container &&
        dataLength > ObjectFormat.maxContainerSize) {
      throw const CryptoUsageError('container over 128 MiB');
    }
    var total = totalLengthFor(dataLength, padded: header.padded);
    if (totalLengthOverride != null) {
      if (!header.padded || totalLengthOverride < dataLength + 8) {
        throw const CryptoUsageError('bad total length override');
      }
      total = totalLengthOverride;
    }
    final layout = ObjectLayout(total);
    final startOffset =
        fromPart * ObjectFormat.chunksPerPart * ObjectFormat.chunkSize;
    if (fromPart < 0 ||
        fromPart >= layout.partCount ||
        (fromPart > 0 && startOffset > dataLength)) {
      throw const CryptoUsageError('bad fromPart');
    }
    final keys = FileKeys.derive(crypto, fk);
    final expectedCommit = computeKeyCommit(
      crypto,
      keys.commitKey,
      header.objectId,
      header.noncePrefix,
    );
    if (!crypto.constantTimeEquals(expectedCommit, header.keyCommit)) {
      keys.dispose();
      // A header made for another FK would give an unreadable object.
      throw const CryptoUsageError('header key_commit does not match fk');
    }
    final headerBytes = header.encode();
    final writer = _SegmentWriter(
      crypto,
      keys.contentKey,
      header,
      headerBytes,
      layout,
      fromPart * ObjectFormat.chunksPerPart,
    );
    try {
      yield* Stream.fromIterable(writer.start());
      var consumed = startOffset;
      await for (final piece in data) {
        consumed += piece.length;
        if (consumed > dataLength) {
          throw const CryptoUsageError('data is longer than dataLength');
        }
        yield* Stream.fromIterable(writer.feed(piece));
      }
      if (consumed != dataLength) {
        throw const CryptoUsageError('data is shorter than dataLength');
      }
      if (header.padded) {
        // data || zeros || data_length(u64) (CRYPTO-5.6-a).
        var zeros = total - dataLength - paddingTailSize;
        while (zeros > 0) {
          final n = zeros < ObjectFormat.chunkSize
              ? zeros
              : ObjectFormat.chunkSize;
          yield* Stream.fromIterable(writer.feed(Uint8List(n)));
          zeros -= n;
        }
        yield* Stream.fromIterable(writer.feed(paddingTail(dataLength)));
      }
      yield* Stream.fromIterable(writer.finish());
    } finally {
      keys.dispose();
    }
  }
}

final class _SegmentWriter {
  _SegmentWriter(
    this.crypto,
    this.key,
    this.header,
    this.headerBytes,
    this.layout, [
    this._index = 0,
  ]) : _buf = Uint8List(layout.chunkLength(_index));

  final CryptoPrimitives crypto;
  final SecureKey key;
  final ObjectHeader header;
  final Uint8List headerBytes;
  final ObjectLayout layout;
  Uint8List _buf;
  int _fill = 0;
  int _index;

  List<PartChunk> start() => [_partHeader(layout.partOfChunk(_index))];

  PartChunk _partHeader(int part) => PartChunk(
    part,
    PartHeader(
      object: header,
      partIndex: part,
      partCount: layout.partCount,
      firstChunkIndex: part * ObjectFormat.chunksPerPart,
    ).encode(),
  );

  List<PartChunk> feed(List<int> bytes) {
    final out = <PartChunk>[];
    var offset = 0;
    while (offset < bytes.length) {
      // Non-final full segments are emitted at once, so a full buffer here is
      // the final segment: any more input is a caller bug.
      if (_index >= layout.chunkCount || _fill == _buf.length) {
        throw const CryptoUsageError('more plaintext than the layout');
      }
      final n = (bytes.length - offset).clamp(0, _buf.length - _fill);
      _buf.setRange(_fill, _fill + n, bytes, offset);
      _fill += n;
      offset += n;
      if (_fill == _buf.length && _index < layout.lastChunk) {
        out.addAll(_emit());
      }
    }
    return out;
  }

  List<PartChunk> finish() {
    if (_index != layout.lastChunk || _fill != _buf.length) {
      throw const CryptoUsageError('plaintext does not match the layout');
    }
    return _emit();
  }

  List<PartChunk> _emit() {
    final i = _index;
    final isFinal = i == layout.lastChunk;
    final ct = crypto.aeadEncrypt(
      key: key,
      nonce: segmentNonce(header.noncePrefix, i),
      plaintext: _buf,
      ad: segmentAd(headerBytes, i, isFinal),
    );
    final part = layout.partOfChunk(i);
    final out = <PartChunk>[PartChunk(part, ct)];
    wipe(_buf);
    _index++;
    _fill = 0;
    if (!isFinal) {
      _buf = Uint8List(layout.chunkLength(_index));
      final nextPart = layout.partOfChunk(_index);
      if (nextPart != part) out.add(_partHeader(nextPart));
    }
    return out;
  }
}

/// Random-access source of an object's part files (Telegram, cache, mirror).
abstract interface class PartSource {
  /// Byte length of part file [partIndex].
  Future<int> partLength(int partIndex);

  /// Reads [length] bytes of part file [partIndex] starting at [offset].
  Future<Uint8List> read(int partIndex, int offset, int length);
}

/// [PartSource] over part files held in memory.
final class MemoryPartSource implements PartSource {
  MemoryPartSource(this.parts);

  final List<Uint8List> parts;

  @override
  Future<int> partLength(int partIndex) async => _part(partIndex).length;

  @override
  Future<Uint8List> read(int partIndex, int offset, int length) async {
    final p = _part(partIndex);
    if (offset < 0 || length < 0 || offset + length > p.length) {
      throw const MalformedDataException('part is shorter than expected');
    }
    return Uint8List.sublistView(p, offset, offset + length);
  }

  Uint8List _part(int i) {
    if (i < 0 || i >= parts.length) {
      throw const MalformedDataException('part is missing');
    }
    return parts[i];
  }
}

/// Reads one encrypted object.
///
/// [open] checks the header and `key_commit` before any decryption
/// (CRYPTO-5.3-a). Every segment is authenticated on its own with its index
/// and `is_final` in nonce and AD (CRYPTO-5.1-b, CRYPTO-5.1-c).
final class ObjectReader {
  ObjectReader._(
    this._crypto,
    this._keys,
    this._source,
    this.header,
    this._headerBytes,
    this.layout,
    this.dataLength,
  );

  /// Opens an object.
  ///
  /// - [dataLength]: the real length from the index or caption (`size`).
  /// - [partCount]: number of parts the index lists for the object.
  /// - [expectedObjectId], [expectedType]: what the index says the object is;
  ///   a part of another object is rejected.
  ///
  /// The caller keeps ownership of [fk]; call [close] when done.
  static Future<ObjectReader> open({
    required CryptoPrimitives crypto,
    required SecureKey fk,
    required PartSource source,
    required int dataLength,
    required int partCount,
    Uint8List? expectedObjectId,
    ObjectType? expectedType,
  }) async {
    if (dataLength < 0 || dataLength > ObjectFormat.maxObjectSize) {
      throw const MalformedDataException('object size out of range');
    }
    final first = PartHeader.decode(
      await source.read(0, 0, ObjectFormat.partHeaderSize),
    );
    final h = first.object;
    if (expectedObjectId != null && !bytesEqual(expectedObjectId, h.objectId)) {
      throw const MalformedDataException('part belongs to another object');
    }
    if (expectedType != null && expectedType != h.type) {
      throw const MalformedDataException('unexpected object type');
    }
    final keys = FileKeys.derive(crypto, fk);
    try {
      // CRYPTO-5.3-a: key commitment, constant time, before any decryption.
      final commit = computeKeyCommit(
        crypto,
        keys.commitKey,
        h.objectId,
        h.noncePrefix,
      );
      if (!crypto.constantTimeEquals(commit, h.keyCommit)) {
        throw const WrongKeyException();
      }
      if (first.partCount != partCount) {
        throw const MalformedDataException('part count differs from index');
      }
      final layout = ObjectLayout.fromParts(
        partCount,
        await source.partLength(partCount - 1),
      );
      // Size from the index must match the parts (CRYPTO-5.1-c, 5.6-c).
      if (h.padded) {
        if (layout.totalLength < dataLength + paddingTailSize) {
          throw const IntegrityException('object shorter than its size');
        }
      } else if (layout.totalLength != dataLength) {
        throw const IntegrityException('object length differs from its size');
      }
      // Part 0 is checked here in full, as [_verifyPart] would, so that its
      // header is not downloaded a second time (one request less for every
      // file read from a container; review A of PR #103).
      if (first.partIndex != 0) {
        throw const MalformedDataException('part from another object');
      }
      if (await source.partLength(0) != layout.partLength(0)) {
        throw const MalformedDataException('part has a wrong length');
      }
      final reader = ObjectReader._(
        crypto,
        keys,
        source,
        h,
        h.encode(),
        layout,
        dataLength,
      ).._verifiedParts[0] = true;
      return reader;
    } catch (_) {
      keys.dispose();
      rethrow;
    }
  }

  final CryptoPrimitives _crypto;
  final FileKeys _keys;
  final PartSource _source;
  final ObjectHeader header;
  final Uint8List _headerBytes;
  final ObjectLayout layout;

  /// Real length of the data (without padding).
  final int dataLength;

  final Map<int, bool> _verifiedParts = {};
  bool _closed = false;

  /// Checks the header of part [p] against part 0 (CRYPTO-5.3-b).
  Future<void> _verifyPart(int p) async {
    if (_verifiedParts[p] ?? false) return;
    final ph = PartHeader.decode(
      await _source.read(p, 0, ObjectFormat.partHeaderSize),
    );
    // The header holds key_commit: constant-time comparison (CRYPTO-2-c).
    if (!_crypto.constantTimeEquals(ph.object.encode(), _headerBytes) ||
        ph.partIndex != p ||
        ph.partCount != layout.partCount) {
      throw const MalformedDataException('part from another object');
    }
    final expected = layout.partLength(p);
    if (await _source.partLength(p) != expected) {
      throw const MalformedDataException('part has a wrong length');
    }
    _verifiedParts[p] = true;
  }

  /// Decrypts segment [i] (random access). Throws [AuthenticationException]
  /// on any tampering.
  Future<Uint8List> readChunk(int i) async {
    if (_closed) throw const CryptoUsageError('reader is closed');
    final p = layout.partOfChunk(i);
    await _verifyPart(p);
    final ct = await _source.read(
      p,
      layout.chunkOffsetInPart(i),
      layout.chunkLength(i) + ObjectFormat.segmentOverhead,
    );
    // close() may have run during the awaits: the keys are gone.
    if (_closed) throw const CryptoUsageError('reader is closed');
    return _crypto.aeadDecrypt(
      key: _keys.contentKey,
      nonce: segmentNonce(header.noncePrefix, i),
      ciphertext: ct,
      ad: segmentAd(_headerBytes, i, i == layout.lastChunk),
    );
  }

  /// Plaintext bytes `[from, to)` of the data (`0 ≤ from ≤ to ≤ dataLength`).
  /// Bounds are checked at once, not on first listen.
  Stream<Uint8List> readRange(int from, int to) {
    if (from < 0 || to < from || to > dataLength) {
      throw const CryptoUsageError('range out of bounds');
    }
    return _readRange(from, to);
  }

  Stream<Uint8List> _readRange(int from, int to) async* {
    if (from == to) return;
    final firstChunk = from ~/ ObjectFormat.chunkSize;
    final lastChunk = (to - 1) ~/ ObjectFormat.chunkSize;
    for (var i = firstChunk; i <= lastChunk; i++) {
      final plain = await readChunk(i);
      final base = i * ObjectFormat.chunkSize;
      final s = from > base ? from - base : 0;
      final e = to < base + plain.length ? to - base : plain.length;
      yield Uint8List.sublistView(plain, s, e);
    }
  }

  /// For padded objects: checks that the length tail (possibly split over
  /// the last two segments, CRYPTO-5.6-b) equals [dataLength] (CRYPTO-5.6-c).
  Future<void> verifyTail() async {
    if (!header.padded) return;
    final t = layout.totalLength;
    final tail = BytesBuilder(copy: false);
    final firstChunk = (t - paddingTailSize) ~/ ObjectFormat.chunkSize;
    for (var i = firstChunk; i <= layout.lastChunk; i++) {
      final plain = await readChunk(i);
      final base = i * ObjectFormat.chunkSize;
      final s = t - paddingTailSize > base ? t - paddingTailSize - base : 0;
      tail.add(Uint8List.sublistView(plain, s));
    }
    final bytes = tail.takeBytes();
    if (bytes.length != paddingTailSize ||
        ByteReader(bytes).u64() != dataLength) {
      throw const IntegrityException('padding tail differs from size');
    }
  }

  /// The whole data. For padded objects also checks that the padding is
  /// zeros and the tail matches (CRYPTO-5.6-c).
  Stream<Uint8List> readAll() async* {
    if (!header.padded) {
      yield* _readRange(0, dataLength);
      return;
    }
    final t = layout.totalLength;
    final tailStart = t - paddingTailSize;
    final tail = BytesBuilder(copy: false);
    for (var i = 0; i <= layout.lastChunk; i++) {
      final plain = await readChunk(i);
      final base = i * ObjectFormat.chunkSize;
      final end = base + plain.length;
      // data part
      if (base < dataLength) {
        final e = dataLength < end ? dataLength - base : plain.length;
        yield Uint8List.sublistView(plain, 0, e);
      }
      // zero padding part
      final zs = (dataLength > base ? dataLength : base) - base;
      final ze = (tailStart < end ? tailStart : end) - base;
      for (var j = zs; j < ze; j++) {
        if (plain[j] != 0) {
          throw const IntegrityException('non-zero padding');
        }
      }
      if (end > tailStart) {
        final s = tailStart > base ? tailStart - base : 0;
        tail.add(Uint8List.sublistView(plain, s));
      }
    }
    final bytes = tail.takeBytes();
    if (ByteReader(bytes).u64() != dataLength) {
      throw const IntegrityException('padding tail differs from size');
    }
  }

  /// Wipes the derived keys.
  void close() {
    if (_closed) return;
    _closed = true;
    _keys.dispose();
  }
}

/// Result of [reencryptObject]: a brand-new object for `object.reencrypt`
/// (CRYPTO-4.5-c).
final class ReencryptedObject {
  ReencryptedObject(this.fk, this.header, this.parts);

  /// New random FK; the caller owns it.
  final SecureKey fk;

  /// New header: new `object_id` and `nonce_prefix` (INVARIANTS.md rule 5).
  final ObjectHeader header;

  final Stream<PartChunk> parts;
}

/// Re-encrypts an opened object under a NEW random FK, `object_id` and
/// `nonce_prefix` (CRYPTO-4.5-c, step 1). The data is streamed segment by
/// segment and verified on the way (padding tail included).
ReencryptedObject reencryptObject(CryptoPrimitives crypto, ObjectReader old) {
  final fk = crypto.randomKey();
  final enc = ObjectEncryptor(crypto);
  final ObjectHeader header;
  try {
    header = enc.newHeader(
      fk: fk,
      type: old.header.type,
      padded: old.header.padded,
    );
  } catch (_) {
    fk.dispose();
    rethrow;
  }
  return ReencryptedObject(
    fk,
    header,
    enc.encrypt(
      fk: fk,
      header: header,
      dataLength: old.dataLength,
      data: old.readAll(),
    ),
  );
}
