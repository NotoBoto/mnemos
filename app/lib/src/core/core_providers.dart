// Riverpod providers over the core host (docs/ARCHITECTURE.md, section 10):
// one CoreHost per process, the profiles of this device, the open
// sessions. Overridden in tests with memory files and an in-memory vault.

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:sodium/sodium_sumo.dart';

import '../account/account_state.dart';
import '../providers.dart';
import '../security/storage_unlock_screen.dart' show keysNoticesProvider;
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

  Future<void> setDefault(String id) => _change((l) => l.withDefault(id));

  /// The list as it is now (also after the provider that asked was
  /// rebuilt: the switch queue reads it, startupProvider).
  Future<ProfileList> latest() => future;
}

final profilesProvider = AsyncNotifierProvider<Profiles, ProfileList>(
  Profiles.new,
);

/// Open profiles, connected to the settings and the account banner.
final sessionsProvider = FutureProvider<ProfileSessions>((ref) async {
  final host = await ref.watch(coreHostProvider.future);
  final notices = ref.read(accountNoticesProvider.notifier);
  final keysNotices = ref.read(keysNoticesProvider.notifier);
  final s = ProfileSessions(
    host: host,
    settings: ref.read(settingsStoreProvider),
    onAccountState: notices.onEvent,
    onClosed: (id) {
      notices.clear(id);
      keysNotices.clear(id);
    },
    // CRYPTO-4.5-b, CRYPTO-4.3-f: the banner and the password screen.
    onKeysNotice: keysNotices.set,
    // CRYPTO-10-a: a decided rotation or a newer password: the ring goes
    // to the vault, so a restart opens without the password. Never for a
    // strict profile (INVARIANTS.md #7).
    onKeysChanged: (o, ring) async => storeChangedKeys(
      await ref.read(profileKeysProvider.future),
      ref.read(profilesFileProvider),
      o,
      ring: ring,
    ),
  );
  ref.onDispose(s.dispose);
  return s;
});
