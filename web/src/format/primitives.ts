// Primitives of CRYPTO_SPEC.md section 2, all from libsodium.js (CRYPTO-2-a).
// Call `await initSodium()` once before any other function of `format/`.
import sodium from 'libsodium-wrappers-sumo';
import { ascii, fail } from './bytes';

export async function initSodium(): Promise<void> {
  await sodium.ready;
}

/** `crypto_kdf_derive_from_key(32, subkey_id = 1, ctx, parent)` (CRYPTO-3-a). */
export function kdf(parent: Uint8Array, ctx: string): Uint8Array {
  if (ctx.length !== 8) fail('kdf-ctx', ctx);
  return sodium.crypto_kdf_derive_from_key(32, 1, ctx, parent);
}

/** BLAKE2b-256, keyed when `key` is given. */
export function blake2b256(data: Uint8Array, key: Uint8Array | null = null): Uint8Array {
  return sodium.crypto_generichash(32, data, key);
}

/** Streaming BLAKE2b-256 (part_hash of large parts). */
export function blake2bStream(): { update(d: Uint8Array): void; final(): Uint8Array } {
  const st = sodium.crypto_generichash_init(null, 32);
  return {
    update: (d) => sodium.crypto_generichash_update(st, d),
    final: () => sodium.crypto_generichash_final(st, 32),
  };
}

/** Constant-time comparison (CRYPTO-2-c). */
export function ctEqual(a: Uint8Array, b: Uint8Array): boolean {
  return a.length === b.length && sodium.memcmp(a, b);
}

/** XChaCha20-Poly1305 IETF; returns null when authentication fails. */
export function aeadOpen(key: Uint8Array, nonce: Uint8Array, ct: Uint8Array, ad: Uint8Array): Uint8Array | null {
  try {
    return sodium.crypto_aead_xchacha20poly1305_ietf_decrypt(null, ct, ad, nonce, key);
  } catch {
    return null;
  }
}

/** Only for tests that rebuild vectors. */
export function aeadSeal(key: Uint8Array, nonce: Uint8Array, pt: Uint8Array, ad: Uint8Array): Uint8Array {
  return sodium.crypto_aead_xchacha20poly1305_ietf_encrypt(pt, ad, null, nonce, key);
}

/** Argon2id13 with memlimit in KiB, as stored in keys.bin and links. */
export function argon2id(password: Uint8Array, salt: Uint8Array, opslimit: number, memlimitKib: number): Uint8Array {
  return sodium.crypto_pwhash(32, password, salt, opslimit, memlimitKib * 1024, sodium.crypto_pwhash_ALG_ARGON2ID13);
}

export function sha256(data: Uint8Array): Uint8Array {
  return sodium.crypto_hash_sha256(data);
}

export { ascii };
