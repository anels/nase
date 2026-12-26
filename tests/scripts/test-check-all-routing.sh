#!/usr/bin/env bash
# Regression test for the `--changed` path routing in tests/check-all.sh.
#
# check-all.sh is sourced for its functions only (NASE_CHECK_ALL_SOURCE_ONLY). Every
# runner is replaced with a recorder, so each case asserts which gates a given set of
# changed files selects without running any of them.

set -euo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT"

NASE_CHECK_ALL_SOURCE_ONLY=1
export NASE_CHECK_ALL_SOURCE_ONLY
set --
# shellcheck source=../check-all.sh
source "$ROOT/tests/check-all.sh"

# check-all.sh owns a `failures` array; reset it to the counter assert.sh expects.
failures=0
source "$ROOT/tests/lib/assert.sh"

CHANGED=""
RAN=()
collect_changed_files() { printf '%s\n' "$CHANGED"; }
section() { :; }
run_gate() { RAN+=("gate:$1"); }
record() { RAN+=("$1"); }
run_regression_tests() { local s; for s in "$@"; do record "$s-tests"; done; }
run_skill_bash_blocks() { record skill-bash-blocks; }
run_skill_overlap() { record skill-overlap; }
run_shared_doc_bash_blocks() { record doc-bash-blocks; }
run_kb_domain_map_contract() { record kb-domain-map; }
run_evals() { record evals; }

route() {
  CHANGED="$1"
  RAN=()
  run_changed_extras >/dev/null
}

# Exact match. A prefix match let `gate:shellcheck` pass for any `gate:shellcheck-*` label
# and let `script-tests` pass for `script-tests-extra`.
ran() {
  local want="$1" item
  for item in "${RAN[@]+"${RAN[@]}"}"; do
    [[ "$item" == "$want" ]] && return 0
  done
  return 1
}

# Only for labels that carry a count suffix, like `gate:shellcheck 1 changed shell file(s)`.
ran_prefix() {
  local want="$1" item
  for item in "${RAN[@]+"${RAN[@]}"}"; do
    [[ "$item" == "$want"* ]] && return 0
  done
  return 1
}

expect_runs() {
  local name="$1" changed="$2" want="$3"
  route "$changed"
  if ran "$want"; then pass "$name"; else fail "$name (ran: ${RAN[*]+"${RAN[*]}"})"; fi
}

expect_runs_prefix() {
  local name="$1" changed="$2" want="$3"
  route "$changed"
  if ran_prefix "$want"; then pass "$name"; else fail "$name (ran: ${RAN[*]+"${RAN[*]}"})"; fi
}

expect_skips() {
  local name="$1" changed="$2" unwanted="$3"
  route "$changed"
  if ran "$unwanted"; then fail "$name (ran: ${RAN[*]})"; else pass "$name"; fi
}

expect_skips_prefix() {
  local name="$1" changed="$2" unwanted="$3"
  route "$changed"
  if ran_prefix "$unwanted"; then fail "$name (ran: ${RAN[*]})"; else pass "$name"; fi
}

# Read by run_shellcheck_changed, which lives in the sourced check-all.sh.
# shellcheck disable=SC2034
SHELLCHECK_BIN=/bin/true
# shellcheck disable=SC2034
SHELLCHECK_SKIP=""

expect_runs_prefix "a changed shell file is shellchecked" "tests/check-boundary-terms.sh" "gate:shellcheck 1 changed shell file(s)"
expect_runs_prefix "a changed hook is shellchecked" ".claude/hooks/session-start.sh" "gate:shellcheck 1 changed shell file(s)"
expect_skips_prefix "a non-shell change is not shellchecked" "README.md" "gate:shellcheck"
expect_skips_prefix "a deleted shell file is not shellchecked" "tests/scripts/test-does-not-exist.sh" "gate:shellcheck"

