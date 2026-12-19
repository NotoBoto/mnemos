/// Password strength estimate: a minimal port of zxcvbn (Wheeler, 2016;
/// MIT) with Russian and English dictionaries (CRYPTO-4.1-d).
///
/// Matchers: ranked dictionaries (also reversed, l33t and typed in the wrong
/// keyboard layout, e.g. `ghbdtn` = «привет»), keyboard walks (QWERTY and
/// ЙЦУКЕН), repeats, sequences (Latin, Cyrillic, digits), years and dates,
/// brute force. The cheapest cover of the password by matches gives the
/// number of guesses; the score is zxcvbn's 0–4 scale.
///
/// Pure function of the input and the bundled dictionaries: no I/O.
library;

import 'dart:math' as math;

import 'password_dicts.g.dart';

/// Result of [estimatePasswordStrength].
final class PasswordStrength {
  const PasswordStrength(this.guesses, this.score, this.matches);

  /// Estimated number of guesses (log10 in [log10Guesses]).
  final double guesses;

  /// 0 (very weak) … 4 (very strong), zxcvbn thresholds.
  final int score;

  /// The cheapest cover (for UI hints: "dictionary word", "keyboard walk"…).
  final List<PasswordMatch> matches;

  double get log10Guesses => math.log(guesses) / math.ln10;
}

enum MatchKind { dictionary, spatial, repeat, sequence, date, bruteforce }

final class PasswordMatch {
  PasswordMatch(this.kind, this.i, this.j, this.guesses, [this.detail = '']);

  final MatchKind kind;
  final int i; // first code point index
  final int j; // last code point index (inclusive)
  final double guesses;
  final String detail;

  @override
  String toString() =>
      '${kind.name}[$i..$j] $detail ~${guesses.toStringAsExponential(1)}';
}

/// Passwords longer than this are scored on their first [_maxLength] code
/// points (zxcvbn does the same for speed); long passwords are strong anyway.
const _maxLength = 100;
const _minGuessesBeforeGrowingSequence = 10000.0;
const _minSubmatchGuessesSingleChar = 10.0;
const _minSubmatchGuessesMultiChar = 50.0;
const _bruteforceCardinality = 10.0;
const _referenceYear = 2026;
const _minYearSpace = 20;
const _minDateYear = 1000;
const _maxDateYear = 2050;

/// Estimates the strength of [password] (already NFKC-normalised).
/// [userInputs]: words the attacker likely knows (profile name, e-mail
/// name, "mnemos"), ranked as a tiny dictionary.
PasswordStrength estimatePasswordStrength(
  String password, {
  List<String> userInputs = const [],
}) {
  final cps = password.runes.take(_maxLength).toList();
  if (cps.isEmpty) return const PasswordStrength(1, 0, []);
  final lower = _lowerCodePoints(cps);
  final matches = <PasswordMatch>[
    ..._dictionaryMatches(cps, lower, userInputs),
    ..._spatialMatches(cps, lower),
    ..._repeatMatches(cps, userInputs),
    ..._sequenceMatches(lower),
    ..._dateMatches(cps),
  ];
  final (guesses, seq) = _mostGuessable(cps.length, matches);
  return PasswordStrength(guesses, _score(guesses), seq);
}

int _score(double g) {
  const delta = 5;
  if (g < 1e3 + delta) return 0;
  if (g < 1e6 + delta) return 1;
  if (g < 1e8 + delta) return 2;
  if (g < 1e10 + delta) return 3;
  return 4;
}

// --------------------------------------------------------------- dictionary

final Map<String, Map<String, int>> _dicts = {
  for (final e in passwordDictionaries.entries)
    e.key: {
      for (final (i, w) in e.value.split(' ').indexed)
        if (w.isNotEmpty) w: i + 1,
    },
  'phrases': {
    for (final (i, w) in _commonPhrases.indexed) ...{
      w: i + 1,
      w.replaceAll(' ', ''): i + 1,
    },
  },
};

