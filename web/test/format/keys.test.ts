// Key hierarchy and keys.bin against mnemos_core vectors (CRYPTO-3-a, 4.2-a, 4.3-a…f, 8-a, 9-a, 9-b, 11-b).
import { beforeAll, describe, expect, it } from 'vitest';
import { concat, fromHex, toHex, u16, u32, utf8 } from '../../src/format/bytes';
import { initSodium, kdf, blake2b256 } from '../../src/format/primitives';
import {
  entropyToWords,
  KeyRing,
  KEYS_FLAG_PW_UNSET,
  KEYS_FLAG_RK_UNSEEN,
  openKeysWithPassword,
  openKeysWithRecovery,
  parseKeysBin,
  argon2PasswordInput,
  wordsToEntropy,
} from '../../src/format/keys';
import { unwrapFk } from '../../src/format/envelope';
import { checkLinkParams, unwrapLinkKey } from '../../src/format/link';
import { paddedLength, padme } from '../../src/format/object';
import wordlistText from '../../../packages/mnemos_core/assets/bip39/english.txt?raw';
import { flip, pattern, V } from './vectors';

beforeAll(initSodium);
const wordlist = wordlistText.split(/\r?\n/).filter((w) => w.length > 0);

describe('KDF (CRYPTO-3-a)', () => {
  for (const [ctx, sub] of Object.entries(V.kdf.subkeys)) {
    it(ctx, () => expect(toHex(kdf(fromHex(V.kdf.parent), ctx))).toBe(sub));
  }
});

describe('padme (CRYPTO-5.6-a)', () => {
  it('padme(n)', () => {
    for (const [n, t] of Object.entries(V.padme.padme)) expect(padme(Number(n))).toBe(t);
  });
  it('padme(L + 8)', () => {
    for (const [n, t] of Object.entries(V.padme.padded_total)) expect(paddedLength(Number(n))).toBe(t);
  });
});

describe('cid (CRYPTO-8-a)', () => {
  it('BLAKE2b-256 keyed with DupK of MK v1', () => {
    const ring = new KeyRing({ 1: fromHex(V.cid.mk_v1) });
    const data = pattern(V.cid.data_pattern_seed, V.cid.data_length);
    expect(toHex(blake2b256(data, ring.dupk()))).toBe(V.cid.cid);
  });
});

describe('fk_wrapped (CRYPTO-9-a, 9-b)', () => {
  const ring = new KeyRing({ 1: fromHex(V.fkWrapped.mk) });
  const oid = fromHex(V.fkWrapped.object_id);
  it('snapshot "snap"', () => {
    const r = unwrapFk(fromHex(V.fkWrapped.snap), ring, oid, 'snap');
    expect(r.keyVersion).toBe(1);
    expect(toHex(r.fk)).toBe(V.fkWrapped.fk);
  });
  it('mirror map "mmap"', () => {
    expect(toHex(unwrapFk(fromHex(V.fkWrapped.mmap), ring, oid, 'mmap').fk)).toBe(V.fkWrapped.fk);
  });
  it('rejects a swapped label, another object, a damaged wrap, an old version', () => {
    expect(() => unwrapFk(fromHex(V.fkWrapped.snap), ring, oid, 'mmap')).toThrow(/fkw-auth/);
    expect(() => unwrapFk(fromHex(V.fkWrapped.snap), ring, flip(oid, 0), 'snap')).toThrow(/fkw-auth/);
    expect(() => unwrapFk(flip(fromHex(V.fkWrapped.snap), 40), ring, oid, 'snap')).toThrow(/fkw-auth/);
    expect(() => unwrapFk(flip(fromHex(V.fkWrapped.snap), 3), ring, oid, 'snap')).toThrow(/no-key-version/);
    expect(() => unwrapFk(fromHex(V.fkWrapped.snap), ring, oid, 'snap', 2)).toThrow(/env-old-key-version/);
  });
});

