// Snapshot v1 of the compatibility corpus (SYNC-6.1-a, 6.1-b, 6.6-a): own SQLite reader.
import { beforeAll, describe, expect, it } from 'vitest';
import { concat, fromBase64, toHex } from '../../src/format/bytes';
import { initSodium } from '../../src/format/primitives';
import { gunzipSingle } from '../../src/format/gzip';
import { readSnapshot, SYNCED_TABLES } from '../../src/format/snapshot';
import { SqliteFile } from '../../src/format/sqlite';
import { gzip, V } from './vectors';

beforeAll(initSodium);
const S = V.corpusSnapshot;
const gz = fromBase64(S.snapshot_gz);

describe('snapshot-v1-schema1', () => {
  it('opens; state_hash recomputed equals the recorded one and the journal hash', () => {
    const s = readSnapshot(gz);
    expect(toHex(s.stateHash)).toBe(S.state_hash);
    expect(S.state_hash).toBe(V.corpusAllOps.expect.final_state_hash);
    expect(s.meta.get('schema_version')).toBe(S.schema_version);
    expect(s.meta.get('applied_upto_msg')).toBe(S.applied_upto_msg);
    expect(s.meta.get('key_version')).toBe(V.corpusAllOps.expect.key_version);
  });
  it('SYNC-5.3-p: every tombstone has its place of 16 bytes, other nodes have none', () => {
    const cols = SYNCED_TABLES.find((t) => t.name === 'nodes')!.columns;
    const nodes = readSnapshot(gz).tables.get('nodes')!;
    const purged = nodes.filter((r) => r[cols.indexOf('purged')] === 1);
    expect(purged.length).toBeGreaterThan(0);
    for (const r of nodes) {
      const place = r[cols.indexOf('purged_place')];
      if (purged.includes(r)) expect((place as Uint8Array).length).toBe(16);
      else expect(place).toBeNull();
    }
  });
  it('holds only synced tables (no local tables)', () => {
    const f = new SqliteFile(gunzipSingle(gz));
    expect([...f.tables.keys()].sort()).toEqual(
      ['album_items', 'albums', 'conflicts', 'devices', 'media', 'meta', 'mirrors', 'nodes', 'objects', 'received_shares', 'shares', 'synced_settings', 'texts', 'thumbs', 'transfers', 'versions'],
    );
  });
  it('rejects a file not in UTF-8 (6.1)', async () => {
    const db = gunzipSingle(gz).slice();
    db[59] = 2; // text encoding UTF-16le
    const z = await gzip(db);
    expect(() => readSnapshot(z)).toThrow(/sqlite-encoding/);
  });
  it('rejects two gzip members and trailing bytes (6.1)', () => {
    expect(() => readSnapshot(concat(gz, gz))).toThrow(/gzip-trailing/);
    expect(() => readSnapshot(concat(gz, Uint8Array.of(0)))).toThrow(/gzip-trailing/);
  });
  it('a changed row breaks state_hash', async () => {
    const db = gunzipSingle(gz).slice();
    // change one byte of a node name ("Мои файлы" → another letter)
    const name = new TextEncoder().encode('Мои файлы');
    let at = -1;
    for (let i = 0; i < db.length - name.length && at < 0; i++) {
      if (name.every((b, j) => db[i + j] === b)) at = i;
    }
    expect(at).toBeGreaterThan(0);
    db[at + 1]! ^= 1;
    const z = await gzip(db);
    expect(() => readSnapshot(z)).toThrow(/state-hash-mismatch/);
  });
});

describe('snapshot-v1-schema1-negative (SYNC-6.1-c, SYNC-6.1-d)', () => {
  // The reason each case must be refused for (not just any failure).
  const reason: Record<string, RegExp> = {
    'no-rules-version': /snap-rules-version/,
    'extra-table': /snap-extra-table/,
    view: /snap-schema-object/,
    trigger: /snap-schema-object/,
    'extra-column': /snap-columns/,
    'missing-column': /snap-columns/,
    'missing-table': /snap-missing-table/,
    'real-value': /sqlite-real/,
    'generated-column': /snap-columns/,
    'reordered-columns': /snap-columns/,
    'without-rowid': /snap-without-rowid/,
    'virtual-table': /snap-virtual-table/,
  };
  for (const c of V.corpusSnapshotNegative.cases) {
    it(`${c.rule} ${c.id} is refused`, () => {
      expect(reason[c.id], `no expected reason for ${c.id}`).toBeDefined();
      expect(() => readSnapshot(fromBase64(c.snapshot_gz))).toThrow(reason[c.id]!);
    });
  }
});
