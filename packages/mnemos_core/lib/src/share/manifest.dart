/// Share manifest (SHARING_SPEC.md section 4.1, SHARE-4-a): a type-5 object
/// of one part, `FK = MfK`, plaintext `gzip(CBOR)` with a strict schema.
///
/// The reader is strict like the caption reader (CRYPTO-7-f): any key,
/// value or type outside the table of section 4.1 is refused, so the core
/// and the web page accept exactly the same manifests (negative vectors,
/// CRYPTO_SPEC.md section 13).
library;

import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';

import '../crypto/bytes.dart';
import '../crypto/errors.dart';
import '../crypto/object_cipher.dart';
import '../crypto/primitives.dart';
import '../format/cbor.dart';
import '../format/part_header.dart';
import '../sync/journal_record.dart' show gunzipBounded, gzipBytes;
import '../sync/journal_record.dart' show RecordFormatException;

/// Version `v` of the manifest format.
const int manifestVersion = 1;

/// Largest uncompressed manifest CBOR (SHARE-4-a): 64 MiB.
const int maxManifestCborBytes = 64 * 1024 * 1024;

/// Kinds of a share (`kind`).
const Set<String> manifestKinds = {'file', 'files', 'folder', 'album'};

/// Media metadata of an entry. Never coordinates (INVARIANTS.md rule 29).
final class ManifestMedia {
  const ManifestMedia({this.width, this.height, this.durationMs, this.takenAt});

  final int? width;
  final int? height;
  final int? durationMs;
  final int? takenAt;

  Map<String, Object?> toCbor() => {
    'w': ?width,
    'h': ?height,
    'duration_ms': ?durationMs,
    'taken_at': ?takenAt,
  };
}

/// Parts of a type-3 thumb pack in the share channel (`thumb_packs`).
final class ManifestPack {
  ManifestPack({
    required this.objectId,
    required this.fk,
    required this.size,
    required this.msgs,
    required this.hashes,
  });

  final Uint8List objectId;
  final Uint8List fk;
  final int size;
  final List<int> msgs;
  final List<Uint8List> hashes;

  Map<String, Object?> toCbor() => {
    'object_id': objectId,
    'fk': fk,
    'size': size,
    'msgs': msgs,
    'hashes': hashes,
  };
}

/// One file of a share.
final class ManifestEntry {
  ManifestEntry({
    required this.path,
    required this.size,
    required this.mime,
    required this.mtime,
    required this.fk,
    required this.objectId,
    required this.msgs,
    required this.hashes,
    this.thumb,
    this.thumbPack,
    this.media,
  });

  final String path;
  final int size;
  final String mime;
  final int mtime;
  final Uint8List fk;
  final Uint8List objectId;
  final List<int> msgs;
  final List<Uint8List> hashes;
  final int? thumb;
  final int? thumbPack;
  final ManifestMedia? media;

  Map<String, Object?> toCbor() => {
    'path': path,
    'size': size,
    'mime': mime,
    'mtime': mtime,
    'fk': fk,
    'object_id': objectId,
    'msgs': msgs,
    'hashes': hashes,
    'thumb': ?thumb,
    'thumb_pack': ?thumbPack,
    if (media != null) 'media': media!.toCbor(),
  };
}

/// A share manifest (SHARE-4-a). The constructor validates every rule of
/// section 4.1, so a writer cannot build what a reader refuses.
final class ShareManifest {
  ShareManifest({
    required this.kind,
    required this.title,
    required this.created,
    required this.live,
    required this.allowSave,
    required this.entries,
    this.updated,
    this.expires,
    this.owner,
    this.note,
    this.thumbs,
    this.thumbPacks,
  }) {
    _validate();
  }

  final String kind;
  final String title;
  final int created;
  final int? updated;

  /// Expiry in signed Unix seconds (SHARING_SPEC.md 4.1, 7); null: none.
  final int? expires;
  final bool live;
  final String? owner;
  final String? note;
  final bool allowSave;
  final List<ManifestEntry> entries;
  final List<Uint8List>? thumbs;
  final List<ManifestPack>? thumbPacks;

