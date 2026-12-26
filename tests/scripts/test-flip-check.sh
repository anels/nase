#!/usr/bin/env bash
# Tests for .claude/scripts/flip-check.py: a test "flips" when it fails with the product
# files at base and passes on the working tree.
set -euo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
FLIP="$ROOT/.claude/scripts/flip-check.py"

# shellcheck source=tests/lib/hook-expect.sh
source "$ROOT/tests/lib/hook-expect.sh"
# shellcheck source=tests/lib/platform.sh
source "$ROOT/tests/lib/platform.sh"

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

cat >"$WORK/denied.py" <<PY
import os
import runpy
import sys


def denied(*_):
    raise PermissionError(1, "Operation not permitted")


os.killpg = denied
sys.argv = sys.argv[1:]
runpy.run_path("$FLIP", run_name="__main__")
PY
flip_denied() { TMPDIR="$WORK/tmp" python3 "$WORK/denied.py" "$FLIP" "$@" >"$OUT" 2>"$WORK/err"; }
rc=0
flip_denied confirm --repo "$REPO" --before "$BASE" --after "$AFTER" --test test_calc.py -- python3 -B -c 'pass' || rc=$?
report "$([[ "$rc" == 1 ]] && echo 1 || echo 0)" "a finished group that cannot be signalled is no error" \
  "rc=$rc want 1: $(head -c 400 "$WORK/err")"

expect "neither side gets the git directory" 1 '.head_rc != 0 and .flipped == false' \
  run --repo "$REPO" --base "$BASE" --test test_calc.py -- test -e .git
g worktree add -q "$WORK/linked" HEAD
expect "a linked worktree index is not reachable" 1 '.head_rc != 0' \
  run --repo "$WORK/linked" --base "$BASE" --test test_calc.py -- test -e .git

# nativestrict: without it Git Bash copies the file, and the Windows link case is never run.
if MSYS=winsymlinks:nativestrict make_symlink "$REPO/calc.py" "$REPO/abs_link.py"; then
  printf 'import os\nassert os.path.realpath("abs_link.py") == os.path.realpath("calc.py"), "link escapes"\nfrom abs_link import double\nassert double(2) == 4\n' >"$REPO/test_link.py"
  expect "absolute links into the repo point into the copy" 0 '.flipped and (.base_tail | contains("link escapes") | not)' \
    run --repo "$REPO" --base "$BASE" --test test_link.py --keep abs_link.py -- python3 -B test_link.py
fi

FLIP_CHECK_TIMEOUT_S=soon expect "bad timeout value is an error" 2 '' \
  run --repo "$REPO" --base "$BASE" --test test_calc.py -- true

expect "skip logs an allowed reason" 0 '' skip --repo "$REPO" --reason "not-runnable: needs credentials" --log "$LOG"
expect "skip rejects an unknown reason" 2 '' skip --repo "$REPO" --reason "too slow" --log "$LOG"

SECONDS=0
FLIP_CHECK_TIMEOUT_S=2 expect "timeout kills the command" 1 '.timed_out and .flipped == false' \
  run --repo "$REPO" --base "$BASE" --test test_calc.py -- python3 -c 'import subprocess, sys; subprocess.run([sys.executable, "-c", "import time; time.sleep(30)"])'
report "$((SECONDS < 20 ? 1 : 0))" "timeout returns promptly" "${SECONDS}s"

# --- base content is what a checkout of base would give ---
REPO="$WORK/shapes"
mkdir -p "$REPO/dir_then_file"
git -C "$REPO" init -q
printf '*.dat text eol=crlf\n' >"$REPO/.gitattributes"
printf 'one\r\n' >"$REPO/x.dat"
printf 'same\n' >"$REPO/Case.txt"
printf 'a\n' >"$REPO/dir_then_file/a.txt"
printf 'b\n' >"$REPO/file_then_dir"
printf 'v = 1\n' >"$REPO/calc.py"
g add -A
g commit -qm "chore(fixture): base"
BASE=$(g rev-parse HEAD)

printf 'two\r\n' >"$REPO/x.dat"
printf 'assert open("x.dat", "rb").read().endswith(b"\\r\\n")\n' >"$REPO/test_eol.py"
expect "base files get checkout line endings" 1 '.base_rc == 0 and .head_rc == 0' \
  run --repo "$REPO" --base "$BASE" --test test_eol.py -- python3 -B test_eol.py

