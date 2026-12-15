// Journal records (INDEX_SYNC_SPEC.md 4.1, 4.4; CRYPTO_SPEC.md 6).
import { fail, readU32 } from './bytes';
import { CborMap, CborValue, decodeCbor } from './cbor';
import { gunzipSingle } from './gzip';
import { KeyRing } from './keys';
import { envelopeFromText, journalAd, JOURNAL_MAX_CHARS, JOURNAL_PREFIX, openEnvelope, parseEnvelope } from './envelope';
import { validateOp } from './ops';
import { readObject } from './object';

/** Limits of one record (SYNC-4.4): ops, CBOR elements, CBOR bytes. */
export const MAX_OPS = 2000;
export const MAX_RECORD_ITEMS = 50_000;
export const MAX_OPS_CBOR = 32 * 1024 * 1024;

/** Why a record was not taken. `unauthentic` → skip with a warning; `not-understood` → stop, read-only. */
export class RecordError extends Error {
  constructor(
    readonly kind: 'unauthentic' | 'not-understood',
    readonly code: string,
  ) {
    super(`${kind}: ${code}`);
  }
}

export interface BlockRef {
  objectId: Uint8Array;
  fk: Uint8Array;
  msgIds: number[];
  partHashes: Uint8Array[];
  size: number;
}

export interface JournalRecord {
  keyVersion: number;
  /** Epoch the record was sealed with: E or E + 1 (CRYPTO-6-d). */
  epoch: number;
  v: number;
  dev: Uint8Array;
  seq: number;
  at: number;
  ops?: CborMap[];
  blk?: BlockRef;
}

/**
 * Removes the record padding `length(u32) || gzip(CBOR) || zeros` (CRYPTO-6-c) and
 * decompresses one gzip member.
 */
export function recordCborFromPlaintext(pt: Uint8Array): Uint8Array {
  // CRYPTO-6-c, question Q8 (strict): a multiple of 256 bytes, never empty.
  if (pt.length === 0 || pt.length % 256 !== 0) fail('jrn-padding', 'not a multiple of 256');
  const len = readU32(pt, 0);
  if (len > pt.length - 4) fail('jrn-padding', 'length beyond plaintext');
  for (let i = 4 + len; i < pt.length; i++) if (pt[i] !== 0) fail('jrn-padding', 'non-zero padding');
  return gunzipSingle(pt.subarray(4, 4 + len), MAX_OPS_CBOR);
}

function isBytes(v: CborValue | undefined, n: number): v is Uint8Array {
  return v instanceof Uint8Array && v.length === n;
}

function isUint(v: CborValue | undefined): v is number {
  return typeof v === 'number' && v >= 0;
}

/**
 * Parses the record map `{v, dev, seq, at, ops | blk}` (SYNC-4.4-a). With `checkOps`
 * false, operations are only checked to be maps (the caller validates them later).
 */
export function parseRecord(cbor: Uint8Array, checkOps = true): Omit<JournalRecord, 'keyVersion' | 'epoch'> {
  let v: CborValue;
  try {
    v = decodeCbor(cbor, { maxItems: 100_000 });
  } catch {
    throw new RecordError('not-understood', 'cbor');
  }
  const nu = (code: string): never => {
    throw new RecordError('not-understood', code);
  };
  if (!(v instanceof CborMap)) return nu('not-map');
  const keys = v.entries.map(([k]) => k);
  for (const k of keys) if (typeof k !== 'string' || !['v', 'dev', 'seq', 'at', 'ops', 'blk'].includes(k)) nu('unknown-key');
  if (v.get('v') !== 1) nu('version');
  const dev = v.get('dev');
  if (!isBytes(dev, 16)) return nu('dev');
  const seq = v.get('seq');
  if (!isUint(seq) || seq < 1) return nu('seq');
  const at = v.get('at');
  if (!isUint(at)) return nu('at');
  const hasOps = v.has('ops');
  if (hasOps === v.has('blk')) nu('ops-or-blk');
  const rec: Omit<JournalRecord, 'keyVersion' | 'epoch'> = { v: 1, dev, seq, at };
  if (hasOps) {
    rec.ops = parseOps(v.get('ops')!, checkOps);
  } else {
    const b = v.get('blk');
    if (!(b instanceof CborMap)) return nu('blk');
    for (const k of b.entries.map(([k]) => k)) if (typeof k !== 'string' || !['o', 'k', 'p', 'h', 's'].includes(k)) nu('blk-key');
    const o = b.get('o');
    const k = b.get('k');
    const p = b.get('p');
    const h = b.get('h');
    const s = b.get('s');
    if (!isBytes(o, 16) || !isBytes(k, 32) || !Array.isArray(p) || !Array.isArray(h) || !isUint(s)) return nu('blk-field');
    if (p.length === 0 || p.length !== h.length) nu('blk-parts');
    if (!p.every(isUint) || !h.every((x) => isBytes(x, 32))) nu('blk-parts');
    rec.blk = { objectId: o, fk: k, msgIds: p as number[], partHashes: h as Uint8Array[], size: s };
  }
  return rec;
}

