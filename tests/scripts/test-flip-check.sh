#!/usr/bin/env bash
# Tests for .claude/scripts/flip-check.py: a test "flips" when it fails with the product
# files at base and passes on the working tree.
set -euo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
FLIP="$ROOT/.claude/scripts/flip-check.py"

# shellcheck source=tests/lib/hook-expect.sh
source "$ROOT/tests/lib/hook-expect.sh"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/tmp"
LOG="$WORK/log/flip.jsonl"
REPO="$WORK/repo"
OUT="$WORK/out.json"

g() { git -C "$REPO" -c core.hooksPath=/dev/null -c user.email=t@t -c user.name=t "$@"; }

flip() { TMPDIR="$WORK/tmp" python3 "$FLIP" "$@" >"$OUT" 2>"$WORK/err"; }

# expect <label> <wanted rc> <jq predicate or ""> <flip-check args...>
expect() {
  local label="$1" want="$2" predicate="$3" rc=0
  shift 3
  flip "$@" || rc=$?
  if [[ "$rc" != "$want" ]]; then
    report 0 "$label" "rc=$rc want $want: $(cat "$OUT" "$WORK/err" | head -c 400)"
  elif [[ -n "$predicate" ]] && ! jq -e "$predicate" "$OUT" >/dev/null 2>&1; then
    report 0 "$label" "predicate $predicate not met by $(head -c 400 "$OUT")"
  else
    report 1 "$label"
  fi
}

mkdir -p "$REPO"
git -C "$REPO" init -q
printf 'def double(x):\n    return x\n' >"$REPO/calc.py"
printf 'OLD = 1\n' >"$REPO/old_name.py"
printf 'WANT = 0\n' >"$REPO/helper.py"
g add -A
g commit -qm "chore(fixture): base"
BASE=$(g rev-parse HEAD)

printf 'def double(x):\n    return x * 2\n' >"$REPO/calc.py"
printf 'from calc import double\nassert double(2) == 4\n' >"$REPO/test_calc.py"

expect "real fix flips" 0 '.flipped and .base_rc != 0 and .head_rc == 0' \
  run --repo "$REPO" --base "$BASE" --test test_calc.py --log "$LOG" -- python3 -B test_calc.py

printf 'assert True\n' >"$REPO/test_weak.py"
expect "test passing on base does not flip" 1 '.flipped == false and .base_rc == 0' \
  run --repo "$REPO" --base "$BASE" --test test_weak.py -- python3 -B test_weak.py

printf 'X = 1\n' >"$REPO/added.py"
printf 'import os\nassert os.path.exists("added.py")\n' >"$REPO/test_added.py"
expect "added product file is absent at base" 0 '.flipped' \
  run --repo "$REPO" --base "$BASE" --test test_added.py -- python3 -B test_added.py

printf 'WANT = 4\n' >"$REPO/helper.py"
printf 'from calc import double\nfrom helper import WANT\nassert WANT == 4, "helper reverted"\nassert double(2) == WANT\n' >"$REPO/test_keep.py"
expect "--keep helper stays at head in the base copy" 0 '.flipped and (.base_tail | contains("helper reverted") | not)' \
  run --repo "$REPO" --base "$BASE" --test test_keep.py --keep helper.py -- python3 -B test_keep.py

g mv old_name.py new_name.py
printf 'import os\nassert os.path.exists("new_name.py") and not os.path.exists("old_name.py")\n' >"$REPO/test_rename.py"
printf 'import os\nif not (os.path.exists("old_name.py") and not os.path.exists("new_name.py")):\n    raise SystemExit(0)\nraise SystemExit("at base")\n' >"$REPO/test_rename_base.py"
expect "rename is undone in the base copy" 0 '.flipped and (.base_tail | contains("at base"))' \
  run --repo "$REPO" --base "$BASE" --test test_rename_base.py -- python3 -B test_rename_base.py

g add -A
g commit -qm "chore(fixture): fix"
AFTER=$(g rev-parse HEAD)
expect "confirm: fail before, pass after" 0 '.confirmed' \
  confirm --repo "$REPO" --before "$BASE" --after "$AFTER" --test test_calc.py --log "$LOG" -- python3 -B -c 'from calc import double; assert double(2) == 4'
