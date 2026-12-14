/// Padmé size padding (CRYPTO_SPEC.md, section 5.6).
library;

import 'dart:typed_data';

import 'bytes.dart';
import 'errors.dart';

/// Length of the length tail `data_length(u64)` of a padded object.
const paddingTailSize = 8;

int _floorLog2(int n) => n.bitLength - 1;

/// Padmé (Nikitin et al., 2019): rounds [n] up so that only the top
/// `⌊log₂ ⌊log₂ n⌋⌋ + 1` bits after the leading one may be non-zero.
/// Overhead is at most ~12%. CRYPTO-5.6-a.
int padme(int n) {
  if (n < 0) throw CryptoUsageError('padme of a negative length');
  if (n < 2) return n;
  final e = _floorLog2(n);
  final s = _floorLog2(e) + 1;
  final lastBits = e - s;
  final mask = (1 << lastBits) - 1;
  return (n + mask) & ~mask;
}

/// Total plaintext length of a padded object with real length [dataLength]:
/// `padme(L + 8)` (CRYPTO-5.6-a).
int paddedTotalLength(int dataLength) => padme(dataLength + paddingTailSize);

/// The 8-byte tail `data_length(u64)`.
Uint8List paddingTail(int dataLength) => u64(dataLength);
