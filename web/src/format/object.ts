// Encrypted objects (CRYPTO_SPEC.md 5): part header, key commitment, STREAM segments,
// Padmé padding. Reads whole objects held in memory (parts as byte arrays).
import { bytesEqual, concat, fail, readU32, readU64, toHex, u32, u64, u8, utf8 } from './bytes';
import { aeadOpen, blake2b256, ctEqual, kdf } from './primitives';
import { CTX } from './keys';

export const OBJ_MAGIC = concat(utf8('MNEMOS'), Uint8Array.of(0, 0x4f)); // "MNEMOS\0O"
export const CHUNK = 1048576;
export const SEG_CT = CHUNK + 16;
export const HEADER_LEN = 96;
export const OBJECT_HEADER_LEN = 80;
export const SEGMENTS_PER_PART = 1984;
/** Largest object: 2^40 bytes of plaintext including padding (CRYPTO-5.2-a). */
export const MAX_OBJECT = 2 ** 40;
/** Most parts of one object: ceil(2^40 / (1984 MiB)) (CRYPTO-5.3-b). */
export const MAX_PARTS = Math.ceil(MAX_OBJECT / (SEGMENTS_PER_PART * CHUNK));

export const ObjectType = {
  File: 1,
  Snapshot: 2,
  ThumbPack: 3,
  JournalBlock: 4,
  Manifest: 5,
  TextPack: 6,
  Container: 7,
  MirrorMap: 8,
} as const;

export interface PartHeader {
  objectHeader: Uint8Array; // first 80 bytes
  type: number;
  padded: boolean;
  objectId: Uint8Array;
  noncePrefix: Uint8Array;
  keyCommit: Uint8Array;
  partIndex: number;
  partCount: number;
  firstChunkIndex: number;
}

/** Header checks before decryption (CRYPTO-5.3-b). */
export function parsePartHeader(part: Uint8Array): PartHeader {
  if (part.length < HEADER_LEN) fail('obj-truncated');
  if (!bytesEqual(part.subarray(0, 8), OBJ_MAGIC)) fail('obj-magic');
  if (((part[8]! << 8) | part[9]!) !== 1) fail('obj-version');
  const type = part[10]!;
  if (type === ObjectType.Container) fail('obj-container', 'needs a newer Mnemos (CRYPTO-5.7-a)');
  if (type < 1 || type > 8) fail('obj-type');
  const flags = part[11]!;
  if (flags & 0xfe) fail('obj-flags');
  // Types 2–8 are always padded (CRYPTO-5.6-e, question Q5: rejected before decryption).
  if (type !== ObjectType.File && (flags & 1) === 0) fail('obj-not-padded');
  if (readU32(part, 12) !== CHUNK) fail('obj-chunk-size');
  const partIndex = readU32(part, 80);
  const partCount = readU32(part, 84);
  if (partCount < 1 || partCount > MAX_PARTS) fail('obj-part-count');
  if (partIndex >= partCount) fail('obj-part-index');
  const firstChunkIndex = readU64(part, 88);
  if (firstChunkIndex !== partIndex * SEGMENTS_PER_PART) fail('obj-first-chunk'); // CRYPTO-5.2-a
  return {
    objectHeader: part.slice(0, OBJECT_HEADER_LEN),
    type,
    padded: (flags & 1) === 1,
    objectId: part.slice(16, 32),
    noncePrefix: part.slice(32, 48),
    keyCommit: part.slice(48, 80),
    partIndex,
    partCount,
    firstChunkIndex,
  };
}

/** key_commit = BLAKE2b-256(key = CmK, "mnms_cmt" || object_id || nonce_prefix). */
export function keyCommit(fk: Uint8Array, objectId: Uint8Array, noncePrefix: Uint8Array): Uint8Array {
  return blake2b256(concat(utf8('mnms_cmt'), objectId, noncePrefix), kdf(fk, CTX.cmt));
}

/** `<object_id hex>.<part_index>.mnm` (CRYPTO-5.4-a). */
export function partFileName(objectId: Uint8Array, partIndex: number): string {
  return `${toHex(objectId)}.${partIndex}.mnm`;
}

/** Parses a part document name; null for anything else (lower-case hex, decimal index). */
export function parsePartFileName(name: string): { objectId: string; partIndex: number } | null {
  const m = /^([0-9a-f]{32})\.(0|[1-9][0-9]{0,9})\.mnm$/.exec(name);
  if (!m) return null;
  const partIndex = Number(m[2]);
  if (partIndex > 0xffffffff) return null;
  return { objectId: m[1]!, partIndex };
}

export function segmentNonce(prefix: Uint8Array, chunkIndex: number): Uint8Array {
  return concat(prefix, u64(chunkIndex));
}

export function segmentAd(objectHeader: Uint8Array, chunkIndex: number, isFinal: boolean): Uint8Array {
  return concat(objectHeader, u64(chunkIndex), u8(isFinal ? 1 : 0));
}

export interface ReadObjectOptions {
  /** Expected object type; another type is rejected. */
  type?: number;
  /** Expected object_id (from the caption, index or manifest). */
  objectId?: Uint8Array;
  /** Real plaintext length from the index, caption or manifest (CRYPTO-5.6-c). */
  size?: number;
  /** part_hash of each part (CRYPTO-5.3-c); checked before anything is returned. */
  partHashes?: Uint8Array[];
}

export interface ObjectResult {
  header: PartHeader;
  /** Plaintext without padding. */
  data: Uint8Array;
  /** Length of the plaintext including padding (T). */
  totalLength: number;
}

