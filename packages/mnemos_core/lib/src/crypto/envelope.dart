/// Envelopes for small objects: captions `μ1:` and journal records `μj1:`
/// (CRYPTO_SPEC.md, section 6).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';

import 'bytes.dart';
import 'errors.dart';
import 'key_hierarchy.dart';
import 'primitives.dart';

abstract final class EnvelopeFormat {
  static const version = 1;

  /// `version(1) + key_version(4) + nonce(24) + tag(16)`.
  static const overhead = 1 + 4 + CryptoSizes.nonce + CryptoSizes.mac;
  static const captionPrefix = 'μ1:';
  static const journalPrefix = 'μj1:';

  /// Telegram limits (CRYPTO_SPEC.md sections 4.1 of INDEX_SYNC, 7).
  static const captionMaxChars = 1024;
  static const textMaxChars = 4096;

  /// Caption CBOR budget (CRYPTO-7-b, CRYPTO-7-d).
  static const captionPlaintextBudget = 696;

  /// Every caption plaintext is exactly this long: `length(u32) || CBOR ||
  /// zeros` (CRYPTO-7-d), so the caption text is always 997 characters.
  static const captionPaddedSize = 700;

  /// Journal records are padded to a multiple of this (CRYPTO-6-c).
  static const journalBlock = 256;

  /// Largest journal payload (gzip(CBOR)) that still fits one text message:
  /// 4092 base64url chars → 3069 bytes → 3024 plaintext → 2816 after
  /// padding → minus the u32 length. Larger batches go to a type-4 object.
  static const journalMaxPayload = 2812;

  static const storageIdSize = 16;
}

/// `version(u8 = 1) || key_version(u32) || nonce(24) || AEAD(key, pt, AD)`
/// (CRYPTO-6-a). The AD passed by the caller must already contain
/// `key_version`; [sealEnvelope] and [openEnvelope] build it via [adFor].
Uint8List sealEnvelope({
  required CryptoPrimitives crypto,
  required SecureKey key,
  required int keyVersion,
  required Uint8List plaintext,
  required Uint8List ad,
  Uint8List? nonce,
}) {
  final n = nonce ?? crypto.randomBytes(CryptoSizes.nonce);
  final ct = crypto.aeadEncrypt(
    key: key,
    nonce: n,
    plaintext: plaintext,
    ad: ad,
  );
  return concatBytes([u8(EnvelopeFormat.version), u32(keyVersion), n, ct]);
}

/// Parsed envelope header (before decryption).
final class EnvelopeHeader {
  EnvelopeHeader(this.keyVersion, this.nonce, this.ciphertext);

  final int keyVersion;
  final Uint8List nonce;
  final Uint8List ciphertext;

  static EnvelopeHeader parse(Uint8List bytes) {
    if (bytes.length < EnvelopeFormat.overhead) {
      throw const MalformedDataException('envelope too short');
    }
    final r = ByteReader(bytes);
    final version = r.u8();
    if (version != EnvelopeFormat.version) {
      throw NeedsNewerVersionException('envelope version $version');
    }
    final kv = r.u32();
    if (kv < 1) throw const MalformedDataException('key_version 0');
    final nonce = r.bytes(CryptoSizes.nonce);
    return EnvelopeHeader(kv, nonce, r.bytes(r.remaining));
  }
}

/// `<prefix>` + base64url without `=` (CRYPTO-6-b).
String envelopeToText(String prefix, Uint8List envelope) =>
    prefix + base64Url.encode(envelope).replaceAll('=', '');

final _b64url = RegExp(r'^[A-Za-z0-9_-]*$');

/// Strict, canonical base64url without padding (CRYPTO-6-b).
Uint8List decodeBase64UrlStrict(String s) {
  if (!_b64url.hasMatch(s) || s.length % 4 == 1) {
    throw const MalformedDataException('not canonical base64url');
  }
  final padded = s + '=' * ((4 - s.length % 4) % 4);
  final Uint8List out;
  try {
    out = base64Url.decode(padded);
  } on FormatException {
    throw const MalformedDataException('not canonical base64url');
  }
  // Reject non-zero unused bits: exactly one text form per byte string.
  if (base64Url.encode(out).replaceAll('=', '') != s) {
    throw const MalformedDataException('not canonical base64url');
  }
  return out;
}

