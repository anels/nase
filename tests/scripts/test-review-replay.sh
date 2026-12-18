#!/usr/bin/env bash
# Regression tests for .claude/scripts/review-replay.py (offline subcommands only).
set -euo pipefail
cd "$(dirname "$0")/../.."
python3 tests/scripts/review_replay_test.py "$@"
