/// `keys.bin` (CRYPTO_SPEC.md, sections 4.3–4.5): byte format, parameter
/// checks before Argon2id, opening by password or recovery key, password
/// change, new recovery key and master-key rotation.
library;

import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';

import 'bytes.dart';
import 'errors.dart';
import 'key_hierarchy.dart';
import 'password.dart';
import 'primitives.dart';
import 'recovery_key.dart';

/// Format constants and parameter bounds (CRYPTO-4.3-a, CRYPTO-4.3-b).
abstract final class KeysFormat {
  static final magic = Uint8List.fromList('MNEMOS\x00K'.codeUnits);
  static const formatVersion = 1;
  static const kdfArgon2id13 = 1;
  static const headerSize = 201;
  static const wrapSize = CryptoSizes.nonce + CryptoSizes.key + CryptoSizes.mac;
  static const oldKeySize = 4 + wrapSize; // 76
  static const macSize = 32; // keys_mac (CRYPTO-4.3-e)
  static const flagsSize = 1; // flags (CRYPTO-4.3-g)

  /// Smallest file: header, no old keys, flags and keys_mac (234 bytes).
  static const minSize = headerSize + flagsSize + macSize;

  /// Largest file a reader accepts (1000 old keys, CRYPTO-4.3-f).
  static const maxSize = minSize + maxOldKeys * oldKeySize;

  /// Flag bit 0: no storage password yet; `wrap_pw` is sealed by a random
  /// key nobody has (CRYPTO-4.1-f, CRYPTO-4.3-g).
  static const flagPwUnset = 0x01;

  /// Flag bit 1: nobody has seen the recovery key of this file
  /// (CRYPTO-4.2-e, CRYPTO-4.3-g).
  static const flagRkUnseen = 0x02;

  /// Every known flag bit; any other bit rejects the file (CRYPTO-4.3-b).
  static const knownFlags = flagPwUnset | flagRkUnseen;
  static const storageIdSize = 16;

  static const minMemLimitKiB = 65536; // 64 MiB
  static const maxMemLimitKiB = 1048576; // 1 GiB
  static const minOpsLimit = 2;
  static const maxOpsLimit = 10;
  static const maxOldKeys = 1000;

  /// Defaults (CRYPTO-4.1-b): 128 MiB, 3 passes.
  static const defaultMemLimitKiB = 131072;
  static const defaultOpsLimit = 3;
}

/// One entry of `old_keys`: an older MK wrapped by OldK of the current MK.
final class OldKeyEntry {
  OldKeyEntry(this.keyVersion, this.wrapped) {
    if (wrapped.length != KeysFormat.wrapSize) {
      throw const CryptoUsageError('old key wrap must be 72 bytes');
    }
  }

  final int keyVersion;
  final Uint8List wrapped;
}

/// Parsed `keys.bin`. Construction through [parse] validates every field
/// BEFORE any Argon2id call (CRYPTO-4.3-b).
final class KeysFile {
  KeysFile({
    required this.storageId,
    required this.currentKeyVersion,
    required this.opsLimit,
    required this.memLimitKiB,
    required this.salt,
    required this.wrapPw,
    required this.wrapRk,
    required List<OldKeyEntry> oldKeys,
    required this.keysMac,
    this.flags = 0,
  }) : oldKeys = List.unmodifiable(oldKeys) {
    _validate();
  }

  final Uint8List storageId;
  final int currentKeyVersion;
  final int opsLimit;
  final int memLimitKiB;
  final Uint8List salt;
  final Uint8List wrapPw;
  final Uint8List wrapRk;
  final List<OldKeyEntry> oldKeys;

  /// `flags` (CRYPTO-4.3-g). Before MK is opened they are unchecked; a device
  /// with MK trusts them only on the accepted file (CRYPTO-4.3-c/f).
  final int flags;

  /// No storage password yet (CRYPTO-4.1-f).
  bool get passwordUnset => flags & KeysFormat.flagPwUnset != 0;

  /// The recovery key of this file was never shown (CRYPTO-4.2-e).
  bool get recoveryKeyUnseen => flags & KeysFormat.flagRkUnseen != 0;

  /// BLAKE2b-256 keyed by KbK over every preceding byte (CRYPTO-4.3-e).
  /// Checked only after MK is opened (`KeysService`).
  final Uint8List keysMac;

