/// The mirror map (INDEX_SYNC_SPEC.md 12.2, SYNC-12.2-a): for every copied
/// message of the channel — its original `msg_id`, original date, kind and
/// where the copy lies. Written into the mirror in batches as encrypted
/// type-8 objects whose FK is wrapped by IK (CRYPTO-9-b, AD "mmap"), so the
/// map opens with the master key alone, before any index exists.
library;

import 'dart:typed_data';

import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../crypto/errors.dart';
import '../crypto/fk_wrap.dart';
import '../crypto/key_hierarchy.dart';
import '../crypto/primitives.dart';
import '../format/cbor.dart';
import '../format/part_header.dart';
import '../sync/object_io.dart';

/// Kind of a copied message (SYNC-12.2-a).
enum MirrorKind {
  /// A part of an object (file, pack, snapshot, journal block, map).
  part(1),

  /// A journal record (`μj1:` text).
  journal(2),

  /// `keys.bin`, the notice and any other document or text.
  service(3);

  const MirrorKind(this.code);
  final int code;

  static MirrorKind? of(int code) {
    for (final k in values) {
      if (k.code == code) return k;
    }
    return null;
  }
}

/// One message in the map.
final class MirrorEntry {
  const MirrorEntry({
    required this.origMsg,
    required this.origDate,
    required this.kind,
    required this.loc,
  });

  final int origMsg;
  final int origDate;
  final MirrorKind kind;

  /// Where the copy lies: the message id in a mirror channel (int), the
  /// relative path on disk (String), or null when the filter left it out.
  final Object? loc;

  List<Object?> toCbor() => [origMsg, origDate, kind.code, loc];

  static MirrorEntry fromCbor(Object? v) {
    if (v is! List || v.length != 4) {
      throw const MalformedDataException('bad mirror map entry');
    }
    final [id, date, kind, loc] = v;
    final k = kind is int ? MirrorKind.of(kind) : null;
    if (id is! int || id < 1 || date is! int || date < 0 || k == null) {
      throw const MalformedDataException('bad mirror map entry');
    }
    if (loc != null && loc is! int && loc is! String) {
      throw const MalformedDataException('bad mirror map location');
    }
    if (loc is String && !isSafeMirrorPath(loc)) {
      throw const MalformedDataException('bad mirror map path');
    }
    return MirrorEntry(origMsg: id, origDate: date, kind: k, loc: loc);
  }
}

/// A relative path inside the mirror folder: no absolute path, no `..`, no
/// backslash (a forged map must not point outside the folder).
bool isSafeMirrorPath(String p) =>
    p.isNotEmpty &&
    !p.startsWith('/') &&
    !p.contains('\\') &&
    !p.contains(':') &&
    p.split('/').every((s) => s.isNotEmpty && s != '.' && s != '..');

/// One batch of the map (open text of a type-8 object).
final class MirrorMapBatch {
  MirrorMapBatch({
    required this.mirrorId,
    required this.n,
    required this.epoch,
    required this.entries,
  });

  final Uint8List mirrorId;

  /// Number of the batch, from 0.
  final int n;
  final int epoch;

  /// Ascending by [MirrorEntry.origMsg].
  final List<MirrorEntry> entries;

  Uint8List encode() => cborEncode({
    'v': 1,
    'mirror': mirrorId,
    'n': n,
    'epoch': epoch,
    'e': [for (final e in entries) e.toCbor()],
  });

  static MirrorMapBatch decode(Uint8List bytes) {
    final v = cborDecode(bytes);
    if (v is! Map ||
        v.length != 5 ||
        v['v'] != 1 ||
        v['mirror'] is! Uint8List ||
        v['n'] is! int ||
        v['epoch'] is! int ||
        v['e'] is! List) {
      throw const MalformedDataException('bad mirror map batch');
    }
    final entries = [for (final e in v['e']! as List) MirrorEntry.fromCbor(e)];
    for (var i = 1; i < entries.length; i++) {
      if (entries[i].origMsg <= entries[i - 1].origMsg) {
        throw const MalformedDataException('mirror map not ascending');
      }
    }
    final n = v['n']! as int;
    if (n < 0) throw const MalformedDataException('bad mirror map batch');
    return MirrorMapBatch(
      mirrorId: v['mirror']! as Uint8List,
      n: n,
      epoch: v['epoch']! as int,
      entries: entries,
    );
  }
}

/// A part file of an object as it is stored in a mirror: the document name
/// (`<object_id hex>.<part>.mnm`), its bytes and the sealed caption.
final class PartFile {
  const PartFile(this.fileName, this.bytes, this.caption);
  final String fileName;
  final Uint8List bytes;
  final String caption;
}

