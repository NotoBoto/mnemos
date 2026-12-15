// Riverpod providers over the core host (docs/ARCHITECTURE.md, section 10):
// one CoreHost per process, the profiles of this device, the open
// sessions. Overridden in tests with memory files and an in-memory vault.

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:sodium/sodium_sumo.dart';

import '../account/account_state.dart';
import '../providers.dart';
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

  Future<void> _save(ProfileList next) async {
    await ref.read(profilesFileProvider).write(next);
    state = AsyncData(next);
  }

  Future<void> put(ProfileRecord p) async => _save((await future).put(p));

  Future<void> remove(String id) async => _save((await future).remove(id));

  Future<void> setDefault(String id) async =>
      _save((await future).withDefault(id));
}

final profilesProvider = AsyncNotifierProvider<Profiles, ProfileList>(
  Profiles.new,
);

/// Open profiles, connected to the settings and the account banner.
final sessionsProvider = FutureProvider<ProfileSessions>((ref) async {
  final host = await ref.watch(coreHostProvider.future);
  final notices = ref.read(accountNoticesProvider.notifier);
  final s = ProfileSessions(
    host: host,
    settings: ref.read(settingsStoreProvider),
    onAccountState: notices.onEvent,
  );
  ref.onDispose(s.dispose);
  return s;
});
