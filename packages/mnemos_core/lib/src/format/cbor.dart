/// Minimal deterministic CBOR (RFC 8949, section 4.2.1) for Mnemos formats.
///
/// Own implementation instead of a package: the decoder reads untrusted data
/// from Telegram, so it must be strict (CRYPTO-7-a) and bounded in memory and
/// time (fuzzing, CRYPTO_SPEC.md section 13), and the encoder must produce
/// one canonical encoding (later `state_hash` depends on it).
///
/// Supported data model: `int` within ±(2^53 − 1) ([cborMaxInt], CRYPTO-7-a:
/// a TypeScript reader takes them as plain numbers), `Uint8List`, `String`,
/// `List<Object?>`, `Map<Object, Object?>` (keys `int` or `String`), `bool`,
/// `null`. No floats, tags, undefined or indefinite lengths.
library;

import 'dart:convert';
import 'dart:typed_data';

import '../crypto/bytes.dart' show bytesEqual;
import '../crypto/errors.dart';

/// Largest integer magnitude in every v1 CBOR format: 2^53 − 1 (CRYPTO-7-a,
/// changed 15.12.2026 by the stage 2 review). Writers never write more,
/// readers reject it.
const int cborMaxInt = 9007199254740991;

/// Dates of the user (`mtime` of a caption, `modified_at`, `taken_at`) are
/// milliseconds since 1970 within ±[maxUserDateMs]: the range of `Date` in
/// JavaScript and `DateTime` in Dart (CRYPTO-7-e, SYNC-4.4-t).
const int maxUserDateMs = 8640000000000000;

/// Share expiry (`expires` of a manifest, `shares.expires_at`) is in Unix
/// seconds, signed, within ±[maxUserDateSeconds]: the same range as
/// [maxUserDateMs] (SHARING_SPEC.md 4.1, INDEX_SYNC_SPEC.md 4.4; decided by
/// the user 16.12.2026, before the format freeze).
const int maxUserDateSeconds = maxUserDateMs ~/ 1000;

/// A local file date brought into ±[maxUserDateMs] before it is written
/// (a writer never writes a date out of range).
int clampUserDateMs(int ms) => ms < -maxUserDateMs
    ? -maxUserDateMs
    : (ms > maxUserDateMs ? maxUserDateMs : ms);

/// Encodes [value] deterministically: shortest argument encodings, map keys
/// sorted by their encoded bytes, definite lengths only.
Uint8List cborEncode(Object? value) {
  final b = BytesBuilder(copy: false);
  _encode(b, value, 0);
  return b.takeBytes();
}

void _encode(BytesBuilder b, Object? v, int depth) {
  if (depth > CborLimits.maxDepth) {
    throw CryptoUsageError('CBOR value nested too deep');
  }
  switch (v) {
    case null:
      b.addByte(0xf6);
    case false:
      b.addByte(0xf4);
    case true:
      b.addByte(0xf5);
    case int():
      if (v > cborMaxInt || v < -cborMaxInt) {
        // A bug of the caller, not a crypto failure (not caught as one).
        throw ArgumentError.value(v, 'value', 'CBOR integer beyond 2^53 - 1');
      }
      if (v >= 0) {
        _head(b, 0, v);
      } else {
        _head(b, 1, -1 - v);
      }
    case Uint8List():
      _head(b, 2, v.length);
      b.add(v);
    case String():
      final bytes = utf8.encode(v);
      _head(b, 3, bytes.length);
      b.add(bytes);
    case List<Object?>():
      _head(b, 4, v.length);
      for (final e in v) {
        _encode(b, e, depth + 1);
      }
    case Map<Object?, Object?>():
      final entries = <(Uint8List, Object?)>[];
      for (final e in v.entries) {
        final k = e.key;
        if (k is! int && k is! String) {
          throw CryptoUsageError('CBOR map keys must be int or String');
        }
        entries.add((cborEncode(k), e.value));
      }
      entries.sort((x, y) => _compareBytes(x.$1, y.$1));
      _head(b, 5, entries.length);
      for (final (key, value) in entries) {
        b.add(key);
        _encode(b, value, depth + 1);
      }
    default:
      throw CryptoUsageError('unsupported CBOR value: ${v.runtimeType}');
  }
}

void _head(BytesBuilder b, int major, int arg) {
  final m = major << 5;
  if (arg < 24) {
    b.addByte(m | arg);
  } else if (arg <= 0xff) {
    b
      ..addByte(m | 24)
      ..addByte(arg);
  } else if (arg <= 0xffff) {
    b
      ..addByte(m | 25)
      ..add((ByteData(2)..setUint16(0, arg)).buffer.asUint8List());
  } else if (arg <= 0xffffffff) {
    b
      ..addByte(m | 26)
      ..add((ByteData(4)..setUint32(0, arg)).buffer.asUint8List());
  } else {
    final bytes = Uint8List(8);
    var x = arg;
    for (var i = 7; i >= 0; i--) {
      bytes[i] = x & 0xff;
      x >>= 8;
    }
    b
      ..addByte(m | 27)
      ..add(bytes);
  }
}

