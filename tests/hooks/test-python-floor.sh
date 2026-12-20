#!/usr/bin/env bash
# Regression tests for .claude/lib/python-floor.sh and its two callers:
# hook-dispatch.sh (guards fail closed, other hooks skip) and check-all.sh.
#
# Run: bash tests/hooks/test-python-floor.sh

set -euo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT"

TMPROOT=$(mktemp -d)
trap 'rm -rf "$TMPROOT"' EXIT

failures=0
source "$ROOT/tests/lib/assert.sh"
source "$ROOT/.claude/lib/python-floor.sh"

# A python3 that always fails the version probe.
mkdir -p "$TMPROOT/fakebin"
cat >"$TMPROOT/fakebin/python3" <<'SH'
#!/usr/bin/env bash
exit 1
SH
chmod +x "$TMPROOT/fakebin/python3"
mkdir -p "$TMPROOT/emptybin"

# --- 1. the real interpreter meets the floor ---
set +e
nase_python_floor_check real >"$TMPROOT/real.out" 2>"$TMPROOT/real.err"
rc=$?
set -e
[[ "$rc" == 0 ]] && pass "real python3 meets the floor" || fail "real python3 meets the floor (rc=$rc)"
[[ ! -s "$TMPROOT/real.err" ]] && pass "success is silent" || fail "success is silent: $(cat "$TMPROOT/real.err")"

# --- 2. an old interpreter is named with one line ---
set +e
PATH="$TMPROOT/fakebin:$PATH" nase_python_floor_check demo >"$TMPROOT/old.out" 2>"$TMPROOT/old.err"
rc=$?
set -e
[[ "$rc" == 1 ]] && pass "old python3 exits 1" || fail "old python3 exits 1 (rc=$rc)"
assert_contains "old python3 message names the floor" "$TMPROOT/old.err" "python3 >= 3.14 is required"
[[ "$(wc -l <"$TMPROOT/old.err" | tr -d ' ')" == 1 ]] && pass "old python3 prints one line" \
  || fail "old python3 prints one line ($(cat "$TMPROOT/old.err"))"

# --- 3. no python3 at all ---
set +e
PATH="$TMPROOT/emptybin" nase_python_floor_check demo >"$TMPROOT/none.out" 2>"$TMPROOT/none.err"
rc=$?
set -e
[[ "$rc" == 2 ]] && pass "missing python3 exits 2" || fail "missing python3 exits 2 (rc=$rc)"
assert_contains "missing python3 is named" "$TMPROOT/none.err" "python3 is required but was not found"

# --- 4/5. hook-dispatch: guards fail closed, other hooks skip ---
fixture="$TMPROOT/fixture"
mkdir -p "$fixture/.claude/hooks" "$fixture/.claude/lib"
cp "$ROOT/.claude/lib/python-floor.sh" "$fixture/.claude/lib/"
for hook in block-dangerous-git.sh session-start.sh; do
  cat >"$fixture/.claude/hooks/$hook" <<SH
#!/usr/bin/env bash
touch "$TMPROOT/$hook.ran"
SH
done
set +e
NASE_ROOT="$fixture" PATH="$TMPROOT/fakebin:$PATH" \
  bash .claude/scripts/hook-dispatch.sh block-dangerous-git.sh >"$TMPROOT/guard.out" 2>"$TMPROOT/guard.err"
rc=$?
set -e
[[ "$rc" == 2 ]] && pass "guard fails closed below the floor" || fail "guard fails closed below the floor (rc=$rc)"
[[ ! -e "$TMPROOT/block-dangerous-git.sh.ran" ]] && pass "guard body did not run" || fail "guard body did not run"
set +e
NASE_ROOT="$fixture" PATH="$TMPROOT/fakebin:$PATH" \
  bash .claude/scripts/hook-dispatch.sh session-start.sh >"$TMPROOT/plain.out" 2>"$TMPROOT/plain.err"
rc=$?
set -e
[[ "$rc" == 0 ]] && pass "non-guard hook skips below the floor" || fail "non-guard hook skips below the floor (rc=$rc)"
[[ ! -e "$TMPROOT/session-start.sh.ran" ]] && pass "non-guard body did not run" || fail "non-guard body did not run"

# --- 6. check-all stops with the same line ---
set +e
PATH="$TMPROOT/fakebin:$PATH" NASE_CHECK_ALL_SOURCE_ONLY=1 \
  bash tests/check-all.sh >"$TMPROOT/gate.out" 2>"$TMPROOT/gate.err"
rc=$?
set -e
[[ "$rc" == 2 ]] && pass "check-all exits 2 below the floor" || fail "check-all exits 2 below the floor (rc=$rc)"
assert_contains "check-all names the floor" "$TMPROOT/gate.err" "check-all: python3 >= 3.14 is required"

if (( failures > 0 )); then
  printf '\n%d python-floor assertion(s) failed.\n' "$failures" >&2
  exit 1
fi
printf '\nAll python-floor tests passed.\n'
