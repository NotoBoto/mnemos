// What a profile keeps in the system key store (CRYPTO_SPEC.md, section
// 10; CRYPTO-10-a), under `mnemos.<profile>.<name>`:
//   mk.<v>, mk.current — the master keys (not in the strict mode);
//   db — the SQLCipher key; tdlib — `database_encryption_key` of TDLib;
//   cache — the local cache and diagnostics key.
// Random 32-byte keys are made on first use. Deleting a profile deletes
// all of them.

import 'dart:convert';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';

import 'key_vault.dart';

final class ProfileKeyStore {
  ProfileKeyStore(this.vault, this.crypto);

  final KeyVault vault;
  final CryptoPrimitives crypto;

  static String prefix(String profile) => 'mnemos.$profile.';
  static String _name(String profile, String what) => '${prefix(profile)}$what';

  /// Saves every MK version of [ring] and the current version.
  Future<void> saveMasters(String profile, KeyRing ring) async {
    final versions = ring.versions.toList()..sort();
    for (final v in versions) {
      final bytes = ring.master(v).extractBytes();
      try {
        await vault.write(_name(profile, 'mk.$v'), bytes);
      } finally {
        bytes.fillRange(0, bytes.length, 0);
      }
    }
    await vault.write(
      _name(profile, 'mk.current'),
      Uint8List.fromList(utf8.encode('${ring.currentVersion}')),
    );
  }

  /// The saved ring, or null when the profile keeps no MK on the device
  /// (strict mode, or never saved). The caller owns and disposes it.
  Future<KeyRing?> loadMasters(String profile) async {
    final cur = await vault.read(_name(profile, 'mk.current'));
    if (cur == null) return null;
    final current = int.tryParse(utf8.decode(cur, allowMalformed: true));
    if (current == null || current < 1) return null;
    final ring = KeyRing(crypto, currentVersion: current);
    try {
      for (var v = 1; v <= current; v++) {
        final b = await vault.read(_name(profile, 'mk.$v'));
        if (b == null) continue;
        try {
          if (b.length == CryptoSizes.key) {
            ring.addMaster(v, crypto.sodium.secureCopy(b));
          }
        } finally {
          b.fillRange(0, b.length, 0);
        }
      }
      if (!ring.hasVersion(current)) {
        ring.dispose();
        return null;
      }
      return ring;
    } on Object {
      ring.dispose();
      rethrow;
    }
  }

  /// Strict mode: the master keys leave the device (CRYPTO_SPEC.md 10).
  Future<void> deleteMasters(String profile) async {
    final cur = await vault.read(_name(profile, 'mk.current'));
    final current = cur == null
        ? 0
        : int.tryParse(utf8.decode(cur, allowMalformed: true)) ?? 0;
    // Versions beyond the current one can be left by a rotation that never
    // finished; a generous bound removes those too.
    for (var v = 1; v <= current + 16; v++) {
      await vault.delete(_name(profile, 'mk.$v'));
    }
    await vault.delete(_name(profile, 'mk.current'));
  }

  Future<Uint8List> _random(String profile, String what) async {
    final name = _name(profile, what);
    final have = await vault.read(name);
    if (have != null && have.length == 32) return have;
    final k = crypto.randomBytes(32);
    await vault.write(name, k);
    return k;
  }

  /// SQLCipher key of the profile database; the caller wipes the copy.
  Future<Uint8List> databaseKey(String profile) => _random(profile, 'db');

  /// TDLib `database_encryption_key`; the caller wipes the copy.
  Future<Uint8List> tdlibKey(String profile) => _random(profile, 'tdlib');

  /// Local cache and diagnostics key; the caller wipes the copy.
  Future<Uint8List> cacheKey(String profile) => _random(profile, 'cache');

  /// Every key of the profile (deleting a profile, wiping local data).
  Future<void> deleteAll(String profile) => vault.deletePrefix(prefix(profile));
}
