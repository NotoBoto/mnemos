/// Containers of small files, object type 7 (CRYPTO_SPEC.md, section 5.7).
///
/// A container is an ordinary object (sections 5.1–5.6) with its own FK.
/// Its plaintext is `dir_len(u32) || dir || obj_1 || … || obj_n`: a CBOR
/// directory and ready-made one-part file objects (type 1), each with its
/// own FK, `object_id` and `nonce_prefix` (CRYPTO-5.7-b, CRYPTO-5.7-e).
///
/// This file is the format only: building and parsing the plaintext, the
/// strict checks of the directory and of a nested object, reading one file
/// by a range of container segments and the byte-for-byte check of a
/// repack. When a file goes into a container is up to the index rules
/// (INDEX_SYNC_SPEC.md, section 4.5).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';

import '../crypto/bytes.dart';
import '../crypto/errors.dart';
import '../crypto/key_hierarchy.dart';
import '../crypto/object_cipher.dart';
import '../crypto/padme.dart';
import '../crypto/primitives.dart';
import 'cbor.dart';
import 'part_header.dart';

/// Limits of the container format (CRYPTO-5.7-b, CRYPTO-5.7-c).
abstract final class ContainerFormat {
  /// Directory version `v`.
  static const version = 1;

  /// Entries of one directory: 1…4096.
  static const maxEntries = 4096;

  /// `dir_len`: 1…16 MiB.
  static const maxDirLength = 16 * 1024 * 1024;

  /// The `dir_len` field itself.
  static const dirLenSize = 4;

  /// Smallest nested object: a part header and one empty segment.
  static const minNestedLength =
      ObjectFormat.partHeaderSize + ObjectFormat.segmentOverhead;

  /// Path in an entry: at most 4096 bytes of UTF-8, never truncated.
  static const maxPathBytes = 4096;

  /// MIME of a container caption (CRYPTO-7-f).
  static const captionMime = 'application/octet-stream';
}

/// One file of a container: a row of its directory (CRYPTO-5.7-c).
final class ContainerEntry {
  ContainerEntry({
    required this.objectId,
    required this.fk,
    required this.off,
    required this.len,
    required this.size,
    required this.mtime,
    required this.mime,
    this.path,
    this.cid,
    this.hidden = false,
  });

  /// `o`: `object_id` of the nested object.
  final Uint8List objectId;

  /// `k`: its raw FK (32 bytes). The directory is inside the container,
  /// encrypted with the container FK.
  final Uint8List fk;

  /// `off`: offset of the nested object in the container plaintext.
  final int off;

  /// `len`: length of the nested object (header and all segments).
  final int len;

  /// `s`: real length of the file, without padding.
  final int size;

  /// `m`: modification time, ms since 1970, signed (CRYPTO-7-e).
  final int mtime;

  /// `mi`.
  final String mime;

  /// `p`: folder and name at upload time; optional, never truncated.
  final String? path;

  /// `c`: `cid` (section 8); optional.
  final Uint8List? cid;

  /// `hd`: the file was uploaded as a hidden one (CRYPTO-7-g).
  final bool hidden;

  Map<Object, Object?> _toCbor() => {
    'o': objectId,
    'k': fk,
    'off': off,
    'len': len,
    's': size,
    'm': mtime,
    'mi': mime,
    'p': ?path,
    'c': ?cid,
    if (hidden) 'hd': true,
  };
}

/// What a writer knows about a file before the offsets are fixed: an entry
/// without `off`.
final class ContainerItem {
  ContainerItem({
    required this.objectId,
    required this.fk,
    required this.len,
    required this.size,
    required this.mtime,
    required this.mime,
    this.path,
    this.cid,
    this.hidden = false,
  });

  final Uint8List objectId;
  final Uint8List fk;
  final int len;
  final int size;
  final int mtime;
  final String mime;
  final String? path;
  final Uint8List? cid;
  final bool hidden;

  ContainerEntry _entry(int off) => ContainerEntry(
    objectId: objectId,
    fk: fk,
    off: off,
    len: len,
    size: size,
    mtime: mtime,
    mime: mime,
    path: path,
    cid: cid,
    hidden: hidden,
  );
}

/// The directory of a container (CRYPTO-5.7-b, CRYPTO-5.7-c).
final class ContainerDirectory {
  ContainerDirectory._(this.entries, this.bytes);