/// Well-known phrases that word-by-word ranking underrates (a word like
/// «раму» is rare on its own). Matched with or without the spaces.
const _commonPhrases = [
  'мама мыла раму',
  'я люблю тебя',
  'люблю тебя',
  'привет как дела',
  'в лесу родилась елочка',
  'тише едешь дальше будешь',
  'без труда не выловишь',
  'кто не рискует',
  'москва столица россии',
  'хочу в отпуск',
  'i love you',
  'let me in',
];

final int _maxWordLength = _dicts.values
    .expand((d) => d.keys)
    .fold(0, (m, w) => w.length > m ? w.length : m);

const _l33t = <int, List<int>>{
  0x34: [0x61], // 4 a
  0x40: [0x61], // @ a
  0x38: [0x62], // 8 b
  0x28: [0x63], // ( c
  0x33: [0x65], // 3 e
  0x36: [0x67], // 6 g
  0x39: [0x67], // 9 g
  0x31: [0x69, 0x6c], // 1 i l
  0x21: [0x69], // ! i
  0x7c: [0x69, 0x6c], // | i l
  0x30: [0x6f], // 0 o
  0x24: [0x73], // $ s
  0x35: [0x73], // 5 s
  0x2b: [0x74], // + t
  0x37: [0x74, 0x6c], // 7 t l
  0x25: [0x78], // % x
  0x32: [0x7a], // 2 z
};

/// QWERTY ↔ ЙЦУКЕН (same physical keys).
const _latinKeys = "qwertyuiop[]asdfghjkl;'zxcvbnm,.`";
const _cyrKeys = 'йцукенгшщзхъфывапролджэячсмитьбюё';
final Map<int, int> _latToCyr = {
  for (var k = 0; k < _latinKeys.length; k++)
    _latinKeys.codeUnitAt(k): _cyrKeys.codeUnitAt(k),
};
final Map<int, int> _cyrToLat = {
  for (final e in _latToCyr.entries) e.value: e.key,
};

/// Lower case taken code point by code point, so that index k of the result
/// is index k of [cps]. `toLowerCase` of a whole string may change its
/// length: «İ» (U+0130) becomes «i» and U+0307, which would shift every
/// match after it (review A of #100). A code point whose lower case is
/// longer keeps only its first code point.
List<int> _lowerCodePoints(List<int> cps) => [
  for (final c in cps) String.fromCharCode(c).toLowerCase().runes.first,
];

double _uppercaseVariations(List<int> word) {
  final lower = _lowerCodePoints(word);
  final upperCount = [
    for (var k = 0; k < word.length; k++)
      if (word[k] != lower[k]) 1,
  ].length;
  if (upperCount == 0) return 1;
  final lowerCount = word.length - upperCount;
  // First letter upper, last upper, or all upper: ×2.
  final s = String.fromCharCodes(word);
  final last = word.length - 1;
  if (s == s.toUpperCase() ||
      (upperCount == 1 && (word[0] != lower[0] || word[last] != lower[last]))) {
    return 2;
  }
  var v = 0.0;
  for (var k = 1; k <= math.min(upperCount, lowerCount); k++) {
    v += _nCk(upperCount + lowerCount, k);
  }
  return math.max(v, 1);
}

double _nCk(int n, int k) {
  if (k > n) return 0;
  if (k == 0) return 1;
  var r = 1.0;
  for (var d = 1; d <= k; d++) {
    r *= n - d + 1;
    r /= d;
  }
  return r;
}

