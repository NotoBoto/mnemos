/// Thin synchronous helpers over `package:sqlite3` with cached statements.
library;

import 'dart:typed_data';

import 'package:sqlite3/common.dart';

import '../format/cbor.dart';

final class Sql {
  Sql(this.db);

  final CommonDatabase db;
  final Map<String, CommonPreparedStatement> _cache = {};

  CommonPreparedStatement _stmt(String sql) =>
      _cache.putIfAbsent(sql, () => db.prepare(sql));

  void exec(String sql, [List<Object?> args = const []]) =>
      _stmt(sql).execute(args);

  ResultSet select(String sql, [List<Object?> args = const []]) =>
      _stmt(sql).select(args);

  Row? one(String sql, [List<Object?> args = const []]) {
    final r = select(sql, args);
    return r.isEmpty ? null : r.first;
  }

  bool exists(String sql, [List<Object?> args = const []]) =>
      select(sql, args).isNotEmpty;

  int get changes => db.updatedRows;

  // ------------------------------------------------------ key/value tables

  Uint8List? _kvBytes(String table, String key) {
    final r = one('SELECT value FROM $table WHERE key = ?', [key]);
    final v = r?['value'];
    return v is Uint8List ? v : null;
  }

  void _kvSet(String table, String key, Uint8List? value) {
    if (value == null) {
      exec('DELETE FROM $table WHERE key = ?', [key]);
    } else {
      exec(
        'INSERT INTO $table(key, value) VALUES (?, ?) '
        'ON CONFLICT(key) DO UPDATE SET value = excluded.value',
        [key, value],
      );
    }
  }

  /// `meta` values are CBOR (synced; SYNC-6.6-a hashes the bytes).
  Object? meta(String key) {
    final b = _kvBytes('meta', key);
    return b == null ? null : cborDecode(b);
  }

  Uint8List? metaRaw(String key) => _kvBytes('meta', key);

  void setMeta(String key, Object? value) =>
      _kvSet('meta', key, value == null ? null : cborEncode(value));

  void setMetaRaw(String key, Uint8List? value) => _kvSet('meta', key, value);

  int metaInt(String key, int fallback) => (meta(key) as int?) ?? fallback;

  /// Local `sync_state` values (CBOR too).
  Object? local(String key) {
    final r = one('SELECT value FROM sync_state WHERE key = ?', [key]);
    final v = r?['value'];
    if (v == null) return null;
    if (v is int) return v; // schema_version written as a plain integer
    return cborDecode(v as Uint8List);
  }

  void setLocal(String key, Object? value) =>
      _kvSet('sync_state', key, value == null ? null : cborEncode(value));

  void dispose() {
    for (final s in _cache.values) {
      s.close();
    }
    _cache.clear();
  }
}
