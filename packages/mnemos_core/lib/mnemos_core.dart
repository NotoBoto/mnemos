/// Mnemos core: crypto, formats, index, journal and sync.
///
/// Pure Dart: no Flutter, and no `dart:io` in crypto and format code
/// (see README.md). The caller supplies a ready [SodiumSumo] instance.
library;

export 'src/crypto/self_check.dart';
