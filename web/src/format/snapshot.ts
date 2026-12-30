// Index snapshot (INDEX_SYNC_SPEC.md 6.1, 6.6; CRYPTO_SPEC.md 9): gzip of a SQLite file
// with the synced tables of section 3.1. The reader checks the file (UTF-8, one gzip
// member, the table set) and recomputes state_hash.
import { compareBytes, concat, fail, utf8 } from './bytes';
import { CborValue, decodeCbor, encodeCbor } from './cbor';
import { gunzipSingle } from './gzip';
import { blake2b256, ctEqual } from './primitives';
import { SqliteFile, SqlValue } from './sqlite';

/** Synced tables in the order of section 3.1, with columns and primary key (SYNC-6.6-a). */
export const SYNCED_TABLES: { name: string; columns: string[]; pk: string[] }[] = [
  {
    name: 'objects',
    columns: ['object_id', 'type', 'fk', 'size', 'cid', 'mime', 'padded', 'part_msg_ids', 'part_hashes', 'container', 'container_off', 'container_len', 'created_at', 'created_by', 'state', 'unref_since_msg', 'repacked'],
    pk: ['object_id'],
  },
  {
    name: 'nodes',
    columns: ['node_id', 'parent_id', 'kind', 'name', 'name_key', 'object_id', 'target_id', 'created_at', 'modified_at', 'starred', 'color', 'description', 'hidden', 'archived', 'trashed_at', 'purged', 'conflict_of', 'purged_place', 'bin_from'],
    pk: ['node_id'],
  },
  { name: 'versions', columns: ['node_id', 'object_id', 'created_at', 'created_by'], pk: ['node_id', 'object_id'] },
  { name: 'conflicts', columns: ['node_id', 'object_id', 'detected_at'], pk: ['node_id', 'object_id'] },
  {
    name: 'media',
    columns: ['object_id', 'taken_at', 'taken_at_orig', 'width', 'height', 'duration_ms', 'orientation', 'lat_e7', 'lon_e7', 'lat_orig_e7', 'lon_orig_e7', 'camera', 'live_pair_id'],
    pk: ['object_id'],
  },
  { name: 'thumbs', columns: ['object_id', 'size_class', 'pack_id', 'idx'], pk: ['object_id', 'size_class'] },
  { name: 'texts', columns: ['object_id', 'pack_id', 'idx'], pk: ['object_id'] },
  { name: 'albums', columns: ['album_id', 'name', 'cover_node', 'sort', 'created_at', 'deleted'], pk: ['album_id'] },
  { name: 'album_items', columns: ['album_id', 'node_id', 'added_at'], pk: ['album_id', 'node_id'] },
  {
    name: 'shares',
    columns: ['share_id', 'kind', 'live', 'mfk', 'password', 'link_key', 'manifest_object', 'manifest_msg_id', 'invite_hash', 'share_msg_ids', 'node_ids', 'revision', 'revision_owner', 'created_at', 'expires_at', 'revoked_at', 'lost', 'title', 'note', 'owner', 'allow_save', 'updated_at', 'revision_at', 'published_revision'],
    pk: ['share_id'],
  },
  { name: 'received_shares', columns: ['link', 'title', 'sender_chat_id', 'opened_at', 'state'], pk: ['link'] },
  {
    name: 'devices',
    columns: ['device_id', 'name', 'platform', 'app_version', 'rules_max', 'registered_at', 'last_seen_msg', 'last_seen_at', 'retired'],
    pk: ['device_id'],
  },
  {
    name: 'transfers',
    columns: ['send_id', 'from_device', 'to_device', 'kind', 'object_id', 'name', 'text', 'sent_at', 'done'],
    pk: ['send_id'],
  },
  {
    name: 'mirrors',
    columns: ['mirror_id', 'kind', 'owner_device', 'enabled', 'target', 'filter', 'seen_upto_msg', 'seen_at'],
    pk: ['mirror_id'],
  },
  { name: 'synced_settings', columns: ['scope', 'key', 'value'], pk: ['scope', 'key'] },
  { name: 'meta', columns: ['key', 'value'], pk: ['key'] },
];

/** meta rows that enter state_hash (SYNC-6.6-a). */
export const HASHED_META = new Set([
  'rules_version',
  'seen_ops',
  'history_start_msg',
  'history_compact_msg',
  'key_version',
  'keys_hash',
  'reencrypt_progress',
  'channel_epoch',
]);

export const KNOWN_SCHEMA_VERSION = 1;
export const KNOWN_RULES_VERSIONS = new Set([1]);

/** SQLite order of values: NULL < INTEGER < TEXT (UTF-8 bytes) < BLOB. */
function rank(v: SqlValue): number {
  return v === null ? 0 : typeof v === 'number' ? 1 : typeof v === 'string' ? 2 : 3;
}

