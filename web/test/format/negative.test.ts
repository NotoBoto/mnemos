// Negative vectors (CRYPTO_SPEC.md section 13, negative.json): the same file the core
// runs in test/negative_vectors_test.dart. Every input must end with the expected outcome.
import { beforeAll, describe, expect, it } from 'vitest';
import { FormatError, fromBase64Url, fromHex, toHex } from '../../src/format/bytes';
import { CborMap, decodeCbor } from '../../src/format/cbor';
import { parseCaptionCbor, readCaption } from '../../src/format/caption';
import { initSodium, blake2b256 } from '../../src/format/primitives';
import { KeyRing } from '../../src/format/keys';
import { parseKeysBin } from '../../src/format/keys';
import { checkLayout, parsePartHeader, readObject } from '../../src/format/object';
import { openRecord, RecordError } from '../../src/format/journal';
import { validateOp } from '../../src/format/ops';
import { openManifestObject, parseLinkFragment, parseManifestCbor } from '../../src/format/share';
import { openNestedObject, parseContainerDir } from '../../src/format/container';
import negative from '../../../packages/mnemos_core/test/vectors/negative.json';

beforeAll(initSodium);

interface Vector {
  id: string;
  rule: string;
  kind: string;
  input: unknown;
  expect: string;
  note?: string;
}

/** Error codes that mean "a newer version of Mnemos is needed". */
const NEEDS_NEWER = new Set(['obj-version', 'env-version', 'keys-version', 'manifest-version', 'ctr-version']);

function outcomeOf(e: unknown): string {
  if (e instanceof RecordError) return e.kind === 'unauthentic' ? 'unauthentic' : 'not_understood';
  if (e instanceof FormatError) {
    if (NEEDS_NEWER.has(e.code)) return 'needs_newer';
    if (e.code === 'obj-wrong-key') return 'wrong_key';
    return 'reject';
  }
  return `unexpected ${String(e)}`;
}

function outcome(f: () => unknown): string {
  try {
    f();
    return 'accepted';
  } catch (e) {
    return outcomeOf(e);
  }
}

const ctx = negative.context;
const ring = () => new KeyRing({ 1: fromHex(ctx.mk_v1) });
const h = (s: unknown) => fromHex(s as string);

function run(v: Vector): string {
  const m = v.input as Record<string, unknown>;
  switch (v.kind) {
    case 'base64url':
      return outcome(() => fromBase64Url(v.input as string));
    case 'cbor':
      return outcome(() => decodeCbor(h(v.input)));
    case 'caption_cbor':
      return outcome(() => parseCaptionCbor(h(v.input)));
    case 'caption_text':
      return outcome(() => readCaption(v.input as string, ring(), h(ctx.object_id), ctx.part_index));
    case 'part_header':
      return outcome(() => parsePartHeader(h(v.input)));
    case 'layout':
      return outcome(() => checkLayout(m.part_count as number, m.last_part_length as number));
    case 'object':
      return outcome(() => {
        const part = h(m.part);
        if (m.part_hash !== undefined && toHex(blake2b256(part)) !== m.part_hash) throw new FormatError('obj-part-hash');
        readObject([part], h(m.fk), { size: m.data_length as number });
      });
    case 'journal_text':
      return outcome(() => openRecord(v.input as string, { ring: ring(), storageId: h(ctx.storage_id), epoch: 0 }));
    case 'op':
      return outcome(() => {
        const op = decodeCbor(h(v.input));
        if (!(op instanceof CborMap)) throw new RecordError('not-understood', 'op-not-map');
        const problem = validateOp(op);
        if (problem) throw new RecordError('not-understood', problem);
      });
    case 'keys_bin':
      return outcome(() => parseKeysBin(h(v.input)));
    case 'manifest_cbor':
      return outcome(() => parseManifestCbor(h(v.input)));
    case 'manifest_object':
      return outcome(() => openManifestObject(h(m.part), h(m.mfk)));
    case 'link_fragment':
      return outcome(() => parseLinkFragment(v.input as string));
    case 'container_dir':
      return outcome(() => parseContainerDir(h(m.dir), m.plaintext_length as number));
    case 'nested_object':
      return outcome(() => openNestedObject(h(m.part), h(m.object_id), h(m.fk), m.size as number));
  }
  return `unknown kind ${v.kind}`;
}

describe('negative vectors (CRYPTO_SPEC.md 13, negative.json)', () => {
  const vectors = negative.vectors as Vector[];
  it('ids are unique', () => {
    expect(new Set(vectors.map((v) => v.id)).size).toBe(vectors.length);
  });
  for (const v of vectors) {
    it(`${v.rule} ${v.id} → ${v.expect}`, () => {
      expect(run(v), v.note).toBe(v.expect);
    });
  }
});