/** A list of operations, each checked by its type (unknown type → not understood). */
export function parseOps(v: CborValue, check = true): CborMap[] {
  if (!Array.isArray(v) || v.length === 0 || v.length > MAX_OPS) throw new RecordError('not-understood', 'ops');
  return v.map((op) => {
    if (!(op instanceof CborMap)) throw new RecordError('not-understood', 'op-not-map');
    if (check) checkOp(op);
    return op;
  });
}

function checkOp(op: CborMap): void {
  const problem = validateOp(op);
  if (problem) throw new RecordError('not-understood', problem);
}

/**
 * Reads a journal block referenced by `blk` (SYNC-4.4): object of type 4 with the given
 * object_id, part hashes and plaintext length `s`, then its operations.
 */
export function readBlock(parts: Uint8Array[], blk: BlockRef): CborMap[] {
  let gz: Uint8Array;
  try {
    gz = readObject(parts, blk.fk, { type: 4, objectId: blk.objectId, size: blk.size, partHashes: blk.partHashes }).data;
  } catch (e) {
    // Delivery failure of an authentic record: stop and retry (SYNC-4.4-b), not "skip".
    throw new RecordError('not-understood', `block-unavailable:${(e as Error).message}`);
  }
  return parseBlockPlaintext(gz);
}

/** Operations of a journal block: plaintext of a type 4 object is gzip(CBOR([op…])). */
export function parseBlockPlaintext(gz: Uint8Array): CborMap[] {
  let cbor: Uint8Array;
  let v: CborValue;
  try {
    cbor = gunzipSingle(gz, MAX_OPS_CBOR);
    v = decodeCbor(cbor);
  } catch {
    throw new RecordError('not-understood', 'block-cbor');
  }
  return parseOps(v);
}

export interface OpenRecordContext {
  ring: KeyRing;
  storageId: Uint8Array;
  /** Channel epoch E of the reader's state. */
  epoch: number;
  /** Lowest key_version allowed at this position (CRYPTO-4.5-e). */
  minKeyVersion?: number;
}

/**
 * Opens a journal message text. Tries epoch E, then E + 1; a record opened only with
 * E + 1 is taken only if it holds `channel.switch{epoch = E + 1}` (CRYPTO-6-d).
 * Envelope failures are `unauthentic`; anything wrong inside an authentic envelope is
 * `not-understood` (SYNC-4.2-u).
 */
export function openRecord(text: string, ctx: OpenRecordContext): JournalRecord {
  let env: Uint8Array;
  try {
    env = envelopeFromText(text, JOURNAL_PREFIX, JOURNAL_MAX_CHARS);
  } catch (e) {
    throw new RecordError('unauthentic', (e as Error).message);
  }
  // An envelope below the lowest allowed key version is rejected as such (CRYPTO-4.5-e).
  let kv: number;
  try {
    kv = parseEnvelope(env).keyVersion;
  } catch (e) {
    throw new RecordError('unauthentic', (e as Error).message);
  }
  if (kv < (ctx.minKeyVersion ?? 0)) throw new RecordError('unauthentic', 'env-old-key-version');
  const tryEpoch = (epoch: number) => {
    try {
      return openEnvelope(
        env,
        (kv) => (ctx.ring.has(kv) ? ctx.ring.jk(kv) : fail('no-key-version')),
        (kv) => journalAd(kv, ctx.storageId, epoch),
        ctx.minKeyVersion ?? 0,
      );
    } catch {
      return null;
    }
  };
  let epoch = ctx.epoch;
  let opened = tryEpoch(epoch);
  if (!opened) {
    epoch = ctx.epoch + 1;
    opened = tryEpoch(epoch);
    if (!opened) throw new RecordError('unauthentic', 'envelope');
  }
  // The envelope is authentic: whatever is wrong inside (padding, gzip, CBOR, record
  // fields) is "not understood", in epoch E + 1 too (CRYPTO-6-c, 6-d; questions Q8, Q9).
  let cbor: Uint8Array;
  try {
    cbor = recordCborFromPlaintext(opened.plaintext);
  } catch {
    throw new RecordError('not-understood', 'padding-or-gzip');
  }
  const rec: JournalRecord = { ...parseRecord(cbor, false), keyVersion: opened.keyVersion, epoch };
  if (epoch !== ctx.epoch) {
    // Taken only with a valid channel.switch{epoch = E + 1} in `ops` (not in a block).
    const ok = rec.ops?.some((op) => validateOp(op) === null && op.get('t') === 'channel.switch' && op.get('epoch') === epoch);
    if (!ok) throw new RecordError('unauthentic', 'next-epoch-without-channel-switch');
  }
  rec.ops?.forEach(checkOp);
  return rec;
}
