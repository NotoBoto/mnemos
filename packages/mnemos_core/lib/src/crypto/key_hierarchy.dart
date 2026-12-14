/// Key hierarchy (CRYPTO_SPEC.md, section 3): MK → IK, JK, CapK, DupK;
/// FK → CK, CmK. All derivations are `crypto_kdf_derive_from_key(32, 1, ctx)`
/// (CRYPTO-3-a).
library;

import 'package:sodium/sodium_sumo.dart';

import 'errors.dart';
import 'primitives.dart';

/// KDF contexts, exactly 8 bytes each (CRYPTO_SPEC.md, section 3 table).
abstract final class KdfContext {
  static const recovery = 'mnms_rk_';
  static const index = 'mnms_idx';
  static const journal = 'mnms_jrn';
  static const caption = 'mnms_cap';
  static const dedup = 'mnms_dup';
  static const oldKeys = 'mnms_old'; // OldK: wraps old MKs in keys.bin
  static const keysMac = 'mnms_kbf'; // KbK: keys_mac of keys.bin
  static const content = 'mnms_fil';
  static const commit = 'mnms_cmt';
  static const share = 'mnms_shr'; // reserved, unused in v1
}

/// What a master key is used for.
enum MasterSubkey {
  ik(KdfContext.index),
  jk(KdfContext.journal),
  capK(KdfContext.caption);

  const MasterSubkey(this.context);
  final String context;
}

/// The master keys of one storage that this device can use, by
/// `key_version`, and the keys derived from them.
///
/// IK, JK and CapK come from the MK of the version recorded next to the data
/// (CRYPTO-3-c); DupK always comes from MK version 1 (CRYPTO-3-b), so `cid`
/// survives rotation. Owns every [SecureKey] it holds: call [dispose].
final class KeyRing {
  KeyRing(this._crypto, {required this.currentVersion});

  final CryptoPrimitives _crypto;
  final Map<int, SecureKey> _masters = {};
  final Map<(int, MasterSubkey), SecureKey> _derived = {};
  SecureKey? _dupK;
  bool _disposed = false;

  /// Version used for new data. Changes only through [switchCurrent].
  int currentVersion;

  Iterable<int> get versions => _masters.keys;

  bool hasVersion(int version) => _masters.containsKey(version);

  /// Adds a master key (takes ownership of [mk]). Replacing the MK of a
  /// version drops the keys derived from the old one, so they cannot be
  /// used by mistake (CRYPTO-3-c).
  void addMaster(int version, SecureKey mk) {
    _checkAlive();
    if (version < 1) throw CryptoUsageError('key_version starts at 1');
    if (mk.length != CryptoSizes.key) {
      throw CryptoUsageError('master key must be 32 bytes');
    }
    _masters.remove(version)?.dispose();
    for (final which in MasterSubkey.values) {
      _derived.remove((version, which))?.dispose();
    }
    if (version == 1) {
      _dupK?.dispose();
      _dupK = null;
    }
    _masters[version] = mk;
  }

  /// Switches the version used for new data (after a won `keys.rotate`).
  void switchCurrent(int v) {
    if (!_masters.containsKey(v)) throw KeyVersionUnavailableException(v);
    currentVersion = v;
  }

  /// MK of [version]. Throws [KeyVersionUnavailableException] (CRYPTO-4.5-b).
  SecureKey master(int version) {
    _checkAlive();
    final mk = _masters[version];
    if (mk == null) throw KeyVersionUnavailableException(version);
    return mk;
  }

  /// IK, JK or CapK of [version] (CRYPTO-3-c). Cached; owned by the ring.
  SecureKey subkey(MasterSubkey which, int version) {
    _checkAlive();
    return _derived.putIfAbsent((
      version,
      which,
    ), () => _crypto.deriveKey(master(version), which.context));
  }

  SecureKey indexKey(int version) => subkey(MasterSubkey.ik, version);
  SecureKey journalKey(int version) => subkey(MasterSubkey.jk, version);
  SecureKey captionKey(int version) => subkey(MasterSubkey.capK, version);

  /// DupK, always from MK version 1 (CRYPTO-3-b).
  SecureKey get dupKey {
    _checkAlive();
    return _dupK ??= _crypto.deriveKey(master(1), KdfContext.dedup);
  }

  /// Wipes every key (`sodium_free` zeroes the memory).
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final k in _derived.values) {
      k.dispose();
    }
    for (final k in _masters.values) {
      k.dispose();
    }
    _dupK?.dispose();
    _derived.clear();
    _masters.clear();
  }

  void _checkAlive() {
    if (_disposed) throw CryptoUsageError('KeyRing is disposed');
  }
}

/// Keys derived from one object key FK (CRYPTO_SPEC.md, section 3).
final class FileKeys {
  FileKeys._(this.contentKey, this.commitKey);

  /// Derives CK and CmK from [fk]. The caller keeps ownership of [fk].
  factory FileKeys.derive(CryptoPrimitives crypto, SecureKey fk) {
    if (fk.length != CryptoSizes.key) {
      throw CryptoUsageError('file key must be 32 bytes');
    }
    final ck = crypto.deriveKey(fk, KdfContext.content);
    try {
      return FileKeys._(ck, crypto.deriveKey(fk, KdfContext.commit));
    } catch (_) {
      ck.dispose();
      rethrow;
    }
  }

  /// CK: encrypts the segments (CRYPTO-5.1-b).
  final SecureKey contentKey;

  /// CmK: keys the `key_commit` hash (CRYPTO-5.3-a).
  final SecureKey commitKey;

  void dispose() {
    contentKey.dispose();
    commitKey.dispose();
  }
}
