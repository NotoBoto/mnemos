#!/usr/bin/env bash
# Regenerates the crypto test vectors (CRYPTO_SPEC.md section 13):
# packages/mnemos_core/test/vectors/*.json. Vectors are part of the format:
# regenerate only when the format changes on purpose (before the v1 freeze),
# and review the diff.
set -euo pipefail
cd "$(dirname "$0")/../packages/mnemos_core"
dart run tool/gen_vectors.dart