expect_runs "command-only edit triggers script tests" ".claude/commands/nase/design.md" "script-tests"
expect_runs "shared-doc-only edit triggers script tests" ".claude/docs/plain-writing-guard.md" "script-tests"
expect_runs "roles.yaml edit triggers script tests" ".claude/roles.yaml" "script-tests"
expect_runs "workflow edit triggers script tests" ".github/workflows/validate.yml" "script-tests"
expect_runs "a gate script edit triggers script tests" "tests/check-shared-doc-refs.sh" "script-tests"
expect_runs "settings.json edit triggers hook tests" ".claude/settings.json" "hook-tests"
expect_runs "a hook library edit triggers hook tests" ".claude/lib/python-floor.sh" "hook-tests"
expect_runs "a test helper edit triggers hook tests" "tests/lib/assert.sh" "hook-tests"
expect_runs "a test helper edit triggers script tests" "tests/lib/assert.sh" "script-tests"
expect_runs "a bats suite edit triggers script tests" "tests/bats/test-lib.bats" "script-tests"
expect_runs "a guard corpus row triggers hook tests" "tests/fixtures/guard-corpus.tsv" "hook-tests"
expect_runs "a guard mutation triggers hook tests" "tests/fixtures/guard-mutations.tsv" "hook-tests"
expect_runs "the shell scanner triggers hook tests" ".claude/scripts/shell_scan.py" "hook-tests"
expect_runs "the shell reader triggers hook tests" ".claude/scripts/shell_text.py" "hook-tests"
expect_runs "the PowerShell parser triggers hook tests" ".claude/scripts/powershell_argv.ps1" "hook-tests"
expect_runs "the CLI guard entry point triggers hook tests" ".claude/scripts/external-write-action.py" "hook-tests"
expect_runs "the CLI guard code triggers hook tests" ".claude/scripts/external_write/guard.py" "hook-tests"
expect_skips "another script does not trigger hook tests" ".claude/scripts/pr-github-helper.py" "hook-tests"
expect_runs "check-all.sh edit still triggers script tests" "tests/check-all.sh" "script-tests"
expect_runs "script edit still triggers script tests" ".claude/scripts/pr-github-helper.py" "script-tests"

expect_runs "a command edit triggers the subagent dispatch check" ".claude/commands/nase/design.md" "gate:check-subagent-dispatch.sh"
expect_runs "a shared-doc edit triggers the subagent dispatch check" ".claude/docs/plain-writing-guard.md" "gate:check-subagent-dispatch.sh"
expect_runs "editing the dispatch check triggers it" "tests/check-subagent-dispatch.sh" "gate:check-subagent-dispatch.sh"
expect_skips "an unrelated edit does not trigger the dispatch check" "LICENSE" "gate:check-subagent-dispatch.sh"

expect_runs "editing the skill scanner scans the shipped commands" ".claude/scripts/skill-audit-scan.py" "skill-overlap"

expect_skips "settings.local.json does not trigger hook tests" ".claude/settings.local.json" "hook-tests"
expect_skips "an unrelated top-level file triggers no script tests" "LICENSE" "script-tests"

