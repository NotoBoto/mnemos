/// Uploading and downloading whole objects through a [StorageChannel]
/// (CRYPTO_SPEC.md 5, 7, 9). Used by snapshots, packs, re-encryption and
/// the integrity check. Objects are held in memory: big user files go
/// through the transfer queues of stage 2d.
library;

import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';

import '../backend/storage_channel.dart';
import '../crypto/bytes.dart';
import '../crypto/envelope.dart';
import '../crypto/errors.dart';
import '../crypto/fk_wrap.dart';
import '../crypto/key_hierarchy.dart';
import '../crypto/object_cipher.dart';
import '../crypto/primitives.dart';
import '../format/caption.dart';
import '../format/part_header.dart';
import 'ops.dart';

/// One uploaded part.
final class UploadedPart {
  const UploadedPart(this.msgId, this.partHash, this.keyVersion);
  final int msgId;
  final Uint8List partHash;

  /// Key version of its caption (CapK).
  final int keyVersion;
}

/// Result of [uploadObject].
final class UploadedObject {
  UploadedObject({
    required this.objectId,
    required this.type,
    required this.fk,
    required this.size,
    required this.padded,
    required this.parts,
    required this.mime,
    this.cid,
    this.fkWrapped,
  });

  final Uint8List objectId;
  final ObjectType type;

  /// Raw FK. The caller wipes it when done.
  final Uint8List fk;
  final int size;
  final bool padded;
  final String mime;
  final Uint8List? cid;
  final List<UploadedPart> parts;

  /// `fk_wrapped` of its captions (types 2 and 8), else null.
  final Uint8List? fkWrapped;

  List<Map<String, Object?>> get partFields => [
    for (final p in parts) {'msg_id': p.msgId, 'part_hash': p.partHash},
  ];

  /// `object.add` for this object (INDEX_SYNC_SPEC.md 4.2).
  KnownOp addOp({Map<String, Object?>? media}) => KnownOp('object.add', {
    'object_id': objectId,
    'type': type.code,
    'fk': fk,
    'size': size,
    'cid': ?cid,
    'mime': mime,
    'padded': padded,
    'parts': partFields,
    'media': ?media,
  });
}

/// Encrypts [data] as a new object of [type] and uploads its parts with
/// sealed captions (CRYPTO-7-a/b; `fk_wrapped` for snapshots, CRYPTO-9-a).
Future<UploadedObject> uploadObject({
  required CryptoPrimitives crypto,
  required KeyRing keys,
  required StorageChannel channel,
  required ObjectType type,
  required Uint8List data,
  required String mime,
  required int mtimeMs,
  String? path,
  Uint8List? cid,
  bool padded = false,
}) async {
  final fk = crypto.randomKey();
  try {
    final enc = ObjectEncryptor(crypto);
    final header = enc.newHeader(fk: fk, type: type, padded: padded);
    final builders = <BytesBuilder>[];
    await for (final piece in enc.encrypt(
      fk: fk,
      header: header,
      dataLength: data.length,
      data: Stream.value(data),
    )) {
      while (builders.length <= piece.partIndex) {
        builders.add(BytesBuilder(copy: false));
      }
      builders[piece.partIndex].add(piece.bytes);
    }
    final files = [for (final b in builders) b.takeBytes()];
    final objectId = header.objectId;
    final fkWrapped = type.hasWrappedKey
        ? wrapObjectKey(
            crypto: crypto,
            keys: keys,
            type: type,
            objectId: objectId,
            fk: fk,
          )
        : null;
    final rawFk = fk.extractBytes();
    final parts = await sendObjectParts(
      crypto: crypto,
      keys: keys,
      channel: channel,
      objectId: objectId,
      type: type,
      files: files,
      size: data.length,
      mtimeMs: mtimeMs,
      mime: mime,
      fk: fkWrapped == null ? rawFk : null,
      fkWrapped: fkWrapped,
      cid: cid,
      path: path,
    );
    return UploadedObject(
      objectId: objectId,
      type: type,
      fk: rawFk,
      size: data.length,
      padded: header.padded,
      parts: parts,
      mime: mime,
      cid: cid,
      fkWrapped: fkWrapped,
    );
  } finally {
    fk.dispose();
  }
}

