/// Local database of one profile (INDEX_SYNC_SPEC.md, section 3).
///
/// The core works on `package:sqlite3` directly (SQLCipher through the
/// workspace build hook): applying operations must be synchronous and
/// deterministic, and the convergence tests run thousands of in-memory
/// replicas. The UI layer can open the same database through Drift later.
library;

import 'package:sqlite3/common.dart';

import '../format/cbor.dart';

/// `meta.schema_version` written by this code (section 9).
const int schemaVersion = 1;

/// A synchronised table: name, columns in declaration order, primary key.
/// The order of [syncedTables] and of the columns is part of `state_hash`
/// (SYNC-6.6-a): never reorder, only append in a new rules version.
final class SyncedTable {
  const SyncedTable(this.name, this.columns, this.primaryKey);

  final String name;
  final List<String> columns;
  final List<String> primaryKey;
}

/// Synchronised tables of section 3.1, in the order of the specification.
const List<SyncedTable> syncedTables = [
  SyncedTable(
    'objects',
    [
      'object_id', 'type', 'fk', 'size', 'cid', 'mime', 'padded', //
      'part_msg_ids', 'part_hashes', 'container', 'container_off',
      'container_len', 'created_at', 'created_by', 'state', 'unref_since_msg',
      'repacked',
    ],
    ['object_id'],
  ),
  SyncedTable(
    'nodes',
    [
      'node_id', 'parent_id', 'kind', 'name', 'name_key', 'object_id', //
      'target_id', 'created_at', 'modified_at', 'starred', 'color',
      'description', 'hidden', 'archived', 'trashed_at', 'purged',
      'conflict_of', 'purged_place', 'bin_from',
    ],
    ['node_id'],
  ),
  SyncedTable(
    'versions',
    [
      'node_id', 'object_id', 'created_at', 'created_by', //
    ],
    ['node_id', 'object_id'],
  ),
  SyncedTable(
    'conflicts',
    [
      'node_id', 'object_id', 'detected_at', //
    ],
    ['node_id', 'object_id'],
  ),
  SyncedTable(
    'media',
    [
      'object_id', 'taken_at', 'taken_at_orig', 'width', 'height', //
      'duration_ms', 'orientation', 'lat_e7', 'lon_e7', 'lat_orig_e7',
      'lon_orig_e7', 'camera', 'live_pair_id',
    ],
    ['object_id'],
  ),
  SyncedTable(
    'thumbs',
    [
      'object_id', 'size_class', 'pack_id', 'idx', //
    ],
    ['object_id', 'size_class'],
  ),
  SyncedTable('texts', ['object_id', 'pack_id', 'idx'], ['object_id']),
  SyncedTable(
    'albums',
    [
      'album_id', 'name', 'cover_node', 'sort', 'created_at', 'deleted', //
    ],
    ['album_id'],
  ),
  SyncedTable(
    'album_items',
    [
      'album_id', 'node_id', 'added_at', //
    ],
    ['album_id', 'node_id'],
  ),
  SyncedTable(
    'shares',
    [
      'share_id', 'kind', 'live', 'mfk', 'password', 'link_key', //
      'manifest_object', 'manifest_msg_id', 'invite_hash', 'share_msg_ids',
      'node_ids', 'revision', 'revision_owner', 'created_at', 'expires_at',
      'revoked_at', 'lost', 'title', 'note', 'owner', 'allow_save',
      'updated_at', 'revision_at', 'published_revision',
    ],
    ['share_id'],
  ),
  SyncedTable(
    'received_shares',
    [
      'link', 'title', 'sender_chat_id', 'opened_at', 'state', //
    ],
    ['link'],
  ),
  SyncedTable(
    'devices',
    [
      'device_id', 'name', 'platform', 'app_version', 'rules_max', //
      'registered_at', 'last_seen_msg', 'last_seen_at', 'retired',
    ],
    ['device_id'],
  ),
  SyncedTable(
    'transfers',
    [
      'send_id', 'from_device', 'to_device', 'kind', 'object_id', 'name', //
      'text', 'sent_at', 'done',
    ],
    ['send_id'],
  ),
  SyncedTable(
    'mirrors',
    [
      'mirror_id', 'kind', 'owner_device', 'enabled', 'target', 'filter', //
      'seen_upto_msg', 'seen_at',
    ],
    ['mirror_id'],
  ),
  SyncedTable('synced_settings', ['scope', 'key', 'value'], ['scope', 'key']),
  SyncedTable('meta', ['key', 'value'], ['key']),
];

