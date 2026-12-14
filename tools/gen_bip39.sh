#!/usr/bin/env bash
# Regenerates packages/mnemos_core/lib/src/crypto/bip39_english.dart from the
# committed packages/mnemos_core/assets/bip39/english.txt (hash-checked).
set -euo pipefail
cd "$(dirname "$0")/../packages/mnemos_core"
dart run tool/gen_bip39.dart
