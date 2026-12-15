// NFKC over the pinned Unicode 15.1 tables of the core (CRYPTO-4.1-a, CRYPTO-11-b).
// Not String.prototype.normalize: its Unicode version is the browser's, and a link
// password normalised differently derives another key. Same algorithm as
// packages/mnemos_core/lib/src/text/unicode_normalization.dart (UAX #15).
import { CANONICAL, CCC, COMPAT, COMPOSITION_EXCLUSIONS, UNICODE_VERSION } from './unicode_tables.g';

export const NFKC_UNICODE_VERSION = UNICODE_VERSION;

// Hangul constants (Unicode chapter 3.12).
const S_BASE = 0xac00;
const L_BASE = 0x1100;
const V_BASE = 0x1161;
const T_BASE = 0x11a7;
const L_COUNT = 19;
const V_COUNT = 21;
const T_COUNT = 28;
const N_COUNT = V_COUNT * T_COUNT; // 588
const S_COUNT = L_COUNT * N_COUNT; // 11172

interface Tables {
  ccc: Map<number, number>;
  canonical: Map<number, number[]>;
  compat: Map<number, number[]>;
  compose: Map<string, number>;
}

let tables: Tables | null = null;

function parse(table: string, into: Map<number, number[]>): void {
  if (table === '') return;
  for (const e of table.split(';')) {
    const [cp, d] = e.split(':') as [string, string];
    into.set(
      parseInt(cp, 16),
      d.split(' ').map((x) => parseInt(x, 16)),
    );
  }
}

function load(): Tables {
  if (tables) return tables;
  const ccc = new Map<number, number>();
  for (const e of CCC.split(';')) {
    const [cp, c] = e.split(':') as [string, string];
    ccc.set(parseInt(cp, 16), parseInt(c, 10));
  }
  const canonical = new Map<number, number[]>();
  const compat = new Map<number, number[]>();
  parse(CANONICAL, canonical);
  parse(COMPAT, compat);
  const excluded = new Set(
    COMPOSITION_EXCLUSIONS.split(' ')
      .filter((h) => h !== '')
      .map((h) => parseInt(h, 16)),
  );
  const compose = new Map<string, number>();
  for (const [cp, d] of canonical) {
    if (d.length === 2 && !excluded.has(cp)) compose.set(`${d[0]}:${d[1]}`, cp);
  }
  tables = { ccc, canonical, compat, compose };
  return tables;
}

function decompose(t: Tables, cp: number, out: number[]): void {
  const s = cp - S_BASE;
  if (s >= 0 && s < S_COUNT) {
    out.push(L_BASE + Math.floor(s / N_COUNT), V_BASE + Math.floor((s % N_COUNT) / T_COUNT));
    const tt = T_BASE + (s % T_COUNT);
    if (tt !== T_BASE) out.push(tt);
    return;
  }
  const d = t.canonical.get(cp) ?? t.compat.get(cp);
  if (!d) {
    out.push(cp);
    return;
  }
  for (const x of d) decompose(t, x, out);
}

/** Canonical ordering: stable sort of each run of non-starters by ccc. */
function reorder(t: Tables, cps: number[]): void {
  const ccc = (c: number) => t.ccc.get(c) ?? 0;
  let i = 0;
  while (i < cps.length) {
    if (ccc(cps[i]!) === 0) {
      i++;
      continue;
    }
    const start = i;
    while (i < cps.length && ccc(cps[i]!) !== 0) i++;
    for (let a = start + 1; a < i; a++) {
      const x = cps[a]!;
      let b = a - 1;
      while (b >= start && ccc(cps[b]!) > ccc(x)) {
        cps[b + 1] = cps[b]!;
        b--;
      }
      cps[b + 1] = x;
    }
  }
}

function pair(t: Tables, a: number, b: number): number | undefined {
  const l = a - L_BASE;
  if (l >= 0 && l < L_COUNT) {
    const v = b - V_BASE;
    if (v >= 0 && v < V_COUNT) return S_BASE + (l * V_COUNT + v) * T_COUNT;
  }
  const s = a - S_BASE;
  if (s >= 0 && s < S_COUNT && s % T_COUNT === 0) {
    const tt = b - T_BASE;
    if (tt > 0 && tt < T_COUNT) return a + tt;
  }
  return t.compose.get(`${a}:${b}`);
}

/** Canonical composition (UAX #15). */
function composeInPlace(t: Tables, cps: number[]): void {
  let starterPos = -1;
  let lastCcc = -1;
  let w = 0;
  for (let r = 0; r < cps.length; r++) {
    const cp = cps[r]!;
    const c = t.ccc.get(cp) ?? 0;
    if (starterPos >= 0) {
      const blocked = lastCcc !== -1 && (lastCcc === 0 || lastCcc >= c);
      if (!blocked) {
        const composite = pair(t, cps[starterPos]!, cp);
        if (composite !== undefined) {
          cps[starterPos] = composite;
          continue;
        }
      }
    }
    if (c === 0) {
      starterPos = w;
      lastCcc = -1;
    } else {
      lastCcc = c;
    }
    cps[w++] = cp;
  }
  cps.length = w;
}

/** NFKC of `s` with the pinned tables. Lone surrogates pass through unchanged, as in the core. */
export function nfkc(s: string): string {
  const t = load();
  const out: number[] = [];
  for (const ch of s) decompose(t, ch.codePointAt(0)!, out);
  reorder(t, out);
  composeInPlace(t, out);
  let r = '';
  for (let i = 0; i < out.length; i += 4096) r += String.fromCodePoint(...out.slice(i, i + 4096));
  return r;
}
