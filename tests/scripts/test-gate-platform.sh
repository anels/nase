#!/usr/bin/env bash
# Regression test for platform cell detection and known-failure handling in tests/check-all.sh.
#
# The gate is sourced once, in a subshell, because its `failures` array has the same name as
# the counter of tests/lib/assert.sh. Each probe runs in its own subshell of that one.

# The variables belong to the sourced gate, which shellcheck does not follow.
# shellcheck disable=SC2034,SC2154
set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT" || exit 1

failures=0
source "$ROOT/tests/lib/assert.sh"

scratch=$(mktemp -d "${TMPDIR:-/tmp}/nase-gate-platform-XXXXXXXX") || exit 1
trap 'rm -rf "$scratch"' EXIT

assert_equals() {
  local name="$1" want="$2" got="$3"
  if [[ "$got" == "$want" ]]; then pass "$name"; else fail "$name (wanted: $want; got: $got)"; fi
}

assert_line() {
  local name="$1" text="$2" pattern="$3"
  if [[ "$text" == *"$pattern"* ]]; then pass "$name"; else fail "$name (wanted: $pattern; got: $text)"; fi
}

refute_line() {
  local name="$1" text="$2" pattern="$3"
  if [[ "$text" != *"$pattern"* ]]; then pass "$name"; else fail "$name (unwanted: $pattern; got: $text)"; fi
}

platform_of() {
  # Not named fstype: the local of that name in gate_platform would hide it from df.
  local kernel_name="$1" release="$2" stub_type="$3"
  uname() { case "$1" in -s) printf '%s\n' "$kernel_name" ;; -r) printf '%s\n' "$release" ;; esac; }
  df() { printf 'Type\n%s\n' "$stub_type"; }
  gate_platform
}

lookup() {
  KNOWN_FAILURES_FILE="$1"
  if known_failure "$2"; then printf '0\n'; else printf '1\n'; fi
}

