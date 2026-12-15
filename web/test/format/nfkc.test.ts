// NFKC of link passwords with the pinned tables of the core (CRYPTO-4.1-a, CRYPTO-11-b,
// question Q18): the same output as the core for every case of nfkc.json.
import { describe, expect, it } from 'vitest';
import { nfkc, NFKC_UNICODE_VERSION } from '../../src/format/nfkc';
import { V } from './vectors';

describe('NFKC (nfkc.json)', () => {
  it('tables are Unicode 15.1, like the core', () => {
    expect(NFKC_UNICODE_VERSION).toBe(V.nfkc.unicode_version);
  });
  it('every case equals the core', () => {
    const wrong = V.nfkc.cases.filter((c) => nfkc(c.in) !== c.out).map((c) => c.in);
    expect(wrong).toEqual([]);
    expect(V.nfkc.cases.length).toBeGreaterThan(500);
  });
});
