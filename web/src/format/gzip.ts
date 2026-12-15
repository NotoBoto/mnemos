// gzip with exactly one member and nothing after it (INDEX_SYNC_SPEC.md 6.1), with a
// bound on output size (SYNC-4.4-z: protection against bombs). Own inflate (RFC 1951)
// so the reader knows where the deflate stream ends and stays synchronous.
import { fail } from './bytes';

class BitReader {
  p = 0;
  bitBuf = 0;
  bitCnt = 0;
  constructor(readonly d: Uint8Array) {}

  bits(n: number): number {
    while (this.bitCnt < n) {
      if (this.p >= this.d.length) fail('gzip-truncated');
      this.bitBuf |= this.d[this.p++]! << this.bitCnt;
      this.bitCnt += 8;
    }
    const v = this.bitBuf & ((1 << n) - 1);
    this.bitBuf >>>= n;
    this.bitCnt -= n;
    return v;
  }

  alignToByte(): void {
    this.bitBuf = 0;
    this.bitCnt = 0;
  }
}

interface Huffman {
  counts: Uint16Array;
  symbols: Uint16Array;
}

function buildHuffman(lengths: Uint8Array, n: number, kind: 'complete' | 'dist' | 'fixed' = 'complete'): Huffman {
  const counts = new Uint16Array(16);
  for (let i = 0; i < n; i++) counts[lengths[i]!]!++;
  counts[0] = 0;
  let left = 1;
  for (let len = 1; len < 16; len++) {
    left <<= 1;
    left -= counts[len]!;
    if (left < 0) fail('gzip-bad-huffman', 'over-subscribed');
  }
  // Like zlib: an incomplete code is allowed only for distances with a single code of
  // length 1 (or no distance codes at all). The fixed distance code (30 of 32) is fixed by RFC 1951.
  if (left > 0 && kind !== 'fixed') {
    const used = counts.reduce((x, y) => x + y, 0);
    const ok = kind === 'dist' && (used === 0 || (used === 1 && counts[1] === 1));
    if (!ok) fail('gzip-bad-huffman', 'incomplete code');
  }
  const offs = new Uint16Array(16);
  for (let len = 1; len < 15; len++) offs[len + 1] = offs[len]! + counts[len]!;
  const symbols = new Uint16Array(n);
  for (let i = 0; i < n; i++) if (lengths[i] !== 0) symbols[offs[lengths[i]!]!++] = i;
  return { counts, symbols };
}

function decodeSym(br: BitReader, h: Huffman): number {
  let code = 0;
  let first = 0;
  let index = 0;
  for (let len = 1; len < 16; len++) {
    code |= br.bits(1);
    const count = h.counts[len]!;
    if (code - count < first) return h.symbols[index + (code - first)]!;
    index += count;
    first += count;
    first <<= 1;
    code <<= 1;
  }
  fail('gzip-bad-code');
}

const LEN_BASE = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258];
const LEN_EXTRA = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0];
const DIST_BASE = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577];
const DIST_EXTRA = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13];
const CL_ORDER = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15];

const FIXED = (() => {
  const l = new Uint8Array(288);
  l.fill(8, 0, 144);
  l.fill(9, 144, 256);
  l.fill(7, 256, 280);
  l.fill(8, 280, 288);
  const d = new Uint8Array(30).fill(5);
  return { lit: buildHuffman(l, 288), dist: buildHuffman(d, 30, 'fixed') };
})();

class Output {
  buf: Uint8Array;
  n = 0;
  constructor(readonly limit: number) {
    this.buf = new Uint8Array(Math.min(limit, 1 << 16));
  }
  ensure(extra: number): void {
    if (this.n + extra > this.limit) fail('gzip-too-large', `output over ${this.limit} bytes`);
    if (this.n + extra <= this.buf.length) return;
    let size = this.buf.length * 2;
    while (size < this.n + extra) size *= 2;
    const nb = new Uint8Array(Math.min(size, this.limit));
    nb.set(this.buf.subarray(0, this.n));
    this.buf = nb;
  }
}

