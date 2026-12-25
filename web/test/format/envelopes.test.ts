// Envelopes, captions and CBOR against mnemos_core vectors (CRYPTO-6-a…d, 7-a…e).
import { beforeAll, describe, expect, it } from 'vitest';
import { concat, fromBase64Url, fromHex, toBase64Url, toHex, u32, utf8 } from '../../src/format/bytes';
import { aeadSeal, initSodium } from '../../src/format/primitives';
import { KeyRing } from '../../src/format/keys';
import {
  captionAd,
  CAPTION_PREFIX,
  envelopeFromText,
  journalAd,
  JOURNAL_PREFIX,
  openCaptionText,
  openEnvelope,
} from '../../src/format/envelope';
import { DATE_LIMIT_MS, parseCaptionCbor, readCaption, unpadCaption } from '../../src/format/caption';
import { CborMap, decodeCbor, encodeCbor } from '../../src/format/cbor';
import { openRecord, RecordError } from '../../src/format/journal';
import { flip, gzip, V } from './vectors';

beforeAll(initSodium);

const E = V.envelopes;

/** length(u32) || data || zeros → data (CRYPTO-6-c). */
function unpadRecord(pt: Uint8Array): Uint8Array {
  const n = (pt[0]! << 24) | (pt[1]! << 16) | (pt[2]! << 8) | pt[3]!;
  expect(pt.subarray(4 + n).every((b) => b === 0)).toBe(true);
  return pt.subarray(4, 4 + n);
}
const ring = () => new KeyRing({ 1: fromHex(E.mk['1']), 2: fromHex(E.mk['2']) });

describe('caption envelope (CRYPTO-6-a, 6-b)', () => {
  const c = E.caption;
  it('opens with CapK of key_version 2', () => {
    const o = openCaptionText(c.text, ring(), fromHex(c.object_id), c.part_index);
    expect(o.keyVersion).toBe(2);
    // The vector's `payload` is the caption CBOR; the envelope holds it padded to
    // 700 bytes as length(u32) || payload || zeros (CRYPTO-7-d; remark V2).
    expect(o.plaintext.length).toBe(700);
    expect(toHex(unpadCaption(o.plaintext))).toBe(c.payload);
  });
  it('AD binds object_id and part_index', () => {
    expect(() => openCaptionText(c.text, ring(), flip(fromHex(c.object_id), 0), c.part_index)).toThrow(/env-auth/);
    expect(() => openCaptionText(c.text, ring(), fromHex(c.object_id), c.part_index + 1)).toThrow(/env-auth/);
  });
  it('key_version is in the AD: changing it does not open', () => {
    const env = envelopeFromText(c.text, CAPTION_PREFIX, 1024);
    const changed = env.slice();
    changed[4] = 1; // version 2 → 1
    const text = CAPTION_PREFIX + toBase64Url(changed);
    expect(() => openCaptionText(text, ring(), fromHex(c.object_id), c.part_index)).toThrow(/env-auth/);
    changed[4] = 9; // unknown version: not readable
    expect(() => openCaptionText(CAPTION_PREFIX + toBase64Url(changed), ring(), fromHex(c.object_id), c.part_index)).toThrow(/no-key-version/);
  });
  it('old key version after a rotation (CRYPTO-4.5-e)', () => {
    expect(() => openCaptionText(c.text, ring(), fromHex(c.object_id), c.part_index, 3)).toThrow(/env-old-key-version/);
  });
  it('envelope version other than 1', () => {
    const env = envelopeFromText(c.text, CAPTION_PREFIX, 1024);
    env[0] = 2;
    expect(() => openCaptionText(CAPTION_PREFIX + toBase64Url(env), ring(), fromHex(c.object_id), c.part_index)).toThrow(/env-version/);
  });
  it('strict text: prefix, length, base64url alphabet, `=`, whitespace', () => {
    const body = c.text.slice(CAPTION_PREFIX.length);
    expect(() => envelopeFromText('x' + c.text, CAPTION_PREFIX, 1024)).toThrow(/env-prefix/);
    expect(() => envelopeFromText(c.text + 'A'.repeat(1025 - c.text.length), CAPTION_PREFIX, 1024)).toThrow(/env-too-long/);
    expect(() => envelopeFromText(CAPTION_PREFIX + body + '=', CAPTION_PREFIX, 1024)).toThrow(/base64url/);
    expect(() => envelopeFromText(CAPTION_PREFIX + body.slice(0, 10) + ' ' + body.slice(10), CAPTION_PREFIX, 1024)).toThrow(/base64url/);
    expect(() => envelopeFromText(CAPTION_PREFIX + body.replace(/-/, '+'), CAPTION_PREFIX, 1024)).toThrow(/base64url/);
  });
});

