// The strict mode of a profile (requirements 8.5; CRYPTO_SPEC.md 10;
// INVARIANTS.md #7): the profile's master key is never stored on the
// device. The storage password opens the profile (its keys.bin is read from
// the channel); while the app is locked the profile is closed, its key
// wiped and its background work stopped.

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../first_run/first_run_providers.dart';
import 'core_providers.dart';
import 'profile_opener.dart';
import 'profiles.dart';
import 'sessions.dart';

/// Storage passwords or recovery keys entered on the unlock screen, taken
/// once by the next opening (and wiped there).
final strictSecretsProvider = Provider<Map<String, StrictSecret>>((ref) {
  final m = <String, StrictSecret>{};
  ref.onDispose(() {
    for (final s in m.values) {
      s.wipe();
    }
    m.clear();
  });
  return m;
});

/// Opens the locked strict profile [id] with [secret] (wiped on every
/// path): the start-up path opens it (one way for every opening). False:
/// a wrong secret. Throws [ProfileLocked] with a cause (no network…) or
/// `byAppLock`: not a wrong try, not counted.
Future<bool> unlockStrictProfile(
  WidgetRef ref,
  String id,
  StrictSecret secret,
) async {
  final pending = ref.read(strictSecretsProvider);
  pending.remove(id)?.wipe();
  pending[id] = secret;
  ref.invalidate(startupProvider);
  try {
    await ref.read(startupProvider.future);
    return true;
  } on ProfileLocked catch (e) {
    if (e.wrong) return false;
    rethrow;
  } finally {
    pending.remove(id)?.wipe();
    secret.wipe();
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

/// Turns the strict mode of the open profile [r] on: the record first,
/// then the stored MK is deleted. A crash between leaves a strict record
/// with a stored key: the opener deletes it at the next opening of a
/// strict profile (never the other way round, which would lose the key of
/// a non-strict profile).
Future<void> enableStrict(WidgetRef ref, ProfileRecord r) async {
  final profiles = ref.read(profilesProvider.notifier);
  // As it is now: a rename meanwhile is kept (review of 4d-3).
  final now = (await profiles.latest()).byId(r.id) ?? r;
  await profiles.put(now.copyWith(strict: true));
  final keys = await ref.read(profileKeysProvider.future);
  await keys.deleteMasters(r.id);
}

/// Turns it off: the open profile's keys (every version) are stored
/// first, then the record changes. A crash between: the opener deletes
/// them again, the profile stays strict.
Future<void> disableStrict(WidgetRef ref, ProfileRecord r) async {
  final sessions = await ref.read(sessionsProvider.future);
  final open = sessions[r.id];
  if (open == null) throw StateError('the profile is not open');
  final keys = await ref.read(profileKeysProvider.future);
  await keys.saveMasters(r.id, open.profile.engine.keys, strict: false);
  final profiles = ref.read(profilesProvider.notifier);
  final now = (await profiles.latest()).byId(r.id) ?? r;
  await profiles.put(now.copyWith(strict: false));
}
