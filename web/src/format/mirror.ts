// Mirror map batches (INDEX_SYNC_SPEC.md 12.2, SYNC-12.2-a) and disk mirror paths
// (12.3, SYNC-12.3-a).
import { fail } from './bytes';
import { CborMap, CborValue, decodeCbor } from './cbor';
import { parsePartFileName } from './object';
import { JOURNAL_PREFIX } from './envelope';

export const MapKind = { Part: 1, Journal: 2, Service: 3 } as const;

export interface MapEntry {
  msgId: number;
  date: number;
  kind: number;
  /** msg_id of the copy in a mirror channel, a relative path on disk, or null (filtered out). */
  place: number | string | null;
}

export interface MapBatch {
  v: number;
  mirrorId: Uint8Array;
  n: number;
  epoch: number;
  entries: MapEntry[];
}

/** Parses a map batch `{v: 1, mirror, n, epoch, e: [[msg_id, date, kind, place]…]}`. */
export function parseMapBatch(cbor: Uint8Array): MapBatch {
  const v = decodeCbor(cbor);
  if (!(v instanceof CborMap)) fail('map-not-map');
  for (const k of v.textKeys()) if (!['v', 'mirror', 'n', 'epoch', 'e'].includes(k)) fail('map-unknown-key', k);
  if (v.get('v') !== 1) fail('map-version');
  const mirror = v.get('mirror');
  if (!(mirror instanceof Uint8Array) || mirror.length !== 16) fail('map-mirror');
  const n = v.get('n');
  const epoch = v.get('epoch');
  if (typeof n !== 'number' || n < 0 || typeof epoch !== 'number' || epoch < 0) fail('map-field');
  const e = v.get('e');
  if (!Array.isArray(e)) fail('map-entries');
  let prev = -1;
  const entries = e.map((x: CborValue): MapEntry => {
    if (!Array.isArray(x) || x.length !== 4) fail('map-entry');
    const [msgId, date, kind, place] = x;
    if (typeof msgId !== 'number' || msgId < 0 || typeof date !== 'number' || date < 0) fail('map-entry');
    if (kind !== 1 && kind !== 2 && kind !== 3) fail('map-kind');
    if (!(place === null || (typeof place === 'number' && place >= 0) || typeof place === 'string')) fail('map-place');
    if (typeof place === 'string' && !isSafeRelativePath(place)) fail('map-place', 'unsafe path');
    if (msgId <= prev) fail('map-order', 'entries by increasing msg_id');
    prev = msgId;
    return { msgId, date, kind, place };
  });
  return { v: 1, mirrorId: mirror, n, epoch, entries };
}

/** A relative path inside the mirror folder: no root, no `..`, no backslash, no empty segment. */
export function isSafeRelativePath(p: string): boolean {
  if (p.length === 0 || p.startsWith('/') || p.includes('\\') || p.includes('\0')) return false;
  // Paths of SYNC-12.3-a use only [A-Za-z0-9._-] in each segment.
  return p.split('/').every((s) => /^[A-Za-z0-9._-]+$/.test(s) && s !== '.' && s !== '..');
}

/**
 * Path of a copied message in a disk mirror (SYNC-12.3-a): journal records by the `μj1:`
 * prefix, parts by the document name, other documents and texts under `meta/`.
 */
export function mirrorPath(msgId: number, text: string | null, fileName: string | null): string {
  if (fileName !== null) {
    const p = parsePartFileName(fileName);
    if (p) return `objects/${p.objectId}/${p.partIndex}.mnm`;
    const base = fileName.split('/').pop()!;
    const safe = fileName === base && /^[A-Za-z0-9._-]+$/.test(base) ? base : 'doc';
    return `meta/${msgId}-${safe}`;
  }
  if (text !== null && text.startsWith(JOURNAL_PREFIX)) return `journal/${msgId}.mnj`;
  return `meta/${msgId}.txt`;
}
