/// Parts of the storage password check that zxcvbn does not have
/// (CRYPTO_SPEC.md 4.1; user's decision 19.12.2026, review of #100):
/// invisible code points do not count (CRYPTO-4.1-c), and a mix of
/// look-alike Cyrillic and Latin letters is also scored by its skeletons
/// (CRYPTO-4.1-d).
library;

import '../text/unicode_normalization.dart';

/// `Default_Ignorable_Code_Point` of Unicode 15.1.0
/// (`DerivedCoreProperties.txt`), as inclusive ranges.
const _defaultIgnorable = <(int, int)>[
  (0x00ad, 0x00ad),
  (0x034f, 0x034f),
  (0x061c, 0x061c),
  (0x115f, 0x1160),
  (0x17b4, 0x17b5),
  (0x180b, 0x180f),
  (0x200b, 0x200f),
  (0x202a, 0x202e),
  (0x2060, 0x206f),
  (0x3164, 0x3164),
  (0xfe00, 0xfe0f),
  (0xfeff, 0xfeff),
  (0xffa0, 0xffa0),
  (0xfff0, 0xfff8),
  (0x1bca0, 0x1bca3),
  (0x1d173, 0x1d17a),
  (0xe0000, 0xe0fff),
];

/// Whether [c] is invisible (Default_Ignorable_Code_Point, Unicode 15.1).
bool isDefaultIgnorable(int c) {
  for (final (a, b) in _defaultIgnorable) {
    if (c < a) return false;
    if (c <= b) return true;
  }
  return false;
}

/// Cyrillic letters that look like Latin ones, and their Latin twins. Only
/// these go back to Cyrillic in the Cyrillic skeleton.
const _cyrToLat = {
  'а': 'a', 'е': 'e', 'о': 'o', 'р': 'p', 'с': 'c', 'у': 'y', 'х': 'x', //
  'і': 'i', 'ј': 'j', 'ѕ': 's', 'ԛ': 'q', 'ԝ': 'w', 'һ': 'h', 'ӏ': 'l',
  'А': 'A', 'В': 'B', 'Е': 'E', 'К': 'K', 'М': 'M', 'Н': 'H', 'О': 'O',
  'Р': 'P', 'С': 'C', 'Т': 'T', 'Х': 'X', 'У': 'Y', 'І': 'I', 'Ј': 'J',
  'Ѕ': 'S', 'Ԛ': 'Q', 'Ԝ': 'W',
};

/// Other letters that look like Latin ones (review of #100, adversary):
/// Greek, IPA and small capitals.
const _otherToLat = {
  // Greek.
  'α': 'a', 'ο': 'o', 'ρ': 'p', 'ι': 'i', 'κ': 'k', 'ν': 'v', 'υ': 'u', //
  'χ': 'x', 'ε': 'e', 'Α': 'A', 'Β': 'B', 'Ε': 'E', 'Ζ': 'Z', 'Η': 'H',
  'Ι': 'I', 'Κ': 'K', 'Μ': 'M', 'Ν': 'N', 'Ο': 'O', 'Ρ': 'P', 'Τ': 'T',
  'Υ': 'Y', 'Χ': 'X',
  // IPA.
  'ɑ': 'a', 'ɡ': 'g', 'ɩ': 'i', 'ɛ': 'e', 'ɔ': 'o',
  // Small capitals.
  'ᴀ': 'a', 'ʙ': 'b', 'ᴄ': 'c', 'ᴅ': 'd', 'ᴇ': 'e', 'ꜰ': 'f', 'ɢ': 'g',
  'ʜ': 'h', 'ɪ': 'i', 'ᴊ': 'j', 'ᴋ': 'k', 'ʟ': 'l', 'ᴍ': 'm', 'ɴ': 'n',
  'ᴏ': 'o', 'ᴘ': 'p', 'ʀ': 'r', 'ꜱ': 's', 'ᴛ': 't', 'ᴜ': 'u', 'ᴠ': 'v',
  'ᴡ': 'w', 'ʏ': 'y', 'ᴢ': 'z',
};

final Map<int, int> _toLatin = {
  for (final m in [_cyrToLat, _otherToLat])
    for (final e in m.entries) e.key.runes.single: e.value.runes.single,
};

/// Latin letters back to Cyrillic; «H» goes to «Н», «h» to «һ».
final Map<int, int> _toCyrillic = {
  for (final e in _cyrToLat.entries)
    if (e.key != 'Һ') e.value.runes.single: e.key.runes.single,
};

bool _isLatinLetter(int c) =>
    (c >= 0x41 && c <= 0x5a) || (c >= 0x61 && c <= 0x7a);
bool _isCyrillicLetter(int c) => c >= 0x400 && c <= 0x52f;

/// Texts the password is also scored by; the worst score counts
/// (CRYPTO-4.1-d):
/// - Latin skeleton, when there is a look-alike letter of another script
///   (Cyrillic, Greek, IPA, small capitals): every look-alike made Latin
///   (`раѕѕwоrd` → `password`, `ѕсһооӏ` → `school`, `pαsswοrd` → `password`);
/// - Cyrillic skeleton, when Cyrillic letters are mixed with Latin
///   look-alikes: every Latin look-alike made Cyrillic (`пaрoль` → `пароль`);
/// - without marks, when there are combining marks after NFKD: `pässwörd`
///   → `password` ([withoutMarks]).
List<String> lookAlikeSkeletons(String text) {
  final cps = text.runes.toList();
  final out = <String>[];
  if (cps.any(_toLatin.containsKey)) {
    out.add(String.fromCharCodes(cps.map((c) => _toLatin[c] ?? c)));
  }
  if (cps.any(_isCyrillicLetter) &&
      cps.any((c) => _isLatinLetter(c) && _toCyrillic.containsKey(c))) {
    out.add(String.fromCharCodes(cps.map((c) => _toCyrillic[c] ?? c)));
  }
  final bare = withoutMarks(text);
  if (bare != text) out.add(bare);
  return out;
}
