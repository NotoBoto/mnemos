/// The snapshot file (INDEX_SYNC_SPEC.md 6.1, SYNC-6.1-a/b) and schema
/// migrations (section 9, SYNC-9-a).
///
/// A snapshot is a separate SQLite file with the synchronised tables only,
/// built in memory through [InMemoryFileSystem] (no `dart:io` in the core),
/// then gzipped and encrypted as a type-2 object.
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:sqlite3/common.dart';
import 'package:typed_data/typed_buffers.dart';

import '../crypto/bytes.dart';
import '../crypto/primitives.dart';
import '../db/schema.dart';
import '../db/sql.dart';
import '../format/cbor.dart';
import 'apply.dart';
import 'journal_record.dart';
import 'state_hash.dart' as sh;

/// Largest uncompressed snapshot accepted (protection against gzip bombs;
/// ~100 000 files give ~50 MB, section 6.3; ten times that is allowed).
const int maxSnapshotFileBytes = 512 * 1024 * 1024;

/// Meta keys a snapshot adds to the hashed ones (SYNC-6.1-a).
const List<String> snapshotMetaKeys = [
  'schema_version',
  'applied_upto_msg',
  'created_by',
  'created_at',
  'app_version',
  'state_hash',
];

/// A schema step N → N+1 over an opened snapshot file (SYNC-9-a).
typedef SnapshotMigration = void Function(CommonDatabase snapshot);

/// Migrations by source version. Schema 1 is the first one: empty.
const Map<int, SnapshotMigration> snapshotMigrations = {};

/// Thrown when a snapshot file cannot be used (SYNC-6.1-b); the caller
/// takes the previous snapshot or the journal.
final class SnapshotRejected implements Exception {
  const SnapshotRejected(this.reason);
  final String reason;
  @override
  String toString() => 'SnapshotRejected: $reason';
}

final Expando<InMemoryFileSystem> _vfsOf = Expando();
var _vfsCounter = 0;

// VFS names are global to the process (sqlite3_vfs_register) while the
// callbacks belong to one isolate: every isolate needs names of its own.
final String _isolateTag = Random().nextInt(1 << 32).toRadixString(16);
var _fileCounter = 0;

InMemoryFileSystem _vfs(CommonSqlite3 sqlite) {
  final existing = _vfsOf[sqlite];
  if (existing != null) return existing;
  final vfs = InMemoryFileSystem(
    name: 'mnemos-snap-$_isolateTag-${_vfsCounter++}',
  );
  sqlite.registerVirtualFileSystem(vfs);
  _vfsOf[sqlite] = vfs;
  return vfs;
}

/// Opens [bytes] as an in-memory SQLite file; the caller closes it with
/// [closeMemoryFile].
(CommonDatabase, String) _openMemoryFile(
  CommonSqlite3 sqlite, {
  Uint8List? bytes,
}) {
  final vfs = _vfs(sqlite);
  final path = '/snap-${_fileCounter++}.db';
  if (bytes != null) {
    vfs.fileData[path] = Uint8Buffer()..addAll(bytes);
  }
  final db = sqlite.open(path, vfs: vfs.name);
  db.execute('PRAGMA journal_mode = MEMORY');
  return (db, path);
}

Uint8List _closeAndTake(CommonSqlite3 sqlite, CommonDatabase db, String path) {
  db.close();
  final vfs = _vfs(sqlite);
  final buf = vfs.fileData.remove(path);
  return buf == null ? Uint8List(0) : Uint8List.fromList(buf);
}

void _closeAndDrop(CommonSqlite3 sqlite, CommonDatabase db, String path) {
  db.close();
  _vfs(sqlite).fileData.remove(path);
}