Iterable<PasswordMatch> _dictionaryMatches(
  List<int> cps,
  List<int> lower,
  List<String> userInputs,
) sync* {
  final dicts = {
    ..._dicts,
    'user_inputs': {
      for (final (i, w) in userInputs.indexed)
        if (w.trim().isNotEmpty) w.trim().toLowerCase(): i + 1,
    },
  };
  final n = lower.length;
  final maxLen = math.max(_maxWordLength, 1);
  for (var i = 0; i < n; i++) {
    for (var j = i; j < n && j - i < maxLen; j++) {
      final sub = lower.sublist(i, j + 1);
      final uv = _uppercaseVariations(cps.sublist(i, j + 1));
      for (final (variant, extra, what) in _variants(sub)) {
        final word = String.fromCharCodes(variant);
        for (final d in dicts.entries) {
          final rank = d.value[word];
          if (rank == null) continue;
          yield PasswordMatch(
            MatchKind.dictionary,
            i,
            j,
            math.max(rank * uv * extra, 1),
            // Dictionary name and variant only: never the matched text,
            // so a logged match cannot leak the password (INVARIANTS 25).
            '${d.key}$what',
          );
        }
      }
    }
  }
}

/// Variants of a lower-cased substring: as is, reversed (×2), wrong layout
/// (×2), l33t (×2 per substituted kind, at most 8 variants).
Iterable<(List<int>, double, String)> _variants(List<int> sub) sync* {
  yield (sub, 1, '');
  if (sub.length > 1) yield (sub.reversed.toList(), 2, ' reversed');
  if (sub.every(_latToCyr.containsKey)) {
    yield ([for (final c in sub) _latToCyr[c]!], 2, ' (ru layout)');
  } else if (sub.every(_cyrToLat.containsKey)) {
    yield ([for (final c in sub) _cyrToLat[c]!], 2, ' (en layout)');
  }
  final positions = [
    for (var k = 0; k < sub.length; k++)
      if (_l33t.containsKey(sub[k])) k,
  ];
  if (positions.isEmpty || positions.length == sub.length) return;
  // Enumerate choices for ambiguous symbols, capped.
  var outs = <List<int>>[List.of(sub)];
  for (final p in positions) {
    final opts = _l33t[sub[p]]!;
    outs = [
      for (final o in outs)
        for (final r in opts) List.of(o)..[p] = r,
    ];
    if (outs.length > 8) outs = outs.sublist(0, 8);
  }
  final kinds = positions.map((p) => sub[p]).toSet().length;
  for (final o in outs) {
    yield (o, math.pow(2, kinds).toDouble(), ' (l33t)');
  }
}

// --------------------------------------------------------------- spatial

const _keyboardRows = <List<String>>[
  ['1234567890-=', 'qwertyuiop[]', "asdfghjkl;'", 'zxcvbnm,./'],
  ['1234567890-=', 'йцукенгшщзхъ', 'фывапролджэ', 'ячсмитьбю.'],
];

/// The same keys with Shift (zxcvbn's qwerty graph has both characters of
/// a key; the ЙЦУКЕН digit row has its own symbols).
const _shiftedRows = <List<String>>[
  ['!@#\$%^&*()_+', 'QWERTYUIOP{}', 'ASDFGHJKL:"', 'ZXCVBNM<>?'],
  ['!"№;%:?*()_+', 'ЙЦУКЕНГШЩЗХЪ', 'ФЫВАПРОЛДЖЭ', 'ЯЧСМИТЬБЮ,'],
];

final List<Map<int, (int, int)>> _keyPos = [
  for (final (layout, rows) in _keyboardRows.indexed)
    {
      for (final (r, row) in _shiftedRows[layout].indexed)
        for (var c = 0; c < row.length; c++) row.codeUnitAt(c): (r, c),
      for (final (r, row) in rows.indexed)
        for (var c = 0; c < row.length; c++) row.codeUnitAt(c): (r, c),
    },
];

/// Shifted characters of each layout (symbols; capitals are found by case).
final List<Set<int>> _shiftedSymbols = [
  for (final rows in _shiftedRows)
    {
      for (final row in rows)
        for (final c in row.runes)
          if (String.fromCharCode(c).toLowerCase() == String.fromCharCode(c)) c,
    },
];