# --- tier coverage: every tests/check-*.sh gate runs in --fast and --full ---
# A gate script that no tier calls is dead weight that reads as coverage (check-subagent-dispatch.sh
# sat unwired for exactly this reason). Re-source check-all.sh in a subshell so the recorder
# overrides above do not leak, replace run_gate with a recorder that prints the gate label,
# and stub the two runners that would otherwise start test files or lychee.
tier_gates() {
  local tier="$1"
  (
    NASE_CHECK_ALL_SOURCE_ONLY=1
    set --
    # shellcheck source=../check-all.sh
    source "$ROOT/tests/check-all.sh"
    section() { :; }
    run_gate() { printf '%s\n' "$1"; }
    run_test_files() { (( $# == 0 )) || printf 'test:%s\n' "$@"; }
    run_lychee() { :; }
    "run_$tier"
  )
}

# check-local-sensitive-artifacts.sh scans git-ignored local debug artifacts under
# workspace/, which does not exist in CI or a fresh checkout, so it is full-tier only.
FAST_EXEMPT=" check-local-sensitive-artifacts.sh "
# These read live workspace/ data, which CI does not have. /nase:validate (or a
# hand run) owns them, so the repo gate schedules them in neither tier.
GATE_EXEMPT=" check-effort-pointer-integrity.sh check-workspace-data.sh "

for tier in fast full; do
  gates=$(tier_gates "$tier")
  if [[ "$tier" == full ]]; then
    want_tests=(tests/hooks/test-*.sh tests/scripts/test-*.sh)
  else
    want_tests=("${FAST_SCRIPT_TESTS[@]}")
  fi
  not_run=()
  for want_test in "${want_tests[@]}"; do
    [[ $'\n'"$gates"$'\n' == *$'\n'"test:$want_test"$'\n'* ]] || not_run+=("$want_test")
  done
  if (( ${#want_tests[@]} > 0 && ${#not_run[@]} == 0 )); then
    pass "$tier tier runs its ${#want_tests[@]} test files"
  else
    fail "$tier tier does not run: ${not_run[*]+"${not_run[*]}"}"
  fi
  if grep -qx 'skill-audit-scan.py' <<< "$gates"; then
    pass "$tier tier scans the shipped commands"
  else
    fail "$tier tier scans the shipped commands"
  fi
  for gate_file in "$ROOT"/tests/check-*.sh; do
    gate=$(basename "$gate_file")
    [[ "$gate" == "check-all.sh" ]] && continue
    if [[ "$GATE_EXEMPT" == *" $gate "* ]]; then
      continue
    fi
    if [[ "$tier" == fast && "$FAST_EXEMPT" == *" $gate "* ]]; then
      continue
    fi
    if grep -qxF "$gate" <<< "$gates"; then
      pass "$gate runs in --$tier"
    else
      fail "$gate does not run in --$tier"
    fi
  done
done

# --- default test width: Windows is capped at 8, other platforms double the core count ---
# width <uname -s> <core count> [NASE_TEST_JOBS] - TEST_JOBS as check-all.sh computes it.
width() {
  (
    export FAKE_UNAME="$1" FAKE_NPROC="$2" NASE_TEST_JOBS="${3:-}"
    uname() { printf '%s\n' "$FAKE_UNAME"; }
    nproc() { printf '%s\n' "$FAKE_NPROC"; }
    NASE_CHECK_ALL_SOURCE_ONLY=1
    set --
    # shellcheck source=../check-all.sh
    source "$ROOT/tests/check-all.sh"
    printf '%s\n' "$TEST_JOBS${NASE_TEST_JOBS:+ exported $NASE_TEST_JOBS}"
  )
}
expect_width() {
  local name="$1" want="$2" got
  shift 2
  got=$(width "$@")
  if [[ "$got" == "$want" ]]; then pass "$name"; else fail "$name (got: $got)"; fi
}
expect_width "Windows caps the default width at 8" 8 MINGW64_NT-10.0 16
expect_width "Windows below the cap uses the core count" 4 MINGW64_NT-10.0 4
expect_width "NASE_TEST_JOBS overrides the Windows cap" "16 exported 16" MINGW64_NT-10.0 16 16
expect_width "a zero override is exported as 1" "1 exported 1" Linux 16 0
expect_width "a non-numeric override is exported as 1" "1 exported 1" Linux 16 abc
expect_width "other platforms double the core count" 32 Linux 16

# --- scheduler: a free slot is filled while an earlier file is still running ---
# At width 2, A waits for a marker that only C creates, so C has to start while A holds
# its slot. B exits at once and frees the other one.
sched_dir="$(mktemp -d)"
trap 'rm -rf "$sched_dir"' EXIT
cat >"$sched_dir/test-a.sh" <<EOF
deadline=\$((SECONDS + 30))
while (( SECONDS < deadline )); do
  [[ -f "$sched_dir/marker" ]] && exit 0
  sleep 0.2
done
echo "marker never appeared" >&2
exit 1
EOF
: >"$sched_dir/test-b.sh"
printf ': >"%s/marker"\n' "$sched_dir" >"$sched_dir/test-c.sh"
sched_out=$(
  # shellcheck disable=SC2034 # read by run_test_files in the sourced check-all.sh
  TEST_JOBS=2
  run_test_files "$sched_dir/test-a.sh" "$sched_dir/test-b.sh" "$sched_dir/test-c.sh" 2>&1
)
# A file that starts its own workers needs the width to stay within the core count.
printf 'echo "child width ${NASE_TEST_JOBS:-unset}"\n' >"$sched_dir/test-width.sh"
width_out=$(
  unset NASE_TEST_JOBS
  # shellcheck disable=SC2034 # read by run_test_files in the sourced check-all.sh
  TEST_JOBS=2
  run_test_files "$sched_dir/test-width.sh" 2>&1
)
if grep -qxF 'child width 2' <<<"$width_out"; then
  pass "each test file sees the pool width"
else
  fail "a test file does not see the pool width (got: $width_out)"
fi
sched_results=$(grep -oE '^\[(pass|fail)\] test-[abc]\.sh' <<<"$sched_out" || true)
if [[ "$sched_results" == $'[pass] test-a.sh\n[pass] test-b.sh\n[pass] test-c.sh' ]]; then
  pass "a free slot starts the next file, and results replay in input order"
else
  fail "a free slot starts the next file, and results replay in input order (got: $sched_out)"
fi

# --- one pool: the slow-first list names real files ---
missing_slow=()
for slow in "${SLOW_TESTS_FIRST[@]}"; do
  [[ -f "$slow" ]] || missing_slow+=("$slow")
done
if (( ${#missing_slow[@]} == 0 )); then
  pass "every SLOW_TESTS_FIRST path exists"
else
  fail "SLOW_TESTS_FIRST names missing files: ${missing_slow[*]}"
fi

# --- hook wiring: covered by tests/scripts/test-hook-catalog.sh ---

if [[ "$failures" -ne 0 ]]; then
  printf '\n%d failure(s)\n' "$failures" >&2
  exit 1
fi
printf '\nAll check-all routing tests passed.\n'
