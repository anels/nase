#!/usr/bin/env bash
# Regression tests for .claude/scripts/review-replay.py.
set -euo pipefail
cd "$(dirname "$0")/../.."
stub=$(mktemp -d)
trap 'rm -rf "$stub"' EXIT
source tests/lib/fake-cli.sh
cp tests/lib/review-replay-fake-gh.py "$stub/gh"
fake_cli_exact "$stub/gh"
PATH="$stub:$PATH" python3 tests/scripts/review_replay_test.py "$@"