export function compareSql(a: SqlValue, b: SqlValue): number {
  const r = rank(a) - rank(b);
  if (r !== 0) return r;
  if (typeof a === 'number' && typeof b === 'number') return a - b;
  if (typeof a === 'string' && typeof b === 'string') return compareBytes(utf8(a), utf8(b));
  if (a instanceof Uint8Array && b instanceof Uint8Array) return compareBytes(a, b);
  return 0;
}

export interface Snapshot {
  file: SqliteFile;
  meta: Map<string, CborValue>;
  tables: Map<string, SqlValue[][]>;
  stateHash: Uint8Array;
}

/**
 * SYNC-6.1-d: only the tables of section 3.1 (plus SQLite's own `sqlite_…`), ordinary
 * rowid tables, no views or triggers; indexes are allowed. Columns are checked by
 * readSyncedTables; REAL values are refused by the SQLite reader.
 */
export function checkSchemaObjects(file: SqliteFile): void {
  const synced = new Set(SYNCED_TABLES.map((t) => t.name));
  for (const o of file.schema) {
    if (o.type === 'index') continue;
    // SQLite's own tables (sqlite_sequence, sqlite_stat1…); a view or trigger by that name is not.
    if (o.type === 'table' && o.name.startsWith('sqlite_')) continue;
    if (o.type !== 'table') fail('snap-schema-object', `${o.type} ${o.name}`);
    if (!synced.has(o.name)) fail('snap-extra-table', o.name);
    if (o.sql === null || /^\s*CREATE\s+VIRTUAL\b/i.test(o.sql)) fail('snap-virtual-table', o.name);
    if (file.tables.get(o.name)?.withoutRowid) fail('snap-without-rowid', o.name);
  }
}

/** Reads the synced tables, checking that each has exactly the columns of section 3.1. */
export function readSyncedTables(file: SqliteFile): Map<string, SqlValue[][]> {
  checkSchemaObjects(file);
  const out = new Map<string, SqlValue[][]>();
  for (const t of SYNCED_TABLES) {
    const tbl = file.tables.get(t.name) ?? fail('snap-missing-table', t.name);
    if (tbl.columns.join(',') !== t.columns.join(',')) fail('snap-columns', t.name);
    const rows = file.rows(t.name);
    const pk = t.pk.map((c) => t.columns.indexOf(c));
    rows.sort((a, b) => {
      for (const i of pk) {
        const c = compareSql(a[i]!, b[i]!);
        if (c !== 0) return c;
      }
      return 0;
    });
    out.set(t.name, rows);
  }
  return out;
}

/**
 * state_hash = BLAKE2b-256("mnemos-state-v1" || CBOR([[table, [row…]]…])) (SYNC-6.6-a).
 * meta keeps only the rows of HASHED_META; its value (a CBOR blob in the database) enters
 * the hash as a CBOR byte string (finding H1 in docs/reviews/TS_READER.md).
 */
export function stateHash(tables: Map<string, SqlValue[][]>): Uint8Array {
  const doc: CborValue[] = SYNCED_TABLES.map((t) => {
    let rows = tables.get(t.name) ?? [];
    if (t.name === 'meta') rows = rows.filter((r) => HASHED_META.has(r[0] as string));
    return [t.name, rows as CborValue[][]];
  });
  return blake2b256(concat(utf8('mnemos-state-v1'), encodeCbor(doc)));
}

/** Opens a snapshot from its gzip plaintext (the object of type 2 without padding). */
export function readSnapshot(gz: Uint8Array): Snapshot {
  const db = gunzipSingle(gz); // exactly one gzip member (6.1)
  const file = new SqliteFile(db); // UTF-8 only
  const tables = readSyncedTables(file);
  const meta = new Map<string, CborValue>();
  for (const [k, v] of tables.get('meta')!) {
    if (typeof k !== 'string' || !(v instanceof Uint8Array)) fail('snap-meta');
    meta.set(k, decodeCbor(v));
  }
  const sv = meta.get('schema_version');
  if (typeof sv !== 'number' || sv > KNOWN_SCHEMA_VERSION) fail('snap-schema-version'); // SYNC-6.1-b
  // SYNC-6.1-c (question Q13): the rules_version row is always there.
  const rv = meta.get('rules_version');
  if (typeof rv !== 'number' || !KNOWN_RULES_VERSIONS.has(rv)) fail('snap-rules-version');
  const recorded = meta.get('state_hash');
  if (!(recorded instanceof Uint8Array) || recorded.length !== 32) fail('snap-state-hash');
  const h = stateHash(tables);
  if (!ctEqual(h, recorded)) fail('snap-state-hash-mismatch');
  return { file, meta, tables, stateHash: h };
}
