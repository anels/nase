#!/usr/bin/env bash
# Regression test for tests/check-workspace-data.sh, the local gate that holds
# the checks reading git-ignored workspace/ data.
#
# Each case builds a throwaway git repo as a fake workspace root.

set -euo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT"

GATE="$ROOT/tests/check-workspace-data.sh"
TMPROOT=$(mktemp -d)
trap 'rm -rf "$TMPROOT"' EXIT

failures=0
source "$ROOT/tests/lib/assert.sh"

new_repo() {
  local repo="$TMPROOT/$1"
  mkdir -p "$repo"
  git -C "$repo" init -q
  git -C "$repo" config user.email test@example.com
  git -C "$repo" config user.name test
  printf '%s\n' "$repo"
}

write_map() {
  local repo="$1" body="$2"
  mkdir -p "$repo/workspace/kb"
  printf '%s\n' "$body" >"$repo/workspace/kb/.domain-map.md"
}

run_gate() {
  local repo="$1" tag="$2"
  set +e
  (cd "$repo" && bash "$GATE") >"$TMPROOT/$tag.out" 2>&1
  printf '%s\n' "$?" >"$TMPROOT/$tag.rc"
  set -e
}

rc_of() { cat "$TMPROOT/$1.rc"; }

GOOD_MAP='## Projects

### group-a

- proj-a → workspace/kb/projects/proj-a.md [last-updated:2026-01-01] (short note)'

# --- 1. no workspace at all: a skip, never a failure ---
repo=$(new_repo absent)
run_gate "$repo" absent
[[ "$(rc_of absent)" == 0 ]] && pass "absent workspace exits 0" || fail "absent workspace exits 0 (rc=$(rc_of absent))"
assert_contains "absent workspace is announced" "$TMPROOT/absent.out" "SKIP"

# --- 2. clean map, no todo: passes ---
repo=$(new_repo clean)
write_map "$repo" "$GOOD_MAP"
run_gate "$repo" clean
[[ "$(rc_of clean)" == 0 ]] && pass "clean workspace exits 0" || fail "clean workspace exits 0 (rc=$(rc_of clean))"
assert_contains "clean workspace prints OK" "$TMPROOT/clean.out" "OK: live workspace data matches its contracts"

# --- 3. overlong scope note: fails by key and length, not by note text ---
repo=$(new_repo long-note)
note=$(printf 'x%.0s' $(seq 1 90))
write_map "$repo" "## Projects

### group-a

- proj-a → workspace/kb/projects/proj-a.md [last-updated:2026-01-01] ($note)"
run_gate "$repo" long-note
[[ "$(rc_of long-note)" == 1 ]] && pass "overlong scope note exits 1" || fail "overlong scope note exits 1 (rc=$(rc_of long-note))"
assert_contains "overlong note reports key and length" "$TMPROOT/long-note.out" "proj-a("
grep -Fq "$note" "$TMPROOT/long-note.out" && fail "overlong note is not echoed" || pass "overlong note is not echoed"

# --- 4. Projects entry outside a group heading ---
repo=$(new_repo ungrouped)
write_map "$repo" '## Projects

- proj-b → workspace/kb/projects/proj-b.md [last-updated:2026-01-01] (short note)'
run_gate "$repo" ungrouped
[[ "$(rc_of ungrouped)" == 1 ]] && pass "ungrouped entry exits 1" || fail "ungrouped entry exits 1 (rc=$(rc_of ungrouped))"
assert_contains "ungrouped entry is named" "$TMPROOT/ungrouped.out" "ungrouped Projects entries"

# --- 5. todo pointer to a missing effort ---
repo=$(new_repo dangling-pointer)
write_map "$repo" "$GOOD_MAP"
mkdir -p "$repo/workspace/tasks" "$repo/workspace/efforts"
printf '## Effort-backed\n\n- [ ] do the thing -> `workspace/efforts/missing.md`\n' >"$repo/workspace/tasks/todo.md"
run_gate "$repo" dangling-pointer
[[ "$(rc_of dangling-pointer)" == 1 ]] && pass "dangling effort pointer exits 1" || fail "dangling effort pointer exits 1 (rc=$(rc_of dangling-pointer))"
assert_contains "dangling pointer is named" "$TMPROOT/dangling-pointer.out" "missing.md"

# --- 6. todo pointer that resolves ---
repo=$(new_repo resolved-pointer)
write_map "$repo" "$GOOD_MAP"
mkdir -p "$repo/workspace/tasks" "$repo/workspace/efforts"
printf -- '---\nstatus: in-progress\n---\n# Active\n' >"$repo/workspace/efforts/active.md"
printf '## Effort-backed\n\n- [ ] do the thing -> `workspace/efforts/active.md`\n' >"$repo/workspace/tasks/todo.md"
run_gate "$repo" resolved-pointer
[[ "$(rc_of resolved-pointer)" == 0 ]] && pass "resolved effort pointer exits 0" || fail "resolved effort pointer exits 0 (rc=$(rc_of resolved-pointer))"

if (( failures > 0 )); then
  printf '\n%d workspace-data assertion(s) failed.\n' "$failures" >&2
  exit 1
fi
printf '\nAll workspace-data gate tests passed.\n'
