#!/usr/bin/env bash
# Regression tests for .claude/scripts/validate_effort.py.

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
SCRIPT="$ROOT/.claude/scripts/validate_effort.py"

PYTHON_BIN=$(command -v python3)
pass=0
fail=0

assert_exit() {
  local desc="$1" expected="$2" actual="$3"
  if [ "$actual" = "$expected" ]; then
    pass=$((pass + 1))
    printf 'PASS  %s (exit=%s)\n' "$desc" "$actual"
  else
    fail=$((fail + 1))
    printf 'FAIL  %s (expected exit=%s, got %s)\n' "$desc" "$expected" "$actual" >&2
  fi
}

assert_contains() {
  local desc="$1" actual="$2" needle="$3"
  if grep -qF -- "$needle" <<< "$actual"; then
    pass=$((pass + 1))
    printf 'PASS  %s\n' "$desc"
  else
    fail=$((fail + 1))
    printf 'FAIL  %s (output missing %s)\n' "$desc" "$needle" >&2
  fi
}

assert_not_contains() {
  local desc="$1" actual="$2" needle="$3"
  if grep -qF -- "$needle" <<< "$actual"; then
    fail=$((fail + 1))
    printf 'FAIL  %s (output unexpectedly contains %s)\n' "$desc" "$needle" >&2
  else
    pass=$((pass + 1))
    printf 'PASS  %s\n' "$desc"
  fi
}

TMPDIR_TEST=$(mktemp -d)
trap 'rm -rf "$TMPDIR_TEST"' EXIT
EFFORTS="$TMPDIR_TEST/workspace/efforts"
mkdir -p "$EFFORTS/done" "$EFFORTS/archive/2026"

write_doc() {
  local name="$1" body="$2"
  printf '%s\n' "$body" > "$EFFORTS/$name"
}

run_dir() {
  "$PYTHON_BIN" "$SCRIPT" "$EFFORTS" 2>&1
}

run_one() {
  "$PYTHON_BIN" "$SCRIPT" "$EFFORTS/$1" 2>&1
}

# --- well-formed docs pass ---------------------------------------------------

write_doc a.md '---
status: in-progress
scope: feature
repo: acme/widget
---
## Lifecycle
- [ ] Implementation started'
write_doc tracked.md '---
status: tracked
tracking_only: true
repo: acme/widget (live; was greenfield)
---
## Lifecycle
- [ ] PR opened'
write_doc umbrella.md '---
status: planned
children:
  - acme/one
  - acme/two
---'
write_doc legacy.md '---
status: proposed
---
## Lifecycle'
write_doc done/term-pr.md '---
status: completed
repo: acme/widget
pr: https://github.com/acme/widget/pull/9
---
## Lifecycle
- [x] PR opened - https://github.com/acme/widget/pull/9'
write_doc done/term-prs.md '---
status: completed
prs:
  - https://github.com/acme/widget/pull/9
---
## Lifecycle
- [x] Merged'
write_doc done/wontfix-reason.md '---
status: wontfix
closed_reason: moot after reorg
---
## Lifecycle'
write_doc archive/2026/old.md '---
status: wontfix
superseded_by: follow-on-effort
---
## Lifecycle'

out=$(run_dir)
assert_exit "clean docs pass" 0 "$?"
assert_contains "summary counts eight docs" "$out" "8 file(s) checked, 0 error(s)"
assert_contains "legacy proposed warns without failing" "$out" "legacy-status"
assert_contains "summary reports zero errors" "$out" "0 error(s)"

# --- frontmatter and vocabulary ---------------------------------------------

write_doc bad-status.md '---
status: merged
---
## Lifecycle'
out=$(run_one bad-status.md)
assert_exit "unknown status fails" 1 "$?"
assert_contains "unknown status names the vocabulary" "$out" "unknown-status"

write_doc no-status.md '---
repo: acme/widget
---
## Lifecycle'
out=$(run_one no-status.md)
assert_exit "missing status fails" 1 "$?"
assert_contains "missing status is named" "$out" "missing-status"

write_doc no-frontmatter.md 'Just prose, no header.
## Lifecycle'
out=$(run_one no-frontmatter.md)
assert_exit "missing frontmatter fails" 1 "$?"
assert_contains "missing frontmatter is named" "$out" "missing-frontmatter"

write_doc bad-scope.md '---
status: planned
scope: bugfix
---
## Lifecycle'
out=$(run_one bad-scope.md)
assert_exit "unknown scope fails" 1 "$?"
assert_contains "unknown scope is named" "$out" "unknown-scope"

write_doc bad-repo.md '---
status: planned
repo: justname
---
## Lifecycle'
out=$(run_one bad-repo.md)
assert_exit "malformed repo token fails" 1 "$?"
assert_contains "malformed repo token is named" "$out" "invalid-repo-token"

# --- derived stage and boolean contract --------------------------------------

write_doc stage-mismatch.md '---
status: planned
stage: implementing
---
## Lifecycle'
out=$(run_one stage-mismatch.md)
assert_exit "stage mismatch fails" 1 "$?"
assert_contains "stage mismatch is named" "$out" "stage-mismatch"

write_doc bad-bool.md '---
status: tracked
tracking_only: yes
---
## Lifecycle'
out=$(run_one bad-bool.md)
assert_exit "non-canonical tracking_only fails" 1 "$?"
assert_contains "non-canonical tracking_only is named" "$out" "invalid-tracking-only"

