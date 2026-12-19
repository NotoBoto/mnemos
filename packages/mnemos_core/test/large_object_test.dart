/// Large objects: a real two-part object (> 1984 MiB, written to temporary
/// files) and the 100 MiB speed measurement of plan/STAGE_02.md.
@Tags(['large'])
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import 'support/crypto_env.dart';

const mib = 1048576;

/// Part files on disk.
final class FilePartSource implements PartSource {
  FilePartSource(this.files);

  final List<File> files;
  final Map<int, RandomAccessFile> _open = {};

  @override
  Future<int> partLength(int partIndex) => files[partIndex].length();

  @override
  Future<Uint8List> read(int partIndex, int offset, int length) async {
    final f = _open[partIndex] ??= await files[partIndex].open();
    await f.setPosition(offset);
    final b = await f.read(length);
    if (b.length != length) {
      throw const MalformedDataException('part is shorter than expected');
    }
    return b;
  }

  Future<void> close() async {
    for (final f in _open.values) {
      await f.close();
    }
  }
}

/// Reports part 0 one segment shorter: a non-last part with fewer than
/// 1984 segments (CRYPTO-5.2-a).
final class _ShortFirstPart implements PartSource {
  _ShortFirstPart(this.inner);

  final PartSource inner;

  @override
  Future<int> partLength(int partIndex) async =>
      await inner.partLength(partIndex) - (partIndex == 0 ? mib + 16 : 0);

  @override
  Future<Uint8List> read(int partIndex, int offset, int length) =>
      inner.read(partIndex, offset, length);
}

/// Data of [length] bytes generated block by block: byte i = (i >> 20) ^ i.
Stream<List<int>> bigData(int length) async* {
  const block = 4 * mib;
  for (var o = 0; o < length; o += block) {
    final n = o + block <= length ? block : length - o;
    final b = Uint8List(n);
    for (var i = 0; i < n; i++) {
      final x = o + i;
      b[i] = ((x >> 20) ^ x) & 0xff;
    }
    yield b;
  }
}

int bigByte(int x) => ((x >> 20) ^ x) & 0xff;

void main() {
  setUpAll(initCrypto);

  test('CRYPTO-5.2-a two-part object on disk: layout, range across parts, '
      'part swap attack', () async {
    final tmp = await Directory.systemTemp.createTemp('mnemos_large_');
    addTearDown(() => tmp.delete(recursive: true));
    final fk = crypto.randomKey();
    addTearDown(fk.dispose);
    const length = 1984 * mib + 300;
    final enc = ObjectEncryptor(crypto);
    final header = enc.newHeader(fk: fk, type: ObjectType.file, padded: false);
    final files = [File('${tmp.path}/0.mnm'), File('${tmp.path}/1.mnm')];
    final sinks = [for (final f in files) f.openWrite()];
    await for (final p in enc.encrypt(
      fk: fk,
      header: header,
      dataLength: length,
      data: bigData(length),
    )) {
      sinks[p.partIndex].add(p.bytes);
    }
    for (final s in sinks) {
      await s.close();
    }
    final layout = ObjectLayout(length);
    expect(await files[0].length(), layout.partLength(0));
    expect(await files[1].length(), 96 + 300 + 16);
    final source = FilePartSource(files);
    addTearDown(source.close);
    final h1 = PartHeader.decode(await source.read(1, 0, 96));
    expect(h1.partIndex, 1);
    expect(h1.partCount, 2);
    expect(h1.firstChunkIndex, 1984);

    final r = await ObjectReader.open(
      crypto: crypto,
      fk: fk,
      source: source,
      dataLength: length,
      partCount: 2,
      expectedObjectId: header.objectId,
    );
    addTearDown(r.close);
    final from = 1984 * mib - 10;
    final got = BytesBuilder();
    await for (final c in r.readRange(from, length)) {
      got.add(c);
    }
    final bytes = got.takeBytes();
    expect(bytes.length, 310);
    for (var i = 0; i < bytes.length; i++) {
      expect(bytes[i], bigByte(from + i));
    }
    expect((await r.readChunk(0)).sublist(0, 4), [0, 1, 2, 3]);

    // Attack: drop the last part and claim a one-part object of 1984 MiB.
    final single = FilePartSource([files[0]]);
    addTearDown(single.close);
    final r2 = await ObjectReader.open(
      crypto: crypto,
      fk: fk,
      source: single,
      dataLength: 1984 * mib,
      partCount: 1,
    ).then<Object>((x) => x, onError: (Object e) => e);
    // part_count in the header says 2: rejected before any decryption.
    expect(r2, isA<MalformedDataException>());

    // Attack: part 1 of another object with the same FK.
    final other = enc.newHeader(fk: fk, type: ObjectType.file, padded: false);
    final otherPart = File('${tmp.path}/other1.mnm');
    final os = otherPart.openWrite();
    await for (final p in enc.encrypt(
      fk: fk,
      header: other,
      dataLength: length,
      data: bigData(length),
    )) {
      if (p.partIndex == 1) os.add(p.bytes);
    }
    await os.close();
    final mixed = FilePartSource([files[0], otherPart]);
    addTearDown(mixed.close);
    final r3 = await ObjectReader.open(
      crypto: crypto,
      fk: fk,
      source: mixed,
      dataLength: length,
      partCount: 2,
    );
    addTearDown(r3.close);
    expect(r3.readChunk(1984), throwsA(isA<MalformedDataException>()));

    // Attack: a non-last part with fewer than 1984 segments (CRYPTO-5.2-a).
    // Part 0 is checked in full when the reader opens.
    await expectLater(
      ObjectReader.open(
        crypto: crypto,
        fk: fk,
        source: _ShortFirstPart(source),
        dataLength: length,
        partCount: 2,
      ),
      throwsA(isA<MalformedDataException>()),
    );
  }, timeout: const Timeout(Duration(minutes: 20)));

  test('speed: encrypt and decrypt 100 MiB', () async {
    final fk = crypto.randomKey();
    addTearDown(fk.dispose);
    const length = 100 * mib;
    final enc = ObjectEncryptor(crypto);
    final header = enc.newHeader(fk: fk, type: ObjectType.file, padded: false);
    final parts = BytesBuilder(copy: false);
    final data = Uint8List(length);
    final sw = Stopwatch()..start();
    await for (final p in enc.encrypt(
      fk: fk,
      header: header,
      dataLength: length,
      data: Stream.value(data),
    )) {
      parts.add(p.bytes);
    }
    final encMs = sw.elapsedMilliseconds;
    final part = parts.takeBytes();
    sw.reset();
    final r = await ObjectReader.open(
      crypto: crypto,
      fk: fk,
      source: MemoryPartSource([part]),
      dataLength: length,
      partCount: 1,
    );
    var n = 0;
    await for (final c in r.readAll()) {
      n += c.length;
    }
    r.close();
    final decMs = sw.elapsedMilliseconds;
    expect(n, length);
    final encRate = 100 * 1000 / (encMs == 0 ? 1 : encMs);
    final decRate = 100 * 1000 / (decMs == 0 ? 1 : decMs);
    // Recorded in plan/JOURNAL.md; printed for CI logs.
    // ignore: avoid_print
    print(
      '100 MiB: encrypt $encMs ms (${encRate.toStringAsFixed(0)} MiB/s), '
      'decrypt $decMs ms (${decRate.toStringAsFixed(0)} MiB/s)',
    );
  }, timeout: const Timeout(Duration(minutes: 5)));
}
