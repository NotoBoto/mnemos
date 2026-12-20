/// Key wrap of a password-protected share link (CRYPTO-11-b; SHARING_SPEC.md
/// 5.2). Parameters are checked BEFORE Argon2id (INVARIANTS.md rule 2).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';

import 'bytes.dart';
import 'errors.dart';
import 'password.dart';
import 'primitives.dart';

abstract final class LinkKeyFormat {
  static const minMemLimitKiB = 65536; // 64 MiB
  static const maxMemLimitKiB = 262144; // 256 MiB
  static const minOpsLimit = 2;
  static const maxOpsLimit = 10;

  /// Defaults for new links: 64 MiB, 3 passes (SHARING_SPEC.md 5.2).
  static const defaultMemLimitKiB = 65536;
  static const defaultOpsLimit = 3;
}

/// Parameters of a password link.
final class LinkKdfParams {
  /// Validates the bounds (CRYPTO-11-b); throws [MalformedDataException].
  LinkKdfParams({
    required this.salt,
    required this.opsLimit,
    required this.memLimitKiB,
  }) {
    if (salt.length != CryptoSizes.salt) {
      throw const MalformedDataException('link: bad salt');
    }
    if (memLimitKiB < LinkKeyFormat.minMemLimitKiB ||
        memLimitKiB > LinkKeyFormat.maxMemLimitKiB) {
      throw const MalformedDataException('link: memlimit out of bounds');
    }
    if (opsLimit < LinkKeyFormat.minOpsLimit ||
        opsLimit > LinkKeyFormat.maxOpsLimit) {
      throw const MalformedDataException('link: opslimit out of bounds');
    }
  }

  final Uint8List salt;
  final int opsLimit;
  final int memLimitKiB;
}

/// AD: `"mnms_lnk" || invite (UTF-8) || msg_id(u64) || opslimit(u32) ||
/// memlimit(u32)`.
Uint8List linkWrapAd(String invite, int msgId, LinkKdfParams p) => concatBytes([
  label('mnms_lnk'),
  utf8.encode(invite),
  u64(msgId),
  u32(p.opsLimit),
  u32(p.memLimitKiB),
]);

/// KEK of a password link: Argon2id of the password after NFKC (CRYPTO-11-b,
/// as CRYPTO-4.1-a): [password] is the UTF-8 the user typed.
SecureKey _linkKek(
  CryptoPrimitives crypto,
  Uint8List password,
  LinkKdfParams params,
) {
  final Uint8List normalized;
  try {
    normalized = argon2PasswordInput(password);
  } on FormatException {
    throw const CryptoUsageError('password bytes are not UTF-8');
  }
  try {
    return crypto.argon2id(
      password: normalized,
      salt: params.salt,
      opsLimit: params.opsLimit,
      memLimitKiB: params.memLimitKiB,
    );
  } finally {
    normalized.fillRange(0, normalized.length, 0);
  }
}

/// `wrapped = nonce(24) || AEAD(KEK, MfK, AD)` with `KEK = Argon2id(password)`.
Uint8List wrapLinkKey({
  required CryptoPrimitives crypto,
  required Uint8List password,
  required LinkKdfParams params,
  required String invite,
  required int msgId,
  required SecureKey manifestKey,
}) {
  final kek = _linkKek(crypto, password, params);
  try {
    return crypto.wrapKey(
      kek: kek,
      key: manifestKey,
      ad: linkWrapAd(invite, msgId, params),
    );
  } finally {
    kek.dispose();
  }
}

/// Opens a password link. [params] was validated on construction, so a link
/// with out-of-bounds limits never reaches Argon2id. A wrong password, a
/// wrap moved to another link or changed parameters fail with
/// [WrongPasswordException].
SecureKey unwrapLinkKey({
  required CryptoPrimitives crypto,
  required Uint8List password,
  required LinkKdfParams params,
  required String invite,
  required int msgId,
  required Uint8List wrapped,
}) {
  if (wrapped.length != CryptoSizes.nonce + CryptoSizes.key + CryptoSizes.mac) {
    throw const MalformedDataException('link: wrapped key has wrong length');
  }
  final kek = _linkKek(crypto, password, params);
  try {
    return crypto.unwrapKey(
      kek: kek,
      wrapped: wrapped,
      ad: linkWrapAd(invite, msgId, params),
    );
  } on AuthenticationException {
    throw const WrongPasswordException();
  } finally {
    kek.dispose();
  }
}
