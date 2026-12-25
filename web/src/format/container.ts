// Containers of small files, object type 7 (CRYPTO_SPEC.md 5.7). The page never reads a
// container: a file of a container reaches a recipient as its own document (CRYPTO-11-c)
// and is read like any file. This module exists so that the page and the core refuse the
// same directories and nested objects of negative.json (INVARIANTS.md rule 21).
import { bytesEqual, fail, toHex } from './bytes';
import { CborMap, decodeCbor } from './cbor';
import { DATE_LIMIT_MS } from './caption';
import { MAX_OBJECT, ObjectType, parsePartHeader, readObject } from './object';

export const CONTAINER_MAX = 128 * 1024 * 1024;
export const DIR_MAX = 16 * 1024 * 1024;
export const ENTRIES_MAX = 4096;
export const NESTED_MIN = 96 + 16;
export const PATH_MAX_BYTES = 4096;

export interface ContainerEntry {
  objectId: Uint8Array;
  fk: Uint8Array;
  off: number;
  len: number;
  size: number;
  mtime: number;
  mime: string;
  path?: string;
  cid?: Uint8Array;
  /** `hd`: uploaded as a hidden file (CRYPTO-7-g). */
  hidden: boolean;
}

const ENTRY_KEYS = new Set(['o', 'k', 'off', 'len', 's', 'm', 'mi', 'p', 'c', 'hd']);

function entryOf(e: unknown): ContainerEntry {
  if (!(e instanceof CborMap)) fail('ctr-entry');
  for (const k of e.textKeys()) if (!ENTRY_KEYS.has(k)) fail('ctr-entry', `unknown key ${k}`);
  const bytes = (k: string, len: number, optional = false): Uint8Array | undefined => {
    if (optional && !e.has(k)) return undefined;
    const v = e.get(k);
    if (!(v instanceof Uint8Array) || v.length !== len) fail('ctr-entry', k);
    return v;
  };
  const int = (k: string): number => {
    const v = e.get(k);
    if (typeof v !== 'number') fail('ctr-entry', k);
    return v;
  };
  if (e.has('hd') && e.get('hd') !== true) fail('ctr-entry', 'hd is only true'); // CRYPTO-7-g
  const entry: ContainerEntry = {
    objectId: bytes('o', 16)!,
    fk: bytes('k', 32)!,
    off: int('off'),
    len: int('len'),
    size: int('s'),
    mtime: int('m'),
    mime: (() => {
      const v = e.get('mi');
      return typeof v === 'string' ? v : fail('ctr-entry', 'mi');
    })(),
    hidden: e.has('hd'),
  };
  if (e.has('p')) {
    const p = e.get('p');
    if (typeof p !== 'string') fail('ctr-entry', 'p');
    if (new TextEncoder().encode(p).length > PATH_MAX_BYTES) fail('ctr-entry', 'p over 4096 bytes');
    entry.path = p;
  }
  const cid = bytes('c', 32, true);
  if (cid) entry.cid = cid;
  // `s ≤ len − 112`: a nested object holds its header, one tag and the data (CRYPTO-5.7-c).
  if (entry.off < 0 || entry.len < NESTED_MIN || entry.size < 0 || entry.size > MAX_OBJECT || entry.size > entry.len - NESTED_MIN) {
    fail('ctr-entry', 'range');
  }
  if (Math.abs(entry.mtime) > DATE_LIMIT_MS) fail('ctr-entry', 'mtime'); // CRYPTO-7-e
  return entry;
}

/**
 * Strict parse of the directory `dir` of a container whose plaintext without padding is
 * `plaintextLength` bytes (CRYPTO-5.7-b, 5.7-c): `v` first, known keys, 1…4096 entries,
 * distinct `o`, entries back to back from `4 + dir_len` to the end.
 */
export function parseContainerDir(dir: Uint8Array, plaintextLength: number): ContainerEntry[] {
  if (dir.length < 1 || dir.length > DIR_MAX) fail('ctr-dir-len');
  if (plaintextLength < 0 || plaintextLength > CONTAINER_MAX || 4 + dir.length > plaintextLength) fail('ctr-dir-len');
  const v = decodeCbor(dir);
  if (!(v instanceof CborMap)) fail('ctr-dir');
  const version = v.get('v');
  if (typeof version !== 'number') fail('ctr-dir', 'v');
  if (version !== 1) fail('ctr-version');
  for (const k of v.textKeys()) if (k !== 'v' && k !== 'e') fail('ctr-dir', `unknown key ${k}`);
  const list = v.get('e');
  if (!Array.isArray(list) || list.length < 1 || list.length > ENTRIES_MAX) fail('ctr-dir', 'e');
  const entries = list.map(entryOf);
  const seen = new Set<string>();
  let expected = 4 + dir.length;
  for (const e of entries) {
    const id = toHex(e.objectId);
    if (seen.has(id)) fail('ctr-dir', 'repeated o');
    seen.add(id);
    if (e.off !== expected) fail('ctr-dir', 'gap or overlap');
    expected = e.off + e.len;
  }
  if (expected !== plaintextLength) fail('ctr-dir', 'tail');
  return entries;
}

/**
 * Checks a nested object cut out of a container and returns the file (CRYPTO-5.7-d): one
 * part of type 1 with the `object_id` of its entry, `key_commit` with its FK, every
 * segment, the padding tail equal to `s`.
 */
export function openNestedObject(part: Uint8Array, objectId: Uint8Array, fk: Uint8Array, size: number): Uint8Array {
  const h = parsePartHeader(part);
  if (h.type !== ObjectType.File) fail('ctr-nested-type');
  if (h.partCount !== 1) fail('ctr-nested-parts');
  if (!bytesEqual(h.objectId, objectId)) fail('ctr-nested-id');
  return readObject([part], fk, { type: ObjectType.File, objectId, size }).data;
}
