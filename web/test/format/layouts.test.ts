// Uncompressed layouts of layouts.json: thumb pack (CRYPTO-5.5), text pack (SYNC-7.3-a),
// mirror map batch (SYNC-12.2-a), disk mirror paths (SYNC-12.3-a); gzip rules (6.1).
import { beforeAll, describe, expect, it } from 'vitest';
import { concat, fromHex, toHex } from '../../src/format/bytes';
import { initSodium } from '../../src/format/primitives';
import { parseTextPack, parseThumbPack } from '../../src/format/packs';
import { isSafeRelativePath, mirrorDatesPath, mirrorMark, mirrorPath, openMirrorDates, parseMapBatch } from '../../src/format/mirror';
import { KeyRing } from '../../src/format/keys';
import { encodeCbor, CborMap, decodeCbor } from '../../src/format/cbor';
import { gunzipSingle } from '../../src/format/gzip';
import { gzip, V } from './vectors';

beforeAll(initSodium);
const L = V.layouts;

describe('thumb pack (CRYPTO-5.5)', () => {
  it('parses entries', () => {
    const e = parseThumbPack(fromHex(L.thumb_pack.plaintext));
    expect(e.map((x) => [toHex(x.thumbId), toHex(x.image)])).toEqual(L.thumb_pack.entries.map((x) => [x.thumb_id, x.image]));
  });
  it('rejects a truncated record', () => {
    expect(() => parseThumbPack(fromHex(L.thumb_pack.plaintext).subarray(0, 30))).toThrow(/thumbs-truncated/);
  });
});

describe('text pack (SYNC-7.3-a)', () => {
  it('parses [[object_id, text]…]', () => {
    const e = parseTextPack(fromHex(L.text_pack.cbor));
    expect(e.map((x) => [toHex(x.objectId), x.text])).toEqual(L.text_pack.entries.map((x) => [x.object_id, x.text]));
  });
});

describe('mirror map batch (SYNC-12.2-a)', () => {
  const b = parseMapBatch(fromHex(L.mirror_map_batch.cbor));
  it('fields', () => {
    expect(toHex(b.mirrorId)).toBe(L.mirror_map_batch.mirror_id);
    expect(b.n).toBe(L.mirror_map_batch.n);
    expect(b.epoch).toBe(L.mirror_map_batch.epoch);
    expect(b.entries.length).toBe(5);
  });
  it('places are paths of the mirror folder, msg_ids of copies or null', () => {
    const paths = b.entries.map((e) => e.place).filter((p) => typeof p === 'string');
    expect(paths.length).toBeGreaterThan(0);
    for (const p of paths) expect(isSafeRelativePath(p as string)).toBe(true);
    expect(b.entries.some((e) => e.place === null)).toBe(true);
    expect(b.entries.some((e) => typeof e.place === 'number')).toBe(true);
  });
  it('rejects unsafe paths, unknown kinds, unordered entries, unknown keys', () => {
    expect(isSafeRelativePath('C:/x')).toBe(false);
    expect(isSafeRelativePath('objects/ab/0.mnm')).toBe(true);
    const v = decodeCbor(fromHex(L.mirror_map_batch.cbor)) as CborMap;
    const withE = (e: unknown[]) => encodeCbor(new CborMap(v.entries.map(([k, x]) => [k, k === 'e' ? (e as never) : x])));
    expect(() => parseMapBatch(withE([[1, 1, 1, '../x']]))).toThrow(/map-place/);
    expect(() => parseMapBatch(withE([[1, 1, 4, null]]))).toThrow(/map-kind/);
    expect(() => parseMapBatch(withE([[2, 1, 1, null], [1, 1, 1, null]]))).toThrow(/map-order/);
    expect(() => parseMapBatch(encodeCbor(new CborMap([...v.entries, ['zz', 1]])))).toThrow(/map-unknown-key/);
  });
});

describe('mirror record of dates (SYNC-12.2-d, CRYPTO-9-c)', () => {
  const D = L.mirror_dates;
  const ring = () => new KeyRing(Object.fromEntries(Object.entries(D.mk).map(([k, v]) => [k, fromHex(v)])));
  it('opens, and its rows name the messages', () => {
    const d = openMirrorDates(D.text, ring());
    expect([d.keyVersion, toHex(d.mirrorId), d.epoch]).toEqual([D.key_version, D.mirror_id, D.epoch]);
    expect(d.rows.map((r) => [r.msgId, r.date, r.kind, toHex(r.h)])).toEqual(D.rows.map((r) => [r.id, r.date, r.kind, r.h]));
    expect(D.rows.map((r) => toHex(mirrorMark(r.text, r.file_name)))).toEqual(D.rows.map((r) => r.h));
  });
  it('lies at its path', () => expect(mirrorDatesPath(D.text)).toBe(D.path));
  for (const n of D.negative) it(`counts as absent: ${n.id}`, () => expect(() => openMirrorDates(n.text, ring())).toThrow());
});

describe('disk mirror paths (SYNC-12.3-a)', () => {
  for (const p of L.mirror_paths) {
    it(p.path, () => expect(mirrorPath(p.id, p.text, p.file_name)).toBe(p.path));
  }
});

describe('gzip (6.1, SYNC-4.4-z)', () => {
  it('round trip of platform gzip; one member only; bounded output', async () => {
    const data = new TextEncoder().encode('Mnemos '.repeat(1000));
    const gz = await gzip(data);
    expect(gunzipSingle(gz)).toEqual(data);
    expect(() => gunzipSingle(concat(gz, gz))).toThrow(/gzip-trailing/);
    expect(() => gunzipSingle(gz, 100)).toThrow(/gzip-too-large/);
    const bad = gz.slice();
    bad[bad.length - 5]! ^= 1; // CRC32
    expect(() => gunzipSingle(bad)).toThrow(/gzip-(crc|isize)/);
    expect(() => gunzipSingle(gz.subarray(0, gz.length - 3))).toThrow(/gzip-truncated/);
    // dynamic block whose code-length code is incomplete (zlib rejects it)
    const header = Uint8Array.of(0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff);
    // BFINAL=1, BTYPE=10, HLIT=0, HDIST=0, HCLEN=0 (4 code-length codes, one of length 1)
    const body = Uint8Array.of(0b00000101, 0b00000000, 0b00000010, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    expect(() => gunzipSingle(concat(header, body))).toThrow(/incomplete code/);
  });
});
