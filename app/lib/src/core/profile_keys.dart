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

/// A key the profile needs is not in the system key store (a restored
/// backup without the store, a store reset): never replaced silently by a
/// new one, which would lose the data it protects.
final class ProfileKeyMissing implements Exception {
  const ProfileKeyMissing(this.what);
  final String what;
  @override
  String toString() => 'ProfileKeyMissing: $what';
}

final class ProfileKeyStore {
  ProfileKeyStore(this.vault, this.crypto);

  final KeyVault vault;
  final CryptoPrimitives crypto;

  static String prefix(String profile) => 'mnemos.$profile.';
  static String _name(String profile, String what) => '${prefix(profile)}$what';

  /// Saves every MK version of [ring] and the current version. Never for a
  /// strict profile: its MK lives only in memory (INVARIANTS.md #7).
  Future<void> saveMasters(
    String profile,
    KeyRing ring, {
    required bool strict,
  }) async {
    if (strict) throw StateError('strict mode: the MK is never stored');
    // Taken together at the start: a version added during the writes
    // (unlock) is not named current before it is written (review).
    final versions = ring.versions.toList()..sort();
    final current = ring.currentVersion;
    if (!versions.contains(current)) throw StateError('no current MK');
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
      Uint8List.fromList(utf8.encode('$current')),
    );
  }

  /// The saved ring, or null when the profile keeps no MK on the device
  /// (strict mode, or never saved) or the ring is not whole. The caller
  /// owns and disposes it.
  /// Stage 3 review, minor 10: every version up to the current one must
  /// load. A ring without an old version cannot read the data written
  /// before the rotation, so it counts as a missing key (the opener says
  /// [ProfileKeyMissing]), never as a usable ring.
  Future<KeyRing?> loadMasters(String profile) async {
    final cur = await vault.read(_name(profile, 'mk.current'));
    if (cur == null) return null;
    final current = int.tryParse(utf8.decode(cur, allowMalformed: true));
    if (current == null || current < 1) return null;
    final ring = KeyRing(crypto, currentVersion: current);
    try {
      for (var v = 1; v <= current; v++) {
        final b = await vault.read(_name(profile, 'mk.$v'));
        if (b == null) {
          ring.dispose();
          return null;
        }
        try {
          if (b.length != CryptoSizes.key) {
            ring.dispose();
            return null;
          }
          ring.addMaster(v, crypto.sodium.secureCopy(b));
        } finally {
          b.fillRange(0, b.length, 0);
        }
      }
      return ring;
    } on Object {
      ring.dispose();
      rethrow;
    }
  }

  /// Whether any MK of [profile] is in the key store, even one that does
  /// not load (a partial write): then it is never thrown away as absent.
  Future<bool> hasAnyMaster(String profile) async {
    final mk = _name(profile, 'mk.');
    return (await vault.names()).any((n) => n.startsWith(mk));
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

  Future<Uint8List> _random(String profile, String what, bool create) async {
    final name = _name(profile, what);
    final have = await vault.read(name);
    if (have != null && have.length == 32) return have;
    if (!create) throw ProfileKeyMissing(what);
    final k = crypto.randomBytes(32);
    await vault.write(name, k);
    return k;
  }

  /// SQLCipher key of the profile database; the caller wipes the copy.
  /// [create]: only when the profile is new (no database yet); otherwise a
  /// missing key throws [ProfileKeyMissing].
  Future<Uint8List> databaseKey(String profile, {bool create = false}) =>
      _random(profile, 'db', create);

  /// TDLib `database_encryption_key`; the caller wipes the copy.
  Future<Uint8List> tdlibKey(String profile, {bool create = false}) =>
      _random(profile, 'tdlib', create);

  /// Local cache and diagnostics key; the caller wipes the copy. The cache
  /// can be rebuilt, so a lost key is simply made again.
  Future<Uint8List> cacheKey(String profile) => _random(profile, 'cache', true);

  /// Every key of the profile (deleting a profile, wiping local data).
  Future<void> deleteAll(String profile) => vault.deletePrefix(prefix(profile));
}
