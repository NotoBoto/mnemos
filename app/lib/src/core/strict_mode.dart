// The strict mode of a profile (requirements 8.5; CRYPTO_SPEC.md 10;
// INVARIANTS.md #7): the profile's master key is never stored on the
// device. The storage password opens the profile (its keys.bin is read from
// the channel); while the app is locked the profile is closed, its key
// wiped and its background work stopped.

import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../first_run/first_run_providers.dart';
import 'core_providers.dart';
import 'profile_opener.dart';
import 'profiles.dart';
import 'sessions.dart';

/// Storage passwords entered on the unlock screen, taken once by the next
/// opening (and wiped there).
final strictPasswordsProvider = Provider<Map<String, Uint8List>>((ref) {
  final m = <String, Uint8List>{};
  ref.onDispose(() {
    for (final p in m.values) {
      p.fillRange(0, p.length, 0);
    }
    m.clear();
  });
  return m;
});

/// Opens the locked strict profile [id] with [password]: the start-up path
/// opens it (one way for every opening). False: a wrong password; other
/// failures (no network) throw.
Future<bool> unlockStrictProfile(
  WidgetRef ref,
  String id,
  Uint8List password,
) async {
  final pending = ref.read(strictPasswordsProvider);
  final old = pending.remove(id);
  old?.fillRange(0, old.length, 0);
  pending[id] = password;
  ref.invalidate(startupProvider);
  try {
    await ref.read(startupProvider.future);
    return true;
  } on ProfileLocked {
    return false;
  } finally {
    final left = pending.remove(id);
    left?.fillRange(0, left.length, 0);
  }
}

/// Closes the open strict profiles: their keys are wiped, their work
/// stops until the password is entered again.
Future<bool> closeStrictProfiles(
  ProfileSessions sessions,
  ProfileList list,
) async {
  var closed = false;
  for (final o in sessions.open.toList()) {
    if (list.byId(o.record.id)?.strict ?? o.record.strict) {
      await sessions.closeProfile(o.record.id);
      closed = true;
    }
  }
  return closed;
}

/// Turns the strict mode of the open profile [id] on: the record first,
/// then the stored MK is deleted (a crash between leaves a strict record
/// with a stored key: deleted at the next switch-on, never the other way
/// round, which would lose the key of a non-strict profile).
Future<void> enableStrict(WidgetRef ref, ProfileRecord r) async {
  await ref.read(profilesProvider.notifier).put(r.copyWith(strict: true));
  final keys = await ref.read(profileKeysProvider.future);
  await keys.deleteMasters(r.id);
}

/// Turns it off: the open profile's keys are stored first, then the
/// record changes.
Future<void> disableStrict(WidgetRef ref, ProfileRecord r) async {
  final sessions = await ref.read(sessionsProvider.future);
  final open = sessions[r.id];
  if (open == null) throw StateError('the profile is not open');
  final keys = await ref.read(profileKeysProvider.future);
  await keys.saveMasters(r.id, open.profile.engine.keys, strict: false);
  await ref.read(profilesProvider.notifier).put(r.copyWith(strict: false));
}
