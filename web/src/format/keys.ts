// Key hierarchy (CRYPTO_SPEC.md 3) and keys.bin (4.3).
import { bytesEqual, concat, fail, fromHex, readU16, readU32, u16, u32, utf8 } from './bytes';
import { nfkc } from './nfkc';
import { aeadOpen, argon2id, ctEqual, blake2b256, kdf, sha256 } from './primitives';

export const CTX = {
  rk: 'mnms_rk_',
  idx: 'mnms_idx',
  jrn: 'mnms_jrn',
  cap: 'mnms_cap',
  dup: 'mnms_dup',
  old: 'mnms_old',
  kbf: 'mnms_kbf',
  fil: 'mnms_fil',
  cmt: 'mnms_cmt',
  shr: 'mnms_shr',
} as const;

/** MK by key_version. IK, JK, CapK come from the MK of the version written next to the data. */
export class KeyRing {
  readonly masters = new Map<number, Uint8Array>();

  constructor(masters?: Record<number, Uint8Array> | Map<number, Uint8Array>) {
    if (masters instanceof Map) for (const [v, k] of masters) this.masters.set(v, k);
    else if (masters) for (const [v, k] of Object.entries(masters)) this.masters.set(Number(v), k);
  }

  mk(version: number): Uint8Array {
    return this.masters.get(version) ?? fail('no-key-version', String(version));
  }
  has(version: number): boolean {
    return this.masters.has(version);
  }
  ik(v: number): Uint8Array {
    return kdf(this.mk(v), CTX.idx);
  }
  jk(v: number): Uint8Array {
    return kdf(this.mk(v), CTX.jrn);
  }
  capk(v: number): Uint8Array {
    return kdf(this.mk(v), CTX.cap);
  }
  /** DupK is always derived from MK version 1 (CRYPTO-3-b). */
  dupk(): Uint8Array {
    return kdf(this.mk(1), CTX.dup);
  }
}

export const KEYS_MAGIC = concat(utf8('MNEMOS'), Uint8Array.of(0, 0x4b)); // "MNEMOS\0K"
export const KEYS_BIN_MIN = 234; // header 201, flags 1, keys_mac 32 (CRYPTO-4.3-g)
export const KEYS_BIN_MAX = KEYS_BIN_MIN + 76 * 1000;
/** flags bit 0: no storage password yet (CRYPTO-4.1-f). */
export const KEYS_FLAG_PW_UNSET = 0x01;
/** flags bit 1: the recovery key was never shown (CRYPTO-4.2-e). */
export const KEYS_FLAG_RK_UNSEEN = 0x02;

export interface KeysBin {
  raw: Uint8Array;
  formatVersion: number;
  storageId: Uint8Array;
  currentKeyVersion: number;
  kdfAlg: number;
  opslimit: number;
  memlimitKib: number;
  salt: Uint8Array;
  wrapPw: Uint8Array;
  wrapRk: Uint8Array;
  oldKeys: { keyVersion: number; wrapped: Uint8Array }[];
  /** flags (CRYPTO-4.3-g); unchecked until MK is opened. */
  flags: number;
  mac: Uint8Array;
}

/**
 * Parses keys.bin and checks every parameter before any Argon2id (CRYPTO-4.3-b):
 * exact length 234 + 76n, magic, known flag bits (CRYPTO-4.3-g), format_version, kdf_alg, memlimit, opslimit,
 * old_keys_count, distinct old versions below current_key_version.
 */
export function parseKeysBin(raw: Uint8Array): KeysBin {
  if (raw.length < KEYS_BIN_MIN || raw.length > KEYS_BIN_MAX) fail('keys-length');
  if (!bytesEqual(raw.subarray(0, 8), KEYS_MAGIC)) fail('keys-magic');
  const formatVersion = readU16(raw, 8);
  if (formatVersion !== 1) fail('keys-version');
  const currentKeyVersion = readU32(raw, 26);
  if (currentKeyVersion < 1) fail('keys-current-version', 'starts with 1');
  const kdfAlg = raw[30]!;
  if (kdfAlg !== 1) fail('keys-kdf-alg');
  const opslimit = readU32(raw, 31);
  const memlimitKib = readU32(raw, 35);
  if (memlimitKib < 65536 || memlimitKib > 1048576) fail('keys-memlimit');
  if (opslimit < 2 || opslimit > 10) fail('keys-opslimit');
  const n = readU16(raw, 199);
  if (n > 1000) fail('keys-old-count');
  if (raw.length !== KEYS_BIN_MIN + 76 * n) fail('keys-length');
  const oldKeys: KeysBin['oldKeys'] = [];
  const seen = new Set<number>();
  for (let i = 0; i < n; i++) {
    const o = 201 + 76 * i;
    const kv = readU32(raw, o);
    if (kv >= currentKeyVersion || seen.has(kv)) fail('keys-old-version');
    seen.add(kv);
    oldKeys.push({ keyVersion: kv, wrapped: raw.slice(o + 4, o + 76) });
  }
  const flags = raw[201 + 76 * n]!;
  if ((flags & ~(KEYS_FLAG_PW_UNSET | KEYS_FLAG_RK_UNSEEN)) !== 0) fail('keys-flags');
  return {
    raw,
    formatVersion,
    storageId: raw.slice(10, 26),
    currentKeyVersion,
    kdfAlg,
    opslimit,
    memlimitKib,
    salt: raw.slice(39, 55),
    wrapPw: raw.slice(55, 127),
    wrapRk: raw.slice(127, 199),
    oldKeys,
    flags,
    mac: raw.slice(202 + 76 * n),
  };
}

function adPrefix(k: KeysBin): Uint8Array {
  return concat(KEYS_MAGIC, u16(k.formatVersion), k.storageId, u32(k.currentKeyVersion));
}

