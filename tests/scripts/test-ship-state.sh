#!/usr/bin/env bash
# Regression tests for .claude/scripts/ship-state.py.
#
# `select` turns a stack of PRs into a bottom-up order and the verified run that
# /nase:ship reports. `recap` reads the proof line that /nase:validate writes, so a
# stale or unreadable proof can never count as verified.

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
SCRIPT="$ROOT/.claude/scripts/ship-state.py"
# shellcheck source=/dev/null
. "$ROOT/tests/lib/assert.sh"

failures=0
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ship-state-test-XXXXXXXX")
trap 'rm -rf "$TMP"' EXIT

A=$(printf 'a%.0s' {1..40})
B=$(printf 'b%.0s' {1..40})

# pr NUMBER BASE HEAD STATE VERDICT [RECAP_HEAD_SHA] [RECAP_MERGE_BASE]
# head_sha is "sha-NUMBER" and merge_base is "mb-NUMBER". VERDICT "null" means no recap,
# and a recap SHA defaults to the matching current value.
pr() {
  local verdict='null' rh='null' rm='null'
  if [ "$5" != "null" ]; then
    verdict="\"$5\""
    rh="\"${6:-sha-$1}\""
    rm="\"${7:-mb-$1}\""
  fi
  printf '{"number": %s, "base": "%s", "head": "%s", "head_sha": "sha-%s", "merge_base": "mb-%s", "state": "%s", "verdict": %s, "recap_head_sha": %s, "recap_merge_base": %s}' \
    "$1" "$2" "$3" "$1" "$1" "$4" "$verdict" "$rh" "$rm"
}

# select_case NAME PR_JSON... : writes the stack, runs select, leaves stdout in $out and exit in $rc
select_case() {
  local name="$1" joined
  shift
  joined=$(IFS=,; printf '%s' "$*")
  printf '{"default_branch": "main", "prs": [%s]}' "$joined" > "$TMP/$name.json"
  out=$(python3 "$SCRIPT" select "$TMP/$name.json" 2>"$TMP/$name.err")
  rc=$?
}

field() {
  printf '%s' "$out" | jq -c "$1"
}

expect() {
  local name="$1" filter="$2" want="$3" got
  got=$(field "$filter")
  if [ "$got" = "$want" ]; then pass "$name"; else fail "$name (want $want, got $got)"; fi
}

expect_rc() {
  local name="$1" want="$2"
  if [ "$rc" = "$want" ]; then pass "$name"; else fail "$name (want exit $want, got $rc)"; fi
}


select_case all_pass \
  "$(pr 14 feat/b feat/c OPEN PASS)" "$(pr 12 main feat/a OPEN PASS)" "$(pr 13 feat/a feat/b OPEN PASS)"
expect_rc "all pass: exits 0" 0
expect "all pass: order is bottom-up" '.order' '[12,13,14]'
expect "all pass: whole chain is the verified run" '.verified_run' '[12,13,14]'
expect "all pass: ceiling is the top PR" '.ceiling' '14'
expect "all pass: nothing left to validate" '.next_to_validate' 'null'

select_case fail_middle \
  "$(pr 12 main feat/a OPEN PASS)" "$(pr 13 feat/a feat/b OPEN FAIL)" "$(pr 14 feat/b feat/c OPEN PASS)"
expect "fail in the middle: status is failed" '.status."13"' '"failed"'
expect "fail in the middle: run stops below it" '.verified_run' '[12]'
expect "fail in the middle: ceiling is the PR below" '.ceiling' '12'
expect "fail in the middle: PR above keeps its own status" '.status."14"' '"verified"'
expect "fail in the middle: next to validate is the failed PR" '.next_to_validate' '13'

select_case partial_middle \
  "$(pr 12 main feat/a OPEN PASS)" "$(pr 13 feat/a feat/b OPEN PARTIAL)" "$(pr 14 feat/b feat/c OPEN PASS)"
expect "partial in the middle: status is partial" '.status."13"' '"partial"'
expect "partial in the middle: run stops below it" '.verified_run' '[12]'

select_case stale_head \
  "$(pr 12 main feat/a OPEN PASS)" "$(pr 13 feat/a feat/b OPEN PASS sha-old)"
expect "stale head: a moved head is stale, not verified" '.status."13"' '"stale"'
expect "stale head: run excludes it" '.verified_run' '[12]'
expect "stale head: it is next to validate" '.next_to_validate' '13'

select_case stale_base \
  "$(pr 12 main feat/a OPEN PASS sha-12 mb-old)" "$(pr 13 feat/a feat/b OPEN PASS)"
expect "changed merge base: stale" '.status."12"' '"stale"'
expect "changed merge base: empty run" '.verified_run' '[]'
expect "changed merge base: no ceiling" '.ceiling' 'null'

select_case stale_fail \
  "$(pr 12 main feat/a OPEN FAIL sha-old)"
expect "stale wins over an old verdict" '.status."12"' '"stale"'

select_case no_recap \
  "$(pr 12 main feat/a OPEN null)" "$(pr 13 feat/a feat/b OPEN PASS)"
expect "no recap: not_validated" '.status."12"' '"not_validated"'
expect "no recap: bottom is next to validate" '.next_to_validate' '12'
expect "no recap: no ceiling" '.ceiling' 'null'

select_case merged_bottom \
  "$(pr 12 main feat/a MERGED PASS)" "$(pr 13 main feat/b OPEN PASS)" "$(pr 14 feat/b feat/c OPEN null)"