Uint8List envelopeFromText(String prefix, String text) {
  if (!text.startsWith(prefix)) {
    throw const MalformedDataException('wrong envelope prefix');
  }
  return decodeBase64UrlStrict(text.substring(prefix.length));
}

/// Captions and journal records of one storage.
///
/// Keys come from the [KeyRing] by the `key_version` written in each
/// envelope (CRYPTO-3-c); a missing version raises
/// [KeyVersionUnavailableException] (CRYPTO-4.5-b).
final class EnvelopeCodec {
  EnvelopeCodec(this._crypto, this._keys);

  final CryptoPrimitives _crypto;
  final KeyRing _keys;

  // ----------------------------------------------------------- captions

  /// AD of a caption: `"cap" || key_version(u32) || object_id ||
  /// part_index(u32)` (CRYPTO-6-b table).
  static Uint8List captionAd(
    int keyVersion,
    Uint8List objectId,
    int partIndex,
  ) => concatBytes([label('cap'), u32(keyVersion), objectId, u32(partIndex)]);

  /// Seals caption [plaintext] (CBOR, ≤ 696 bytes, padded to 700, CRYPTO-7-b,
  /// CRYPTO-7-d) for part
  /// [partIndex] of [objectId] with CapK of the current key version.
  String sealCaption({
    required Uint8List objectId,
    required int partIndex,
    required Uint8List plaintext,
    Uint8List? nonce,
  }) {
    if (plaintext.length > EnvelopeFormat.captionPlaintextBudget) {
      throw const CryptoUsageError('caption over the 696-byte budget');
    }
    final kv = _keys.currentVersion;
    final padded = Uint8List(EnvelopeFormat.captionPaddedSize)
      ..setRange(0, 4, u32(plaintext.length))
      ..setRange(4, 4 + plaintext.length, plaintext);
    final env = sealEnvelope(
      crypto: _crypto,
      key: _keys.captionKey(kv),
      keyVersion: kv,
      plaintext: padded,
      ad: captionAd(kv, objectId, partIndex),
      nonce: nonce,
    );
    final text = envelopeToText(EnvelopeFormat.captionPrefix, env);
    assert(text.length <= EnvelopeFormat.captionMaxChars);
    return text;
  }

  /// Opens the caption of part [partIndex] of [objectId] (both taken from the
  /// part header the caption is attached to). A caption moved from another
  /// part or object fails authentication.
  ///
  /// [minKeyVersion] (CRYPTO-4.5-e): the lowest `key_version` allowed at the
  /// caption's position in the channel — the version of the last winning
  /// `keys.rotate` before it (`RotationState.minKeyVersionAt`), 1 if none.
  Uint8List openCaption(
    String text, {
    required Uint8List objectId,
    required int partIndex,
    required int minKeyVersion,
  }) {
    if (text.length > EnvelopeFormat.captionMaxChars) {
      throw const MalformedDataException('caption too long');
    }
    final h = EnvelopeHeader.parse(
      envelopeFromText(EnvelopeFormat.captionPrefix, text),
    );
    checkMinKeyVersion(h.keyVersion, minKeyVersion);
    final key = _keys.captionKey(h.keyVersion);
    final padded = _crypto.aeadDecrypt(
      key: key,
      nonce: h.nonce,
      ciphertext: h.ciphertext,
      ad: captionAd(h.keyVersion, objectId, partIndex),
    );
    return unpadCaption(padded);
  }

