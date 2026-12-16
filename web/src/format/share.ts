// Share manifest (SHARING_SPEC.md 4.1, SHARE-4-a) and the link fragment (5.1, SHARE-5.1-a).
// Written from the specification tables; checked against manifest.json, link_wrap.json and
// negative.json of the core.
import { fail, fromBase64Url, toBase64Url } from './bytes';
import { CborMap, CborValue, decodeCbor } from './cbor';
import { DATE_LIMIT_MS } from './caption';
import { gunzipSingle } from './gzip';
import { checkLinkParams, PasswordLink } from './link';
import { MAX_OBJECT, MAX_PARTS, ObjectType, readObject } from './object';

/** Largest decompressed manifest CBOR (SHARE-4-a). */
export const MANIFEST_CBOR_MAX = 64 * 1024 * 1024;
/** Element limit of the manifest CBOR (SHARE-4-b); 100 000 everywhere else (CRYPTO-7-a). */
export const MANIFEST_MAX_ITEMS = 4_000_000;
export const MANIFEST_KINDS = new Set(['file', 'files', 'folder', 'album']);

export interface ManifestMedia {
  w?: number;
  h?: number;
  durationMs?: number;
  takenAt?: number;
}

export interface ManifestEntry {
  path: string;
  size: number;
  mime: string;
  mtime: number;
  fk: Uint8Array;
  objectId: Uint8Array;
  msgs: number[];
  hashes: Uint8Array[];
  thumb?: number;
  thumbPack?: number;
  media?: ManifestMedia;
}

export interface ManifestPack {
  objectId: Uint8Array;
  fk: Uint8Array;
  size: number;
  msgs: number[];
  hashes: Uint8Array[];
}

export interface Manifest {
  kind: string;
  title: string;
  created: number;
  updated?: number;
  /** Expiry in signed Unix seconds (SHARING_SPEC.md 4.1, 7). */
  expires?: number;
  live: boolean;
  owner?: string;
  note?: string;
  allowSave: boolean;
  entries: ManifestEntry[];
  thumbs?: Uint8Array[];
  thumbPacks?: ManifestPack[];
}

const bad = (what: string): never => fail('manifest', what);

/** A map with only the given text keys; `null` is never a valid value (SHARE-4-a). */
function fields(v: CborValue | undefined, what: string, req: string[], opt: string[] = []): CborMap {
  if (!(v instanceof CborMap)) return bad(`${what} not a map`);
  const known = new Set([...req, ...opt]);
  for (const [k, x] of v.entries) {
    if (typeof k !== 'string' || !known.has(k)) bad(`${what}: unknown key`);
    if (x === null) bad(`${what}: null`);
  }
  for (const k of req) if (!v.has(k)) bad(`${what}: missing ${String(k)}`);
  return v;
}

const isUint = (x: CborValue | undefined): x is number => typeof x === 'number' && x >= 0;

function uint(m: CborMap, k: string, max = Number.MAX_SAFE_INTEGER): number {
  const x = m.get(k);
  if (!isUint(x) || x > max) bad(k);
  return x as number;
}

function date(m: CborMap, k: string): number {
  const x = m.get(k);
  if (typeof x !== 'number' || Math.abs(x) > DATE_LIMIT_MS) bad(k);
  return x as number;
}

function text(m: CborMap, k: string): string {
  const x = m.get(k);
  if (typeof x !== 'string') bad(k);
  return x as string;
}

function bool(m: CborMap, k: string): boolean {
  const x = m.get(k);
  if (typeof x !== 'boolean') bad(k);
  return x as boolean;
}

function bytes(m: CborMap, k: string, len: number): Uint8Array {
  const x = m.get(k);
  if (!(x instanceof Uint8Array) || x.length !== len) bad(k);
  return x as Uint8Array;
}

/** `msgs` (1…529 numbers ≥ 1) and as many `hashes` of 32 bytes. */
function parts(m: CborMap): { msgs: number[]; hashes: Uint8Array[] } {
  const msgs = m.get('msgs');
  const hashes = m.get('hashes');
  if (!Array.isArray(msgs) || msgs.length < 1 || msgs.length > MAX_PARTS) return bad('msgs');
  if (!msgs.every((x) => isUint(x) && x >= 1)) bad('msgs');
  if (!Array.isArray(hashes) || hashes.length !== msgs.length) return bad('hashes');
  if (!hashes.every((x) => x instanceof Uint8Array && x.length === 32)) bad('hashes');
  return { msgs: msgs as number[], hashes: hashes as Uint8Array[] };
}

