#!/usr/bin/env bash
# Regenerates packages/mnemos_core/lib/src/crypto/password_dicts.g.dart from
# zxcvbn's src/frequency_lists.coffee (MIT) and FrequencyWords ru_50k.txt
# (CC-BY-SA 4.0). The inputs are not committed.
set -euo pipefail
coffee="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
ru="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
cd "$(dirname "$0")/../packages/mnemos_core"
dart run tool/gen_password_dicts.dart "$coffee" "$ru"