  int get kdfAlg => KeysFormat.kdfArgon2id13;

  /// CRYPTO-4.3-b: bounds and consistency; throws [MalformedDataException].
  void _validate() {
    if (storageId.length != KeysFormat.storageIdSize ||
        salt.length != CryptoSizes.salt ||
        wrapPw.length != KeysFormat.wrapSize ||
        wrapRk.length != KeysFormat.wrapSize ||
        keysMac.length != KeysFormat.macSize) {
      throw const MalformedDataException('keys.bin: bad field length');
    }
    if (flags & ~KeysFormat.knownFlags != 0 || flags < 0 || flags > 0xFF) {
      throw const MalformedDataException('keys.bin: unknown flag');
    }
    if (currentKeyVersion < 1) {
      throw const MalformedDataException('keys.bin: key_version 0');
    }
    if (memLimitKiB < KeysFormat.minMemLimitKiB ||
        memLimitKiB > KeysFormat.maxMemLimitKiB) {
      throw const MalformedDataException('keys.bin: memlimit out of bounds');
    }
    if (opsLimit < KeysFormat.minOpsLimit ||
        opsLimit > KeysFormat.maxOpsLimit) {
      throw const MalformedDataException('keys.bin: opslimit out of bounds');
    }
    if (oldKeys.length > KeysFormat.maxOldKeys) {
      throw const MalformedDataException('keys.bin: too many old keys');
    }
    final seen = <int>{};
    for (final o in oldKeys) {
      if (o.keyVersion < 1 || o.keyVersion >= currentKeyVersion) {
        throw const MalformedDataException('keys.bin: bad old key version');
      }
      if (!seen.add(o.keyVersion)) {
        throw const MalformedDataException('keys.bin: duplicate old key');
      }
    }
  }

  /// Byte layout of CRYPTO_SPEC.md 4.3 (CRYPTO-4.3-a).
  Uint8List encode() => concatBytes([macInput(), keysMac]);

  /// Everything before `keys_mac` (CRYPTO-4.3-e).
  Uint8List macInput() => concatBytes([
    _prefix(),
    wrapPw,
    wrapRk,
    u16(oldKeys.length),
    for (final o in oldKeys) ...[u32(o.keyVersion), o.wrapped],
    u8(flags),
  ]);

  /// Bytes 0..55: magic … salt.
  Uint8List _prefix() => concatBytes([
    KeysFormat.magic,
    u16(KeysFormat.formatVersion),
    storageId,
    u32(currentKeyVersion),
    u8(kdfAlg),
    u32(opsLimit),
    u32(memLimitKiB),
    salt,
  ]);

  Uint8List _commonAd() => concatBytes([
    KeysFormat.magic,
    u16(KeysFormat.formatVersion),
    storageId,
    u32(currentKeyVersion),
  ]);

  /// AD of `wrap_pw`: with the KDF parameters (CRYPTO-4.3-a).
  Uint8List adPw() => concatBytes([_prefix(), label('pw')]);

  /// AD of `wrap_rk`: without the KDF parameters (CRYPTO-4.3-a).
  Uint8List adRk() => concatBytes([_commonAd(), label('rk')]);

  /// AD of `old_keys[i]` (CRYPTO-4.3-a).
  Uint8List adOld(int keyVersion) =>
      concatBytes([_commonAd(), label('old'), u32(keyVersion)]);