/// Builds the gzipped snapshot file of the confirmed state in [sql]
/// (SYNC-6.1-a). [createdAt] is the date of the message `applied_upto_msg`.
Uint8List buildSnapshotFile({
  required CommonSqlite3 sqlite,
  required Sql sql,
  required CryptoPrimitives crypto,
  required Uint8List createdBy,
  required int createdAt,
  required String appVersion,
}) {
  final (snap, path) = _openMemoryFile(sqlite);
  try {
    snap.execute('BEGIN');
    createSyncedTables(snap);
    for (final t in syncedTables) {
      final cols = t.columns.join(', ');
      final marks = List.filled(t.columns.length, '?').join(', ');
      final insert = snap.prepare(
        'INSERT INTO ${t.name}($cols) VALUES ($marks)',
      );
      try {
        final where = t.name == 'meta'
            ? ' WHERE key IN (${hashedMetaKeys.map((k) => "'$k'").join(', ')})'
            : '';
        for (final r in sql.select('SELECT $cols FROM ${t.name}$where')) {
          insert.execute([for (final c in t.columns) r[c]]);
        }
      } finally {
        insert.close();
      }
    }
    void meta(String k, Object? v) => snap.execute(
      'INSERT INTO meta(key, value) VALUES (?, ?)',
      [k, cborEncode(v)],
    );
    meta('schema_version', schemaVersion);
    meta('applied_upto_msg', sql.metaInt('applied_upto_msg', 0));
    meta('created_by', createdBy);
    meta('created_at', createdAt);
    meta('app_version', appVersion);
    meta('state_hash', sh.stateHash(sql, crypto));
    snap.execute('COMMIT');
  } catch (_) {
    _closeAndDrop(sqlite, snap, path);
    rethrow;
  }
  return gzipBytes(_closeAndTake(sqlite, snap, path));
}

/// What a snapshot says about itself.
final class SnapshotInfo {
  const SnapshotInfo({
    required this.schemaVersion,
    required this.rulesVersion,
    required this.keyVersion,
    required this.appliedUpto,
    required this.createdBy,
    required this.createdAt,
    required this.appVersion,
    required this.stateHash,
    this.channelEpoch = 0,
  });

  final int schemaVersion;
  final int rulesVersion;
  final int keyVersion;
  final int appliedUpto;
  final Uint8List createdBy;
  final int createdAt;
  final String appVersion;
  final Uint8List stateHash;

  /// `meta.channel_epoch` of the state (INDEX_SYNC_SPEC.md 12.6).
  final int channelEpoch;
}

/// An opened, checked snapshot file. Call [close] when done.
final class OpenedSnapshot {
  OpenedSnapshot._(this._sqlite, this.db, this._path, this.info);

  final CommonSqlite3 _sqlite;
  final CommonDatabase db;
  final String _path;
  final SnapshotInfo info;

  void close() => _closeAndDrop(_sqlite, db, _path);
}

/// Opens and checks a snapshot file (SYNC-6.1-b): known schema (older ones
/// are migrated, SYNC-9-a), supported rules version, and `state_hash`
/// recomputed from the tables equal to the recorded one.
OpenedSnapshot openSnapshotFile({
  required CommonSqlite3 sqlite,
  required CryptoPrimitives crypto,
  required Uint8List gz,
  Map<int, SnapshotMigration> migrations = snapshotMigrations,
  int targetSchema = schemaVersion,
}) {
  final Uint8List file;
  try {
    file = gunzipBounded(gz, maxSnapshotFileBytes);
  } on RecordFormatException catch (e) {
    throw SnapshotRejected('gzip: ${e.message}');
  }
  final (db, path) = _openMemoryFile(sqlite, bytes: file);
  try {
    final ok = db.select('PRAGMA quick_check').first.values.first;
    if (ok != 'ok') throw const SnapshotRejected('damaged SQLite file');
    // UTF-8 only (6.1): text order in state_hash depends on the encoding.
    final enc = db.select('PRAGMA encoding').first.values.first;
    if (enc != 'UTF-8') throw SnapshotRejected('encoding $enc');
    _checkSchemaObjects(db);
    final sql = Sql(db);
    try {
      Object? meta(String k) {
        try {
          return sql.meta(k);
        } on Object {
          throw SnapshotRejected('bad meta $k');
        }
      }

      final schema = meta('schema_version');
      if (schema is! int || schema < 1) {
        throw const SnapshotRejected('no schema_version');
      }
      if (schema > targetSchema) {
        throw SnapshotRejected('schema_version $schema is newer');
      }
      for (var v = schema; v < targetSchema; v++) {
        final step = migrations[v];
        if (step == null) throw SnapshotRejected('no migration from $v');
        db.execute('BEGIN');
        step(db);
        db.execute('COMMIT');
      }
      // The table list of section 3.1 is the one of this code's schema; a
      // test hook migrating to another target has its own tables.
      if (targetSchema == schemaVersion) _checkTables(db);
      // SYNC-6.1-c: the row is always there (SYNC-5.8-a); no "absent = 1".
      final rules = meta('rules_version');
      if (rules is! int) throw const SnapshotRejected('no rules_version');
      if (!supportedRulesVersions.contains(rules)) {
        throw SnapshotRejected('rules_version $rules');
      }
      final recorded = meta('state_hash');
      final upto = meta('applied_upto_msg');
      final by = meta('created_by');
      final at = meta('created_at');
      final app = meta('app_version');
      if (recorded is! Uint8List ||
          upto is! int ||
          by is! Uint8List ||
          at is! int ||
          app is! String) {
        throw const SnapshotRejected('incomplete meta');
      }
      final Uint8List actual;
      try {
        actual = sh.stateHash(sql, crypto);
      } on Object catch (e) {
        throw SnapshotRejected('tables do not match the schema: $e');
      }
      if (!crypto.constantTimeEquals(actual, recorded)) {
        throw const SnapshotRejected('state_hash differs from its tables');
      }
      return OpenedSnapshot._(
        sqlite,
        db,
        path,
        SnapshotInfo(
          schemaVersion: targetSchema,
          rulesVersion: rules,
          keyVersion: (meta('key_version') as int?) ?? 1,
          appliedUpto: upto,
          createdBy: by,
          createdAt: at,
          appVersion: app,
          stateHash: recorded,
          channelEpoch: (meta('channel_epoch') as int?) ?? 0,
        ),
      );
    } finally {
      sql.dispose();
    }
  } catch (_) {
    _closeAndDrop(sqlite, db, path);
    rethrow;
  }
}

