/// Fuzzing of the parsers of untrusted input (CRYPTO_SPEC.md section 13):
/// `keys.bin`, part header, CBOR and captions, envelopes, journal padding,
/// the directory of a container (CRYPTO-5.7-c).
/// Random and mutated inputs must only ever raise [MnemosCryptoException]
/// (no RangeError, TypeError, StackOverflow, hang or big allocation).
///
/// Seed: `MNEMOS_FUZZ_SEED` (default fixed); iterations: `MNEMOS_FUZZ_N`.
library;

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import 'support/crypto_env.dart';

final int seed =
    int.tryParse(Platform.environment['MNEMOS_FUZZ_SEED'] ?? '') ?? 20261214;
final int iterations =
    int.tryParse(Platform.environment['MNEMOS_FUZZ_N'] ?? '') ?? 3000;

Uint8List mutate(Random rnd, Uint8List input) {
  final b = BytesBuilder()..add(input);
  var data = b.takeBytes();
  final ops = 1 + rnd.nextInt(4);
  for (var i = 0; i < ops; i++) {
    switch (rnd.nextInt(7)) {
      case 0: // bit flip
        if (data.isNotEmpty) {
          data[rnd.nextInt(data.length)] ^= 1 << rnd.nextInt(8);
        }
      case 1: // random byte
        if (data.isNotEmpty) data[rnd.nextInt(data.length)] = rnd.nextInt(256);
      case 2: // truncate
        if (data.isNotEmpty) {
          data = Uint8List.sublistView(data, 0, rnd.nextInt(data.length));
        }
      case 3: // insert
        final at = data.isEmpty ? 0 : rnd.nextInt(data.length + 1);
        data = Uint8List.fromList([
          ...data.sublist(0, at),
          for (var j = 0; j < 1 + rnd.nextInt(8); j++) rnd.nextInt(256),
          ...data.sublist(at),
        ]);
      case 4: // interesting values
        if (data.length >= 4) {
          final at = rnd.nextInt(data.length - 3);
          final v = [0x00, 0xff, 0x7f, 0x80][rnd.nextInt(4)];
          data.fillRange(at, at + 4, v);
        }
      case 5: // duplicate a slice
        if (data.length > 2) {
          final s = rnd.nextInt(data.length - 1);
          final e = s + 1 + rnd.nextInt(data.length - s - 1);
          data = Uint8List.fromList([...data, ...data.sublist(s, e)]);
        }
      default: // swap two bytes
        if (data.length > 1) {
          final x = rnd.nextInt(data.length);
          final y = rnd.nextInt(data.length);
          final t = data[x];
          data[x] = data[y];
          data[y] = t;
        }
    }
  }
  return data;
}

Uint8List randomBytes(Random rnd, int max) => Uint8List.fromList(
  List.generate(rnd.nextInt(max + 1), (_) => rnd.nextInt(256)),
);

/// Runs [parse] on fuzzed inputs; only [MnemosCryptoException] may escape,
/// and no input may hang.
void _fuzzLoop(
  String name,
  List<Uint8List> corpus,
  void Function(Uint8List) parse,
) {
  final rnd = Random(seed ^ name.hashCode);
  for (var i = 0; i < iterations; i++) {
    final input = i % 5 == 0
        ? randomBytes(rnd, 400)
        : mutate(rnd, corpus[rnd.nextInt(corpus.length)]);
    final sw = Stopwatch()..start();
    try {
      parse(input);
    } on MnemosCryptoException {
      // expected
    } catch (e, st) {
      fail('iteration $i: ${e.runtimeType} on input ${hexOf(input)}\n$st');
    }
    expect(sw.elapsedMilliseconds, lessThan(500), reason: 'iteration $i hangs');
  }
}

/// Two tests per parser. The fuzz test itself runs everywhere. The memory
/// check measures the RSS of the whole process, which other test suites
/// running in parallel also move: it is tagged `perf` and CI runs it apart,
/// with `--concurrency=1` (`dart test -t perf --concurrency=1`). In a full
/// local run under load it fails by design, so outside CI it is skipped
/// unless `MNEMOS_PERF=1` (a `dart_test.yaml` exclusion cannot do this: it
/// would also cancel the CI run `-t perf`). GitHub Actions sets `CI`.
final String? _perfSkip =
    Platform.environment.containsKey('CI') ||
        Platform.environment['MNEMOS_PERF'] == '1'
    ? null
    : 'perf: run with MNEMOS_PERF=1 dart test -t perf --concurrency=1';

void fuzz(String name, List<Uint8List> corpus, void Function(Uint8List) parse) {
  test('fuzz $name (seed $seed, $iterations runs)', () {
    _fuzzLoop(name, corpus, parse);
  });
  test(
    'fuzz $name: memory stays bounded',
    () {
      final rssBefore = ProcessInfo.currentRss;
      _fuzzLoop(name, corpus, parse);
      final grown = ProcessInfo.currentRss - rssBefore;
      expect(
        grown,
        lessThan(256 * 1024 * 1024),
        reason: 'memory grew by $grown',
      );
    },
    tags: 'perf',
    skip: _perfSkip,
  );
}