describe('journal envelope (CRYPTO-6-c, 6-d)', () => {
  const j = E.journal;
  const sid = fromHex(j.storage_id);
  it('opens with JK v2 in epoch 0; the padded payload is as expected', () => {
    const env = envelopeFromText(j.text, JOURNAL_PREFIX, 4096);
    const o = openEnvelope(env, (v) => ring().jk(v), (v) => journalAd(v, sid, 0));
    expect(o.keyVersion).toBe(2);
    // `payload` is what stands in place of gzip(CBOR): length(u32) || payload || zeros
    // to a multiple of 256 (CRYPTO-6-c; finding V2).
    expect(o.plaintext.length % 256).toBe(0);
    expect(toHex(unpadRecord(o.plaintext))).toBe(j.payload);
  });
  it('storage_id is in the AD (record of another storage)', () => {
    const env = envelopeFromText(j.text, JOURNAL_PREFIX, 4096);
    expect(() => openEnvelope(env, (v) => ring().jk(v), (v) => journalAd(v, flip(sid, 0), 0))).toThrow(/env-auth/);
  });
  it('epoch 3 vector opens only with epoch 3', () => {
    const e3 = E.journal_epoch_3;
    const env = envelopeFromText(e3.text, JOURNAL_PREFIX, 4096);
    const o = openEnvelope(env, (v) => ring().jk(v), (v) => journalAd(v, sid, e3.channel_epoch));
    expect(toHex(unpadRecord(o.plaintext))).toBe(e3.payload);
    for (const ep of [0, 2, 4]) {
      expect(() => openEnvelope(env, (v) => ring().jk(v), (v) => journalAd(v, sid, ep))).toThrow(/env-auth/);
    }
  });
  it('the vector payloads are not valid records: reader reports them as not understood', () => {
    // payload is a byte pattern, not length || gzip(CBOR); the envelope is authentic.
    expect(() => openRecord(j.text, { ring: ring(), storageId: sid, epoch: 0 })).toThrow(RecordError);
    try {
      openRecord(j.text, { ring: ring(), storageId: sid, epoch: 0 });
    } catch (e) {
      expect((e as RecordError).kind).toBe('not-understood');
    }
  });
  it('a record of another epoch is unauthentic (CRYPTO-6-d)', () => {
    const e3 = E.journal_epoch_3;
    for (const ep of [0, 1, 3, 4]) {
      try {
        openRecord(e3.text, { ring: ring(), storageId: sid, epoch: ep });
        throw new Error('opened');
      } catch (e) {
        expect((e as RecordError).kind).toBe(ep === 3 || ep === 2 ? 'not-understood' : 'unauthentic');
      }
    }
  });
});

/** Seals a journal record the way CRYPTO_SPEC.md 6 describes, for E/E+1 tests. */
async function sealRecord(rec: CborMap, r: KeyRing, sid: Uint8Array, epoch: number, kv = 2): Promise<string> {
  const gz = await gzip(encodeCbor(rec));
  let pt = concat(u32(gz.length), gz);
  pt = concat(pt, new Uint8Array((256 - (pt.length % 256)) % 256));
  const nonce = new Uint8Array(24).fill(7);
  const ct = aeadSeal(r.jk(kv), nonce, pt, journalAd(kv, sid, epoch));
  return JOURNAL_PREFIX + toBase64Url(concat(Uint8Array.of(1), u32(kv), nonce, ct));
}