/// Direction between neighbouring keys or null.
(int, int)? _dir(Map<int, (int, int)> pos, int a, int b) {
  final pa = pos[a], pb = pos[b];
  if (pa == null || pb == null) return null;
  final dr = pb.$1 - pa.$1, dc = pb.$2 - pa.$2;
  // Rows are shifted by about half a key: up-right is (−1, 0/+1).
  if (dr == 0 && (dc == 1 || dc == -1)) return (dr, dc);
  if ((dr == 1 || dr == -1) && dc >= -1 && dc <= 1) return (dr, dc);
  if (dr == 0 && dc == 0) return (0, 0); // same key repeated
  return null;
}

Iterable<PasswordMatch> _spatialMatches(List<int> cps, List<int> lower) sync* {
  // zxcvbn: 94 starting keys of the qwerty graph (each key with and without
  // Shift), average degree of that graph.
  const starts = 94.0, degree = 4.595744680851064;
  for (final (layout, pos) in _keyPos.indexed) {
    var i = 0;
    while (i < lower.length - 2) {
      var j = i;
      var turns = 0;
      (int, int)? last;
      while (j + 1 < lower.length) {
        final d = _dir(pos, lower[j], lower[j + 1]);
        if (d == null) break;
        if (d != last) turns++;
        last = d;
        j++;
      }
      if (j - i + 1 >= 3) {
        final len = j - i + 1;
        var g = 0.0;
        for (var k = 2; k <= len; k++) {
          for (var t = 1; t <= math.min(turns, k - 1); t++) {
            g += _nCk(k - 1, t - 1) * starts * math.pow(degree, t);
          }
        }
        // Shifted keys (capitals and symbols such as «!@#»): zxcvbn's
        // shifted_variations.
        var shifted = 0;
        for (var k = i; k <= j; k++) {
          final isCapital = k < cps.length && cps[k] != lower[k];
          if (isCapital || _shiftedSymbols[layout].contains(lower[k])) {
            shifted++;
          }
        }
        if (shifted > 0) {
          final unshifted = len - shifted;
          if (unshifted == 0) {
            g *= 2;
          } else {
            var v = 0.0;
            for (var t = 1; t <= math.min(shifted, unshifted); t++) {
              v += _nCk(shifted + unshifted, t);
            }
            g *= v;
          }
        }
        yield PasswordMatch(MatchKind.spatial, i, j, g, 'keyboard');
        i = j;
      } else {
        i++;
      }
    }
  }
}

// --------------------------------------------------------------- repeat

Iterable<PasswordMatch> _repeatMatches(
  List<int> cps,
  List<String> userInputs,
) sync* {
  final n = cps.length;
  for (var i = 0; i < n; i++) {
    for (var unit = 1; unit <= (n - i) ~/ 2; unit++) {
      var reps = 1;
      while (i + (reps + 1) * unit <= n &&
          _same(cps, i, i + reps * unit, unit)) {
        reps++;
      }
      if (reps < 2) continue;
      final base = String.fromCharCodes(cps.sublist(i, i + unit));
      final baseGuesses = unit == 1
          ? 12.0 // single repeated character
          : estimatePasswordStrength(base, userInputs: userInputs).guesses;
      yield PasswordMatch(
        MatchKind.repeat,
        i,
        i + reps * unit - 1,
        baseGuesses * reps,
        'repeat ×$reps',
      );
    }
  }
}

bool _same(List<int> a, int x, int y, int len) {
  for (var k = 0; k < len; k++) {
    if (a[x + k] != a[y + k]) return false;
  }
  return true;
}

// --------------------------------------------------------------- sequence

