#!/usr/bin/env bash
# Writes the journal compatibility corpus (INDEX_SYNC_SPEC.md 5.8, SYNC-5.8-c):
# test-corpus/journal-v<format>-rules<N>-*.json. Before the format freeze it
# may be rewritten on purpose (review the diff); after the freeze a file is
# never rewritten: a new format or rules version adds new files.
set -euo pipefail
cd "$(dirname "$0")/../packages/mnemos_core"
MNEMOS_WRITE_CORPUS=1 dart test test/sync/corpus_test.dart
