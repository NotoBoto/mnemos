/// Caption plaintext of an object part (CRYPTO_SPEC.md, section 7): CBOR
/// with short keys, 696-byte budget (CRYPTO-7-d), path truncated from the
/// start.
library;

import 'dart:convert';
import 'dart:typed_data';

import '../crypto/envelope.dart';
import '../crypto/errors.dart';
import '../crypto/fk_wrap.dart';
import 'cbor.dart';
import 'part_header.dart';

/// Caption fields. Exactly one of [fk] and [fkWrapped] is set: `fk_wrapped`
/// for index snapshots and mirror maps (section 9), `fk` for the rest.
final class Caption {
  Caption({
    required this.objectId,
    required this.type,
    required this.partIndex,
    required this.partCount,
    required this.size,
    required this.mtime,
    required this.mime,
    required this.partHash,
    this.fk,
    this.fkWrapped,
    this.cid,
    this.path,
    this.pathTruncated = false,
    this.hidden = false,
  }) {
    _validate();
  }

  final Uint8List objectId;
  final ObjectType type;
  final int partIndex;
  final int partCount;

  /// Real plaintext length, without padding.
  final int size;

  /// Modification time, ms since the Unix epoch.
  final int mtime;
  final String mime;

  /// Raw FK (32 bytes). Plaintext inside the caption, which is encrypted
  /// with CapK (section 7).
  final Uint8List? fk;
  final Uint8List? fkWrapped;

  /// `part_hash` of this part (CRYPTO-5.3-c): BLAKE2b-256 of the part file.
  final Uint8List partHash;

  /// Optional (CRYPTO-7-c).
  final Uint8List? cid;
  final String? path;
  final bool pathTruncated;

  /// `hd`: the file was uploaded as a hidden one (CRYPTO-7-g). Parts of one
  /// file may differ.
  final bool hidden;

  void _validate() {
    if (objectId.length != ObjectFormat.objectIdSize) {
      throw const MalformedDataException('caption: bad object_id');
    }
    if (type.hasWrappedKey) {
      if (fk != null ||
          fkWrapped == null ||
          fkWrapped!.length != fkWrappedSize) {
        throw const MalformedDataException('caption: needs fk_wrapped');
      }
    } else if (fkWrapped != null || fk == null || fk!.length != 32) {
      throw const MalformedDataException('caption: needs fk');
    }
    if (partHash.length != 32) {
      throw const MalformedDataException('caption: bad part_hash');
    }
    if (cid != null && cid!.length != 32) {
      throw const MalformedDataException('caption: bad cid');
    }
    // CRYPTO-7-f: only user files have a cid (section 8).
    if (cid != null && type != ObjectType.file) {
      throw const MalformedDataException('caption: cid on a non-file');
    }
    // CRYPTO-7-g: only user files; a container has it in its directory.
    if (hidden && type != ObjectType.file) {
      throw const MalformedDataException('caption: hd on a non-file');
    }
    if (partCount < 1 ||
        partCount > ObjectFormat.maxPartCount ||
        partIndex < 0 ||
        partIndex >= partCount) {
      throw const MalformedDataException('caption: bad part numbers');
    }
    // mtime is signed (CRYPTO-7-a): a file dated before 1970; within the
    // range every platform can show (CRYPTO-7-e).
    if (mtime < -maxUserDateMs || mtime > maxUserDateMs) {
      throw const MalformedDataException('caption: mtime out of range');
    }
    if (size < 0 || size > ObjectFormat.maxObjectSize) {
      throw const MalformedDataException('caption: bad size');
    }
    if (pathTruncated && path == null) {
      throw const MalformedDataException('caption: truncated without path');
    }
    // CRYPTO-7-f: a container (type 7) has one part and no path; the paths
    // of its files live in its directory (CRYPTO-5.7-b, CRYPTO-5.7-c).
    if (type == ObjectType.container &&
        (path != null || pathTruncated || partCount != 1)) {
      throw const MalformedDataException('caption: bad container caption');
    }
  }

