#!/usr/bin/env bash
# Part 3 of 4 of the replay in test-guard-corpus.sh.
#
# Run from repo root:  bash tests/hooks/test-guard-corpus-3.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
PYTHONDONTWRITEBYTECODE=1 exec python3 tests/lib/guard_corpus.py replay 3/4