  /// Parses `keys.bin` and validates it without running Argon2id
  /// (CRYPTO-4.3-b). Any problem is a [MalformedDataException] (or
  /// [NeedsNewerVersionException] for an unknown format version).
  static KeysFile parse(Uint8List bytes) {
    if (bytes.length < KeysFormat.minSize) {
      throw const MalformedDataException('keys.bin too short');
    }
    final r = ByteReader(bytes);
    if (!bytesEqual(r.bytes(8), KeysFormat.magic)) {
      throw const MalformedDataException('not a keys.bin (magic)');
    }
    final version = r.u16();
    if (version != KeysFormat.formatVersion) {
      throw NeedsNewerVersionException('keys.bin format version $version');
    }
    final storageId = r.bytes(16);
    final current = r.u32();
    final kdf = r.u8();
    if (kdf != KeysFormat.kdfArgon2id13) {
      throw const MalformedDataException('keys.bin: unknown kdf_alg');
    }
    final ops = r.u32();
    final mem = r.u32();
    final salt = r.bytes(16);
    final wrapPw = r.bytes(KeysFormat.wrapSize);
    final wrapRk = r.bytes(KeysFormat.wrapSize);
    final n = r.u16();
    if (n > KeysFormat.maxOldKeys) {
      throw const MalformedDataException('keys.bin: too many old keys');
    }
    if (bytes.length !=
        KeysFormat.headerSize +
            n * KeysFormat.oldKeySize +
            KeysFormat.flagsSize +
            KeysFormat.macSize) {
      throw const MalformedDataException('keys.bin: wrong length');
    }
    final old = <OldKeyEntry>[
      for (var i = 0; i < n; i++)
        OldKeyEntry(r.u32(), r.bytes(KeysFormat.wrapSize)),
    ];
    final flags = r.u8();
    final mac = r.bytes(KeysFormat.macSize);
    r.expectEnd();
    return KeysFile(
      storageId: storageId,
      currentKeyVersion: current,
      opsLimit: ops,
      memLimitKiB: mem,
      salt: salt,
      wrapPw: wrapPw,
      wrapRk: wrapRk,
      oldKeys: old,
      keysMac: mac,
      flags: flags,
    );
  }

  /// The same file with another `keys_mac`.
  KeysFile withMac(Uint8List mac) => KeysFile(
    storageId: storageId,
    currentKeyVersion: currentKeyVersion,
    opsLimit: opsLimit,
    memLimitKiB: memLimitKiB,
    salt: salt,
    wrapPw: wrapPw,
    wrapRk: wrapRk,
    oldKeys: oldKeys,
    keysMac: mac,
    flags: flags,
  );
}

/// A new storage: its `keys.bin`, keys and the recovery key to show once.
final class NewStorage {
  NewStorage(this.keysFile, this.keyRing, this.recoveryKey);

  final KeysFile keysFile;
  final KeyRing keyRing;

  /// Shown to the user once and then disposed; never stored (CRYPTO-4.2-d).
  final RecoveryKey recoveryKey;
}

/// Result of [KeysService.newRecoveryKey] and [KeysService.rotate].
final class KeysChange {
  KeysChange(this.keysFile, this.recoveryKey, [this.newMasterKey]);

  final KeysFile keysFile;

  /// The new recovery key: shown once, then disposed (CRYPTO-4.2-d).
  final RecoveryKey recoveryKey;

  /// [KeysService.rotate] only: the new MK. The caller adds it to the key
  /// ring only after its `keys.rotate` won (CRYPTO-4.5-d), otherwise
  /// disposes it.
  final SecureKey? newMasterKey;
}

/// Operations on `keys.bin` (CRYPTO_SPEC.md, sections 4.3–4.5).
///
/// [password] arguments are the UTF-8 bytes of the password as typed. The
/// service itself normalises them (NFKC, then UTF-8; CRYPTO-4.1-a) right
/// before Argon2id, on every path: create, open, change, rotate and the
/// check of a republished copy. Bytes already normalised by
/// [passwordBytes] stay the same (NFKC is idempotent).
final class KeysService {
  KeysService(
    this._crypto, {
    this.opsLimit = KeysFormat.defaultOpsLimit,
    this.memLimitKiB = KeysFormat.defaultMemLimitKiB,
  });

  final CryptoPrimitives _crypto;

  /// Argon2id parameters for NEW `keys.bin` files (CRYPTO-4.1-b).
  final int opsLimit;
  final int memLimitKiB;

  SecureKey _kekPw(Uint8List password, Uint8List salt, int ops, int memKiB) {
    // CRYPTO-4.1-a: one place for every storage password, so no caller can
    // reach Argon2id with another normalisation form. ASCII is already NFKC:
    // it is used as it is, without a String copy that cannot be zeroed.
    final Uint8List normalized;
    if (password.every((b) => b < 0x80)) {
      normalized = Uint8List.fromList(password);
    } else {
      try {
        normalized = passwordBytes(passwordFromUtf8(password));
      } on FormatException {
        throw const CryptoUsageError('password bytes are not UTF-8');
      }
    }
    try {
      return _crypto.argon2id(
        password: normalized,
        salt: salt,
        opsLimit: ops,
        memLimitKiB: memKiB,
      );
    } finally {
      normalized.fillRange(0, normalized.length, 0);
    }
  }

