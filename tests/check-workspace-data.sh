#!/usr/bin/env bash
# Validate live, git-ignored workspace data that the repo gate must not read.
#
# `tests/check-all.sh` validates tracked content only. This local gate holds the
# checks that read workspace/: the domain-map group/scope-note contract and the
# todo/efforts reconciliation. CI has no workspace/, so it never runs there.
#
# Run from repo root:  bash tests/check-workspace-data.sh
# Exit 0 = clean, or workspace/ absent. Exit 1 = at least one contract violation.

set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT" || exit 1

if [ ! -d workspace ]; then
  echo "SKIP  workspace/ is not present; nothing to validate."
  exit 0
fi

fail=0
python3 "$SCRIPT_DIR/../.claude/scripts/workspace-data-check.py" --root "$ROOT" || fail=1
bash "$SCRIPT_DIR/check-effort-pointer-integrity.sh" --root "$ROOT" || fail=1

if [ "$fail" -eq 0 ]; then
  echo "OK: live workspace data matches its contracts."
else
  echo "FAIL: live workspace data violates a contract (see above)." >&2
fi
exit "$fail"