  /// Entries in the order of `off`.
  final List<ContainerEntry> entries;

  /// The encoded directory (`dir`, `dir_len` bytes).
  final Uint8List bytes;

  int get dirLength => bytes.length;

  /// Length of the container plaintext without padding.
  int get plaintextLength => entries.last.off + entries.last.len;

  /// `dir_len(u32) || dir`: the start of the container plaintext.
  Uint8List get prefix => concatBytes([u32(bytes.length), bytes]);

  /// Builds the directory for [items] in this order, finding `dir_len` by
  /// re-encoding until the length is stable (CRYPTO-5.7-b): offsets depend
  /// on the length and the length on the offsets; the length only grows
  /// and is bounded, so the loop ends. The directory is never padded with
  /// zeros (CRYPTO-7-a). The result is decoded back with [decode], so the
  /// writer never writes what a reader refuses. Throws [CryptoUsageError]
  /// on a writer bug: no items or more than 4096, a repeated `object_id` or
  /// FK, a field the reader refuses (a path over 4096 bytes, a date beyond
  /// ±8.64·10^15 ms, a wrong length...), a container over 128 MiB or a
  /// directory over 16 MiB.
  static ContainerDirectory build(List<ContainerItem> items) {
    if (items.isEmpty || items.length > ContainerFormat.maxEntries) {
      throw const CryptoUsageError('a container holds 1…4096 files');
    }
    final ids = <String>{};
    final keys = <String>{};
    for (final it in items) {
      // CRYPTO-5.7-e: every nested object has its own random FK and
      // object_id; a repeat is a writer bug.
      if (!ids.add(hexOf(it.objectId)) || !keys.add(hexOf(it.fk))) {
        throw const CryptoUsageError('repeated object_id or FK in container');
      }
    }
    var dirLen = 0;
    while (true) {
      var off = ContainerFormat.dirLenSize + dirLen;
      final entries = <ContainerEntry>[];
      for (final it in items) {
        entries.add(it._entry(off));
        off += it.len;
      }
      final Uint8List enc;
      try {
        enc = _encode(entries);
      } on ArgumentError catch (e) {
        // An integer beyond 2^53 - 1 (CRYPTO-7-a).
        throw CryptoUsageError('bad container field: ${e.message}');
      }
      if (enc.length == dirLen) {
        // The writer checks what it wrote with the reader's own rules
        // (CRYPTO-5.7-c): a field the reader refuses would make the whole
        // directory unreadable, with every neighbour of the bad entry.
        try {
          decode(enc, plaintextLength: off);
        } on MnemosCryptoException catch (e) {
          throw CryptoUsageError('bad container: ${e.message}');
        }
        return ContainerDirectory._(List.unmodifiable(entries), enc);
      }
      if (enc.length < dirLen) {
        // Cannot happen: CBOR lengths do not shrink as offsets grow.
        throw StateError('container directory length went down');
      }
      dirLen = enc.length;
      if (dirLen > ContainerFormat.maxDirLength) {
        throw const CryptoUsageError('container directory over 16 MiB');
      }
    }
  }

  static Uint8List _encode(List<ContainerEntry> entries) => cborEncode({
    'v': ContainerFormat.version,
    'e': [for (final e in entries) e._toCbor()],
  });

  /// Strict decoding of `dir` of a container whose plaintext without
  /// padding is [plaintextLength] bytes (CRYPTO-5.7-b, CRYPTO-5.7-c):
  /// deterministic CBOR (CRYPTO-7-a), `v` looked at first (`v ≠ 1` —
  /// [NeedsNewerVersionException]), known keys only, right types, entries
  /// back to back from `4 + dir_len` to the end of the plaintext.
  static ContainerDirectory decode(
    Uint8List dir, {
    required int plaintextLength,
  }) {
    if (dir.isEmpty || dir.length > ContainerFormat.maxDirLength) {
      throw const MalformedDataException('container: bad dir_len');
    }
    if (plaintextLength < 0 ||
        plaintextLength > ObjectFormat.maxContainerSize ||
        ContainerFormat.dirLenSize + dir.length > plaintextLength) {
      throw const MalformedDataException('container: dir_len past the end');
    }
    final v = cborDecode(dir);
    if (v is! Map<Object, Object?>) {
      throw const MalformedDataException('container: directory not a map');
    }
    // `v` before the other keys: a newer directory may change them.
    final version = v['v'];
    if (version is! int) {
      throw const MalformedDataException('container: bad v');
    }
    if (version != ContainerFormat.version) {
      throw NeedsNewerVersionException('container directory version $version');
    }
    for (final k in v.keys) {
      if (k != 'v' && k != 'e') {
        throw const MalformedDataException('container: unknown key');
      }
    }
    final list = v['e'];
    if (list is! List<Object?>) {
      throw const MalformedDataException('container: bad e');
    }
    if (list.isEmpty || list.length > ContainerFormat.maxEntries) {
      throw const MalformedDataException('container: 1…4096 entries');
    }
    final entries = [for (final e in list) _entryOf(e)];
    _check(entries, dir.length, plaintextLength);
    return ContainerDirectory._(List.unmodifiable(entries), dir);
  }