/// `meta` keys that apply changes and that therefore enter `state_hash`
/// (SYNC-6.6-a). Positional and local keys stay out.
const List<String> hashedMetaKeys = [
  'channel_epoch',
  'history_compact_msg',
  'history_start_msg',
  'key_version',
  'keys_hash',
  'reencrypt_progress',
  'rules_version',
  'seen_ops',
];

const _syncedDdl = '''
CREATE TABLE objects (
  object_id BLOB PRIMARY KEY, type INTEGER NOT NULL, fk BLOB NOT NULL,
  size INTEGER NOT NULL, cid BLOB, mime TEXT,
  padded INTEGER NOT NULL DEFAULT 0, part_msg_ids BLOB NOT NULL,
  part_hashes BLOB NOT NULL, container BLOB, container_off INTEGER,
  container_len INTEGER, created_at INTEGER NOT NULL,
  created_by BLOB NOT NULL, state INTEGER NOT NULL DEFAULT 0,
  unref_since_msg INTEGER, repacked INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX objects_cid ON objects(cid);
CREATE INDEX objects_size ON objects(size);
CREATE INDEX objects_container ON objects(container);
CREATE TABLE nodes (
  node_id BLOB PRIMARY KEY, parent_id BLOB, kind INTEGER NOT NULL,
  name TEXT NOT NULL, name_key TEXT NOT NULL, object_id BLOB, target_id BLOB,
  created_at INTEGER NOT NULL, modified_at INTEGER NOT NULL,
  starred INTEGER NOT NULL DEFAULT 0, color INTEGER, description TEXT,
  hidden INTEGER NOT NULL DEFAULT 0, archived INTEGER NOT NULL DEFAULT 0,
  trashed_at INTEGER, purged INTEGER NOT NULL DEFAULT 0, conflict_of BLOB,
  purged_place BLOB, bin_from INTEGER
);
CREATE INDEX nodes_parent ON nodes(parent_id, name_key);
CREATE INDEX nodes_object ON nodes(object_id);
CREATE TABLE versions (
  node_id BLOB NOT NULL, object_id BLOB NOT NULL, created_at INTEGER NOT NULL,
  created_by BLOB NOT NULL, PRIMARY KEY (node_id, object_id)
);
CREATE INDEX versions_object ON versions(object_id);
CREATE TABLE conflicts (
  node_id BLOB NOT NULL, object_id BLOB NOT NULL,
  detected_at INTEGER NOT NULL, PRIMARY KEY (node_id, object_id)
);
CREATE TABLE media (
  object_id BLOB PRIMARY KEY, taken_at INTEGER, taken_at_orig INTEGER,
  width INTEGER, height INTEGER, duration_ms INTEGER, orientation INTEGER,
  lat_e7 INTEGER, lon_e7 INTEGER, lat_orig_e7 INTEGER, lon_orig_e7 INTEGER,
  camera TEXT, live_pair_id BLOB
);
CREATE INDEX media_taken ON media(taken_at);
CREATE TABLE thumbs (
  object_id BLOB NOT NULL, size_class INTEGER NOT NULL, pack_id BLOB NOT NULL,
  idx INTEGER NOT NULL, PRIMARY KEY (object_id, size_class)
);
CREATE INDEX thumbs_pack ON thumbs(pack_id);
CREATE TABLE texts (
  object_id BLOB PRIMARY KEY, pack_id BLOB NOT NULL, idx INTEGER NOT NULL
);
CREATE INDEX texts_pack ON texts(pack_id);
CREATE TABLE albums (
  album_id BLOB PRIMARY KEY, name TEXT NOT NULL, cover_node BLOB,
  sort INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL,
  deleted INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE album_items (
  album_id BLOB NOT NULL, node_id BLOB NOT NULL, added_at INTEGER NOT NULL,
  PRIMARY KEY (album_id, node_id)
);
CREATE INDEX album_items_node ON album_items(node_id);
CREATE TABLE shares (
  share_id BLOB PRIMARY KEY, kind TEXT NOT NULL,
  live INTEGER NOT NULL DEFAULT 0, mfk BLOB NOT NULL,
  password INTEGER NOT NULL DEFAULT 0, link_key TEXT, manifest_object BLOB,
  manifest_msg_id INTEGER, invite_hash TEXT, share_msg_ids BLOB NOT NULL,
  node_ids BLOB NOT NULL, revision INTEGER NOT NULL DEFAULT 0,
  revision_owner BLOB, created_at INTEGER NOT NULL, expires_at INTEGER,
  revoked_at INTEGER, lost INTEGER NOT NULL DEFAULT 0, title TEXT, note TEXT,
  owner TEXT, allow_save INTEGER NOT NULL DEFAULT 0, updated_at INTEGER,
  revision_at INTEGER, published_revision INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE received_shares (
  link TEXT PRIMARY KEY, title TEXT, sender_chat_id INTEGER,
  opened_at INTEGER NOT NULL, state INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE devices (
  device_id BLOB PRIMARY KEY, name TEXT NOT NULL, platform TEXT NOT NULL,
  app_version TEXT, rules_max INTEGER, registered_at INTEGER NOT NULL,
  last_seen_msg INTEGER, last_seen_at INTEGER,
  retired INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE transfers (
  send_id BLOB PRIMARY KEY, from_device BLOB NOT NULL, to_device BLOB NOT NULL,
  kind INTEGER NOT NULL, object_id BLOB, name TEXT, text TEXT,
  sent_at INTEGER NOT NULL, done INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX transfers_object ON transfers(object_id);
CREATE TABLE mirrors (
  mirror_id BLOB PRIMARY KEY, kind INTEGER NOT NULL, owner_device BLOB NOT NULL,
  enabled INTEGER NOT NULL, target BLOB, filter BLOB, seen_upto_msg INTEGER,
  seen_at INTEGER
);
CREATE TABLE synced_settings (
  scope TEXT NOT NULL, key TEXT NOT NULL, value BLOB,
  PRIMARY KEY (scope, key)
);
CREATE TABLE meta (key TEXT PRIMARY KEY, value BLOB);
''';

