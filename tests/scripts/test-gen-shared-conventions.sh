#!/usr/bin/env bash
# Regression tests for scripts/gen-shared-conventions.py.

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
SCRIPT="$ROOT/scripts/gen-shared-conventions.py"
TEMPLATE="$ROOT/templates/shared-conventions.md"

pass=0
fail=0

assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [ "$actual" = "$expected" ]; then
    pass=$((pass + 1))
    printf 'PASS  %s\n' "$desc"
  else
    fail=$((fail + 1))
    printf 'FAIL  %s\n  expected: %s\n  actual:   %s\n' "$desc" "$expected" "$actual" >&2
  fi
}

assert_contains() {
  local desc="$1" actual="$2" needle="$3"
  if grep -qF -- "$needle" <<< "$actual"; then
    pass=$((pass + 1))
    printf 'PASS  %s\n' "$desc"
  else
    fail=$((fail + 1))
    printf 'FAIL  %s\n  expected to contain: %s\n  actual: %s\n' "$desc" "$needle" "$actual" >&2
  fi
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/src/scripts" "$work/src/templates" "$work/targets/repo-a/.git" "$work/targets/repo-b/.git"
cp "$SCRIPT" "$work/src/scripts/"
cp "$TEMPLATE" "$work/src/templates/"

out=$(python3 "$work/src/scripts/gen-shared-conventions.py" "$work/targets/repo-a" "$work/targets/repo-b")
assert_contains "renders into named targets" "$out" "WROTE"
assert_contains "output carries the generated-section open marker" \
  "$(cat "$work/targets/repo-a/.claude/rules/shared-conventions.md")" \
  "<!-- GENERATED-SECTION: shared-conventions v1"
assert_contains "output carries the generated-section close marker" \
  "$(cat "$work/targets/repo-a/.claude/rules/shared-conventions.md")" \
  "<!-- /GENERATED-SECTION: shared-conventions -->"

out=$(python3 "$work/src/scripts/gen-shared-conventions.py" --check "$work/targets/repo-a")
assert_eq "check passes when the target matches the render" "0" "$?"

printf 'drift\n' >> "$work/targets/repo-b/.claude/rules/shared-conventions.md"
python3 "$work/src/scripts/gen-shared-conventions.py" --check "$work/targets/repo-b" >/dev/null
assert_eq "check fails when a target drifts" "1" "$?"

out=$(python3 "$work/src/scripts/gen-shared-conventions.py" "$work/targets/missing-repo")
assert_contains "skips a target that is not a repo checkout" "$out" "SKIP"
assert_eq "skip does not create the target directory" "" "$(ls "$work/targets/missing-repo" 2>/dev/null)"

mkdir -p "$work/selfrepo/scripts" "$work/selfrepo/templates"
cp "$SCRIPT" "$work/selfrepo/scripts/"
cp "$TEMPLATE" "$work/selfrepo/templates/"
(cd "$work/selfrepo" && git init -q . && git -C "$work/selfrepo" add -A)
out=$(cd "$work/selfrepo" && python3 scripts/gen-shared-conventions.py)
# The generator prints native separators (backslashes on Windows), so match
# the target name rather than a joined path.
assert_contains "default run writes its own repo root" "$out" "selfrepo"
assert_contains "default run targets the rules file" "$out" "shared-conventions.md"

printf '\n%d pass, %d fail\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
