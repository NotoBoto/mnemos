/// Recovery key: 256 bits of entropy shown as 24 BIP39 English words
/// (CRYPTO_SPEC.md, section 4.2). Only an encoding of the key: no BIP32,
/// no seed derivation.
library;

import 'dart:typed_data';

import 'package:crypto/crypto.dart' as dart_crypto;
import 'package:sodium/sodium_sumo.dart';

import 'bip39_english.dart';
import 'errors.dart';
import 'primitives.dart';
import 'random.dart';

/// 24 words × 11 bits = 256 bits of entropy + 8 bits of checksum.
const recoveryWordCount = 24;
const recoveryEntropySize = 32;

/// The recovery key. Its entropy lives only in libsodium secure memory and
/// is never stored anywhere (CRYPTO-4.2-d): there is no serialisation other
/// than [toWords] for showing it once.
final class RecoveryKey {
  RecoveryKey._(this._entropy);

  final SecureKey _entropy;
  bool _disposed = false;

  /// 256 random bits (CRYPTO-4.2-a).
  static RecoveryKey generate(CryptoPrimitives crypto) =>
      RecoveryKey._(crypto.randomKey());

  /// Parses 24 words. Each word must be in the BIP39 English list (case and
  /// surrounding spaces ignored); the checksum is verified before the key is
  /// used for any decryption (CRYPTO-4.2-a). Errors are
  /// [MalformedDataException] and do not reveal which word is wrong beyond
  /// "unknown word" (shown while typing anyway).
  static RecoveryKey fromWords(CryptoPrimitives crypto, List<String> words) {
    if (words.length != recoveryWordCount) {
      throw const MalformedDataException('recovery key must be 24 words');
    }
    final indices = <int>[];
    for (final w in words) {
      final i = bip39WordIndex(w.trim().toLowerCase());
      if (i < 0) throw const MalformedDataException('unknown recovery word');
      indices.add(i);
    }
    // 264 bits: 256 entropy + 8 checksum.
    final bits = Uint8List(33);
    var bitPos = 0;
    for (final idx in indices) {
      for (var b = 10; b >= 0; b--) {
        if ((idx >> b) & 1 == 1) bits[bitPos >> 3] |= 0x80 >> (bitPos & 7);
        bitPos++;
      }
    }
    final entropy = Uint8List.sublistView(bits, 0, recoveryEntropySize);
    try {
      if (_checksum(entropy) != bits[32]) {
        throw const MalformedDataException('recovery key checksum mismatch');
      }
      return RecoveryKey._(crypto.secureCopy(entropy));
    } finally {
      wipe(bits);
      indices.fillRange(0, indices.length, 0);
    }
  }

  /// Recovery key from fixed entropy. ONLY for test vectors
  /// (`tool/vectors_generator.dart`); production keys come from [generate].
  static RecoveryKey fromEntropyForVectors(
    CryptoPrimitives crypto,
    Uint8List entropy,
  ) {
    if (entropy.length != recoveryEntropySize) {
      throw const CryptoUsageError('entropy must be 32 bytes');
    }
    return RecoveryKey._(crypto.secureCopy(entropy));
  }

  /// First 8 bits of SHA-256(entropy) (BIP39 for 256-bit entropy).
  static int _checksum(Uint8List entropy) =>
      dart_crypto.sha256.convert(entropy).bytes[0];

  /// Entropy as a KDF parent for KEK_rk (CRYPTO-4.2-b). Owned by this key.
  SecureKey get entropy {
    if (_disposed) throw const CryptoUsageError('recovery key disposed');
    return _entropy;
  }

  /// The 24 words, to show once (CRYPTO-4.2-a).
  List<String> toWords() {
    final e = entropy.extractBytes();
    final bits = Uint8List(33)
      ..setRange(0, 32, e)
      ..[32] = _checksum(e);
    try {
      return [
        for (var w = 0; w < recoveryWordCount; w++)
          bip39English[_readBits(bits, w * 11)],
      ];
    } finally {
      wipe(e);
      wipe(bits);
    }
  }

  static int _readBits(Uint8List bits, int start) {
    var v = 0;
    for (var i = 0; i < 11; i++) {
      final p = start + i;
      v = (v << 1) | ((bits[p >> 3] >> (7 - (p & 7))) & 1);
    }
    return v;
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _entropy.dispose();
  }
}

/// Index of [word] in the BIP39 English list or -1.
int bip39WordIndex(String word) {
  var lo = 0;
  var hi = bip39English.length - 1;
  while (lo <= hi) {
    final mid = (lo + hi) >> 1;
    final c = bip39English[mid].compareTo(word);
    if (c == 0) return mid;
    if (c < 0) {
      lo = mid + 1;
    } else {
      hi = mid - 1;
    }
  }
  return -1;
}

/// Autocomplete while typing (CRYPTO-4.2-a): words starting with [prefix].
/// In the BIP39 English list the first 4 letters identify a word uniquely.
List<String> completeRecoveryWord(String prefix) {
  final p = prefix.trim().toLowerCase();
  if (p.isEmpty) return const [];
  return [
    for (final w in bip39English)
      if (w.startsWith(p)) w,
  ];
}

/// Two different random word numbers (1-based, ascending) to ask after the
/// key is shown: «введите слово №7 и №18» (CRYPTO-4.2-c).
(int, int) recoveryConfirmationQuestions(RandomSource random) {
  final a = random.uniform(recoveryWordCount);
  var b = random.uniform(recoveryWordCount - 1);
  if (b >= a) b++;
  return a < b ? (a + 1, b + 1) : (b + 1, a + 1);
}

/// Checks the answers to [recoveryConfirmationQuestions].
bool checkRecoveryConfirmation(
  List<String> words,
  (int, int) questions,
  (String, String) answers,
) {
  String norm(String s) => s.trim().toLowerCase();
  return norm(words[questions.$1 - 1]) == norm(answers.$1) &&
      norm(words[questions.$2 - 1]) == norm(answers.$2);
}