/// Local tables of section 3.2 (never in a snapshot or `state_hash`).
/// Queues and caches that belong to later stages get their columns there;
/// the ones the journal engine needs are complete.
const _localDdl = '''
CREATE TABLE pending_ops (
  local_id INTEGER PRIMARY KEY AUTOINCREMENT,
  op BLOB NOT NULL,
  queued_at INTEGER NOT NULL,
  seq INTEGER,
  grp INTEGER
);
CREATE INDEX pending_ops_seq ON pending_ops(seq);
CREATE TABLE pending_records (
  seq INTEGER PRIMARY KEY,
  state INTEGER NOT NULL,
  sent_msg_id INTEGER,
  block BLOB
);
CREATE TABLE sync_state (key TEXT PRIMARY KEY, value BLOB);
CREATE TABLE seq_gaps (
  dev BLOB NOT NULL, seq INTEGER NOT NULL, since_date INTEGER NOT NULL,
  PRIMARY KEY (dev, seq)
);
CREATE TABLE action_log (
  msg_id INTEGER NOT NULL, op_index INTEGER NOT NULL, type TEXT NOT NULL,
  dev BLOB NOT NULL, date INTEGER NOT NULL, subject BLOB,
  PRIMARY KEY (msg_id, op_index)
);
CREATE TABLE upload_queue (id INTEGER PRIMARY KEY AUTOINCREMENT, item BLOB NOT NULL);
CREATE TABLE download_queue (id INTEGER PRIMARY KEY AUTOINCREMENT, item BLOB NOT NULL);
CREATE TABLE local_assets (
  asset_key TEXT PRIMARY KEY, cid BLOB, node_id BLOB
);
CREATE TABLE backup_rules (rule_id INTEGER PRIMARY KEY AUTOINCREMENT, rule BLOB NOT NULL);
CREATE TABLE cache_entries (
  object_id BLOB NOT NULL, kind INTEGER NOT NULL, path TEXT NOT NULL,
  last_used INTEGER NOT NULL, PRIMARY KEY (object_id, kind)
);
CREATE TABLE mirror_state (mirror_id BLOB NOT NULL, key TEXT NOT NULL,
  value BLOB, PRIMARY KEY (mirror_id, key));
CREATE VIRTUAL TABLE fts_names USING fts5(
  name, node_id UNINDEXED, tokenize='unicode61 remove_diacritics 2'
);
''';

