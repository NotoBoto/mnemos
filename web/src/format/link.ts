// Password share links (CRYPTO-11-b, SHARING_SPEC.md 5.2): MfK wrapped by Argon2id.
import { concat, fail, u32, u64, utf8 } from './bytes';
import { argon2PasswordInput } from './keys';
import { aeadOpen, argon2id } from './primitives';

export const LINK_MEMLIMIT_MIN = 65536;
export const LINK_MEMLIMIT_MAX = 262144;
export const LINK_OPSLIMIT_MIN = 2;
export const LINK_OPSLIMIT_MAX = 10;

export interface PasswordLink {
  invite: string;
  msgId: number;
  salt: Uint8Array;
  opslimit: number;
  memlimitKib: number;
  wrapped: Uint8Array;
}

/** Checks the parameters before any Argon2id (INVARIANTS rule 2). */
export function checkLinkParams(l: PasswordLink): void {
  if (l.memlimitKib < LINK_MEMLIMIT_MIN || l.memlimitKib > LINK_MEMLIMIT_MAX) fail('link-memlimit');
  if (l.opslimit < LINK_OPSLIMIT_MIN || l.opslimit > LINK_OPSLIMIT_MAX) fail('link-opslimit');
  if (l.salt.length !== 16) fail('link-salt');
  if (l.wrapped.length !== 24 + 32 + 16) fail('link-wrapped');
}

/** Unwraps MfK. Password: the UTF-8 bytes as typed; normalised here (CRYPTO-11-b, as CRYPTO-4.1-a). */
export function unwrapLinkKey(l: PasswordLink, passwordUtf8: Uint8Array): Uint8Array {
  checkLinkParams(l);
  const kek = argon2id(argon2PasswordInput(passwordUtf8), l.salt, l.opslimit, l.memlimitKib);
  const ad = concat(utf8('mnms_lnk'), utf8(l.invite), u64(l.msgId), u32(l.opslimit), u32(l.memlimitKib));
  const mfk = aeadOpen(kek, l.wrapped.subarray(0, 24), l.wrapped.subarray(24), ad);
  if (!mfk || mfk.length !== 32) fail('link-wrong-password');
  return mfk;
}
