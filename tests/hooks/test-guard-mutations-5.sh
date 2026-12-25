#!/usr/bin/env bash
# Part 5 of 6: every mutant in tests/fixtures/guard-mutations.tsv must free the rows it names.
#
# Run from repo root:  bash tests/hooks/test-guard-mutations-5.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
PYTHONDONTWRITEBYTECODE=1 exec python3 tests/lib/guard_corpus.py mutate 5/6
