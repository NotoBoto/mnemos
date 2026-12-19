/// Storage password rules (CRYPTO_SPEC.md 4.1): NFKC + UTF-8, at least 12
/// code points, no composition rules, weak passwords refused by the
/// strength estimate, generated passphrase by default.
library;

import 'dart:convert';
import 'dart:typed_data';

import '../text/unicode_normalization.dart';
import 'bip39_english.dart';
import 'password_lookalike.dart';
import 'password_strength.dart';

export 'password_lookalike.dart' show isDefaultIgnorable, lookAlikeSkeletons;
import 'random.dart';

/// Minimum length in code points after NFKC (CRYPTO-4.1-c).
const passwordMinLength = 12;

/// Minimum zxcvbn score (CRYPTO-4.1-d): 3 of 4, ≈ 10^8 guesses.
const passwordMinScore = 3;

/// Password bytes for Argon2id: NFKC, then UTF-8 (CRYPTO-4.1-a). The
/// password is taken as it is, a leading U+FEFF included.
Uint8List passwordBytes(String password) => utf8.encode(nfkc(password));

/// The Argon2id input for a password given as its UTF-8 bytes (storage
/// password, CRYPTO-4.1-a; link password, CRYPTO-11-b): read with
/// [passwordFromUtf8], then NFKC and UTF-8. ASCII is already NFKC and is
/// copied without a String that cannot be zeroed. The caller zeroes the
/// result. Throws [FormatException] for bytes that are not UTF-8.
Uint8List argon2PasswordInput(Uint8List password) {
  if (password.every((b) => b < 0x80)) return Uint8List.fromList(password);
  return passwordBytes(passwordFromUtf8(password));
}

/// The password typed, from its UTF-8 bytes: strict (malformed bytes throw
/// [FormatException]) and keeping leading U+FEFF (BOM) characters, which
/// Dart's `utf8.decode` would drop one of (CRYPTO-4.1-a: the bytes that
/// were checked are the bytes that go to Argon2id; the TypeScript reader
/// keeps them too).
String passwordFromUtf8(List<int> bytes) {
  var start = 0;
  while (start + 2 < bytes.length &&
      bytes[start] == 0xef &&
      bytes[start + 1] == 0xbb &&
      bytes[start + 2] == 0xbf) {
    start += 3;
  }
  final boms = start ~/ 3;
  return '\ufeff' * boms + const Utf8Decoder().convert(bytes, start);
}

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

/// Checks a storage password (CRYPTO-4.1-c, CRYPTO-4.1-d). Length and
/// strength are taken on the visible text after NFKC: invisible code points
/// (Default_Ignorable_Code_Point) stay in the password but do not count.
/// With look-alike Cyrillic and Latin letters, the worst score of the text
/// and of its two skeletons is taken. [userInputs]:
/// words an attacker may know (profile name, "mnemos", e-mail name).
PasswordCheck checkPassword(
  String password, {
  List<String> userInputs = const ['mnemos', 'мнемос', 'telegram', 'телеграм'],
}) {
  final visible = String.fromCharCodes(
    nfkc(password).runes.where((c) => !isDefaultIgnorable(c)),
  );
  final length = visible.runes.length;
  var strength = estimatePasswordStrength(visible, userInputs: userInputs);
  for (final skeleton in lookAlikeSkeletons(visible)) {
    final s = estimatePasswordStrength(skeleton, userInputs: userInputs);
    if (s.guesses < strength.guesses) strength = s;
  }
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