void main() async {
  await initCrypto();

  final s = fastKeys().create(pw('fuzzing password long'));
  final keysBin = s.keysFile.encode();
  final rotated = fastKeys().rotate(
    s.keysFile,
    s.keyRing,
    pw('fuzzing password long'),
  );
  final keysBin2 = rotated.keysFile.encode();

  final fk = crypto.randomKey();
  final (_, parts) = await encryptToParts(fk, patternBytes(300), padded: true);
  final header = Uint8List.fromList(parts[0].sublist(0, 96));

  final caption = Caption(
    partHash: Uint8List.fromList(List.filled(32, 0xab)),
    objectId: Uint8List(16),
    type: ObjectType.file,
    partIndex: 0,
    partCount: 1,
    size: 300,
    mtime: 1,
    mime: 'text/plain',
    fk: Uint8List(32),
    cid: Uint8List(32),
    path: 'Документы/план.txt',
  ).encode();
  final nestedCbor = cborEncode({
    'a': [
      1,
      -2,
      'x',
      Uint8List(3),
      true,
      null,
      {'b': <Object?>[]},
    ],
    5: 1 << 40,
  });

  final codec = EnvelopeCodec(crypto, s.keyRing);
  final storage = Uint8List(16);
  final capText = codec.sealCaption(
    objectId: Uint8List(16),
    partIndex: 0,
    plaintext: caption,
  );
  final jrnText = codec.sealJournal(
    storageId: storage,
    channelEpoch: 0,
    payload: patternBytes(100),
  );
  final capEnv = envelopeFromText('μ1:', capText);
  final jrnEnv = envelopeFromText('μj1:', jrnText);

  fuzz('keys.bin', [keysBin, keysBin2], (b) => KeysFile.parse(b));
  fuzz('part header', [header], (b) => PartHeader.decode(b));
  fuzz('CBOR', [caption, nestedCbor], (b) => cborDecode(b));
  fuzz('caption', [caption], (b) => Caption.decode(b));
  fuzz('caption envelope', [capEnv], (b) {
    codec.openCaption(
      minKeyVersion: 1,
      envelopeToText('μ1:', b),
      objectId: Uint8List(16),
      partIndex: 0,
    );
  });
  fuzz('journal envelope', [jrnEnv], (b) {
    codec.openJournal(
      minKeyVersion: 1,
      envelopeToText('μj1:', b),
      storageId: storage,
      channelEpoch: 0,
    );
  });
  fuzz('journal padding', [
    padJournalPayload(patternBytes(10)),
  ], unpadJournalPayload);
  fuzz(
    'base64url text',
    [Uint8List.fromList(capText.codeUnits.where((c) => c < 128).toList())],
    (b) {
      decodeBase64UrlStrict(String.fromCharCodes(b));
    },
  );
  fuzz(
    'object layout',
    [
      Uint8List.fromList([0, 0, 0, 1, 0, 0, 0, 112]),
    ],
    (b) {
      if (b.length < 8) throw const MalformedDataException('short');
      final d = ByteData.sublistView(b);
      ObjectLayout.fromParts(d.getUint32(0), d.getUint32(4));
    },
  );

  // CRYPTO-5.7-c: the directory and the plaintext of a container.
  final (_, nestedParts) = await encryptToParts(fk, patternBytes(40));
  final nestedId = Uint8List.sublistView(nestedParts[0], 16, 32);
  final box = ContainerPlaintext.assemble(crypto, [
    (
      ContainerItem(
        objectId: Uint8List.fromList(nestedId),
        fk: fk.extractBytes(),
        len: nestedParts[0].length,
        size: 40,
        mtime: 1,
        mime: 'text/plain',
        path: 'a/b.txt',
        cid: Uint8List(32),
      ),
      nestedParts[0],
    ),
  ]);
  fuzz('container plaintext', [box.bytes], ContainerPlaintext.parse);
  fuzz('container directory', [
    box.directory.bytes,
  ], (b) => ContainerDirectory.decode(b, plaintextLength: box.bytes.length));

  test('fuzz object reader (whole part file)', () async {
    final rnd = Random(seed);
    for (var i = 0; i < iterations ~/ 10; i++) {
      final bad = mutate(rnd, parts[0]);
      try {
        final r = await ObjectReader.open(
          crypto: crypto,
          fk: fk,
          source: MemoryPartSource([bad]),
          dataLength: 300,
          partCount: 1,
        );
        try {
          await readAllOf(r);
        } finally {
          r.close();
        }
      } on MnemosCryptoException {
        // expected
      } catch (e, st) {
        fail('iteration $i: ${e.runtimeType}\n$st');
      }
    }
  });

  tearDownAll(() {
    s.keyRing.dispose();
    s.recoveryKey.dispose();
    rotated.recoveryKey.dispose();
    rotated.newMasterKey!.dispose();
    fk.dispose();
  });
}
