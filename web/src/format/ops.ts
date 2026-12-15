// Operation schema (INDEX_SYNC_SPEC.md 4.2, 4.4). An operation with an unknown type,
// an unknown or missing field, a field of the wrong type or out of range is "not
// understood" (SYNC-4.2-u). Where the spec leaves a type open, the choice follows the
// compatibility corpus and is listed in docs/reviews/TS_READER.md (finding S1).
import { CborMap, CborValue } from './cbor';
import { DATE_LIMIT_MS } from './caption';

type Check = (v: CborValue) => boolean;

const id: Check = (v) => v instanceof Uint8Array && v.length === 16;
const b32: Check = (v) => v instanceof Uint8Array && v.length === 32;
const bytes: Check = (v) => v instanceof Uint8Array;
const uint: Check = (v) => typeof v === 'number' && v >= 0;
const int: Check = (v) => typeof v === 'number';
const text: Check = (v) => typeof v === 'string';
const bool: Check = (v) => typeof v === 'boolean';
const any: Check = () => true;
/** User dates: signed ms within ±8.64·10^15 (SYNC-4.4-t). */
const date: Check = (v) => typeof v === 'number' && Math.abs(v) <= DATE_LIMIT_MS;
const nullable =
  (c: Check): Check =>
  (v) =>
    v === null || c(v);
const oneOf =
  (...xs: (number | string)[]): Check =>
  (v) =>
    (typeof v === 'number' || typeof v === 'string') && xs.includes(v);
const arrayOf =
  (c: Check, nonEmpty = false): Check =>
  (v) =>
    Array.isArray(v) && (!nonEmpty || v.length > 0) && v.every(c);
const objectType: Check = (v) => typeof v === 'number' && v >= 1 && v <= 8 && v !== 7; // CRYPTO-5.7-a

interface Shape {
  req: Record<string, Check>;
  opt?: Record<string, Check>;
  /** Extra rule over the whole map. */
  rule?: (m: CborMap) => boolean;
}

const mapOf =
  (s: Shape): Check =>
  (v) =>
    v instanceof CborMap && checkShape(v, s, false) === null;

const part = mapOf({ req: { msg_id: uint, part_hash: b32 } });
const media = mapOf({
  req: {},
  opt: {
    taken_at: date,
    width: uint,
    height: uint,
    duration_ms: uint,
    orientation: uint,
    lat_e7: int,
    lon_e7: int,
    camera: text,
    live_pair_id: id,
  },
});

const album: Shape = { req: { album_id: id }, opt: { name: text, cover: id, sort: int } };
const node: Shape = { req: { node_id: id } };

export const OP_SHAPES: Record<string, Shape> = {
  'device.register': { req: { device_id: id, name: text, platform: text }, opt: { app_version: text, rules_max: uint } },
  'device.seen': { req: { upto_msg: uint } },
  'device.retire': { req: { device_id: id } },
  'object.add': {
    req: { object_id: id, type: objectType, fk: b32, size: uint, mime: text, padded: bool, parts: arrayOf(part, true) },
    opt: { cid: b32, media },
  },
  'object.set_cid': { req: { object_id: id, cid: b32 } },
  'object.reencrypt': { req: { old_object_id: id, new_object_id: id, fk: b32, parts: arrayOf(part, true) } },
  'node.create': {
    req: { node_id: id, parent_id: nullable(id), kind: oneOf(1, 2, 3), name: text, modified_at: date },
    opt: { object_id: id, target_id: id },
    // A file has object_id, a shortcut target_id, a folder neither (SYNC-4.4-a).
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
    opt: { starred: bool, color: nullable(int), description: nullable(text), hidden: bool, archived: bool },
  },
  'node.version': { req: { node_id: id, object_id: id, base_object_id: id, modified_at: date } },
  'node.revert': { req: { node_id: id, object_id: id } },
  'node.trash': node,
  'node.untrash': node,
  'node.purge': node,
  'conflict.resolve': {
    req: { node_id: id },
    opt: { keep: id, split: arrayOf(mapOf({ req: { object_id: id, new_node_id: id } }), true) },
    rule: (m) => m.has('keep') !== m.has('split'),
  },
  'media.edit': {
    req: { object_id: id },
    opt: { taken_at: nullable(date), lat_e7: nullable(int), lon_e7: nullable(int) },
  },
  'thumbs.add': { req: { pack_id: id, entries: arrayOf(mapOf({ req: { object_id: id, size_class: oneOf(1, 2), idx: uint } })) } },
  'texts.add': { req: { pack_id: id, entries: arrayOf(mapOf({ req: { object_id: id, idx: uint } })) } },
  'packs.repack': {
    req: {
      old_pack_ids: arrayOf(id),
      new_pack_id: id,
      entries: arrayOf(mapOf({ req: { object_id: id, idx: uint }, opt: { size_class: oneOf(1, 2) } })),
    },
  },
  'album.create': album,
  'album.update': album,
  'album.delete': album,
  'album.add': { req: { album_id: id, node_ids: arrayOf(id) } },
  'album.remove': { req: { album_id: id, node_ids: arrayOf(id) } },
  'share.create': {
    req: {
      share_id: id,
      kind: oneOf('file', 'files', 'folder', 'album'),
      live: bool,
      mfk: b32,
      password: bool,
      share_msg_ids: arrayOf(uint),
      node_ids: arrayOf(id),
    },
    opt: { link_key: text, manifest_object: id, manifest_msg_id: uint, invite_hash: text, expires_at: uint },
  },
  'share.revoke': { req: { share_id: id } },
  'share.update': { req: { share_id: id, revision: uint } },
  'setting.set': { req: { scope: oneOf('app', 'profile'), key: text }, opt: { value: any } },
  'object.gc': { req: { object_id: id } },
  'keys.update': { req: { key_version: uint, keys_hash: b32 } },
  'keys.rotate': { req: { new_version: uint, keys_hash: b32 } },
  'keys.reencrypt_progress': { req: { upto_object: id } },
  checkpoint: { req: { upto_msg: uint, rules_version: uint, state_hash: b32 } },
  'rules.upgrade': { req: { rules_version: uint } },
  'history.compact': { req: { snapshot_object: id, upto_msg: uint, state_hash: b32 } },
  'device.send': { req: { send_id: id, to_device: id, kind: oneOf(0, 1, 2) }, opt: { object_id: id, name: text, text } },
  'device.send_done': { req: { send_id: id } },
  'mirror.set': { req: { mirror_id: id, kind: oneOf(0, 1), enabled: bool }, opt: { filter: bytes, target: bytes } },
  'mirror.seen': { req: { mirror_id: id, upto_msg: uint } },
  'mirror.take': { req: { mirror_id: id } },
  'channel.switch': { req: { epoch: uint, storage_id: id, from_upto_msg: uint, snapshot_object: id, state_hash: b32 } },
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
