import 'dart:convert';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';

/// Result of [cryptoSelfCheck]: shown on the stage-0 placeholder screen.
final class CryptoSelfCheck {
  const CryptoSelfCheck({
    required this.sodiumVersion,
    required this.aeadOk,
    required this.pwhashOk,
  });

  /// libsodium version string, e.g. `1.0.22`.
  final String sodiumVersion;

  /// XChaCha20-Poly1305 (IETF) round trip works and rejects a modified box.
  final bool aeadOk;

  /// Argon2id (`crypto_pwhash`) with minimal limits produces a key.
  final bool pwhashOk;

  bool get ok => aeadOk && pwhashOk;
}

/// Runs a quick, deterministic-outcome check of the crypto primitives the
/// core relies on. It is not a test vector check (that comes in stage 2).
CryptoSelfCheck cryptoSelfCheck(SodiumSumo sodium) => CryptoSelfCheck(
  sodiumVersion: sodium.version.toString(),
  aeadOk: _aeadRoundTrip(sodium),
  pwhashOk: _pwhashWorks(sodium),
);

bool _aeadRoundTrip(SodiumSumo sodium) {
  final aead = sodium.crypto.aeadXChaCha20Poly1305IETF;
  final key = aead.keygen();
  try {
    final nonce = sodium.randombytes.buf(aead.nonceBytes);
    final message = Uint8List.fromList(utf8.encode('Mnemos'));
    final ad = Uint8List.fromList(utf8.encode('self-check'));
    final box = aead.encrypt(
      message: message,
      nonce: nonce,
      key: key,
      additionalData: ad,
    );
    final opened = aead.decrypt(
      cipherText: box,
      nonce: nonce,
      key: key,
      additionalData: ad,
    );
    if (utf8.decode(opened) != 'Mnemos') return false;

    // A flipped bit must be rejected, never silently decrypted.
    final tampered = Uint8List.fromList(box)..[0] ^= 1;
    try {
      aead.decrypt(
        cipherText: tampered,
        nonce: nonce,
        key: key,
        additionalData: ad,
      );
      return false;
    } on SodiumException {
      return true;
    }
  } finally {
    key.dispose();
  }
}

bool _pwhashWorks(SodiumSumo sodium) {
  final pwhash = sodium.crypto.pwhash;
  final salt = Uint8List(pwhash.saltBytes);
  final key = pwhash.callRaw(
    outLen: 32,
    password: Int8List.fromList(utf8.encode('password')),
    salt: salt,
    opsLimit: pwhash.opsLimitMin,
    memLimit: pwhash.memLimitMin,
    alg: CryptoPwhashAlgorithm.argon2id13,
  );
  try {
    return key.length == 32;
  } finally {
    key.dispose();
  }
}
