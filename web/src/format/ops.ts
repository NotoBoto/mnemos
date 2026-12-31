// Operation schema: the field table of INDEX_SYNC_SPEC.md 4.4 (question Q11 of
// docs/reviews/TS_READER.md) and its cross-field rules. An operation with an unknown
// type, an unknown or missing field, a field of the wrong type or out of range is "not
// understood" (SYNC-4.2-u).
import { CborMap, CborValue } from './cbor';
import { DATE_LIMIT_MS } from './caption';
import { bytesEqual } from './bytes';

type Check = (v: CborValue) => boolean;

const id: Check = (v) => v instanceof Uint8Array && v.length === 16;
const key: Check = (v) => v instanceof Uint8Array && v.length === 32;
const bytes: Check = (v) => v instanceof Uint8Array;
/** `uint`, `uint ≥ min`, `uint min…max` of the table in INDEX_SYNC_SPEC.md 4.4. */
const uint =
  (min = 0, max = Number.MAX_SAFE_INTEGER): Check =>
  (v) =>
    typeof v === 'number' && v >= min && v <= max;
/** `int min…max`. */
const int =
  (min: number, max: number): Check =>
  (v) =>
    typeof v === 'number' && v >= min && v <= max;
const text: Check = (v) => typeof v === 'string';
const bool: Check = (v) => typeof v === 'boolean';
const any: Check = () => true;
/** User dates: signed ms within ±8.64·10^15 (SYNC-4.4-t). */
const date = int(-DATE_LIMIT_MS, DATE_LIMIT_MS);
/** Share expiry: signed Unix seconds within ±8.64·10^12 (SYNC-5.3-s). */
const seconds = int(-DATE_LIMIT_MS / 1000, DATE_LIMIT_MS / 1000);
const lat = int(-900_000_000, 900_000_000);
const lon = int(-1_800_000_000, 1_800_000_000);
const nullable =
  (c: Check): Check =>
  (v) =>
    v === null || c(v);
const oneOf =
  (...xs: string[]): Check =>
  (v) =>
    typeof v === 'string' && xs.includes(v);
const arrayOf =
  (c: Check, nonEmpty = false): Check =>
  (v) =>
    Array.isArray(v) && (!nonEmpty || v.length > 0) && v.every(c);

interface Shape {
  req: Record<string, Check>;
  opt?: Record<string, Check>;
  /** Cross-field rule over the whole map (the paragraph after the table). */
  rule?: (m: CborMap) => boolean;
}

const mapOf =
  (s: Shape): Check =>
  (v) =>
    v instanceof CborMap && checkShape(v, s, false) === null;

const part = mapOf({ req: { msg_id: uint(1), part_hash: key } });
/** Place of a nested object in a container; `len ≥ 112` = header + one tag (CRYPTO-5.7-c). */
const place = { off: uint(), len: uint(112) };
/** Largest plaintext of a container without padding, 128 MiB (CRYPTO-5.7-b). */
const MAX_CONTAINER_PLAINTEXT = 128 * 1024 * 1024;

/** `in` of `object.add` and `object.reencrypt`: the file lies in container `o` (SYNC-4.5-b). */
const inside = mapOf({ req: { o: id, ...place } });
const media = mapOf({
  req: {},
  opt: {
    taken_at: date,
    width: uint(),
    height: uint(),
    duration_ms: uint(),
    orientation: uint(0, 8),
    lat_e7: lat,
    lon_e7: lon,
    camera: text,
    live_pair_id: id,
  },
});

const node: Shape = { req: { node_id: id } };

