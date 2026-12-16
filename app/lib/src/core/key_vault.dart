// Keys of the profiles in the system key store (CRYPTO_SPEC.md, section
// 10): MK of every version, the SQLCipher key, the TDLib database key and
// the local cache key. Never a recovery key, a password or a PIN in plain
// form (INVARIANTS.md #7).

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Small secrets by name. The app uses the system store; tests use memory.
abstract interface class KeyVault {
  Future<Uint8List?> read(String name);
  Future<void> write(String name, Uint8List value);
  Future<void> delete(String name);

  /// Every name that starts with [prefix] (a profile's keys).
  Future<void> deletePrefix(String prefix);

  /// Every name in the store (the wipe looks for keys of profiles that
  /// `profiles.json` does not list). May throw when the store cannot be
  /// listed; callers then fall back to the names they know.
  Future<List<String>> names();
}

/// For tests and for the strict mode's «nothing on disk» checks.
final class MemoryKeyVault implements KeyVault {
  final Map<String, Uint8List> values = {};

  @override
  Future<Uint8List?> read(String name) async {
    final v = values[name];
    return v == null ? null : Uint8List.fromList(v);
  }

  @override
  Future<void> write(String name, Uint8List value) async =>
      values[name] = Uint8List.fromList(value);

  @override
  Future<void> delete(String name) async => values.remove(name);

  @override
  Future<void> deletePrefix(String prefix) async =>
      values.removeWhere((k, _) => k.startsWith(prefix));

  @override
  Future<List<String>> names() async => values.keys.toList();
}

/// `flutter_secure_storage`: Android Keystore, iOS/macOS Keychain, Windows
/// DPAPI, Linux Secret Service. Values are base64. Not tied to biometrics,
/// so background work runs while the app is locked (CRYPTO_SPEC.md 10).
final class SecureKeyVault implements KeyVault {
  SecureKeyVault([FlutterSecureStorage? storage])
    : _s =
          storage ??
          const FlutterSecureStorage(
            // Never wipe the store on a read error (the plugin's default):
            // a lost key loses the database (review of 3b PR 1).
            aOptions: AndroidOptions(resetOnError: false),
            iOptions: IOSOptions(
              accessibility: KeychainAccessibility.first_unlock_this_device,
            ),
            mOptions: MacOsOptions(
              accessibility: KeychainAccessibility.first_unlock_this_device,
            ),
          );

  final FlutterSecureStorage _s;

  @override
  Future<Uint8List?> read(String name) async {
    final v = await _s.read(key: name);
    return v == null ? null : base64Decode(v);
  }

  @override
  Future<void> write(String name, Uint8List value) =>
      _s.write(key: name, value: base64Encode(value));

  @override
  Future<void> delete(String name) => _s.delete(key: name);

  @override
  Future<void> deletePrefix(String prefix) async {
    final all = await _s.readAll();
    for (final k in all.keys) {
      if (k.startsWith(prefix)) await _s.delete(key: k);
    }
  }

  @override
  Future<List<String>> names() async => (await _s.readAll()).keys.toList();
}
