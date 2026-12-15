// Deterministic CBOR (RFC 8949, 4.2.1) as Mnemos v1 uses it (CRYPTO-7-a):
// shortest lengths, sorted map keys, no indefinite lengths, no tags, no floats,
// no duplicate keys, nothing after the value, integers within ±(2^53 − 1).
// Final rule: re-encoding the decoded value must give the same bytes.
import { compareBytes, concat, fail, MAX_SAFE } from './bytes';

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
        s = new TextDecoder('utf-8', { fatal: true }).decode(data.subarray(st.p, st.p + n));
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

function head(major: number, n: number): Uint8Array {
  const m = major << 5;
  if (n < 24) return Uint8Array.of(m | n);
  if (n < 0x100) return Uint8Array.of(m | 24, n);
  if (n < 0x10000) return Uint8Array.of(m | 25, n >> 8, n & 0xff);
  if (n < 2 ** 32) return Uint8Array.of(m | 26, (n >>> 24) & 0xff, (n >>> 16) & 0xff, (n >>> 8) & 0xff, n & 0xff);
  const hi = Math.floor(n / 2 ** 32);
  const lo = n % 2 ** 32;
  return Uint8Array.of(
    m | 27,
    (hi >>> 24) & 0xff,
    (hi >>> 16) & 0xff,
    (hi >>> 8) & 0xff,
    hi & 0xff,
    (lo >>> 24) & 0xff,
    (lo >>> 16) & 0xff,
    (lo >>> 8) & 0xff,
    lo & 0xff,
  );
}

/** Deterministic encoding; map keys are sorted by their encoded bytes. */
export function encodeCbor(v: CborValue): Uint8Array {
  const out: Uint8Array[] = [];
  enc(v, out);
  return concat(...out);
}

function enc(v: CborValue, out: Uint8Array[]): void {
  if (v === null) out.push(Uint8Array.of(0xf6));
  else if (v === false) out.push(Uint8Array.of(0xf4));
  else if (v === true) out.push(Uint8Array.of(0xf5));
  else if (typeof v === 'number') {
    if (!Number.isSafeInteger(v)) fail('cbor-int-range', String(v));
    out.push(v >= 0 ? head(0, v) : head(1, -1 - v));
  } else if (typeof v === 'string') {
    const b = new TextEncoder().encode(v);
    out.push(head(3, b.length), b);
  } else if (v instanceof Uint8Array) {
    out.push(head(2, v.length), v);
  } else if (Array.isArray(v)) {
    out.push(head(4, v.length));
    for (const x of v) enc(x, out);
  } else {
    const pairs = v.entries.map(([k, x]) => [encodeCbor(k), encodeCbor(x)] as const);
    pairs.sort((a, b) => compareBytes(a[0], b[0]));
    out.push(head(5, pairs.length));
    for (const [k, x] of pairs) out.push(k, x);
  }
}
