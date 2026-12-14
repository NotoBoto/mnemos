#!/usr/bin/env bash
# Installs the build tools of a TDLib target on its CI runner (tools/tdlib/runners.txt).
# Part of the target's build inputs (tools/tdlib/inputs.sh): a change here gives a new id.
# Package versions come from the runner image and are not pinned: see the release
# procedure in .github/workflows/tdlib.yml.
#
# Usage: tools/tdlib/deps.sh <target>
set -euo pipefail
case "${1:-}" in
  android)
    sudo apt-get update -qq
    sudo apt-get install -y -qq gperf php-cli ;;
  linux)
    sudo apt-get update -qq
    sudo apt-get install -y -qq clang cmake ninja-build gperf libssl-dev zlib1g-dev ;;
  web)
    sudo apt-get update -qq
    sudo apt-get install -y -qq gperf ;;
  apple)
    # The scripts need bash >= 4; macOS ships bash 3.2.
    brew install bash gperf coreutils ;;
  windows) ;;
  *) echo "usage: $0 <android|windows|linux|apple|web>" >&2; exit 2 ;;
esac