/// Local tables added in stage 2c (INDEX_SYNC_SPEC.md 3.2). Created with
/// IF NOT EXISTS, so a database made by an older build gets them too.
const _localDdl2c = '''
CREATE TABLE IF NOT EXISTS integrity_marks (
  object_id BLOB PRIMARY KEY, missing_parts INTEGER NOT NULL,
  noticed_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS msg_dates (
  msg_id INTEGER PRIMARY KEY, date INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS key_rotations (
  msg_id INTEGER PRIMARY KEY, key_version INTEGER NOT NULL,
  date INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS channel_snapshots (
  object_id BLOB NOT NULL, part_index INTEGER NOT NULL,
  part_count INTEGER NOT NULL, msg_id INTEGER NOT NULL, size INTEGER NOT NULL,
  part_hash BLOB NOT NULL, fk_wrapped BLOB NOT NULL,
  key_version INTEGER NOT NULL, applied_upto INTEGER, bad INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (object_id, part_index)
);
CREATE TABLE IF NOT EXISTS journal_blocks (
  record_msg INTEGER NOT NULL, part_msg INTEGER NOT NULL,
  PRIMARY KEY (record_msg, part_msg)
);
CREATE TABLE IF NOT EXISTS part_deletions (msg_id INTEGER PRIMARY KEY);
CREATE TABLE IF NOT EXISTS own_parts (
  msg_id INTEGER PRIMARY KEY, object_id BLOB NOT NULL,
  part_index INTEGER NOT NULL, key_version INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS verified_objects (
  object_id BLOB PRIMARY KEY, at_msg INTEGER NOT NULL, cid_ok INTEGER NOT NULL
);
''';

/// Local tables added in stage 2d (INDEX_SYNC_SPEC.md 3.2): traffic of
/// the transfer queues by day, network type and direction.
const _localDdl2d = '''
CREATE TABLE IF NOT EXISTS traffic_stats (
  day INTEGER NOT NULL, network INTEGER NOT NULL, direction INTEGER NOT NULL,
  bytes INTEGER NOT NULL, PRIMARY KEY (day, network, direction)
);
''';

/// Local tables added in stage 2e (INDEX_SYNC_SPEC.md 3.2, 12): the local
/// copy of mirror maps, own confirmed records kept for a channel switch
/// (SYNC-12.6-e) and the positions of applied `object.gc` (SYNC-12.1-c).
const _localDdl2e = '''
CREATE TABLE IF NOT EXISTS mirror_entries (
  mirror_id BLOB NOT NULL, orig_msg INTEGER NOT NULL, orig_date INTEGER NOT NULL,
  kind INTEGER NOT NULL, loc BLOB, object_id BLOB, part_index INTEGER,
  obj_type INTEGER, removed INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (mirror_id, orig_msg)
);
CREATE INDEX IF NOT EXISTS mirror_entries_object
  ON mirror_entries(mirror_id, object_id);
CREATE TABLE IF NOT EXISTS mirror_blocks (
  mirror_id BLOB NOT NULL, record_msg INTEGER NOT NULL,
  part_msg INTEGER NOT NULL, PRIMARY KEY (mirror_id, record_msg, part_msg)
);
CREATE TABLE IF NOT EXISTS own_records (
  seq INTEGER PRIMARY KEY, msg_id INTEGER NOT NULL, ops BLOB NOT NULL
);
CREATE TABLE IF NOT EXISTS gc_msgs (
  object_id BLOB PRIMARY KEY, msg_id INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS mirror_moves (
  new_id BLOB NOT NULL, old_id BLOB NOT NULL, PRIMARY KEY (new_id, old_id)
);
CREATE INDEX IF NOT EXISTS mirror_moves_old ON mirror_moves(old_id);
CREATE TABLE IF NOT EXISTS mirror_before (
  object_id BLOB NOT NULL, unit BLOB NOT NULL, node_id BLOB, created_at INTEGER
);
CREATE INDEX IF NOT EXISTS mirror_before_object ON mirror_before(object_id);
''';

/// Creates the synchronised tables of section 3.1 in [db] (a profile
/// database or the separate file of a snapshot, SYNC-6.1-a).
void createSyncedTables(CommonDatabase db) => db.execute(_syncedDdl);