/// Sends encrypted part files with sealed captions of the current key
/// version (CRYPTO-7-a/b). Returns the parts in order. [hidden] is asked for
/// each part (SYNC-10-f).
Future<List<UploadedPart>> sendObjectParts({
  required CryptoPrimitives crypto,
  required KeyRing keys,
  required StorageChannel channel,
  required Uint8List objectId,
  required ObjectType type,
  required List<Uint8List> files,
  required int size,
  required int mtimeMs,
  required String mime,
  Uint8List? fk,
  Uint8List? fkWrapped,
  Uint8List? cid,
  String? path,
  bool Function()? hidden,
}) async {
  final codec = EnvelopeCodec(crypto, keys);
  final parts = <UploadedPart>[];
  for (var i = 0; i < files.length; i++) {
    final h = partHash(crypto, files[i]);
    final caption = Caption(
      objectId: objectId,
      type: type,
      partIndex: i,
      partCount: files.length,
      size: size,
      mtime: mtimeMs,
      mime: mime,
      partHash: h,
      fk: fk,
      fkWrapped: fkWrapped,
      cid: cid,
      path: path,
      hidden: hidden?.call() ?? false,
    );
    final kv = keys.currentVersion; // of this caption (CRYPTO-4.5-g)
    final text = codec.sealCaption(
      objectId: objectId,
      partIndex: i,
      plaintext: caption.encode(),
    );
    final id = await channel.sendDocument(
      partFileName(objectId, i),
      files[i],
      caption: text,
    );
    parts.add(UploadedPart(id, h, kv));
  }
  return parts;
}

/// Downloads and decrypts a whole object. Each part is checked against
/// [partHashes] (CRYPTO-5.3-c) when given. Throws [MnemosCryptoException]
/// on any integrity problem.
Future<Uint8List> downloadObject({
  required CryptoPrimitives crypto,
  required StorageChannel channel,
  required SecureKey fk,
  required Uint8List objectId,
  required ObjectType type,
  required int size,
  required List<int> msgIds,
  List<Uint8List>? partHashes,
}) async {
  final files = <Uint8List>[];
  for (var i = 0; i < msgIds.length; i++) {
    final f = await channel.downloadDocument(msgIds[i]);
    if (partHashes != null) verifyPartHash(crypto, f, partHashes[i]);
    files.add(f);
  }
  final reader = await ObjectReader.open(
    crypto: crypto,
    fk: fk,
    source: MemoryPartSource(files),
    dataLength: size,
    partCount: files.length,
    expectedObjectId: objectId,
    expectedType: type,
  );
  try {
    final out = BytesBuilder(copy: false);
    await for (final c in reader.readAll()) {
      out.add(c);
    }
    return out.takeBytes();
  } finally {
    reader.close();
  }
}

/// Like [downloadObject] with a raw FK from the index.
Future<Uint8List> downloadObjectWithRawKey({
  required CryptoPrimitives crypto,
  required StorageChannel channel,
  required Uint8List fk,
  required Uint8List objectId,
  required ObjectType type,
  required int size,
  required List<int> msgIds,
  List<Uint8List>? partHashes,
}) async {
  final key = crypto.secureCopy(Uint8List.fromList(fk));
  try {
    return await downloadObject(
      crypto: crypto,
      channel: channel,
      fk: key,
      objectId: objectId,
      type: type,
      size: size,
      msgIds: msgIds,
      partHashes: partHashes,
    );
  } finally {
    key.dispose();
  }
}

/// An opened caption with where it came from.
final class FoundCaption {
  const FoundCaption(this.msgId, this.date, this.caption, this.keyVersion);
  final int msgId;
  final int date;
  final Caption caption;
  final int keyVersion;
}

/// Opens the caption of a part document, or returns null for anything that
/// is not an authentic part caption (other documents, foreign data,
/// unknown key versions, versions below [minKeyVersion], CRYPTO-4.5-e).
FoundCaption? openPartCaption({
  required CryptoPrimitives crypto,
  required KeyRing keys,
  required ChannelEntry entry,
  int minKeyVersion = 1,
}) {
  final name = parsePartFileName(entry.fileName);
  final text = entry.caption;
  if (name == null || text == null) return null;
  final (hex, index) = name;
  final objectId = hexDecode(hex);
  try {
    final h = EnvelopeHeader.parse(
      envelopeFromText(EnvelopeFormat.captionPrefix, text),
    );
    if (!keys.hasVersion(h.keyVersion)) return null;
    final plain = EnvelopeCodec(crypto, keys).openCaption(
      text,
      objectId: objectId,
      partIndex: index,
      minKeyVersion: minKeyVersion,
    );
    final c = Caption.decode(plain);
    if (!bytesEqual(c.objectId, objectId) || c.partIndex != index) {
      return null;
    }
    return FoundCaption(entry.id, entry.date, c, h.keyVersion);
  } on MnemosCryptoException {
    return null;
  }
}
