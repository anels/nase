#!/usr/bin/env bash
# Regression test for tests/check-line-endings.sh.
#
# Each case builds a throwaway git repo, so the suite can hold probes that MUST
# fail (a CRLF entry in the index) next to the clean tree.

set -euo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT"

GATE="$ROOT/tests/check-line-endings.sh"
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

run_gate() {
  local repo="$1" tag="$2"
  set +e
  (cd "$repo" && bash "$GATE") >"$TMPROOT/$tag.out" 2>"$TMPROOT/$tag.err"
  printf '%s\n' "$?" >"$TMPROOT/$tag.rc"
  set -e
}

rc_of() { cat "$TMPROOT/$1.rc"; }

# --- 1. clean LF tree with the policy file ---
repo=$(new_repo clean)
printf '* text=auto eol=lf\n' >"$repo/.gitattributes"
printf 'a\nb\n' >"$repo/ok.txt"
git -C "$repo" add . && git -C "$repo" commit -qm init
run_gate "$repo" clean
[[ "$(rc_of clean)" == 0 ]] && pass "clean LF tree exits 0" || fail "clean LF tree exits 0 (rc=$(rc_of clean))"
assert_contains "clean tree prints OK" "$TMPROOT/clean.out" "OK: every tracked text file is LF"

# --- 2. missing .gitattributes ---
repo=$(new_repo no-attr)
printf 'a\nb\n' >"$repo/ok.txt"
git -C "$repo" add . && git -C "$repo" commit -qm init
run_gate "$repo" no-attr
[[ "$(rc_of no-attr)" == 1 ]] && pass "missing .gitattributes exits 1" || fail "missing .gitattributes exits 1 (rc=$(rc_of no-attr))"
assert_contains "missing policy file is named" "$TMPROOT/no-attr.err" ".gitattributes is missing"

# --- 3. policy file without an LF rule ---
repo=$(new_repo no-lf-rule)
printf '*.png binary\n' >"$repo/.gitattributes"
printf 'a\nb\n' >"$repo/ok.txt"
git -C "$repo" add . && git -C "$repo" commit -qm init
run_gate "$repo" no-lf-rule
[[ "$(rc_of no-lf-rule)" == 1 ]] && pass "policy without eol=lf exits 1" || fail "policy without eol=lf exits 1 (rc=$(rc_of no-lf-rule))"
assert_contains "missing LF rule is explained" "$TMPROOT/no-lf-rule.err" "does not pin text files to LF"

# --- 4. a CRLF entry committed before the policy existed ---
repo=$(new_repo crlf-index)
printf 'a\r\nb\r\n' >"$repo/bad.txt"
git -C "$repo" -c core.autocrlf=false add bad.txt && git -C "$repo" commit -qm init
printf '* text=auto eol=lf\n' >"$repo/.gitattributes"
git -C "$repo" add .gitattributes && git -C "$repo" commit -qm policy
run_gate "$repo" crlf-index
[[ "$(rc_of crlf-index)" == 1 ]] && pass "CRLF index entry exits 1" || fail "CRLF index entry exits 1 (rc=$(rc_of crlf-index))"
assert_contains "offending path is named" "$TMPROOT/crlf-index.err" "index: bad.txt"
grep -Fq "eol=lf" "$TMPROOT/crlf-index.err" && fail "offending line carries only the path" \
  || pass "offending line carries only the path"

# --- 5. a binary file is not judged ---
repo=$(new_repo binary)
printf '* text=auto eol=lf\n' >"$repo/.gitattributes"
printf '\211PNG\r\n\032\n\000\000\000\r\n' >"$repo/img.png"
printf 'a\nb\n' >"$repo/ok.txt"
git -C "$repo" add . && git -C "$repo" commit -qm init
run_gate "$repo" binary
[[ "$(rc_of binary)" == 0 ]] && pass "binary file is ignored" || fail "binary file is ignored (rc=$(rc_of binary))"

# --- 6. not a git repository ---
mkdir -p "$TMPROOT/plain"
run_gate "$TMPROOT/plain" plain
[[ "$(rc_of plain)" == 2 ]] && pass "non-repo exits 2" || fail "non-repo exits 2 (rc=$(rc_of plain))"

if (( failures > 0 )); then
  printf '\n%d line-endings assertion(s) failed.\n' "$failures" >&2
  exit 1
fi
printf '\nAll line-endings gate tests passed.\n'
