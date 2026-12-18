import 'dart:io';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';

void main() {
  setUpAll(initCrypto);

  group('CRYPTO-2 primitives', () {
    test('CRYPTO-2-a AEAD is XChaCha20-Poly1305 IETF (24-byte nonce)', () {
      final key = crypto.randomKey();
      addTearDown(key.dispose);
      final nonce = Uint8List(24);
      final ct = crypto.aeadEncrypt(
        key: key,
        nonce: nonce,
        plaintext: Uint8List(5),
        ad: Uint8List(0),
      );
      expect(ct.length, 5 + 16);
      expect(
        () => crypto.aeadEncrypt(
          key: key,
          nonce: Uint8List(12),
          plaintext: Uint8List(1),
          ad: Uint8List(0),
        ),
        throwsA(isA<CryptoUsageError>()),
      );
      expect(
        () => crypto.aeadDecrypt(
          key: key,
          nonce: nonce,
          ciphertext: Uint8List(3),
          ad: Uint8List(0),
        ),
        throwsA(isA<AuthenticationException>()),
      );
    });

    test('CRYPTO-2-b big-endian integers, UTF-8 strings', () {
      final p = LinkKdfParams(
        salt: Uint8List(16),
        opsLimit: 3,
        memLimitKiB: 0x00020000,
      );
      expect(linkWrapAd('é', 0x0102030405060708, p), [
        ...'mnms_lnk'.codeUnits,
        0xc3,
        0xa9,
        1,
        2,
        3,
        4,
        5,
        6,
        7,
        8,
        0,
        0,
        0,
        3,
        0,
        2,
        0,
        0,
      ]);
    });

    test('CRYPTO-2-c constant-time compare (lengths public)', () {
      expect(crypto.constantTimeEquals(Uint8List(3), Uint8List(3)), isTrue);
      expect(
        crypto.constantTimeEquals(Uint8List(3), Uint8List.fromList([0, 0, 1])),
        isFalse,
      );
      expect(crypto.constantTimeEquals(Uint8List(3), Uint8List(4)), isFalse);
    });
  });

  group('CRYPTO-3 key hierarchy', () {
    test('CRYPTO-3-a contexts are exactly 8 bytes; subkey_id 1', () {
      for (final ctx in [
        KdfContext.recovery,
        KdfContext.index,
        KdfContext.journal,
        KdfContext.caption,
        KdfContext.dedup,
        KdfContext.content,
        KdfContext.commit,
        KdfContext.share,
      ]) {
        expect(ctx.length, 8);
      }
      final parent = crypto.randomKey();
      addTearDown(parent.dispose);
      expect(
        () => crypto.deriveKey(parent, 'short'),
        throwsA(isA<CryptoUsageError>()),
      );
      final a = crypto.deriveKey(parent, 'mnms_idx');
      final b = sodium.crypto.kdf.deriveFromKey(
        masterKey: parent,
        context: 'mnms_idx',
        subkeyId: BigInt.one,
        subkeyLen: 32,
      );
      addTearDown(a.dispose);
      addTearDown(b.dispose);
      expect(a.extractBytes(), b.extractBytes());
    });

    test('CRYPTO-3-c IK/JK/CapK per version, distinct', () {
      final ring = KeyRing(crypto, currentVersion: 2)
        ..addMaster(1, crypto.randomKey())
        ..addMaster(2, crypto.randomKey());
      addTearDown(ring.dispose);
      final keys = [
        ring.indexKey(1),
        ring.indexKey(2),
        ring.journalKey(1),
        ring.captionKey(1),
        ring.captionKey(2),
      ].map((k) => hexOf(k.extractBytes())).toSet();
      expect(keys, hasLength(5));
      expect(
        () => ring.indexKey(3),
        throwsA(isA<KeyVersionUnavailableException>()),
      );
    });

    test('CRYPTO-3-b DupK comes from MK version 1', () {
      final ring = KeyRing(crypto, currentVersion: 2)
        ..addMaster(1, crypto.randomKey())
        ..addMaster(2, crypto.randomKey());
      addTearDown(ring.dispose);
      final dup = crypto.deriveKey(ring.master(1), 'mnms_dup');
      addTearDown(dup.dispose);
      expect(ring.dupKey.extractBytes(), dup.extractBytes());
    });
  });

  group('CRYPTO-8-a cid', () {
    test('keyed BLAKE2b-256 with DupK over the content', () async {
      final ring = KeyRing(crypto, currentVersion: 1)
        ..addMaster(1, crypto.randomKey());
      addTearDown(ring.dispose);
      final data = patternBytes(300000);
      final cid = await contentId(crypto, ring, streamOf(data, 7777));
      expect(cid, crypto.blake2b(data, key: ring.dupKey));
      expect(cid.length, 32);
      // Without DupK nobody can test "does the user have this file".
      expect(cid, isNot(crypto.blake2b(data)));
      // Stable across rotation (CRYPTO-3-b).
      ring.addMaster(2, crypto.randomKey());
      ring.switchCurrent(2);
      expect(await contentId(crypto, ring, streamOf(data)), cid);
    });
  });

  group('CRYPTO-9 fk_wrapped', () {
    final objectId = Uint8List.fromList(List.generate(16, (i) => i + 1));

    for (final (type, lbl) in [
      (ObjectType.indexSnapshot, 'snap'),
      (ObjectType.mirrorMap, 'mmap'),
    ]) {
      test('${type == ObjectType.indexSnapshot ? 'CRYPTO-9-a' : 'CRYPTO-9-b'} '
          '$lbl wrap opens with IK of its version', () {
        final ring = KeyRing(crypto, currentVersion: 1)
          ..addMaster(1, crypto.randomKey());
        addTearDown(ring.dispose);
        final fk = crypto.randomKey();
        addTearDown(fk.dispose);
        final w = wrapObjectKey(
          crypto: crypto,
          keys: ring,
          type: type,
          objectId: objectId,
          fk: fk,
        );
        expect(w.length, 76);
        expect(w.sublist(0, 4), [0, 0, 0, 1]);
        expect(fkWrapAd(type, 1, objectId), [
          ...lbl.codeUnits,
          0,
          0,
          0,
          1,
          ...objectId,
        ]);
        final back = unwrapObjectKey(
          minKeyVersion: 1,
          crypto: crypto,
          keys: ring,
          type: type,
          objectId: objectId,
          fkWrapped: w,
        );
        addTearDown(back.dispose);
        expect(back.extractBytes(), fk.extractBytes());
        // Moved to another object or another type: fails.
        expect(
          () => unwrapObjectKey(
            minKeyVersion: 1,
            crypto: crypto,
            keys: ring,
            type: type,
            objectId: Uint8List(16),
            fkWrapped: w,
          ),
          throwsA(isA<AuthenticationException>()),
        );
        expect(
          () => unwrapObjectKey(
            minKeyVersion: 1,
            crypto: crypto,
            keys: ring,
            type: type == ObjectType.mirrorMap
                ? ObjectType.indexSnapshot
                : ObjectType.mirrorMap,
            objectId: objectId,
            fkWrapped: w,
          ),
          throwsA(isA<AuthenticationException>()),
        );
        // Key version substituted: IK of v2 unknown / wrong.
        ring.addMaster(2, crypto.randomKey());
        final swapped = Uint8List.fromList(w)..[3] = 2;
        expect(
          () => unwrapObjectKey(
            minKeyVersion: 1,
            crypto: crypto,
            keys: ring,
            type: type,
            objectId: objectId,
            fkWrapped: swapped,
          ),
          throwsA(isA<AuthenticationException>()),
        );
      });
    }
  });

  group('CRYPTO-11-b password link', () {
    LinkKdfParams params({int ops = 2, int mem = 65536}) =>
        LinkKdfParams(salt: Uint8List(16), opsLimit: ops, memLimitKiB: mem);

    test('bounds are checked before Argon2id', () {
      for (final (ops, mem) in [
        (1, 65536),
        (11, 65536),
        (2, 65535),
        (2, 262145),
        (2, 4194304),
        (0x7fffffff, 65536),
      ]) {
        expect(
          () => params(ops: ops, mem: mem),
          throwsA(isA<MalformedDataException>()),
          reason: '$ops/$mem',
        );
      }
      params(ops: 10, mem: 262144);
    });

    test('wrap opens with the password; bound to invite, msg id, params', () {
      final mfk = crypto.randomKey();
      addTearDown(mfk.dispose);
      final p = params();
      final w = wrapLinkKey(
        crypto: crypto,
        password: pw('link password 123'),
        params: p,
        invite: 'invite-a',
        msgId: 504,
        manifestKey: mfk,
      );
      final k = unwrapLinkKey(
        crypto: crypto,
        password: pw('link password 123'),
        params: p,
        invite: 'invite-a',
        msgId: 504,
        wrapped: w,
      );
      addTearDown(k.dispose);
      expect(k.extractBytes(), mfk.extractBytes());
      expect(linkWrapAd('ab', 1, p), [
        ...'mnms_lnk'.codeUnits,
        ...'ab'.codeUnits,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        1,
        0,
        0,
        0,
        2,
        0,
        1,
        0,
        0,
      ]);
      for (final (pass, inv, msg, prm) in [
        ('wrong password!!', 'invite-a', 504, p),
        ('link password 123', 'invite-b', 504, p),
        ('link password 123', 'invite-a', 505, p),
        ('link password 123', 'invite-a', 504, params(ops: 3)),
      ]) {
        expect(
          () => unwrapLinkKey(
            crypto: crypto,
            password: pw(pass),
            params: prm,
            invite: inv,
            msgId: msg,
            wrapped: w,
          ),
          throwsA(isA<WrongPasswordException>()),
        );
      }
    });
  });

  group('CRYPTO-13-a no logging in crypto code', () {
    test('crypto/ and format/ have no print, log, debugPrint or stdout', () {
      final dirs = [Directory('lib/src/crypto'), Directory('lib/src/format')];
      final banned = RegExp(
        // `math.log(` is arithmetic, not logging.
        // `developer.log(` and `dev.log(` are caught too.
        r'(?<!math\.)\b(print|debugPrint|log)\s*\(|\bstdout\b|\bstderr\b',
      );
      for (final d in dirs) {
        for (final f in d.listSync(recursive: true).whereType<File>()) {
          // Generated word lists are data (they contain words like stdout).
          if (!f.path.endsWith('.dart') || f.path.endsWith('.g.dart')) continue;
          final lines = f.readAsLinesSync();
          for (var i = 0; i < lines.length; i++) {
            final l = lines[i].trimLeft();
            if (l.startsWith('//')) continue;
            expect(banned.hasMatch(l), isFalse, reason: '${f.path}:${i + 1}');
          }
        }
      }
    });

    test('crypto/ and format/ do not import dart:io', () {
      for (final d in [
        Directory('lib/src/crypto'),
        Directory('lib/src/format'),
      ]) {
        for (final f in d.listSync(recursive: true).whereType<File>()) {
          expect(
            f.readAsStringSync().contains("'dart:io'"),
            isFalse,
            reason: f.path,
          );
        }
      }
    });
  });
}
