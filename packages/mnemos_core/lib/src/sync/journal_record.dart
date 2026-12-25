/// Journal record (INDEX_SYNC_SPEC.md 4.1, 4.4): `{v, dev, seq, at, ops}` or
/// `{v, dev, seq, at, blk}`, CBOR then gzip, sealed in a `μj1:` envelope.
library;

import 'dart:typed_data';

import 'package:archive/archive.dart'
    show GZipDecoder, GZipEncoder, Inflate, InputMemoryStream;

import '../crypto/envelope.dart';
import '../crypto/errors.dart';
import '../format/cbor.dart';
import 'ops.dart';

/// Format version of records (`v`).
const int journalRecordVersion = 1;

/// Reference to a journal block: a type-4 object uploaded before the record
/// (section 4.4). Its plaintext is `gzip(CBOR([op…]))`.
final class JournalBlockRef {
  JournalBlockRef({
    required this.objectId,
    required this.fk,
    required this.partMsgIds,
    required this.partHashes,
    required this.size,
  }) {
    if (objectId.length != 16 || fk.length != 32) {
      throw ArgumentError('bad block ids');
    }
    if (partMsgIds.isEmpty || partMsgIds.length != partHashes.length) {
      throw ArgumentError('block parts and hashes differ');
    }
  }

  final Uint8List objectId;
  final Uint8List fk;
  final List<int> partMsgIds;
  final List<Uint8List> partHashes;
  final int size;

  Map<String, Object?> toCbor() => {
    'o': objectId,
    'k': fk,
    'p': partMsgIds,
    'h': partHashes,
    's': size,
  };

  static JournalBlockRef? fromCbor(Object? v) {
    if (v is! Map<Object, Object?> || v.length != 5) return null;
    final o = v['o'], k = v['k'], p = v['p'], h = v['h'], s = v['s'];
    if (o is! Uint8List || o.length != 16) return null;
    if (k is! Uint8List || k.length != 32) return null;
    if (p is! List || h is! List || p.isEmpty || p.length != h.length) {
      return null;
    }
    if (s is! int || s < 0) return null;
    final ids = <int>[];
    for (final e in p) {
      if (e is! int || e < 1) return null;
      ids.add(e);
    }
    final hashes = <Uint8List>[];
    for (final e in h) {
      if (e is! Uint8List || e.length != 32) return null;
      hashes.add(e);
    }
    return JournalBlockRef(
      objectId: o,
      fk: k,
      partMsgIds: ids,
      partHashes: hashes,
      size: s,
    );
  }
}

/// A decoded journal record. Exactly one of [ops] and [block] is set.
final class JournalRecord {
  JournalRecord({
    required this.dev,
    required this.seq,
    required this.at,
    this.ops,
    this.block,
  }) {
    if (dev.length != 16) throw ArgumentError('dev must be 16 bytes');
    if (seq < 1 || at < 0) throw ArgumentError('bad seq or at');
    if ((ops == null) == (block == null)) {
      throw ArgumentError('exactly one of ops and block');
    }
    if (ops != null && ops!.isEmpty) throw ArgumentError('empty ops');
  }

  final Uint8List dev;
  final int seq;

  /// Device time in ms, for display only: apply never reads it (SYNC-5.7-a).
  /// The device compares it with its own queue (SYNC-4.5-i, item 6).
  final int at;
  final List<Op>? ops;
  final JournalBlockRef? block;

  Map<String, Object?> toCbor() => {
    'v': journalRecordVersion,
    'dev': dev,
    'seq': seq,
    'at': at,
    if (ops != null) 'ops': [for (final o in ops!) o.toCbor()],
    if (block != null) 'blk': block!.toCbor(),
  };
}

/// Why a record could not be understood.
final class RecordFormatException implements Exception {
  const RecordFormatException(this.message);
  final String message;
  @override
  String toString() => 'RecordFormatException: $message';
}

/// Size limit for decompressed journal data: a text record holds at most
/// 2812 bytes of gzip; blocks are larger but still bounded.
const int maxRecordPlainBytes = 4 << 20;
const int maxBlockPlainBytes = 64 << 20;

/// gzip of [data]. The compressed bytes may differ between platforms and
/// library versions (`archive` uses zlib on native, its own code on the
/// web): nothing is hashed or compared over them (SYNC-4.4-z).
Uint8List gzipBytes(Uint8List data) =>
    GZipEncoder().encodeBytes(data, level: 9);

