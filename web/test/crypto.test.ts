import { describe, expect, it } from 'vitest';
import { ready, selfTest, sodiumVersion } from '../src/crypto';

describe('libsodium.js', () => {
  it('reports a version', async () => {
    expect(await sodiumVersion()).toMatch(/^\d+\.\d+\.\d+/);
  });

  it('round-trips XChaCha20-Poly1305', async () => {
    expect(await selfTest()).toBe(true);
  });

  it('has Argon2id (sumo build)', async () => {
    const s = await ready();
    const salt = new Uint8Array(s.crypto_pwhash_SALTBYTES);
    const key = s.crypto_pwhash(
      32,
      'password',
      salt,
      s.crypto_pwhash_OPSLIMIT_MIN,
      s.crypto_pwhash_MEMLIMIT_MIN,
      s.crypto_pwhash_ALG_ARGON2ID13,
    );
    expect(key.length).toBe(32);
  });
});
