// Small objects: the envelope (CRYPTO_SPEC.md 6), captions (`μ1:`, section 7)
// and fk_wrapped (section 9).
import { concat, fail, fromBase64Url, readU32, u32, utf8 } from './bytes';
import { aeadOpen } from './primitives';
import { KeyRing } from './keys';

export const CAPTION_PREFIX = 'μ1:';
export const JOURNAL_PREFIX = 'μj1:';
/** Mirror record of dates (CRYPTO-9-c); its length limit is the one of a journal message. */
export const MIRROR_DATES_PREFIX = 'μd1:';
export const CAPTION_MAX_CHARS = 1024;
export const JOURNAL_MAX_CHARS = 4096;

export interface Envelope {
  version: number;
  keyVersion: number;
  nonce: Uint8Array;
  ct: Uint8Array;
}

/** `version(u8 = 1) || key_version(u32) || nonce(24) || AEAD(...)` (CRYPTO-6-a). */
export function parseEnvelope(b: Uint8Array): Envelope {
  if (b.length < 1 + 4 + 24 + 16) fail('env-truncated');
  if (b[0] !== 1) fail('env-version');
  return { version: 1, keyVersion: readU32(b, 1), nonce: b.slice(5, 29), ct: b.slice(29) };
}

/**
 * Text of a caption or journal message to envelope bytes (CRYPTO-6-b): checks the prefix
 * and the length limit before decoding; base64url is strict.
 */
export function envelopeFromText(text: string, prefix: string, maxChars: number): Uint8Array {
  // Telegram counts UTF-16 code units; `μ` is one unit.
  if (text.length > maxChars) fail('env-too-long');
  if (!text.startsWith(prefix)) fail('env-prefix');
  return fromBase64Url(text.slice(prefix.length));
}

/** AD of a caption: `"cap" || key_version(u32) || object_id || part_index(u32)`. */
export function captionAd(keyVersion: number, objectId: Uint8Array, partIndex: number): Uint8Array {
  return concat(utf8('cap'), u32(keyVersion), objectId, u32(partIndex));
}

/** AD of a journal record: `"jrn" || key_version(u32) || storage_id || channel_epoch(u32)` (CRYPTO-6-d). */
export function journalAd(keyVersion: number, storageId: Uint8Array, epoch: number): Uint8Array {
  return concat(utf8('jrn'), u32(keyVersion), storageId, u32(epoch));
}

export interface Opened {
  keyVersion: number;
  plaintext: Uint8Array;
}

/**
 * Opens an envelope with a key of its key_version. `minKeyVersion` is the lowest version
 * allowed at this position after a winning keys.rotate (CRYPTO-4.5-e).
 */
export function openEnvelope(
  env: Uint8Array,
  keyFor: (keyVersion: number) => Uint8Array,
  adFor: (keyVersion: number) => Uint8Array,
  minKeyVersion = 0,
): Opened {
  const e = parseEnvelope(env);
  if (e.keyVersion < minKeyVersion) fail('env-old-key-version');
  const pt = aeadOpen(keyFor(e.keyVersion), e.nonce, e.ct, adFor(e.keyVersion));
  if (!pt) fail('env-auth');
  return { keyVersion: e.keyVersion, plaintext: pt };
}

/** Opens the text of a part caption (`μ1:`). */
export function openCaptionText(
  text: string,
  ring: KeyRing,
  objectId: Uint8Array,
  partIndex: number,
  minKeyVersion = 0,
): Opened {
  const env = envelopeFromText(text, CAPTION_PREFIX, CAPTION_MAX_CHARS);
  return openEnvelope(
    env,
    (v) => (ring.has(v) ? ring.capk(v) : fail('no-key-version', String(v))),
    (v) => captionAd(v, objectId, partIndex),
    minKeyVersion,
  );
}

/** fk_wrapped of a snapshot (`"snap"`, CRYPTO-9-a) or a mirror map (`"mmap"`, CRYPTO-9-b). */
export function unwrapFk(
  wrapped: Uint8Array,
  ring: KeyRing,
  objectId: Uint8Array,
  label: 'snap' | 'mmap',
  minKeyVersion = 0,
): { keyVersion: number; fk: Uint8Array } {
  if (wrapped.length !== 76) fail('fkw-length');
  const kv = readU32(wrapped, 0);
  if (kv < minKeyVersion) fail('env-old-key-version');
  if (!ring.has(kv)) fail('no-key-version', String(kv));
  const fk = aeadOpen(ring.ik(kv), wrapped.subarray(4, 28), wrapped.subarray(28), concat(utf8(label), u32(kv), objectId));
  if (!fk || fk.length !== 32) fail('fkw-auth');
  return { keyVersion: kv, fk };
}