  static const _knownEntryKeys = {
    'o',
    'k',
    'off',
    'len',
    's',
    'm',
    'mi',
    'p',
    'c',
    'hd',
  };

  static ContainerEntry _entryOf(Object? e) {
    if (e is! Map<Object, Object?>) {
      throw const MalformedDataException('container: entry not a map');
    }
    for (final k in e.keys) {
      if (!_knownEntryKeys.contains(k)) {
        throw const MalformedDataException('container: unknown entry key');
      }
    }
    T req<T>(String k) {
      final x = e[k];
      if (x is! T) throw MalformedDataException('container: bad field $k');
      return x;
    }

    // An optional field may be absent, never null (CRYPTO-5.7-c).
    T? opt<T>(String k) => e.containsKey(k) ? req<T>(k) : null;

    final hd = opt<bool>('hd');
    if (hd == false) {
      throw const MalformedDataException('container: hd must be absent');
    }
    final entry = ContainerEntry(
      objectId: req<Uint8List>('o'),
      fk: req<Uint8List>('k'),
      off: req<int>('off'),
      len: req<int>('len'),
      size: req<int>('s'),
      mtime: req<int>('m'),
      mime: req<String>('mi'),
      path: opt<String>('p'),
      cid: opt<Uint8List>('c'),
      hidden: hd ?? false,
    );
    if (entry.objectId.length != ObjectFormat.objectIdSize ||
        entry.fk.length != 32 ||
        (entry.cid != null && entry.cid!.length != 32)) {
      throw const MalformedDataException('container: bad field length');
    }
    // `s ≤ len − 112`: a nested object holds at least its header, one tag
    // and the data (adversary of PR #103, item 4; CRYPTO-5.7-c).
    if (entry.off < 0 ||
        entry.len < ContainerFormat.minNestedLength ||
        entry.size < 0 ||
        entry.size > ObjectFormat.maxObjectSize ||
        entry.size > entry.len - ContainerFormat.minNestedLength) {
      throw const MalformedDataException('container: field out of range');
    }
    if (entry.mtime < -maxUserDateMs || entry.mtime > maxUserDateMs) {
      throw const MalformedDataException('container: mtime out of range');
    }
    if (entry.path != null &&
        utf8.encode(entry.path!).length > ContainerFormat.maxPathBytes) {
      throw const MalformedDataException('container: path over 4096 bytes');
    }
    return entry;
  }

  /// Rules between entries (CRYPTO-5.7-c): distinct `o`; ascending `off`,
  /// the first at `4 + dir_len`, each next at `off + len` of the previous,
  /// the last ending at the end of the plaintext (no gap, no overlap, no
  /// tail).
  static void _check(List<ContainerEntry> entries, int dirLen, int total) {
    if (total > ObjectFormat.maxContainerSize) {
      throw const MalformedDataException('container over 128 MiB');
    }
    final ids = <String>{};
    var expected = ContainerFormat.dirLenSize + dirLen;
    for (final e in entries) {
      if (!ids.add(hexOf(e.objectId))) {
        throw const MalformedDataException('container: repeated o');
      }
      if (e.off != expected) {
        throw const MalformedDataException('container: gap or overlap');
      }
      expected = e.off + e.len;
    }
    if (expected != total) {
      throw const MalformedDataException('container: tail after last entry');
    }
  }
}

/// The plaintext of a container without padding, parsed
/// (CRYPTO-5.7-b): what [ObjectReader.readAll] gives for a whole container
/// that has passed its `part_hash` check (CRYPTO-5.3-c).
final class ContainerPlaintext {
  ContainerPlaintext._(this.bytes, this.directory);

