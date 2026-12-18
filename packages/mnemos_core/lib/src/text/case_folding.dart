/// Full Unicode case folding by the pinned Unicode 15.1 table
/// (INDEX_SYNC_SPEC.md 5.6, SYNC-5.6-a). No `toLowerCase`, ICU or OS
/// functions: their results change with the Dart and OS version.
library;

import 'unicode_tables.g.dart';

final Map<int, List<int>> _fold = () {
  final m = <int, List<int>>{};
  for (final e in caseFoldingTable.split(';')) {
    final i = e.indexOf(':');
    m[int.parse(e.substring(0, i), radix: 16)] = [
      for (final c in e.substring(i + 1).split(' ')) int.parse(c, radix: 16),
    ];
  }
  return m;
}();

/// `casefold(s)`: every code point replaced by its full folding (C + F).
String caseFold(String s) {
  final out = StringBuffer();
  for (final r in s.runes) {
    final f = _fold[r];
    if (f == null) {
      out.writeCharCode(r);
    } else {
      for (final c in f) {
        out.writeCharCode(c);
      }
    }
  }
  return out.toString();
}