function checkPath(p: string): void {
  for (const s of p.split('/')) {
    if (s === '' || s === '.' || s === '..' || s.includes('\u0000')) bad('path segment');
  }
}

/** Strict reading of the manifest CBOR (SHARE-4-a). */
export function parseManifestCbor(cbor: Uint8Array): Manifest {
  const raw = decodeCbor(cbor, { maxItems: MANIFEST_MAX_ITEMS });
  // The version first: a newer manifest may have other fields.
  if (raw instanceof CborMap) {
    const v = raw.get('v');
    if (typeof v === 'number' && v !== 1) fail('manifest-version', String(v));
  }
  const m = fields(
    raw,
    'manifest',
    ['v', 'kind', 'title', 'created', 'live', 'allow_save', 'entries'],
    ['updated', 'expires', 'owner', 'note', 'thumbs', 'thumb_packs'],
  );
  if (m.get('v') !== 1) bad('v');
  const kind = text(m, 'kind');
  if (!MANIFEST_KINDS.has(kind)) bad('kind');
  const out: Manifest = {
    kind,
    title: text(m, 'title'),
    created: date(m, 'created'),
    live: bool(m, 'live'),
    allowSave: bool(m, 'allow_save'),
    entries: [],
  };
  if (m.has('updated')) out.updated = date(m, 'updated');
  if (m.has('expires')) {
    // Expiry is in signed Unix seconds, unlike the other dates (SHARE-4-a).
    const x = m.get('expires');
    if (typeof x !== 'number' || Math.abs(x) > DATE_LIMIT_MS / 1000) bad('expires');
    out.expires = x as number;
  }
  if (m.has('owner')) out.owner = text(m, 'owner');
  if (m.has('note')) out.note = text(m, 'note');
  if (m.has('thumbs') && m.has('thumb_packs')) bad('thumbs and thumb_packs');
  if (m.has('thumbs')) {
    const t = m.get('thumbs');
    if (!Array.isArray(t) || !t.every((x) => x instanceof Uint8Array)) bad('thumbs');
    out.thumbs = t as Uint8Array[];
  }
  if (m.has('thumb_packs')) {
    const t = m.get('thumb_packs');
    if (!Array.isArray(t)) bad('thumb_packs');
    out.thumbPacks = (t as CborValue[]).map((x) => {
      const p = fields(x, 'pack', ['object_id', 'fk', 'size', 'msgs', 'hashes']);
      return { objectId: bytes(p, 'object_id', 16), fk: bytes(p, 'fk', 32), size: uint(p, 'size', MAX_OBJECT), ...parts(p) };
    });
  }
  const entries = m.get('entries');
  if (!Array.isArray(entries)) return bad('entries');
  if (kind === 'file' && entries.length !== 1) bad('file share entries');
  const paths = new Set<string>();
  for (const x of entries) {
    const e = fields(
      x,
      'entry',
      ['path', 'size', 'mime', 'mtime', 'fk', 'object_id', 'msgs', 'hashes'],
      ['thumb', 'thumb_pack', 'media'],
    );
    const path = text(e, 'path');
    checkPath(path);
    if (paths.has(path)) bad('duplicate path');
    paths.add(path);
    const entry: ManifestEntry = {
      path,
      size: uint(e, 'size', MAX_OBJECT),
      mime: text(e, 'mime'),
      mtime: date(e, 'mtime'),
      fk: bytes(e, 'fk', 32),
      objectId: bytes(e, 'object_id', 16),
      ...parts(e),
    };
    if (e.has('thumb')) entry.thumb = uint(e, 'thumb');
    if (e.has('thumb_pack')) entry.thumbPack = uint(e, 'thumb_pack');
    if (entry.thumbPack !== undefined && entry.thumb === undefined) bad('thumb_pack without thumb');
    if (entry.thumb !== undefined) {
      if (out.thumbs) {
        if (entry.thumbPack !== undefined || entry.thumb >= out.thumbs.length) bad('thumb');
      } else if (out.thumbPacks) {
        if (entry.thumbPack === undefined || entry.thumbPack >= out.thumbPacks.length) bad('thumb_pack');
      } else {
        bad('thumb without previews');
      }
    }
    if (e.has('media')) {
      const md = fields(e.get('media'), 'media', [], ['w', 'h', 'duration_ms', 'taken_at']);
      const media: ManifestMedia = {};
      if (md.has('w')) media.w = uint(md, 'w');
      if (md.has('h')) media.h = uint(md, 'h');
      if (md.has('duration_ms')) media.durationMs = uint(md, 'duration_ms');
      if (md.has('taken_at')) media.takenAt = date(md, 'taken_at');
      entry.media = media;
    }
    out.entries.push(entry);
  }
  return out;
}

