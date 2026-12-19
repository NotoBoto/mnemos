// Journal records and blocks against the compatibility corpus (SYNC-4.1, 4.2-u, 4.4, CRYPTO-4.5-e).
import { beforeAll, describe, expect, it } from 'vitest';
import { fromBase64, fromHex, toHex } from '../../src/format/bytes';
import { initSodium } from '../../src/format/primitives';
import { KeyRing } from '../../src/format/keys';
import { JournalRecord, openRecord, parseBlockPlaintext, readBlock, RecordError } from '../../src/format/journal';
import { CborMap, decodeCbor } from '../../src/format/cbor';
import { OP_SHAPES, validateOp } from '../../src/format/ops';
import { V } from './vectors';

beforeAll(initSodium);

interface Corpus {
  storage_id: string;
  masters: Record<string, string>;
  messages: { id: number; date: number; text: string | null }[];
  blocks?: Record<string, string> | null;
}

type Outcome = { id: number; rec?: JournalRecord; error?: RecordError };

/**
 * Reads every message of a corpus in channel order the way a restoring reader would:
 * minimum key version after a winning keys.rotate (CRYPTO-4.5-e), blocks by `blk`.
 */
function readCorpus(c: Corpus): Outcome[] {
  const ring = new KeyRing(Object.fromEntries(Object.entries(c.masters).map(([k, v]) => [k, fromHex(v)])));
  const sid = fromHex(c.storage_id);
  let minKeyVersion = 0;
  const out: Outcome[] = [];
  for (const m of c.messages) {
    if (m.text === null) continue; // a document (block part); read through `blk`
    try {
      const rec = openRecord(m.text, { ring, storageId: sid, epoch: 0, minKeyVersion });
      const ops = rec.ops ?? parseBlockPlaintext(fromBase64(c.blocks![toHex(rec.blk!.objectId)]!));
      for (const op of ops) {
        // keys.rotate counts only when sealed with JK of new_version − 1 (CRYPTO-4.5-d).
        if (op.get('t') === 'keys.rotate' && op.get('new_version') === rec.keyVersion + 1) {
          minKeyVersion = rec.keyVersion + 1;
        }
      }
      out.push({ id: m.id, rec });
    } catch (e) {
      if (!(e instanceof RecordError)) throw e;
      out.push({ id: m.id, error: e });
      if (e.kind === 'not-understood') break; // SYNC-4.2-u: stop here, read-only
    }
  }
  return out;
}

describe('corpus journal-v1-rules1-all-ops', () => {
  const c = V.corpusAllOps as unknown as Corpus;
  // Read in beforeAll, not while collecting: libsodium is ready only after the top-level beforeAll.
  let res: Outcome[] = [];
  beforeAll(() => {
    res = readCorpus(c);
  });
  it('every record opens and every operation is understood', () => {
    const errors = res.filter((r) => r.error).map((r) => `${r.id}: ${r.error!.message}`);
    // msg 63: written with the old key version after keys.rotate{2} (CRYPTO-4.5-e)
    expect(errors).toEqual(['63: unauthentic: env-old-key-version']);
  });
  it('covers every operation type of v1 except rules.upgrade', () => {
    const types = new Set<string>();
    for (const r of res) {
      const ops = r.rec?.ops ?? (r.rec?.blk ? parseBlockPlaintext(fromBase64(c.blocks![toHex(r.rec.blk.objectId)]!)) : []);
      for (const op of ops) types.add(op.get('t') as string);
    }
    const missing = Object.keys(OP_SHAPES).filter((t) => !types.has(t));
    expect(missing.sort()).toEqual(['rules.upgrade']);
  });
  it('final key version and record fields', () => {
    const last = res.filter((r) => r.rec).at(-1)!.rec!;
    expect(last.keyVersion).toBe(V.corpusAllOps.expect.key_version);
    for (const r of res) if (r.rec) expect(r.rec.v).toBe(1);
  });
  it('journal block: size equals `s`, plaintext is gzip(CBOR([op…]))', () => {
    const blk = res.find((r) => r.rec?.blk)!.rec!.blk!;
    const gz = fromBase64(c.blocks![toHex(blk.objectId)]!);
    expect(gz.length).toBe(blk.size);
    expect(blk.msgIds.length).toBe(blk.partHashes.length);
    expect(parseBlockPlaintext(gz).length).toBeGreaterThan(0);
  });
});

describe('readBlock (SYNC-4.4, 4.4-b)', () => {
  const o = V.objects.find((x) => x.name === 'journal block (type 4)')!;
  const part = fromHex(o.part!);
  const blk = { objectId: part.slice(16, 32), fk: fromHex(o.fk), msgIds: [1], partHashes: [fromHex(o.part_blake2b)], size: o.data_length };
  it('reads the type 4 object; its pattern plaintext is not gzip: not understood', () => {
    expect(() => readBlock([part], blk)).toThrow(/block-cbor/);
  });
  it('another size, part hash or object is a block that cannot be read', () => {
    expect(() => readBlock([part], { ...blk, size: blk.size + 1 })).toThrow(/block-unavailable/);
    expect(() => readBlock([part], { ...blk, partHashes: [new Uint8Array(32)] })).toThrow(/block-unavailable/);
    expect(() => readBlock([part], { ...blk, objectId: new Uint8Array(16) })).toThrow(/block-unavailable/);
  });
});

