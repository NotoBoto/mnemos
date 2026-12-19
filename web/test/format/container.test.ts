// Container directory (CRYPTO-5.7-c): refusals too big for negative.json (4097 entries,
// recorded in the PR #103 decisions), checked on the web as in the core unit tests.
import { describe, expect, it } from 'vitest';
import { CborMap, encodeCbor } from '../../src/format/cbor';
import { parseContainerDir } from '../../src/format/container';

/** A directory of `n` minimal entries laid back to back; returns it and the plaintext length. */
function dirOf(n: number): { dir: Uint8Array; total: number } {
  const entry = (i: number, off: number) => {
    const o = new Uint8Array(16);
    o[0] = i & 0xff;
    o[1] = i >> 8;
    return CborMap.of({ o, k: new Uint8Array(32), off, len: 112, s: 0, m: 0, mi: '' });
  };
  // Offsets depend on the directory length: settle as the writer does (CRYPTO-5.7-b).
  let dirLen = 0;
  for (;;) {
    const entries = Array.from({ length: n }, (_, i) => entry(i, 4 + dirLen + i * 112));
    const dir = encodeCbor(CborMap.of({ v: 1, e: entries }));
    if (dir.length === dirLen) return { dir, total: 4 + dirLen + n * 112 };
    dirLen = dir.length;
  }
}

describe('container directory limits (CRYPTO-5.7-c)', () => {
  it('4096 entries are accepted, 4097 refused', () => {
    const ok = dirOf(4096);
    expect(parseContainerDir(ok.dir, ok.total)).toHaveLength(4096);
    const over = dirOf(4097);
    expect(() => parseContainerDir(over.dir, over.total)).toThrow(/ctr-dir/);
  });
});
