import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';

void main() {
  setUpAll(initCrypto);

  final password = pw('correct horse battery staple');

  group('CRYPTO-4.3-c main keys.bin', () {
    late NewStorage s;
    late Uint8List v1;
    late Uint8List v1b; // same version, password changed
    late Uint8List v2; // rotated
    late Uint8List foreign; // another storage

    setUpAll(() {
      final svc = fastKeys();
      s = svc.create(password);
      v1 = s.keysFile.encode();
      v1b = svc
          .changePassword(s.keysFile, s.keyRing, pw('other long passphrase'))
          .encode();
      final rot = svc.rotate(s.keysFile, s.keyRing, password);
      v2 = rot.keysFile.encode();
      rot.recoveryKey.dispose();
      rot.newMasterKey!.dispose();
      final other = svc.create(password);
      foreign = other.keysFile.encode();
      other.keyRing.dispose();
      other.recoveryKey.dispose();
    });
    tearDownAll(() {
      s.keyRing.dispose();
      s.recoveryKey.dispose();
    });

    KeysCandidate c(Uint8List b, int msg, {bool pinned = false}) =>
        KeysCandidate(bytes: b, messageId: msg, pinned: pinned);

    test('only files of this storage; highest version wins', () {
      final best = chooseMainKeys([
        c(v1, 10, pinned: true),
        c(foreign, 99, pinned: true),
        c(v2, 20),
        c(Uint8List(5), 30),
      ], s.keysFile.storageId);
      expect(best!.$1.messageId, 20);
      expect(best.$2.currentKeyVersion, 2);
    });

    test('equal version: pinned wins, then highest message id', () {
      expect(
        chooseMainKeys([
          c(v1, 10, pinned: true),
          c(v1b, 20),
        ], s.keysFile.storageId)!.$1.messageId,
        10,
      );
      expect(
        chooseMainKeys([
          c(v1, 10, pinned: true),
          c(v1b, 20, pinned: true),
          c(v1, 15),
        ], s.keysFile.storageId)!.$1.messageId,
        20,
      );
    });

    test('a foreign storage_id alone gives no main file', () {
      expect(
        chooseMainKeys([c(foreign, 1, pinned: true)], s.keysFile.storageId),
        isNull,
      );
    });

    AcceptedKeys acc(Uint8List b, int v) =>
        AcceptedKeys(hash: keysFileHash(crypto, b), keyVersion: v);

    test('attack: rollback to a lower key version is refused', () {
      expect(
        decideKeysAcceptance(
          crypto: crypto,
          mainBytes: v1,
          main: KeysFile.parse(v1),
          accepted: acc(v2, 2),
          latestAnnouncedHash: keysFileHash(crypto, v1),
        ),
        KeysDecision.rejectRollback,
      );
    });

    test('same version, other content: only with keys.update', () {
      final base = acc(v1, 1);
      expect(
        decideKeysAcceptance(
          crypto: crypto,
          mainBytes: v1b,
          main: KeysFile.parse(v1b),
          accepted: base,
          latestAnnouncedHash: null,
        ),
        KeysDecision.rejectUnannounced,
      );
      expect(
        decideKeysAcceptance(
          crypto: crypto,
          mainBytes: v1b,
          main: KeysFile.parse(v1b),
          accepted: base,
          latestAnnouncedHash: keysFileHash(crypto, v1b),
        ),
        KeysDecision.accept,
      );
      expect(
        decideKeysAcceptance(
          crypto: crypto,
          mainBytes: v1,
          main: KeysFile.parse(v1),
          accepted: base,
          latestAnnouncedHash: null,
        ),
        KeysDecision.unchanged,
      );
    });

    test('higher version needs its keys.rotate hash', () {
      expect(
        decideKeysAcceptance(
          crypto: crypto,
          mainBytes: v2,
          main: KeysFile.parse(v2),
          accepted: acc(v1, 1),
          latestAnnouncedHash: null,
        ),
        KeysDecision.rejectUnannounced,
      );
      expect(
        decideKeysAcceptance(
          crypto: crypto,
          mainBytes: v2,
          main: KeysFile.parse(v2),
          accepted: acc(v1, 1),
          latestAnnouncedHash: keysFileHash(crypto, v2),
        ),
        KeysDecision.accept,
      );
    });

    test('first connection accepts the main file', () {
      expect(
        decideKeysAcceptance(
          crypto: crypto,
          mainBytes: v1,
          main: KeysFile.parse(v1),
          accepted: null,
          latestAnnouncedHash: null,
        ),
        KeysDecision.accept,
      );
    });
  });

  group('CRYPTO-4.5-d two rotations at once', () {
    final hA = Uint8List.fromList(List.filled(32, 0xaa));
    final hB = Uint8List.fromList(List.filled(32, 0xbb));

    test('the first keys.rotate in channel order wins', () {
      final st = applyRotations([
        RotateOp(
          messageId: 205,
          newVersion: 2,
          keysHash: hB,
          sealedWithVersion: 1,
        ),
        RotateOp(
          messageId: 201,
          newVersion: 2,
          keysHash: hA,
          sealedWithVersion: 1,
        ),
      ], baseVersion: 1);
      expect(st.latestVersion, 2);
      expect(st.won(2, hA), isTrue);
      expect(st.won(2, hB), isFalse, reason: 'B lost and deletes its keys.bin');
    });

    test('skipped or repeated versions are ignored', () {
      final st = applyRotations([
        RotateOp(
          messageId: 1,
          newVersion: 3,
          keysHash: hA,
          sealedWithVersion: 2,
        ),
        RotateOp(
          messageId: 2,
          newVersion: 2,
          keysHash: hB,
          sealedWithVersion: 1,
        ),
        RotateOp(
          messageId: 3,
          newVersion: 2,
          keysHash: hA,
          sealedWithVersion: 1,
        ),
        RotateOp(
          messageId: 4,
          newVersion: 3,
          keysHash: hA,
          sealedWithVersion: 2,
        ),
      ], baseVersion: 1);
      expect(st.winners.keys, [2, 3]);
      expect(st.won(2, hB), isTrue);
      expect(st.won(3, hA), isTrue);
    });

    test('CRYPTO-4.5-b a device without the new MK must ask the password', () {
      final st = applyRotations([
        RotateOp(
          messageId: 7,
          newVersion: 2,
          keysHash: hA,
          sealedWithVersion: 1,
        ),
      ], baseVersion: 1);
      expect(mustAskPasswordAfterRotation(st, [1]), isTrue);
      expect(mustAskPasswordAfterRotation(st, [1, 2]), isFalse);
      expect(
        mustAskPasswordAfterRotation(applyRotations(const [], baseVersion: 1), [
          1,
        ]),
        isFalse,
      );
    });
  });
}