  /// `keys_mac` of [file] under KbK = KDF(MK, "mnms_kbf") (CRYPTO-4.3-e).
  Uint8List _mac(KeysFile file, SecureKey mk) {
    final kbk = _crypto.deriveKey(mk, KdfContext.keysMac);
    try {
      return _crypto.blake2b(file.macInput(), key: kbk);
    } finally {
      kbk.dispose();
    }
  }

  /// CRYPTO-4.3-e: a file whose parts were spliced from other `keys.bin`
  /// files (an old `wrap_rk` or `wrap_pw`) fails here.
  void _checkMac(KeysFile file, SecureKey mk) {
    if (!_crypto.constantTimeEquals(_mac(file, mk), file.keysMac)) {
      throw const IntegrityException('keys.bin: keys_mac does not match');
    }
  }

  KeysFile _sealed(KeysFile file, SecureKey mk) => file.withMac(_mac(file, mk));

  /// KEK_rk = KDF(entropy, "mnms_rk_") (CRYPTO-4.2-b).
  SecureKey _kekRk(RecoveryKey rk) =>
      _crypto.deriveKey(rk.entropy, KdfContext.recovery);

  /// Creates a new storage: random `storage_id`, MK version 1 and a recovery
  /// key.
  ///
  /// Without [password] (CRYPTO-4.1-f, CRYPTO-4.2-e): `wrap_pw` is sealed by
  /// a random key that is wiped at once, no Argon2id runs, and the file
  /// carries `pw_unset` and `rk_unseen`. The caller must dispose
  /// [NewStorage.recoveryKey] without showing it.
  NewStorage create([Uint8List? password]) {
    final storageId = _crypto.randomBytes(KeysFormat.storageIdSize);
    final mk = _crypto.randomKey();
    final RecoveryKey rk;
    final KeysFile file;
    try {
      rk = RecoveryKey.generate(_crypto);
    } catch (_) {
      mk.dispose();
      rethrow;
    }
    try {
      file = _build(
        storageId: storageId,
        version: 1,
        mk: mk,
        password: password,
        rk: rk,
        oldKeys: const [],
        flags: password == null
            ? KeysFormat.flagPwUnset | KeysFormat.flagRkUnseen
            : 0,
      );
    } catch (_) {
      mk.dispose();
      rk.dispose();
      rethrow;
    }
    final ring = KeyRing(_crypto, currentVersion: 1)..addMaster(1, mk);
    return NewStorage(file, ring, rk);
  }

  KeysFile _build({
    required Uint8List storageId,
    required int version,
    required SecureKey mk,
    required Uint8List? password,
    required List<OldKeyEntry> oldKeys,
    RecoveryKey? rk,
    Uint8List? wrapRk,
    int flags = 0,
  }) {
    if ((rk == null) == (wrapRk == null)) {
      throw const CryptoUsageError('give exactly one of rk and wrapRk');
    }
    final salt = _crypto.randomBytes(CryptoSizes.salt);
    // A placeholder file gives the ADs (they do not depend on the wraps).
    final draft = KeysFile(
      storageId: storageId,
      currentKeyVersion: version,
      opsLimit: opsLimit,
      memLimitKiB: memLimitKiB,
      salt: salt,
      wrapPw: Uint8List(KeysFormat.wrapSize),
      wrapRk: Uint8List(KeysFormat.wrapSize),
      oldKeys: oldKeys,
      keysMac: Uint8List(KeysFormat.macSize),
      flags: flags,
    );
    // CRYPTO-4.1-f: no password — a random KEK nobody keeps, no Argon2id.
    // Its plain bytes are wiped by randomKey(); the key itself is wiped
    // (sodium_free zeroes it) right after wrap_pw, as KEK_pw is (review of
    // PR 64, minor 7).
    final kekPw = password == null
        ? _crypto.randomKey()
        : _kekPw(password, salt, opsLimit, memLimitKiB);
    final Uint8List wPw;
    try {
      wPw = _crypto.wrapKey(kek: kekPw, key: mk, ad: draft.adPw());
    } finally {
      kekPw.dispose();
    }
    final Uint8List wRk;
    if (wrapRk != null) {
      wRk = wrapRk;
    } else {
      final kekRk = _kekRk(rk!);
      try {
        wRk = _crypto.wrapKey(kek: kekRk, key: mk, ad: draft.adRk());
      } finally {
        kekRk.dispose();
      }
    }
    return _sealed(
      KeysFile(
        storageId: storageId,
        currentKeyVersion: version,
        opsLimit: opsLimit,
        memLimitKiB: memLimitKiB,
        salt: salt,
        wrapPw: wPw,
        wrapRk: wRk,
        oldKeys: oldKeys,
        keysMac: Uint8List(KeysFormat.macSize),
        flags: flags,
      ),
      mk,
    );
  }

