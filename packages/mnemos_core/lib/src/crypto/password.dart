/// Storage password rules (CRYPTO_SPEC.md 4.1): NFKC + UTF-8, at least 12
/// code points, no composition rules, weak passwords refused by the
/// strength estimate, generated passphrase by default.
library;

import 'dart:convert';
import 'dart:typed_data';

import '../text/unicode_normalization.dart';
import 'bip39_english.dart';
import 'password_dicts.g.dart';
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

enum PassphraseLanguage { russian, english }

/// Word lists for generated passphrases: 2048 words each (11 bits per word).
List<String> passphraseWords(PassphraseLanguage language) => switch (language) {
  PassphraseLanguage.russian => _russianWords,
  PassphraseLanguage.english => bip39English,
};

final List<String> _russianWords = passphraseWordsRussian.split(' ');

/// Generated passphrase of [words] random words (CRYPTO-4.1-e), e.g.
/// «тихий кот луна берег осень». Default 6 words = 66 bits.
String generatePassphrase(
  RandomSource random, {
  PassphraseLanguage language = PassphraseLanguage.russian,
  int words = 6,
}) {
  if (words < 5 || words > 6) {
    throw ArgumentError.value(words, 'words', 'must be 5..6 (CRYPTO-4.1-e)');
  }
  final list = passphraseWords(language);
  return [for (var i = 0; i < words; i++) list[random.uniform(list.length)]]
      .join(' ');
}
