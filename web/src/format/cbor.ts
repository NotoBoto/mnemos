// Deterministic CBOR (RFC 8949, 4.2.1) as Mnemos v1 uses it (CRYPTO-7-a):
// shortest lengths, sorted map keys, no indefinite lengths, no tags, no floats,
// no duplicate keys, nothing after the value, integers within ±(2^53 − 1).
// Final rule: re-encoding the decoded value must give the same bytes.
import { compareBytes, fail, MAX_SAFE } from './bytes';

export type CborValue = number | string | Uint8Array | boolean | null | CborValue[] | CborMap;

/** A CBOR map; keys keep their decoded order (which deterministic CBOR fixes). */
export class CborMap {
  constructor(readonly entries: [CborValue, CborValue][]) {}

  /** Value of a text key, or `undefined` when absent. */
  get(key: string): CborValue | undefined {
    for (const [k, v] of this.entries) if (k === key) return v;
    return undefined;
  }

  has(key: string): boolean {
    return this.entries.some(([k]) => k === key);
  }

  /** Text keys of the map; a non-text key raises `cbor-key`. */
  textKeys(): string[] {
    return this.entries.map(([k]) => (typeof k === 'string' ? k : fail('cbor-key', 'non-text key')));
  }

  static of(obj: Record<string, CborValue>): CborMap {
    return new CborMap(Object.entries(obj));
  }
}

/** Parse limit for elements of one value (SYNC-4.4: records stay within half of it). */
export const DEFAULT_MAX_ITEMS = 100_000;
/** Nesting limit (finding Q3 in docs/reviews/TS_READER.md: the core uses 16). */
const MAX_DEPTH = 16;

export interface DecodeOptions {
  maxItems?: number;
}

/** Decodes exactly one deterministic CBOR value from `data` (whole buffer). */
export function decodeCbor(data: Uint8Array, opts: DecodeOptions = {}): CborValue {
  const st = { p: 0, items: 0, maxItems: opts.maxItems ?? DEFAULT_MAX_ITEMS };
  const v = readItem(data, st, 0);
  if (st.p !== data.length) fail('cbor-trailing', 'bytes after the value');
  // The final rule of CRYPTO-7-a: re-encoding must give the same bytes.
  const again = encodeCbor(v);
  if (compareBytes(again, data) !== 0) fail('cbor-noncanonical', 're-encoding differs');
  return v;
}

interface State {
  p: number;
  items: number;
  maxItems: number;
}

function need(data: Uint8Array, st: State, n: number): void {
  if (n < 0 || st.p + n > data.length) fail('cbor-truncated');
}

function readArg(data: Uint8Array, st: State, info: number): number {
  if (info < 24) return info;
  let n: number;
  let min: number;
  if (info === 24) {
    need(data, st, 1);
    n = data[st.p]!;
    st.p += 1;
    min = 24;
  } else if (info === 25) {
    need(data, st, 2);
    n = (data[st.p]! << 8) | data[st.p + 1]!;
    st.p += 2;
    min = 0x100;
  } else if (info === 26) {
    need(data, st, 4);
    n = ((data[st.p]! << 24) | (data[st.p + 1]! << 16) | (data[st.p + 2]! << 8) | data[st.p + 3]!) >>> 0;
    st.p += 4;
    min = 0x10000;
  } else if (info === 27) {
    need(data, st, 8);
    const hi =
      ((data[st.p]! << 24) | (data[st.p + 1]! << 16) | (data[st.p + 2]! << 8) | data[st.p + 3]!) >>> 0;
    const lo =
      ((data[st.p + 4]! << 24) | (data[st.p + 5]! << 16) | (data[st.p + 6]! << 8) | data[st.p + 7]!) >>> 0;
    st.p += 8;
    if (hi > 0x1fffff) fail('cbor-int-range', 'above 2^53 - 1');
    n = hi * 2 ** 32 + lo;
    min = 2 ** 32;
  } else if (info === 31) {
    fail('cbor-indefinite');
  } else {
    fail('cbor-reserved', `additional info ${info}`);
  }
  if (n < min) fail('cbor-noncanonical', 'not the shortest length');
  return n;
}