describe('epoch E + 1 path (CRYPTO-6-d)', () => {
  const sid = fromHex(E.journal.storage_id);
  const record = (ops: CborMap[]) =>
    CborMap.of({ v: 1, dev: new Uint8Array(16).fill(1), seq: 1, at: 0, ops });
  const sw = CborMap.of({
    t: 'channel.switch',
    epoch: 1,
    storage_id: sid,
    from_upto_msg: 10,
    snapshot_object: new Uint8Array(16),
    state_hash: new Uint8Array(32),
  });
  const mk = CborMap.of({ t: 'node.trash', node_id: new Uint8Array(16) });
  it('E + 1 with channel.switch{epoch = E + 1} is taken', async () => {
    const t = await sealRecord(record([sw]), ring(), sid, 1);
    const r = openRecord(t, { ring: ring(), storageId: sid, epoch: 0 });
    expect(r.epoch).toBe(1);
  });
  it('E + 1 without channel.switch is unauthentic', async () => {
    const t = await sealRecord(record([mk]), ring(), sid, 1);
    expect(() => openRecord(t, { ring: ring(), storageId: sid, epoch: 0 })).toThrow(/unauthentic/);
  });
  it('E + 1 that cannot be parsed is not understood: a stop, like in E (question Q9)', async () => {
    const bad = CborMap.of({ v: 2, dev: new Uint8Array(16), seq: 1, at: 0, ops: [sw] });
    const t = await sealRecord(bad, ring(), sid, 1);
    expect(() => openRecord(t, { ring: ring(), storageId: sid, epoch: 0 })).toThrow(/not-understood: version/);
  });
  it('E + 2 is never tried', async () => {
    const t = await sealRecord(record([sw]), ring(), sid, 2);
    expect(() => openRecord(t, { ring: ring(), storageId: sid, epoch: 0 })).toThrow(/unauthentic/);
  });
  it('record padding: non-zero padding and a length beyond the plaintext are not understood', async () => {
    const gz = await gzip(encodeCbor(record([mk])));
    const seal = (pt: Uint8Array) =>
      JOURNAL_PREFIX + toBase64Url(concat(Uint8Array.of(1), u32(2), new Uint8Array(24), aeadSeal(ring().jk(2), new Uint8Array(24), pt, journalAd(2, sid, 0))));
    const good = concat(u32(gz.length), gz, new Uint8Array(256 - gz.length - 4));
    expect(openRecord(seal(good), { ring: ring(), storageId: sid, epoch: 0 }).seq).toBe(1);
    const nz = good.slice();
    nz[nz.length - 1] = 1;
    expect(() => openRecord(seal(nz), { ring: ring(), storageId: sid, epoch: 0 })).toThrow(/not-understood/);
    const long = good.slice();
    long.set(u32(300), 0);
    expect(() => openRecord(seal(long), { ring: ring(), storageId: sid, epoch: 0 })).toThrow(/not-understood/);
    // two gzip members (6.1: exactly one member)
    const two = concat(gz, gz);
    const p2 = concat(u32(two.length), two, new Uint8Array(512 - two.length - 4));
    expect(() => openRecord(seal(p2), { ring: ring(), storageId: sid, epoch: 0 })).toThrow(/not-understood/);
  });
});

