/// Byte helpers: big-endian integers (CRYPTO-2-b), concatenation, readers.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'errors.dart';

/// Concatenates byte lists into one new [Uint8List].
Uint8List concatBytes(List<List<int>> parts) {
  var length = 0;
  for (final p in parts) {
    length += p.length;
  }
  final out = Uint8List(length);
  var offset = 0;
  for (final p in parts) {
    out.setRange(offset, offset + p.length, p);
    offset += p.length;
  }
  return out;
}

/// ASCII/UTF-8 bytes of a literal label such as `"pw"` or `"cap"`.
Uint8List label(String s) => Uint8List.fromList(utf8.encode(s));

/// Big-endian unsigned 8-bit.
Uint8List u8(int v) {
  _checkRange(v, 0xff, 'u8');
  return Uint8List.fromList([v]);
}

/// Big-endian unsigned 16-bit.
Uint8List u16(int v) {
  _checkRange(v, 0xffff, 'u16');
  return Uint8List(2)..buffer.asByteData().setUint16(0, v);
}

/// Big-endian unsigned 32-bit.
Uint8List u32(int v) {
  _checkRange(v, 0xffffffff, 'u32');
  return Uint8List(4)..buffer.asByteData().setUint32(0, v);
}

/// Big-endian unsigned 64-bit. Dart `int` is signed 64-bit on the VM, so the
/// supported range is 0..2^63-1, which covers every value Mnemos stores.
Uint8List u64(int v) {
  if (v < 0) throw CryptoUsageError('u64 out of range');
  final b = Uint8List(8);
  var x = v;
  for (var i = 7; i >= 0; i--) {
    b[i] = x & 0xff;
    x >>= 8;
  }
  return b;
}

void _checkRange(int v, int max, String what) {
  if (v < 0 || v > max) throw CryptoUsageError('$what out of range');
}

/// Lower-case hex of [bytes].
String hexOf(List<int> bytes) {
  final sb = StringBuffer();
  for (final b in bytes) {
    sb.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

/// Parses lower- or upper-case hex. Throws [MalformedDataException].
Uint8List hexDecode(String hex) {
  if (hex.length.isOdd) throw const MalformedDataException('odd hex length');
  final out = Uint8List(hex.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    final v = int.tryParse(hex.substring(2 * i, 2 * i + 2), radix: 16);
    if (v == null) throw const MalformedDataException('bad hex');
    out[i] = v;
  }
  return out;
}

/// Byte-for-byte equality (NOT constant time; use only for public data).
/// Constant-time equality for hashes and MACs where no [CryptoPrimitives] is
/// at hand (CRYPTO-2-c): no early exit; only the length may leak.
bool constantTimeBytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

/// Plain equality for public, non-secret data (layouts, magic values).
bool bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Sequential reader over untrusted bytes. Every read is bounds-checked and
/// raises [MalformedDataException] instead of a RangeError.
final class ByteReader {
  ByteReader(this._data);

  final Uint8List _data;
  int _pos = 0;

  int get position => _pos;
  int get remaining => _data.length - _pos;
  bool get isAtEnd => _pos == _data.length;

  Uint8List bytes(int n) {
    if (n < 0 || n > remaining) {
      throw const MalformedDataException('unexpected end of data');
    }
    final out = Uint8List.sublistView(_data, _pos, _pos + n);
    _pos += n;
    return Uint8List.fromList(out);
  }

  int u8() => bytes(1)[0];

  int u16() => bytes(2).buffer.asByteData().getUint16(0);

  int u32() => bytes(4).buffer.asByteData().getUint32(0);

  /// u64 limited to 0..2^63-1; larger values are rejected as malformed.
  int u64() {
    final b = bytes(8);
    if (b[0] & 0x80 != 0) {
      throw const MalformedDataException('u64 value too large');
    }
    var v = 0;
    for (final x in b) {
      v = (v << 8) | x;
    }
    return v;
  }

  void expectEnd() {
    if (!isAtEnd) throw const MalformedDataException('trailing bytes');
  }
}
