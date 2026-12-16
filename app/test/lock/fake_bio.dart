// A biometric key for tests: «encrypts» by XOR with a key it keeps, like
// the Keystore key that only a finger opens.
import 'dart:async';
import 'dart:typed_data';

import 'package:mnemos/src/lock/biometric.dart';

final class FakeBio implements BiometricBackend {
  BioStatus state = BioStatus.ready;

  /// The next prompt fails so; null: the finger is accepted.
  BioFailureKind? next;

  /// The key; null after [forget] or a new fingerprint.
  Uint8List? key;
  int prompts = 0;

  /// While set, a prompt waits on it (a prompt the system never answers).
  Completer<void>? hold;
  int forgotten = 0;

  @override
  Future<BioStatus> status() async => state;

  Uint8List _xor(Uint8List a, Uint8List k) =>
      Uint8List.fromList([for (var i = 0; i < a.length; i++) a[i] ^ k[i]]);

  BioFailure? _answer() {
    prompts++;
    final n = next;
    next = null;
    return n == null ? null : BioFailure(n);
  }

  @override
  Future<({Uint8List iv, Uint8List ct})> enroll(
    Uint8List secret,
    BioTexts texts,
  ) async {
    final k = key = Uint8List.fromList(
      List.generate(secret.length, (i) => 0x5a ^ i),
    );
    final f = _answer();
    if (f != null) throw f;
    // Read-only, as bytes from the platform channel are.
    return (
      iv: Uint8List(12).asUnmodifiableView(),
      ct: _xor(secret, k).asUnmodifiableView(),
    );
  }

  @override
  Future<Uint8List> open(Uint8List iv, Uint8List ct, BioTexts texts) async {
    final k = key;
    if (k == null) throw const BioFailure(BioFailureKind.invalidated);
    await hold?.future;
    final f = _answer();
    if (f != null) throw f;
    // Read-only, as bytes from the platform channel are (the phone run of
    // 16.12.2026 failed on zeroing them).
    return _xor(ct, k).asUnmodifiableView();
  }

  @override
  Future<void> forget() async {
    forgotten++;
    key = null;
  }
}