expect "confirm: passing before is not a catch" 1 '.confirmed == false' \
  confirm --repo "$REPO" --before "$BASE" --after "$AFTER" --test test_calc.py --log "$LOG" -- python3 -B -c 'pass'

expect "confirm: a test missing at before is not a catch" 1 '.confirmed == false and .before_rc == 0' \
  confirm --repo "$REPO" --before "$BASE" --after "$AFTER" --test test_weak.py -- python3 -B test_weak.py
expect "confirm rejects a test file that does not exist" 2 '' \
  confirm --repo "$REPO" --before "$BASE" --after "$AFTER" --test nope.py -- python3 -B nope.py

expect "neither side gets the git directory" 1 '.head_rc != 0 and .flipped == false' \
  run --repo "$REPO" --base "$BASE" --test test_calc.py -- test -e .git
g worktree add -q "$WORK/linked" HEAD
expect "a linked worktree index is not reachable" 1 '.head_rc != 0' \
  run --repo "$WORK/linked" --base "$BASE" --test test_calc.py -- test -e .git

ln -s "$REPO/calc.py" "$REPO/abs_link.py"
printf 'import os\nassert os.path.realpath("abs_link.py") == os.path.realpath("calc.py"), "link escapes"\nfrom abs_link import double\nassert double(2) == 4\n' >"$REPO/test_link.py"
expect "absolute links into the repo point into the copy" 0 '.flipped and (.base_tail | contains("link escapes") | not)' \
  run --repo "$REPO" --base "$BASE" --test test_link.py --keep abs_link.py -- python3 -B test_link.py

FLIP_CHECK_TIMEOUT_S=soon expect "bad timeout value is an error" 2 '' \
  run --repo "$REPO" --base "$BASE" --test test_calc.py -- true

expect "skip logs an allowed reason" 0 '' skip --repo "$REPO" --reason "not-runnable: needs credentials" --log "$LOG"
expect "skip rejects an unknown reason" 2 '' skip --repo "$REPO" --reason "too slow" --log "$LOG"

SECONDS=0
FLIP_CHECK_TIMEOUT_S=2 expect "timeout kills the command" 1 '.timed_out and .flipped == false' \
  run --repo "$REPO" --base "$BASE" --test test_calc.py -- sh -c 'sleep 30 & wait'
report "$((SECONDS < 20 ? 1 : 0))" "timeout returns promptly" "${SECONDS}s"

report "$([[ -z "$(find "$WORK/tmp" -mindepth 1)" ]] && echo 1 || echo 0)" "temp copies are removed" "$(find "$WORK/tmp" -mindepth 1 | head -n 3)"

printf '%s\n' \
  '{"ts":"2020-01-01T00:00:00+00:00","kind":"run","wall_s":900}' \
  '{"ts":"2026-01-02T00:00:00+00:00","kind":"run","wall_s":10}' \
  '{"ts":"2026-01-03T00:00:00+00:00","kind":"run","wall_s":20}' \
  '{"ts":"2026-01-03T00:00:00+00:00","kind":"run","wall_s":60}' \
  '{"ts":"2026-01-04T00:00:00+00:00","kind":"skip","reason":"docs-only"}' \
  '{"ts":"2026-01-05T00:00:00+00:00","kind":"catch"}' >"$WORK/fixture.jsonl"
flip summary --log "$WORK/fixture.jsonl" --since 2026-01-01 || true
report "$([[ "$(cat "$OUT")" == "runs=3 skips=1 median_wall_s=20 catches=1" ]] && echo 1 || echo 0)" "summary counts and median" "$(cat "$OUT")"
flip summary --log "$WORK/none.jsonl" || true
report "$([[ "$(cat "$OUT")" == "runs=0 skips=0 median_wall_s=0 catches=0" ]] && echo 1 || echo 0)" "summary of a missing log" "$(cat "$OUT")"

report "$([[ "$(grep -c '"kind": "run"' "$LOG")" == 1 && "$(grep -c '"kind": "catch"' "$LOG")" == 1 && "$(grep -c '"kind": "skip"' "$LOG")" == 1 ]] && echo 1 || echo 0)" "log holds one run, catch and skip" "$(cat "$LOG")"

# shellcheck disable=SC2154 # pass and fail come from hook-expect.sh
printf '\n--- %d pass, %d fail ---\n' "$pass" "$fail"
# shellcheck disable=SC2154
[[ "$fail" -eq 0 ]]
