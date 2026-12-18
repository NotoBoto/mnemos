/// `state_hash` (INDEX_SYNC_SPEC.md 6.6, SYNC-6.6-a): BLAKE2b-256 of the
/// canonical serialisation of all synchronised tables.
library;

import 'dart:typed_data';

import '../crypto/bytes.dart';
import '../crypto/primitives.dart';
import '../db/schema.dart';
import '../db/sql.dart';
import '../format/cbor.dart';

/// Domain label of the hash input.
const String stateHashLabel = 'mnemos-state-v1';

/// The canonical CBOR of the synchronised state (also used by tests to
/// show where two replicas differ).
Uint8List canonicalState(Sql sql) {
  final tables = <Object?>[];
  for (final t in syncedTables) {
    final rows = <Object?>[];
    final cols = t.columns.join(', ');
    final where = t.name == 'meta'
        ? " WHERE key IN (${hashedMetaKeys.map((k) => "'$k'").join(', ')})"
        : '';
    // ORDER BY on BLOB compares bytes (memcmp) and on TEXT uses BINARY
    // collation, i.e. UTF-8 bytes: exactly the order of SYNC-6.6-a.
    for (final r in sql.select(
      'SELECT $cols FROM ${t.name}$where ORDER BY ${t.primaryKey.join(', ')}',
    )) {
      rows.add([for (final c in t.columns) _value(r[c])]);
    }
    tables.add([t.name, rows]);
  }
  return cborEncode(tables);
}

Object? _value(Object? v) {
  if (v is double) {
    // No synced column is REAL (section 3.1 note); a double here is a bug.
    throw StateError('REAL value in a synchronised table');
  }
  return v;
}

/// SYNC-6.6-a.
Uint8List stateHash(Sql sql, CryptoPrimitives crypto) =>
    crypto.blake2b(concatBytes([label(stateHashLabel), canonicalState(sql)]));
