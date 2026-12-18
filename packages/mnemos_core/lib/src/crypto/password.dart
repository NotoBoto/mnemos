/// Storage password rules (CRYPTO_SPEC.md 4.1): NFKC + UTF-8, at least 12
/// code points, no composition rules, weak passwords refused by the
/// strength estimate, generated passphrase by default.
library;

import 'dart:convert';
import 'dart:typed_data';

import '../text/unicode_normalization.dart';
import 'bip39_english.dart';
import 'password_strength.dart';
import 'random.dart';

/// Minimum length in code points after NFKC (CRYPTO-4.1-c).
const passwordMinLength = 12;

/// Minimum zxcvbn score (CRYPTO-4.1-d): 3 of 4, ≈ 10^8 guesses.
const passwordMinScore = 3;

/// Password bytes for Argon2id: NFKC, then UTF-8 (CRYPTO-4.1-a).
Uint8List passwordBytes(String password) =>
    Uint8List.fromList(utf8.encode(nfkc(password)));

enum PasswordProblem { tooShort, weak }

/// Result of [checkPassword]. Only [PasswordProblem]s block the password;
/// there are no rules about letter classes, digits or symbols (CRYPTO-4.1-c).
final class PasswordCheck {
  const PasswordCheck(this.length, this.strength, this.problem);

  /// Code points after NFKC.
  final int length;
  final PasswordStrength strength;
  final PasswordProblem? problem;

  bool get ok => problem == null;
}

/// Checks a storage password (CRYPTO-4.1-c, CRYPTO-4.1-d). [userInputs]:
/// words an attacker may know (profile name, "mnemos", e-mail name).
PasswordCheck checkPassword(
  String password, {
  List<String> userInputs = const ['mnemos', 'мнемос', 'telegram', 'телеграм'],
}) {
  final normalized = nfkc(password);
  final length = normalized.runes.length;
  final strength = estimatePasswordStrength(normalized, userInputs: userInputs);
  final PasswordProblem? problem;
  if (length < passwordMinLength) {
    problem = PasswordProblem.tooShort;
  } else if (strength.score < passwordMinScore) {
    problem = PasswordProblem.weak;
  } else {
    problem = null;
  }
  return PasswordCheck(length, strength, problem);
}

/// Words of generated passphrases: the BIP39 English list, 2048 words
/// (11 bits per word). Always English (decision of the user, 14.12.2026):
/// the user may still choose a Russian password of their own.
List<String> get passphraseWords => bip39English;

/// Generated passphrase of [words] random English words (CRYPTO-4.1-e), e.g.
/// «quick orbit maple yellow harvest zone». Default 6 words = 66 bits.
/// A phrase that fails [checkPassword] (e.g. one word repeated) is drawn
/// again; that happens about once in 10^10 phrases.
String generatePassphrase(RandomSource random, {int words = 6}) {
  if (words < 5 || words > 6) {
    throw ArgumentError.value(words, 'words', 'must be 5..6 (CRYPTO-4.1-e)');
  }
  final list = passphraseWords;
  while (true) {
    final p = [
      for (var i = 0; i < words; i++) list[random.uniform(list.length)],
    ].join(' ');
    if (checkPassword(p).ok) return p;
  }
}