/** The field table of INDEX_SYNC_SPEC.md 4.4 (SYNC-4.4-a), one entry per row. */
export const OP_SHAPES: Record<string, Shape> = {
  'device.register': { req: { device_id: id, name: text, platform: text, rules_max: uint(1) }, opt: { app_version: text } },
  'device.seen': { req: { upto_msg: uint() } },
  'device.retire': { req: { device_id: id } },
  'object.add': {
    req: { object_id: id, type: uint(1, 8), fk: key, size: uint(), mime: text, padded: bool, parts: arrayOf(part) },
    opt: { in: inside, cid: key, media },
    // `parts` is not empty exactly when there is no `in`; `in` only for a file (type 1);
    // a container (7) has one part, padding, no `cid` and `media`, at most 128 MiB (4.5, CRYPTO-5.7-b).
    rule: (m) => {
      const parts = (m.get('parts') as CborValue[]).length;
      const hasIn = m.has('in');
      if (parts > 0 === hasIn) return false;
      const t = m.get('type');
      if (t === 1) return true;
      if (t === 7) {
        const size = m.get('size') as number;
        return !hasIn && parts === 1 && size <= MAX_CONTAINER_PLAINTEXT && m.get('padded') === true && !m.has('cid') && !m.has('media');
      }
      return !hasIn;
    },
  },
  'object.set_cid': { req: { object_id: id, cid: key } },
  'object.reencrypt': {
    req: { old_object_id: id, new_object_id: id, fk: key, parts: arrayOf(part) },
    opt: { in: inside },
    rule: (m) =>
      (m.get('parts') as CborValue[]).length > 0 !== m.has('in') &&
      !bytesEqual(m.get('old_object_id') as Uint8Array, m.get('new_object_id') as Uint8Array),
  },
  'node.create': {
    req: { node_id: id, parent_id: nullable(id), kind: uint(1, 3), name: text, modified_at: date },
    opt: { object_id: id, target_id: id },
    // A folder has neither object_id nor target_id, a file object_id, a shortcut target_id.
    rule: (m) => {
      const k = m.get('kind');
      const o = m.has('object_id');
      const t = m.has('target_id');
      return k === 1 ? !o && !t : k === 2 ? o && !t : !o && t;
    },
  },
  'node.rename': { req: { node_id: id, name: text } },
  'node.move': { req: { node_id: id, parent_id: nullable(id) } },
  'node.set': {
    req: { node_id: id },
    opt: { starred: bool, color: nullable(uint(0, 0xffffffff)), description: nullable(text), hidden: bool, archived: bool },
  },
  'node.version': { req: { node_id: id, object_id: id, base_object_id: id, modified_at: date } },
  'node.revert': { req: { node_id: id, object_id: id } },
  'node.trash': node,
  'node.untrash': node,
  'node.purge': { req: { node_id: id }, opt: { expired: bool } },
  'conflict.resolve': {
    req: { node_id: id },
    opt: { keep: id, split: arrayOf(mapOf({ req: { object_id: id, new_node_id: id } }), true) },
    rule: (m) => m.has('keep') !== m.has('split'),
  },
  'media.edit': {
    req: { object_id: id },
    opt: { taken_at: nullable(date), lat_e7: nullable(lat), lon_e7: nullable(lon) },
  },
  'thumbs.add': { req: { pack_id: id, entries: arrayOf(mapOf({ req: { object_id: id, size_class: uint(1, 2), idx: uint() } })) } },
  'texts.add': { req: { pack_id: id, entries: arrayOf(mapOf({ req: { object_id: id, idx: uint() } })) } },
  'packs.repack': {
    req: {
      old_pack_ids: arrayOf(id),
      new_pack_id: id,
      entries: arrayOf(mapOf({ req: { object_id: id, idx: uint() }, opt: { size_class: uint(1, 2) } })),
    },
  },
  // Container repacked without collected files (SYNC-7.3-d): entries not empty, distinct, not overlapping.
  'container.repack': {
    req: { old_object_id: id, new_object_id: id, entries: arrayOf(mapOf({ req: { object_id: id, ...place } }), true) },
    rule: (m) => {
      if (bytesEqual(m.get('old_object_id') as Uint8Array, m.get('new_object_id') as Uint8Array)) return false;
      const seen = new Set<string>();
      for (const e of m.get('entries') as CborMap[]) {
        const k = Array.from(e.get('object_id') as Uint8Array).join(',');
        if (seen.has(k)) return false;
        seen.add(k);
      }
      const places = (m.get('entries') as CborMap[])
        .map((e) => [e.get('off') as number, e.get('len') as number] as const)
        .sort((a, b) => a[0] - b[0]);
      for (let i = 1; i < places.length; i++) {
        const [prevOff, prevLen] = places[i - 1]!;
        if (prevOff + prevLen > places[i]![0]) return false;
      }
      return true;
    },
  },
  'album.create': { req: { album_id: id, name: text }, opt: { cover: id, sort: uint() } },
  'album.update': { req: { album_id: id }, opt: { name: text, cover: id, sort: uint() } },
  'album.delete': { req: { album_id: id } },
  'album.add': { req: { album_id: id, node_ids: arrayOf(id) } },
  'album.remove': { req: { album_id: id, node_ids: arrayOf(id) } },
  'share.create': {
    req: {
      share_id: id,
      kind: oneOf('file', 'files', 'folder', 'album'),
      live: bool,
      mfk: key,
      password: bool,
      share_msg_ids: arrayOf(uint()),
      node_ids: arrayOf(id),
      title: text,
      allow_save: bool,
    },
    opt: { link_key: text, manifest_object: id, manifest_msg_id: uint(), invite_hash: text, expires_at: seconds, note: text, owner: text },
  },
  'share.revoke': { req: { share_id: id }, opt: { expired: bool } },
  'share.update': { req: { share_id: id, revision: uint(1) } },
  'share.set': {
    req: { share_id: id, revision: uint(1), manifest_object: id },
    opt: { expires_at: nullable(seconds), title: text, note: nullable(text), owner: nullable(text), allow_save: bool },
  },
  'share.rekey': {
    req: { share_id: id, revision: uint(1), mfk: key, password: bool, manifest_object: id, manifest_msg_id: uint(1), share_msg_ids: arrayOf(uint()) },
    opt: { link_key: text, invite_hash: text },
  },
  'share.publish': { req: { share_id: id, revision: uint(1), manifest_object: id, share_msg_ids: arrayOf(uint()) } },
  'setting.set': { req: { scope: oneOf('app', 'profile'), key: text }, opt: { value: any } },
  'object.gc': { req: { object_id: id } },
  'keys.update': { req: { key_version: uint(1), keys_hash: key } },
  'keys.rotate': { req: { new_version: uint(2), keys_hash: key } },
  'keys.reencrypt_progress': { req: { upto_object: id } },
  checkpoint: { req: { upto_msg: uint(), rules_version: uint(1), state_hash: key } },
  'rules.upgrade': { req: { rules_version: uint(2) } },
  'history.compact': { req: { snapshot_object: id, upto_msg: uint(1), state_hash: key } },
  'device.send': {
    req: { send_id: id, to_device: id, kind: uint(0, 2) },
    opt: { object_id: id, name: text, text },
    // A file (kind 0) has object_id and no text; a text or link (1, 2) the other way round.
    rule: (m) => (m.get('kind') === 0 ? m.has('object_id') && !m.has('text') : m.has('text') && !m.has('object_id')),
  },
  'device.send_done': { req: { send_id: id } },
  'mirror.set': { req: { mirror_id: id, kind: uint(0, 1), enabled: bool }, opt: { filter: bytes, target: bytes } },
  'mirror.seen': { req: { mirror_id: id, upto_msg: uint() } },
  'mirror.take': { req: { mirror_id: id } },
  'channel.switch': { req: { epoch: uint(1), storage_id: id, from_upto_msg: uint(), snapshot_object: id, state_hash: key } },
};

function checkShape(m: CborMap, s: Shape, hasType: boolean): string | null {
  const seen = new Set<string>();
  for (const [k, v] of m.entries) {
    if (typeof k !== 'string') return 'non-text-key';
    if (hasType && k === 't') continue;
    // Own properties only: `constructor` or `toString` must not find Object.prototype.
    const c = Object.hasOwn(s.req, k) ? s.req[k] : s.opt && Object.hasOwn(s.opt, k) ? s.opt[k] : undefined;
    if (!c) return `unknown-field:${k}`;
    if (!c(v)) return `bad-field:${k}`;
    seen.add(k);
  }
  for (const k of Object.keys(s.req)) if (!seen.has(k)) return `missing-field:${k}`;
  if (s.rule && !s.rule(m)) return 'rule';
  return null;
}

/** Returns null for a valid operation, otherwise a short reason ("not understood"). */
export function validateOp(op: CborMap): string | null {
  const t = op.get('t');
  if (typeof t !== 'string') return 'no-type';
  if (!Object.hasOwn(OP_SHAPES, t)) return `unknown-type:${t}`;
  const s = OP_SHAPES[t]!;
  const r = checkShape(op, s, true);
  return r ? `${t}:${r}` : null;
}