Iterable<PasswordMatch> _sequenceMatches(List<int> lower) sync* {
  if (lower.length < 2) return;
  var i = 0;
  while (i < lower.length - 1) {
    final delta = lower[i + 1] - lower[i];
    if (delta == 0 || delta.abs() > 5 || !_sameClass(lower[i], lower[i + 1])) {
      i++;
      continue;
    }
    var j = i + 1;
    while (j + 1 < lower.length &&
        lower[j + 1] - lower[j] == delta &&
        _sameClass(lower[j], lower[j + 1])) {
      j++;
    }
    // zxcvbn: three or more, or two with a step of ±1 («ab», «98»).
    if (j - i + 1 >= 3 || delta.abs() == 1) {
      final first = lower[i];
      double base;
      if ('az19аяё0'.runes.contains(first)) {
        base = 4;
      } else if (first >= 0x30 && first <= 0x39) {
        base = 10;
      } else if (first >= 0x430 && first <= 0x44f) {
        base = 33;
      } else {
        base = 26;
      }
      if (delta < 0) base *= 2;
      yield PasswordMatch(
        MatchKind.sequence,
        i,
        j,
        base * (j - i + 1),
        'sequence',
      );
      i = j;
    } else {
      i++;
    }
  }
}

int _class(int c) {
  if (c >= 0x30 && c <= 0x39) return 1;
  if (c >= 0x61 && c <= 0x7a) return 2;
  if (c >= 0x430 && c <= 0x44f) return 3;
  return 0;
}

bool _sameClass(int a, int b) => _class(a) != 0 && _class(a) == _class(b);

// --------------------------------------------------------------- dates

final _yearRe = RegExp(r'(19\d\d|20\d\d)');
final _dateRe = RegExp(r'(\d{1,2})([./\- ]?)(\d{1,2})\2(\d{4}|\d{2})');

/// Year first (`2023-01-15`, `20230115`), as zxcvbn's date matcher.
final _dateYearFirstRe = RegExp(r'(\d{4}|\d{2})([./\- ]?)(\d{1,2})\2(\d{1,2})');

Iterable<PasswordMatch> _dateMatches(List<int> cps) sync* {
  // Only ASCII digits matter here, so index by code points via a map.
  final s = String.fromCharCodes(cps);
  final cpIndex = <int>[]; // UTF-16 index → code point index
  var k = 0;
  for (final cp in cps) {
    cpIndex.add(k);
    if (cp > 0xffff) cpIndex.add(k);
    k++;
  }
  cpIndex.add(k);
  for (final m in _yearRe.allMatches(s)) {
    final year = int.parse(m[0]!);
    yield PasswordMatch(
      MatchKind.date,
      cpIndex[m.start],
      cpIndex[m.end] - 1,
      math.max((year - _referenceYear).abs(), _minYearSpace).toDouble(),
      'year',
    );
  }
  bool validDm(int a, int b) =>
      (a >= 1 && a <= 31 && b >= 1 && b <= 12) ||
      (b >= 1 && b <= 31 && a >= 1 && a <= 12);
  // zxcvbn two_to_four_digit_year and DATE_MIN_YEAR … DATE_MAX_YEAR.
  int? year(String digits) {
    var y = int.parse(digits);
    if (digits.length == 2) y += y > 50 ? 1900 : 2000;
    return y < _minDateYear || y > _maxDateYear ? null : y;
  }

  for (var start = 0; start < s.length; start++) {
    for (final yearFirst in [false, true]) {
      final m = (yearFirst ? _dateYearFirstRe : _dateRe).matchAsPrefix(
        s,
        start,
      );
      if (m == null) continue;
      final (dm1, dm2, y) = yearFirst
          ? (m[3]!, m[4]!, year(m[1]!))
          : (m[1]!, m[3]!, year(m[4]!));
      if (y == null || !validDm(int.parse(dm1), int.parse(dm2))) continue;
      final space = math.max((y - _referenceYear).abs(), _minYearSpace);
      // zxcvbn: × 4 when the parts are separated.
      final separated = m[2]!.isNotEmpty;
      yield PasswordMatch(
        MatchKind.date,
        cpIndex[m.start],
        cpIndex[m.end] - 1,
        365.0 * space * (separated ? 4 : 1),
        'date',
      );
    }
  }
}