  /// Parses and checks `dir_len` and the directory (CRYPTO-5.7-b,
  /// CRYPTO-5.7-c). Nested objects are checked one by one with
  /// [openNestedObject] (CRYPTO-5.7-d).
  factory ContainerPlaintext.parse(Uint8List plaintext) {
    if (plaintext.length > ObjectFormat.maxContainerSize) {
      throw const MalformedDataException('container over 128 MiB');
    }
    if (plaintext.length < ContainerFormat.dirLenSize) {
      throw const MalformedDataException('container shorter than dir_len');
    }
    final dirLen = ByteReader(
      Uint8List.sublistView(plaintext, 0, ContainerFormat.dirLenSize),
    ).u32();
    if (dirLen < 1 ||
        dirLen > ContainerFormat.maxDirLength ||
        ContainerFormat.dirLenSize + dirLen > plaintext.length) {
      throw const MalformedDataException('container: bad dir_len');
    }
    final dir = ContainerDirectory.decode(
      Uint8List.sublistView(
        plaintext,
        ContainerFormat.dirLenSize,
        ContainerFormat.dirLenSize + dirLen,
      ),
      plaintextLength: plaintext.length,
    );
    return ContainerPlaintext._(plaintext, dir);
  }

  /// Assembles `dir_len || dir || obj_1 || … || obj_n` (CRYPTO-5.7-b).
  /// Each of [nested] is checked against its item: one part of type 1 with
  /// that `object_id`, `len` bytes long, and `key_commit` matching the FK
  /// of the item (CRYPTO-5.7-d); a mismatch is a writer bug
  /// ([CryptoUsageError]). The repack of a container (SYNC-7.3-d) passes
  /// `checkKeys: false`: it copies bytes that were written long ago, and a
  /// file whose `k` does not open it moves all the same (never dropped,
  /// INVARIANTS.md rules 16, 20), as `«Открытие вложенных объектов»` says.
  factory ContainerPlaintext.assemble(
    CryptoPrimitives crypto,
    List<(ContainerItem, Uint8List)> nested, {
    bool checkKeys = true,
  }) {
    final dir = ContainerDirectory.build([for (final (it, _) in nested) it]);
    for (final (it, bytes) in nested) {
      _checkNestedShape(bytes, it.objectId, it.len, writer: true);
      // The FK of the row opens the nested object: a wrong FK would lose
      // the file for good (adversary of PR #103, item 2).
      if (checkKeys && !_keyCommitMatches(crypto, bytes, it.fk)) {
        throw const CryptoUsageError('nested object: FK does not match');
      }
    }
    final out = Uint8List(dir.plaintextLength);
    out.setRange(0, ContainerFormat.dirLenSize, u32(dir.dirLength));
    out.setRange(ContainerFormat.dirLenSize, dir.entries.first.off, dir.bytes);
    for (var i = 0; i < nested.length; i++) {
      final e = dir.entries[i];
      out.setRange(e.off, e.off + e.len, nested[i].$2);
    }
    return ContainerPlaintext._(out, dir);
  }

  /// Plaintext without padding.
  final Uint8List bytes;
  final ContainerDirectory directory;

  List<ContainerEntry> get entries => directory.entries;

  /// The bytes of the nested object of [entry]: exactly the `.mnm` document
  /// the file would be on its own (CRYPTO-11-c).
  Uint8List nestedBytes(ContainerEntry entry) =>
      Uint8List.sublistView(bytes, entry.off, entry.off + entry.len);
}

/// Whether the nested object of [entry] has the shape a writer may put into
/// a container (CRYPTO-5.7-d, before any key is used). The repack of a
/// container asks before it assembles the new one: a container with such an
/// entry is not repacked (SYNC-7.3-d, «Записи оглавления и индекс», item 6).
bool nestedShapeOk(ContainerPlaintext plain, ContainerEntry entry) {
  try {
    _checkNestedShape(plain.nestedBytes(entry), entry.objectId, entry.len);
    return true;
  } on MnemosCryptoException {
    return false;
  }
}

