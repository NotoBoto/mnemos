// Encrypted objects against mnemos_core vectors (CRYPTO-5.1, 5.2, 5.3, 5.4, 5.6, 5.7).
import { beforeAll, describe, expect, it } from 'vitest';
import { concat, fromHex, toHex, u32 } from '../../src/format/bytes';
import { aeadSeal, blake2b256, initSodium, kdf } from '../../src/format/primitives';
import { CTX } from '../../src/format/keys';
import {
  CHUNK,
  HEADER_LEN,
  keyCommit,
  parsePartFileName,
  parsePartHeader,
  partFileName,
  readObject,
  SEG_CT,
  segmentAd,
  segmentNonce,
  unpad,
} from '../../src/format/object';
import { flip, pattern, V } from './vectors';
import { openNestedObject, parseContainerDir } from '../../src/format/container';

beforeAll(initSodium);

type Vec = (typeof V.objects)[number];

const byName = (n: string): Vec => V.objects.find((x) => x.name === n)!;

/**
 * Data of a vector object: the pattern, or for a container (CRYPTO-5.7-b)
 * `dir_len(u32) || dir || nested parts`, the nested parts being file vectors.
 */
function dataOf(o: Vec): Uint8Array {
  if ('container' in o && o.container) {
    const dir = fromHex(o.container.dir);
    return concat(u32(dir.length), dir, ...o.container.nested.map((n) => wholePart(byName(n))));
  }
  return pattern((o as { data_pattern_seed: number }).data_pattern_seed, o.data_length);
}

/** Plaintext of a vector object: its data, then for padded objects zeros and the length. */
function expectedPlaintext(o: Vec): Uint8Array {
  const data = dataOf(o);
  if (!o.padded) return data;
  const t = new Uint8Array(o.total_length);
  t.set(data);
  t.set(concat(u32(0), u32(o.data_length)), o.total_length - 8);
  return t;
}

/**
 * The whole part. Large vectors omit `part`; their first segments are rebuilt from the
 * plaintext with the vector's FK and header and checked through `part_blake2b`.
 */
function wholePart(o: Vec): Uint8Array {
  if ('part' in o && o.part) return fromHex(o.part);
  const header = fromHex(o.part_header);
  const h = parsePartHeader(header);
  const ck = kdf(fromHex(o.fk), CTX.fil);
  const pt = expectedPlaintext(o);
  const segs = Math.max(1, Math.ceil(pt.length / CHUNK));
  const out: Uint8Array[] = [header];
  for (let i = 0; i < segs - 1; i++) {
    out.push(aeadSeal(ck, segmentNonce(h.noncePrefix, i), pt.subarray(i * CHUNK, (i + 1) * CHUNK), segmentAd(h.objectHeader, i, false)));
  }
  out.push(fromHex(o.last_segment));
  return concat(...out);
}

describe('object vectors', () => {
  for (const o of V.objects) {
    describe(o.name, () => {
      const fk = fromHex(o.fk);
      let part: Uint8Array = new Uint8Array();
      beforeAll(() => {
        part = wholePart(o);
      });
      it('part hash and length (CRYPTO-5.3-c)', () => {
        expect(part.length).toBe(o.part_length);
        expect(toHex(blake2b256(part))).toBe(o.part_blake2b);
      });
      it('header and key commitment (CRYPTO-5.3-a, 5.3-b)', () => {
        const h = parsePartHeader(part);
        expect(toHex(part.subarray(0, HEADER_LEN))).toBe(o.part_header);
        expect(h.type).toBe(o.type);
        expect(h.padded).toBe(o.padded);
        expect(h.partIndex).toBe(0);
        expect(h.partCount).toBe(1);
        expect(toHex(h.keyCommit)).toBe(o.commitment);
        expect(toHex(keyCommit(fk, h.objectId, h.noncePrefix))).toBe(o.commitment);
      });
      it('decrypts to the expected plaintext', () => {
        const r = readObject([part], fk, {
          type: o.type,
          size: o.data_length,
          partHashes: [fromHex(o.part_blake2b)],
        });
        expect(r.totalLength).toBe(o.total_length);
        expect(toHex(r.data)).toBe(toHex(dataOf(o)));
      });
      it('rejects a wrong key before decryption (CRYPTO-5.3-a)', () => {
        expect(() => readObject([part], flip(fk, 0))).toThrow(/obj-wrong-key/);
      });
      it('rejects a damaged last segment', () => {
        expect(() => readObject([flip(part, part.length - 1)], fk)).toThrow(/obj-segment/);
      });
      it('rejects another part hash and another size', () => {
        expect(() => readObject([part], fk, { partHashes: [new Uint8Array(32)] })).toThrow(/obj-part-hash/);
        expect(() => readObject([part], fk, { size: o.data_length + 1 })).toThrow(/obj-size-mismatch/);
        expect(() => readObject([part], fk, { type: o.type === 1 ? 2 : 1 })).toThrow(/obj-wrong-type/);
      });
      it('rejects a changed flags byte (padded bit is in the AD, CRYPTO-5.6-d)', () => {
        // A user file without the flag fails in the segment AD; types 2–8 without it are
        // rejected before decryption (CRYPTO-5.6-e, question Q5).
        expect(() => readObject([flip(part, 11)], fk)).toThrow(o.type === 1 || !o.padded ? /obj-segment/ : /obj-not-padded/);
      });
    });
  }
});

