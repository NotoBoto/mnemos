import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';

void main() {
  setUpAll(initCrypto);

  late KeyRing ring;
  late EnvelopeCodec codec;
  final storageId = Uint8List.fromList(List.generate(16, (i) => i));
  final objectId = Uint8List.fromList(List.generate(16, (i) => 0x40 + i));

  setUp(() {
    ring = KeyRing(crypto, currentVersion: 1)..addMaster(1, crypto.randomKey());
    codec = EnvelopeCodec(crypto, ring);
  });
  tearDown(() => ring.dispose());

  group('CRYPTO-6-a envelope layout', () {
    test('version || key_version || nonce || AEAD; 45 bytes overhead', () {
      final text = codec.sealCaption(
        objectId: objectId,
        partIndex: 0,
        plaintext: Uint8List.fromList([1, 2, 3]),
      );
      final env = envelopeFromText('μ1:', text);
      expect(env.length, 700 + 45); // CRYPTO-7-d
      expect(env[0], 1);
      expect(env.sublist(1, 5), [0, 0, 0, 1]);
      expect(EnvelopeFormat.overhead, 45);
    });

    test('unknown envelope version is rejected', () {
      final text = codec.sealCaption(
        objectId: objectId,
        partIndex: 0,
        plaintext: Uint8List(1),
      );
      final env = envelopeFromText('μ1:', text)..[0] = 2;
      expect(
        () => codec.openCaption(
          minKeyVersion: 1,
          envelopeToText('μ1:', env),
          objectId: objectId,
          partIndex: 0,
        ),
        throwsA(isA<NeedsNewerVersionException>()),
      );
    });

    test('key_version selects the MK version (CRYPTO-3-c)', () {
      ring.addMaster(2, crypto.randomKey());
      final old = codec.sealCaption(
        objectId: objectId,
        partIndex: 0,
        plaintext: Uint8List.fromList([7]),
      );
      ring.switchCurrent(2);
      final fresh = codec.sealCaption(
        objectId: objectId,
        partIndex: 0,
        plaintext: Uint8List.fromList([8]),
      );
      expect(envelopeFromText('μ1:', fresh).sublist(1, 5), [0, 0, 0, 2]);
      expect(
        codec.openCaption(
          minKeyVersion: 1,
          old,
          objectId: objectId,
          partIndex: 0,
        ),
        [7],
      );
      expect(
        codec.openCaption(
          minKeyVersion: 1,
          fresh,
          objectId: objectId,
          partIndex: 0,
        ),
        [8],
      );
    });

    test('CRYPTO-4.5-b envelope of an unknown key version', () {
      final other = KeyRing(crypto, currentVersion: 3)
        ..addMaster(3, crypto.randomKey());
      addTearDown(other.dispose);
      final text = EnvelopeCodec(crypto, other).sealJournal(
        storageId: storageId,
        channelEpoch: 0,
        payload: Uint8List(10),
      );
      expect(
        () => codec.openJournal(
          minKeyVersion: 1,
          text,
          storageId: storageId,
          channelEpoch: 0,
        ),
        throwsA(
          isA<KeyVersionUnavailableException>().having(
            (e) => e.keyVersion,
            'keyVersion',
            3,
          ),
        ),
      );
    });
  });

  group('CRYPTO-6-b text form and AD', () {
    test('prefix + base64url without padding', () {
      final text = codec.sealCaption(
        objectId: objectId,
        partIndex: 2,
        plaintext: Uint8List(10),
      );
      expect(text, startsWith('μ1:'));
      expect(text.substring(3), matches(RegExp(r'^[A-Za-z0-9_-]+$')));
      final j = codec.sealJournal(
        storageId: storageId,
        channelEpoch: 0,
        payload: Uint8List(1),
      );
      expect(j, startsWith('μj1:'));
    });

    test('strict base64url', () {
      expect(decodeBase64UrlStrict('AQID'), [1, 2, 3]);
      expect(decodeBase64UrlStrict('AQI'), [1, 2]);
      for (final bad in ['AQI=', 'AQ+D', 'AQ/D', 'A', 'AQ I', 'AQJ']) {
        expect(
          () => decodeBase64UrlStrict(bad),
          throwsA(isA<MalformedDataException>()),
          reason: bad,
        );
      }
    });

    test('caption AD = "cap"||kv||object_id||part_index', () {
      expect(EnvelopeCodec.captionAd(1, objectId, 3), [
        ...'cap'.codeUnits,
        0,
        0,
        0,
        1,
        ...objectId,
        0,
        0,
        0,
        3,
      ]);
    });

    test('journal AD = "jrn"||kv||storage_id||channel_epoch (CRYPTO-6-d)', () {
      expect(EnvelopeCodec.journalAd(2, storageId, 5), [
        ...'jrn'.codeUnits,
        0,
        0,
        0,
        2,
        ...storageId,
        0,
        0,
        0,
        5,
      ]);
    });

    test('caption longer than 1024 chars is rejected before decoding', () {
      expect(
        () => codec.openCaption(
          minKeyVersion: 1,
          'μ1:${'A' * 1022}',
          objectId: objectId,
          partIndex: 0,
        ),
        throwsA(isA<MalformedDataException>()),
      );
    });

    test('a full-budget caption fits Telegram\'s 1024 chars', () {
      final text = codec.sealCaption(
        objectId: objectId,
        partIndex: 0,
        plaintext: Uint8List(696),
      );
      expect(text.length, lessThanOrEqualTo(1024));
      expect(
        () => codec.sealCaption(
          objectId: objectId,
          partIndex: 0,
          plaintext: Uint8List(697),
        ),
        throwsA(isA<CryptoUsageError>()),
      );
    });

    group('CRYPTO-7-d every caption is 997 characters', () {
      test('whatever the CBOR length', () {
        for (final n in [0, 1, 100, 695, 696]) {
          final text = codec.sealCaption(
            objectId: objectId,
            partIndex: 0,
            plaintext: Uint8List.fromList(List.filled(n, 7)),
          );
          expect(text.length, 997, reason: '$n');
          expect(
            codec.openCaption(
              text,
              objectId: objectId,
              partIndex: 0,
              minKeyVersion: 1,
            ),
            List.filled(n, 7),
          );
        }
      });

      /// A caption sealed with an arbitrary (wrong) padded plaintext.
      String raw(Uint8List padded) => envelopeToText(
        'μ1:',
        sealEnvelope(
          crypto: crypto,
          key: ring.captionKey(1),
          keyVersion: 1,
          plaintext: padded,
          ad: EnvelopeCodec.captionAd(1, objectId, 0),
        ),
      );

      Uint8List padded(int length, {int size = 700, int tail = 0}) {
        final b = Uint8List(size);
        ByteData.sublistView(b).setUint32(0, length);
        if (tail != 0) b[size - 1] = tail;
        return b;
      }

      test('ATTACK non-zero padding, another length, length over 696', () {
        expect(EnvelopeCodec.unpadCaption(padded(3)), Uint8List(3));
        for (final bad in [
          padded(3, tail: 1),
          padded(3, size: 699),
          padded(3, size: 701),
          padded(697),
          padded(0xffffffff),
        ]) {
          expect(
            () => codec.openCaption(
              raw(bad),
              objectId: objectId,
              partIndex: 0,
              minKeyVersion: 1,
            ),
            throwsA(isA<MalformedDataException>()),
          );
        }
      });
    });

    test('wrong prefix', () {
      final j = codec.sealJournal(
        storageId: storageId,
        channelEpoch: 0,
        payload: Uint8List(1),
      );
      expect(
        () => codec.openCaption(
          minKeyVersion: 1,
          j,
          objectId: objectId,
          partIndex: 0,
        ),
        throwsA(isA<MalformedDataException>()),
      );
    });
  });

  group('CRYPTO-6-c journal padding', () {
    test('plaintext is a multiple of 256 bytes', () {
      for (final n in [0, 1, 252, 253, 1000, 2812]) {
        final padded = padJournalPayload(patternBytes(n));
        expect(padded.length % 256, 0);
        expect(padded.length, ((n + 4 + 255) ~/ 256) * 256);
        expect(unpadJournalPayload(padded), patternBytes(n));
      }
    });

    test('envelope length does not reveal the payload length', () {
      final a = codec.sealJournal(
        storageId: storageId,
        channelEpoch: 0,
        payload: Uint8List(3),
      );
      final b = codec.sealJournal(
        storageId: storageId,
        channelEpoch: 0,
        payload: Uint8List(200),
      );
      expect(a.length, b.length);
    });

    test('round trip; a full record fits 4096 chars', () {
      final payload = patternBytes(2812);
      final text = codec.sealJournal(
        storageId: storageId,
        channelEpoch: 0,
        payload: payload,
      );
      expect(text.length, lessThanOrEqualTo(4096));
      expect(
        codec.openJournal(
          minKeyVersion: 1,
          text,
          storageId: storageId,
          channelEpoch: 0,
        ),
        payload,
      );
      expect(
        () => codec.sealJournal(
          storageId: storageId,
          channelEpoch: 0,
          payload: Uint8List(2813),
        ),
        throwsA(isA<CryptoUsageError>()),
      );
    });

    test('bad length or non-zero padding is rejected', () {
      final p = padJournalPayload(patternBytes(10));
      expect(
        () => unpadJournalPayload(Uint8List.fromList(p)..[200] = 1),
        throwsA(isA<MalformedDataException>()),
      );
      expect(
        () => unpadJournalPayload(Uint8List.fromList(p)..[0] = 1),
        throwsA(isA<MalformedDataException>()),
      );
      expect(
        () => unpadJournalPayload(Uint8List(255)),
        throwsA(isA<MalformedDataException>()),
      );
    });
  });
}