/// gunzip with a hard output limit (no gzip bomb). Exactly one gzip member
/// and nothing after it (INDEX_SYNC_SPEC.md 6.1, changed 15.12.2026 by the
/// stage 2 review: readers in other languages may stop after the first
/// member). Throws [RecordFormatException] on bad data or when the output
/// is too large.
Uint8List gunzipBounded(Uint8List data, int limit) {
  final Uint8List out;
  try {
    out = GZipDecoder().decodeBytes(
      data,
      verify: true,
      throwOnError: true,
      maxOutputSize: limit,
    );
  } on Object {
    throw const RecordFormatException('bad or too large gzip');
  }
  if (!_singleGzipMember(data, out.length)) {
    throw const RecordFormatException('gzip must be one member');
  }
  return out;
}

/// Whether [data] is one gzip member (RFC 1952) whose output is [length]
/// bytes, with nothing after its trailer.
bool _singleGzipMember(Uint8List data, int length) {
  try {
    if (data.length < 18 || data[0] != 0x1f || data[1] != 0x8b) return false;
    if (data[2] != 8) return false;
    final flg = data[3];
    if (flg & 0xe0 != 0) return false;
    var pos = 10;
    if (flg & 0x04 != 0) pos += 2 + (data[pos] | (data[pos + 1] << 8));
    for (final bit in const [0x08, 0x10]) {
      if (flg & bit != 0) {
        while (data[pos] != 0) {
          pos++;
        }
        pos++;
      }
    }
    if (flg & 0x02 != 0) pos += 2;
    final input = InputMemoryStream(Uint8List.sublistView(data, pos));
    final first = Inflate.stream(input).getBytes();
    final end = pos + input.position;
    if (data.length - end != 8 || first.length != length) return false;
    final isize = ByteData.sublistView(
      data,
      end + 4,
    ).getUint32(0, Endian.little);
    return isize == (length & 0xffffffff);
  } on Object {
    return false;
  }
}

/// `gzip(CBOR(record))` — the payload sealed by `EnvelopeCodec.sealJournal`.
Uint8List encodeRecordPayload(JournalRecord r) =>
    gzipBytes(cborEncode(r.toCbor()));

/// Whether [r] fits one text message (CRYPTO_SPEC.md section 6: 2812 bytes
/// of `gzip(CBOR)`); otherwise its ops go to a type-4 block.
bool recordFitsText(JournalRecord r) =>
    encodeRecordPayload(r).length <= EnvelopeFormat.journalMaxPayload;

/// Decodes an authenticated payload. Throws [RecordFormatException] when it is
/// not a v1 record (SYNC-4.2-u: the caller stops and goes read-only).
/// Operations that do not match their schema come back as [UnknownOp].
JournalRecord decodeRecordPayload(Uint8List payload) {
  final Object? v;
  try {
    v = cborDecode(gunzipBounded(payload, maxRecordPlainBytes));
  } on MalformedDataException {
    throw const RecordFormatException('bad CBOR');
  }
  if (v is! Map<Object, Object?>) {
    throw const RecordFormatException('record is not a map');
  }
  if (v['v'] != journalRecordVersion) {
    throw RecordFormatException('record version ${v['v']}');
  }
  const allowed = {'v', 'dev', 'seq', 'at', 'ops', 'blk'};
  if (!v.keys.every(allowed.contains)) {
    throw const RecordFormatException('unknown record field');
  }
  final dev = v['dev'], seq = v['seq'], at = v['at'];
  if (dev is! Uint8List || dev.length != 16) {
    throw const RecordFormatException('bad dev');
  }
  if (seq is! int || seq < 1 || at is! int || at < 0) {
    throw const RecordFormatException('bad seq or at');
  }
  final hasOps = v.containsKey('ops'), hasBlk = v.containsKey('blk');
  if (hasOps == hasBlk) throw const RecordFormatException('ops xor blk');
  if (hasOps) {
    final ops = v['ops'];
    if (ops is! List || ops.isEmpty) {
      throw const RecordFormatException('bad ops');
    }
    return JournalRecord(
      dev: dev,
      seq: seq,
      at: at,
      ops: [for (final o in ops) Op.fromCbor(o)],
    );
  }
  final blk = JournalBlockRef.fromCbor(v['blk']);
  if (blk == null) throw const RecordFormatException('bad blk');
  return JournalRecord(dev: dev, seq: seq, at: at, block: blk);
}

/// Plaintext of a journal block object: `gzip(CBOR([op…]))`.
Uint8List encodeBlockPlaintext(List<Op> ops) =>
    gzipBytes(cborEncode([for (final o in ops) o.toCbor()]));

List<Op> decodeBlockPlaintext(Uint8List plain) {
  final Object? v;
  try {
    v = cborDecode(gunzipBounded(plain, maxBlockPlainBytes));
  } on MalformedDataException {
    throw const RecordFormatException('bad block CBOR');
  }
  if (v is! List || v.isEmpty) {
    throw const RecordFormatException('bad block');
  }
  return [for (final o in v) Op.fromCbor(o)];
}
