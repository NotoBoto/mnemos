// Minimal read-only reader of the SQLite file format (https://www.sqlite.org/fileformat2.html),
// enough for a snapshot (INDEX_SYNC_SPEC.md 6.1): header, schema table, rowid tables with
// overflow pages, record format. No SQL engine, no WebAssembly, no writes.
import { fail, readU16, readU32 } from './bytes';

export type SqlValue = null | number | string | Uint8Array;

export interface SqlTable {
  name: string;
  sql: string;
  rootPage: number;
  columns: string[];
  /** Index of the INTEGER PRIMARY KEY column (rowid alias), or -1. */
  rowidColumn: number;
  withoutRowid: boolean;
}

const MAGIC = 'SQLite format 3\0';

export class SqliteFile {
  readonly pageSize: number;
  readonly usable: number;
  readonly pageCount: number;
  readonly encoding: number;
  readonly tables = new Map<string, SqlTable>();
  /** Every row of the schema table: tables, indexes, views, triggers. */
  readonly schema: { type: string; name: string; sql: string | null }[] = [];

  constructor(readonly db: Uint8Array) {
    if (db.length < 100) fail('sqlite-truncated');
    for (let i = 0; i < 16; i++) if (db[i] !== MAGIC.charCodeAt(i)) fail('sqlite-magic');
    const ps = readU16(db, 16);
    this.pageSize = ps === 1 ? 65536 : ps;
    if (this.pageSize < 512 || (this.pageSize & (this.pageSize - 1)) !== 0) fail('sqlite-page-size');
    this.usable = this.pageSize - db[20]!;
    if (db.length % this.pageSize !== 0) fail('sqlite-size');
    this.pageCount = db.length / this.pageSize;
    // Text encoding: 1 = UTF-8. A snapshot in another encoding is rejected (6.1).
    this.encoding = readU32(db, 56);
    if (this.encoding !== 1) fail('sqlite-encoding', 'snapshot must be UTF-8');
    for (const row of this.scan(1)) {
      const [type, name, , rootPage, sql] = row.values;
      if (typeof type !== 'string' || typeof name !== 'string') fail('sqlite-schema');
      this.schema.push({ type, name, sql: typeof sql === 'string' ? sql : null });
      if (type === 'table' && typeof name === 'string' && typeof sql === 'string' && typeof rootPage === 'number') {
        const { columns, rowidColumn, withoutRowid } = parseCreateTable(sql);
        this.tables.set(name, { name, sql, rootPage, columns, rowidColumn, withoutRowid });
      }
    }
  }

  private page(n: number): number {
    if (n < 1 || n > this.pageCount) fail('sqlite-page', String(n));
    return (n - 1) * this.pageSize;
  }

  /** All rows of a table b-tree in rowid order. */
  *scan(rootPage: number): Generator<{ rowid: number; values: SqlValue[] }> {
    yield* this.walk(rootPage, new Set<number>(), 0);
  }

  private *walk(pageNo: number, visited: Set<number>, depth: number): Generator<{ rowid: number; values: SqlValue[] }> {
    if (depth > 64 || visited.has(pageNo)) fail('sqlite-loop');
    visited.add(pageNo);
    const base = this.page(pageNo);
    const hdr = pageNo === 1 ? base + 100 : base;
    const db = this.db;
    const type = db[hdr]!;
    const cells = readU16(db, hdr + 3);
    if (type === 0x05) {
      const right = readU32(db, hdr + 8);
      for (let i = 0; i < cells; i++) {
        const cp = base + readU16(db, hdr + 12 + 2 * i);
        yield* this.walk(readU32(db, cp), visited, depth + 1);
      }
      yield* this.walk(right, visited, depth + 1);
    } else if (type === 0x0d) {
      for (let i = 0; i < cells; i++) {
        let p = base + readU16(db, hdr + 8 + 2 * i);
        const [payloadLen, a] = varint(db, p);
        p += a;
        const [rowid, b] = varint(db, p);
        p += b;
        const payload = this.payload(p, payloadLen, base);
        yield { rowid, values: parseRecord(payload) };
      }
    } else {
      fail('sqlite-page-type', `0x${type.toString(16)} in a table b-tree`);
    }
  }

  /** Local payload plus overflow chain (table b-tree leaf rules). */
  private payload(p: number, len: number, pageBase: number): Uint8Array {
    const u = this.usable;
    const x = u - 35;
    if (len <= x) {
      if (p + len > pageBase + this.pageSize) fail('sqlite-cell');
      return this.db.slice(p, p + len);
    }
    const m = Math.floor(((u - 12) * 32) / 255) - 23;
    const k = m + ((len - m) % (u - 4));
    const local = k <= x ? k : m;
    if (p + local + 4 > pageBase + this.pageSize) fail('sqlite-cell');
    const out = new Uint8Array(len);
    out.set(this.db.subarray(p, p + local), 0);
    let o = local;
    let next = readU32(this.db, p + local);
    let guard = 0;
    while (o < len) {
      if (next === 0 || ++guard > this.pageCount) fail('sqlite-overflow');
      const ob = this.page(next);
      next = readU32(this.db, ob);
      const n = Math.min(u - 4, len - o);
      out.set(this.db.subarray(ob + 4, ob + 4 + n), o);
      o += n;
    }
    return out;
  }