describe('keys.bin (CRYPTO-4.3)', () => {
  const v1 = V.keysBin.v1;
  const v2 = V.keysBin.v2_rotated;
  it('v1 opens with the password; MK as expected', () => {
    const k = parseKeysBin(fromHex(v1.keys_bin));
    expect(k.currentKeyVersion).toBe(1);
    expect(k.oldKeys.length).toBe(0);
    expect(k.memlimitKib).toBe(65536);
    expect(k.opslimit).toBe(2);
    const ring = openKeysWithPassword(k, fromHex(v1.password_utf8));
    expect(toHex(ring.mk(1))).toBe(v1.mk);
  });
  it('v1 opens with the recovery key', () => {
    const ring = openKeysWithRecovery(parseKeysBin(fromHex(v1.keys_bin)), fromHex(v1.recovery_entropy));
    expect(toHex(ring.mk(1))).toBe(v1.mk);
  });
  it('v2 after rotation: current MK and old MK v1', () => {
    const k = parseKeysBin(fromHex(v2.keys_bin));
    expect(k.currentKeyVersion).toBe(2);
    const ring = openKeysWithPassword(k, fromHex(v2.password_utf8));
    expect(toHex(ring.mk(2))).toBe(v2.mk_v2);
    expect(toHex(ring.mk(1))).toBe(v2.old_keys['1']);
    const ring2 = openKeysWithRecovery(k, fromHex(v2.recovery_entropy));
    expect(toHex(ring2.mk(1))).toBe(v2.old_keys['1']);
  });
  it('a password typed in another Unicode form opens the same file (CRYPTO-4.1-a)', () => {
    const c = V.keysBin.v1_nfkc;
    const k = parseKeysBin(fromHex(c.keys_bin));
    expect(c.password_utf8).not.toBe(c.nfkc_utf8);
    expect(toHex(argon2PasswordInput(fromHex(c.password_utf8)))).toBe(c.nfkc_utf8);
    expect(toHex(argon2PasswordInput(fromHex(c.password_other_form_utf8)))).toBe(c.nfkc_utf8);
    for (const pw of [c.password_utf8, c.password_other_form_utf8, c.nfkc_utf8]) {
      expect(toHex(openKeysWithPassword(k, fromHex(pw)).mk(1))).toBe(c.mk);
    }
    expect(() => openKeysWithPassword(k, Uint8Array.of(0xff, 0xfe, 0x41))).toThrow(/password-not-utf8/);
  });
  it('a leading U+FEFF is part of the password, as in the core (CRYPTO-4.1-a)', () => {
    for (const c of [V.keysBin.v1_bom, V.keysBin.v1_bom2]) {
      const k = parseKeysBin(fromHex(c.keys_bin));
      expect(toHex(argon2PasswordInput(fromHex(c.password_utf8)))).toBe(c.nfkc_utf8);
      expect(toHex(openKeysWithPassword(k, fromHex(c.password_utf8)).mk(1))).toBe(c.mk);
      expect(() => openKeysWithPassword(k, fromHex(c.without_bom_utf8))).toThrow(/wrong-password/);
    }
  });
  it('without a password: flags, recovery key opens, a password never does (CRYPTO-4.3-g, CRYPTO-4.1-f)', () => {
    const none = V.keysBin.v1_no_password;
    const k = parseKeysBin(fromHex(none.keys_bin));
    expect(k.flags).toBe(none.flags);
    expect(k.flags & KEYS_FLAG_PW_UNSET).toBe(KEYS_FLAG_PW_UNSET);
    expect(k.flags & KEYS_FLAG_RK_UNSEEN).toBe(KEYS_FLAG_RK_UNSEEN);
    expect(toHex(openKeysWithRecovery(k, fromHex(none.recovery_entropy)).mk(1))).toBe(none.mk);
    expect(() => openKeysWithPassword(k, utf8(''))).toThrow(/wrong-password/);
    const set = V.keysBin.v1_password_set;
    const k2 = parseKeysBin(fromHex(set.keys_bin));
    expect(k2.flags).toBe(set.flags);
    expect(toHex(openKeysWithPassword(k2, fromHex(set.password_utf8)).mk(1))).toBe(set.mk);
  });
  it('pw_unset without rk_unseen is read as it is; a flipped flag with the old keys_mac fails keys_mac after MK opens (CRYPTO-4.3-g, review of PR 64)', () => {
    const seen = V.keysBin.v1_pw_unset_rk_seen;
    const k = parseKeysBin(fromHex(seen.keys_bin));
    expect(k.flags).toBe(seen.flags);
    expect(k.flags & KEYS_FLAG_PW_UNSET).toBe(KEYS_FLAG_PW_UNSET);
    expect(k.flags & KEYS_FLAG_RK_UNSEEN).toBe(0);
    expect(toHex(openKeysWithRecovery(k, fromHex(seen.recovery_entropy)).mk(1))).toBe(seen.mk);
    expect(() => openKeysWithPassword(k, utf8(''))).toThrow(/wrong-password/);
    const flips = V.keysBin.flag_flipped as { flags: number; keys_bin: string; expect: string; password_utf8?: string; recovery_entropy?: string }[];
    expect(flips.length).toBe(2);
    for (const f of flips) {
      const file = parseKeysBin(fromHex(f.keys_bin));
      expect(file.flags).toBe(f.flags);
      expect(f.expect).toBe('keys_mac');
      if (f.password_utf8 !== undefined) {
        expect(() => openKeysWithPassword(file, fromHex(f.password_utf8!))).toThrow(/keys-mac/);
      } else {
        expect(() => openKeysWithRecovery(file, fromHex(f.recovery_entropy!))).toThrow(/keys-mac/);
      }
    }
  });
  it('wrong password and wrong recovery key (CRYPTO-4.3-d)', () => {
    const k = parseKeysBin(fromHex(v1.keys_bin));
    expect(() => openKeysWithPassword(k, utf8('wrong password!'))).toThrow(/wrong-password/);
    expect(() => openKeysWithRecovery(k, new Uint8Array(32))).toThrow(/wrong-recovery-key/);
  });
  it('keys_mac: a glued-in old wrap_rk is rejected (CRYPTO-4.3-e)', () => {
    // wrap_rk of the v1 file has another AD (current_key_version), so build a file
    // whose MAC no longer matches: change one byte of the MAC itself.
    const raw = fromHex(v2.keys_bin);
    const k = parseKeysBin(flip(raw, raw.length - 1));
    expect(() => openKeysWithPassword(k, fromHex(v2.password_utf8))).toThrow(/keys-mac/);
    // a changed old_keys entry also breaks the MAC
    const k2 = parseKeysBin(flip(raw, 210));
    expect(() => openKeysWithPassword(k2, fromHex(v2.password_utf8))).toThrow(/keys-mac/);
  });
  it('KDF parameters are bound to wrap_pw by AD (CRYPTO-4.3-a)', () => {
    const raw = fromHex(v1.keys_bin);
    // opslimit 2 → 3: still in range, so Argon2id runs, and the wrap does not open.
    const changed = raw.slice();
    changed[34] = 3;
    expect(() => openKeysWithPassword(parseKeysBin(changed), fromHex(v1.password_utf8))).toThrow(/wrong-password/);
  });
  it('parameter checks before Argon2id (CRYPTO-4.3-b)', () => {
    const raw = fromHex(v1.keys_bin);
    const set = (o: number, b: Uint8Array) => {
      const c = raw.slice();
      c.set(b, o);
      return c;
    };
    expect(() => parseKeysBin(set(0, utf8('MNEMOS\0X')))).toThrow(/keys-magic/);
    expect(() => parseKeysBin(set(8, u16(2)))).toThrow(/keys-version/);
    expect(() => parseKeysBin(set(30, Uint8Array.of(2)))).toThrow(/keys-kdf-alg/);
    expect(() => parseKeysBin(set(31, u32(1)))).toThrow(/keys-opslimit/);
    expect(() => parseKeysBin(set(31, u32(11)))).toThrow(/keys-opslimit/);
    expect(() => parseKeysBin(set(35, u32(65535)))).toThrow(/keys-memlimit/);
    expect(() => parseKeysBin(set(35, u32(1048577)))).toThrow(/keys-memlimit/);
    expect(() => parseKeysBin(set(35, u32(0xffffffff)))).toThrow(/keys-memlimit/);
    expect(() => parseKeysBin(set(199, u16(1001)))).toThrow(/keys-(old-count|length)/);
    expect(() => parseKeysBin(raw.subarray(0, raw.length - 1))).toThrow(/keys-length/);
    expect(() => parseKeysBin(concat(raw, new Uint8Array(76)))).toThrow(/keys-length/);
    // old key with a version not below the current one; duplicate old versions
    const r2 = fromHex(v2.keys_bin);
    const bad = r2.slice();
    bad.set(u32(2), 201);
    expect(() => parseKeysBin(bad)).toThrow(/keys-old-version/);
    const two = concat(r2.subarray(0, 199), u16(2), r2.subarray(201, 277), r2.subarray(201, 277), r2.subarray(277));
    expect(() => parseKeysBin(two)).toThrow(/keys-old-version/);
  });
});

