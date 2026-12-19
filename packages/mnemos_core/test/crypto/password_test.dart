import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as dart_crypto;
import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';

void main() {
  setUpAll(initCrypto);

  group('CRYPTO-4.1-a NFKC + UTF-8', () {
    test('compatibility and canonical forms are unified', () {
      expect(nfkc('ﬁ'), 'fi');
      expect(nfkc('Ａｂｃ１２３'), 'Abc123');
      expect(nfkc('①'), '1');
      expect(nfkc('Å'), 'Å'); // ANGSTROM SIGN → Å
      expect(nfkc('é'), 'é');
      expect(nfkc('й'), 'й');
      expect(nfkc('й'), 'й');
      expect(nfkc('ё'), 'ё');
      expect(nfkc('각'), '각'); // Hangul LVT
      expect(nfkc('각'), '각');
      // Canonical reordering: dot below (220) before acute (230).
      expect(nfc('ạ́'), 'ạ́');
      expect(nfc('̈́'), '̈́'); // excluded from composition
    });

    test('password bytes: the same password typed two ways', () {
      expect(passwordBytes('Пароль ﬁ①'), passwordBytes('Пароль fi1'));
      expect(passwordBytes('café'), utf8.encode('café'));
      expect(passwordBytes('café'), utf8.encode('café'));
    });

    test('tables are Unicode 15.1', () {
      expect(normalizationUnicodeVersion, '15.1.0');
    });

    // UCD 15.1 NormalizationTest.txt is not committed (tool/DATA_SOURCES.md).
    // CI downloads it and sets MNEMOS_NORMALIZATION_TEST (path) and
    // MNEMOS_NORMALIZATION_REQUIRED=1, so the test cannot be skipped there.
    final conformance = File(
      Platform.environment['MNEMOS_NORMALIZATION_TEST'] ??
          'test/data/NormalizationTest.txt',
    );
    final required =
        Platform.environment['MNEMOS_NORMALIZATION_REQUIRED'] == '1';
    test(
      'UAX #15 conformance (NormalizationTest.txt, if present)',
      () {
        final bytes = conformance.readAsBytesSync();
        expect(
          dart_crypto.sha256.convert(bytes).toString(),
          '871238e37e3be0696ec2bd0891119a041b052da1a84485eda05a5438724b223e',
          reason: 'pinned UCD 15.1.0 NormalizationTest.txt',
        );
        var lines = 0;
        for (final line in conformance.readAsLinesSync()) {
          final t = line.split('#').first.trim();
          if (t.isEmpty || t.startsWith('@')) continue;
          final cols = t
              .split(';')
              .take(5)
              .map(
                (c) => String.fromCharCodes(
                  c.trim().split(' ').map((h) => int.parse(h, radix: 16)),
                ),
              )
              .toList();
          // NFC: c2 == NFC(c1..c3); NFKC: c4 == NFKC(c1..c5).
          for (final k in [0, 1, 2]) {
            expect(nfc(cols[k]), cols[1], reason: line);
          }
          for (final k in [3, 4]) {
            expect(nfc(cols[k]), cols[3], reason: line);
          }
          for (final k in [0, 1, 2, 3, 4]) {
            expect(nfkc(cols[k]), cols[3], reason: line);
          }
          lines++;
        }
        expect(lines, greaterThan(15000));
      },
      skip: conformance.existsSync() || required
          ? false
          : 'MNEMOS_NORMALIZATION_TEST not set',
    );
  });

  group('CRYPTO-4.1-c length', () {
    test('at least 12 code points after NFKC, any alphabet', () {
      expect(checkPassword('коротко').problem, PasswordProblem.tooShort);
      // 11 code points.
      expect(checkPassword('щ9ж!ъ4ю%ф2э').problem, PasswordProblem.tooShort);
      // 12 code points of mixed scripts, no composition rules needed.
      final c = checkPassword('щ9ж!ъ4ю%ф2эq');
      expect(c.length, 12);
      expect(c.problem, isNot(PasswordProblem.tooShort));
      // Lower-case only, long and random-looking: fine without digits or
      // capitals.
      expect(checkPassword('крыжовник плавает в туманной гавани').ok, isTrue);
    });
  });

  group('CRYPTO-4.1-d weak passwords are refused', () {
    for (final weak in [
      'пароль123456',
      'password1234',
      'qwertyuiop123',
      'йцукенгшщзхъ',
      'ghbdtnghbdtn', // «приветпривет» typed in the English layout
      'aaaaaaaaaaaa',
      '123456789012',
      'abcdefghijkl',
      'Password2026!',
      'iloveyou1234',
      'мама мыла раму',
      '01.01.2000qwe',
      'mnemos123456',
    ]) {
      test('"$weak"', () {
        final c = checkPassword(weak);
        expect(c.ok, isFalse, reason: '${c.strength.matches}');
      });
    }

    for (final strong in [
      'тихий кот луна берег осень',
      'correct horse battery staple',
      'Xq7#vR2!pL9@wZ',
      'зелёный трамвай поёт басом',
    ]) {
      test('"$strong" is accepted', () {
        final c = checkPassword(strong);
        expect(c.ok, isTrue, reason: '${c.strength.matches}');
      });
    }

    test('scores follow zxcvbn thresholds', () {
      expect(estimatePasswordStrength('password').score, 0);
      expect(estimatePasswordStrength('').score, 0);
      expect(
        estimatePasswordStrength('xk3!Vq9#mT2@wZ7').score,
        greaterThanOrEqualTo(3),
      );
    });

    test('match details never contain the password (INVARIANTS 25)', () {
      for (final p in ['пароль123456', 'ghbdtnghbdtn', 'abcabcabcabc']) {
        final text = estimatePasswordStrength(p).matches.join(' ');
        for (var k = 0; k + 4 <= p.length; k++) {
          expect(text, isNot(contains(p.substring(k, k + 4))), reason: p);
        }
      }
    });

    // Bounded by construction, not by wall-clock time: only the first 100
    // code points are scored, so 2000 characters cost the same as 100. The
    // speed itself is measured for the performance budget, not asserted
    // here (a hard time limit fails at random on a loaded CI runner).
    test('long input is bounded (scored on the first 100 code points)', () {
      final long = estimatePasswordStrength('ab1!' * 500);
      final head = estimatePasswordStrength('ab1!' * 25);
      expect(long.guesses, head.guesses);
      expect(long.score, head.score);
      expect(long.matches.last.j, lessThan(100));
      // Order-of-magnitude guard only: a blow-up would take minutes.
      final sw = Stopwatch()..start();
      estimatePasswordStrength('ab1!' * 500);
      expect(sw.elapsedMilliseconds, lessThan(30000));
    });
  });

  group('CRYPTO-4.1-e generated passphrase', () {
    test('6 English words from the BIP39 list by default', () {
      expect(passphraseWords, same(bip39English));
      expect(passphraseWords.toSet(), hasLength(2048));
      final p = generatePassphrase(crypto.random);
      final words = p.split(' ');
      expect(words, hasLength(6));
      for (final w in words) {
        expect(w, matches(RegExp(r'^[a-z]{3,8}$')), reason: p);
        expect(bip39English, contains(w));
      }
      expect(
        generatePassphrase(crypto.random, words: 5).split(' '),
        hasLength(5),
      );
      for (final n in [4, 7]) {
        expect(
          () => generatePassphrase(crypto.random, words: n),
          throwsArgumentError,
        );
      }
    });

    test(
      'generated passphrases (5 and 6 words) are accepted by the policy',
      () {
        for (var i = 0; i < 200; i++) {
          final p = generatePassphrase(crypto.random, words: 5 + i % 2);
          expect(checkPassword(p).ok, isTrue, reason: p);
        }
      },
    );

    test('a Russian password of the user is still rated (CRYPTO-4.1-d)', () {
      // The Russian dictionary stays for the strength estimate.
      expect(checkPassword('пароль123456').ok, isFalse);
      expect(checkPassword('зелёный трамвай поёт басом').ok, isTrue);
    });
  });

  group('CRYPTO-4.1-a passwordFromUtf8 (review of #100: leading BOM)', () {
    test('keeps every leading U+FEFF, unlike utf8.decode', () {
      expect(utf8.decode([0xef, 0xbb, 0xbf, 0x41]), 'A');
      expect(passwordFromUtf8([0xef, 0xbb, 0xbf, 0x41]), '\ufeffA');
      expect(
        passwordFromUtf8([0xef, 0xbb, 0xbf, 0xef, 0xbb, 0xbf, 0x41]),
        '\ufeff\ufeffA',
      );
      expect(passwordFromUtf8([0xef, 0xbb, 0xbf]), '\ufeff');
      expect(passwordFromUtf8(utf8.encode('тихий')), 'тихий');
    });

    test('strict: malformed bytes throw', () {
      expect(
        () => passwordFromUtf8([0xef, 0xbb, 0xbf, 0xff]),
        throwsFormatException,
      );
    });

    test('what checkPassword counts is what goes to Argon2id', () {
      const typed = '\ufeffabcdefghijk'; // 11 + BOM
      final check = checkPassword(typed);
      expect(check.length, 12);
      expect(passwordFromUtf8(passwordBytes(typed)).runes.length, 12);
    });
  });
}
