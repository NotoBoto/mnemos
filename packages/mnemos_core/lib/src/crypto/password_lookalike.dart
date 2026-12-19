/// Parts of the storage password check that zxcvbn does not have
/// (CRYPTO_SPEC.md 4.1; user's decision 19.12.2026, review of #100):
/// invisible code points do not count (CRYPTO-4.1-c), and a mix of
/// look-alike Cyrillic and Latin letters is also scored by its skeletons
/// (CRYPTO-4.1-d).
library;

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

/// Cyrillic letters that look like Latin ones, and their Latin twins.
const _cyrToLat = {
  'а': 'a', 'е': 'e', 'о': 'o', 'р': 'p', 'с': 'c', 'у': 'y', 'х': 'x', //
  'і': 'i', 'ј': 'j', 'ѕ': 's', 'ԛ': 'q', 'ԝ': 'w', 'һ': 'h', 'ӏ': 'l',
  'А': 'A', 'В': 'B', 'Е': 'E', 'К': 'K', 'М': 'M', 'Н': 'H', 'О': 'O',
  'Р': 'P', 'С': 'C', 'Т': 'T', 'Х': 'X', 'У': 'Y', 'І': 'I', 'Ј': 'J',
  'Ѕ': 'S', 'Ԛ': 'Q', 'Ԝ': 'W',
};

final Map<int, int> _toLatin = {
  for (final e in _cyrToLat.entries) e.key.runes.single: e.value.runes.single,
};

/// The other way; «H» goes to «Н», «h» to «һ».
final Map<int, int> _toCyrillic = {
  for (final e in _cyrToLat.entries)
    if (e.key != 'Һ') e.value.runes.single: e.key.runes.single,
};

bool _isLatinLetter(int c) =>
    (c >= 0x41 && c <= 0x5a) || (c >= 0x61 && c <= 0x7a);
bool _isCyrillicLetter(int c) => c >= 0x400 && c <= 0x52f;

/// For a text with letters of both scripts and at least one look-alike
/// letter: the text with every look-alike letter made Latin, and with every
/// one made Cyrillic (`раѕѕwоrd` → `password`). Otherwise nothing: a text
/// in one script is not a mix (CRYPTO-4.1-d).
List<String> lookAlikeSkeletons(String text) {
  final cps = text.runes.toList();
  final hasLatin = cps.any(_isLatinLetter);
  final hasCyrillic = cps.any(_isCyrillicLetter);
  if (!hasLatin || !hasCyrillic) return const [];
  if (!cps.any((c) => _toLatin.containsKey(c) || _toCyrillic.containsKey(c))) {
    return const [];
  }
  return [
    String.fromCharCodes(cps.map((c) => _toLatin[c] ?? c)),
    String.fromCharCodes(cps.map((c) => _toCyrillic[c] ?? c)),
  ];
}
