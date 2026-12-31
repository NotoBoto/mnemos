/// Applied `(dev, seq)` pairs in compressed form (INDEX_SYNC_SPEC.md 5.5,
/// SYNC-5.5-s): per device "everything up to N" plus single numbers above N.
library;

import 'dart:collection';
import 'dart:typed_data';

import '../crypto/bytes.dart' show hexDecode, hexOf;
import '../format/cbor.dart';

final class SeenOps {
  SeenOps();

  /// hex(dev) → (N, numbers above N). A [SplayTreeMap] keeps devices sorted
  /// by their bytes (hex of equal-length ids sorts like the bytes).
  final SplayTreeMap<String, (int, SplayTreeSet<int>)> _byDev = SplayTreeMap();

  bool get isEmpty => _byDev.isEmpty;

  bool contains(Uint8List dev, int seq) {
    final e = _byDev[hexOf(dev)];
    if (e == null) return false;
    return seq <= e.$1 || e.$2.contains(seq);
  }

  /// Adds a pair; returns false if it was already there.
  bool add(Uint8List dev, int seq) {
    final key = hexOf(dev);
    var (upTo, extra) = _byDev[key] ?? (0, SplayTreeSet<int>());
    if (seq <= upTo || extra.contains(seq)) return false;
    extra.add(seq);
    while (extra.isNotEmpty && extra.first == upTo + 1) {
      upTo = extra.first;
      extra.remove(upTo);
    }
    _byDev[key] = (upTo, extra);
    return true;
  }

  /// Highest seq seen from [dev], or 0.
  int maxSeq(Uint8List dev) {
    final e = _byDev[hexOf(dev)];
    if (e == null) return 0;
    return e.$2.isEmpty ? e.$1 : e.$2.last;
  }

  /// Whether a number is missing above the highest one [before] has of the
  /// same device (SYNC-12.2-c).
  bool hasGapSince(SeenOps before) => _byDev.entries.any((e) {
    final (upTo, extra) = e.value;
    final old = before._byDev[e.key];
    final top = old == null ? 0 : (old.$2.isEmpty ? old.$1 : old.$2.last);
    final max = extra.isEmpty ? upTo : extra.last;
    final held =
        (upTo > top ? upTo - top : 0) + extra.where((s) => s > top).length;
    return max > top && held < max - top;
  });

  /// Missing numbers below the highest seen, per device (SYNC-5.5-g), at
  /// most [limit] per device (a jump of 2^60 must not take forever).
  Map<String, List<int>> gaps({int limit = 1000}) {
    final out = <String, List<int>>{};
    for (final dev in _byDev.keys) {
      final missing = _gaps(dev, limit);
      if (missing.isNotEmpty) out[dev] = missing;
    }
    return out;
  }

  /// The first [limit] missing numbers of [dev].
  List<int> gapsOf(Uint8List dev, {int limit = 1000}) =>
      _gaps(hexOf(dev), limit);

  List<int> _gaps(String dev, int limit) {
    final e = _byDev[dev];
    if (e == null || e.$2.isEmpty) return const [];
    final missing = <int>[];
    // Walk the extras: the numbers between them are missing.
    var next = e.$1 + 1;
    for (final x in e.$2) {
      for (var s = next; s < x && missing.length < limit; s++) {
        missing.add(s);
      }
      if (missing.length >= limit) break;
      next = x + 1;
    }
    return missing;
  }

  /// `[[dev, N, [extra…]]…]` sorted by dev (SYNC-5.5-s).
  Uint8List encode() => cborEncode([
    for (final MapEntry(:key, :value) in _byDev.entries)
      [hexDecode(key), value.$1, value.$2.toList()],
  ]);

  static SeenOps decode(Uint8List? bytes) {
    final s = SeenOps();
    if (bytes == null) return s;
    final v = cborDecode(bytes)! as List;
    for (final e in v) {
      final row = e as List;
      s._byDev[hexOf(row[0]! as Uint8List)] = (
        row[1]! as int,
        SplayTreeSet<int>.of((row[2]! as List).cast<int>()),
      );
    }
    return s;
  }
}
