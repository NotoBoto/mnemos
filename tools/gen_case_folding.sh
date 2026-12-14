#!/usr/bin/env bash
# Regenerates packages/mnemos_core/lib/src/text/case_folding.g.dart from the
# Unicode 15.1.0 CaseFolding.txt (not committed; pass its path). Its SHA-256 is
# pinned in packages/mnemos_core/tool/gen_case_folding.dart.
set -euo pipefail
src="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
cd "$(dirname "$0")/../packages/mnemos_core"
dart run tool/gen_case_folding.dart "$src"
