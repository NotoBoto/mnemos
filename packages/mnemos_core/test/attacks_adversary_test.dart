/// Attack tests from the adversary review of session 2a (CRYPTO_SPEC.md
/// section 13, "добавлено в сессии 2a"). Each test names the attack and the
/// rule IDs that stop it.
library;

import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import 'support/crypto_env.dart';

void main() {
  setUpAll(initCrypto);

  final password = pw('the real long password');

  /// A storage rotated from v1 to v2 on the honest device, and the stolen
  /// device that kept only MK v1.
  ({
    KeyRing honest,
    KeyRing stolen,
    KeysFile v1,
    KeysFile v2,
    Uint8List storageId,
  })
  rotated() {
    final svc = fastKeys();
    final s = svc.create(password);
    addTearDown(s.recoveryKey.dispose);
    final stolen = KeyRing(crypto, currentVersion: 1)
      ..addMaster(1, crypto.secureCopy(s.keyRing.master(1).extractBytes()));
    final rot = svc.rotate(s.keysFile, s.keyRing, password);
    addTearDown(rot.recoveryKey.dispose);
    s.keyRing
      ..addMaster(2, rot.newMasterKey!)
      ..switchCurrent(2);
    addTearDown(s.keyRing.dispose);
    addTearDown(stolen.dispose);
    return (
      honest: s.keyRing,
      stolen: stolen,
      v1: s.keysFile,
      v2: rot.keysFile,
      storageId: s.keysFile.storageId,
    );
  }

  group('ATTACK old MK keeps writing after rotation (CRYPTO-4.5-e)', () {
    test('journal record sealed with v1 after the winning rotate', () {
      final r = rotated();
      final st = applyRotations([
        RotateOp(
          messageId: 100,
          newVersion: 2,
          keysHash: Uint8List(32),
          sealedWithVersion: 1,
        ),
      ], baseVersion: 1);
      final forged = EnvelopeCodec(crypto, r.stolen).sealJournal(
        storageId: r.storageId,
        channelEpoch: 0,
        payload: Uint8List(10),
      );
      final honest = EnvelopeCodec(crypto, r.honest);
      // Before the rotate (message 50) a v1 record is legitimate.
      expect(
        honest.openJournal(
          forged,
          storageId: r.storageId,
          channelEpoch: 0,
          minKeyVersion: st.minKeyVersionAt(50),
        ),
        Uint8List(10),
      );
      // After it (message 150) the same record is a forgery.
      expect(st.minKeyVersionAt(150), 2);
      expect(
        () => honest.openJournal(
          forged,
          storageId: r.storageId,
          channelEpoch: 0,
          minKeyVersion: st.minKeyVersionAt(150),
        ),
        throwsA(isA<IntegrityException>()),
      );
    });

    test('CRYPTO-4.5-f own record rejected after a rotate is re-sealed, '
        'not lost', () {
      final r = rotated();
      // The device was offline during the rotation: its pending op is kept
      // as plaintext and sealed only when sent (SYNC-4.1-e).
      final pending = Uint8List.fromList([1, 2, 3, 4]);
      final st = applyRotations([
        RotateOp(
          messageId: 100,
          newVersion: 2,
          keysHash: Uint8List(32),
          sealedWithVersion: 1,
        ),
      ], baseVersion: 1);
      final early = EnvelopeCodec(
        crypto,
        r.stolen, // same keys as an honest device that has only v1
      ).sealJournal(storageId: r.storageId, channelEpoch: 0, payload: pending);
      final reader = EnvelopeCodec(crypto, r.honest);
      expect(
        () => reader.openJournal(
          early,
          storageId: r.storageId,
          channelEpoch: 0,
          minKeyVersion: st.minKeyVersionAt(101),
        ),
        throwsA(isA<IntegrityException>()),
      );
      // After the password prompt the device has MK v2 and re-seals the same
      // plaintext with the new version; it is accepted at any later position.
      final resent = reader.sealJournal(
        storageId: r.storageId,
        channelEpoch: 0,
        payload: pending,
      );
      expect(journalKeyVersionOf(resent), 2);
      expect(
        reader.openJournal(
          resent,
          storageId: r.storageId,
          channelEpoch: 0,
          minKeyVersion: st.minKeyVersionAt(102),
        ),
        pending,
      );
    });

    test('caption and snapshot fk_wrapped of v1 after the rotate', () {
      final r = rotated();
      final oid = crypto.randomBytes(16);
      final cap = EnvelopeCodec(
        crypto,
        r.stolen,
      ).sealCaption(plaintext: Uint8List(5), objectId: oid, partIndex: 0);
      expect(
        () => EnvelopeCodec(
          crypto,
          r.honest,
        ).openCaption(cap, objectId: oid, partIndex: 0, minKeyVersion: 2),
        throwsA(isA<IntegrityException>()),
      );
      final fk = crypto.randomKey();
      addTearDown(fk.dispose);
      final w = wrapObjectKey(
        crypto: crypto,
        keys: r.stolen,
        type: ObjectType.indexSnapshot,
        objectId: oid,
        fk: fk,
      );
      expect(
        () => unwrapObjectKey(
          crypto: crypto,
          keys: r.honest,
          type: ObjectType.indexSnapshot,
          objectId: oid,
          fkWrapped: w,
          minKeyVersion: 2,
        ),
        throwsA(isA<IntegrityException>()),
      );
    });

    test('keys.rotate sealed with an old version cannot lock the vault '
        '(CRYPTO-4.5-d)', () {
      final st = applyRotations([
        RotateOp(
          messageId: 1,
          newVersion: 2,
          keysHash: Uint8List(32),
          sealedWithVersion: 1,
        ),
        // The thief holds only MK v1 and announces v3.
        RotateOp(
          messageId: 2,
          newVersion: 3,
          keysHash: Uint8List(32)..[0] = 1,
          sealedWithVersion: 1,
        ),
      ], baseVersion: 1);
      expect(st.latestVersion, 2);
      expect(mustAskPasswordAfterRotation(st, [1, 2]), isFalse);
    });
  });

  test(
    'ATTACK twin object with the same header and FK (CRYPTO-5.3-c)',
    () async {
      final fk = crypto.randomKey();
      addTearDown(fk.dispose);
      final dataY = patternBytes(3000, 1);
      final dataZ = patternBytes(3000, 2);
      final (hY, partsY) = await encryptToParts(fk, dataY);
      final twinHeader = ObjectHeader(
        type: hY.type,
        padded: hY.padded,
        objectId: hY.objectId,
        noncePrefix: hY.noncePrefix,
        keyCommit: hY.keyCommit,
      );
      final b = BytesBuilder();
      await for (final c in ObjectEncryptor(crypto).encrypt(
        fk: fk,
        header: twinHeader,
        dataLength: dataZ.length,
        data: streamOf(dataZ),
      )) {
        b.add(c.bytes);
      }
      final twin = b.takeBytes();
      // key_commit alone cannot tell them apart: the twin decrypts.
      expect(
        await decryptParts(fk, [twin], dataZ.length, objectId: hY.objectId),
        dataZ,
      );
      // The part_hash stored in the index / caption / manifest does.
      final stored = partHash(crypto, partsY.single);
      verifyPartHash(crypto, partsY.single, stored);
      expect(
        () => verifyPartHash(crypto, twin, stored),
        throwsA(isA<IntegrityException>()),
      );
    },
  );

  test('ATTACK rollback to an earlier announced keys.bin of the same version '
      '(CRYPTO-4.3-c)', () {
    final svc = fastKeys();
    final s = svc.create(pw('first long password'));
    addTearDown(s.keyRing.dispose);
    addTearDown(s.recoveryKey.dispose);
    final a = s.keysFile.encode();
    final b = svc
        .changePassword(s.keysFile, s.keyRing, pw('second long password'))
        .encode();
    final hA = keysFileHash(crypto, a);
    final hB = keysFileHash(crypto, b);
    // The attacker re-uploads A, pinned, with a higher message id.
    final candidates = [
      KeysCandidate(bytes: a, messageId: 900, pinned: true),
      KeysCandidate(bytes: b, messageId: 800, pinned: true),
    ];
    final main = chooseMainKeys(
      candidates,
      s.keysFile.storageId,
      crypto: crypto,
      latestAnnouncedHash: hB,
    )!;
    expect(main.$1.bytes, b, reason: 'the announced file wins');
    // Even if B is deleted and A is the only one, A is not accepted.
    expect(
      decideKeysAcceptance(
        crypto: crypto,
        mainBytes: a,
        main: KeysFile.parse(a),
        accepted: AcceptedKeys(hash: hB, keyVersion: 1),
        latestAnnouncedHash: hB,
      ),
      KeysDecision.rejectUnannounced,
    );
    expect(
      decideKeysAcceptance(
        crypto: crypto,
        mainBytes: a,
        main: KeysFile.parse(a),
        accepted: AcceptedKeys(hash: hA, keyVersion: 1),
        latestAnnouncedHash: hB,
      ),
      KeysDecision.rejectRollback,
    );
  });

  test('ATTACK planted keys.bin with a huge version (CRYPTO-4.3-c)', () {
    final svc = fastKeys();
    final s = svc.create(password);
    addTearDown(s.keyRing.dispose);
    addTearDown(s.recoveryKey.dispose);
    final legit = s.keysFile.encode();
    final planted = KeysFile(
      storageId: s.keysFile.storageId,
      currentKeyVersion: 0xFFFFFFFF,
      opsLimit: KeysFormat.maxOpsLimit,
      memLimitKiB: KeysFormat.maxMemLimitKiB,
      salt: crypto.randomBytes(16),
      wrapPw: crypto.randomBytes(KeysFormat.wrapSize),
      wrapRk: crypto.randomBytes(KeysFormat.wrapSize),
      oldKeys: const [],
      keysMac: crypto.randomBytes(KeysFormat.macSize),
    ).encode();
    final main = chooseMainKeys(
      [
        KeysCandidate(bytes: legit, messageId: 1, pinned: true),
        KeysCandidate(bytes: planted, messageId: 2, pinned: true),
      ],
      s.keysFile.storageId,
      crypto: crypto,
      latestAnnouncedHash: keysFileHash(crypto, legit),
    )!;
    expect(main.$1.bytes, legit);
  });

  group('ATTACK spliced keys.bin (CRYPTO-4.3-e)', () {
    test('old wrap_rk of a revoked recovery key', () {
      final svc = fastKeys();
      final s = svc.create(password);
      addTearDown(s.keyRing.dispose);
      addTearDown(s.recoveryKey.dispose);
      final f2 = svc.newRecoveryKey(s.keysFile, s.keyRing);
      addTearDown(f2.recoveryKey.dispose);
      final spliced = f2.keysFile.encode()
        ..setRange(127, 199, s.keysFile.wrapRk);
      final parsed = KeysFile.parse(spliced);
      expect(
        () => svc.openWithRecoveryKey(parsed, s.recoveryKey),
        throwsA(isA<IntegrityException>()),
      );
      expect(
        () => svc.openWithPassword(parsed, password),
        throwsA(isA<IntegrityException>()),
      );
      // Nor can the app carry it into the next file.
      expect(
        () => svc.changePassword(parsed, s.keyRing, pw('another long one')),
        throwsA(isA<IntegrityException>()),
      );
    });

    test('old wrap_pw of a leaked password', () {
      final svc = fastKeys();
      final s = svc.create(pw('leaked long password'));
      addTearDown(s.keyRing.dispose);
      addTearDown(s.recoveryKey.dispose);
      final f2 = svc.changePassword(
        s.keysFile,
        s.keyRing,
        pw('new long password'),
      );
      // wrap_pw is bound to the salt (AD): splice salt and wrap_pw together.
      final spliced = f2.encode()
        ..setRange(39, 55, s.keysFile.salt)
        ..setRange(55, 127, s.keysFile.wrapPw);
      expect(
        () => svc.openWithPassword(
          KeysFile.parse(spliced),
          pw('leaked long password'),
        ),
        throwsA(isA<IntegrityException>()),
      );
    });
  });

  group('ATTACK CBOR with a BOM (CRYPTO-7-a)', () {
    test('duplicate key hidden by a BOM', () {
      final dup = Uint8List.fromList([
        0xa2, 0x61, 0x6f, 0x01, //
        0x64, 0xef, 0xbb, 0xbf, 0x6f, 0x02,
      ]);
      expect(() => cborDecode(dup), throwsA(isA<MalformedDataException>()));
    });

    test('non-canonical text with a BOM', () {
      final t = Uint8List.fromList([0x64, 0xef, 0xbb, 0xbf, 0x41]);
      expect(() => cborDecode(t), throwsA(isA<MalformedDataException>()));
    });
  });

  group('KeyRing after a lost rotation race (CRYPTO-4.5-b, CRYPTO-3-c)', () {
    test('replacing an MK drops its cached derived keys', () {
      final a = crypto.randomKey();
      final b = crypto.randomKey();
      final expected = crypto.deriveKey(b, KdfContext.journal);
      addTearDown(expected.dispose);
      final ring = KeyRing(crypto, currentVersion: 1)..addMaster(1, a);
      addTearDown(ring.dispose);
      ring.journalKey(1);
      final dup1 = ring.dupKey.extractBytes();
      ring.addMaster(1, b);
      expect(ring.journalKey(1).extractBytes(), expected.extractBytes());
      expect(ring.dupKey.extractBytes(), isNot(dup1));
    });

    test('the losing device has no MK for the winning version', () {
      final svc = fastKeys();
      final s = svc.create(password);
      addTearDown(s.keyRing.dispose);
      addTearDown(s.recoveryKey.dispose);
      final a = svc.rotate(s.keysFile, s.keyRing, password);
      final b = svc.rotate(s.keysFile, s.keyRing, password);
      for (final r in [a, b]) {
        addTearDown(r.recoveryKey.dispose);
        addTearDown(r.newMasterKey!.dispose);
      }
      final st = applyRotations([
        RotateOp(
          messageId: 1,
          newVersion: 2,
          keysHash: keysFileHash(crypto, a.keysFile.encode()),
          sealedWithVersion: 1,
        ),
        RotateOp(
          messageId: 2,
          newVersion: 2,
          keysHash: keysFileHash(crypto, b.keysFile.encode()),
          sealedWithVersion: 1,
        ),
      ], baseVersion: 1);
      expect(st.won(2, keysFileHash(crypto, b.keysFile.encode())), isFalse);
      // B did not put its MK into the ring, so it must ask for the password.
      expect(mustAskPasswordAfterRotation(st, s.keyRing.versions), isTrue);
    });
  });

  test('ATTACK caption with a forged key_version (CRYPTO-6-a)', () {
    final s = fastKeys().create(password);
    addTearDown(s.keyRing.dispose);
    addTearDown(s.recoveryKey.dispose);
    final codec = EnvelopeCodec(crypto, s.keyRing);
    final oid = crypto.randomBytes(16);
    final env = sealEnvelope(
      crypto: crypto,
      key: s.keyRing.captionKey(1),
      keyVersion: 999,
      plaintext: Uint8List(4),
      ad: EnvelopeCodec.captionAd(999, oid, 0),
    );
    final text = envelopeToText(EnvelopeFormat.captionPrefix, env);
    // Unknown version: unreadable, not a reason to stop and ask for the
    // password (that needs a winning keys.rotate, CRYPTO-4.5-b).
    expect(
      () => codec.openCaption(
        text,
        objectId: oid,
        partIndex: 0,
        minKeyVersion: 1,
      ),
      throwsA(isA<KeyVersionUnavailableException>()),
    );
    expect(
      mustAskPasswordAfterRotation(
        applyRotations(const [], baseVersion: 1),
        s.keyRing.versions,
      ),
      isFalse,
    );
  });
}