// --------------------------------------------------------------- search

/// zxcvbn's most_guessable_match_sequence: minimise
/// `l! × Π guesses(m) + D^(l−1)` over covers with l matches, filling gaps
/// with brute force.
(double, List<PasswordMatch>) _mostGuessable(
  int n,
  List<PasswordMatch> matches,
) {
  final byEnd = <int, List<PasswordMatch>>{};
  for (final m in matches) {
    byEnd.putIfAbsent(m.j, () => []).add(m);
  }
  // best[k][l]: (product of guesses, last match) of covers of [0..k] with
  // l matches.
  final pi = List.generate(n, (_) => <int, double>{});
  final back = List.generate(n, (_) => <int, PasswordMatch>{});
  final fact = <double>[1];
  for (var l = 1; l <= n + 1; l++) {
    fact.add(fact.last * l);
  }

  // zxcvbn estimate_guesses: the floor applies only to a match that is a
  // part of the password; one covering all of it keeps its own guesses.
  double minGuesses(PasswordMatch m) {
    final len = m.j - m.i + 1;
    if (len == n) return math.max(m.guesses, 1);
    final floor = len == 1
        ? _minSubmatchGuessesSingleChar
        : _minSubmatchGuessesMultiChar;
    return math.max(m.guesses, floor);
  }

  void update(PasswordMatch m, int l) {
    final k = m.j;
    var p = minGuesses(m);
    if (l > 1) {
      final prev = pi[m.i - 1][l - 1];
      if (prev == null) return;
      p *= prev;
    }
    final g = fact[l] * p + math.pow(_minGuessesBeforeGrowingSequence, l - 1);
    // Keep the cover with the fewest total guesses for this (k, l)...
    final cur = pi[k][l];
    if (cur == null ||
        g < fact[l] * cur + math.pow(_minGuessesBeforeGrowingSequence, l - 1)) {
      // ...and reject it if a cover with fewer matches is at least as good.
      for (final e in pi[k].entries) {
        if (e.key < l &&
            fact[e.key] * e.value +
                    math.pow(_minGuessesBeforeGrowingSequence, e.key - 1) <=
                g) {
          return;
        }
      }
      pi[k][l] = p;
      back[k][l] = m;
    }
  }

  PasswordMatch brute(int i, int j) => PasswordMatch(
    MatchKind.bruteforce,
    i,
    j,
    math.max(
      math.pow(_bruteforceCardinality, j - i + 1).toDouble(),
      j == i ? 11.0 : 51.0,
    ),
    'brute force',
  );

  for (var k = 0; k < n; k++) {
    for (final m in byEnd[k] ?? const <PasswordMatch>[]) {
      if (m.i > 0) {
        for (final l in pi[m.i - 1].keys.toList()) {
          update(m, l + 1);
        }
      } else {
        update(m, 1);
      }
    }
    // Brute force from any earlier position to k.
    update(brute(0, k), 1);
    for (var i = 1; i <= k; i++) {
      for (final e in pi[i - 1].entries.toList()) {
        final last = back[i - 1][e.key]!;
        if (last.kind == MatchKind.bruteforce) continue; // merge instead
        update(brute(i, k), e.key + 1);
      }
    }
  }

  // Best final cover.
  var bestL = -1;
  var bestG = double.infinity;
  pi[n - 1].forEach((l, p) {
    final g = fact[l] * p + math.pow(_minGuessesBeforeGrowingSequence, l - 1);
    if (g < bestG) {
      bestG = g;
      bestL = l;
    }
  });
  final seq = <PasswordMatch>[];
  var k = n - 1;
  var l = bestL;
  while (k >= 0 && l > 0) {
    final m = back[k][l]!;
    seq.insert(0, m);
    k = m.i - 1;
    l--;
  }
  return (bestG, seq);
}