/// Creates the schema of a new profile database (idempotent: an existing
/// database with the current version is left as it is).
void createSchema(CommonDatabase db) {
  final existing = db.select(
    "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'meta'",
  );
  if (existing.isNotEmpty) {
    _addContainerPlace(db);
    _addPurgedPlace(db);
    _addBinFrom(db);
    _addPendingGroups(db);
    db.execute(_localDdl2c);
    db.execute(_localDdl2d);
    db.execute(_localDdl2e);
    _addQueued(db);
    seedSyncedState(db);
    return;
  }
  db.execute('BEGIN');
  try {
    db.execute(_syncedDdl);
    db.execute(_localDdl);
    db.execute(_localDdl2c);
    db.execute(_localDdl2d);
    db.execute(_localDdl2e);
    _addQueued(db);
    _addPendingGroups(db);
    db.execute(
      "INSERT INTO sync_state(key, value) VALUES ('schema_version', ?)",
      [schemaVersion],
    );
    seedSyncedState(db);
    db.execute('COMMIT');
  } catch (_) {
    db.execute('ROLLBACK');
    rethrow;
  }
}

/// A profile made before containers (stage 2, session 2 of 3) has
/// `objects` without `container_off` and `container_len` (section 3.1), one
/// made before 3b-3 without `repacked` (SYNC-7.3-d).
/// Idempotent; the column order of the profile table is not part of the
/// state: hashes and snapshots name the columns (SYNC-6.6-a, SYNC-6.1-d).
void _addContainerPlace(CommonDatabase db) {
  final have = {
    for (final r in db.select("SELECT name FROM pragma_table_info('objects')"))
      r['name'],
  };
  for (final c in ['container_off', 'container_len']) {
    if (!have.contains(c)) {
      db.execute('ALTER TABLE objects ADD COLUMN $c INTEGER');
    }
  }
  if (!have.contains('repacked')) {
    db.execute(
      'ALTER TABLE objects ADD COLUMN repacked INTEGER NOT NULL DEFAULT 0',
    );
  }
  db.execute(
    'CREATE INDEX IF NOT EXISTS objects_container ON objects(container)',
  );
  // SYNC-10-f: files without `c` are looked up by size.
  db.execute('CREATE INDEX IF NOT EXISTS objects_size ON objects(size)');
}

/// SYNC-5.3-p: a profile made before the place of tombstones; the old ones
/// stay without it. Idempotent.
void _addPurgedPlace(CommonDatabase db) {
  final have = db.select(
    "SELECT 1 FROM pragma_table_info('nodes') WHERE name = 'purged_place'",
  );
  if (have.isEmpty) {
    db.execute('ALTER TABLE nodes ADD COLUMN purged_place BLOB');
  }
}

/// SYNC-5.3-b: a profile made before the start of the trash term counts it
/// from the date of the trash. Idempotent.
void _addBinFrom(CommonDatabase db) {
  final have = db.select(
    "SELECT 1 FROM pragma_table_info('nodes') WHERE name = 'bin_from'",
  );
  if (have.isEmpty) {
    db.execute('ALTER TABLE nodes ADD COLUMN bin_from INTEGER');
    db.execute('UPDATE nodes SET bin_from = trashed_at WHERE purged = 0');
  }
}