  /// Opens `keys.bin` with a password. The file must already be parsed
  /// (parameters checked, CRYPTO-4.3-b). A failed `wrap_pw` means a wrong
  /// password (CRYPTO-4.3-d).
  KeyRing openWithPassword(KeysFile file, Uint8List password) {
    // CRYPTO-4.3-g: no password exists; never run Argon2id for this file.
    if (file.passwordUnset) throw const WrongPasswordException();
    final kek = _kekPw(password, file.salt, file.opsLimit, file.memLimitKiB);
    final SecureKey mk;
    try {
      mk = _crypto.unwrapKey(kek: kek, wrapped: file.wrapPw, ad: file.adPw());
    } on AuthenticationException {
      throw const WrongPasswordException();
    } finally {
      kek.dispose();
    }
    return _ring(file, mk);
  }

  /// Opens `keys.bin` with the recovery key (CRYPTO-4.4-d). The caller must
  /// then ask for a new password and call [changePassword].
  KeyRing openWithRecoveryKey(KeysFile file, RecoveryKey rk) {
    final kek = _kekRk(rk);
    final SecureKey mk;
    try {
      mk = _crypto.unwrapKey(kek: kek, wrapped: file.wrapRk, ad: file.adRk());
    } on AuthenticationException {
      throw const WrongRecoveryKeyException();
    } finally {
      kek.dispose();
    }
    return _ring(file, mk);
  }

  KeyRing _ring(KeysFile file, SecureKey mk) {
    try {
      _checkMac(file, mk); // CRYPTO-4.3-e, before MK is used for anything
    } catch (_) {
      mk.dispose();
      rethrow;
    }
    final ring = KeyRing(_crypto, currentVersion: file.currentKeyVersion)
      ..addMaster(file.currentKeyVersion, mk);
    final oldK = _crypto.deriveKey(mk, KdfContext.oldKeys);
    try {
      for (final o in file.oldKeys) {
        ring.addMaster(
          o.keyVersion,
          _crypto.unwrapKey(
            kek: oldK,
            wrapped: o.wrapped,
            ad: file.adOld(o.keyVersion),
          ),
        );
      }
    } on AuthenticationException {
      ring.dispose();
      throw const MalformedDataException('keys.bin: old key does not open');
    } finally {
      oldK.dispose();
    }
    return ring;
  }

  /// Password change (CRYPTO-4.4-b): new salt and `wrap_pw`; MK, `wrap_rk`
  /// and `old_keys` stay. The caller publishes the file with `keys.update`.
  /// Also sets the first password of a storage without one: `pw_unset` is
  /// cleared, `rk_unseen` stays. [file] must be the accepted file
  /// (CRYPTO-4.3-g).
  KeysFile changePassword(KeysFile file, KeyRing ring, Uint8List newPassword) {
    final mk = ring.master(file.currentKeyVersion);
    _checkMac(file, mk); // never carry a spliced wrap_rk forward
    return _build(
      storageId: file.storageId,
      version: file.currentKeyVersion,
      mk: mk,
      password: newPassword,
      oldKeys: file.oldKeys,
      wrapRk: file.wrapRk,
      flags: file.flags & ~KeysFormat.flagPwUnset,
    );
  }

