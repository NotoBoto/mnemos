// String rules of requirements 8.1 (designer's review 16.12.2026): a
// no-break space before a dash, after one-letter prepositions and between
// a number and its unit; neutral wording where it was gendered.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

Map<String, String> _strings(String file) {
  final d = jsonDecode(File('lib/l10n/$file').readAsStringSync()) as Map;
  return {
    for (final e in d.entries)
      if (!(e.key as String).startsWith('@') && e.value is String)
        e.key as String: e.value as String,
  };
}

void main() {
  for (final (file, ru) in [('app_ru.arb', true), ('app_en.arb', false)]) {
    test('$file: no-break spaces where the rules ask for them', () {
      final bad = <String>[];
      _strings(file).forEach((k, v) {
        if (RegExp(r' [—–] ').hasMatch(v)) bad.add('$k: space before a dash');
        if (RegExp(r'\d (?=[^\W\d_]|%)', unicode: true).hasMatch(v) ||
            (v.contains('plural') &&
                RegExp(r'\{count\} (?=[^\W\d_])', unicode: true).hasMatch(v))) {
          bad.add('$k: space between a number and its unit');
        }
        if (ru && RegExp(r'(^|[\s«( ])[вксоуиаВКСОУИА] ').hasMatch(v)) {
          bad.add('$k: space after a one-letter word');
        }
      });
      expect(bad, isEmpty);
    });
  }

  test('neutral wording (designer review)', () {
    final ru = _strings('app_ru.arb');
    expect(ru['frKeyWritten'], 'Ключ записан');
    expect(ru['frStrength3'], 'хорошая', reason: '«Надёжность: хорошая»');
  });
}