g mv Case.txt moved.txt
g mv moved.txt case.txt
printf 'import os\nassert os.path.exists("case.txt") or os.path.exists("Case.txt")\n' >"$REPO/test_case.py"
expect "a case-only rename keeps the base file" 1 '.base_rc == 0 and .head_rc == 0' \
  run --repo "$REPO" --base "$BASE" --test test_case.py -- python3 -B test_case.py

rm -r "$REPO/dir_then_file" "$REPO/file_then_dir"
mkdir "$REPO/file_then_dir"
printf 'a\n' >"$REPO/dir_then_file"
printf 'b\n' >"$REPO/file_then_dir/b.txt"
printf 'import os\nassert not (os.path.isfile("dir_then_file/a.txt") and os.path.isfile("file_then_dir")), "at base"\n' >"$REPO/test_shape.py"
expect "a folder and a file that swap places are put back" 0 '.flipped and (.base_tail | contains("at base"))' \
  run --repo "$REPO" --base "$BASE" --test test_shape.py -- python3 -B test_shape.py

printf 'ro\n' >"$REPO/readonly.txt"
python3 -c 'import os, sys; os.chmod(sys.argv[1], 0o444)' "$REPO/readonly.txt"
expect "a read-only file does not stop the run" 1 '.base_rc == 0' \
  run --repo "$REPO" --base "$BASE" --test test_eol.py -- python3 -B test_eol.py

# The module and fixture are new, so a stash that leaves them out must not read as a catch.
printf 'def f():\n    return 1\n' >"$REPO/newmod.py"
printf 'ok\n' >"$REPO/fixture.txt"
printf 'import newmod\nassert open("fixture.txt").read() == "ok\\n" and newmod.f()\n' >"$REPO/test_new.py"
expect "confirm: a kept fixture missing at before is not a catch" 1 '.confirmed == false and .before_rc == 0' \
  confirm --repo "$REPO" --before "$BASE" --after "$BASE" --test test_new.py --keep fixture.txt --keep newmod.py -- python3 -B test_new.py

# A link that base tracks is written into the copy after the copied links were redirected.
if MSYS=winsymlinks:nativestrict make_symlink "$REPO/calc.py" "$REPO/tracked_link"; then
  g -c core.symlinks=true add tracked_link
  g commit -qm "chore(fixture): link" -- tracked_link
  LINKED=$(g rev-parse HEAD)
  rm "$REPO/tracked_link"
  printf 'plain\n' >"$REPO/tracked_link"
  printf 'import os\nassert os.path.islink("tracked_link")\nassert os.path.realpath("tracked_link") == os.path.realpath("calc.py"), "link escapes"\n' >"$REPO/test_tracked.py"
  expect "a link restored from base points into the copy" 1 '.base_rc == 0 and .head_rc != 0' \
    run --repo "$REPO" --base "$LINKED" --test test_tracked.py -- python3 -B test_tracked.py

  # Where case is ignored, "a_link" is written through the link "A_link" unless that is refused.
  printf 'untouched\n' >"$WORK/outside.txt"
  target=$(printf '%s' "$(cd "$WORK" && { pwd -W 2>/dev/null || pwd; })/outside.txt" | g hash-object -w --stdin)
  content=$(printf 'overwritten\n' | g hash-object -w --stdin)
  COLLIDE=$(printf '120000 blob %s\tA_link\n100644 blob %s\ta_link\n' "$target" "$content" | g mktree)
  flip run --repo "$REPO" --base "$COLLIDE" --test test_eol.py -- python3 -B test_eol.py || true
  report "$([[ "$(cat "$WORK/outside.txt")" == untouched ]] && echo 1 || echo 0)" "base files are never written through a link" "$(cat "$WORK/outside.txt")"
fi

if [[ "$OSTYPE" == msys* || "$OSTYPE" == cygwin* ]]; then
  printf '@exit /b 0\r\n' >"$WORK/onlycmd.cmd"
  PATH="$WORK:$PATH" expect "a .cmd program on PATH starts" 1 '.base_rc == 0 and .head_rc == 0' \
    run --repo "$REPO" --base "$BASE" --test test_eol.py -- onlycmd
fi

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