  Map<String, Object?> toCbor() => {
    'v': manifestVersion,
    'kind': kind,
    'title': title,
    'created': created,
    'updated': ?updated,
    'expires': ?expires,
    'live': live,
    'owner': ?owner,
    'note': ?note,
    'allow_save': allowSave,
    'entries': [for (final e in entries) e.toCbor()],
    'thumbs': ?thumbs,
    if (thumbPacks != null)
      'thumb_packs': [for (final p in thumbPacks!) p.toCbor()],
  };

  /// A recipient refuses to open the share after its expiry, by the clock
  /// of its own device (SHARE-7-c); the same `>` as the owner's revocation
  /// of `shares.expires_at` (`expires_at < now`).
  bool isExpiredAt(int nowSeconds) => expires != null && nowSeconds > expires!;

  /// Deterministic CBOR of the manifest (before gzip).
  Uint8List encodeCbor() => cborEncode(toCbor());

  /// Plaintext of the type-5 object: `gzip(CBOR)`.
  Uint8List encodePlaintext() => gzipBytes(encodeCbor());

  void _validate() {
    if (!manifestKinds.contains(kind)) _bad('kind');
    _date(created, 'created');
    if (updated != null) _date(updated!, 'updated');
    // Expiry is in signed Unix seconds, unlike the other dates (SHARE-4-a).
    if (expires != null &&
        (expires! < -maxUserDateSeconds || expires! > maxUserDateSeconds)) {
      _bad('expires out of range');
    }
    if (kind == 'file' && entries.length != 1) _bad('file share entries');
    if (thumbs != null && thumbPacks != null) _bad('thumbs and thumb_packs');
    final paths = <String>{};
    for (final e in entries) {
      _path(e.path);
      if (!paths.add(e.path)) _bad('duplicate path');
      if (e.size < 0 || e.size > ObjectFormat.maxObjectSize) _bad('size');
      _date(e.mtime, 'mtime');
      _len(e.fk, 32, 'fk');
      _len(e.objectId, 16, 'object_id');
      _parts(e.msgs, e.hashes);
      final m = e.media;
      if (m != null) {
        for (final v in [m.width, m.height, m.durationMs]) {
          if (v != null && v < 0) _bad('media');
        }
        if (m.takenAt != null) _date(m.takenAt!, 'taken_at');
      }
      if (e.thumbPack != null && e.thumb == null) _bad('thumb_pack');
      if (e.thumb != null) {
        if (e.thumb! < 0) _bad('thumb');
        if (thumbs != null) {
          if (e.thumbPack != null || e.thumb! >= thumbs!.length) _bad('thumb');
        } else if (thumbPacks != null) {
          if (e.thumbPack == null ||
              e.thumbPack! < 0 ||
              e.thumbPack! >= thumbPacks!.length) {
            _bad('thumb_pack');
          }
        } else {
          _bad('thumb without previews');
        }
      }
    }
    for (final p in thumbPacks ?? const <ManifestPack>[]) {
      _len(p.objectId, 16, 'pack object_id');
      _len(p.fk, 32, 'pack fk');
      if (p.size < 0 || p.size > ObjectFormat.maxObjectSize) _bad('pack size');
      _parts(p.msgs, p.hashes);
    }
  }

  /// Strict reading of the manifest CBOR (SHARE-4-a).
  static ShareManifest decodeCbor(Uint8List bytes) {
    // SHARE-4-b: the manifest has its own element limit.
    final v = cborDecode(bytes, maxItems: CborLimits.maxManifestItems);
    // The version first: a newer manifest may have other fields (SHARE-4-a).
    if (v is Map<Object?, Object?>) {
      final version = v['v'];
      if (version is int && version != manifestVersion) {
        throw NeedsNewerVersionException('manifest version $version');
      }
    }
    final m = _Map(v, 'manifest', const {
      'v',
      'kind',
      'title',
      'created',
      'updated',
      'expires',
      'live',
      'owner',
      'note',
      'allow_save',
      'entries',
      'thumbs',
      'thumb_packs',
    });
    final version = m.req<int>('v');
    if (version != manifestVersion) {
      throw NeedsNewerVersionException('manifest version $version');
    }
    return ShareManifest(
      kind: m.req<String>('kind'),
      title: m.req<String>('title'),
      created: m.req<int>('created'),
      updated: m.opt<int>('updated'),
      expires: m.opt<int>('expires'),
      live: m.req<bool>('live'),
      owner: m.opt<String>('owner'),
      note: m.opt<String>('note'),
      allowSave: m.req<bool>('allow_save'),
      entries: [for (final e in m.req<List<Object?>>('entries')) _entry(e)],
      thumbs: m.opt<List<Object?>>('thumbs')?.map(_bytes).toList(),
      thumbPacks: m.opt<List<Object?>>('thumb_packs')?.map(_pack).toList(),
    );
  }