  /// CRYPTO-7-d: `length(u32) || CBOR || zeros`, exactly 700 bytes, the
  /// length at most 696, the padding all zeros.
  static Uint8List unpadCaption(Uint8List padded) {
    if (padded.length != EnvelopeFormat.captionPaddedSize) {
      throw const MalformedDataException('caption plaintext is not 700 bytes');
    }
    final n = ByteData.sublistView(padded).getUint32(0);
    if (n > EnvelopeFormat.captionPlaintextBudget) {
      throw const MalformedDataException('caption length over 696');
    }
    for (var i = 4 + n; i < padded.length; i++) {
      if (padded[i] != 0) {
        throw const MalformedDataException('caption padding is not zero');
      }
    }
    return Uint8List.fromList(padded.sublist(4, 4 + n));
  }

  // ----------------------------------------------------------- journal

  /// AD of a journal record: `"jrn" || key_version(u32) || storage_id ||
  /// channel_epoch(u32)` (CRYPTO-6-b table, CRYPTO-6-d). `dev` and `seq`
  /// are authenticated inside the plaintext (INDEX_SYNC_SPEC.md 4.1): a
  /// reader cannot know them before decryption (decision of session 2a,
  /// see CRYPTO_SPEC.md section 6). A record of one channel epoch does not
  /// open in another (its message ids belong to its own channel).
  static Uint8List journalAd(
    int keyVersion,
    Uint8List storageId,
    int channelEpoch,
  ) {
    if (storageId.length != EnvelopeFormat.storageIdSize) {
      throw const CryptoUsageError('storage_id must be 16 bytes');
    }
    return concatBytes([
      label('jrn'),
      u32(keyVersion),
      storageId,
      u32(channelEpoch),
    ]);
  }

  /// Seals a journal record with JK of the current key version. [payload] is
  /// `gzip(CBOR)` of the record; it is padded to a multiple of 256 bytes
  /// (CRYPTO-6-c).
  String sealJournal({
    required Uint8List storageId,
    required int channelEpoch,
    required Uint8List payload,
    Uint8List? nonce,
  }) {
    final kv = _keys.currentVersion;
    final plain = padJournalPayload(payload);
    try {
      final env = sealEnvelope(
        crypto: _crypto,
        key: _keys.journalKey(kv),
        keyVersion: kv,
        plaintext: plain,
        ad: journalAd(kv, storageId, channelEpoch),
        nonce: nonce,
      );
      return envelopeToText(EnvelopeFormat.journalPrefix, env);
    } finally {
      wipe(plain);
    }
  }

  /// Opens a journal record of storage [storageId] sealed in channel epoch
  /// [channelEpoch]; returns the payload. A record of another storage or
  /// another epoch fails authentication (CRYPTO-6-d). [minKeyVersion]: as
  /// in [openCaption] (CRYPTO-4.5-e). After a successful open,
  /// [journalKeyVersionOf] gives the authenticated sealing version (needed for
  /// `keys.rotate`, CRYPTO-4.5-d).
  ///
  /// An own record rejected this way is not lost: the caller keeps it as
  /// plaintext and re-seals it with the new version (CRYPTO-4.5-f).
  Uint8List openJournal(
    String text, {
    required Uint8List storageId,
    required int channelEpoch,
    required int minKeyVersion,
  }) => unpadJournalPayload(
    openJournalPadded(
      text,
      storageId: storageId,
      channelEpoch: channelEpoch,
      minKeyVersion: minKeyVersion,
    ),
  );

  /// [openJournal] without removing the padding: the AEAD plaintext
  /// `length(u32) || gzip(CBOR) || zeros`. A bad padding inside an authentic
  /// envelope is a record not understood, not an unauthentic one (CRYPTO-6-c,
  /// SYNC-4.2-u), so the journal reader unpads it itself.
  Uint8List openJournalPadded(
    String text, {
    required Uint8List storageId,
    required int channelEpoch,
    required int minKeyVersion,
  }) {
    if (text.length > EnvelopeFormat.textMaxChars) {
      throw const MalformedDataException('journal record too long');
    }
    final h = EnvelopeHeader.parse(
      envelopeFromText(EnvelopeFormat.journalPrefix, text),
    );
    checkMinKeyVersion(h.keyVersion, minKeyVersion);
    final key = _keys.journalKey(h.keyVersion);
    return _crypto.aeadDecrypt(
      key: key,
      nonce: h.nonce,
      ciphertext: h.ciphertext,
      ad: journalAd(h.keyVersion, storageId, channelEpoch),
    );
  }

