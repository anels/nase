#!/usr/bin/env bash
# Regression tests for the receipt options of .claude/scripts/workspace-write-guard.py
# (stage --receipt/--show-diff, apply --receipt, apply-move --receipt).

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
failures=0
source "$ROOT/tests/lib/assert.sh"
source "$ROOT/tests/lib/platform.sh"
plat_export_weak_lock

assert_cmd "receipt cases" python3 "$ROOT/tests/lib/write_guard_receipt.py"

GUARD_DOC="$ROOT/.claude/docs/workspace-write-guard.md"
receipt='workspace/tmp/receipt-{skill}-{slug}-{YYYYMMDD-HHMMSS}-{rand4}.json'
assert_contains "guard doc stages with a receipt and a preview" "$GUARD_DOC" "  --receipt $receipt --show-diff"
assert_contains "guard doc applies the receipt and then logs" "$GUARD_DOC" "  --receipt $receipt \\"
assert_contains "guard doc keeps the two calls apart" "$GUARD_DOC" "Then make two separate calls."

if [ "$failures" -ne 0 ]; then
  printf '\n%d write-guard receipt assertion(s) failed.\n' "$failures" >&2
  exit 1
fi
printf '\nwrite-guard receipt tests passed.\n'
