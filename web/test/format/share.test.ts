// Share manifest (SHARE-4-a) and link fragments (SHARE-5.1-a) against manifest.json and
// link_wrap.json of the core.
import { beforeAll, describe, expect, it } from 'vitest';
import { fromHex, toHex } from '../../src/format/bytes';
import { encodeCbor, decodeCbor } from '../../src/format/cbor';
import { initSodium } from '../../src/format/primitives';
import { unwrapLinkKey } from '../../src/format/link';
import { isManifestExpired, linkFragmentText, openManifestObject, parseLinkFragment, parseManifestCbor } from '../../src/format/share';
import { V } from './vectors';

beforeAll(initSodium);

describe('manifest vectors (SHARE-4-a)', () => {
  const M = V.manifest;
  it('full and minimal manifests parse; CBOR is deterministic', () => {
    for (const hex of [M.full_cbor, M.minimal_cbor]) {
      parseManifestCbor(fromHex(hex));
      expect(toHex(encodeCbor(decodeCbor(fromHex(hex))))).toBe(hex);
    }
    const full = parseManifestCbor(fromHex(M.full_cbor));
    expect(full.kind).toBe('folder');
    expect(full.live).toBe(true);
    expect(full.entries.map((e) => e.path)).toEqual(['Пляж/IMG_0001.jpg', 'Пляж/VID_0002.mp4']);
    expect(full.entries[1]!.msgs).toEqual([502, 503, 504]);
    expect(full.entries[0]!.thumbPack).toBe(0);
    expect(full.thumbPacks!.length).toBe(1);
    expect(full.entries[0]!.media?.takenAt).toBe(-86400000);
  });
  it('the type 5 object opens with MfK and gives the same manifest', () => {
    const m = openManifestObject(fromHex(M.object_part), fromHex(M.mfk));
    expect(m).toEqual(parseManifestCbor(fromHex(M.full_cbor)));
  });
});

describe('link fragments (SHARE-5.1-a)', () => {
  const L = V.linkWrap;
  it('plain link: invite, msg_id, MfK; round trip', () => {
    const f = parseLinkFragment(L.fragment_k);
    expect(f.invite).toBe(L.invite);
    expect(f.msgId).toBe(L.msg_id);
    expect(toHex(f.mfk!)).toBe(L.mfk);
    expect(linkFragmentText(f)).toBe(L.fragment_k);
  });
  it('password link: parameters and wrapped MfK; the password unwraps it', () => {
    const f = parseLinkFragment(L.fragment_p);
    const p = f.password!;
    expect(toHex(p.salt)).toBe(L.salt);
    expect(p.opslimit).toBe(L.opslimit);
    expect(p.memlimitKib).toBe(L.memlimit_kib);
    expect(toHex(p.wrapped)).toBe(L.wrapped);
    expect(linkFragmentText(f)).toBe(L.fragment_p);
    const mfk = unwrapLinkKey({ invite: f.invite, msgId: f.msgId, ...p }, fromHex(L.password_utf8));
    expect(toHex(mfk)).toBe(L.mfk);
  });
});

describe('expiry in Unix seconds (SHARE-4-a, SHARE-7-c)', () => {
  it('the vector expiry is seconds; expired only after it, by the device clock', () => {
    const m = parseManifestCbor(fromHex(V.manifest.full_cbor));
    expect(m.expires).toBe(1768300000);
    expect(isManifestExpired(m, 1768300000 * 1000)).toBe(false);
    expect(isManifestExpired(m, 1768300001 * 1000)).toBe(true);
    expect(isManifestExpired(parseManifestCbor(fromHex(V.manifest.minimal_cbor)), Date.now())).toBe(false);
  });
});