/**
 * Opens the manifest object: one part of type 5 sealed with FK = MfK, always padded; the
 * real length comes from the padding tail (no caption), then one gzip member (SHARE-4-a).
 */
export function openManifestObject(part: Uint8Array, mfk: Uint8Array): Manifest {
  const { header, data } = readObject([part], mfk, { type: ObjectType.Manifest });
  if (!header.padded) bad('not padded');
  return parseManifestCbor(gunzipSingle(data, MANIFEST_CBOR_MAX));
}

/**
 * The page refuses to open a share after its expiry, by the clock of the recipient's device
 * (SHARE-7-c): expired when now > expires, the same comparison as the owner's revocation.
 */
export function isManifestExpired(m: Manifest, nowMs: number): boolean {
  return m.expires !== undefined && Math.floor(nowMs / 1000) > m.expires;
}

/** A parsed link fragment: a plain link carries MfK, a password link the wrapped MfK. */
export interface LinkFragment {
  invite: string;
  msgId: number;
  mfk?: Uint8Array;
  password?: Omit<PasswordLink, 'invite' | 'msgId'>;
}

const INVITE = /^[A-Za-z0-9_-]{1,64}$/;

function decimal(s: string, what: string, maxDigits = 16): number {
  if (!/^[1-9][0-9]*$/.test(s) || s.length > maxDigits) return fail('link-fragment', what);
  const n = Number(s);
  if (!Number.isSafeInteger(n)) return fail('link-fragment', what);
  return n;
}

function b64(s: string, len: number, what: string): Uint8Array {
  let b: Uint8Array;
  try {
    b = fromBase64Url(s);
  } catch {
    return fail('link-fragment', what);
  }
  if (b.length !== len) fail('link-fragment', what);
  return b;
}

/** Strict parse of the text after `#` (SHARE-5.1-a); KDF bounds are checked here, before Argon2id. */
export function parseLinkFragment(fragment: string): LinkFragment {
  const f = fragment.split('.');
  if (f.length !== 4 && f.length !== 7) fail('link-fragment', 'field count');
  const [invite, msg, kind] = f as [string, string, string];
  if (!INVITE.test(invite)) fail('link-fragment', 'invite');
  const msgId = decimal(msg, 'msg_id');
  if (kind === 'k' && f.length === 4) return { invite, msgId, mfk: b64(f[3]!, 32, 'key') };
  if (kind === 'p' && f.length === 7) {
    const password = {
      salt: b64(f[3]!, 16, 'salt'),
      opslimit: decimal(f[4]!, 'opslimit', 10),
      memlimitKib: decimal(f[5]!, 'memlimit', 10),
      wrapped: b64(f[6]!, 72, 'wrapped'),
    };
    checkLinkParams({ invite, msgId, ...password });
    return { invite, msgId, password };
  }
  return fail('link-fragment', 'kind');
}

/** The fragment text of a parsed link (the inverse of parseLinkFragment). */
export function linkFragmentText(l: LinkFragment): string {
  if (l.mfk) return `${l.invite}.${l.msgId}.k.${toBase64Url(l.mfk)}`;
  const p = l.password!;
  return `${l.invite}.${l.msgId}.p.${toBase64Url(p.salt)}.${p.opslimit}.${p.memlimitKib}.${toBase64Url(p.wrapped)}`;
}
