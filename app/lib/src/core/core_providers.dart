// Riverpod providers over the core host (docs/ARCHITECTURE.md, section 10):
// one CoreHost per process, the profiles of this device, the open
// sessions. Overridden in tests with memory files and an in-memory vault.

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:sodium/sodium_sumo.dart';

import '../account/account_state.dart';
import '../account/channel_notice.dart';
import '../diag/profile_log.dart';
import '../first_run/first_run_providers.dart'
    show startupProvider, supportDirProvider;
import '../providers.dart';
import '../security/storage_unlock_screen.dart'
    show keysCopyStuckProvider, keysNoticesProvider;
import '../transfer_settings.dart';
import 'key_vault.dart';
import 'profile_keys.dart';
import 'profiles.dart';
import 'sessions.dart';

/// The system key store.
final keyVaultProvider = Provider<KeyVault>((ref) => SecureKeyVault());

/// libsodium, loaded once.
final cryptoProvider = FutureProvider<CryptoPrimitives>(
  (ref) async => CryptoPrimitives(await SodiumSumoInit.init()),
);

final profileKeysProvider = FutureProvider<ProfileKeyStore>(
  (ref) async => ProfileKeyStore(
    ref.watch(keyVaultProvider),
    await ref.watch(cryptoProvider.future),
  ),
);

/// The one core host of the process.
final coreHostProvider = FutureProvider<CoreHost>((ref) async {
  final host = CoreHost(crypto: await ref.watch(cryptoProvider.future));
  ref.onDispose(host.dispose);
  return host;
});

/// Where `profiles.json` lives; overridden in `main` and in tests.
final profilesFileProvider = Provider<ProfilesFile>(
  (ref) => throw UnimplementedError('profilesFileProvider not overridden'),
);

/// The profiles of this device.
class Profiles extends AsyncNotifier<ProfileList> {
  @override
  Future<ProfileList> build() => ref.watch(profilesFileProvider).read();

  /// Changes run one after another, each on the result of the last
  /// (two at once must not lose one).
  Future<void> _queue = Future.value();

  Future<void> _change(ProfileList Function(ProfileList) f) {
    final done = _queue.then((_) async {
      final next = f(await future);
      await ref.read(profilesFileProvider).write(next);
      state = AsyncData(next);
    });
    _queue = done.catchError((_) {});
    return done;
  }

  Future<void> put(ProfileRecord p) => _change((l) => l.put(p));

  /// Removes [id] from the list. The caller deletes its keys and folder
  /// first: the list entry goes last, so a crash never leaves keys
  /// without anything pointing at them unnoticed.
  Future<void> remove(String id) => _change((l) => l.remove(id));

  /// Changes the record of [id] as it is then (nothing if it is gone).
  Future<void> updateRecord(
    String id,
    ProfileRecord Function(ProfileRecord) f,
  ) => _change((l) {
    final r = l.byId(id);
    return r == null ? l : l.put(f(r));
  });

  Future<void> setDefault(String id) => _change((l) => l.withDefault(id));

  /// The list as it is now (also after the provider that asked was
  /// rebuilt: the switch queue reads it, startupProvider).
  Future<ProfileList> latest() => future;
}

final profilesProvider = AsyncNotifierProvider<Profiles, ProfileList>(
  Profiles.new,
);

/// Keeps whether the storage of [id] has a password in its record; written
/// only on a change. [unset] null (not known) changes nothing. «Has a
/// password» replaces «has none» only by the flags of an accepted file
/// ([accepted], CRYPTO-4.3-c): never by a guess (review of PR 64, Б1).
Future<void> rememberPasswordState(
  Profiles profiles,
  String id, {
  required bool? unset,
  required bool accepted,
}) async {
  if (unset == null) return;
  final r = (await profiles.latest()).byId(id);
  if (r == null || r.passwordUnset == unset) return;
  if (!unset && !accepted && r.passwordUnset == true) return;
  await profiles.updateRecord(id, (r) => r.copyWith(passwordUnset: unset));
}

/// Open profiles, connected to the settings and the account banner.
final FutureProvider<ProfileSessions> sessionsProvider = FutureProvider((
  ref,
) async {
  final host = await ref.watch(coreHostProvider.future);
  final notices = ref.read(accountNoticesProvider.notifier);
  final keysNotices = ref.read(keysNoticesProvider.notifier);
  final copyStuck = ref.read(keysCopyStuckProvider.notifier);
  final channelNotices = ref.read(channelNoticesProvider.notifier);
  final channelChecked = ref.read(channelCheckedProvider.notifier);
  final container = ref.container;
  late final ProfileSessions s;
  s = ProfileSessions(
    host: host,
    settings: ref.read(settingsStoreProvider),
    onAccountState: notices.onEvent,
    openLog: (id) async => openProfileLog(
      keys: await ref.read(profileKeysProvider.future),
      dir: [
        ref.read(supportDirProvider),
        'profiles',
        id,
      ].join(Platform.pathSeparator),
      id: id,
      limitKib: diagLimitKib(ref.read(settingsStoreProvider)),
    ),
    onClosed: (id) {
      notices.clear(id);
      keysNotices.clear(id);
      copyStuck.set(id, null);
      channelNotices.clear(id);
      channelChecked.clear(id);
    },
    // SYNC-13-b, SYNC-13-d: the channel banner; SYNC-13-e: a public
    // channel seen here is remembered for the advice after it.
    onChannelCheck: (id, problems, keyVersion) {
      channelNotices.onCheck(id, problems);
      channelChecked.add(id);
      if (problems.contains(ChannelProblem.public) && keyVersion != null) {
        unawaited(
          rememberPublicSeen(
            ref.read(profilesProvider.notifier),
            id,
            keyVersion,
          ),
        );
      }
    },
    // SYNC-13-b: the banner of the last known check, until a check of
    // this opening answers; it confirms nothing (SYNC-13-e).
    onChannelLastKnown: channelNotices.onCheck,
    onWakeFailed: (id) => unawaited(
      s.exclusive(() async {
        try {
          await s.closeProfile(id);
        } on Object catch (e) {
          debugPrint('profile $id not closed: ${e.runtimeType}');
        }
        // In any case: the profile is no longer among the open ones.
        if (ref.mounted) container.invalidate(startupProvider);
      }),
    ),
    // CRYPTO-4.5-b, CRYPTO-4.3-f: the banner and the password screen.
    onKeysNotice: keysNotices.set,
    // CRYPTO-4.4-a (М2): the copy that cannot be confirmed, in the banner.
    onCopyStuck: copyStuck.set,
    // CRYPTO-10-a: a decided rotation or a newer password: the ring goes
    // to the vault, so a restart opens without the password. Never for a
    // strict profile (INVARIANTS.md #7).
    onKeysChanged: (o, ring) async {
      // SYNC-13-e: a newer main key ends the advice after a public channel.
      final version = ring.currentVersion;
      await storeChangedKeys(
        await ref.read(profileKeysProvider.future),
        ref.read(profilesFileProvider),
        o,
        ring: ring,
      );
      await forgetPublicSeen(
        ref.read(profilesProvider.notifier),
        o.record.id,
        keyVersion: version,
      );
    },
    // CRYPTO-4.3-g: a password set (here or on another device) is kept in
    // the record, so the wipe and the banners know it while the profile
    // is closed (requirements 8.5, 4.1).
    onFlagsChanged: (o) => rememberPasswordState(
      ref.read(profilesProvider.notifier),
      o.record.id,
      unset: o.profile.passwordUnset,
      accepted: o.profile.keysAccepted,
    ),
  );
  ref.onDispose(s.dispose);
  return s;
});
