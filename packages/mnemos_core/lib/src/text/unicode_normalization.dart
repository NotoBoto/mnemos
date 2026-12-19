/// Own Unicode normalisation (NFC, NFKC) over pinned Unicode 15.1 tables
/// (UAX #15). No ICU, `unorm_dart` or OS functions: the result must never
/// depend on the platform or the Dart version (INDEX_SYNC_SPEC.md 5.6,
/// CRYPTO-4.1-a; INVARIANTS.md rule 9).
library;

import 'unicode_tables.g.dart';

/// Unicode version of the tables.
const normalizationUnicodeVersion = unicodeTablesVersion;

/// NFKC of [s] (passwords, CRYPTO-4.1-a).
String nfkc(String s) => _Normalizer.instance.normalize(s, compat: true);

/// NFC of [s].
String nfc(String s) => _Normalizer.instance.normalize(s, compat: false);

/// [s] in NFKD without combining marks (canonical combining class ≠ 0),
/// composed again: `pässwörd` → `password`, `ёж` → `еж`. For the strength
/// estimate only (CRYPTO-4.1-d), never for keys.
String withoutMarks(String s) =>
    _Normalizer.instance.normalize(s, compat: true, dropMarks: true);

// Hangul constants (Unicode chapter 3.12).
const _sBase = 0xAC00, _lBase = 0x1100, _vBase = 0x1161, _tBase = 0x11A7;
const _lCount = 19, _vCount = 21, _tCount = 28;
const _nCount = _vCount * _tCount; // 588
const _sCount = _lCount * _nCount; // 11172

final class _Normalizer {
  _Normalizer._() {
    for (final e in cccTable.split(';')) {
      final p = e.split(':');
      _ccc[int.parse(p[0], radix: 16)] = int.parse(p[1]);
    }
    _parse(canonicalTable, _canonical);
    _parse(compatTable, _compat);
    final excluded = {
      for (final h in compositionExclusionsTable.split(' '))
        if (h.isNotEmpty) int.parse(h, radix: 16),
    };
    _canonical.forEach((cp, d) {
      if (d.length == 2 && !excluded.contains(cp)) {
        _compose[(d[0] << 21) | d[1]] = cp;
      }
    });
  }

  static final instance = _Normalizer._();

  final _ccc = <int, int>{};
  final _canonical = <int, List<int>>{};
  final _compat = <int, List<int>>{};
  final _compose = <int, int>{};

  static void _parse(String table, Map<int, List<int>> into) {
    if (table.isEmpty) return;
    for (final e in table.split(';')) {
      final p = e.split(':');
      into[int.parse(p[0], radix: 16)] = [
        for (final x in p[1].split(' ')) int.parse(x, radix: 16),
      ];
    }
  }

  int ccc(int cp) => _ccc[cp] ?? 0;

  String normalize(String s, {required bool compat, bool dropMarks = false}) {
    final out = <int>[];
    for (final cp in s.runes) {
      _decompose(cp, compat, out);
    }
    if (dropMarks) out.removeWhere((cp) => ccc(cp) != 0);
    _reorder(out);
    _composeInPlace(out);
    return String.fromCharCodes(out);
  }

  void _decompose(int cp, bool compat, List<int> out) {
    final s = cp - _sBase;
    if (s >= 0 && s < _sCount) {
      out
        ..add(_lBase + s ~/ _nCount)
        ..add(_vBase + (s % _nCount) ~/ _tCount);
      final t = _tBase + s % _tCount;
      if (t != _tBase) out.add(t);
      return;
    }
    final d = _canonical[cp] ?? (compat ? _compat[cp] : null);
    if (d == null) {
      out.add(cp);
      return;
    }
    for (final x in d) {
      _decompose(x, compat, out);
    }
  }

  /// Canonical ordering: stable sort of each run of non-starters by ccc.
  void _reorder(List<int> cps) {
    var i = 0;
    while (i < cps.length) {
      if (ccc(cps[i]) == 0) {
        i++;
        continue;
      }
      final start = i;
      while (i < cps.length && ccc(cps[i]) != 0) {
        i++;
      }
      if (i - start > 1) {
        final run = cps.sublist(start, i);
        // Insertion sort is stable.
        for (var a = 1; a < run.length; a++) {
          final x = run[a];
          var b = a - 1;
          while (b >= 0 && ccc(run[b]) > ccc(x)) {
            run[b + 1] = run[b];
            b--;
          }
          run[b + 1] = x;
        }
        cps.setRange(start, i, run);
      }
    }
  }

  int? _pair(int a, int b) {
    // Hangul LV and LVT.
    final l = a - _lBase;
    if (l >= 0 && l < _lCount) {
      final v = b - _vBase;
      if (v >= 0 && v < _vCount) return _sBase + (l * _vCount + v) * _tCount;
    }
    final s = a - _sBase;
    if (s >= 0 && s < _sCount && s % _tCount == 0) {
      final t = b - _tBase;
      if (t > 0 && t < _tCount) return a + t;
    }
    return _compose[(a << 21) | b];
  }

  /// Canonical composition (UAX #15, section 3.11 of the Unicode standard).
  void _composeInPlace(List<int> cps) {
    if (cps.isEmpty) return;
    var starterPos = -1;
    var lastCcc = -1;
    var w = 0;
    for (var r = 0; r < cps.length; r++) {
      final cp = cps[r];
      final c = ccc(cp);
      if (starterPos >= 0) {
        // Not blocked: the previous kept character has a lower ccc than
        // this one, or it is the starter itself (lastCcc == 0 only right
        // after the starter, when nothing intervenes).
        final blocked = lastCcc != -1 && (lastCcc == 0 || lastCcc >= c);
        if (!blocked) {
          final composite = _pair(cps[starterPos], cp);
          if (composite != null) {
            cps[starterPos] = composite;
            continue;
          }
        }
      }
      if (c == 0) {
        starterPos = w;
        lastCcc = -1;
      } else {
        lastCcc = c;
      }
      cps[w++] = cp;
    }
    cps.length = w;
  }
}
