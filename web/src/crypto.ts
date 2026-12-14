// Thin wrapper around libsodium.js. The recipient page uses the same test
// vectors as mnemos_core (CRYPTO_SPEC.md), so all crypto goes through here.
import sodium from 'libsodium-wrappers-sumo';

export async function ready(): Promise<typeof sodium> {
  await sodium.ready;
  return sodium;
}

export async function sodiumVersion(): Promise<string> {
  const s = await ready();
  return s.sodium_version_string();
}

/** Encrypts and decrypts a fixed message with XChaCha20-Poly1305 (IETF). */
export async function selfTest(): Promise<boolean> {
  const s = await ready();
  const key = s.crypto_aead_xchacha20poly1305_ietf_keygen();
  const nonce = s.randombytes_buf(s.crypto_aead_xchacha20poly1305_ietf_NPUBBYTES);
  const message = s.from_string('Mnemos');
  const ad = s.from_string('ad');
  const box = s.crypto_aead_xchacha20poly1305_ietf_encrypt(message, ad, null, nonce, key);
  const opened = s.crypto_aead_xchacha20poly1305_ietf_decrypt(null, box, ad, nonce, key);
  return s.to_string(opened) === 'Mnemos';
}