write_doc bad-partial.md '---
status: in-progress
partial_delivery: maybe
---
## Lifecycle'
out=$(run_one bad-partial.md)
assert_exit "non-canonical partial_delivery fails" 1 "$?"
assert_contains "non-canonical partial_delivery is named" "$out" "invalid-partial-delivery"

# --- structure and terminal evidence -----------------------------------------

write_doc no-lifecycle.md '---
status: planned
---'
out=$(run_one no-lifecycle.md)
assert_exit "missing lifecycle section fails" 1 "$?"
assert_contains "missing lifecycle section is named" "$out" "missing-lifecycle-section"

out=$(run_one umbrella.md)
assert_exit "umbrella may omit the lifecycle section" 0 "$?"

write_doc done/term-nopr.md '---
status: completed
---
## Lifecycle
- [x] Merged'
out=$(run_one done/term-nopr.md)
assert_exit "terminal status without a delivery PR fails" 1 "$?"
assert_contains "terminal without PR is named" "$out" "terminal-without-pr"

out=$(run_one done/wontfix-reason.md)
assert_exit "wontfix with a closure key passes without a PR" 0 "$?"

write_doc done/no-reason.md '---
status: wontfix
---
## Lifecycle'
out=$(run_one done/no-reason.md)
assert_exit "wontfix without closure evidence fails" 1 "$?"

# --- placement follows the status vocabulary ---------------------------------

out=$(run_one done/term-pr.md)
assert_exit "terminal status under done/ passes" 0 "$?"

write_doc active-completed.md '---
status: completed
repo: acme/widget
pr: https://github.com/acme/widget/pull/9
---
## Lifecycle
- [x] Merged'
out=$(run_one active-completed.md)
assert_exit "terminal status in the active directory fails" 1 "$?"
assert_contains "misplaced terminal status is named" "$out" "misplaced-status"

write_doc done/active-status.md '---
status: in-progress
---
## Lifecycle'
out=$(run_one done/active-status.md)
assert_exit "active status under done/ fails" 1 "$?"
assert_contains "misplaced active status is named" "$out" "misplaced-status"

# --- size and history ---------------------------------------------------------

write_doc big.md "---
status: planned
---
## Lifecycle
$(head -c 61000 /dev/zero | tr '\0' x)"
out=$(run_one big.md)
assert_exit "oversized active doc only warns" 0 "$?"
assert_contains "oversized active doc is named" "$out" "oversized-effort"

mkdir -p "$EFFORTS/history"
write_doc history/old-sections.md 'old sections without frontmatter'
out=$(run_dir)
assert_not_contains "directory walk skips history/" "$out" "history/old-sections.md"

# --- blocked-by ---------------------------------------------------------------

write_doc blocked-active.md '---
status: in-progress
blocked-by: fix-the-thing
---
## Lifecycle'
out=$(run_one blocked-active.md)
assert_exit "active status with blocked-by fails" 1 "$?"
assert_contains "active-with-blocker names the rule" "$out" "blocked-by-active"

write_doc blocked-ok.md '---
status: blocked
blocked-by:
  - https://github.com/acme/widget/pull/9
  - JIRA-1234
  - waiting on legal
---
## Lifecycle'
out=$(run_one blocked-ok.md)
assert_exit "blocked status may carry blockers" 0 "$?"
assert_not_contains "PR and Jira referents are not statically resolvable" "$out" "blocked-by-resolved"

write_doc blocked-placeholder.md '---
status: blocked
blocked-by: none
---
## Lifecycle'
out=$(run_one blocked-placeholder.md)
assert_exit "placeholder blocker fails" 1 "$?"
assert_contains "placeholder names the delete-the-key rule" "$out" "blocked-by-placeholder"

write_doc done/fix-the-thing.md '---
status: completed
pr: https://github.com/acme/widget/pull/9
---
## Lifecycle'
write_doc blocked-resolved.md '---
status: blocked
blocked-by: fix-the-thing
---
## Lifecycle'
out=$(run_dir)
assert_exit "resolved slug blocker fails" 1 "$?"
assert_contains "resolved slug names the cleanup" "$out" "blocked-by-resolved"
rm "$EFFORTS/done/fix-the-thing.md" "$EFFORTS/blocked-resolved.md" "$EFFORTS/blocked-active.md" \
   "$EFFORTS/blocked-ok.md" "$EFFORTS/blocked-placeholder.md"

# --- default path -------------------------------------------------------------

DEFAULT_ROOT=$(mktemp -d)
trap 'rm -rf "$TMPDIR_TEST" "$DEFAULT_ROOT"' EXIT
mkdir -p "$DEFAULT_ROOT/workspace/efforts"
printf '%s\n' '---
status: planned
---
## Lifecycle' > "$DEFAULT_ROOT/workspace/efforts/plain.md"
(cd "$DEFAULT_ROOT" && "$PYTHON_BIN" "$SCRIPT" >"$DEFAULT_ROOT/out.txt" 2>&1)
assert_exit "default path is workspace/efforts" 0 "$?"
grep -qF "1 file(s) checked" "$DEFAULT_ROOT/out.txt"
assert_exit "default path scanned the effort doc" 0 "$?"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
