#!/usr/bin/env bash
# Part 2 of 4 of the replay in test-guard-corpus.sh.
#
# Run from repo root:  bash tests/hooks/test-guard-corpus-2.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
PYTHONDONTWRITEBYTECODE=1 exec python3 tests/lib/guard_corpus.py replay 2/4