/// SYNC-4.5-h: registration records of a container are queued as groups
/// (`pending_ops.grp`), each sealed alone into one record; `pending_groups`
/// keeps the container and the date of its message for the 12-hour limit.
/// Idempotent: a profile made before the writer gets the column and table.
void _addPendingGroups(CommonDatabase db) {
  final have = {
    for (final r in db.select(
      "SELECT name FROM pragma_table_info('pending_ops')",
    ))
      r['name'],
  };
  if (!have.contains('grp')) {
    db.execute('ALTER TABLE pending_ops ADD COLUMN grp INTEGER');
  }
  if (!have.contains('node')) {
    // SYNC-4.3-g, item 5: the file a `media.edit` was made on.
    db.execute('ALTER TABLE pending_ops ADD COLUMN node BLOB');
  }
  db.execute(
    'CREATE TABLE IF NOT EXISTS pending_groups ('
    'grp INTEGER PRIMARY KEY AUTOINCREMENT, container BLOB NOT NULL, '
    'msg_date INTEGER NOT NULL)',
  );
  final groupCols = {
    for (final r in db.select(
      "SELECT name FROM pragma_table_info('pending_groups')",
    ))
      r['name'],
  };
  if (!groupCols.contains('sent_local')) {
    // SYNC-4.5-h: device time when the container send returned.
    db.execute('ALTER TABLE pending_groups ADD COLUMN sent_local INTEGER');
  }
  if (!groupCols.contains('adoption')) {
    // SYNC-10-e: set for a group queued by an adoption or a recovery.
    db.execute('ALTER TABLE pending_groups ADD COLUMN adoption BLOB');
  }
  // SYNC-7.3-c: the container a nested file was checked in; the check
  // counts only while it is the file's `objects.container`.
  final verifiedCols = {
    for (final r in db.select(
      "SELECT name FROM pragma_table_info('verified_objects')",
    ))
      r['name'],
  };
  if (!verifiedCols.contains('container')) {
    db.execute('ALTER TABLE verified_objects ADD COLUMN container BLOB');
  }
  // CRYPTO-4.5-g: the key version a re-sealed caption was sent with; NULL
  // while the caption is the one that was sent.
  final partCols = {
    for (final r in db.select(
      "SELECT name FROM pragma_table_info('own_parts')",
    ))
      r['name'],
  };
  if (!partCols.contains('sent_version')) {
    db.execute('ALTER TABLE own_parts ADD COLUMN sent_version INTEGER');
  }
  // SYNC-4.3-e, SYNC-4.3-f: objects this device began to send, and those
  // it abandoned (new keys after a send that may have arrived).
  db.execute(
    'CREATE TABLE IF NOT EXISTS own_uploads ('
    'object_id BLOB PRIMARY KEY, abandoned INTEGER NOT NULL DEFAULT 0)',
  );
  // SYNC-4.3-g: the hash of the FK of the upload, and the object a
  // re-encryption replaces; `moved`: where a later `object.reencrypt` took
  // the files of an object of such a pair.
  final uploadCols = {
    for (final r in db.select(
      "SELECT name FROM pragma_table_info('own_uploads')",
    ))
      r['name'],
  };
  for (final c in const ['fk_hash', 'replaces', 'moved']) {
    if (!uploadCols.contains(c)) {
      db.execute('ALTER TABLE own_uploads ADD COLUMN $c BLOB');
    }
  }
  if (!uploadCols.contains('adopted')) {
    // SYNC-4.3-g, item 5: the new object was registered past its
    // `object.reencrypt` (2: its duplicate documents are queued too).
    db.execute(
      'ALTER TABLE own_uploads ADD COLUMN adopted INTEGER NOT NULL DEFAULT 0',
    );
  }
}

/// SYNC-12.6-e: when each operation of an own record was queued (CBOR list,
/// device clock); NULL in a record confirmed before the column. Idempotent.
void _addQueued(CommonDatabase db) {
  final have = db.select(
    "SELECT 1 FROM pragma_table_info('own_records') WHERE name = 'queued'",
  );
  if (have.isEmpty) {
    db.execute('ALTER TABLE own_records ADD COLUMN queued BLOB');
  }
}

/// Rows every synchronised state has from the start (SYNC-5.8-a, format
/// change of 15.12.2026 by question Q13 of the independent reader):
/// `meta.rules_version = 1`, so it is always in `state_hash` and in every
/// snapshot. Idempotent; never lowers an upgraded version.
void seedSyncedState(CommonDatabase db) => db.execute(
  "INSERT OR IGNORE INTO meta(key, value) VALUES ('rules_version', ?)",
  [cborEncode(1)],
);

/// Deletes the synchronised state (rebuild from scratch, SYNC-6.6-a reaction)
/// and the local tables derived from it. Pending own operations stay.
void clearSyncedState(CommonDatabase db) {
  for (final t in syncedTables) {
    db.execute('DELETE FROM ${t.name}');
  }
  db.execute('DELETE FROM action_log');
  db.execute('DELETE FROM seq_gaps');
  db.execute('DELETE FROM fts_names');
  // SYNC-10-e: containers whose files all had rows.
  db.execute("DELETE FROM sync_state WHERE key = 'whole_containers'");
  // msg_dates, key_rotations and journal_blocks are facts about the channel
  // (dates, winning rotations, which records use which block parts) that a
  // snapshot cannot give back: they survive loads and rebuilds.
}

/// Local tables that hold message ids of the bound channel. They are
/// cleared when the profile moves to a channel of a new epoch (SYNC-12.6-e):
/// the ids mean nothing there.
const List<String> channelPositionTables = [
  'msg_dates',
  'key_rotations',
  'journal_blocks',
  'channel_snapshots',
  'part_deletions',
  'own_parts',
  'verified_objects',
  'seq_gaps',
  'action_log',
  'gc_msgs',
  'own_records',
  'mirror_entries',
  'mirror_blocks',
  'mirror_moves',
  'mirror_before',
  'mirror_state',
];
