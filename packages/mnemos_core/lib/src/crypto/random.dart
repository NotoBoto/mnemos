/// Source of random bytes for keys, salts, nonces and ids.
///
/// Production code always uses [SodiumRandom] (`randombytes_buf`,
/// CRYPTO-2-a). [DeterministicRandom] exists only to generate and check test
/// vectors (`tools/gen_vectors`), where every "random" value must be fixed.
library;

import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';

abstract interface class RandomSource {
  Uint8List bytes(int length);

  /// Uniform integer in `[0, upperBound)`, `upperBound` ≤ 2^32.
  int uniform(int upperBound);
}

final class SodiumRandom implements RandomSource {
  SodiumRandom(this._sodium);

  final SodiumSumo _sodium;

  @override
  Uint8List bytes(int length) => _sodium.randombytes.buf(length);

  @override
  int uniform(int upperBound) => _sodium.randombytes.uniform(upperBound);
}

/// Deterministic stream: byte i of the stream is a fixed function of
/// [seed] and i. NOT random; for test vectors only.
final class DeterministicRandom implements RandomSource {
  DeterministicRandom(this.seed);

  final int seed;
  int _counter = 0;

  @override
  Uint8List bytes(int length) {
    final out = Uint8List(length);
    for (var i = 0; i < length; i++) {
      out[i] = _next() & 0xff;
    }
    return out;
  }

  @override
  int uniform(int upperBound) => _next() % upperBound;

  int _next() {
    // splitmix64-like mixing, truncated to 32 bits.
    var z = (seed * 0x9E3779B1 + (_counter++) * 0x85EBCA77) & 0xffffffff;
    z = ((z ^ (z >> 16)) * 0x7feb352d) & 0xffffffff;
    z = ((z ^ (z >> 15)) * 0x846ca68b) & 0xffffffff;
    return z ^ (z >> 16);
  }
}