/**
 * Reads a whole object from its parts (in part order). Checks headers, the part layout
 * (CRYPTO-5.2-a), part hashes, the key commitment before the first decryption
 * (CRYPTO-5.3-a), every segment with is_final only on the last (CRYPTO-5.1-c) and the
 * padding (CRYPTO-5.6).
 */
export function readObject(parts: Uint8Array[], fk: Uint8Array, opts: ReadObjectOptions = {}): ObjectResult {
  if (parts.length === 0) fail('obj-no-parts');
  const headers = parts.map(parsePartHeader);
  const h0 = headers[0]!;
  headers.forEach((h, i) => {
    if (!bytesEqual(h.objectHeader, h0.objectHeader)) fail('obj-header-mismatch');
    if (h.partIndex !== i) fail('obj-part-order');
    if (h.partCount !== parts.length) fail('obj-part-count');
  });
  if (opts.type !== undefined && h0.type !== opts.type) fail('obj-wrong-type');
  if (opts.objectId && !bytesEqual(opts.objectId, h0.objectId)) fail('obj-wrong-id');
  if (opts.partHashes) {
    if (opts.partHashes.length !== parts.length) fail('obj-part-count');
    parts.forEach((p, i) => {
      if (!ctEqual(blake2b256(p), opts.partHashes![i]!)) fail('obj-part-hash');
    });
  }
  // Layout: every part but the last holds exactly 1984 full segments.
  const bodies = parts.map((p) => p.subarray(HEADER_LEN));
  bodies.forEach((b, i) => {
    if (i < bodies.length - 1 && b.length !== SEGMENTS_PER_PART * SEG_CT) fail('obj-layout', 'non-final part size');
  });
  const { segCount, total } = checkLayout(parts.length, parts[parts.length - 1]!.length);
  // CRYPTO-5.3-a: key commitment before decryption.
  if (!ctEqual(keyCommit(fk, h0.objectId, h0.noncePrefix), h0.keyCommit)) fail('obj-wrong-key');
  const ck = kdf(fk, CTX.fil);
  const out = new Uint8Array(total);
  let chunk = 0;
  let o = 0;
  for (const body of bodies) {
    for (let p = 0; p < body.length; p += SEG_CT) {
      const ct = body.subarray(p, Math.min(p + SEG_CT, body.length));
      const isFinal = chunk === segCount - 1;
      const pt = aeadOpen(ck, segmentNonce(h0.noncePrefix, chunk), ct, segmentAd(h0.objectHeader, chunk, isFinal));
      if (!pt) fail('obj-segment', `chunk ${chunk}`);
      out.set(pt, o);
      o += pt.length;
      chunk++;
    }
  }
  let data: Uint8Array = out;
  if (h0.padded) data = unpad(out);
  if (opts.size !== undefined && data.length !== opts.size) fail('obj-size-mismatch'); // CRYPTO-5.6-c
  return { header: h0, data, totalLength: total };
}

/**
 * The layout a writer makes (CRYPTO-5.1-a, 5.2-a, question Q4): from the part count and
 * the length of the last part file (header included), the segment count and the
 * plaintext length T. Earlier parts are full (1984 segments each). Anything a writer
 * never produces is rejected: a final segment shorter than its tag, an empty final
 * segment of a non-empty object, a last part with more than 1984 segments.
 */
export function checkLayout(partCount: number, lastPartLength: number): { segCount: number; total: number } {
  if (partCount < 1 || partCount > MAX_PARTS) fail('obj-part-count');
  const body = lastPartLength - HEADER_LEN;
  if (body < 16) fail('obj-layout', 'empty final part');
  const n = Math.ceil(body / SEG_CT);
  const lastLen = body - (n - 1) * SEG_CT;
  if (lastLen < 16) fail('obj-layout', 'segment shorter than its tag');
  if (n > SEGMENTS_PER_PART) fail('obj-layout', 'too many segments in a part');
  const segCount = (partCount - 1) * SEGMENTS_PER_PART + n;
  const total = (segCount - 1) * CHUNK + (lastLen - 16);
  if (total > MAX_OBJECT) fail('obj-too-large');
  // No empty final segment unless the object is empty.
  if (segCount > 1 && lastLen === 16) fail('obj-layout', 'empty final segment');
  return { segCount, total };
}

/** Removes `data || zeros || data_length(u64)` padding (CRYPTO-5.6-a, 5.6-b). */
export function unpad(t: Uint8Array): Uint8Array {
  if (t.length < 8) fail('obj-padding', 'shorter than the length tail');
  const len = readU64(t, t.length - 8);
  if (len > t.length - 8) fail('obj-padding', 'length beyond plaintext');
  for (let i = len; i < t.length - 8; i++) if (t[i] !== 0) fail('obj-padding', 'non-zero padding');
  return t.slice(0, len);
}

/** padme(n) (CRYPTO-5.6-a). */
export function padme(n: number): number {
  if (n < 2) return n;
  const e = floorLog2(n);
  const s = floorLog2(e) + 1;
  const mask = 2 ** (e - s) - 1;
  // (n + mask) & ~mask without 32-bit overflow.
  return Math.floor((n + mask) / (mask + 1)) * (mask + 1);
}

function floorLog2(n: number): number {
  let e = 0;
  while (2 ** (e + 1) <= n) e++;
  return e;
}

export function paddedLength(l: number): number {
  return padme(l + 8);
}

export { u32 };