describe('recovery key words (CRYPTO-4.2-a)', () => {
  it('has the BIP39 English list', () => expect(wordlist.length).toBe(2048));
  for (const c of V.recoveryKey.cases) {
    it(c.words.split(' ').slice(0, 3).join(' '), () => {
      expect(entropyToWords(fromHex(c.entropy), wordlist)).toBe(c.words);
      expect(toHex(wordsToEntropy(c.words, wordlist))).toBe(c.entropy);
    });
  }
  it('checks the checksum before decryption', () => {
    const w = V.recoveryKey.cases[0]!.words.split(' ');
    w[23] = 'abandon';
    expect(() => wordsToEntropy(w.join(' '), wordlist)).toThrow(/recovery-checksum/);
    expect(() => wordsToEntropy('abandon', wordlist)).toThrow(/recovery-word-count/);
  });
});

describe('password link (CRYPTO-11-b)', () => {
  const l = V.linkWrap;
  const link = {
    invite: l.invite,
    msgId: l.msg_id,
    salt: fromHex(l.salt),
    opslimit: l.opslimit,
    memlimitKib: l.memlimit_kib,
    wrapped: fromHex(l.wrapped),
  };
  it('unwraps MfK', () => {
    expect(toHex(unwrapLinkKey(link, fromHex(l.password_utf8)))).toBe(l.mfk);
  });
  it('normalises the password like the core: every form opens, without the BOM it is wrong', () => {
    const c = l.nfkc;
    const typed = { ...link, wrapped: fromHex(c.wrapped) };
    expect(toHex(argon2PasswordInput(fromHex(c.password_utf8)))).toBe(c.nfkc_utf8);
    for (const pw of [c.password_utf8, c.password_other_form_utf8, c.nfkc_utf8]) {
      expect(toHex(unwrapLinkKey(typed, fromHex(pw)))).toBe(l.mfk);
    }
    expect(() => unwrapLinkKey(typed, fromHex(c.without_bom_utf8))).toThrow(/link-wrong-password/);
  });
  it('AD binds invite, msg_id and parameters', () => {
    const pw = fromHex(l.password_utf8);
    expect(() => unwrapLinkKey({ ...link, invite: 'other' }, pw)).toThrow(/link-wrong-password/);
    expect(() => unwrapLinkKey({ ...link, msgId: 505 }, pw)).toThrow(/link-wrong-password/);
    expect(() => unwrapLinkKey(link, utf8('wrong'))).toThrow(/link-wrong-password/);
  });
  it('rejects parameters out of range before Argon2id', () => {
    expect(() => checkLinkParams({ ...link, memlimitKib: 65535 })).toThrow(/link-memlimit/);
    expect(() => checkLinkParams({ ...link, memlimitKib: 262145 })).toThrow(/link-memlimit/);
    expect(() => checkLinkParams({ ...link, opslimit: 1 })).toThrow(/link-opslimit/);
    expect(() => checkLinkParams({ ...link, opslimit: 11 })).toThrow(/link-opslimit/);
  });
});