run_lost_result() {
  set +e
  TEST_JOBS=2
  KNOWN_FAILURES_FILE="$1"
  NASE_KNOWN_FAILURES=run
  # run_test_files calls this, so its local run_dir is visible here.
  wait() { builtin wait; rm -f "$run_dir"/*.rc; }
  run_test_files "$stub_fail"
  printf 'counts failed=%s\n' "$failed"
}

run_timed_out() {
  set +e
  TEST_JOBS="$1"
  KNOWN_FAILURES_FILE="$2"
  NASE_KNOWN_FAILURES=run
  run_with_timeout() { return 124; }
  run_test_files "$stub_fail"
  printf 'counts failed=%s\n' "$failed"
}

run_stubs() {
  local jobs="$1" list="$2" mode="$3" started=no
  set +e
  rm -f "$scratch/ran-fail" "$scratch/ran-pass"
  TEST_JOBS="$jobs"
  KNOWN_FAILURES_FILE="$list"
  if [[ -n "$mode" ]]; then NASE_KNOWN_FAILURES="$mode"; else unset NASE_KNOWN_FAILURES; fi
  run_test_files "$stub_fail" "$stub_pass"
  print_summary
  printf 'counts failed=%s known_run=%s known_skipped=%s\n' "$failed" "$known_run" "$known_skipped"
  if [[ -e "$scratch/ran-fail" || -e "$scratch/ran-pass" ]]; then started=yes; fi
  printf 'started=%s\n' "$started"
}

printf '# comment\ntests/scripts/test-listed.sh\n' >"$scratch/lookup.txt"
stub_fail="$scratch/test-stub-fail.sh"
stub_pass="$scratch/test-stub-pass.sh"
printf 'touch "%s"\nprintf "stub-fail-output\\n"\nexit 1\n' "$scratch/ran-fail" >"$stub_fail"
printf 'touch "%s"\nexit 0\n' "$scratch/ran-pass" >"$stub_pass"
printf '%s\n%s\n' "$stub_fail" "$stub_pass" >"$scratch/both.txt"
printf '%s\n' "$stub_fail" >"$scratch/fail-only.txt"

probe() {
  local name="$1"
  shift
  ("$@") >"$scratch/$name.out" 2>&1
}

(
  NASE_CHECK_ALL_SOURCE_ONLY=1
  # shellcheck source=../check-all.sh
  source "$ROOT/tests/check-all.sh"
  probe mingw platform_of MINGW64_NT-10.0-26100 3.5.4.x86_64 ntfs
  probe wsl-9p platform_of Linux 6.6.87.2-microsoft-standard-WSL2 9p
  probe wsl-drvfs platform_of Linux 4.4.0-19041-Microsoft drvfs
  probe wsl-ext4 platform_of Linux 6.6.87.2-microsoft-standard-WSL2 ext4
  probe linux platform_of Linux 6.8.0-52-generic 9p
  probe listed lookup "$scratch/lookup.txt" "$ROOT/tests/scripts/test-listed.sh"
  probe unlisted lookup "$scratch/lookup.txt" tests/scripts/test-unlisted.sh
  probe no-list lookup "$scratch/no-such-list.txt" tests/scripts/test-listed.sh
  probe rc-1 known_failure_outcome 1
  probe rc-124 known_failure_outcome 124
  probe rc-137 known_failure_outcome 137
  probe rc-0 known_failure_outcome 0
  probe lost-listed run_lost_result "$scratch/fail-only.txt"
  probe lost-unlisted run_lost_result "$scratch/no-such-list.txt"
  for jobs in 1 2; do
    probe "both-$jobs" run_stubs "$jobs" "$scratch/both.txt" run
    probe "fail-only-$jobs" run_stubs "$jobs" "$scratch/fail-only.txt" run
    probe "skip-$jobs" run_stubs "$jobs" "$scratch/both.txt" ""
    probe "timeout-$jobs" run_timed_out "$jobs" "$scratch/fail-only.txt"
  done
)

# env -u keeps a value from an outer CI gate from leaking into these runs.
run_gate_script() {
  local name="$1"
  shift
  env -u NASE_CHECK_ALL_SOURCE_ONLY -u NASE_KNOWN_FAILURES -u NASE_GATE_EXPECT_PLATFORM "$@" \
    >"$scratch/$name.out" 2>&1
  printf '%s\n' "$?" >"$scratch/$name.rc"
}

run_gate_script mismatch-list NASE_GATE_EXPECT_PLATFORM=no-such-cell bash tests/check-all.sh --list &
run_gate_script mismatch-evals NASE_GATE_EXPECT_PLATFORM=no-such-cell bash tests/check-all.sh --evals &
run_gate_script bad-mode NASE_KNOWN_FAILURES=maybe bash tests/check-all.sh --list &
run_gate_script list bash tests/check-all.sh --list &
wait

out_of() { cat "$scratch/$1.out" 2>/dev/null; }
rc_of() { cat "$scratch/$1.rc" 2>/dev/null; }

assert_equals "MINGW64_NT is windows" windows "$(out_of mingw)"
assert_equals "a microsoft kernel on 9p is wsl-drvfs" wsl-drvfs "$(out_of wsl-9p)"
assert_equals "a microsoft kernel on drvfs is wsl-drvfs" wsl-drvfs "$(out_of wsl-drvfs)"
assert_equals "a microsoft kernel on ext4 is posix" posix "$(out_of wsl-ext4)"
assert_equals "a plain Linux kernel is posix" posix "$(out_of linux)"

assert_equals "a listed path is a known failure" 0 "$(out_of listed)"
assert_equals "an unlisted path is not a known failure" 1 "$(out_of unlisted)"
assert_equals "a missing list file means no entry" 1 "$(out_of no-list)"

assert_equals "exit 1 is an expected failure" expected-fail "$(out_of rc-1)"
assert_equals "a timeout is not an expected failure" unfinished "$(out_of rc-124)"
assert_equals "a killed file is not an expected failure" unfinished "$(out_of rc-137)"
assert_equals "exit 0 is an unexpected pass" xpass "$(out_of rc-0)"

for list in listed unlisted; do
  out=$(out_of "lost-$list")
  assert_line "a lost result is named ($list)" "$out" "[lost] $(basename "$stub_fail") left no result"
  assert_line "a lost result fails the gate ($list)" "$out" "counts failed=1"
done

for jobs in 1 2; do
  assert_line "jobs=$jobs run: a listed file that times out fails the gate" "$(out_of "timeout-$jobs")" \
    "counts failed=1"

  out=$(out_of "both-$jobs")
  assert_line "jobs=$jobs run: a listed failing file is reported as expected" "$out" \
    "[known-failure] $stub_fail failed as listed (exit 1, "
  assert_line "jobs=$jobs run: a listed passing file is an unexpected pass" "$out" \
    "[xpass] $stub_pass passed: remove it from $scratch/both.txt"
  assert_line "jobs=$jobs run: only the unexpected pass counts as failed" "$out" \
    "counts failed=1 known_run=2 known_skipped=0"
  assert_line "jobs=$jobs run: print_summary reports the listed files" "$out" \
    "[known-failure] 2 listed file(s) run, 1 unexpected pass(es) ($scratch/both.txt)."
  assert_line "jobs=$jobs run: the listed files are started" "$out" "started=yes"

  out=$(out_of "fail-only-$jobs")
  assert_line "jobs=$jobs run: an expected failure does not fail the gate" "$out" \
    "counts failed=0 known_run=1 known_skipped=0"
  assert_line "jobs=$jobs run: the output of a listed file is shown" "$out" "stub-fail-output"

  out=$(out_of "skip-$jobs")
  assert_line "jobs=$jobs skip: both listed files are counted as skipped" "$out" \
    "counts failed=0 known_run=0 known_skipped=2"
  assert_line "jobs=$jobs skip: print_summary reports the skipped files" "$out" \
    "[warn] 2 test file(s) skipped as known failures ($scratch/both.txt)."
  assert_line "jobs=$jobs skip: no listed file is started" "$out" "started=no"
done

assert_equals "a platform mismatch exits 2" 2 "$(rc_of mismatch-list)"
assert_line "a platform mismatch names the expected cell" "$(out_of mismatch-list)" \
  "[platform] expected no-such-cell, got "

assert_equals "a platform mismatch exits 2 in a test-running mode" 2 "$(rc_of mismatch-evals)"
assert_line "the test-running mode reports the mismatch" "$(out_of mismatch-evals)" \
  "[platform] expected no-such-cell, got "
refute_line "a platform mismatch stops before any gate runs" "$(out_of mismatch-evals)" "[gate]"

assert_equals "an unknown NASE_KNOWN_FAILURES value exits 2" 2 "$(rc_of bad-mode)"

assert_equals "--list exits 0" 0 "$(rc_of list)"
assert_line "the first output line names the platform" "$(head -n 1 "$scratch/list.out")" "[platform] "

if [[ "$failures" -ne 0 ]]; then
  printf '\n%d failure(s)\n' "$failures" >&2
  exit 1
fi
printf '\nAll gate-platform tests passed.\n'