  /// SYNC-12.2-c: the epoch, from 0 to [maxEpoch], that journal record
  /// [text] was sealed in, with its padded payload; null if it opens in
  /// none. The key of its version must be held.
  (int, Uint8List)? openJournalAnyEpoch(
    String text, {
    required Uint8List storageId,
    required int maxEpoch,
  }) {
    if (text.length > EnvelopeFormat.textMaxChars) return null;
    final h = EnvelopeHeader.parse(
      envelopeFromText(EnvelopeFormat.journalPrefix, text),
    );
    final key = _keys.journalKey(h.keyVersion);
    for (var epoch = 0; epoch <= maxEpoch; epoch++) {
      try {
        final padded = _crypto.aeadDecrypt(
          key: key,
          nonce: h.nonce,
          ciphertext: h.ciphertext,
          ad: journalAd(h.keyVersion, storageId, epoch),
        );
        return (epoch, padded);
      } on MnemosCryptoException {
        // Not this one.
      }
    }
    return null;
  }
}

/// `key_version` of a journal record (`μj1:`). It is authenticated (it is in
/// the AD) once [EnvelopeCodec.openJournal] has succeeded on the same text.
int journalKeyVersionOf(String text) =>
    EnvelopeHeader.parse(envelopeFromText(EnvelopeFormat.journalPrefix, text))
        .keyVersion;

/// `key_version` a caption (`μ1:`) names, not authenticated; null for any
/// other text.
int? captionKeyVersionOf(String text) {
  try {
    return EnvelopeHeader.parse(
      envelopeFromText(EnvelopeFormat.captionPrefix, text),
    ).keyVersion;
  } on MnemosCryptoException {
    return null;
  }
}

/// CRYPTO-4.5-e: data positioned after a winning `keys.rotate{v}` must use
/// key version ≥ v; an older version there is a forgery by a holder of an
/// old MK. Checked before any decryption.
void checkMinKeyVersion(int keyVersion, int minKeyVersion) {
  if (minKeyVersion < 1) {
    throw const CryptoUsageError('minKeyVersion starts at 1');
  }
  if (keyVersion < minKeyVersion) {
    throw IntegrityException(
      'key_version $keyVersion is older than $minKeyVersion at this position',
    );
  }
}

/// `length(u32) || payload || zeros` up to a multiple of 256 (CRYPTO-6-c).
Uint8List padJournalPayload(Uint8List payload) {
  if (payload.length > EnvelopeFormat.journalMaxPayload) {
    throw const CryptoUsageError('journal payload too large for a message');
  }
  final raw = 4 + payload.length;
  final total =
      (raw + EnvelopeFormat.journalBlock - 1) ~/
      EnvelopeFormat.journalBlock *
      EnvelopeFormat.journalBlock;
  final out = Uint8List(total);
  out.setRange(0, 4, u32(payload.length));
  out.setRange(4, raw, payload);
  return out;
}

/// Inverse of [padJournalPayload]; checks the length and the zero padding.
Uint8List unpadJournalPayload(Uint8List plain) {
  if (plain.isEmpty || plain.length % EnvelopeFormat.journalBlock != 0) {
    throw const MalformedDataException('journal record not padded');
  }
  final len = ByteReader(plain).u32();
  if (len > plain.length - 4) {
    throw const MalformedDataException('journal length out of range');
  }
  for (var i = 4 + len; i < plain.length; i++) {
    if (plain[i] != 0) {
      throw const MalformedDataException('journal padding not zero');
    }
  }
  return Uint8List.fromList(Uint8List.sublistView(plain, 4, 4 + len));
}
