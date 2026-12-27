#!/usr/bin/env bash
# Regression test: a test file killed by the timeout wrapper is labelled `[timeout]` in
# both the serial and the parallel replay, for both exit codes the wrapper can return.
#
# check-all.sh is sourced for its functions only (NASE_CHECK_ALL_SOURCE_ONLY). The wrapper
# is replaced so a stub test file "times out" at once, without a real wait.

set -euo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT"

NASE_CHECK_ALL_SOURCE_ONLY=1
export NASE_CHECK_ALL_SOURCE_ONLY
set --
# shellcheck source=../check-all.sh
source "$ROOT/tests/check-all.sh"

failures=0
source "$ROOT/tests/lib/assert.sh"

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/check-all-timeout-label.XXXXXX")
trap 'rm -rf "$TMPROOT"' EXIT

# POSIX Python always has SIGALRM, so any other mode there means the probe broke.
if python3 -c 'import signal, sys; sys.exit(0 if hasattr(signal, "SIGALRM") else 1)'; then
  assert_cmd "the timeout probe picks the alarm carrier where SIGALRM exists" test "$TIMEOUT_MODE" = alarm
fi

# Runs a serial run under a Ctrl-C to the whole foreground group; exits 0 only when the run stopped.
serial_ctrl_c_stops_run() {
  python3 - "$ROOT" "$TMPROOT" <<'PY'
import os
import signal
import subprocess
import sys
import time

root, tmp = sys.argv[1:]
# No `touch` here: bash ignores a Ctrl-C that lands while a command it waits for exits normally.
runner = f"""cd "{root}"
set --
export NASE_CHECK_ALL_SOURCE_ONLY=1
source tests/check-all.sh
run_with_timeout 30 bash -c ': >"{tmp}/started"; exec sleep 30'
touch "{tmp}/continued"
"""
# The check-all pool runs this test as a background job with SIGINT ignored, and the
# runner would inherit that; a real serial run has the terminal default.
signal.signal(signal.SIGINT, signal.SIG_DFL)
runner_proc = subprocess.Popen(["bash", "-c", runner], start_new_session=True)
for _ in range(100):
    if os.path.exists(f"{tmp}/started"):
        break
    time.sleep(0.1)
else:
    runner_proc.kill()
    sys.exit("the inner run never started")
os.killpg(runner_proc.pid, signal.SIGINT)
runner_proc.wait(timeout=10)
sys.exit(1 if os.path.exists(f"{tmp}/continued") else 0)
PY
}

# shellcheck disable=SC2218 # the real run_with_timeout comes from check-all.sh; the stub below replaces it later
if [[ "$TIMEOUT_MODE" == alarm ]]; then
  # Not exec: the blocked sleep is a grandchild, as in a real hung test.
  printf 'sleep 7\n' >"$TMPROOT/hang.sh"
  rc=0
  run_with_timeout 1 bash "$TMPROOT/hang.sh" 2>"$TMPROOT/carrier.err" || rc=$?
  assert_cmd "alarm carrier exits 142 at the cap" test "$rc" = 142
  assert_contains "alarm carrier prints the process tree at the cap" "$TMPROOT/carrier.err" "[timeout] process tree at the cap"
  assert_contains "the process tree names the blocked grandchild" "$TMPROOT/carrier.err" "sleep 7"

  mkdir "$TMPROOT/bin"
  ln -s "$(command -v bash)" "$TMPROOT/bin/bash"
  ln -s "$(command -v sleep)" "$TMPROOT/bin/sleep"
  printf 'exec sleep 7\n' >"$TMPROOT/hang-exec.sh"
  rc=0
  PATH="$TMPROOT/bin" run_with_timeout 1 bash "$TMPROOT/hang-exec.sh" 2>"$TMPROOT/no-ps.err" || rc=$?
  assert_cmd "alarm carrier still kills at the cap when ps is missing" test "$rc" = 142
  assert_contains "alarm carrier says the tree is unavailable" "$TMPROOT/no-ps.err" "[timeout] process tree unavailable"

  rc=0
  run_with_timeout 5 bash -c 'exit 3' || rc=$?
  assert_cmd "alarm carrier passes an ordinary exit code through" test "$rc" = 3

  assert_cmd "Ctrl-C stops a serial run instead of moving to the next test" serial_ctrl_c_stops_run
fi

record_gate_result() { :; }
STUB_RC=0
run_with_timeout() { return "$STUB_RC"; }

# shellcheck disable=SC2034 # read by run_test_files in the sourced check-all.sh
TEST_TIMEOUT_SECONDS=7
stub_a="$TMPROOT/test-a.sh"
stub_b="$TMPROOT/test-b.sh"
: >"$stub_a"
: >"$stub_b"

# Echoes the stderr of one replay. Stdout is dropped: the `[gate]` lines are not under test.
replay_stderr() {
  local jobs="$1" rc="$2"
  STUB_RC="$rc"
  # shellcheck disable=SC2034 # read by run_test_files in the sourced check-all.sh
  TEST_JOBS="$jobs"
  # shellcheck disable=SC2034 # same
  ran_test_files=()
  run_test_files "$stub_a" "$stub_b" >/dev/null 2>"$TMPROOT/replay.err"
  cat "$TMPROOT/replay.err"
}

for jobs in 1 2; do
  mode=serial
  [ "$jobs" -gt 1 ] && mode=parallel
  for rc in 124 142; do
    out=$(replay_stderr "$jobs" "$rc")
    assert_cmd "$mode replay labels exit $rc as a timeout, for every file" \
      test "$(printf '%s\n' "$out" | grep -c '^\[timeout\] test-[ab]\.sh exceeded 7s')" = "2"
  done
  out=$(replay_stderr "$jobs" 1)
  assert_cmd "$mode replay does not label an ordinary failure as a timeout" \
    test "$(printf '%s\n' "$out" | grep -c '^\[timeout\]')" = "0"
done

if [[ "$failures" -eq 0 ]]; then
  printf '\ncheck-all timeout label tests passed.\n'
  exit 0
fi

printf '\n%d check-all timeout label assertion(s) failed.\n' "$failures" >&2
exit 1