describe('container vector (CRYPTO-5.7-b, 5.7-c, 5.7-d)', () => {
  const box = byName('container (type 7)') as Vec & { container: { dir: string; nested: string[]; entries: { off: number; len: number; size: number; hidden: boolean }[] } };
  it('the directory parses and its files open as stand-alone files (CRYPTO-11-c)', () => {
    const entries = parseContainerDir(fromHex(box.container.dir), box.data_length);
    expect(entries.map((e) => [e.off, e.len, e.size, e.hidden])).toEqual(box.container.entries.map((e) => [e.off, e.len, e.size, e.hidden]));
    entries.forEach((e, i) => {
      const n = byName(box.container.nested[i]!);
      expect(toHex(e.fk)).toBe(n.fk);
      const data = openNestedObject(wholePart(n), e.objectId, e.fk, e.size);
      expect(toHex(data)).toBe(toHex(dataOf(n)));
    });
  });
});

describe('attacks on segments (CRYPTO-5.1)', () => {
  const o = V.objects.find((x) => x.name === 'two segments, padded')!;
  const fk = fromHex(o.fk);
  let part: Uint8Array = new Uint8Array();
  beforeAll(() => {
    part = wholePart(o);
  });
  it('truncated tail: dropping the final segment', () => {
    expect(() => readObject([part.subarray(0, HEADER_LEN + SEG_CT)], fk)).toThrow(/obj-segment/);
  });
  it('swapped segments', () => {
    const s0 = part.subarray(HEADER_LEN, HEADER_LEN + SEG_CT);
    const s1 = part.subarray(HEADER_LEN + SEG_CT);
    // a full segment cannot become final: swap is visible as a bad layout or a bad tag
    expect(() => readObject([concat(part.subarray(0, HEADER_LEN), s1, s0)], fk)).toThrow(/obj-(segment|layout)/);
  });
  it('a segment of another object (object_id is in the AD)', () => {
    const other = V.objects.find((x) => x.name === 'exactly 1 MiB')!;
    const p2 = wholePart(other);
    const mixed = concat(part.subarray(0, HEADER_LEN), p2.subarray(HEADER_LEN), part.subarray(HEADER_LEN + SEG_CT));
    expect(() => readObject([mixed], fk)).toThrow(/obj-(segment|wrong-key)/);
  });
});

describe('header checks (CRYPTO-5.3-b, 5.6-e)', () => {
  const o = V.objects[1]!;
  const part = fromHex(o.part!);
  const fk = fromHex(o.fk);
  const set = (off: number, b: number[]) => {
    const c = part.slice();
    c.set(b, off);
    return c;
  };
  it('magic, version, type, flags, chunk size, part fields', () => {
    expect(() => readObject([set(0, [0])], fk)).toThrow(/obj-magic/);
    expect(() => readObject([set(8, [0, 2])], fk)).toThrow(/obj-version/);
    expect(() => readObject([set(10, [0])], fk)).toThrow(/obj-type/);
    expect(() => readObject([set(10, [9])], fk)).toThrow(/obj-type/);
    // A container (type 7) is v1, and always padded (CRYPTO-5.7-b, 5.6-e).
    expect(() => readObject([set(10, [7])], fk)).toThrow(/obj-not-padded/);
    expect(() => readObject([set(11, [2])], fk)).toThrow(/obj-flags/);
    expect(() => readObject([set(12, [0, 0, 0, 1])], fk)).toThrow(/obj-chunk-size/);
    expect(() => readObject([set(80, [0, 0, 0, 1])], fk)).toThrow(/obj-part-index/);
    expect(() => readObject([set(84, [0, 0, 0, 2])], fk)).toThrow(/obj-part-count/);
    expect(() => readObject([set(88, [0, 0, 0, 0, 0, 0, 0, 1])], fk)).toThrow(/obj-first-chunk/);
    expect(() => readObject([part.subarray(0, 50)], fk)).toThrow(/obj-truncated/);
    expect(() => readObject([part.subarray(0, HEADER_LEN + 15)], fk)).toThrow(/obj-layout/);
  });
  it('a twin object with the same header but other parts is caught by part_hash (CRYPTO-5.3-c)', () => {
    const twin = flip(part, HEADER_LEN + 3);
    expect(() => readObject([twin], fk, { partHashes: [fromHex(o.part_blake2b)] })).toThrow(/obj-part-hash/);
  });
});

describe('padding (CRYPTO-5.6)', () => {
  it('split length tail across the last two segments (CRYPTO-5.6-b)', () => {
    const o = V.objects.find((x) => x.name === 'split padding tail')!;
    expect(o.total_length - o.data_length).toBeGreaterThan(8);
    expect(o.total_length % CHUNK).toBeLessThan(8);
    const r = readObject([wholePart(o)], fromHex(o.fk), { size: o.data_length });
    expect(r.data.length).toBe(o.data_length);
  });
  it('non-zero padding and a length beyond the plaintext', () => {
    expect(() => unpad(Uint8Array.of(1, 1, 0, 0, 0, 0, 0, 0, 0, 1))).toThrow(/obj-padding/);
    expect(() => unpad(Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 3))).toThrow(/obj-padding/);
    expect(unpad(Uint8Array.of(7, 0, 0, 0, 0, 0, 0, 0, 0, 1))).toEqual(Uint8Array.of(7));
  });
});

describe('part file names (CRYPTO-5.4-a)', () => {
  const p = V.layouts.part_file_name;
  it('formats and parses', () => {
    expect(partFileName(fromHex(p.object_id), p.part_index)).toBe(p.name);
    expect(parsePartFileName(p.name)).toEqual({ objectId: p.object_id, partIndex: p.part_index });
  });
  it('rejects upper case, leading zeros, other names', () => {
    expect(parsePartFileName(p.name.toUpperCase())).toBeNull();
    expect(parsePartFileName(`${p.object_id}.012.mnm`)).toBeNull();
    expect(parsePartFileName('keys.bin')).toBeNull();
  });
});
