import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';

void main() {
  setUpAll(initCrypto);

  final password = pw('correct horse battery staple');

  group('CRYPTO-4.3-a byte layout', () {
    test('fields at the offsets of the spec table', () {
      final s = fastKeys().create(password);
      addTearDown(s.keyRing.dispose);
      addTearDown(s.recoveryKey.dispose);
      final b = s.keysFile.encode();
      expect(
        b.length,
        234,
        reason: '201 + flags (CRYPTO-4.3-g) + 32 bytes keys_mac',
      );
      expect(b[201], 0, reason: 'flags: a password is set');
      expect(b.sublist(202), s.keysFile.keysMac);
      expect(String.fromCharCodes(b.sublist(0, 8)), 'MNEMOS\x00K');
      expect(b.sublist(8, 10), [0, 1]);
      expect(b.sublist(10, 26), s.keysFile.storageId);
      expect(b.sublist(26, 30), [0, 0, 0, 1]);
      expect(b[30], 1);
      expect(b.sublist(31, 35), [0, 0, 0, 2]);
      expect(b.sublist(35, 39), [0, 1, 0, 0]); // 65536 KiB
      expect(b.sublist(39, 55), s.keysFile.salt);
      expect(b.sublist(55, 127), s.keysFile.wrapPw);
      expect(b.sublist(127, 199), s.keysFile.wrapRk);
      expect(b.sublist(199, 201), [0, 0]);
      expect(KeysFile.parse(b).encode(), b);
    });

    test('AD of wrap_pw has the KDF params; wrap_rk and old do not', () {
      final s = fastKeys().create(password);
      addTearDown(s.keyRing.dispose);
      addTearDown(s.recoveryKey.dispose);
      final f = s.keysFile;
      final prefix = f.encode().sublist(0, 55);
      expect(f.adPw(), [...prefix, ...'pw'.codeUnits]);
      expect(f.adRk(), [...prefix.sublist(0, 30), ...'rk'.codeUnits]);
      expect(f.adOld(1), [
        ...prefix.sublist(0, 30),
        ...'old'.codeUnits,
        0,
        0,
        0,
        1,
      ]);
    });

    test('defaults are 128 MiB / 3 (CRYPTO-4.1-b)', () {
      final svc = KeysService(crypto);
      expect(svc.memLimitKiB, 131072);
      expect(svc.opsLimit, 3);
      // And create() writes them at offsets 31..38 (one real 128 MiB run).
      final s = svc.create(password);
      addTearDown(s.keyRing.dispose);
      addTearDown(s.recoveryKey.dispose);
      final b = s.keysFile.encode();
      expect(b.sublist(31, 35), [0, 0, 0, 3]);
      expect(b.sublist(35, 39), [0, 2, 0, 0]); // 131072 big-endian
    });
  });

  group('CRYPTO-4.3-b parameter checks before Argon2id', () {
    late Uint8List good;
    setUpAll(() {
      final s = fastKeys().create(password);
      good = s.keysFile.encode();
      s.keyRing.dispose();
      s.recoveryKey.dispose();
    });

    Uint8List patch(int offset, List<int> bytes) =>
        Uint8List.fromList(good)
          ..setRange(offset, offset + bytes.length, bytes);

    void rejects(Uint8List b) =>
        expect(() => KeysFile.parse(b), throwsA(isA<MalformedDataException>()));

    test('kdf_alg must be 1', () => rejects(patch(30, [2])));
    test('memlimit below 64 MiB', () => rejects(patch(35, [0, 0, 0xff, 0xff])));
    test('memlimit above 1 GiB', () => rejects(patch(35, [0, 0x10, 0, 1])));
    test(
      'memlimit 4 GiB-1 KiB (would hang a phone)',
      () => rejects(patch(35, [0xff, 0xff, 0xff, 0xff])),
    );
    test('opslimit 1', () => rejects(patch(31, [0, 0, 0, 1])));
    test('opslimit 11', () => rejects(patch(31, [0, 0, 0, 11])));
    test('opslimit huge', () => rejects(patch(31, [0xff, 0xff, 0xff, 0xff])));
    test('current_key_version 0', () => rejects(patch(26, [0, 0, 0, 0])));
    test('old_keys_count over 1000', () => rejects(patch(199, [0x03, 0xe9])));
    test('declared old keys missing', () => rejects(patch(199, [0, 1])));
    test('trailing bytes', () => rejects(Uint8List.fromList([...good, 0])));
    test('too short', () => rejects(Uint8List.sublistView(good, 0, 200)));
    test('bad magic', () => rejects(patch(0, [0x58])));
    test('newer format version', () {
      expect(
        () => KeysFile.parse(patch(8, [0, 2])),
        throwsA(isA<NeedsNewerVersionException>()),
      );
    });
    test('old key version not below current', () {
      final b = Uint8List.fromList([
        ...good.sublist(0, 199),
        0, 1,
        0, 0, 0, 1, ...Uint8List(72), // version 1 == current 1
      ]);
      rejects(b);
    });
    test('duplicate old key versions', () {
      final b = Uint8List.fromList([
        ...good.sublist(0, 26),
        0,
        0,
        0,
        5,
        ...good.sublist(30, 199),
        0,
        2,
        0,
        0,
        0,
        2,
        ...Uint8List(72),
        0,
        0,
        0,
        2,
        ...Uint8List(72),
      ]);
      rejects(b);
    });
    test('limits at the bounds are accepted', () {
      final b = patch(31, [0, 0, 0, 10]);
      b.setRange(35, 39, [0, 0x10, 0, 0]); // 1 GiB
      expect(KeysFile.parse(b).memLimitKiB, 1048576);
    });
  });

  group('CRYPTO-4.3-d password', () {
    test('right password opens MK; wrong one is WrongPassword', () {
      final svc = fastKeys();
      final s = svc.create(password);
      addTearDown(s.keyRing.dispose);
      addTearDown(s.recoveryKey.dispose);
      final file = KeysFile.parse(s.keysFile.encode());
      final ring = svc.openWithPassword(file, password);
      addTearDown(ring.dispose);
      expect(ring.master(1).extractBytes(), s.keyRing.master(1).extractBytes());
      expect(
        () => svc.openWithPassword(file, pw('correct horse battery stapler')),
        throwsA(isA<WrongPasswordException>()),
      );
    });

    test('KDF params in the AD of wrap_pw cannot be swapped', () {
      final svc = fastKeys();
      final s = svc.create(password);
      addTearDown(s.keyRing.dispose);
      addTearDown(s.recoveryKey.dispose);
      // Attacker lowers opslimit to make brute force cheaper: AD breaks.
      final b = s.keysFile.encode()..setRange(31, 35, [0, 0, 0, 3]);
      expect(
        () => svc.openWithPassword(KeysFile.parse(b), password),
        throwsA(isA<WrongPasswordException>()),
      );
    });
  });

  group('CRYPTO-4.2-b recovery key', () {
    test('KEK_rk = KDF(entropy, "mnms_rk_") opens wrap_rk', () {
      final svc = fastKeys();
      final s = svc.create(password);
      addTearDown(s.keyRing.dispose);
      addTearDown(s.recoveryKey.dispose);
      final kek = crypto.deriveKey(s.recoveryKey.entropy, 'mnms_rk_');
      addTearDown(kek.dispose);
      final mk = crypto.unwrapKey(
        kek: kek,
        wrapped: s.keysFile.wrapRk,
        ad: s.keysFile.adRk(),
      );
      addTearDown(mk.dispose);
      expect(mk.extractBytes(), s.keyRing.master(1).extractBytes());
    });
  });

  group('CRYPTO-4.4 operations', () {
    test('CRYPTO-4.4-b password change keeps MK, wrap_rk and old_keys', () {
      final svc = fastKeys();
      final s = svc.create(password);
      addTearDown(s.keyRing.dispose);
      addTearDown(s.recoveryKey.dispose);
      final next = svc.changePassword(
        s.keysFile,
        s.keyRing,
        pw('a new long passphrase'),
      );
      expect(next.salt, isNot(s.keysFile.salt));
      expect(next.wrapRk, s.keysFile.wrapRk);
      expect(next.storageId, s.keysFile.storageId);
      expect(next.currentKeyVersion, 1);
      final r1 = svc.openWithPassword(next, pw('a new long passphrase'));
      addTearDown(r1.dispose);
      expect(r1.master(1).extractBytes(), s.keyRing.master(1).extractBytes());
      expect(
        () => svc.openWithPassword(next, password),
        throwsA(isA<WrongPasswordException>()),
      );
      // The recovery key still works after the password change.
      final r2 = svc.openWithRecoveryKey(next, s.recoveryKey);
      addTearDown(r2.dispose);
      expect(r2.master(1).extractBytes(), s.keyRing.master(1).extractBytes());
    });

    test('CRYPTO-4.4-c new recovery key: old stops, new works', () {
      final svc = fastKeys();
      final s = svc.create(password);
      addTearDown(s.keyRing.dispose);
      addTearDown(s.recoveryKey.dispose);
      final change = svc.newRecoveryKey(s.keysFile, s.keyRing);
      addTearDown(change.recoveryKey.dispose);
      expect(change.keysFile.wrapPw, s.keysFile.wrapPw);
      expect(
        () => svc.openWithRecoveryKey(change.keysFile, s.recoveryKey),
        throwsA(isA<WrongRecoveryKeyException>()),
      );
      svc.openWithRecoveryKey(change.keysFile, change.recoveryKey).dispose();
      svc.openWithPassword(change.keysFile, password).dispose();
    });

    test('CRYPTO-4.4-d login by recovery key, then a new password', () {
      final svc = fastKeys();
      final s = svc.create(password);
      addTearDown(s.keyRing.dispose);
      final words = s.recoveryKey.toWords();
      s.recoveryKey.dispose();
      final rk = RecoveryKey.fromWords(crypto, words);
      addTearDown(rk.dispose);
      final ring = svc.openWithRecoveryKey(s.keysFile, rk);
      addTearDown(ring.dispose);
      final next = svc.changePassword(
        s.keysFile,
        ring,
        pw('brand new passphrase!'),
      );
      svc.openWithPassword(next, pw('brand new passphrase!')).dispose();
    });

    test('CRYPTO-4.4-a old copy is deleted only after the new one opens', () {
      final svc = fastKeys();
      final s = svc.create(password);
      addTearDown(s.keyRing.dispose);
      addTearDown(s.recoveryKey.dispose);
      final newPw = pw('another long passphrase');
      final next = svc.changePassword(s.keysFile, s.keyRing, newPw).encode();
      expect(svc.verifyPublished(next, next, newPw), isTrue);
      // Download differs (upload broken) or wrong password: keep old copy.
      final broken = Uint8List.fromList(next)..[100] ^= 1;
      expect(svc.verifyPublished(broken, next, newPw), isFalse);
      expect(svc.verifyPublished(next, next, password), isFalse);
      expect(svc.verifyPublished(Uint8List(3), next, newPw), isFalse);
    });
  });

  group('CRYPTO-4.5-a rotation', () {
    test('new MK v+1, new recovery key, old keys re-wrapped', () {
      final svc = fastKeys();
      final s = svc.create(password);
      addTearDown(s.recoveryKey.dispose);
      final ring = s.keyRing;
      addTearDown(ring.dispose);
      final r2 = svc.rotate(s.keysFile, ring, password);
      addTearDown(r2.recoveryKey.dispose);
      expect(r2.keysFile.currentKeyVersion, 2);
      expect(r2.keysFile.oldKeys.map((o) => o.keyVersion), [1]);
      expect(
        ring.hasVersion(2),
        isFalse,
        reason: 'CRYPTO-4.5-d: the new MK joins the ring only after winning',
      );
      expect(ring.currentVersion, 1, reason: 'switch only after winning');
      ring
        ..addMaster(2, r2.newMasterKey!)
        ..switchCurrent(2);
      final r3 = svc.rotate(r2.keysFile, ring, pw('rotated passphrase 3'));
      addTearDown(r3.recoveryKey.dispose);
      addTearDown(r3.newMasterKey!.dispose);
      final f3 = KeysFile.parse(r3.keysFile.encode());
      expect(f3.currentKeyVersion, 3);
      expect(f3.oldKeys.map((o) => o.keyVersion), [1, 2]);
      final opened = svc.openWithPassword(f3, pw('rotated passphrase 3'));
      addTearDown(opened.dispose);
      for (final v in [1, 2]) {
        expect(opened.master(v).extractBytes(), ring.master(v).extractBytes());
      }
      expect(opened.master(3).extractBytes(), r3.newMasterKey!.extractBytes());
      expect(
        opened.master(3).extractBytes(),
        isNot(ring.master(2).extractBytes()),
      );
      // The old recovery key does not open the rotated file.
      expect(
        () => svc.openWithRecoveryKey(f3, s.recoveryKey),
        throwsA(isA<WrongRecoveryKeyException>()),
      );
      svc.openWithRecoveryKey(f3, r3.recoveryKey).dispose();
      // DupK stays the one of MK v1 (CRYPTO-3-b).
      final dup = crypto.deriveKey(ring.master(1), 'mnms_dup');
      addTearDown(dup.dispose);
      expect(opened.dupKey.extractBytes(), dup.extractBytes());
    });
  });

  group('CRYPTO-4.2-d entropy is not stored', () {
    test('keys.bin does not contain the recovery entropy or MK', () {
      final s = fastKeys().create(password);
      addTearDown(s.keyRing.dispose);
      addTearDown(s.recoveryKey.dispose);
      final b = s.keysFile.encode();
      bool containsSeq(Uint8List hay, Uint8List needle) {
        for (var i = 0; i + needle.length <= hay.length; i++) {
          var ok = true;
          for (var j = 0; j < needle.length && ok; j++) {
            ok = hay[i + j] == needle[j];
          }
          if (ok) return true;
        }
        return false;
      }

      expect(containsSeq(b, s.recoveryKey.entropy.extractBytes()), isFalse);
      expect(containsSeq(b, s.keyRing.master(1).extractBytes()), isFalse);
    });
  });

  group('CRYPTO-4.3-g flags, CRYPTO-4.1-f no password, CRYPTO-4.2-e', () {
    test('a storage without a password: pw_unset and rk_unseen', () {
      final s = fastKeys().create();
      addTearDown(s.keyRing.dispose);
      addTearDown(s.recoveryKey.dispose);
      final b = s.keysFile.encode();
      expect(b.length, 234);
      expect(b[201], KeysFormat.flagPwUnset | KeysFormat.flagRkUnseen);
      final f = KeysFile.parse(b);
      expect(f.passwordUnset, isTrue);
      expect(f.recoveryKeyUnseen, isTrue);
      // keys_mac covers the flags: the file still opens by recovery key.
      fastKeys().openWithRecoveryKey(f, s.recoveryKey).dispose();
    });

    test('no password: any password is wrong and Argon2id never runs', () {
      final s = fastKeys().create();
      addTearDown(s.keyRing.dispose);
      addTearDown(s.recoveryKey.dispose);
      final sw = Stopwatch()..start();
      expect(
        () => fastKeys().openWithPassword(s.keysFile, pw('')),
        throwsA(isA<WrongPasswordException>()),
      );
      expect(sw.elapsedMilliseconds, lessThan(50));
    });

    test('the first password clears pw_unset and keeps rk_unseen', () {
      final svc = fastKeys();
      final s = svc.create();
      addTearDown(s.keyRing.dispose);
      addTearDown(s.recoveryKey.dispose);
      final next = svc.changePassword(s.keysFile, s.keyRing, password);
      expect(next.passwordUnset, isFalse);
      expect(next.recoveryKeyUnseen, isTrue);
      final ring = svc.openWithPassword(
        KeysFile.parse(next.encode()),
        password,
      );
      addTearDown(ring.dispose);
      expect(ring.master(1).extractBytes(), s.keyRing.master(1).extractBytes());
    });

    test('no new recovery key or rotation while pw_unset', () {
      final svc = fastKeys();
      final s = svc.create();
      addTearDown(s.keyRing.dispose);
      addTearDown(s.recoveryKey.dispose);
      expect(
        () => svc.newRecoveryKey(s.keysFile, s.keyRing),
        throwsA(isA<CryptoUsageError>()),
      );
      expect(
        () => svc.rotate(s.keysFile, s.keyRing, password),
        throwsA(isA<CryptoUsageError>()),
      );
    });

    test('a new recovery key clears rk_unseen; rotation writes flags 0', () {
      final svc = fastKeys();
      final s = svc.create();
      addTearDown(s.keyRing.dispose);
      addTearDown(s.recoveryKey.dispose);
      final withPw = svc.changePassword(s.keysFile, s.keyRing, password);
      final rk = svc.newRecoveryKey(withPw, s.keyRing);
      addTearDown(rk.recoveryKey.dispose);
      expect(rk.keysFile.flags, 0);
      final rot = svc.rotate(withPw, s.keyRing, password);
      addTearDown(rot.recoveryKey.dispose);
      addTearDown(rot.newMasterKey!.dispose);
      expect(rot.keysFile.flags, 0);
    });

    test('an unknown flag bit is rejected before Argon2id', () {
      final s = fastKeys().create(password);
      addTearDown(s.keyRing.dispose);
      addTearDown(s.recoveryKey.dispose);
      final b = s.keysFile.encode()..[201] = 0x04;
      expect(() => KeysFile.parse(b), throwsA(isA<MalformedDataException>()));
    });

    test('a flipped flag fails keys_mac', () {
      final s = fastKeys().create(password);
      addTearDown(s.keyRing.dispose);
      addTearDown(s.recoveryKey.dispose);
      final b = s.keysFile.encode()..[201] = KeysFormat.flagRkUnseen;
      expect(
        () => fastKeys().openWithPassword(KeysFile.parse(b), password),
        throwsA(isA<IntegrityException>()),
      );
    });
  });

  group('CRYPTO-4.1-a every path normalises the password (review Б7)', () {
    // «й» decomposed (и + U+0306) and composed: another keyboard, another
    // form; full-width «Ｍ» becomes «M» only under NFKC.
    final decomposed = pw('Ｍｎｅｍｏｓ тихи\u0438\u0306 вечер');
    final composed = pw('Ｍｎｅｍｏｓ тихий вечер');
    final nfkcForm = passwordBytes('Mnemos тихий вечер');

    test('create with one form, open with the others', () {
      final s = fastKeys().create(decomposed);
      addTearDown(s.keyRing.dispose);
      addTearDown(s.recoveryKey.dispose);
      for (final p in [composed, nfkcForm, decomposed]) {
        fastKeys().openWithPassword(s.keysFile, p).dispose();
      }
    });

    test('change password, rotate and verifyPublished normalise too', () {
      final svc = fastKeys();
      final s = svc.create(password);
      addTearDown(s.keyRing.dispose);
      addTearDown(s.recoveryKey.dispose);
      final changed = svc.changePassword(s.keysFile, s.keyRing, decomposed);
      svc.openWithPassword(changed, composed).dispose();
      final bytes = changed.encode();
      expect(svc.verifyPublished(bytes, bytes, nfkcForm), isTrue);
      final rot = svc.rotate(changed, s.keyRing, composed);
      addTearDown(rot.recoveryKey.dispose);
      addTearDown(() => rot.newMasterKey?.dispose());
      svc.openWithPassword(rot.keysFile, decomposed).dispose();
    });

    test(
      'a different password is still wrong; non-UTF-8 bytes are refused',
      () {
        final s = fastKeys().create(composed);
        addTearDown(s.keyRing.dispose);
        addTearDown(s.recoveryKey.dispose);
        expect(
          () =>
              fastKeys().openWithPassword(s.keysFile, pw('Mnemos тихии вечер')),
          throwsA(isA<WrongPasswordException>()),
        );
        expect(
          () => fastKeys().openWithPassword(
            s.keysFile,
            Uint8List.fromList([0xff, 0xfe, 0x41]),
          ),
          throwsA(isA<CryptoUsageError>()),
        );
      },
    );
  });
}