  Map<String, Object?> _toMap({String? pathOverride, bool? truncated}) {
    final p = pathOverride ?? path;
    return {
      'o': objectId,
      'k': ?fk,
      'kw': ?fkWrapped,
      't': type.code,
      'pi': partIndex,
      'pc': partCount,
      's': size,
      'c': ?cid,
      'm': mtime,
      'mi': mime,
      'p': ?p,
      if (truncated ?? pathTruncated) 'pt': true,
      'h': partHash,
      if (hidden) 'hd': true,
    };
  }

  /// Deterministic CBOR within the 696-byte budget (CRYPTO-7-a, CRYPTO-7-b,
  /// CRYPTO-7-d). If the
  /// path does not fit, it is cut FROM THE START at a code-point boundary and
  /// `pt = true` is set.
  Uint8List encode() {
    final full = cborEncode(_toMap());
    if (full.length <= EnvelopeFormat.captionPlaintextBudget) return full;
    final p = path;
    if (p == null) {
      throw const CryptoUsageError('caption over budget without a path');
    }
    final runes = p.runes.toList();
    // Binary search the longest suffix that fits.
    var lo = 0; // fits (empty path)
    var hi = runes.length; // keep `hi` runes (does not fit)
    Uint8List? best = cborEncode(_toMap(pathOverride: '', truncated: true));
    if (best.length > EnvelopeFormat.captionPlaintextBudget) {
      throw const CryptoUsageError('caption over budget even without path');
    }
    while (hi - lo > 1) {
      final mid = (lo + hi) >> 1;
      final suffix = String.fromCharCodes(runes.sublist(runes.length - mid));
      final enc = cborEncode(_toMap(pathOverride: suffix, truncated: true));
      if (enc.length <= EnvelopeFormat.captionPlaintextBudget) {
        lo = mid;
        best = enc;
      } else {
        hi = mid;
      }
    }
    return best!;
  }

  /// Strict decoding: deterministic CBOR, known keys only, right types
  /// (CRYPTO-7-a); the full list of checks is CRYPTO-7-f.
  static Caption decode(Uint8List bytes) {
    if (bytes.length > EnvelopeFormat.captionPlaintextBudget) {
      throw const MalformedDataException('caption over budget');
    }
    final v = cborDecode(bytes);
    if (v is! Map<Object, Object?>) {
      throw const MalformedDataException('caption is not a map');
    }
    const known = {
      'o',
      'k',
      'kw',
      't',
      'pi',
      'pc',
      's',
      'c',
      'm',
      'mi',
      'p',
      'pt',
      'h',
      'hd',
    };
    for (final k in v.keys) {
      if (k is! String || !known.contains(k)) {
        throw const MalformedDataException('caption: unknown key');
      }
    }
    T req<T>(String k) {
      final x = v[k];
      if (x is! T) throw MalformedDataException('caption: bad field $k');
      return x;
    }

    T? opt<T>(String k) {
      if (!v.containsKey(k)) return null;
      final x = v[k];
      if (x is! T) throw MalformedDataException('caption: bad field $k');
      return x;
    }

    final pt = opt<bool>('pt');
    if (pt == false) {
      throw const MalformedDataException('caption: pt must be absent');
    }
    final hd = opt<bool>('hd');
    if (hd == false) {
      throw const MalformedDataException('caption: hd must be absent');
    }
    return Caption(
      objectId: req<Uint8List>('o'),
      fk: opt<Uint8List>('k'),
      fkWrapped: opt<Uint8List>('kw'),
      type: ObjectType.fromCode(req<int>('t')),
      partIndex: req<int>('pi'),
      partCount: req<int>('pc'),
      size: req<int>('s'),
      cid: opt<Uint8List>('c'),
      mtime: req<int>('m'),
      mime: req<String>('mi'),
      path: opt<String>('p'),
      pathTruncated: pt ?? false,
      hidden: hd ?? false,
      partHash: req<Uint8List>('h'),
    );
  }

  /// UTF-8 length of the path (for tests and diagnostics).
  int get pathBytes => path == null ? 0 : utf8.encode(path!).length;
}