/// Encrypts a batch as a type-8 object (SYNC-12.2-a, CRYPTO-9-b) and
/// returns its part files with sealed captions holding `fk_wrapped`.
Future<List<PartFile>> sealMapBatch({
  required CryptoPrimitives crypto,
  required KeyRing keys,
  required MirrorMapBatch batch,
}) async {
  final sink = _CollectingChannel();
  final up = await uploadObject(
    crypto: crypto,
    keys: keys,
    channel: sink,
    type: ObjectType.mirrorMap,
    data: batch.encode(),
    mime: 'application/cbor',
    mtimeMs: 0,
  );
  wipe(up.fk);
  return sink.files;
}

/// Opens a map object from its part files (in any order). Returns null for
/// anything that is not a complete, authentic type-8 object: the caller
/// treats a missing batch as a damaged map (SYNC-12.2-b).
Future<MirrorMapBatch?> openMapObject({
  required CryptoPrimitives crypto,
  required KeyRing keys,
  required List<(String fileName, String caption, Future<Uint8List> Function())>
  parts,
}) async {
  final opened = <int, (FoundCaption, Future<Uint8List> Function())>{};
  for (var i = 0; i < parts.length; i++) {
    final (name, caption, load) = parts[i];
    final c = openPartCaption(
      crypto: crypto,
      keys: keys,
      entry: ChannelEntry(id: i + 1, date: 0, fileName: name, caption: caption),
    );
    if (c == null || c.caption.type != ObjectType.mirrorMap) return null;
    opened[c.caption.partIndex] = (c, load);
  }
  if (opened.isEmpty) return null;
  final first = opened.values.first.$1.caption;
  if (opened.length != first.partCount) return null;
  final ordered = [for (var i = 0; i < first.partCount; i++) opened[i]];
  if (ordered.any((p) => p == null)) return null;
  for (final p in ordered) {
    final c = p!.$1.caption;
    if (!bytesEqual(c.objectId, first.objectId) || c.size != first.size) {
      return null;
    }
  }
  final wrapped = first.fkWrapped;
  if (wrapped == null) return null;
  try {
    final fk = unwrapObjectKey(
      crypto: crypto,
      keys: keys,
      type: ObjectType.mirrorMap,
      objectId: first.objectId,
      fkWrapped: wrapped,
      minKeyVersion: 1,
    );
    try {
      final source = _LoadingChannel([for (final p in ordered) p!.$2]);
      final plain = await downloadObject(
        crypto: crypto,
        channel: source,
        fk: fk,
        objectId: first.objectId,
        type: ObjectType.mirrorMap,
        size: first.size,
        msgIds: [for (var i = 0; i < ordered.length; i++) i],
        partHashes: [for (final p in ordered) p!.$1.caption.partHash],
      );
      return MirrorMapBatch.decode(plain);
    } finally {
      fk.dispose();
    }
  } on MnemosCryptoException {
    return null;
  }
}

/// Collects the documents [uploadObject] sends.
final class _CollectingChannel implements StorageChannel {
  final List<PartFile> files = [];

  @override
  Future<int> sendDocument(
    String fileName,
    Uint8List bytes, {
    String? caption,
  }) async {
    files.add(PartFile(fileName, bytes, caption!));
    return files.length;
  }

  @override
  Future<Uint8List> downloadDocument(int msgId) => throw UnsupportedError('');
  @override
  Future<void> editCaption(int msgId, String caption) =>
      throw UnsupportedError('');
  @override
  Future<void> setPinned(int msgId, {required bool pinned}) =>
      throw UnsupportedError('');
  @override
  Future<List<int>> pinnedMessages() => throw UnsupportedError('');
  @override
  Future<List<ChannelEntry?>> getMessages(List<int> ids) =>
      throw UnsupportedError('');
  @override
  Future<List<ChannelEntry>> history({int afterId = 0, int limit = 100}) =>
      throw UnsupportedError('');
  @override
  Future<void> deleteMessages(List<int> ids) => throw UnsupportedError('');
}

/// Serves part files by index to [downloadObject].
final class _LoadingChannel implements StorageChannel {
  _LoadingChannel(this.loads);
  final List<Future<Uint8List> Function()> loads;

  @override
  Future<Uint8List> downloadDocument(int msgId) => loads[msgId]();

  @override
  Future<int> sendDocument(String n, Uint8List b, {String? caption}) =>
      throw UnsupportedError('');
  @override
  Future<void> editCaption(int msgId, String caption) =>
      throw UnsupportedError('');
  @override
  Future<void> setPinned(int msgId, {required bool pinned}) =>
      throw UnsupportedError('');
  @override
  Future<List<int>> pinnedMessages() => throw UnsupportedError('');
  @override
  Future<List<ChannelEntry?>> getMessages(List<int> ids) =>
      throw UnsupportedError('');
  @override
  Future<List<ChannelEntry>> history({int afterId = 0, int limit = 100}) =>
      throw UnsupportedError('');
  @override
  Future<void> deleteMessages(List<int> ids) => throw UnsupportedError('');
}
