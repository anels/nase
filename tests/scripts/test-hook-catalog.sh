#!/usr/bin/env bash
# Regression test for .claude/scripts/hook_catalog.py, the single checker for
# hook wiring facts (settings.json is the source; disk and architecture.md are
# checked against it in both directions).
#
# Each case builds a throwaway root from a pristine copy of the real wiring.

set -euo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT"

SCRIPT="$ROOT/.claude/scripts/hook_catalog.py"
TMPROOT=$(mktemp -d)
trap 'rm -rf "$TMPROOT"' EXIT

failures=0
source "$ROOT/tests/lib/assert.sh"

# A working tree: real settings, real architecture doc, real hook files.
new_root() {
  local root="$TMPROOT/$1"
  mkdir -p "$root/.claude" "$root/docs"
  cp -R "$ROOT/.claude/hooks" "$root/.claude/hooks"
  cp "$ROOT/.claude/settings.json" "$root/.claude/settings.json"
  cp "$ROOT/docs/architecture.md" "$root/docs/architecture.md"
  printf '%s\n' "$root"
}

run_check() {
  local root="$1" tag="$2"
  set +e
  python3 "$SCRIPT" --root "$root" >"$TMPROOT/$tag.out" 2>"$TMPROOT/$tag.err"
  printf '%s\n' "$?" >"$TMPROOT/$tag.rc"
  set -e
}

rc_of() { cat "$TMPROOT/$1.rc"; }

# --- 1. the real repository is consistent ---
run_check "$ROOT" real
[[ "$(rc_of real)" == 0 ]] && pass "real repo wiring passes" || fail "real repo wiring passes (rc=$(rc_of real))"

# --- 2. a pristine copy passes ---
root=$(new_root pristine)
run_check "$root" pristine
[[ "$(rc_of pristine)" == 0 ]] && pass "pristine copy passes" || fail "pristine copy passes (rc=$(rc_of pristine))"
assert_contains "pass prints the registration count" "$TMPROOT/pristine.out" "registration(s)"

# --- 3. a registered hook missing from the architecture doc ---
root=$(new_root doc-gap)
grep -vF "atlassian-generic-write-guard.sh" "$root/docs/architecture.md" >"$root/docs/architecture.md.tmp"
mv "$root/docs/architecture.md.tmp" "$root/docs/architecture.md"
run_check "$root" doc-gap
[[ "$(rc_of doc-gap)" == 1 ]] && pass "doc omission exits 1" || fail "doc omission exits 1 (rc=$(rc_of doc-gap))"
assert_contains "doc omission names the hook" "$TMPROOT/doc-gap.err" "atlassian-generic-write-guard.sh is registered in settings.json but not named"

# --- 4. a registered hook missing from disk ---
root=$(new_root disk-gap)
rm "$root/.claude/hooks/track-subagent.sh"
run_check "$root" disk-gap
[[ "$(rc_of disk-gap)" == 1 ]] && pass "missing hook file exits 1" || fail "missing hook file exits 1 (rc=$(rc_of disk-gap))"
assert_contains "missing hook file is named" "$TMPROOT/disk-gap.err" "track-subagent.sh is registered in settings.json but missing from .claude/hooks/"

# --- 5. an orphan hook on disk ---
root=$(new_root orphan)
printf '#!/usr/bin/env bash\nexit 0\n' >"$root/.claude/hooks/orphan-hook.sh"
run_check "$root" orphan
[[ "$(rc_of orphan)" == 1 ]] && pass "orphan hook exits 1" || fail "orphan hook exits 1 (rc=$(rc_of orphan))"
assert_contains "orphan hook is named" "$TMPROOT/orphan.err" "orphan-hook.sh exists in .claude/hooks/ but is not registered"

# --- 6. a guard matcher that no longer selects its tool names ---
root=$(new_root matcher)
sed 's/JiraIssue/NotAJiraTool/g' "$root/.claude/settings.json" >"$root/.claude/settings.json.tmp"
mv "$root/.claude/settings.json.tmp" "$root/.claude/settings.json"
run_check "$root" matcher
[[ "$(rc_of matcher)" == 1 ]] && pass "narrowed guard matcher exits 1" || fail "narrowed guard matcher exits 1 (rc=$(rc_of matcher))"
assert_contains "narrowed matcher names the tool" "$TMPROOT/matcher.err" "matcher no longer selects addCommentToJiraIssue"

# --- 7. --json is a machine-readable wiring map ---
json=$(python3 "$SCRIPT" --root "$ROOT" --json)
count=$(printf '%s' "$json" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["registered_count"])')
[[ "$count" -gt 0 ]] && pass "--json reports the registration count ($count)" || fail "--json reports the registration count"

if (( failures > 0 )); then
  printf '\n%d hook-catalog assertion(s) failed.\n' "$failures" >&2
  exit 1
fi
printf '\nAll hook-catalog tests passed.\n'