  /** Rows of a table as arrays in column declaration order. */
  rows(name: string): SqlValue[][] {
    const t = this.tables.get(name) ?? fail('sqlite-no-table', name);
    if (t.withoutRowid) fail('sqlite-without-rowid', name);
    const out: SqlValue[][] = [];
    for (const r of this.scan(t.rootPage)) {
      const vals = r.values;
      // A snapshot is written whole: a record with fewer or more values is an error.
      if (vals.length !== t.columns.length) fail('sqlite-record-columns', name);
      if (t.rowidColumn >= 0) vals[t.rowidColumn] = r.rowid;
      out.push(vals);
    }
    return out;
  }
}

function varint(d: Uint8Array, p: number): [number, number] {
  let v = 0n;
  for (let i = 0; i < 9; i++) {
    if (p + i >= d.length) fail('sqlite-varint');
    const b = d[p + i]!;
    if (i === 8) {
      v = (v << 8n) | BigInt(b);
      return [toSafe(BigInt.asIntN(64, v)), 9];
    }
    v = (v << 7n) | BigInt(b & 0x7f);
    if (!(b & 0x80)) return [toSafe(BigInt.asIntN(64, v)), i + 1];
  }
  fail('sqlite-varint');
}

function toSafe(v: bigint): number {
  if (v > BigInt(Number.MAX_SAFE_INTEGER) || v < -BigInt(Number.MAX_SAFE_INTEGER)) fail('sqlite-int-range');
  return Number(v);
}

function parseRecord(p: Uint8Array): SqlValue[] {
  const [hlen, a] = varint(p, 0);
  let h = a;
  let o = hlen;
  const out: SqlValue[] = [];
  while (h < hlen) {
    const [st, n] = varint(p, h);
    h += n;
    if (st === 0) out.push(null);
    else if (st >= 1 && st <= 6) {
      const size = [0, 1, 2, 3, 4, 6, 8][st]!;
      if (o + size > p.length) fail('sqlite-record');
      let v = 0n;
      for (let i = 0; i < size; i++) v = (v << 8n) | BigInt(p[o + i]!);
      out.push(toSafe(BigInt.asIntN(size * 8, v)));
      o += size;
    } else if (st === 7) fail('sqlite-real', 'floating point values are not used');
    else if (st === 8) out.push(0);
    else if (st === 9) out.push(1);
    else if (st === 10 || st === 11) fail('sqlite-serial-type');
    else {
      const len = st % 2 === 0 ? (st - 12) / 2 : (st - 13) / 2;
      if (o + len > p.length) fail('sqlite-record');
      const b = p.slice(o, o + len);
      o += len;
      if (st % 2 === 0) out.push(b);
      else {
        try {
          out.push(new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(b));
        } catch {
          fail('sqlite-utf8');
        }
      }
    }
  }
  return out;
}

/** Column names of `CREATE TABLE name (...)`, in declaration order. */
export function parseCreateTable(sql: string): { columns: string[]; rowidColumn: number; withoutRowid: boolean } {
  const open = sql.indexOf('(');
  const close = sql.lastIndexOf(')');
  if (open < 0 || close < open) fail('sqlite-schema');
  const body = sql.slice(open + 1, close);
  const withoutRowid = /WITHOUT\s+ROWID/i.test(sql.slice(close));
  const parts: string[] = [];
  let depth = 0;
  let cur = '';
  for (const ch of body) {
    if (ch === '(') depth++;
    if (ch === ')') depth--;
    if (ch === ',' && depth === 0) {
      parts.push(cur);
      cur = '';
    } else cur += ch;
  }
  parts.push(cur);
  const columns: string[] = [];
  let rowidColumn = -1;
  for (const raw of parts) {
    const def = raw.trim();
    if (/^(PRIMARY|UNIQUE|CHECK|FOREIGN|CONSTRAINT)\b/i.test(def)) continue;
    const m = /^("[^"]+"|`[^`]+`|\[[^\]]+\]|[A-Za-z_][A-Za-z0-9_]*)\s*(.*)$/s.exec(def);
    if (!m) fail('sqlite-schema', def);
    const name = m[1]!.replace(/^["`[]|["`\]]$/g, '');
    if (/^INTEGER\s+PRIMARY\s+KEY\b/i.test(m[2]!.trim())) rowidColumn = columns.length;
    columns.push(name);
  }
  return { columns, rowidColumn, withoutRowid };
}
