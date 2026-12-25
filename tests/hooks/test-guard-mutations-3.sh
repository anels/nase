#!/usr/bin/env bash
# Part 3 of 6: every mutant in tests/fixtures/guard-mutations.tsv must free the rows it names.
#
# Run from repo root:  bash tests/hooks/test-guard-mutations-3.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
PYTHONDONTWRITEBYTECODE=1 exec python3 tests/lib/guard_corpus.py mutate 3/6