describe('caption CBOR (CRYPTO-7-a, 7-b, 7-c, 7-e)', () => {
  const C = V.captions;
  it('with cid', () => {
    const c = parseCaptionCbor(fromHex(C.with_cid));
    expect(c.type).toBe(1);
    expect(c.cid?.length).toBe(32);
    expect(c.fk?.length).toBe(32);
    expect(c.path).toBe('Видео/2026/отпуск.mp4');
    expect(c.pathTruncated).toBe(false);
    expect(c.partIndex).toBe(1);
    expect(c.partCount).toBe(2);
  });
  it('hidden file: hd with a path, without one and with a cut one (CRYPTO-7-g)', () => {
    expect(parseCaptionCbor(fromHex(C.with_cid)).hidden).toBe(false);
    const c = parseCaptionCbor(fromHex(C.hidden));
    expect([c.hidden, c.path]).toEqual([true, 'Личное/2026/скан.mp4']);
    const bare = parseCaptionCbor(fromHex(C.hidden_without_path));
    expect([bare.hidden, bare.path]).toEqual([true, undefined]);
    const cut = parseCaptionCbor(fromHex(C.hidden_truncated_path));
    expect([cut.hidden, cut.pathTruncated]).toEqual([true, true]);
  });
  it('without cid (CRYPTO-7-c)', () => {
    const c = parseCaptionCbor(fromHex(C.without_cid));
    expect(c.cid).toBeUndefined();
    expect(c.path).toBe('a.mp4');
  });
  it('truncated path keeps the end of the path (CRYPTO-7-b)', () => {
    const c = parseCaptionCbor(fromHex(C.truncated_path.cbor));
    expect(c.pathTruncated).toBe(true);
    expect(C.truncated_path.full_path.endsWith(c.path!)).toBe(true);
    expect(c.path!.length).toBeLessThan(C.truncated_path.full_path.length);
    expect(fromHex(C.truncated_path.cbor).length).toBeLessThanOrEqual(696);
  });
  it('snapshot caption: kw, no p and c, mime octet-stream, m = created_at × 1000 (SYNC-6.1-a)', () => {
    const c = parseCaptionCbor(fromHex(C.snapshot));
    expect(c.type).toBe(2);
    expect(c.fkWrapped?.length).toBe(76);
    expect(c.fk).toBeUndefined();
    expect(c.path).toBeUndefined();
    expect(c.mime).toBe('application/octet-stream');
    expect(c.mtime).toBe(1765700000000);
  });
  it('mtime at ±8.64·10^15 is accepted, one beyond is rejected (CRYPTO-7-e)', () => {
    expect(parseCaptionCbor(fromHex(C.mtime_limits.at_max)).mtime).toBe(DATE_LIMIT_MS);
    expect(parseCaptionCbor(fromHex(C.mtime_limits.at_min)).mtime).toBe(-DATE_LIMIT_MS);
    for (const m of [DATE_LIMIT_MS + 1, -DATE_LIMIT_MS - 1]) {
      const v = decodeCbor(fromHex(C.mtime_limits.at_max)) as CborMap;
      const changed = new CborMap(v.entries.map(([k, x]) => [k, k === 'm' ? m : x]));
      expect(() => parseCaptionCbor(encodeCbor(changed))).toThrow(/cap-mtime-range/);
    }
  });
  it('unknown keys, both k and kw, pt: false are rejected', () => {
    const v = decodeCbor(fromHex(C.without_cid)) as CborMap;
    const add = (k: string, x: CborMap['entries'][number][1]) => encodeCbor(new CborMap([...v.entries, [k, x]]));
    expect(() => parseCaptionCbor(add('zz', 1))).toThrow(/cap-unknown-key/);
    expect(() => parseCaptionCbor(add('kw', new Uint8Array(76)))).toThrow(/cap-key/);
    expect(() => parseCaptionCbor(add('pt', false))).toThrow(/cap-field/);
  });
  it('700-byte plaintext: length, padding (CRYPTO-7-d)', () => {
    const cbor = fromHex(C.with_cid);
    const pt = concat(u32(cbor.length), cbor, new Uint8Array(700 - 4 - cbor.length));
    expect(toHex(unpadCaption(pt))).toBe(C.with_cid);
    expect(() => unpadCaption(pt.subarray(0, 699))).toThrow(/cap-length/);
    expect(() => unpadCaption(concat(pt, Uint8Array.of(0)))).toThrow(/cap-length/);
    expect(() => unpadCaption(flip(pt, 699))).toThrow(/cap-padding/);
    const big = pt.slice();
    big.set(u32(697), 0);
    expect(() => unpadCaption(big)).toThrow(/cap-cbor-length/);
  });
  it('a full caption: sealed, always 997 characters, read back', () => {
    const r = ring();
    const cbor = fromHex(C.with_cid);
    const c = parseCaptionCbor(cbor);
    const pt = concat(u32(cbor.length), cbor, new Uint8Array(700 - 4 - cbor.length));
    const nonce = new Uint8Array(24).fill(3);
    const env = concat(Uint8Array.of(1), u32(2), nonce, aeadSeal(r.capk(2), nonce, pt, captionAd(2, c.objectId, c.partIndex)));
    const text = CAPTION_PREFIX + toBase64Url(env);
    expect(env.length).toBe(745);
    expect(text.length).toBe(997);
    const back = readCaption(text, r, c.objectId, c.partIndex);
    expect(back.path).toBe(c.path);
    expect(() => readCaption(text, r, c.objectId, c.partIndex + 1)).toThrow(/env-auth/);
  });
});

