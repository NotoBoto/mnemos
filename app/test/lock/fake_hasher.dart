import 'dart:typed_data';

import 'package:mnemos/src/lock/app_lock.dart';

/// Not a hash: tests need a fast, deterministic stand-in.
final class FakeHasher implements LockHasher {
  int calls = 0;
  @override
  Future<Uint8List> hash(Uint8List secret, Uint8List salt) async {
    calls++;
    // FNV-1a spread over 32 bytes: deterministic, not the secret itself.
    var h = 0x811c9dc5;
    final out = Uint8List(32);
    for (var i = 0; i < 32; i++) {
      for (final b in [...salt, ...secret, i]) {
        h = ((h ^ b) * 0x01000193) & 0xffffffff;
      }
      out[i] = h & 0xff;
    }
    return out;
  }
}
