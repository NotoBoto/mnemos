// Shared access to the vectors produced by mnemos_core (packages/mnemos_core/test/vectors)
// and the compatibility corpus (test-corpus). The reader is checked against these files only:
// the core and the web page pass the same vectors (SHARE-9.2-b).
import objects from '../../../packages/mnemos_core/test/vectors/objects.json';
import keysBin from '../../../packages/mnemos_core/test/vectors/keys_bin.json';
import kdf from '../../../packages/mnemos_core/test/vectors/kdf.json';
import fkWrapped from '../../../packages/mnemos_core/test/vectors/fk_wrapped.json';
import envelopes from '../../../packages/mnemos_core/test/vectors/envelopes.json';
import captions from '../../../packages/mnemos_core/test/vectors/captions.json';
import padme from '../../../packages/mnemos_core/test/vectors/padme.json';
import cid from '../../../packages/mnemos_core/test/vectors/cid.json';
import linkWrap from '../../../packages/mnemos_core/test/vectors/link_wrap.json';
import recoveryKey from '../../../packages/mnemos_core/test/vectors/recovery_key.json';
import layouts from '../../../packages/mnemos_core/test/vectors/layouts.json';
import corpusAllOps from '../../../test-corpus/journal-v1-rules1-all-ops.json';
import corpusUnknownOp from '../../../test-corpus/journal-v1-rules1-unknown-op.json';
import corpusSnapshot from '../../../test-corpus/snapshot-v1-schema1.json';
import corpusSnapshotNegative from '../../../test-corpus/snapshot-v1-schema1-negative.json';
import corpusChannelSwitch from '../../../test-corpus/journal-v1-rules1-channel-switch.json';
import corpusContainers from '../../../test-corpus/journal-v1-rules1-containers.json';
import corpusContainersMoved from '../../../test-corpus/journal-v1-rules1-containers-moved.json';
import corpusHidden from '../../../test-corpus/journal-v1-rules1-hidden.json';
import corpusPurgedPlace from '../../../test-corpus/journal-v1-rules1-purged-place.json';
import corpusHiddenPurged from '../../../test-corpus/journal-v1-rules1-hidden-purged.json';
import manifest from '../../../packages/mnemos_core/test/vectors/manifest.json';
import nfkcVectors from '../../../packages/mnemos_core/test/vectors/nfkc.json';

export const V = {
  objects,
  keysBin,
  kdf,
  fkWrapped,
  envelopes,
  captions,
  padme,
  cid,
  linkWrap,
  recoveryKey,
  layouts,
  corpusAllOps,
  corpusUnknownOp,
  corpusSnapshot,
  corpusSnapshotNegative,
  corpusChannelSwitch,
  corpusContainers,
  corpusContainersMoved,
  corpusHidden,
  corpusPurgedPlace,
  corpusHiddenPurged,
  manifest,
  nfkc: nfkcVectors,
};

/**
 * Test data pattern of the vectors (`data_pattern_seed`): byte i = (seed + 7·i) mod 256
 * (CRYPTO_SPEC.md 13, vector conventions; remark V1 in docs/reviews/TS_READER.md).
 */
export function pattern(seed: number, length: number): Uint8Array {
  const out = new Uint8Array(length);
  for (let i = 0; i < length; i++) out[i] = (seed + 7 * i) & 0xff;
  return out;
}

/** gzip by the platform (CompressionStream), to build test inputs. */
export async function gzip(data: Uint8Array): Promise<Uint8Array> {
  const s = new Blob([data as BlobPart]).stream().pipeThrough(new CompressionStream('gzip'));
  return new Uint8Array(await new Response(s).arrayBuffer());
}

export function flip(b: Uint8Array, i: number): Uint8Array {
  const c = b.slice();
  c[i]! ^= 1;
  return c;
}