/// Shape of a nested object, before any key is used: the part header passes
/// CRYPTO-5.3-b, the type is 1 (a container inside a container or any other
/// type is rejected), one part, the `object_id` of the entry, and [len]
/// bytes (CRYPTO-5.7-d).
void _checkNestedShape(
  Uint8List bytes,
  Uint8List objectId,
  int len, {
  bool writer = false,
}) {
  try {
    if (bytes.length != len) {
      throw const MalformedDataException('nested object: wrong length');
    }
    final ph = PartHeader.decode(bytes);
    if (ph.object.type != ObjectType.file) {
      throw const MalformedDataException('nested object of another type');
    }
    if (ph.partCount != 1) {
      throw const MalformedDataException('nested object of several parts');
    }
    if (!bytesEqual(ph.object.objectId, objectId)) {
      throw const MalformedDataException('nested object_id differs from o');
    }
  } on MnemosCryptoException catch (e) {
    if (writer) throw CryptoUsageError('bad nested object: ${e.message}');
    rethrow;
  }
}

/// Whether `key_commit` in the header of [nested] matches [fk]
/// (CRYPTO-5.3-a), compared in constant time.
bool _keyCommitMatches(
  CryptoPrimitives crypto,
  Uint8List nested,
  Uint8List fk,
) {
  if (fk.length != 32) return false;
  final h = PartHeader.decode(nested).object;
  final key = crypto.secureCopy(fk);
  final keys = FileKeys.derive(crypto, key);
  try {
    return crypto.constantTimeEquals(
      computeKeyCommit(crypto, keys.commitKey, h.objectId, h.noncePrefix),
      h.keyCommit,
    );
  } finally {
    keys.dispose();
    key.dispose();
  }
}

/// Checks a nested object cut out of a container and returns the file
/// (CRYPTO-5.7-d): the shape above, `key_commit` with the FK of the entry
/// (CRYPTO-5.3-a, [WrongKeyException]), the segment layout by the length
/// (CRYPTO-5.1-a), every segment with `is_final` on the last
/// (CRYPTO-5.1-c), and padding with the tail equal to `s` (CRYPTO-5.6-c).
Future<Uint8List> openNestedObject(
  CryptoPrimitives crypto, {
  required Uint8List bytes,
  required Uint8List objectId,
  required Uint8List fk,
  required int size,
}) async {
  if (fk.length != 32) {
    throw const MalformedDataException('nested object: bad FK');
  }
  _checkNestedShape(bytes, objectId, bytes.length);
  final key = crypto.secureCopy(fk);
  try {
    final reader = await ObjectReader.open(
      crypto: crypto,
      fk: key,
      source: MemoryPartSource([bytes]),
      dataLength: size,
      partCount: 1,
      expectedObjectId: objectId,
      expectedType: ObjectType.file,
    );
    try {
      final out = BytesBuilder(copy: false);
      await for (final piece in reader.readAll()) {
        out.add(piece);
      }
      // An empty unpadded file has no data to read: its only (final)
      // segment is still authenticated (CRYPTO-5.1-c).
      if (size == 0 && !reader.header.padded) {
        await reader.readChunk(reader.layout.lastChunk);
      }
      return out.takeBytes();
    } finally {
      reader.close();
    }
  } finally {
    key.dispose();
  }
}

/// [openNestedObject] for an entry of a parsed container. Returns the
/// checked nested object together with the file, so a stand-alone upload
/// for sharing (SHARE-3-e) takes its bytes only from here or from
/// [readContainedFile], after the CRYPTO-5.7-d check.
Future<ContainedFile> openContainerEntry(
  CryptoPrimitives crypto,
  ContainerPlaintext container,
  ContainerEntry entry,
) async {
  final nested = container.nestedBytes(entry);
  final data = await openNestedObject(
    crypto,
    bytes: nested,
    objectId: entry.objectId,
    fk: entry.fk,
    size: entry.size,
  );
  return ContainedFile._(nested, data);
}

/// Expected byte length of the one part of a container whose plaintext
/// without padding is [containerSize] bytes: `96 + T + 16 × segments`, with
/// `T = padme(size + 8)` (CRYPTO-5.7-f, CRYPTO-5.6-a).
int containerPartLength(int containerSize) {
  if (containerSize < 0 || containerSize > ObjectFormat.maxContainerSize) {
    throw const MalformedDataException('container size out of range');
  }
  final layout = ObjectLayout(paddedTotalLength(containerSize));
  if (layout.partCount != 1) {
    throw const MalformedDataException('container of several parts');
  }
  return layout.partLength(0);
}