/** Raw inflate; returns output and the number of input bytes used. */
export function inflateRaw(data: Uint8Array, limit: number): { out: Uint8Array; used: number } {
  const br = new BitReader(data);
  const out = new Output(limit);
  let last = 0;
  do {
    last = br.bits(1);
    const type = br.bits(2);
    if (type === 0) {
      br.alignToByte();
      if (br.p + 4 > data.length) fail('gzip-truncated');
      const len = data[br.p]! | (data[br.p + 1]! << 8);
      const nlen = data[br.p + 2]! | (data[br.p + 3]! << 8);
      br.p += 4;
      if ((len ^ 0xffff) !== nlen) fail('gzip-bad-stored');
      if (br.p + len > data.length) fail('gzip-truncated');
      out.ensure(len);
      out.buf.set(data.subarray(br.p, br.p + len), out.n);
      out.n += len;
      br.p += len;
    } else if (type === 1) {
      inflateBlock(br, out, FIXED.lit, FIXED.dist);
    } else if (type === 2) {
      const hlit = br.bits(5) + 257;
      const hdist = br.bits(5) + 1;
      const hclen = br.bits(4) + 4;
      if (hlit > 286 || hdist > 30) fail('gzip-bad-header');
      const cl = new Uint8Array(19);
      for (let i = 0; i < hclen; i++) cl[CL_ORDER[i]!] = br.bits(3);
      const clh = buildHuffman(cl, 19);
      const lens = new Uint8Array(hlit + hdist);
      let i = 0;
      while (i < hlit + hdist) {
        const sym = decodeSym(br, clh);
        if (sym < 16) lens[i++] = sym;
        else {
          let rep = 0;
          let val = 0;
          if (sym === 16) {
            if (i === 0) fail('gzip-bad-lengths');
            val = lens[i - 1]!;
            rep = 3 + br.bits(2);
          } else if (sym === 17) rep = 3 + br.bits(3);
          else rep = 11 + br.bits(7);
          if (i + rep > hlit + hdist) fail('gzip-bad-lengths');
          lens.fill(val, i, i + rep);
          i += rep;
        }
      }
      if (lens[256] === 0) fail('gzip-bad-lengths', 'no end-of-block code');
      inflateBlock(br, out, buildHuffman(lens.subarray(0, hlit), hlit), buildHuffman(lens.subarray(hlit), hdist, 'dist'));
    } else {
      fail('gzip-bad-block-type');
    }
  } while (!last);
  // Unused bits of the last byte belong to the deflate stream.
  return { out: out.buf.slice(0, out.n), used: br.p };
}

function inflateBlock(br: BitReader, out: Output, lit: Huffman, dist: Huffman): void {
  for (;;) {
    const sym = decodeSym(br, lit);
    if (sym < 256) {
      out.ensure(1);
      out.buf[out.n++] = sym;
    } else if (sym === 256) {
      return;
    } else {
      const li = sym - 257;
      if (li >= 29) fail('gzip-bad-length-code');
      const len = LEN_BASE[li]! + br.bits(LEN_EXTRA[li]!);
      const di = decodeSym(br, dist);
      if (di >= 30) fail('gzip-bad-distance-code');
      const d = DIST_BASE[di]! + br.bits(DIST_EXTRA[di]!);
      if (d > out.n) fail('gzip-bad-distance');
      out.ensure(len);
      for (let k = 0; k < len; k++) {
        out.buf[out.n] = out.buf[out.n - d]!;
        out.n++;
      }
    }
  }
}

const CRC_TABLE = (() => {
  const t = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    t[n] = c >>> 0;
  }
  return t;
})();

export function crc32(d: Uint8Array): number {
  let c = 0xffffffff;
  for (let i = 0; i < d.length; i++) c = CRC_TABLE[(c ^ d[i]!) & 0xff]! ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}

/** Default output bound: 256 MiB. Callers pass a tighter one where the format allows. */
export const DEFAULT_GUNZIP_LIMIT = 256 * 1024 * 1024;

/**
 * Decompresses a gzip file of exactly one member with no bytes after it.
 * Several members, trailing bytes, a wrong CRC32 or ISIZE are rejected.
 */
export function gunzipSingle(data: Uint8Array, limit = DEFAULT_GUNZIP_LIMIT): Uint8Array {
  if (data.length < 18) fail('gzip-truncated');
  if (data[0] !== 0x1f || data[1] !== 0x8b) fail('gzip-magic');
  if (data[2] !== 8) fail('gzip-method');
  const flg = data[3]!;
  if (flg & 0xe0) fail('gzip-flags', 'reserved flag bits');
  let p = 10;
  if (flg & 4) {
    if (p + 2 > data.length) fail('gzip-truncated');
    const xlen = data[p]! | (data[p + 1]! << 8);
    p += 2 + xlen;
  }
  if (flg & 8) {
    while (p < data.length && data[p] !== 0) p++;
    p++;
  }
  if (flg & 16) {
    while (p < data.length && data[p] !== 0) p++;
    p++;
  }
  if (flg & 2) p += 2;
  if (p > data.length) fail('gzip-truncated');
  const { out, used } = inflateRaw(data.subarray(p), limit);
  p += used;
  if (p + 8 > data.length) fail('gzip-truncated', 'no trailer');
  const crc = (data[p]! | (data[p + 1]! << 8) | (data[p + 2]! << 16) | (data[p + 3]! << 24)) >>> 0;
  const isize = (data[p + 4]! | (data[p + 5]! << 8) | (data[p + 6]! << 16) | (data[p + 7]! << 24)) >>> 0;
  p += 8;
  if (crc !== crc32(out)) fail('gzip-crc');
  if (isize !== out.length % 2 ** 32) fail('gzip-isize');
  if (p !== data.length) fail('gzip-trailing', 'bytes or a second member after the first');
  return out;
}
