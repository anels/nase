#!/usr/bin/env bash
# Replays part 1 of 4 of the tests/fixtures/guard-corpus*.tsv rows against the three shell guards.
# Files test-guard-corpus-2.sh to -4.sh run the other parts, so that no file nears the gate's time limit.
#
# Run from repo root:  bash tests/hooks/test-guard-corpus.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
# exec, so the time limit of the gate stops the runner and not only this shell.
PYTHONDONTWRITEBYTECODE=1 exec python3 tests/lib/guard_corpus.py replay 1/4
