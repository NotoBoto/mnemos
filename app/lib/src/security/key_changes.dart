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

  /// No storage password yet (CRYPTO-4.1-f): «Защитить», no gate. Null:
  /// not known yet, taken as «no password» (review of PR 64, Б1).
  bool? get passwordUnset;

  /// The recovery key was never shown (CRYPTO-4.2-e).
  bool get recoveryKeyUnseen;

  /// CRYPTO-4.4-a (М2): the new `keys.bin` of a change here cannot be
  /// confirmed and is no longer republished; the keys banner says so.
  bool get keysCopyStuck;

  /// SYNC-13-b: what is wrong with the storage channel now; while any of
  /// these holds writes, a change sends nothing (review A of PR 106, 2).
  List<ChannelProblem> get channelProblems;

  Future<KeysUpdateResult> changePassword(Uint8List password);

  /// The new key is shown once; the caller disposes it. [beforeSend] is
  /// called right before the new `keys.bin` is sent (nothing went out
  /// when it was not).
  Future<(KeysUpdateResult, RecoveryKey)> newRecoveryKey({
    void Function()? beforeSend,
  });

  Future<RotationResult> rotate(Uint8List password);

  /// The current key version of the storage (CRYPTO-4.5).
  int get keyVersion;

  /// The version of the last rotation this device won, or null.
  int? get wonRotation;

  /// A rotation of this device not decided yet.
  bool get rotationPending;

  /// Re-encrypts up to [limit] objects; returns how many were done.
  Future<int> reencrypt({int limit});

  RotationStatus rotationStatus();

  /// Whether [password] is the current storage password (the `keys.bin`
  /// announced last). Nothing changes; throws when it cannot be checked.
  Future<bool> checkPassword(Uint8List password);

  /// Whether [words] are the current recovery key, like [checkPassword].
  Future<bool> checkRecoveryKey(List<String> words);
}

/// A new storage password that does not pass [checkPassword], or bytes that
/// are not UTF-8. An [Exception], so [runKeyChange] reports «failed».
final class WeakPasswordException implements Exception {
  const WeakPasswordException();

  @override
  String toString() => 'WeakPasswordException';
}

/// A new storage password (change, «Защитить», rotation) is refused before
/// the core sees it unless it passes the same check as the form
/// (`PasswordPair`): the core takes any bytes. The text is read as the core
/// reads it ([passwordFromUtf8]: strict, leading U+FEFF kept).
void requireStrongPassword(Uint8List password) {
  final String typed;
  try {
    typed = passwordFromUtf8(password);
  } on FormatException {
    throw const WeakPasswordException();
  }
  // CRYPTO-4.1-c, CRYPTO-4.1-d: 12 code points after NFKC, zxcvbn score ≥ 3.
  if (!checkPassword(typed).ok) throw const WeakPasswordException();
}

/// The real profile.
final class ProfileKeyChanges implements KeyChanges {
  ProfileKeyChanges(this.profile, {this.strict = false});
  final Profile profile;

  /// A strict profile (requirements 8.5, CRYPTO-4.5-h): its MK is never
  /// stored, so it never starts a rotation, whose new MK waits in the
  /// profile's database (`rot_mk`, CRYPTO-10-b, INVARIANTS.md #7).
  final bool strict;

  @override
  AccountStatus get accountStatus => profile.accountStatus;

  @override
  bool? get passwordUnset => profile.passwordUnset;

  @override
  bool get recoveryKeyUnseen => profile.recoveryKeyUnseen;

  @override
  bool get keysCopyStuck => profile.keysCopyStuck;

  @override
  List<ChannelProblem> get channelProblems => profile.channelProblems;

  @override
  Future<KeysUpdateResult> changePassword(Uint8List password) async {
    requireStrongPassword(password);
    return profile.changePassword(password);
  }

  @override
  Future<(KeysUpdateResult, RecoveryKey)> newRecoveryKey({
    void Function()? beforeSend,
  }) => profile.newRecoveryKey(beforeSend: beforeSend);

  @override
  Future<RotationResult> rotate(Uint8List password) async {
    // The screen forbids it already; refused here a second time, before
    // the core (stage 3 review, minor 13).
    if (strict) throw StateError('a strict profile does not rotate');
    requireStrongPassword(password);
    return profile.rotate(password);
  }

  @override
  bool get rotationPending => profile.rotationPending;

  @override
  int get keyVersion => profile.engine.keyVersion;

  @override
  int? get wonRotation => profile.wonRotation;

  @override
  Future<int> reencrypt({int limit = 1 << 30}) =>
      profile.reencrypt(limit: limit);

  @override
  RotationStatus rotationStatus() => profile.rotationStatus();

  @override
  Future<bool> checkPassword(Uint8List password) =>
      profile.checkPassword(password);

  @override
  Future<bool> checkRecoveryKey(List<String> words) =>
      profile.checkRecoveryKey(words);

  // The same profile is the same: a rebuild of [keyChangesProvider] does
  // not stop the re-encryption (review).
  @override
  bool operator ==(Object other) =>
      other is ProfileKeyChanges && identical(other.profile, profile);

  @override
  int get hashCode => identityHashCode(profile);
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
  return open == null
      ? null
      : ProfileKeyChanges(open.profile, strict: open.record.strict);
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

  /// SYNC-13-b: the channel does not fit for writes; nothing was sent.
  /// The screen says why with the channel banner's text (review A of PR
  /// 106, 2), not «проверьте связь».
  channelUnfit,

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
  // SYNC-13-b: an unfit channel holds every write; not even tried.
  if (keys.channelProblems.any((p) => p.holdsWrites)) {
    return (KeyChangeOutcome.channelUnfit, null);
  }
  try {
    return (KeyChangeOutcome.done, await change());
  } on AccountProblem {
    return (KeyChangeOutcome.restricted, null);
  } on ChannelUnfit {
    // Turned unfit while the change ran.
    return (KeyChangeOutcome.channelUnfit, null);
  } on Exception {
    return (KeyChangeOutcome.failed, null);
  } on StateError {
    // The core refuses (writes held, a rotation being decided).
    return (KeyChangeOutcome.failed, null);
  }
}
