// CRYPTO-4.1-d: our password strength estimate is a port of zxcvbn
// (password_strength.dart; decision of session 2a, 14.12.2026). Checked
// against the reference zxcvbn 4.4.2 on English passwords: the expected
// values are written by tool/zxcvbn_reference.mjs (how to run it and the
// pinned package integrity are in that file and in tool/DATA_SOURCES.md).
import 'dart:convert';
import 'dart:io';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

/// Passwords whose number of guesses differs from the reference, with the
/// reason. Their score must still be the same. Anything else that differs
/// fails the test.
const knownGuessDifferences = {
  'letmein':
      'our list of common phrases («let me in», rank 12) ranks it '
      'above zxcvbn passwords rank 16',
  'iloveyou':
      'our list of common phrases («i love you», rank 11) ranks it '
      'above zxcvbn passwords rank 47',
  'correct':
      'us_tv_and_film rank 1078 in our trimmed lists, 1140 in '
      'zxcvbn 4.4.2 (the lists are built differently)',
  'chocolate': 'us_tv_and_film rank 1106 here, 1168 in zxcvbn 4.4.2',
  'correcthorse': '«correct» (above)',
  'correct horse battery staple': '«correct» (above)',
  'quick orbit maple yellow harvest zone':
      'a word of it has another dictionary rank (lists built differently)',
};

void main() {
  final doc = jsonDecode(
    File('test/crypto/zxcvbn_reference.json').readAsStringSync(),
  ) as Map<String, Object?>;
  final cases = (doc['passwords']! as List).cast<Map<String, Object?>>();

  test('the reference file is zxcvbn 4.4.2 and has enough cases', () {
    expect(doc['reference'], 'zxcvbn@4.4.2');
    expect(cases.length, greaterThanOrEqualTo(90));
    for (final p in knownGuessDifferences.keys) {
      expect(
        cases.any((c) => c['text'] == p),
        isTrue,
        reason: 'a known difference without its case: $p',
      );
    }
  });

  group('CRYPTO-4.1-d the same score as the reference zxcvbn', () {
    for (final c in cases) {
      final password = c['text']! as String;
      test(password, () {
        final s = estimatePasswordStrength(password);
        expect(s.score, c['score'], reason: 'score of «$password»');
        final ref = (c['guesses_log10']! as num).toDouble();
        final ours = (s.log10Guesses * 1000).round() / 1000;
        final known = knownGuessDifferences[password];
        if (known == null) {
          expect(
            (ours - ref).abs(),
            lessThanOrEqualTo(0.0015),
            reason: 'log10 guesses of «$password»: ours $ours, zxcvbn $ref',
          );
        } else {
          // Listed: a dictionary rank, within one order of magnitude.
          expect(
            (ours - ref).abs(),
            lessThan(1.0),
            reason: '«$password» ($known): ours $ours, zxcvbn $ref',
          );
        }
      });
    }
  });
}
