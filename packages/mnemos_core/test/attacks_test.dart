/// Attack tests: the full minimal list of CRYPTO_SPEC.md section 13.
/// Each test names the attack and the rule IDs that stop it.
library;

import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:test/test.dart';

import 'support/crypto_env.dart';

const mib = 1048576;

void main() {
  setUpAll(initCrypto);

  late SecureKey fk;
  setUp(() => fk = crypto.randomKey());
  tearDown(() => fk.dispose());

  Future<Uint8List> open(
    List<Uint8List> parts,
    int size, {
    SecureKey? key,
    Uint8List? objectId,
  }) => decryptParts(key ?? fk, parts, size, objectId: objectId);

  test('ATTACK wrong password (CRYPTO-4.3-d)', () {
    final svc = fastKeys();
    final s = svc.create(pw('the real long password'));
    addTearDown(s.keyRing.dispose);
    addTearDown(s.recoveryKey.dispose);
    expect(
      () => svc.openWithPassword(s.keysFile, pw('a guessed long password')),
      throwsA(isA<WrongPasswordException>()),
    );
  });

  test('ATTACK corrupted byte in a segment (CRYPTO-5.1-b)', () async {
    final data = patternBytes(2 * mib + 10);
    final (h, parts) = await encryptToParts(fk, data);
    for (final offset in [96, 96 + 500, 96 + mib + 15, parts[0].length - 1]) {
      final bad = Uint8List.fromList(parts[0])..[offset] ^= 0x01;
      expect(
        open([bad], data.length, objectId: h.objectId),
        throwsA(isA<AuthenticationException>()),
        reason: 'offset $offset',
      );
    }
  });

  test('ATTACK reordered segments (CRYPTO-5.1-b)', () async {
    final data = patternBytes(3 * mib, 3);
    final (h, parts) = await encryptToParts(fk, data);
    final p = parts[0];
    const seg = mib + 16;
    final swapped = Uint8List.fromList(p)
      ..setRange(96, 96 + seg, p, 96 + seg)
      ..setRange(96 + seg, 96 + 2 * seg, p, 96);
    expect(
      open([swapped], data.length, objectId: h.objectId),
      throwsA(isA<AuthenticationException>()),
    );
    // Swapping the final segment in moves is_final too.
    final swapLast = Uint8List.fromList(p)
      ..setRange(96 + seg, 96 + 2 * seg, p, 96 + 2 * seg)
      ..setRange(96 + 2 * seg, 96 + 3 * seg, p, 96 + seg);
    expect(
      open([swapLast], data.length, objectId: h.objectId),
      throwsA(isA<AuthenticationException>()),
    );
  });

  test('ATTACK cut-off tail (CRYPTO-5.1-c)', () async {
    final data = patternBytes(2 * mib + 1);
    final (h, parts) = await encryptToParts(fk, data);
    final cut = Uint8List.sublistView(parts[0], 0, 96 + 2 * (mib + 16));
    expect(
      open([cut], data.length, objectId: h.objectId),
      throwsA(isA<IntegrityException>()),
    );
    expect(
      open([cut], 2 * mib, objectId: h.objectId),
      throwsA(isA<AuthenticationException>()),
    );
  });

  test('ATTACK part of another object (CRYPTO-5.3-b, CRYPTO-5.1-b)', () async {
    final a = patternBytes(1000, 1);
    final b = patternBytes(1000, 2);
    final (ha, _) = await encryptToParts(fk, a);
    final (_, pb) = await encryptToParts(fk, b);
    // Same FK even (worst case), but the index expects object A.
    expect(
      open(pb, 1000, objectId: ha.objectId),
      throwsA(isA<MalformedDataException>()),
    );
    // A segment of B spliced into A's part file.
    final (ha2, pa2) = await encryptToParts(fk, a);
    final spliced = Uint8List.fromList(pa2[0])
      ..setRange(96, pa2[0].length, pb[0], 96);
    expect(
      open([spliced], 1000, objectId: ha2.objectId),
      throwsA(isA<AuthenticationException>()),
    );
  });

  test('ATTACK caption of another object or part (CRYPTO-6-b)', () {
    final ring = KeyRing(crypto, currentVersion: 1)
      ..addMaster(1, crypto.randomKey());
    addTearDown(ring.dispose);
    final codec = EnvelopeCodec(crypto, ring);
    final idA = Uint8List.fromList(List.filled(16, 1));
    final idB = Uint8List.fromList(List.filled(16, 2));
    final cap = codec.sealCaption(
      objectId: idA,
      partIndex: 0,
      plaintext: Uint8List(9),
    );
    expect(
      () =>
          codec.openCaption(minKeyVersion: 1, cap, objectId: idB, partIndex: 0),
      throwsA(isA<AuthenticationException>()),
    );
    expect(
      () =>
          codec.openCaption(minKeyVersion: 1, cap, objectId: idA, partIndex: 1),
      throwsA(isA<AuthenticationException>()),
    );
  });

  test('ATTACK removed padded flag (CRYPTO-5.6-d)', () async {
    final data = patternBytes(1000);
    final (h, parts) = await encryptToParts(fk, data, padded: true);
    final noFlag = Uint8List.fromList(parts[0])..[11] = 0;
    final total = paddedTotalLength(1000);
    // key_commit does not cover flags, but the segment AD does.
    expect(
      open([noFlag], total, objectId: h.objectId),
      throwsA(isA<AuthenticationException>()),
    );
    expect(
      open([noFlag], 1000, objectId: h.objectId),
      throwsA(isA<IntegrityException>()),
    );
  });

  test('ATTACK other key for the same ciphertext (CRYPTO-5.3-a)', () async {
    final data = patternBytes(5000);
    final (h, parts) = await encryptToParts(fk, data);
    final fk2 = crypto.randomKey();
    addTearDown(fk2.dispose);
    expect(
      open(parts, 5000, key: fk2, objectId: h.objectId),
      throwsA(isA<WrongKeyException>()),
    );
    // The attacker also rewrites key_commit for his key: the header is in
    // every segment's AD, so decryption still fails.
    final keys2 = FileKeys.derive(crypto, fk2);
    addTearDown(keys2.dispose);
    final forged = Uint8List.fromList(parts[0])
      ..setRange(
        48,
        80,
        computeKeyCommit(crypto, keys2.commitKey, h.objectId, h.noncePrefix),
      );
    expect(
      open([forged], 5000, key: fk2, objectId: h.objectId),
      throwsA(isA<AuthenticationException>()),
    );
  });

  test('ATTACK substituted key_version in an envelope (CRYPTO-6-a)', () {
    final ring = KeyRing(crypto, currentVersion: 1)
      ..addMaster(1, crypto.randomKey())
      ..addMaster(2, crypto.randomKey());
    addTearDown(ring.dispose);
    final codec = EnvelopeCodec(crypto, ring);
    final storage = Uint8List(16);
    final text = codec.sealJournal(
      storageId: storage,
      channelEpoch: 0,
      payload: Uint8List(20),
    );
    final env = envelopeFromText('μj1:', text)..[4] = 2;
    expect(
      () => codec.openJournal(
        minKeyVersion: 1,
        envelopeToText('μj1:', env),
        storageId: storage,
        channelEpoch: 0,
      ),
      throwsA(isA<AuthenticationException>()),
    );
  });

  test('ATTACK journal record from another storage (CRYPTO-6-b)', () {
    final ring = KeyRing(crypto, currentVersion: 1)
      ..addMaster(1, crypto.randomKey());
    addTearDown(ring.dispose);
    final codec = EnvelopeCodec(crypto, ring);
    final text = codec.sealJournal(
      storageId: Uint8List.fromList(List.filled(16, 1)),
      channelEpoch: 0,
      payload: Uint8List(20),
    );
    expect(
      () => codec.openJournal(
        minKeyVersion: 1,
        text,
        storageId: Uint8List.fromList(List.filled(16, 2)),
        channelEpoch: 0,
      ),
      throwsA(isA<AuthenticationException>()),
    );
  });

  test('ATTACK keys.bin rollback (CRYPTO-4.3-c)', () {
    final svc = fastKeys();
    final s = svc.create(pw('the real long password'));
    addTearDown(s.keyRing.dispose);
    addTearDown(s.recoveryKey.dispose);
    final v1 = s.keysFile.encode();
    final rot = svc.rotate(s.keysFile, s.keyRing, pw('the real long password'));
    addTearDown(rot.recoveryKey.dispose);
    addTearDown(rot.newMasterKey!.dispose);
    final v2 = rot.keysFile.encode();
    // The attacker deletes v2 from the channel and pins the old v1.
    final main = chooseMainKeys([
      KeysCandidate(bytes: v1, messageId: 900, pinned: true),
    ], s.keysFile.storageId)!;
    expect(
      decideKeysAcceptance(
        crypto: crypto,
        mainBytes: main.$1.bytes,
        main: main.$2,
        accepted: AcceptedKeys(hash: keysFileHash(crypto, v2), keyVersion: 2),
        latestAnnouncedHash: keysFileHash(crypto, v2),
      ),
      KeysDecision.rejectRollback,
    );
  });

  test('ATTACK extreme Argon2id params in keys.bin (CRYPTO-4.3-b)', () {
    final s = fastKeys().create(pw('the real long password'));
    addTearDown(s.keyRing.dispose);
    addTearDown(s.recoveryKey.dispose);
    final b = s.keysFile.encode()
      ..setRange(31, 35, [0, 0, 0xff, 0xff])
      ..setRange(35, 39, [0x7f, 0xff, 0xff, 0xff]);
    final sw = Stopwatch()..start();
    expect(() => KeysFile.parse(b), throwsA(isA<MalformedDataException>()));
    expect(sw.elapsedMilliseconds, lessThan(1000), reason: 'no Argon2id run');
  });

  test('ATTACK extreme Argon2id params in a password link (CRYPTO-11-b)', () {
    expect(
      () => LinkKdfParams(
        salt: Uint8List(16),
        opsLimit: 1000000,
        memLimitKiB: 0x7fffffff,
      ),
      throwsA(isA<MalformedDataException>()),
    );
  });

  test('ATTACK two simultaneous rotations (CRYPTO-4.5-d)', () {
    final svc = fastKeys();
    final s = svc.create(pw('the real long password'));
    addTearDown(s.keyRing.dispose);
    addTearDown(s.recoveryKey.dispose);
    final a = svc.rotate(s.keysFile, s.keyRing, pw('password of device A'));
    final b = svc.rotate(s.keysFile, s.keyRing, pw('password of device B'));
    addTearDown(a.recoveryKey.dispose);
    addTearDown(a.newMasterKey!.dispose);
    addTearDown(b.recoveryKey.dispose);
    addTearDown(b.newMasterKey!.dispose);
    final ha = keysFileHash(crypto, a.keysFile.encode());
    final hb = keysFileHash(crypto, b.keysFile.encode());
    final st = applyRotations([
      RotateOp(
        messageId: 11,
        newVersion: 2,
        keysHash: hb,
        sealedWithVersion: 1,
      ),
      RotateOp(
        messageId: 12,
        newVersion: 2,
        keysHash: ha,
        sealedWithVersion: 1,
      ),
    ], baseVersion: 1);
    expect(st.won(2, hb), isTrue);
    expect(st.won(2, ha), isFalse);
    // A device that accepted only the winner refuses the loser's file.
    expect(
      decideKeysAcceptance(
        crypto: crypto,
        mainBytes: a.keysFile.encode(),
        main: a.keysFile,
        accepted: AcceptedKeys(hash: hb, keyVersion: 2),
        latestAnnouncedHash: hb,
      ),
      KeysDecision.rejectUnannounced,
    );
  });
}