describe('deterministic CBOR (CRYPTO-7-a)', () => {
  const bad: [string, string, RegExp][] = [
    ['non-shortest integer', '1817', /noncanonical/],
    ['non-shortest length', '780161', /noncanonical/],
    ['indefinite array', '9f01ff', /indefinite/],
    ['tag', 'c001', /tag/],
    ['half float', 'f93c00', /float/],
    ['double float', 'fb3ff0000000000000', /float/],
    ['undefined', 'f7', /simple/],
    ['trailing bytes', '0100', /trailing/],
    ['unsorted keys', 'a2616201616101', /unsorted/],
    ['duplicate key', 'a2616101616102', /duplicate/],
    ['integer above 2^53 - 1', '1b0020000000000000', /int-range/],
    ['negative below -(2^53 - 1)', '3b001fffffffffffff', /int-range/],
    ['BOM at the start of a string', '64efbbbf61', /noncanonical/],
    ['invalid UTF-8', '62c328', /utf8/],
    ['truncated', '62', /truncated/],
    ['byte string map key', 'a14100f6', /key-type/],
    ['null map key', 'a1f6f6', /key-type/],
    ['nesting deeper than 16', '81'.repeat(17) + '00', /depth/],
  ];
  for (const [name, hex, re] of bad) it(`rejects ${name}`, () => expect(() => decodeCbor(fromHex(hex))).toThrow(re));
  it('accepts nesting of 16 and integer keys', () => {
    expect(() => decodeCbor(fromHex('81'.repeat(15) + '00'))).not.toThrow();
    expect(decodeCbor(fromHex('a10100'))).toBeInstanceOf(CborMap);
  });
  it('accepts the limits ±(2^53 − 1)', () => {
    expect(decodeCbor(fromHex('1b001fffffffffffff'))).toBe(Number.MAX_SAFE_INTEGER);
    expect(decodeCbor(fromHex('3b001ffffffffffffe'))).toBe(-Number.MAX_SAFE_INTEGER);
  });
  it('bounds the number of elements', () => {
    const arr = concat(Uint8Array.of(0x9a), u32(200_000), new Uint8Array(200_000));
    expect(() => decodeCbor(arr)).toThrow(/too-many-items/);
  });
});

describe('base64url (CRYPTO-6-b)', () => {
  it('round trip and canonical unused bits', () => {
    const b = utf8('Mnemos!');
    expect(fromBase64Url(toBase64Url(b))).toEqual(b);
    expect(() => fromBase64Url('TQ')).not.toThrow();
    expect(() => fromBase64Url('TR')).toThrow(/unused bits/);
    expect(() => fromBase64Url('T')).toThrow(/length/);
  });
});