/// Reads a whole container and parses it (CRYPTO-5.7-b): the part file has
/// the length computed from [containerSize] (one part), is checked against
/// its [partHash] from the index or caption before use (CRYPTO-5.3-c), then
/// decrypted with the header checks of [ObjectReader.open] and parsed by
/// [ContainerPlaintext.parse]. Nested objects are checked one by one with
/// [openContainerEntry] (CRYPTO-5.7-d).
Future<ContainerPlaintext> openContainer(
  CryptoPrimitives crypto, {
  required PartSource source,
  required Uint8List containerObjectId,
  required SecureKey containerFk,
  required int containerSize,
  required Uint8List partHash,
}) async => ContainerPlaintext.parse(
  await _readWholeContainer(
    crypto,
    source: source,
    containerObjectId: containerObjectId,
    containerFk: containerFk,
    containerSize: containerSize,
    partHash: partHash,
  ),
);

/// The plaintext of a whole container without padding, checked against its
/// `part_hash` (CRYPTO-5.3-c), not parsed.
Future<Uint8List> _readWholeContainer(
  CryptoPrimitives crypto, {
  required PartSource source,
  required Uint8List containerObjectId,
  required SecureKey containerFk,
  required int containerSize,
  required Uint8List partHash,
}) async {
  final length = containerPartLength(containerSize);
  if (await source.partLength(0) != length) {
    throw const MalformedDataException('container part has a wrong length');
  }
  final part = await source.read(0, 0, length);
  verifyPartHash(crypto, part, partHash);
  final reader = await ObjectReader.open(
    crypto: crypto,
    fk: containerFk,
    source: MemoryPartSource([part]),
    dataLength: containerSize,
    partCount: 1,
    expectedObjectId: containerObjectId,
    expectedType: ObjectType.container,
  );
  try {
    final out = BytesBuilder(copy: false);
    await for (final piece in reader.readAll()) {
      out.add(piece);
    }
    return out.takeBytes();
  } finally {
    reader.close();
  }
}

/// A container downloaded whole to read several of its files (SYNC-4.5-d).
/// Files are cut out by `off` and `len` of the index, as
/// [readContainedFile] does, so both ways give the same file and the
/// directory is not needed.
final class WholeContainer {
  WholeContainer._(this._plaintext);
  final Uint8List _plaintext;

  /// Reads the container and checks it against its `part_hash`
  /// (CRYPTO-5.3-c); parameters and checks as in [openContainer].
  static Future<WholeContainer> read(
    CryptoPrimitives crypto, {
    required PartSource source,
    required Uint8List containerObjectId,
    required SecureKey containerFk,
    required int containerSize,
    required Uint8List partHash,
  }) async => WholeContainer._(
    await _readWholeContainer(
      crypto,
      source: source,
      containerObjectId: containerObjectId,
      containerFk: containerFk,
      containerSize: containerSize,
      partHash: partHash,
    ),
  );

  /// One file, checked as a nested object before anything of it is given
  /// out (CRYPTO-5.7-d); parameters as in [readContainedFile].
  Future<ContainedFile> file(
    CryptoPrimitives crypto, {
    required int off,
    required int len,
    required Uint8List objectId,
    required Uint8List fk,
    required int size,
  }) async {
    _checkNestedRange(off, len, _plaintext.length);
    final nested = Uint8List.sublistView(_plaintext, off, off + len);
    final data = await openNestedObject(
      crypto,
      bytes: nested,
      objectId: objectId,
      fk: fk,
      size: size,
    );
    return ContainedFile._(nested, data);
  }
}

void _checkNestedRange(int off, int len, int containerSize) {
  if (off < ContainerFormat.dirLenSize + 1 ||
      len < ContainerFormat.minNestedLength ||
      off + len > containerSize) {
    throw const MalformedDataException('nested range outside the container');
  }
}

/// The directory of a container read by ranges, with the `padded` flag of
/// each nested object (the directory does not carry it), keyed by the hex
/// `object_id`.
final class ContainerIndex {
  ContainerIndex._(this.directory, this.padded);

  final ContainerDirectory directory;
  final Map<String, bool> padded;
}