  /// New recovery key (CRYPTO-4.4-c): new entropy and `wrap_rk`; the old
  /// recovery key stops working once old copies of `keys.bin` are deleted.
  /// `wrap_pw`, salt and `old_keys` stay: the AD of `wrap_rk` does not
  /// depend on them (CRYPTO-4.3-a).
  ///
  /// Not while `pw_unset` (CRYPTO-4.3-g): the key is offered only after the
  /// password. The new file clears `rk_unseen`.
  KeysChange newRecoveryKey(KeysFile file, KeyRing ring) {
    if (file.passwordUnset) {
      throw const CryptoUsageError('set a password before a new recovery key');
    }
    final mk = ring.master(file.currentKeyVersion);
    _checkMac(file, mk); // never carry a spliced wrap_pw forward
    final rk = RecoveryKey.generate(_crypto);
    final kekRk = _kekRk(rk);
    try {
      final next = _sealed(
        KeysFile(
          storageId: file.storageId,
          currentKeyVersion: file.currentKeyVersion,
          opsLimit: file.opsLimit,
          memLimitKiB: file.memLimitKiB,
          salt: file.salt,
          wrapPw: file.wrapPw,
          wrapRk: _crypto.wrapKey(kek: kekRk, key: mk, ad: file.adRk()),
          oldKeys: file.oldKeys,
          keysMac: Uint8List(KeysFormat.macSize),
          flags: file.flags & ~KeysFormat.flagRkUnseen,
        ),
        mk,
      );
      return KeysChange(next, rk);
    } catch (_) {
      rk.dispose();
      rethrow;
    } finally {
      kekRk.dispose();
    }
  }

  /// Master-key rotation, cryptographic part (CRYPTO-4.5-a): new random MK
  /// with `key_version + 1`, wrapped by the (possibly new) password and a NEW
  /// recovery key; the previous MK goes to `old_keys` and every older entry
  /// is re-wrapped by OldK of the new MK. The new MK is returned in
  /// [KeysChange.newMasterKey] and NOT added to [ring]: the caller adds it
  /// (and switches the current version) only when this device's
  /// `keys.rotate` wins (CRYPTO-4.5-d, see `rotation.dart`).
  KeysChange rotate(KeysFile file, KeyRing ring, Uint8List password) {
    // The new file has flags = 0 (CRYPTO-4.3-g); no rotation without a
    // password (MNEMOS_REQUIREMENTS.md 4.1).
    if (file.passwordUnset) {
      throw const CryptoUsageError('set a password before a rotation');
    }
    _checkMac(file, ring.master(file.currentKeyVersion));
    final oldVersion = file.currentKeyVersion;
    if (oldVersion >= 0xFFFFFFFF) {
      throw const CryptoUsageError('key_version is at its maximum (u32)');
    }
    final newVersion = oldVersion + 1;
    final newMk = _crypto.randomKey();
    final rk = RecoveryKey.generate(_crypto);
    try {
      final draftAd = KeysFile(
        storageId: file.storageId,
        currentKeyVersion: newVersion,
        opsLimit: opsLimit,
        memLimitKiB: memLimitKiB,
        salt: Uint8List(CryptoSizes.salt),
        wrapPw: Uint8List(KeysFormat.wrapSize),
        wrapRk: Uint8List(KeysFormat.wrapSize),
        oldKeys: const [],
        keysMac: Uint8List(KeysFormat.macSize),
      );
      final versions = <int>[
        oldVersion,
        ...file.oldKeys.map((o) => o.keyVersion),
      ]..sort();
      final oldK = _crypto.deriveKey(newMk, KdfContext.oldKeys);
      final List<OldKeyEntry> old;
      try {
        old = [
          for (final v in versions)
            OldKeyEntry(
              v,
              _crypto.wrapKey(
                kek: oldK,
                key: ring.master(v),
                ad: draftAd.adOld(v),
              ),
            ),
        ];
      } finally {
        oldK.dispose();
      }
      final next = _build(
        storageId: file.storageId,
        version: newVersion,
        mk: newMk,
        password: password,
        rk: rk,
        oldKeys: old,
      );
      return KeysChange(next, rk, newMk);
    } catch (_) {
      newMk.dispose();
      rk.dispose();
      rethrow;
    }
  }

  /// CRYPTO-4.4-a: after publishing a new `keys.bin`, the device downloads it
  /// again from the channel and opens it with the new password. Only if this
  /// returns true may the previous copy be deleted.
  bool verifyPublished(
    Uint8List downloaded,
    Uint8List published,
    Uint8List password,
  ) {
    // Whole files including keys_mac: constant time (CRYPTO-2-c).
    if (!_crypto.constantTimeEquals(downloaded, published)) return false;
    try {
      openWithPassword(KeysFile.parse(downloaded), password).dispose();
      return true;
    } on MnemosCryptoException {
      return false;
    }
  }
}
