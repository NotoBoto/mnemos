// CRYPTO-5.3-c (review B2, H2): parts are checked against part_hash as soon
// as each is read whole; a resumed download reads again only the start of
// the part it resumes in, never the parts verified before.
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';

/// Counts the bytes read from each part.
final class CountingParts implements PartSource {
  CountingParts(List<Uint8List> parts) : _inner = MemoryPartSource(parts);
  final MemoryPartSource _inner;
  final Map<int, int> read_ = {};
  @override
  Future<int> partLength(int partIndex) => _inner.partLength(partIndex);
  @override
  Future<Uint8List> read(int partIndex, int offset, int length) {
    read_[partIndex] = (read_[partIndex] ?? 0) + length;
    return _inner.read(partIndex, offset, length);
  }
}

void main() {
  setUpAll(initCrypto);

  final parts = [for (var i = 0; i < 3; i++) patternBytes(5000 + i, i + 1)];
  List<Uint8List> hashes() => [for (final p in parts) partHash(crypto, p)];

  HashedPartSource source(
    PartSource inner,
    Set<int> verified,
    List<int> order,
    List<int> refills, {
    List<Uint8List>? h,
  }) => HashedPartSource(
    crypto,
    inner,
    h ?? hashes(),
    3,
    verified: verified,
    onVerified: order.add,
    onRefill: refills.add,
  );

  Future<void> readAll(HashedPartSource s, int p, int from) async {
    final len = await s.partLength(p);
    for (var o = from; o < len; o += 1000) {
      await s.read(p, o, len - o < 1000 ? len - o : 1000);
    }
  }

  test('each part is verified when read whole; nothing read twice', () async {
    final inner = CountingParts(parts);
    final order = <int>[], refills = <int>[];
    final s = source(inner, {}, order, refills);
    for (var p = 0; p < 3; p++) {
      await readAll(s, p, 0);
      expect(order, [for (var i = 0; i <= p; i++) i]);
    }
    await s.verifyAll();
    expect(refills, isEmpty);
    expect(inner.read_, {0: 5000, 1: 5001, 2: 5002});
  });

  test('a resumed download reads again only the start of its part', () async {
    final inner = CountingParts(parts);
    final order = <int>[], refills = <int>[];
    // Part 0 was verified in the earlier run; it resumes at 3000 in part 1.
    final s = source(inner, {0}, order, refills);
    await readAll(s, 1, 3000);
    await readAll(s, 2, 0);
    await s.verifyAll();
    expect(order, [1, 2]);
    expect(refills.fold<int>(0, (a, b) => a + b), 3000);
    expect(inner.read_, {1: 5001, 2: 5002}, reason: 'part 0 not read again');
  });

  test('ATTACK a twin part fails as soon as it is read whole', () async {
    final h = hashes()..[1] = partHash(crypto, patternBytes(5001, 9));
    final order = <int>[];
    final s = source(MemoryPartSource(parts), {}, order, [], h: h);
    await readAll(s, 0, 0);
    await expectLater(readAll(s, 1, 0), throwsA(isA<IntegrityException>()));
    expect(order, [0]);
  });
}
