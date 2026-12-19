/// Errors raised by the Mnemos crypto and format code.
///
/// Messages never contain key material, passwords or plaintext.
library;

/// Base class of every crypto/format failure.
sealed class MnemosCryptoException implements Exception {
  const MnemosCryptoException(this.message);

  final String message;

  @override
  String toString() => '$runtimeType: $message';
}

/// Input is not a well-formed structure (wrong magic, length, field out of
/// range, non-canonical CBOR...). Raised before any expensive work.
final class MalformedDataException extends MnemosCryptoException {
  const MalformedDataException(super.message);
}

/// A structure or object was rejected because it was produced by a newer
/// version of Mnemos (unknown format version, `v` of a container directory
/// or a manifest; CRYPTO-5.7-c).
final class NeedsNewerVersionException extends MnemosCryptoException {
  const NeedsNewerVersionException(super.message);
}

/// AEAD authentication failed: wrong key, modified, reordered, truncated or
/// foreign data. Deliberately does not say which.
final class AuthenticationException extends MnemosCryptoException {
  const AuthenticationException(super.message);
}

/// The password does not open `keys.bin` (CRYPTO-4.3-d).
final class WrongPasswordException extends MnemosCryptoException {
  const WrongPasswordException() : super('wrong password');
}

/// The recovery key does not open `keys.bin`.
final class WrongRecoveryKeyException extends MnemosCryptoException {
  const WrongRecoveryKeyException() : super('wrong recovery key');
}

/// `key_commit` of an object does not match the file key (CRYPTO-5.3-a).
final class WrongKeyException extends MnemosCryptoException {
  const WrongKeyException() : super('wrong key for this object');
}

/// The master key of the required `key_version` is not available on this
/// device, for example after `keys.rotate` on another device (CRYPTO-4.5-b).
final class KeyVersionUnavailableException extends MnemosCryptoException {
  KeyVersionUnavailableException(this.keyVersion)
    : super('master key version $keyVersion is not available');

  final int keyVersion;
}

/// The plaintext decrypted fine but is inconsistent with the index (padding
/// tail does not match the known size, non-zero padding). CRYPTO-5.6-c.
final class IntegrityException extends MnemosCryptoException {
  const IntegrityException(super.message);
}

/// Wrong use of the API by the caller (bug in Mnemos, not bad input).
final class CryptoUsageError extends MnemosCryptoException {
  const CryptoUsageError(super.message);
}