int _compareBytes(Uint8List a, Uint8List b) {
  final n = a.length < b.length ? a.length : b.length;
  for (var i = 0; i < n; i++) {
    if (a[i] != b[i]) return a[i] - b[i];
  }
  return a.length - b.length;
}

/// Hard limits of the decoder (fuzzing: no crash, hang or big allocation).
abstract final class CborLimits {
  static const maxDepth = 16;
  static const maxItems = 100000;

  /// Elements of a share manifest (SHARE-4-b): about 140 000 files.
  static const maxManifestItems = 4000000;
}

/// Decodes exactly one deterministic CBOR value; trailing bytes, non-shortest
/// lengths, unsorted or duplicate map keys, floats, tags, undefined and
/// indefinite lengths are rejected with [MalformedDataException] (CRYPTO-7-a).
///
/// Memory use is bounded by the input size: every declared length is checked
/// against the remaining bytes before anything is allocated.
///
/// [maxItems] is the element limit: [CborLimits.maxItems] everywhere except
/// the share manifest (SHARE-4-b).
Object? cborDecode(Uint8List data, {int maxItems = CborLimits.maxItems}) {
  final d = _Decoder(data, maxItems);
  final v = d.value(0);
  if (d.pos != data.length) {
    throw const MalformedDataException('CBOR: trailing bytes');
  }
  // CRYPTO-7-a: re-encoding must give the same bytes. This also rejects
  // what the checks above cannot see, e.g. a leading BOM in a text string,
  // which the UTF-8 decoder drops silently (two keys "o" and BOM+"o" would
  // otherwise collapse into one).
  if (!bytesEqual(cborEncode(v), data)) {
    throw const MalformedDataException('CBOR: not canonical');
  }
  return v;
}

final class _Decoder {
  _Decoder(this.data, this.maxItems);

  final Uint8List data;
  final int maxItems;
  int pos = 0;
  int items = 0;

  Never _bad(String what) => throw MalformedDataException('CBOR: $what');

  int _byte() {
    if (pos >= data.length) _bad('unexpected end');
    return data[pos++];
  }

  /// Reads the argument of a head with additional info [ai], enforcing the
  /// shortest form.
  int _arg(int ai) {
    if (ai < 24) return ai;
    int n;
    switch (ai) {
      case 24:
        n = 1;
      case 25:
        n = 2;
      case 26:
        n = 4;
      case 27:
        n = 8;
      default:
        _bad('indefinite length or reserved additional info');
    }
    if (data.length - pos < n) _bad('unexpected end');
    var v = 0;
    for (var i = 0; i < n; i++) {
      if (n == 8 && i == 0 && data[pos] & 0x80 != 0) _bad('integer too large');
      v = (v << 8) | data[pos++];
    }
    final min = switch (n) {
      1 => 24,
      2 => 0x100,
      4 => 0x10000,
      _ => 0x100000000,
    };
    if (v < min) _bad('non-shortest length');
    return v;
  }

  Object? value(int depth) {
    if (depth > CborLimits.maxDepth) _bad('nested too deep');
    if (++items > maxItems) _bad('too many items');
    final start = pos;
    final ib = _byte();
    final major = ib >> 5;
    final ai = ib & 0x1f;
    switch (major) {
      case 0:
        final n = _arg(ai);
        if (n > cborMaxInt) _bad('integer beyond 2^53 - 1');
        return n;
      case 1:
        final n = _arg(ai);
        if (n > cborMaxInt - 1) _bad('integer beyond 2^53 - 1');
        return -1 - n;
      case 2:
        final n = _arg(ai);
        if (n > data.length - pos) _bad('byte string longer than input');
        final out = Uint8List.fromList(
          Uint8List.sublistView(data, pos, pos + n),
        );
        pos += n;
        return out;
      case 3:
        final n = _arg(ai);
        if (n > data.length - pos) _bad('text longer than input');
        final bytes = Uint8List.sublistView(data, pos, pos + n);
        pos += n;
        try {
          return const Utf8Decoder(allowMalformed: false).convert(bytes);
        } on FormatException {
          _bad('invalid UTF-8');
        }
      case 4:
        final n = _arg(ai);
        // Each element takes at least one byte.
        if (n > data.length - pos) _bad('array longer than input');
        return [for (var i = 0; i < n; i++) value(depth + 1)];
      case 5:
        final n = _arg(ai);
        if (n > (data.length - pos) ~/ 2) _bad('map longer than input');
        final out = <Object, Object?>{};
        Uint8List? prevKey;
        for (var i = 0; i < n; i++) {
          final keyStart = pos;
          final k = value(depth + 1);
          if (k is! int && k is! String) _bad('map key must be int or text');
          final keyBytes = Uint8List.sublistView(data, keyStart, pos);
          if (prevKey != null && _compareBytes(prevKey, keyBytes) >= 0) {
            _bad('map keys not sorted or duplicated');
          }
          prevKey = keyBytes;
          out[k!] = value(depth + 1);
        }
        return out;
      case 6:
        _bad('tags are not allowed');
      default: // 7
        switch (ai) {
          case 20:
            return false;
          case 21:
            return true;
          case 22:
            return null;
          default:
            pos = start;
            _bad('float, undefined or simple value not allowed');
        }
    }
  }
}
