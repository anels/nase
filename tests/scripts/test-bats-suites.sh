#!/usr/bin/env bash
# Run the bats suites under tests/bats/ with TAP output. New bash tests are bats
# suites (one function per test, TAP output); the legacy handwritten suites stay
# as they are and migrate opportunistically when a change touches them. Skips
# with a warning when bats is not installed locally; CI installs bats, so the
# suites still run there (the same pattern as the lychee gate).
set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT" || exit 1

if ! command -v bats >/dev/null 2>&1; then
  suites=$(find tests/bats -name '*.bats' 2>/dev/null | wc -l | tr -d ' ')
  printf 'WARN: bats is not installed locally; skipping %s bats suite file(s). CI installs bats and runs them.\n' "$suites" >&2
  exit 0
fi

status=0
for suite in tests/bats/*.bats; do
  [ -f "$suite" ] || continue
  printf '[bats] %s\n' "$suite"
  bats --formatter tap "$suite" || status=1
done
exit "$status"