function readItem(data: Uint8Array, st: State, depth: number): CborValue {
  if (depth > MAX_DEPTH) fail('cbor-depth');
  if (++st.items > st.maxItems) fail('cbor-too-many-items');
  need(data, st, 1);
  const ib = data[st.p++]!;
  const major = ib >> 5;
  const info = ib & 31;
  switch (major) {
    case 0: {
      const n = readArg(data, st, info);
      if (n > MAX_SAFE) fail('cbor-int-range');
      return n;
    }
    case 1: {
      const n = readArg(data, st, info);
      if (n > MAX_SAFE - 1) fail('cbor-int-range');
      return -1 - n;
    }
    case 2: {
      const n = readArg(data, st, info);
      need(data, st, n);
      const b = data.slice(st.p, st.p + n);
      st.p += n;
      return b;
    }
    case 3: {
      const n = readArg(data, st, info);
      need(data, st, n);
      let s: string;
      try {
        // Default TextDecoder drops a leading BOM, so a string with a BOM fails the
        // re-encoding check, as CRYPTO-7-a says.
        s = utf8Decoder.decode(data.subarray(st.p, st.p + n));
      } catch {
        fail('cbor-utf8');
      }
      st.p += n;
      return s;
    }
    case 4: {
      const n = readArg(data, st, info);
      if (n > data.length - st.p) fail('cbor-truncated');
      const arr: CborValue[] = [];
      for (let i = 0; i < n; i++) arr.push(readItem(data, st, depth + 1));
      return arr;
    }
    case 5: {
      const n = readArg(data, st, info);
      if (n * 2 > data.length - st.p) fail('cbor-truncated');
      const entries: [CborValue, CborValue][] = [];
      let prevKey: Uint8Array | null = null;
      for (let i = 0; i < n; i++) {
        const start = st.p;
        const k = readItem(data, st, depth + 1);
        // Map keys are integers or text only (finding Q20).
        if (typeof k !== 'number' && typeof k !== 'string') fail('cbor-key-type');
        const keyBytes = data.subarray(start, st.p);
        if (prevKey) {
          const c = compareBytes(prevKey, keyBytes);
          if (c === 0) fail('cbor-duplicate-key');
          if (c > 0) fail('cbor-unsorted-keys');
        }
        prevKey = keyBytes;
        entries.push([k, readItem(data, st, depth + 1)]);
      }
      return new CborMap(entries);
    }
    case 6:
      fail('cbor-tag');
    // falls through (fail never returns)
    default: {
      // major 7
      if (info === 20) return false;
      if (info === 21) return true;
      if (info === 22) return null;
      if (info >= 25 && info <= 27) fail('cbor-float');
      if (info === 31) fail('cbor-indefinite');
      fail('cbor-simple', `simple value ${info}`);
    }
  }
}

/** One decoder for every string: a new one per string costs millions of objects (SHARE-4-b). */
const utf8Decoder = new TextDecoder('utf-8', { fatal: true });

/** Growing output buffer: one allocation per doubling, not one per item (SHARE-4-b sizes). */
class Writer {
  buf = new Uint8Array(64);
  len = 0;

  private room(n: number): void {
    if (this.len + n <= this.buf.length) return;
    let cap = this.buf.length * 2;
    while (cap < this.len + n) cap *= 2;
    const b = new Uint8Array(cap);
    b.set(this.buf.subarray(0, this.len));
    this.buf = b;
  }

  byte(x: number): void {
    this.room(1);
    this.buf[this.len++] = x;
  }

  bytes(b: Uint8Array): void {
    this.room(b.length);
    this.buf.set(b, this.len);
    this.len += b.length;
  }

  head(major: number, n: number): void {
    const m = major << 5;
    if (n < 24) this.byte(m | n);
    else if (n < 0x100) {
      this.byte(m | 24);
      this.byte(n);
    } else if (n < 0x10000) {
      this.byte(m | 25);
      this.byte(n >> 8);
      this.byte(n & 0xff);
    } else if (n < 2 ** 32) {
      this.byte(m | 26);
      for (let s = 24; s >= 0; s -= 8) this.byte((n >>> s) & 0xff);
    } else {
      const hi = Math.floor(n / 2 ** 32);
      const lo = n % 2 ** 32;
      this.byte(m | 27);
      for (let s = 24; s >= 0; s -= 8) this.byte((hi >>> s) & 0xff);
      for (let s = 24; s >= 0; s -= 8) this.byte((lo >>> s) & 0xff);
    }
  }

  result(): Uint8Array {
    return this.buf.slice(0, this.len);
  }
}

const textEncoder = new TextEncoder();

/** Encoded text keys: map keys repeat in every entry of a manifest. */
const keyCache = new Map<string, Uint8Array>();

function encodeKey(k: CborValue): Uint8Array {
  if (typeof k !== 'string') return encodeCbor(k);
  let b = keyCache.get(k);
  if (!b) {
    b = encodeCbor(k);
    if (keyCache.size < 4096) keyCache.set(k, b);
  }
  return b;
}

/** Deterministic encoding; map keys are sorted by their encoded bytes. */
export function encodeCbor(v: CborValue): Uint8Array {
  const w = new Writer();
  enc(v, w);
  return w.result();
}

function enc(v: CborValue, w: Writer): void {
  if (v === null) w.byte(0xf6);
  else if (v === false) w.byte(0xf4);
  else if (v === true) w.byte(0xf5);
  else if (typeof v === 'number') {
    if (!Number.isSafeInteger(v)) fail('cbor-int-range', String(v));
    if (v >= 0) w.head(0, v);
    else w.head(1, -1 - v);
  } else if (typeof v === 'string') {
    const b = textEncoder.encode(v);
    w.head(3, b.length);
    w.bytes(b);
  } else if (v instanceof Uint8Array) {
    w.head(2, v.length);
    w.bytes(v);
  } else if (Array.isArray(v)) {
    w.head(4, v.length);
    for (const x of v) enc(x, w);
  } else {
    // Only the keys are encoded apart (they are small); values go straight into the buffer.
    const pairs = v.entries.map(([k, x]) => [encodeKey(k), x] as const);
    pairs.sort((a, b) => compareBytes(a[0], b[0]));
    w.head(5, pairs.length);
    for (const [k, x] of pairs) {
      w.bytes(k);
      enc(x, w);
    }
  }
}