  /// Reads the plaintext of a type-5 object: one gzip member, bounded.
  static ShareManifest decodePlaintext(Uint8List gz) {
    final Uint8List cbor;
    try {
      cbor = gunzipBounded(gz, maxManifestCborBytes);
    } on RecordFormatException catch (e) {
      throw MalformedDataException('manifest gzip: ${e.message}');
    }
    return decodeCbor(cbor);
  }
}

ManifestEntry _entry(Object? v) {
  final m = _Map(v, 'entry', const {
    'path',
    'size',
    'mime',
    'mtime',
    'fk',
    'object_id',
    'msgs',
    'hashes',
    'thumb',
    'thumb_pack',
    'media',
  });
  final media = m.opt<Map<Object, Object?>>('media');
  return ManifestEntry(
    path: m.req<String>('path'),
    size: m.req<int>('size'),
    mime: m.req<String>('mime'),
    mtime: m.req<int>('mtime'),
    fk: m.req<Uint8List>('fk'),
    objectId: m.req<Uint8List>('object_id'),
    msgs: _ints(m.req<List<Object?>>('msgs')),
    hashes: m.req<List<Object?>>('hashes').map(_bytes).toList(),
    thumb: m.opt<int>('thumb'),
    thumbPack: m.opt<int>('thumb_pack'),
    media: media == null ? null : _media(media),
  );
}

ManifestMedia _media(Object? v) {
  final m = _Map(v, 'media', const {'w', 'h', 'duration_ms', 'taken_at'});
  return ManifestMedia(
    width: m.opt<int>('w'),
    height: m.opt<int>('h'),
    durationMs: m.opt<int>('duration_ms'),
    takenAt: m.opt<int>('taken_at'),
  );
}

ManifestPack _pack(Object? v) {
  final m = _Map(v, 'pack', const {
    'object_id',
    'fk',
    'size',
    'msgs',
    'hashes',
  });
  return ManifestPack(
    objectId: m.req<Uint8List>('object_id'),
    fk: m.req<Uint8List>('fk'),
    size: m.req<int>('size'),
    msgs: _ints(m.req<List<Object?>>('msgs')),
    hashes: m.req<List<Object?>>('hashes').map(_bytes).toList(),
  );
}

List<int> _ints(List<Object?> l) => [
  for (final x in l)
    if (x is int) x else _bad('integer list'),
];

Uint8List _bytes(Object? x) => x is Uint8List ? x : _bad('byte string');

/// A CBOR map with text keys from a fixed set.
final class _Map {
  _Map(Object? v, this.what, Set<String> known) {
    if (v is! Map<Object, Object?>) _bad('$what is not a map');
    for (final k in v.keys) {
      if (k is! String || !known.contains(k)) _bad('$what: unknown key');
    }
    m = v;
  }

  final String what;
  late final Map<Object, Object?> m;

  T req<T>(String k) {
    final x = m[k];
    if (x is! T) _bad('$what: bad field $k');
    return x;
  }

  T? opt<T>(String k) {
    if (!m.containsKey(k)) return null;
    final x = m[k];
    if (x is! T) _bad('$what: bad field $k');
    return x;
  }
}

Never _bad(String what) => throw MalformedDataException('manifest: $what');

