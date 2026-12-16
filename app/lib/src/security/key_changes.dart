// The key changes of a profile behind the security screens (requirements
// 8.5 «Экраны безопасности профиля»; CRYPTO_SPEC.md 4.4, 4.5).
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mnemos_core/mnemos_core.dart';

import '../core/core_providers.dart';

/// What the screens need from an open profile; the app gives the default
/// profile ([keyChangesProvider]), tests give a fake.
abstract interface class KeyChanges {
  /// Not [AccountStatus.ok]: nothing is started (rule 31, SYNC-13-c).
  AccountStatus get accountStatus;

  Future<KeysUpdateResult> changePassword(Uint8List password);

  /// The new key is shown once; the caller disposes it.
  Future<(KeysUpdateResult, RecoveryKey)> newRecoveryKey();

  Future<RotationResult> rotate(Uint8List password);

  /// A rotation of this device not decided yet.
  bool get rotationPending;

  /// Re-encrypts up to [limit] objects; returns how many were done.
  Future<int> reencrypt({int limit});

  RotationStatus rotationStatus();
}

/// The real profile.
final class ProfileKeyChanges implements KeyChanges {
  ProfileKeyChanges(this.profile);
  final Profile profile;

  @override
  AccountStatus get accountStatus => profile.accountStatus;

  @override
  Future<KeysUpdateResult> changePassword(Uint8List password) =>
      profile.changePassword(password);

  @override
  Future<(KeysUpdateResult, RecoveryKey)> newRecoveryKey() =>
      profile.newRecoveryKey();

  @override
  Future<RotationResult> rotate(Uint8List password) => profile.rotate(password);

  @override
  bool get rotationPending => profile.rotationPending;

  @override
  Future<int> reencrypt({int limit = 1 << 30}) =>
      profile.reencrypt(limit: limit);

  @override
  RotationStatus rotationStatus() => profile.rotationStatus();
}

/// The default profile, if it is open.
final keyChangesProvider = Provider<KeyChanges?>((ref) {
  final sessions = ref.watch(sessionsProvider).value;
  final list = ref.watch(profilesProvider).value;
  if (sessions == null || list == null) return null;
  void changed() => ref.invalidateSelf();
  sessions.addListener(changed);
  ref.onDispose(() => sessions.removeListener(changed));
  final id = list.defaultId;
  final open = id == null ? null : sessions[id];
  return open == null ? null : ProfileKeyChanges(open.profile);
});

/// How a key change ended, for the screens.
enum KeyChangeOutcome {
  done,

  /// Telegram restricted the account: nothing changed («ожидание»).
  restricted,

  /// Queued, sent by a later sync; old copies stay («ожидание»).
  offline,

  /// Another device changed it later; that one stands.
  superseded,

  /// The file read back did not open; old copies stay.
  verifyFailed,

  /// Something else (no connection before anything was sent).
  failed,
}

KeyChangeOutcome outcomeOf(KeysUpdateResult r) => switch (r) {
  KeysUpdateResult.done => KeyChangeOutcome.done,
  KeysUpdateResult.pending => KeyChangeOutcome.offline,
  KeysUpdateResult.superseded => KeyChangeOutcome.superseded,
  KeysUpdateResult.verifyFailed => KeyChangeOutcome.verifyFailed,
};

/// Runs [change] unless the account is restricted; an account problem
/// during it is «ожидание», other errors are [KeyChangeOutcome.failed].
Future<(KeyChangeOutcome, T?)> runKeyChange<T>(
  KeyChanges keys,
  Future<T> Function() change,
) async {
  if (keys.accountStatus != AccountStatus.ok) {
    return (KeyChangeOutcome.restricted, null);
  }
  try {
    return (KeyChangeOutcome.done, await change());
  } on AccountProblem {
    return (KeyChangeOutcome.restricted, null);
  } on Object {
    return (KeyChangeOutcome.failed, null);
  }
}