function unwrap72(kek: Uint8Array, w: Uint8Array, ad: Uint8Array): Uint8Array | null {
  return aeadOpen(kek, w.subarray(0, 24), w.subarray(24), ad);
}

export type KeysOpenError = 'wrong-password' | 'wrong-recovery-key' | 'keys-mac' | 'keys-old-key' | 'password-not-utf8';

/**
 * Opens keys.bin with the current MK found by a KEK: checks keys_mac (CRYPTO-4.3-e)
 * and unwraps old MKs. Returns a key ring with every version.
 */
function finishOpen(k: KeysBin, mk: Uint8Array): KeyRing {
  const kbk = kdf(mk, CTX.kbf);
  const mac = blake2b256(k.raw.subarray(0, k.raw.length - 32), kbk);
  if (!ctEqual(mac, k.mac)) fail('keys-mac', 'keys changed outside the app');
  const ring = new KeyRing();
  ring.masters.set(k.currentKeyVersion, mk);
  const oldk = kdf(mk, CTX.old);
  for (const o of k.oldKeys) {
    const ad = concat(adPrefix(k), utf8('old'), u32(o.keyVersion));
    const m = aeadOpen(oldk, o.wrapped.subarray(0, 24), o.wrapped.subarray(24), ad);
    if (!m || m.length !== 32) fail('keys-old-key');
    ring.masters.set(o.keyVersion, m);
  }
  return ring;
}

// Fatal and keeping leading U+FEFF (BOM) characters: they are part of the password
// (CRYPTO-4.1-a). The core keeps them too (passwordFromUtf8; Dart's own utf8.decode
// would drop one).
const passwordDecoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });

/**
 * Argon2id input for a storage password (CRYPTO-4.1-a) and a link password (CRYPTO-11-b): the UTF-8 bytes as typed,
 * normalised here to NFKC (pinned Unicode 15.1 tables), then UTF-8 again. Same as
 * argon2PasswordInput in the core; bytes already in NFKC stay the same.
 */
export function argon2PasswordInput(passwordUtf8: Uint8Array): Uint8Array {
  let typed: string;
  try {
    typed = passwordDecoder.decode(passwordUtf8);
  } catch {
    fail('password-not-utf8');
  }
  return utf8(nfkc(typed));
}

/** Password: the UTF-8 bytes as typed; normalised here (CRYPTO-4.1-a). */
export function openKeysWithPassword(k: KeysBin, passwordUtf8: Uint8Array): KeyRing {
  // Parameters again right before Argon2id (CRYPTO-4.3-b, INVARIANTS rule 2).
  parseKeysBin(k.raw);
  // No password exists (CRYPTO-4.1-f, CRYPTO-4.3-g): never run Argon2id.
  if ((k.flags & KEYS_FLAG_PW_UNSET) !== 0) fail('wrong-password');
  if (k.kdfAlg !== 1 || k.memlimitKib < 65536 || k.memlimitKib > 1048576 || k.opslimit < 2 || k.opslimit > 10) fail('keys-params');
  const kek = argon2id(argon2PasswordInput(passwordUtf8), k.salt, k.opslimit, k.memlimitKib);
  const ad = concat(
    adPrefix(k),
    Uint8Array.of(k.kdfAlg),
    u32(k.opslimit),
    u32(k.memlimitKib),
    k.salt,
    utf8('pw'),
  );
  const mk = unwrap72(kek, k.wrapPw, ad);
  if (!mk || mk.length !== 32) fail('wrong-password'); // CRYPTO-4.3-d
  return finishOpen(k, mk);
}

export function openKeysWithRecovery(k: KeysBin, entropy: Uint8Array): KeyRing {
  const kek = kdf(entropy, CTX.rk); // CRYPTO-4.2-b
  const mk = unwrap72(kek, k.wrapRk, concat(adPrefix(k), utf8('rk')));
  if (!mk || mk.length !== 32) fail('wrong-recovery-key');
  return finishOpen(k, mk);
}

/** BLAKE2b-256 of a keys.bin file, as declared by keys.update / keys.rotate. */
export function keysHash(raw: Uint8Array): Uint8Array {
  return blake2b256(raw);
}

// ---------- recovery key words (CRYPTO-4.2-a, BIP39 English, 24 words) ----------

export function entropyToWords(entropy: Uint8Array, wordlist: string[]): string {
  if (entropy.length !== 32) fail('recovery-length');
  const cs = sha256(entropy)[0]!;
  const bits = concat(entropy, Uint8Array.of(cs));
  const words: string[] = [];
  for (let i = 0; i < 24; i++) {
    let idx = 0;
    for (let b = 0; b < 11; b++) {
      const bit = i * 11 + b;
      idx = (idx << 1) | ((bits[bit >> 3]! >> (7 - (bit & 7))) & 1);
    }
    words.push(wordlist[idx]!);
  }
  return words.join(' ');
}

/** Words to entropy with the checksum checked before any decryption. */
export function wordsToEntropy(phrase: string, wordlist: string[]): Uint8Array {
  const words = phrase.trim().split(/\s+/);
  if (words.length !== 24) fail('recovery-word-count');
  const bits = new Uint8Array(33);
  words.forEach((w, i) => {
    const idx = wordlist.indexOf(w);
    if (idx < 0) fail('recovery-word', w);
    for (let b = 0; b < 11; b++) {
      if ((idx >> (10 - b)) & 1) {
        const bit = i * 11 + b;
        bits[bit >> 3]! |= 1 << (7 - (bit & 7));
      }
    }
  });
  const entropy = bits.slice(0, 32);
  if (sha256(entropy)[0] !== bits[32]) fail('recovery-checksum');
  return entropy;
}

export { fromHex };
