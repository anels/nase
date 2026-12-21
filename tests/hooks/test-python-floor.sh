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

# --- 7. every copy of the floor agrees ---
# floor_copy_drift ROOT prints one line per copy under ROOT that disagrees with the
# constants sourced from python-floor.sh, and returns 1 when it printed any.
floor="${NASE_PYTHON_MIN_MAJOR}.${NASE_PYTHON_MIN_MINOR}"
tag="py${NASE_PYTHON_MIN_MAJOR}${NASE_PYTHON_MIN_MINOR}"
floor_copy_drift() {
  local root=$1 bad=0 setups pinned
  grep -qx "target-version = \"$tag\"" "$root/.ruff.toml" \
    || { printf '.ruff.toml: target-version is not "%s"\n' "$tag"; bad=1; }
  grep -qF "python3 ($floor+)" "$root/README.md" \
    || { printf 'README.md: no "python3 (%s+)"\n' "$floor"; bad=1; }
  grep -qF "\`python3\` $floor+" "$root/.claude/rules/workspace-maintenance.md" \
    || { printf '.claude/rules/workspace-maintenance.md: no "`python3` %s+"\n' "$floor"; bad=1; }
  setups=$(grep -c 'uses: actions/setup-python@' "$root/.github/workflows/validate.yml" || true)
  pinned=$(grep -c "^ *python-version: \"$floor\"\$" "$root/.github/workflows/validate.yml" || true)
  { [[ "$setups" -ge 1 ]] && [[ "$setups" == "$pinned" ]]; } \
    || { printf '.github/workflows/validate.yml: %s of %s setup-python steps pin "%s"\n' "$pinned" "$setups" "$floor"; bad=1; }
  return "$bad"
}

set +e
floor_copy_drift "$ROOT" >"$TMPROOT/drift-real.out" 2>&1
rc=$?
set -e
[[ "$rc" == 0 && ! -s "$TMPROOT/drift-real.out" ]] && pass "every copy of the floor agrees" \
  || fail "every copy of the floor agrees (rc=$rc: $(cat "$TMPROOT/drift-real.out"))"

# Each mutation breaks one copy of a temp tree; the function must name that file and no other.
drift_files=(.ruff.toml README.md .claude/rules/workspace-maintenance.md .github/workflows/validate.yml)

# assert_drift NAME FILE FROM TO EXPECTED-TEXT NOT-EXPECTED-TEXT
# Copies the four files, replaces the first FROM with TO in FILE, and checks the report.
assert_drift() {
  local name=$1 file=$2 from=$3 to=$4 want=$5 unwanted=$6 rel content
  rm -rf "$TMPROOT/drift"
  for rel in "${drift_files[@]}"; do
    mkdir -p "$TMPROOT/drift/$(dirname "$rel")"
    cp "$ROOT/$rel" "$TMPROOT/drift/$rel"
  done
  content=$(<"$TMPROOT/drift/$file")
  [[ "$content" == *"$from"* ]] || { fail "$name (fixture lacks '$from')"; return; }
  printf '%s\n' "${content/"$from"/"$to"}" >"$TMPROOT/drift/$file"
  set +e
  floor_copy_drift "$TMPROOT/drift" >"$TMPROOT/drift.out" 2>&1
  rc=$?
  set -e
  [[ "$rc" == 1 ]] && pass "$name returns 1" || fail "$name returns 1 (rc=$rc)"
  assert_contains "$name is named" "$TMPROOT/drift.out" "$want"
  if grep -Fq -- "$unwanted" "$TMPROOT/drift.out"; then
    fail "$name is reported once ($(cat "$TMPROOT/drift.out"))"
  else
    pass "$name is reported once"
  fi
}

assert_drift "ruff target-version drift" .ruff.toml "\"$tag\"" '"py0"' ".ruff.toml" "README.md"
assert_drift "workflow setup-python drift" .github/workflows/validate.yml "python-version: \"$floor\"" 'python-version: "0.0"' "1 of 2 setup-python" ".ruff.toml"
assert_drift "README floor drift" README.md "python3 ($floor+)" 'python3 (0.0+)' "README.md" ".ruff.toml"
assert_drift "workspace-maintenance floor drift" .claude/rules/workspace-maintenance.md "$floor+" '0.0+' "workspace-maintenance.md" ".ruff.toml"

if (( failures > 0 )); then
  printf '\n%d python-floor assertion(s) failed.\n' "$failures" >&2
  exit 1
fi
printf '\nAll python-floor tests passed.\n'