/// Reads the directory of a container by a range of its segments
/// (SYNC-6.5-b, CRYPTO-5.7-f), without downloading the files: first
/// `dir_len`, bounded by `4 + dir_len ≤ s` where [containerSize] is `s` of
/// the caption, before any more segments are read (adversary of PR #103,
/// item 5); then `dir`, parsed with `plaintextLength = s` (CRYPTO-5.7-c).
/// The `padded` flag of a nested object follows from `len` and `s`: the
/// layout of `s` bytes without padding and with Padmé never has the same
/// length (`padme(s + 8) > s`, CRYPTO-5.6-a); an entry matching neither is
/// a damaged directory. The files themselves are not read (they are
/// checked when opened, CRYPTO-5.7-d). Checks the document length and the
/// container header like [readContainedFile]. Throws
/// [MalformedDataException] for a damaged container.
Future<ContainerIndex> readContainerIndex(
  CryptoPrimitives crypto, {
  required PartSource source,
  required Uint8List containerObjectId,
  required SecureKey containerFk,
  required int containerSize,
}) async {
  final expectedLength = containerPartLength(containerSize);
  if (containerSize < ContainerFormat.dirLenSize + 1) {
    throw const MalformedDataException('container shorter than dir_len');
  }
  if (await source.partLength(0) != expectedLength) {
    throw const MalformedDataException('container part has a wrong length');
  }
  final reader = await ObjectReader.open(
    crypto: crypto,
    fk: containerFk,
    source: source,
    dataLength: containerSize,
    partCount: 1,
    expectedObjectId: containerObjectId,
    expectedType: ObjectType.container,
  );
  Future<Uint8List> range(int from, int to) async {
    final out = BytesBuilder(copy: false);
    await for (final piece in reader.readRange(from, to)) {
      out.add(piece);
    }
    return out.takeBytes();
  }

  try {
    final dirLen = ByteReader(await range(0, ContainerFormat.dirLenSize)).u32();
    if (dirLen < 1 ||
        dirLen > ContainerFormat.maxDirLength ||
        ContainerFormat.dirLenSize + dirLen > containerSize) {
      throw const MalformedDataException('container: bad dir_len');
    }
    final directory = ContainerDirectory.decode(
      await range(
        ContainerFormat.dirLenSize,
        ContainerFormat.dirLenSize + dirLen,
      ),
      plaintextLength: containerSize,
    );
    final padded = <String, bool>{};
    for (final e in directory.entries) {
      padded[hexOf(e.objectId)] = nestedPadded(e.size, e.len);
    }
    return ContainerIndex._(directory, padded);
  } finally {
    reader.close();
  }
}

/// Whether a nested object of [len] bytes holding [size] bytes of a file is
/// padded (CRYPTO-5.6-a, CRYPTO-5.7-d); throws [MalformedDataException] when
/// [len] fits neither layout.
bool nestedPadded(int size, int len) {
  int length(bool padded) =>
      ObjectLayout(ObjectEncryptor.totalLengthFor(size, padded: padded))
          .partLength(0);
  if (len == length(false)) return false;
  if (len == length(true)) return true;
  throw const MalformedDataException('nested object of a wrong length');
}

/// One file read out of a container by [readContainedFile].
final class ContainedFile {
  ContainedFile._(this.nestedBytes, this.data);

  /// The nested object: exactly the stand-alone `.mnm` document of the file
  /// (to upload it on its own for sharing, CRYPTO-11-c), already checked.
  final Uint8List nestedBytes;

  /// The file itself.
  final Uint8List data;
}

