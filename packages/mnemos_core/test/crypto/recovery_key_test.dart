import 'dart:io';

import 'package:crypto/crypto.dart' as dart_crypto;
import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';

void main() {
  setUpAll(initCrypto);

  group('CRYPTO-4.2-a 24 BIP39 words', () {
    test('the bundled list is the official BIP39 English list', () {
      expect(bip39English, hasLength(2048));
      expect(bip39English.first, 'abandon');
      expect(bip39English.last, 'zoo');
      final sorted = [...bip39English]..sort();
      expect(bip39English, sorted, reason: 'binary search needs order');
      // SHA-256 of english.txt (words joined by \n with a final \n).
      final digest = dart_crypto.sha256.convert(
        '${bip39English.join('\n')}\n'.codeUnits,
      );
      expect(
        digest.toString(),
        '2f5eed53a4727b4bf8880d8f3f199efc90e58503646d9ff8eff3a2ed3b24dbda',
      );
      final asset = File('assets/bip39/english.txt');
      expect(
        asset.readAsStringSync().split('\n').where((w) => w.isNotEmpty),
        bip39English,
      );
    });

    test('first 4 letters identify every word (autocomplete)', () {
      final prefixes = bip39English.map(
        (w) => w.length < 4 ? w : w.substring(0, 4),
      );
      expect(prefixes.toSet(), hasLength(2048));
      expect(completeRecoveryWord('aban'), ['abandon']);
      expect(completeRecoveryWord('zo'), ['zone', 'zoo']);
      expect(completeRecoveryWord('  ABAN'), ['abandon']);
      expect(completeRecoveryWord(''), isEmpty);
    });

    test('round trip of random keys', () {
      for (var i = 0; i < 20; i++) {
        final rk = RecoveryKey.generate(crypto);
        final words = rk.toWords();
        expect(words, hasLength(24));
        final back = RecoveryKey.fromWords(crypto, words);
        expect(back.entropy.extractBytes(), rk.entropy.extractBytes());
        rk.dispose();
        back.dispose();
      }
    });

    test('case and spaces are ignored', () {
      final rk = RecoveryKey.generate(crypto);
      addTearDown(rk.dispose);
      final words = rk.toWords().map((w) => '  ${w.toUpperCase()} ').toList();
      final back = RecoveryKey.fromWords(crypto, words);
      addTearDown(back.dispose);
      expect(back.entropy.extractBytes(), rk.entropy.extractBytes());
    });

    test('checksum is verified before any decryption', () {
      final rk = RecoveryKey.generate(crypto);
      addTearDown(rk.dispose);
      final words = rk.toWords();
      // Swap two different words: the checksum almost surely breaks; try
      // several swaps and require that every accepted one is a real key.
      var rejected = 0;
      for (var i = 0; i < 23; i++) {
        if (words[i] == words[i + 1]) continue;
        final w = [...words];
        final t = w[i];
        w[i] = w[i + 1];
        w[i + 1] = t;
        try {
          RecoveryKey.fromWords(crypto, w).dispose();
        } on MalformedDataException {
          rejected++;
        }
      }
      expect(rejected, greaterThan(15));
      // Last word changed to another one: 8 checksum bits.
      final last = [...words];
      last[23] = last[23] == 'abandon' ? 'ability' : 'abandon';
      var bad = 0;
      for (final cand in bip39English.take(64)) {
        last[23] = cand;
        try {
          RecoveryKey.fromWords(crypto, last).dispose();
        } on MalformedDataException {
          bad++;
        }
      }
      expect(bad, greaterThanOrEqualTo(48));
    });

    test('wrong count or unknown word', () {
      expect(
        () => RecoveryKey.fromWords(crypto, List.filled(23, 'abandon')),
        throwsA(isA<MalformedDataException>()),
      );
      expect(
        () => RecoveryKey.fromWords(crypto, [
          ...List.filled(23, 'abandon'),
          'notaword',
        ]),
        throwsA(isA<MalformedDataException>()),
      );
    });
  });

  group('CRYPTO-4.2-a typing and pasting the key (requirements 8.4)', () {
    test('a paste from the printed list reads as its words', () {
      expect(
        normalizeRecoveryWords('1. Abandon  2. ability\n3.able, 4) about;'),
        ['abandon', 'ability', 'able', 'about'],
      );
      expect(normalizeRecoveryWords(' \n 12.\t'), isEmpty);
      // The Russian layout: look-alike letters become Latin; another
      // letter keeps the word whole («not in the list»).
      expect(normalizeRecoveryWords('аbаndon оrbit'), ['abandon', 'orbit']);
      expect(normalizeRecoveryWords('abжndon orbit'), ['abжndon', 'orbit']);
    });

    test('«Похоже на …» only for the one nearest word, 1–2 edits away', () {
      expect(recoveryWordSuggestion('abandn'), 'abandon');
      expect(recoveryWordSuggestion('orbt'), 'orbit');
      expect(recoveryWordSuggestion('categry'), 'category');
      expect(recoveryWordSuggestion('ABSTRAC'), 'abstract');
      expect(recoveryWordSuggestion('zooo'), 'zoo');
      // fat, fall and fatal are all one edit away: no guess.
      expect(recoveryWordSuggestion('fatl'), isNull);
      expect(recoveryWordSuggestion('qqqq'), isNull, reason: 'too far');
      expect(recoveryWordSuggestion(''), isNull);
      expect(recoveryWordSuggestion('orbit'), 'orbit');
    });

    test('«not in the list» and «checksum» are different problems', () {
      final rk = RecoveryKey.generate(crypto);
      addTearDown(rk.dispose);
      final words = rk.toWords();
      expect(checkRecoveryWords(crypto, words), isNull);
      expect(
        checkRecoveryWords(crypto, words.sublist(1)),
        isA<RecoveryWordCount>().having((p) => p.count, 'count', 23),
      );
      final typo = [...words]..[6] = 'abandn';
      expect(
        checkRecoveryWords(crypto, typo),
        isA<RecoveryUnknownWord>()
            .having((p) => p.number, 'number', 7)
            .having((p) => p.suggestion, 'suggestion', 'abandon'),
      );
      // Some swap of two different words breaks the checksum.
      RecoveryWordsProblem? swapped;
      for (var i = 1; i < 24 && swapped == null; i++) {
        if (words[i] == words[0]) continue;
        final w = [...words]
          ..[0] = words[i]
          ..[i] = words[0];
        swapped = checkRecoveryWords(crypto, w);
      }
      expect(swapped, isA<RecoveryChecksum>());
    });
  });

  group('CRYPTO-4.2-c confirmation questions', () {
    test('two different word numbers in 1..24, ascending', () {
      final seen = <int>{};
      for (var i = 0; i < 300; i++) {
        final (a, b) = recoveryConfirmationQuestions(crypto.random);
        expect(a, inInclusiveRange(1, 24));
        expect(b, inInclusiveRange(1, 24));
        expect(a, lessThan(b));
        seen
          ..add(a)
          ..add(b);
      }
      expect(seen, hasLength(24));
    });

    test('answers are checked', () {
      final rk = RecoveryKey.generate(crypto);
      addTearDown(rk.dispose);
      final words = rk.toWords();
      const q = (7, 18);
      expect(
        checkRecoveryConfirmation(words, q, (
          words[6],
          ' ${words[17].toUpperCase()}',
        )),
        isTrue,
      );
      expect(
        checkRecoveryConfirmation(words, q, (words[17], words[6])),
        words[6] == words[17],
      );
    });
  });
}
