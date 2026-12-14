import 'dart:convert';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:test/test.dart';

void main() {
  late SodiumSumo sodium;

  setUpAll(() async {
    sodium = await SodiumSumoInit.init();
  });

  test('libsodium is 1.0.18 or newer', () {
    expect(sodium.version.major, greaterThanOrEqualTo(10));
    expect(sodium.version.toString(), matches(RegExp(r'^1\.0\.\d+')));
  });

  test('self check passes', () {
    final result = cryptoSelfCheck(sodium);
    expect(result.aeadOk, isTrue);
    expect(result.pwhashOk, isTrue);
    expect(result.ok, isTrue);
  });

  test('crypto_aead_xchacha20poly1305_ietf: wrong AD is rejected', () {
    final aead = sodium.crypto.aeadXChaCha20Poly1305IETF;
    final key = aead.keygen();
    addTearDown(key.dispose);
    final nonce = sodium.randombytes.buf(aead.nonceBytes);
    final box = aead.encrypt(
      message: Uint8List.fromList(utf8.encode('data')),
      nonce: nonce,
      key: key,
      additionalData: Uint8List.fromList([1]),
    );
    expect(
      () => aead.decrypt(
        cipherText: box,
        nonce: nonce,
        key: key,
        additionalData: Uint8List.fromList([2]),
      ),
      throwsA(isA<SodiumException>()),
    );
  });

  test('crypto_pwhash (Argon2id) is deterministic for the same input', () {
    final pwhash = sodium.crypto.pwhash;
    final salt = Uint8List.fromList(List.generate(pwhash.saltBytes, (i) => i));
    Uint8List derive(String password) {
      final key = pwhash.callRaw(
        outLen: 32,
        password: Int8List.fromList(utf8.encode(password)),
        salt: salt,
        opsLimit: pwhash.opsLimitMin,
        memLimit: pwhash.memLimitMin,
        alg: CryptoPwhashAlgorithm.argon2id13,
      );
      try {
        return key.extractBytes();
      } finally {
        key.dispose();
      }
    }

    expect(derive('a'), equals(derive('a')));
    expect(derive('a'), isNot(equals(derive('b'))));
  });
}
