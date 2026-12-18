#!/usr/bin/env bash
# Regenerates packages/mnemos_core/lib/src/text/countries.g.dart from CLDR
# 46.0.0 territory names (ru.json, en.json) and libphonenumber v8.13.52
# PhoneNumberMetadata.xml. The inputs are not committed; pass the folder
# where they were downloaded. Their SHA-256 are pinned in
# packages/mnemos_core/tool/gen_countries.dart.
set -euo pipefail
src="$(cd "$1" && pwd)"
cd "$(dirname "$0")/../packages/mnemos_core"
dart run tool/gen_countries.dart "$src"
