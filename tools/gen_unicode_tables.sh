#!/usr/bin/env bash
# Regenerates packages/mnemos_core/lib/src/text/unicode_tables.g.dart from the
# Unicode 15.1.0 UCD (UnicodeData.txt, DerivedNormalizationProps.txt,
# CaseFolding.txt).
# The UCD files are not committed; pass the folder where they were downloaded
# (https://www.unicode.org/Public/15.1.0/ucd/). Their SHA-256 are pinned in
# packages/mnemos_core/tool/gen_unicode_tables.dart.
set -euo pipefail
ucd="$(cd "$1" && pwd)"
cd "$(dirname "$0")/../packages/mnemos_core"
dart run tool/gen_unicode_tables.dart "$ucd"
