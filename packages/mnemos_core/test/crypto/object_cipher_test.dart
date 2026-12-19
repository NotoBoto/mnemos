import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';

const mib = 1048576;

void main() {
  setUpAll(initCrypto);

  late SecureKey fk;
  setUp(() => fk = crypto.randomKey());
  tearDown(() => fk.dispose());

  group('CRYPTO-5.1-a segments', () {
    test('segment count is max(1, ceil(n / 1 MiB))', () {
      expect(ObjectLayout(0).chunkCount, 1);
      expect(ObjectLayout(1).chunkCount, 1);
      expect(ObjectLayout(mib).chunkCount, 1);
      expect(ObjectLayout(mib + 1).chunkCount, 2);
      expect(ObjectLayout(3 * mib).chunkCount, 3);
      expect(ObjectLayout(3 * mib).chunkLength(2), mib);
      expect(ObjectLayout(mib + 5).chunkLength(1), 5);
    });

    for (final n in [0, 1, 100, mib - 1, mib, mib + 1, 2 * mib, 2 * mib + 77]) {
      test('round trip of $n bytes', () async {
        final data = patternBytes(n, n);
        final (h, parts) = await encryptToParts(fk, data);
        expect(parts, hasLength(1));
        final layout = ObjectLayout(n);
        expect(parts[0].length, layout.partLength(0));
        expect(
          parts[0].length,
          96 + n + 16 * layout.chunkCount,
          reason: 'each segment costs 16 bytes',
        );
        expect(await decryptParts(fk, parts, n, objectId: h.objectId), data);
      });
    }

    test('encrypted segment = plaintext + 16 bytes', () async {
      final (_, parts) = await encryptToParts(fk, patternBytes(mib + 10));
      expect(parts[0].length, 96 + (mib + 16) + (10 + 16));
    });

    test('a non-canonical layout (extra empty final segment) is rejected', () {
      // 1 MiB of data as two segments (full + empty) is not canonical.
      expect(
        () => ObjectLayout.fromParts(1, 96 + (mib + 16) + 16),
        throwsA(isA<MalformedDataException>()),
      );
      expect(ObjectLayout.fromParts(1, 96 + 16).totalLength, 0);
      expect(ObjectLayout.fromParts(1, 96 + mib + 16).totalLength, mib);
      expect(
        () => ObjectLayout.fromParts(1, 96 + 10),
        throwsA(isA<MalformedDataException>()),
      );
    });

    test('input longer or shorter than dataLength fails', () async {
      final enc = ObjectEncryptor(crypto);
      final h = enc.newHeader(fk: fk, type: ObjectType.file, padded: false);
      expect(
        enc
            .encrypt(
              fk: fk,
              header: h,
              dataLength: 10,
              data: streamOf(patternBytes(11)),
            )
            .drain<void>(),
        throwsA(isA<CryptoUsageError>()),
      );
      expect(
        enc
            .encrypt(
              fk: fk,
              header: h,
              dataLength: 10,
              data: streamOf(patternBytes(9)),
            )
            .drain<void>(),
        throwsA(isA<CryptoUsageError>()),
      );
      expect(
        enc
            .encrypt(
              fk: fk,
              header: h,
              dataLength: 0,
              data: streamOf(patternBytes(1)),
            )
            .drain<void>(),
        throwsA(isA<CryptoUsageError>()),
      );
    });
  });

  group('CRYPTO-5.1-b nonce and AD', () {
    test(
      'segment i decrypts with prefix||i nonce and header||i||final AD',
      () async {
        final data = patternBytes(mib + 3);
        final (h, parts) = await encryptToParts(fk, data);
        final keys = FileKeys.derive(crypto, fk);
        addTearDown(keys.dispose);
        final header80 = h.encode();
        final seg0 = Uint8List.sublistView(parts[0], 96, 96 + mib + 16);
        final seg1 = Uint8List.sublistView(parts[0], 96 + mib + 16);
        expect(
          crypto.aeadDecrypt(
            key: keys.contentKey,
            nonce: segmentNonce(h.noncePrefix, 0),
            ciphertext: seg0,
            ad: segmentAd(header80, 0, false),
          ),
          Uint8List.sublistView(data, 0, mib),
        );
        expect(
          crypto.aeadDecrypt(
            key: keys.contentKey,
            nonce: segmentNonce(h.noncePrefix, 1),
            ciphertext: seg1,
            ad: segmentAd(header80, 1, true),
          ),
          Uint8List.sublistView(data, mib),
        );
        expect(segmentNonce(h.noncePrefix, 1).length, 24);
        expect(segmentAd(header80, 1, true).length, 80 + 8 + 1);
      },
    );

    test('CK and CmK are FK-derived with mnms_fil / mnms_cmt (CRYPTO-3-a)', () {
      final keys = FileKeys.derive(crypto, fk);
      addTearDown(keys.dispose);
      final ck = crypto.deriveKey(fk, 'mnms_fil');
      final cmk = crypto.deriveKey(fk, 'mnms_cmt');
      addTearDown(ck.dispose);
      addTearDown(cmk.dispose);
      expect(keys.contentKey.extractBytes(), ck.extractBytes());
      expect(keys.commitKey.extractBytes(), cmk.extractBytes());
    });
  });

  group('CRYPTO-5.1-c truncation', () {
    test('cutting the final segment is detected', () async {
      final data = patternBytes(2 * mib + 5);
      final (h, parts) = await encryptToParts(fk, data);
      final cut = Uint8List.sublistView(parts[0], 0, 96 + 2 * (mib + 16));
      // Index still says 2 MiB + 5: length mismatch.
      expect(
        decryptParts(fk, [cut], data.length, objectId: h.objectId),
        throwsA(isA<IntegrityException>()),
      );
      // Index lied too (size 2 MiB): segment 1 is not marked final.
      expect(
        decryptParts(fk, [cut], 2 * mib, objectId: h.objectId),
        throwsA(isA<AuthenticationException>()),
      );
    });
  });

  group('CRYPTO-5.2-a parts', () {
    test('layout of a multi-part object', () {
      final total = 1984 * mib + 1;
      final l = ObjectLayout(total);
      expect(l.chunkCount, 1985);
      expect(l.partCount, 2);
      expect(l.chunksInPart(0), 1984);
      expect(l.chunksInPart(1), 1);
      expect(l.partOfChunk(1983), 0);
      expect(l.partOfChunk(1984), 1);
      expect(l.chunkOffsetInPart(1984), 96);
      expect(l.partLength(0), 96 + 1984 * (mib + 16));
      expect(l.partLength(0), 2080406624); // CRYPTO_SPEC.md 5.2
      expect(l.partLength(0), lessThan(ObjectFormat.telegramFileLimit));
      expect(l.partLength(1), 96 + 1 + 16);
      final back = ObjectLayout.fromParts(2, l.partLength(1));
      expect(back.totalLength, total);
      expect(ObjectLayout(1984 * mib).partCount, 1);
      expect(ObjectLayout(3 * 1984 * mib).partCount, 3);
    });

    test('first_chunk_index must be part_index × 1984', () async {
      final (h, parts) = await encryptToParts(fk, patternBytes(10));
      final ph = PartHeader(
        object: h,
        partIndex: 1,
        partCount: 2,
        firstChunkIndex: 1983,
      ).encode();
      expect(
        () => PartHeader.decode(ph),
        throwsA(isA<MalformedDataException>()),
      );
      expect(parts, hasLength(1));
    });
  });

  group('CRYPTO-5.3-a key commitment', () {
    test('wrong FK is rejected before decryption', () async {
      final (h, parts) = await encryptToParts(fk, patternBytes(100));
      final other = crypto.randomKey();
      addTearDown(other.dispose);
      expect(
        decryptParts(other, parts, 100, objectId: h.objectId),
        throwsA(isA<WrongKeyException>()),
      );
    });

    test(
      'key_commit = BLAKE2b-256(CmK, "mnms_cmt"||object_id||prefix)',
      () async {
        final (h, _) = await encryptToParts(fk, patternBytes(1));
        final cmk = crypto.deriveKey(fk, 'mnms_cmt');
        addTearDown(cmk.dispose);
        final expected = crypto.blake2b(
          Uint8List.fromList([
            ...'mnms_cmt'.codeUnits,
            ...h.objectId,
            ...h.noncePrefix,
          ]),
          key: cmk,
        );
        expect(h.keyCommit, expected);
      },
    );
  });

  group('CRYPTO-5.3-b header checks', () {
    late Uint8List good;
    setUp(() async {
      final (_, parts) = await encryptToParts(fk, patternBytes(10));
      good = Uint8List.fromList(parts[0].sublist(0, 96));
    });

    Uint8List mutate(int offset, int value) =>
        Uint8List.fromList(good)..[offset] = value;

    test('good header parses', () {
      final ph = PartHeader.decode(good);
      expect(ph.partIndex, 0);
      expect(ph.partCount, 1);
      expect(ph.object.type, ObjectType.file);
    });
    test('bad magic', () {
      expect(
        () => PartHeader.decode(mutate(0, 0x41)),
        throwsA(isA<MalformedDataException>()),
      );
    });
    test('newer format version', () {
      expect(
        () => PartHeader.decode(mutate(9, 2)),
        throwsA(isA<NeedsNewerVersionException>()),
      );
    });
    test('unknown object type', () {
      expect(
        () => PartHeader.decode(mutate(10, 9)),
        throwsA(isA<MalformedDataException>()),
      );
      expect(
        () => PartHeader.decode(mutate(10, 0)),
        throwsA(isA<MalformedDataException>()),
      );
    });
    test('reserved flags', () {
      expect(
        () => PartHeader.decode(mutate(11, 2)),
        throwsA(isA<MalformedDataException>()),
      );
    });
    test('chunk size other than 1 MiB', () {
      expect(
        () => PartHeader.decode(mutate(13, 0x20)),
        throwsA(isA<MalformedDataException>()),
      );
    });
    test('part_index >= part_count and part_count 0', () {
      expect(
        () => PartHeader.decode(mutate(83, 1)),
        throwsA(isA<MalformedDataException>()),
      );
      expect(
        () => PartHeader.decode(mutate(87, 0)),
        throwsA(isA<MalformedDataException>()),
      );
    });
    test('header shorter than 96 bytes', () {
      expect(
        () => PartHeader.decode(Uint8List.sublistView(good, 0, 95)),
        throwsA(isA<MalformedDataException>()),
      );
    });
  });

  group('CRYPTO-5.4-a part file name', () {
    test('lower-case hex object id, decimal part index', () {
      final id = Uint8List.fromList(List.generate(16, (i) => 0xa0 + i));
      expect(partFileName(id, 12), 'a0a1a2a3a4a5a6a7a8a9aaabacadaeaf.12.mnm');
    });
  });

  group('CRYPTO-5.6 padding', () {
    test('CRYPTO-5.6-a padme values', () {
      expect(padme(0), 0);
      expect(padme(1), 1);
      expect(padme(8), 8);
      expect(padme(9), 10);
      expect(padme(100), 104);
      expect(padme(1000), 1024);
      expect(padme(1048577), 1081344);
      expect(paddedTotalLength(0), 8);
      // Overhead never exceeds ~12%.
      for (var n = 2; n < 1 << 22; n = n * 3 ~/ 2 + 1) {
        expect(padme(n), greaterThanOrEqualTo(n));
        expect(padme(n), lessThanOrEqualTo((n * 1.125).ceil() + 1));
      }
      // Above 1 MiB results are multiples of 32 KiB.
      expect(padme(5 * mib + 12345) % 32768, 0);
    });

    for (final n in [0, 1, 7, 8, 1000, mib - 8, mib - 3, mib, mib + 1]) {
      test('CRYPTO-5.6-a padded round trip of $n bytes', () async {
        final data = patternBytes(n);
        final (h, parts) = await encryptToParts(fk, data, padded: true);
        expect(h.padded, isTrue);
        final total = paddedTotalLength(n);
        expect(
          parts[0].length,
          96 + total + 16 * ObjectLayout(total).chunkCount,
        );
        expect(await decryptParts(fk, parts, n), data);
      });
    }

    test(
      'CRYPTO-5.6-b split tail: final segment shorter than 8 bytes',
      () async {
        final data = patternBytes(mib - 20);
        final total = mib + 3; // tail = 5 bytes in segment 0 + 3 in segment 1
        final (_, parts) = await encryptToParts(
          fk,
          data,
          padded: true,
          totalLengthOverride: total,
        );
        expect(ObjectLayout(total).chunkLength(1), 3);
        final r = await ObjectReader.open(
          crypto: crypto,
          fk: fk,
          source: MemoryPartSource(parts),
          dataLength: data.length,
          partCount: 1,
        );
        addTearDown(r.close);
        expect(r.layout.totalLength, total);
        await r.verifyTail();
        expect(await readAllOf(r), data);
      },
    );

    test(
      'CRYPTO-5.6-c tail differing from the index size is an error',
      () async {
        final data = patternBytes(500);
        final (_, parts) = await encryptToParts(fk, data, padded: true);
        final r = await ObjectReader.open(
          crypto: crypto,
          fk: fk,
          source: MemoryPartSource(parts),
          dataLength: 499,
          partCount: 1,
        );
        addTearDown(r.close);
        expect(r.verifyTail(), throwsA(isA<IntegrityException>()));
        expect(readAllOf(r), throwsA(isA<IntegrityException>()));
      },
    );

    test('CRYPTO-5.6-c non-zero padding is an integrity error', () async {
      // Index claims fewer bytes than the data: the extra data looks like
      // non-zero padding.
      final data = patternBytes(500);
      final (_, parts) = await encryptToParts(fk, data, padded: true);
      final r = await ObjectReader.open(
        crypto: crypto,
        fk: fk,
        source: MemoryPartSource(parts),
        dataLength: 400,
        partCount: 1,
      );
      addTearDown(r.close);
      expect(readAllOf(r), throwsA(isA<IntegrityException>()));
    });

    test(
      'CRYPTO-5.6-d padded flag is in the header (and so in the AD)',
      () async {
        final (h, _) = await encryptToParts(fk, patternBytes(5), padded: true);
        expect(h.encode()[11] & 1, 1);
      },
    );

    test('CRYPTO-5.6-e every non-file type is always padded', () {
      final enc = ObjectEncryptor(crypto);
      for (final t in ObjectType.values) {
        final h = enc.newHeader(fk: fk, type: t, padded: false);
        expect(h.padded, t != ObjectType.file, reason: t.name);
      }
    });
  });

  group('CRYPTO-5.7-b container objects', () {
    test('type 7 is written padded and read back', () async {
      final h = ObjectEncryptor(crypto)
          .newHeader(fk: fk, type: ObjectType.container, padded: false);
      expect(h.padded, isTrue);
      expect(
        PartHeader.decode(
          PartHeader(
            object: h,
            partIndex: 0,
            partCount: 1,
            firstChunkIndex: 0,
          ).encode(),
        ).object.type,
        ObjectType.container,
      );
    });
    test('a container over 128 MiB is never written', () {
      final enc = ObjectEncryptor(crypto);
      final h = enc.newHeader(fk: fk, type: ObjectType.container, padded: true);
      expect(
        () => enc
            .encrypt(
              fk: fk,
              header: h,
              dataLength: ObjectFormat.maxContainerSize + 1,
              data: const Stream.empty(),
            )
            .drain<void>(),
        throwsA(isA<CryptoUsageError>()),
      );
    });
  });

  group('random access', () {
    test('readChunk and readRange read any segment on its own', () async {
      final data = patternBytes(3 * mib + 1234, 9);
      final (_, parts) = await encryptToParts(fk, data);
      final r = await ObjectReader.open(
        crypto: crypto,
        fk: fk,
        source: MemoryPartSource(parts),
        dataLength: data.length,
        partCount: 1,
      );
      addTearDown(r.close);
      expect(
        await r.readChunk(2),
        Uint8List.sublistView(data, 2 * mib, 3 * mib),
      );
      for (final (from, to) in [
        (0, 0),
        (0, 1),
        (mib - 5, mib + 5),
        (2 * mib + 7, 3 * mib + 1234),
        (5, 3 * mib + 1),
      ]) {
        final b = BytesBuilder();
        await for (final c in r.readRange(from, to)) {
          b.add(c);
        }
        expect(b.takeBytes(), Uint8List.sublistView(data, from, to));
      }
      expect(
        () => r.readRange(0, data.length + 1),
        throwsA(isA<CryptoUsageError>()),
      );
    });

    test('padded object: range reads only return data', () async {
      final data = patternBytes(70000);
      final (_, parts) = await encryptToParts(fk, data, padded: true);
      final r = await ObjectReader.open(
        crypto: crypto,
        fk: fk,
        source: MemoryPartSource(parts),
        dataLength: data.length,
        partCount: 1,
      );
      addTearDown(r.close);
      final b = BytesBuilder();
      await for (final c in r.readRange(69990, 70000)) {
        b.add(c);
      }
      expect(b.takeBytes(), Uint8List.sublistView(data, 69990));
    });
  });

  group('CRYPTO-4.5-c re-encryption', () {
    test('new FK, object_id and nonce_prefix; same plaintext', () async {
      final data = patternBytes(mib + 99);
      final (h, parts) = await encryptToParts(fk, data, padded: true);
      final r = await ObjectReader.open(
        crypto: crypto,
        fk: fk,
        source: MemoryPartSource(parts),
        dataLength: data.length,
        partCount: 1,
      );
      addTearDown(r.close);
      final re = reencryptObject(crypto, r);
      addTearDown(re.fk.dispose);
      expect(re.header.objectId, isNot(h.objectId));
      expect(re.header.noncePrefix, isNot(h.noncePrefix));
      expect(re.fk.extractBytes(), isNot(fk.extractBytes()));
      expect(re.header.padded, isTrue);
      final newParts = <BytesBuilder>[];
      await for (final p in re.parts) {
        while (newParts.length <= p.partIndex) {
          newParts.add(BytesBuilder());
        }
        newParts[p.partIndex].add(p.bytes);
      }
      final np = [for (final b in newParts) b.takeBytes()];
      expect(await decryptParts(re.fk, np, data.length), data);
      // The old FK opens nothing of the new object.
      expect(
        decryptParts(fk, np, data.length),
        throwsA(isA<WrongKeyException>()),
      );
    });
  });
}