describe('corpus journal-v1-rules1-unknown-op', () => {
  let res: Outcome[] = [];
  beforeAll(() => {
    res = readCorpus(V.corpusUnknownOp as unknown as Corpus);
  });
  it('stops at the record with an unknown operation (SYNC-4.2-u)', () => {
    const stop = res.find((r) => r.error)!;
    expect(`${stop.id}:readOnly`).toBe(V.corpusUnknownOp.expect.stopped_at);
    expect(stop.error!.kind).toBe('not-understood');
    expect(stop.error!.code).toMatch(/unknown-type/);
    expect(res.at(-1)!.id).toBe(stop.id); // nothing after it is read
  });
});

describe('operation schema (SYNC-4.4-a, 4.4-t)', () => {
  const op = (o: Record<string, unknown>) => CborMap.of(o as never);
  const id = new Uint8Array(16);
  const base = { t: 'node.create', node_id: id, parent_id: null, kind: 1, name: 'a', modified_at: 0 };
  it('accepts a valid node.create and dates at the limit', () => {
    expect(validateOp(op(base))).toBeNull();
    expect(validateOp(op({ ...base, modified_at: 8_640_000_000_000_000 }))).toBeNull();
    expect(validateOp(op({ ...base, modified_at: -8_640_000_000_000_000 }))).toBeNull();
  });
  it('a user date beyond ±8.64·10^15 ms is not understood (SYNC-4.4-t)', () => {
    expect(validateOp(op({ ...base, modified_at: 8_640_000_000_000_001 }))).toMatch(/modified_at/);
    expect(validateOp(op({ t: 'media.edit', object_id: id, taken_at: -8_640_000_000_000_001 }))).toMatch(/taken_at/);
    const media = CborMap.of({ taken_at: 8_640_000_000_000_001 });
    expect(
      validateOp(op({ t: 'object.add', object_id: id, type: 1, fk: new Uint8Array(32), size: 0, mime: 'a', padded: false, parts: [CborMap.of({ msg_id: 1, part_hash: new Uint8Array(32) })], media })),
    ).toMatch(/media/);
  });
  it('unknown field, missing field, wrong type, kind rules', () => {
    expect(validateOp(op({ ...base, extra: 1 }))).toMatch(/unknown-field/);
    const { parent_id: _p, ...noParent } = base;
    expect(validateOp(op(noParent))).toMatch(/missing-field:parent_id/);
    expect(validateOp(op({ ...base, name: 5 }))).toMatch(/bad-field:name/);
    expect(validateOp(op({ ...base, kind: 2 }))).toMatch(/rule/); // file without object_id
    expect(validateOp(op({ ...base, object_id: id }))).toMatch(/rule/); // folder with object_id
  });
  it('names of Object.prototype are neither fields nor types', () => {
    const trash = { t: 'node.trash', node_id: id };
    expect(validateOp(op({ ...trash, constructor: 5 }))).toMatch(/unknown-field:constructor/);
    expect(validateOp(op({ ...trash, toString: 'x' }))).toMatch(/unknown-field:toString/);
    for (const t of ['toString', 'constructor', '__proto__', 'hasOwnProperty']) {
      expect(validateOp(op({ t, node_id: id }))).toMatch(/unknown-type/);
    }
  });
  it('object.add of type 7 is not understood until the index branch, as in the core', () => {
    const o = { t: 'object.add', object_id: id, type: 7, fk: new Uint8Array(32), size: 0, mime: 'a', padded: false, parts: [CborMap.of({ msg_id: 1, part_hash: new Uint8Array(32) })] };
    expect(validateOp(op(o))).toMatch(/type/);
  });
  it('journal block CBOR of layouts.json', () => {
    const ops = decodeCbor(fromHex(V.layouts.journal_block.cbor)) as CborMap[];
    expect(ops.map((o) => o.get('t'))).toEqual(V.layouts.journal_block.op_types);
    for (const o of ops) expect(validateOp(o)).toBeNull();
  });
});

describe('corpus journal-v1-rules1-channel-switch (CRYPTO-6-d, question Q19)', () => {
  let res: Outcome[] = [];
  beforeAll(() => {
    res = readCorpus(V.corpusChannelSwitch as unknown as Corpus);
  });
  it('epoch E record opens; E + 1 without channel.switch is skipped; E + 1 with it opens', () => {
    expect(res.map((r) => r.id)).toEqual([2, 3, 5]);
    expect(res[0]!.rec?.epoch).toBe(0);
    expect(res[1]!.error?.kind).toBe('unauthentic');
    expect(res[1]!.error?.code).toBe('next-epoch-without-channel-switch');
    const sw = res[2]!.rec!;
    expect(sw.epoch).toBe(1);
    expect(sw.ops!.map((o) => o.get('t'))).toContain('channel.switch');
    // The core stops there on the checkpoint (rebuild from S', CRYPTO-6-d).
    expect(V.corpusChannelSwitch.expect.stopped_at).toBe('5:hashMismatch');
  });
});