void _date(int v, String what) {
  if (v < -maxUserDateMs || v > maxUserDateMs) _bad('$what out of range');
}

void _len(Uint8List b, int n, String what) {
  if (b.length != n) _bad(what);
}

void _parts(List<int> msgs, List<Uint8List> hashes) {
  if (msgs.isEmpty || msgs.length > ObjectFormat.maxPartCount) _bad('msgs');
  if (hashes.length != msgs.length) _bad('hashes');
  for (final id in msgs) {
    if (id < 1) _bad('msg id');
  }
  for (final h in hashes) {
    _len(h, 32, 'part hash');
  }
}

/// SHARE-4-a: `/`-separated segments, none empty, `.` or `..`, no NUL.
void _path(String p) {
  if (p.isEmpty) _bad('empty path');
  for (final s in p.split('/')) {
    if (s.isEmpty || s == '.' || s == '..' || s.contains('\u0000')) {
      _bad('path segment');
    }
  }
}

/// Encrypts [manifest] as a type-5 object of one part with `FK = mfk`
/// (always padded, CRYPTO-5.6-e). Returns the part file.
Future<Uint8List> sealManifestObject({
  required CryptoPrimitives crypto,
  required SecureKey mfk,
  required ShareManifest manifest,
  // Vectors pass a gzip that gives the same bytes on every platform; the
  // default (zlib on native) may differ between systems (SYNC-4.4-z).
  Uint8List Function(Uint8List cbor) gzip = gzipBytes,
}) async {
  final data = gzip(manifest.encodeCbor());
  final enc = ObjectEncryptor(crypto);
  final header = enc.newHeader(
    fk: mfk,
    type: ObjectType.shareManifest,
    padded: true,
  );
  final out = BytesBuilder(copy: false);
  await for (final p in enc.encrypt(
    fk: mfk,
    header: header,
    dataLength: data.length,
    data: Stream.value(data),
  )) {
    if (p.partIndex != 0) {
      throw const CryptoUsageError('a manifest is one part');
    }
    out.add(p.bytes);
  }
  return out.takeBytes();
}

/// Opens the manifest object [part] with [mfk] (SHARE-4-a): type 5, one
/// part, `key_commit` first; the real length comes from the padding tail
/// (the manifest message has no caption).
Future<ShareManifest> openManifestObject({
  required CryptoPrimitives crypto,
  required SecureKey mfk,
  required Uint8List part,
}) async {
  final header = PartHeader.decode(part);
  if (header.partCount != 1) {
    throw const MalformedDataException('manifest: more than one part');
  }
  if (header.object.type != ObjectType.shareManifest) {
    throw const MalformedDataException('manifest: not a type 5 object');
  }
  final source = MemoryPartSource([part]);
  // First pass: the length tail (CRYPTO-5.6-a) with a provisional size.
  final probe = await ObjectReader.open(
    crypto: crypto,
    fk: mfk,
    source: source,
    dataLength: 0,
    partCount: 1,
    expectedType: ObjectType.shareManifest,
  );
  final int length;
  try {
    final total = probe.layout.totalLength;
    final tail = BytesBuilder(copy: false);
    final first = (total - 8) ~/ ObjectFormat.chunkSize;
    for (var i = first; i <= probe.layout.lastChunk; i++) {
      final plain = await probe.readChunk(i);
      final base = i * ObjectFormat.chunkSize;
      tail.add(
        Uint8List.sublistView(plain, total - 8 > base ? total - 8 - base : 0),
      );
    }
    length = ByteReader(tail.takeBytes()).u64();
    if (length > total - 8) {
      throw const IntegrityException('manifest: length tail out of range');
    }
  } finally {
    probe.close();
  }
  final reader = await ObjectReader.open(
    crypto: crypto,
    fk: mfk,
    source: source,
    dataLength: length,
    partCount: 1,
    expectedType: ObjectType.shareManifest,
  );
  try {
    final b = BytesBuilder(copy: false);
    await for (final c in reader.readAll()) {
      b.add(c);
    }
    return ShareManifest.decodePlaintext(b.takeBytes());
  } finally {
    reader.close();
  }
}
