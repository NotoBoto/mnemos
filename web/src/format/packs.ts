// Thumbnail packs (CRYPTO_SPEC.md 5.5) and text packs (INDEX_SYNC_SPEC.md 7.3, SYNC-7.3-a).
// Both arrive as gzip; these functions take the decompressed plaintext.
import { fail, readU32 } from './bytes';
import { decodeCbor } from './cbor';

export interface ThumbEntry {
  thumbId: Uint8Array;
  image: Uint8Array;
}

/** `thumb_id(16) || length(u32) || bytes`, repeated to the end. */
export function parseThumbPack(pt: Uint8Array): ThumbEntry[] {
  const out: ThumbEntry[] = [];
  let p = 0;
  while (p < pt.length) {
    if (p + 20 > pt.length) fail('thumbs-truncated');
    const len = readU32(pt, p + 16);
    if (p + 20 + len > pt.length) fail('thumbs-truncated');
    out.push({ thumbId: pt.slice(p, p + 16), image: pt.slice(p + 20, p + 20 + len) });
    p += 20 + len;
  }
  return out;
}

/** `CBOR([[object_id, text]…])`; `idx` is the element number. */
export function parseTextPack(cbor: Uint8Array): { objectId: Uint8Array; text: string }[] {
  const v = decodeCbor(cbor);
  if (!Array.isArray(v)) fail('texts-not-array');
  return v.map((e) => {
    if (!Array.isArray(e) || e.length !== 2) fail('texts-entry');
    const [o, t] = e;
    if (!(o instanceof Uint8Array) || o.length !== 16 || typeof t !== 'string') fail('texts-entry');
    return { objectId: o, text: t };
  });
}
