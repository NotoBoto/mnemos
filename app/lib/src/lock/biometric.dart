// Biometrics for the app lock, Android only (CRYPTO_SPEC.md 10; decision of
// the user 16.12.2026): a Keystore key that only strong biometrics opens
// encrypts a random «bio secret»; the lock keeps its hash. The native side
// is `BiometricLock.kt`.

import 'package:flutter/services.dart';

/// Whether biometrics may be turned on here.
enum BioStatus {
  /// Strong biometrics (class 3) is enrolled.
  ready,

  /// The device can, but no fingerprint or face is enrolled.
  none,

  /// No strong biometrics on this device (or Android before 10).
  unsupported,
}

enum BioFailureKind {
  /// «Отмена», the PIN button, or the prompt closed: go to the PIN.
  cancel,

  /// Too many tries; the system has locked the sensor for a while.
  lockout,

  /// A new fingerprint or face in the system: the key is gone; biometrics
  /// is turned off until it is set up again with the PIN.
  invalidated,

  /// The sensor cannot be used now.
  unavailable,

  /// The app was not in front: no prompt was shown (ask again on resume).
  notNow,

  failed,
}

final class BioFailure implements Exception {
  const BioFailure(this.kind);
  final BioFailureKind kind;
  @override
  String toString() => 'BioFailure(${kind.name})';
}

/// What the prompt says.
typedef BioTexts = ({String title, String cancel});

abstract interface class BiometricBackend {
  Future<BioStatus> status();

  /// Shows the prompt; encrypts [secret] with the biometric key (a new one).
  /// Throws [BioFailure].
  Future<({Uint8List iv, Uint8List ct})> enroll(
    Uint8List secret,
    BioTexts texts,
  );

  /// Shows the prompt; decrypts the bio secret. Throws [BioFailure].
  Future<Uint8List> open(Uint8List iv, Uint8List ct, BioTexts texts);

  /// Deletes the Keystore key.
  Future<void> forget();
}

/// The platform channel of `BiometricLock.kt`.
final class ChannelBiometric implements BiometricBackend {
  const ChannelBiometric();

  static const channel = MethodChannel('io.github.notoboto.mnemos/biometric');

  static BioFailure _failure(PlatformException e) =>
      BioFailure(switch (e.code) {
        'cancel' => BioFailureKind.cancel,
        'lockout' => BioFailureKind.lockout,
        'invalidated' => BioFailureKind.invalidated,
        'unavailable' => BioFailureKind.unavailable,
        'notnow' => BioFailureKind.notNow,
        _ => BioFailureKind.failed,
      });

  @override
  Future<BioStatus> status() async {
    try {
      return switch (await channel.invokeMethod<String>('status')) {
        'ready' => BioStatus.ready,
        'none' => BioStatus.none,
        _ => BioStatus.unsupported,
      };
    } on PlatformException {
      return BioStatus.unsupported;
    } on MissingPluginException {
      return BioStatus.unsupported;
    }
  }

  @override
  Future<({Uint8List iv, Uint8List ct})> enroll(
    Uint8List secret,
    BioTexts texts,
  ) async {
    try {
      final r = await channel.invokeMapMethod<String, Object?>('enroll', {
        'secret': secret,
        'title': texts.title,
        'cancel': texts.cancel,
      });
      final iv = r?['iv'];
      final ct = r?['ct'];
      if (iv is! Uint8List || ct is! Uint8List) {
        throw const BioFailure(BioFailureKind.failed);
      }
      return (iv: Uint8List.fromList(iv), ct: Uint8List.fromList(ct));
    } on PlatformException catch (e) {
      throw _failure(e);
    }
  }

  @override
  Future<Uint8List> open(Uint8List iv, Uint8List ct, BioTexts texts) async {
    try {
      final r = await channel.invokeMethod<Uint8List>('open', {
        'iv': iv,
        'ct': ct,
        'title': texts.title,
        'cancel': texts.cancel,
      });
      if (r == null) throw const BioFailure(BioFailureKind.failed);
      // Bytes from the channel are read-only: a copy, so that the lock can
      // zero it (found on the phone 16.12.2026: UnsupportedError).
      return Uint8List.fromList(r);
    } on PlatformException catch (e) {
      throw _failure(e);
    }
  }

  @override
  Future<void> forget() async {
    try {
      await channel.invokeMethod<void>('forget');
    } on PlatformException {
      // Nothing to delete.
    } on MissingPluginException {
      // Not Android.
    }
  }
}
