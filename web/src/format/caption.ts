// Caption plaintext (CRYPTO_SPEC.md 7): exactly 700 bytes `length(u32) || CBOR || zeros`
// (CRYPTO-7-d), deterministic CBOR (CRYPTO-7-a), fields of the table in section 7.
import { bytesEqual, fail, readU32 } from './bytes';
import { CborMap, decodeCbor } from './cbor';
import { KeyRing } from './keys';
import { openCaptionText } from './envelope';
import { MAX_OBJECT, MAX_PARTS } from './object';

export const CAPTION_PLAINTEXT = 700;
export const CAPTION_CBOR_MAX = 696;
/** ±8.64·10^15 ms, the range of JavaScript Date and Dart DateTime (CRYPTO-7-e, SYNC-4.4-t). */
export const DATE_LIMIT_MS = 8_640_000_000_000_000;

export interface Caption {
  objectId: Uint8Array;
  fk?: Uint8Array;
  fkWrapped?: Uint8Array;
  type: number;
  partIndex: number;
  partCount: number;
  size: number;
  cid?: Uint8Array;
  mtime: number;
  mime: string;
  path?: string;
  pathTruncated: boolean;
  /** `hd`: uploaded as a hidden file (CRYPTO-7-g). */
  hidden: boolean;
  partHash: Uint8Array;
}

/** Removes the 700-byte padding of a caption plaintext (CRYPTO-7-d). */
export function unpadCaption(pt: Uint8Array): Uint8Array {
  if (pt.length !== CAPTION_PLAINTEXT) fail('cap-length');
  const len = readU32(pt, 0);
  if (len > CAPTION_CBOR_MAX) fail('cap-cbor-length');
  for (let i = 4 + len; i < pt.length; i++) if (pt[i] !== 0) fail('cap-padding');
  return pt.slice(4, 4 + len);
}

const KNOWN = new Set(['o', 'k', 'kw', 't', 'pi', 'pc', 's', 'c', 'm', 'mi', 'p', 'pt', 'h', 'hd']);
const K_TYPES = new Set([1, 3, 4, 5, 6, 7]);
const KW_TYPES = new Set([2, 8]);

function bytesField(m: CborMap, k: string, len: number, optional = false): Uint8Array | undefined {
  const v = m.get(k);
  if (v === undefined) return optional ? undefined : fail('cap-field', `missing ${k}`);
  if (!(v instanceof Uint8Array) || v.length !== len) fail('cap-field', k);
  return v;
}

function intField(m: CborMap, k: string): number {
  const v = m.get(k);
  if (typeof v !== 'number') fail('cap-field', `${k} not an integer`);
  return v;
}

/** Parses caption CBOR (without padding) by the table of CRYPTO_SPEC.md section 7. */
export function parseCaptionCbor(cbor: Uint8Array): Caption {
  const v = decodeCbor(cbor);
  if (!(v instanceof CborMap)) fail('cap-not-map');
  for (const k of v.textKeys()) if (!KNOWN.has(k)) fail('cap-unknown-key', k);
  const type = intField(v, 't');
  if (type < 1 || type > 8) fail('cap-type');
  const hasK = v.has('k');
  const hasKw = v.has('kw');
  if (hasK === hasKw) fail('cap-key', 'exactly one of k and kw');
  if (hasK && !K_TYPES.has(type)) fail('cap-key', 'k for this type');
  if (hasKw && !KW_TYPES.has(type)) fail('cap-key', 'kw for this type');
  const partIndex = intField(v, 'pi');
  const partCount = intField(v, 'pc');
  if (partIndex < 0 || partCount < 1 || partCount > MAX_PARTS || partIndex >= partCount) fail('cap-part');
  const size = intField(v, 's');
  if (size < 0 || size > MAX_OBJECT) fail('cap-size');
  const mtime = intField(v, 'm');
  if (Math.abs(mtime) > DATE_LIMIT_MS) fail('cap-mtime-range'); // CRYPTO-7-e
  const mime = v.get('mi');
  if (typeof mime !== 'string') fail('cap-field', 'mi');
  const path = v.get('p');
  if (path !== undefined && typeof path !== 'string') fail('cap-field', 'p');
  const pt = v.get('pt');
  if (pt !== undefined && pt !== true) fail('cap-field', 'pt is only true');
  if (pt === true && path === undefined) fail('cap-field', 'pt without p');
  // CRYPTO-7-g: `hd` is only true and only on user files (type 1).
  const hd = v.has('hd');
  if (hd && (v.get('hd') !== true || type !== 1)) fail('cap-field', 'hd');
  const c: Caption = {
    objectId: bytesField(v, 'o', 16)!,
    type,
    partIndex,
    partCount,
    size,
    mtime,
    mime,
    pathTruncated: pt === true,
    hidden: hd,
    partHash: bytesField(v, 'h', 32)!,
  };
  if (hasK) c.fk = bytesField(v, 'k', 32)!;
  if (hasKw) c.fkWrapped = bytesField(v, 'kw', 76)!;
  const cid = bytesField(v, 'c', 32, true);
  // CRYPTO-7-f: `c` only on user files (type 1).
  if (cid && type !== 1) fail('cap-field', 'c only for type 1');
  if (cid) c.cid = cid;
  if (path !== undefined) c.path = path;
  // CRYPTO-7-f: a container (type 7) has one part and no path (CRYPTO-5.7-b, 5.7-c).
  if (type === 7 && (path !== undefined || pt !== undefined || partCount !== 1)) fail('cap-field', 'container caption');
  return c;
}

/**
 * Opens a part caption: envelope with CapK, 700-byte plaintext, CBOR; the object_id and
 * part index in the caption must match those of the document name used in the AD.
 */
export function readCaption(
  text: string,
  ring: KeyRing,
  objectId: Uint8Array,
  partIndex: number,
  minKeyVersion = 0,
): Caption & { keyVersion: number } {
  const o = openCaptionText(text, ring, objectId, partIndex, minKeyVersion);
  const c = parseCaptionCbor(unpadCaption(o.plaintext));
  if (!bytesEqual(c.objectId, objectId) || c.partIndex !== partIndex) fail('cap-mismatch');
  return { ...c, keyVersion: o.keyVersion };
}