expect_rc "merged bottom, child retargeted: exits 0" 0
expect "merged bottom, child retargeted: merged PR leaves the order" '.order' '[13,14]'
expect "merged bottom, child retargeted: merged PR has no status" '.status | has("12")' 'false'
expect "merged bottom, child retargeted: ceiling" '.ceiling' '13'

select_case merged_bottom_unretargeted \
  "$(pr 12 main feat/a MERGED PASS)" "$(pr 13 feat/a feat/b OPEN PASS)" "$(pr 14 feat/b feat/c OPEN PASS)"
expect_rc "merged bottom, child not retargeted: exits 0" 0
expect "merged bottom, child not retargeted: child becomes the bottom" '.order' '[13,14]'

select_case merged_middle \
  "$(pr 12 main feat/a OPEN PASS)" "$(pr 13 feat/a feat/b MERGED PASS)" "$(pr 14 feat/b feat/c OPEN PASS)"
expect_rc "merged in the middle: exits 1" 1
expect "merged in the middle: broken_chain" '.error' '"broken_chain"'
expect "merged in the middle: names the PR above it" '.pr' '14'

select_case branching \
  "$(pr 12 main feat/a OPEN PASS)" "$(pr 13 feat/a feat/b OPEN PASS)" "$(pr 14 feat/a feat/c OPEN PASS)"
expect_rc "branching: exits 1" 1
expect "branching: error code" '.error' '"branching"'

select_case two_bottoms \
  "$(pr 12 main feat/a OPEN PASS)" "$(pr 13 main feat/b OPEN PASS)"
expect "two PRs on the default branch: branching" '.error' '"branching"'

select_case broken \
  "$(pr 12 main feat/a OPEN PASS)" "$(pr 13 feat/x feat/b OPEN PASS)"
expect_rc "broken chain: exits 1" 1
expect "broken chain: error code" '.error' '"broken_chain"'
expect "broken chain: names the orphan" '.pr' '13'

select_case cycle \
  "$(pr 12 feat/b feat/a OPEN PASS)" "$(pr 13 feat/a feat/b OPEN PASS)"
expect_rc "cycle: exits 1" 1
expect "cycle: no_bottom" '.error' '"no_bottom"'

select_case closed \
  "$(pr 12 main feat/a OPEN PASS)" "$(pr 13 feat/a feat/b CLOSED PASS)"
expect_rc "closed PR: exits 1" 1
expect "closed PR: closed_pr" '.error' '"closed_pr"'
expect "closed PR: names it" '.pr' '13'

select_case empty
expect_rc "empty input: exits 0" 0
expect "empty input: empty order" '.order' '[]'
expect "empty input: no ceiling" '.ceiling' 'null'

printf '{"default_branch": "main", "prs": [%s]}' "$(pr 12 main feat/a OPEN MAYBE)" > "$TMP/bad-verdict.json"
python3 "$SCRIPT" select "$TMP/bad-verdict.json" >/dev/null 2>&1
rc=$?
expect_rc "unknown verdict: usage error" 2

printf 'not json' > "$TMP/not-json.json"
python3 "$SCRIPT" select "$TMP/not-json.json" >/dev/null 2>&1
rc=$?
expect_rc "malformed input: usage error" 2


recap_case() {
  local name="$1"
  out=$(python3 "$SCRIPT" recap "$TMP/$name.md" 2>"$TMP/$name.err")
  rc=$?
}

for verdict in PASS PARTIAL FAIL; do
  printf '# Validate\n\nVerdict: %s | base: %s | head: %s\n\n## Claims\n' "$verdict" "$A" "$B" > "$TMP/recap-$verdict.md"
  recap_case "recap-$verdict"
  expect_rc "recap $verdict: exits 0" 0
  expect "recap $verdict: verdict" '.verdict' "\"$verdict\""
  expect "recap $verdict: base" '.base_sha' "\"$A\""
  expect "recap $verdict: head" '.head_sha' "\"$B\""
done

recap_case recap-missing
expect_rc "missing recap: exits 0" 0
expect "missing recap: null verdict" '.verdict' 'null'
expect "missing recap: null head" '.head_sha' 'null'

printf '1. Verdict, base and head SHA: PASS, %s, %s\n' "$A" "$B" > "$TMP/recap-prose.md"
recap_case recap-prose
expect_rc "prose recap: exits 1" 1
expect "prose recap: unparseable" '.error' '"unparseable_recap"'

printf 'Verdict: PASS | base: %s | head: bbbbbbb\n' "$A" > "$TMP/recap-short.md"
recap_case recap-short
expect "short SHA: unparseable" '.error' '"unparseable_recap"'

printf 'Verdict: PASS | base: %s | head: %s\nVerdict: FAIL | base: %s | head: %s\n' "$A" "$B" "$A" "$B" > "$TMP/recap-two.md"
recap_case recap-two
expect "two disagreeing lines: unparseable" '.error' '"unparseable_recap"'

printf 'Verdict: PASS | base: %s | head: %s\nVerdict: PASS | base: %s | head: %s\n' "$A" "$B" "$A" "$B" > "$TMP/recap-same.md"
recap_case recap-same
expect "two identical lines: parsed" '.verdict' '"PASS"'

python3 "$SCRIPT" recap >/dev/null 2>&1
rc=$?
expect_rc "recap without a path: usage error" 2


assert_contains "validate.md writes the line recap parses" "$ROOT/.claude/commands/nase/validate.md" \
  'Verdict: {PASS|PARTIAL|FAIL} | base: {40-hex merge-base SHA} | head: {40-hex head SHA}'

if [ "$failures" -ne 0 ]; then
  printf '\n%d assertion(s) failed\n' "$failures"
  exit 1
fi
printf '\nship-state.sh: all assertions passed\n'
