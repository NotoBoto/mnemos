/// Thin wrappers over libsodium (CRYPTO-2-a): the only place in the core that
/// calls `package:sodium` crypto functions directly.
library;

import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';

import 'errors.dart';
import 'random.dart';

/// Size constants of the primitives (CRYPTO_SPEC.md, section 2).
abstract final class CryptoSizes {
  static const key = 32;
  static const nonce = 24; // XChaCha20-Poly1305 IETF
  static const mac = 16;
  static const salt = 16; // crypto_pwhash_SALTBYTES
  static const hash = 32; // BLAKE2b-256
  static const kdfContext = 8;
}

/// libsodium primitives used by Mnemos. Holds a [SodiumSumo] instance supplied
/// by the caller (the core never initialises libsodium itself) and the random
/// source (always [SodiumRandom] outside test-vector generation).
final class CryptoPrimitives {
  CryptoPrimitives(this.sodium, {RandomSource? random})
    : random = random ?? SodiumRandom(sodium);

  final SodiumSumo sodium;
  final RandomSource random;

  Aead get _aead => sodium.crypto.aeadXChaCha20Poly1305IETF;

  // ---------------------------------------------------------------- random

  Uint8List randomBytes(int length) => random.bytes(length);

  /// New random 32-byte key in libsodium secure memory.
  SecureKey randomKey() {
    final bytes = random.bytes(CryptoSizes.key);
    try {
      return sodium.secureCopy(bytes);
    } finally {
      wipe(bytes);
    }
  }

  // ---------------------------------------------------------------- AEAD

  /// XChaCha20-Poly1305 IETF encryption; returns ciphertext || tag.
  Uint8List aeadEncrypt({
    required SecureKey key,
    required Uint8List nonce,
    required Uint8List plaintext,
    required Uint8List ad,
  }) {
    _checkNonce(nonce);
    return _aead.encrypt(
      message: plaintext,
      nonce: nonce,
      key: key,
      additionalData: ad,
    );
  }

  /// XChaCha20-Poly1305 IETF decryption. Any failure (wrong key, AD, nonce,
  /// modified data, too short input) is an [AuthenticationException].
  Uint8List aeadDecrypt({
    required SecureKey key,
    required Uint8List nonce,
    required Uint8List ciphertext,
    required Uint8List ad,
  }) {
    _checkNonce(nonce);
    if (ciphertext.length < CryptoSizes.mac) {
      throw const AuthenticationException('ciphertext too short');
    }
    try {
      return _aead.decrypt(
        cipherText: ciphertext,
        nonce: nonce,
        key: key,
        additionalData: ad,
      );
    } on SodiumException {
      throw const AuthenticationException('decryption failed');
    }
  }

  /// Wraps a 32-byte key: `nonce(24) || AEAD(kek, key)(48)`.
  Uint8List wrapKey({
    required SecureKey kek,
    required SecureKey key,
    required Uint8List ad,
    Uint8List? nonce,
  }) {
    final n = nonce ?? randomBytes(CryptoSizes.nonce);
    final plain = key.extractBytes();
    try {
      final ct = aeadEncrypt(key: kek, nonce: n, plaintext: plain, ad: ad);
      return Uint8List.fromList([...n, ...ct]);
    } finally {
      wipe(plain);
    }
  }

  /// Opens a 72-byte wrap made by [wrapKey]. Throws [AuthenticationException].
  SecureKey unwrapKey({
    required SecureKey kek,
    required Uint8List wrapped,
    required Uint8List ad,
  }) {
    if (wrapped.length !=
        CryptoSizes.nonce + CryptoSizes.key + CryptoSizes.mac) {
      throw const MalformedDataException('wrapped key has wrong length');
    }
    final plain = aeadDecrypt(
      key: kek,
      nonce: Uint8List.sublistView(wrapped, 0, CryptoSizes.nonce),
      ciphertext: Uint8List.sublistView(wrapped, CryptoSizes.nonce),
      ad: ad,
    );
    try {
      return sodium.secureCopy(plain);
    } finally {
      wipe(plain);
    }
  }

  // ---------------------------------------------------------------- KDF

  /// `crypto_kdf_derive_from_key(32, subkey_id = 1, ctx, parent)`
  /// (CRYPTO-3-a). [context] must be exactly 8 ASCII bytes.
  SecureKey deriveKey(SecureKey parent, String context) {
    if (context.length != CryptoSizes.kdfContext ||
        context.codeUnits.any((c) => c < 0x21 || c > 0x7e)) {
      throw CryptoUsageError('KDF context must be 8 printable ASCII bytes');
    }
    if (parent.length != CryptoSizes.key) {
      throw CryptoUsageError('KDF parent key must be 32 bytes');
    }
    return sodium.crypto.kdf.deriveFromKey(
      masterKey: parent,
      context: context,
      subkeyId: BigInt.one,
      subkeyLen: CryptoSizes.key,
    );
  }

  // ---------------------------------------------------------------- Argon2id

  /// Argon2id13 (`crypto_pwhash`), 32-byte output (CRYPTO-4.1-a).
  /// [memLimitKiB] is in KiB as stored in `keys.bin`. Callers must validate
  /// the limits against the spec bounds BEFORE calling (CRYPTO-4.3-b).
  SecureKey argon2id({
    required Uint8List password,
    required Uint8List salt,
    required int opsLimit,
    required int memLimitKiB,
  }) {
    if (salt.length != CryptoSizes.salt) {
      throw CryptoUsageError('salt must be 16 bytes');
    }
    final pw = Int8List.fromList(password);
    try {
      return sodium.crypto.pwhash.callRaw(
        outLen: CryptoSizes.key,
        password: pw,
        salt: salt,
        opsLimit: opsLimit,
        memLimit: memLimitKiB * 1024,
        alg: CryptoPwhashAlgorithm.argon2id13,
      );
    } finally {
      pw.fillRange(0, pw.length, 0);
    }
  }

  // ---------------------------------------------------------------- BLAKE2b

  /// BLAKE2b-256, optionally keyed (`crypto_generichash`).
  Uint8List blake2b(Uint8List data, {SecureKey? key}) => sodium.crypto
      .genericHash(message: data, outLen: CryptoSizes.hash, key: key);

  /// Streaming BLAKE2b-256, optionally keyed.
  Future<Uint8List> blake2bStream(
    Stream<List<int>> data, {
    SecureKey? key,
  }) async {
    final consumer = sodium.crypto.genericHash.createConsumer(
      outLen: CryptoSizes.hash,
      key: key,
    );
    try {
      await consumer.addStream(
        data.map((c) => c is Uint8List ? c : Uint8List.fromList(c)),
      );
    } catch (_) {
      // Free (and wipe) the native state, which may hold key material.
      try {
        await consumer.close();
      } catch (_) {}
      rethrow;
    }
    return consumer.close();
  }

  // ---------------------------------------------------------------- compare

  /// Constant-time equality (`sodium_memcmp`, CRYPTO-2-c). Lengths are public.
  bool constantTimeEquals(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    return sodium.memcmp(a, b);
  }

  // ---------------------------------------------------------------- misc

  SecureKey secureCopy(Uint8List bytes) => sodium.secureCopy(bytes);

  void _checkNonce(Uint8List nonce) {
    if (nonce.length != CryptoSizes.nonce) {
      throw CryptoUsageError('nonce must be 24 bytes');
    }
  }
}

/// Overwrites a Dart-heap buffer with zeros. Best effort: the GC may have
/// copied it before; long-lived secrets live in [SecureKey] instead.
void wipe(Uint8List bytes) => bytes.fillRange(0, bytes.length, 0);