/// SYNC-6.1-d (question Q14 of the independent reader), before anything
/// runs on the file: only tables and indexes; views, triggers and virtual
/// tables are refused (a trigger would run here during a migration).
void _checkSchemaObjects(CommonDatabase db) {
  for (final r in db.select('SELECT type, sql FROM sqlite_master')) {
    final type = r['type'] as String?;
    if (type == 'index') continue;
    if (type != 'table') {
      throw SnapshotRejected('unexpected schema object $type');
    }
    final sql = (r['sql'] as String? ?? '').trimLeft().toUpperCase();
    if (sql.startsWith('CREATE VIRTUAL')) {
      throw const SnapshotRejected('virtual table');
    }
  }
}

/// SYNC-6.1-d, after migrations: exactly the tables of section 3.1 (and
/// SQLite's own `sqlite_*` tables), ordinary rowid tables with the same
/// columns in the same order. REAL values are refused by the state hash.
void _checkTables(CommonDatabase db) {
  final expected = {for (final t in syncedTables) t.name: t};
  final seen = <String>{};
  for (final r in db.select(
    "SELECT name FROM sqlite_master WHERE type = 'table'",
  )) {
    final name = r['name'] as String? ?? '';
    if (name.startsWith('sqlite_')) continue;
    if (!expected.containsKey(name)) {
      throw const SnapshotRejected('unexpected table');
    }
    seen.add(name);
  }
  if (seen.length != expected.length) {
    throw const SnapshotRejected('missing table');
  }
  for (final r in db.select(
    "SELECT name, type, wr FROM pragma_table_list WHERE schema = 'main'",
  )) {
    final name = r['name'] as String? ?? '';
    if (!expected.containsKey(name)) continue;
    if (r['type'] != 'table' || r['wr'] != 0) {
      throw const SnapshotRejected('not an ordinary rowid table');
    }
  }
  for (final t in syncedTables) {
    final cols = [
      // table_xinfo, not table_info: generated columns are hidden from the
      // latter (hidden != 0 here) and are refused.
      for (final c in db.select(
        'SELECT name, hidden FROM pragma_table_xinfo(?)',
        [t.name],
      ))
        c['hidden'] == 0 ? c['name'] : null,
    ];
    if (cols.length != t.columns.length ||
        Iterable<int>.generate(cols.length)
            .any((i) => cols[i] != t.columns[i])) {
      throw const SnapshotRejected('columns differ from section 3.1');
    }
  }
}

/// Copies the synchronised tables of [snap] into the profile database
/// [profile] (already emptied by the caller, inside its transaction).
void copySnapshotTables(OpenedSnapshot snap, CommonDatabase profile) {
  for (final t in syncedTables) {
    final cols = t.columns.join(', ');
    final marks = List.filled(t.columns.length, '?').join(', ');
    final where = t.name == 'meta'
        ? ' WHERE key IN (${hashedMetaKeys.map((k) => "'$k'").join(', ')})'
        : '';
    final insert = profile.prepare(
      'INSERT INTO ${t.name}($cols) VALUES ($marks)',
    );
    try {
      for (final r in snap.db.select('SELECT $cols FROM ${t.name}$where')) {
        insert.execute([for (final c in t.columns) r[c]]);
      }
    } finally {
      insert.close();
    }
  }
}

/// Hex of a snapshot's `state_hash` (diagnostics).
String snapshotHashHex(SnapshotInfo i) => hexOf(i.stateHash);