/// Reads one file of a container by a range of the container's segments
/// (CRYPTO-5.7-f), without the rest of the container, and checks it as a
/// nested object (CRYPTO-5.7-d). There is no way to get the nested bytes
/// without that check (review A of PR #103).
///
/// [source] serves the one part of the container (a Telegram document read
/// by ranges). From the index: [containerObjectId], [containerFk],
/// [containerSize] (`objects.size` of the container), and for the file its
/// [objectId], [fk], [size], [off] and [len] (`container_off`,
/// `container_len`). Checks, in this order: the length of the document
/// equals `96 + T + 16 × segments` (before anything is downloaded); the
/// part header (CRYPTO-5.3-b), type 7, the container's `object_id` and
/// `key_commit` with the container FK (CRYPTO-5.3-a); each segment over the
/// range decrypted with `is_final` computed from the size, never guessed
/// (CRYPTO-5.1-c); then [openNestedObject]. The whole container is not
/// checked against its `part_hash` here (range read, CRYPTO-5.3-c).
Future<ContainedFile> readContainedFile(
  CryptoPrimitives crypto, {
  required PartSource source,
  required Uint8List containerObjectId,
  required SecureKey containerFk,
  required int containerSize,
  required int off,
  required int len,
  required Uint8List objectId,
  required Uint8List fk,
  required int size,
}) async {
  final expectedLength = containerPartLength(containerSize);
  _checkNestedRange(off, len, containerSize);
  if (await source.partLength(0) != expectedLength) {
    throw const MalformedDataException('container part has a wrong length');
  }
  final reader = await ObjectReader.open(
    crypto: crypto,
    fk: containerFk,
    source: source,
    dataLength: containerSize,
    partCount: 1,
    expectedObjectId: containerObjectId,
    expectedType: ObjectType.container,
  );
  final Uint8List nested;
  try {
    final out = BytesBuilder(copy: false);
    await for (final piece in reader.readRange(off, off + len)) {
      out.add(piece);
    }
    nested = out.takeBytes();
  } finally {
    reader.close();
  }
  final data = await openNestedObject(
    crypto,
    bytes: nested,
    objectId: objectId,
    fk: fk,
    size: size,
  );
  return ContainedFile._(nested, data);
}

/// CRYPTO-5.7-g: a repack copies every nested object byte for byte. Checks
/// that each entry of [repacked] comes from one of [sources] with the same
/// `object_id`, the same FK, the same BLAKE2b-256 of its bytes and the same
/// other fields of its row (all but `off`), and the FK of the row opens it
/// (`key_commit`; not with `checkKeys: false`, used by the repack of a
/// container, where a file that does not open still moves, SYNC-7.3-d).
/// [sources] must come from [openContainer], that is,
/// checked against their `part_hash` (CRYPTO-5.3-c): sources parsed from
/// the same buffers as [repacked] would make the check say nothing. A file
/// found in several sources must be the same in all. Throws
/// [IntegrityException]: the new container must not be uploaded, since the
/// same key and nonce would then encrypt other bytes (INVARIANTS.md rule 5).
void verifyRepackedCopies(
  CryptoPrimitives crypto, {
  required Iterable<ContainerPlaintext> sources,
  required ContainerPlaintext repacked,
  bool checkKeys = true,
}) {
  final old = <String, (ContainerEntry, Uint8List)>{};
  for (final c in sources) {
    for (final e in c.entries) {
      final id = hexOf(e.objectId);
      final hash = crypto.blake2b(c.nestedBytes(e));
      final seen = old[id];
      // The same file in two sources (an old container not yet collected)
      // must be the same bytes and row: anything else already breaks
      // INVARIANTS.md rule 5 (adversary of PR #103, item 3).
      if (seen != null &&
          (!crypto.constantTimeEquals(seen.$1.fk, e.fk) ||
              !crypto.constantTimeEquals(seen.$2, hash) ||
              !_sameEntryFields(seen.$1, e))) {
        throw const IntegrityException('a file differs between sources');
      }
      old[id] = (e, hash);
    }
  }
  for (final e in repacked.entries) {
    final was = old[hexOf(e.objectId)];
    final bytes = repacked.nestedBytes(e);
    if (was == null ||
        !crypto.constantTimeEquals(was.$1.fk, e.fk) ||
        !crypto.constantTimeEquals(was.$2, crypto.blake2b(bytes)) ||
        !_sameEntryFields(was.$1, e) ||
        (checkKeys && !_keyCommitMatches(crypto, bytes, e.fk))) {
      throw const IntegrityException('repacked nested object differs');
    }
  }
}

/// Everything of a directory row but `off` (review A of PR #103): a repack
/// that changed `s`, `m`, `mi`, `p`, `hd` or `c` would make recovery by the
/// directory (SYNC-6.5-b) refuse or mislabel the file.
bool _sameEntryFields(ContainerEntry a, ContainerEntry b) =>
    a.len == b.len &&
    a.size == b.size &&
    a.mtime == b.mtime &&
    a.mime == b.mime &&
    a.path == b.path &&
    a.hidden == b.hidden &&
    ((a.cid == null && b.cid == null) ||
        (a.cid != null && b.cid != null && bytesEqual(a.cid!, b.cid!)));
