#!/usr/bin/env bash
# Regression tests for .claude/scripts/workspace_lock.py

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
SCRIPT="$ROOT/.claude/scripts/workspace_lock.py"
TMPROOT=$(mktemp -d)
failures=0
source "$ROOT/tests/lib/assert.sh"
trap 'rm -rf "$TMPROOT"' EXIT

skips=0
skip() {
  printf 'SKIP  %s\n' "$1"
  skips=$((skips + 1))
}

# The strong lock needs fcntl and dir_fd. Where Python has neither (native Windows) the
# CLI cases run against the path-based lock, which is that platform's default (no
# environment switch is set here on purpose), and the cases that swap symlinks, FIFOs,
# and directory fds under the strong lock are skipped by name.
if python3 -c 'import fcntl' 2>/dev/null; then
  STRONG_LOCK=1
else
  STRONG_LOCK=0
  unset NASE_WEAK_LOCK
fi

contention_root="$TMPROOT/contention"
mkdir -p "$contention_root"
assert_cmd "concurrent holders on the default lock lose no update" \
  python3 -B "$ROOT/tests/lib/workspace_lock_contention.py" "$SCRIPT" "$contention_root"

stale_rename_is_not_retried() {
  python3 -B - "$SCRIPT" "$TMPROOT/stale-rename" <<'PY'
import importlib.util
import sys
from pathlib import Path

spec = importlib.util.spec_from_file_location("workspace_lock_stale_rename", sys.argv[1])
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)
locks = Path(sys.argv[2]) / module.LOCKS_NAME
lock = locks / module.LOCK_NAME
lock.mkdir(parents=True)
module.SHARING_RETRY_SECONDS = 0.5
calls = []


def refused(self, target):
    calls.append(self)
    raise PermissionError("sharing violation")


Path.rename = refused
assert module._weak_remove(locks, lock, "stale", None) is False
assert len(calls) == 1, f"a stale claim was attempted {len(calls)} times"
PY
}
assert_cmd "a stale lock that cannot be claimed is judged again, not retried" stale_rename_is_not_retried

recovery_case() {
  python3 -B - "$SCRIPT" "$TMPROOT/recovery-$1" "$1" <<'PY'
import importlib.util
import json
import os
import subprocess
import sys
import threading
import time
from pathlib import Path
from unittest import mock

script, root, case = sys.argv[1], Path(sys.argv[2]), sys.argv[3]
spec = importlib.util.spec_from_file_location("workspace_lock_recovery", script)
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)

DEAD_PID = 2147483644
HOLD_GUARD = """
import msvcrt, os, sys
descriptor = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT)
msvcrt.locking(descriptor, msvcrt.LK_NBLCK, 1)
print("held", flush=True)
sys.stdin.read()
"""


def stale_lock(base, pid=DEAD_PID):
    locks = base / module.LOCKS_NAME
    lock = locks / module.LOCK_NAME
    lock.mkdir(parents=True)
    (lock / module.OWNER_NAME).write_text(
        json.dumps({"pid": pid, "nonce": "d" * 32}), encoding="utf-8"
    )
    old = time.time() - 30
    os.utime(lock, (old, old))
    return locks, lock


def assert_untouched(locks, lock, owner):
    assert (lock / module.OWNER_NAME).read_text(encoding="utf-8") == owner
    assert not list(locks.glob(f"{module.LOCK_NAME}.*")), "a claim was left behind"


def second_holder():
    locks, lock = stale_lock(root)
    owner = (lock / module.OWNER_NAME).read_text(encoding="utf-8")
    guard = locks / module.GUARD_NAME
    holder = subprocess.Popen(
        [sys.executable, "-c", HOLD_GUARD, str(guard)],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        text=True,
    )
    try:
        assert holder.stdout.readline().strip() == "held"
        assert module._weak_recover_stale(locks, lock) is False, "recovered past the guard"
        assert_untouched(locks, lock, owner)
    finally:
        holder.kill()
        holder.wait(timeout=30)
    deadline = time.monotonic() + 10
    while not module._weak_recover_stale(locks, lock):
        assert time.monotonic() < deadline, "a dead guard holder blocks recovery"
        time.sleep(0.05)
    assert not lock.exists()
    assert guard.is_file(), "the guard file must stay"


def guard_exits():
    locks, lock = stale_lock(root)
    owner = (lock / module.OWNER_NAME).read_text(encoding="utf-8")
    with mock.patch.object(module, "_weak_remove", side_effect=module.LockError("boom")):
        try:
            module._weak_recover_stale(locks, lock)
        except module.LockError:
            pass
        else:
            raise AssertionError("expected the failed removal to surface")
    guard = locks / module.GUARD_NAME
    assert guard.is_file(), "recovery ran without the guard"
    guard.unlink()
    import _winapi

    outside = root / "outside"
    outside.mkdir()
    _winapi.CreateJunction(str(outside), str(guard))
    try:
        module._weak_recover_stale(locks, lock)
    except module.LockError as exc:
        assert "link" in str(exc)
    else:
        raise AssertionError("a linked guard was accepted")
    assert_untouched(locks, lock, owner)
    guard.rmdir()
    assert module._weak_recover_stale(locks, lock) is True


def unreadable_owner():
    locks, lock = stale_lock(root, pid=os.getpid())
    owner = (lock / module.OWNER_NAME).read_text(encoding="utf-8")
    real_read_text = Path.read_text

    def refused(self, *args, **kwargs):
        if self.name == module.OWNER_NAME:
            raise PermissionError("owner file is in use")
        return real_read_text(self, *args, **kwargs)

    with mock.patch.object(Path, "read_text", refused):
        assert module._weak_recover_stale(locks, lock) is False, "a live lock was taken"
    assert_untouched(locks, lock, owner)


def replaced_while_judged():
    locks, lock = stale_lock(root)

    def owner_leaves(_pid):
        (lock / module.OWNER_NAME).unlink()
        lock.rmdir()
        lock.mkdir()
        return False

    with (
        mock.patch.object(module, "pid_alive", owner_leaves),
        mock.patch.object(module, "_weak_remove", return_value=False) as remove,
    ):
        assert module._weak_recover_stale(locks, lock) is False
    assert not remove.called, "the replacement lock was judged by the old lock's age"


class Moves:
    """Records the owner nonce of the canonical lock each time something renames it."""

    def __init__(self, lock):
        real_rename = Path.rename
        self.nonces = []

        def rename(path, target):
            if path == lock:
                self.nonces.append((module._weak_read_owner(lock) or {}).get("nonce"))
            return real_rename(path, target)

        self.patch = mock.patch.object(Path, "rename", rename)


def release_race():
    locks, lock = stale_lock(root)
    moves = Moves(lock)
    real_read = module._weak_read_owner
    takeovers = []

    def read_then_takeover(path):
        owner = real_read(path)
        if path == lock and not takeovers:
            takeovers.append(None)
            try:
                takeovers.append(module._weak_acquire(root, 0, os.getpid()).nonce)
            except module.LockBusyError:
                pass
        return owner

    with moves.patch, mock.patch.object(module, "_weak_read_owner", read_then_takeover):
        try:
            module._weak_release(module.Lease(root, "d" * 32), root)
        except module.LockError:
            pass
    assert takeovers, "nothing tried to take the lock over during the release"
    assert set(moves.nonces) == {"d" * 32}, f"moved locks of other owners: {moves.nonces}"
    assert len(takeovers) == 1 and not lock.exists(), "the release lost its own lock"


def failed_acquire_race():
    root.mkdir()
    lock = root / module.LOCKS_NAME / module.LOCK_NAME
    moves = Moves(lock)
    winners = []

    def stalled_open(*args, **kwargs):
        if not winners:
            winners.append(None)
            old = time.time() - 30
            os.utime(lock, (old, old))
            winners[0] = module._weak_acquire(root, 0, os.getpid()).nonce
            moves.nonces.clear()
        return open(*args, **kwargs)

    with moves.patch, mock.patch.object(module, "open", stalled_open, create=True):
        try:
            module._weak_acquire(root, 0, os.getpid())
        except module.LockError:
            pass
        else:
            raise AssertionError("two owners hold the lock")
    assert not moves.nonces, "the failed acquire moved the winner's lock"
    assert module._weak_read_owner(lock)["nonce"] == winners[0]


def release_waits():
    locks, lock = stale_lock(root, pid=os.getpid())
    owner = (lock / module.OWNER_NAME).read_text(encoding="utf-8")
    lease = module.Lease(root, "d" * 32)
    holder = subprocess.Popen(
        [sys.executable, "-c", HOLD_GUARD, str(locks / module.GUARD_NAME)],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        text=True,
    )
    try:
        assert holder.stdout.readline().strip() == "held"
        with mock.patch.object(module, "SHARING_RETRY_SECONDS", 0.2):
            try:
                module._weak_release(lease, root)
            except module.LockError as exc:
                assert "guard" in str(exc), exc
            else:
                raise AssertionError("released past the guard")
        assert_untouched(locks, lock, owner)
        real_sleep = time.sleep

        def free_guard_then_sleep(seconds):
            holder.kill()
            holder.wait(timeout=30)
            real_sleep(seconds)

        with (
            mock.patch.object(module, "SHARING_RETRY_SECONDS", 30),
            mock.patch.object(module.time, "sleep", free_guard_then_sleep),
        ):
            module._weak_release(lease, root)
        assert not lock.exists()
    finally:
        holder.kill()
        holder.wait(timeout=30)


def recover_together():
    workers, rounds = 8, 10
    state = threading.Lock()
    errors, overlaps, holds = [], [], []
    holding = 0

    def work(base, start):
        nonlocal holding
        start.wait()
        try:
            with module.held(base, timeout_ms=60_000):
                with state:
                    holding += 1
                    holds.append(1)
                    if holding > 1:
                        overlaps.append(base.name)
                time.sleep(0.005)
                with state:
                    holding -= 1
        except module.LockError as exc:
            errors.append(f"{base.name}: {exc}")

    for number in range(rounds):
        base = root / f"round-{number}"
        stale_lock(base)
        start = threading.Barrier(workers)
        threads = [
            threading.Thread(target=work, args=(base, start)) for _ in range(workers)
        ]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
    assert not errors and not overlaps and len(holds) == workers * rounds, (
        f"{len(errors)} LockError, {len(overlaps)} double holds, "
        f"{len(holds)}/{workers * rounds} holds; first errors: {errors[:3]}"
    )


{
    "second-holder": second_holder,
    "guard-exits": guard_exits,
    "unreadable-owner": unreadable_owner,
    "replaced-while-judged": replaced_while_judged,
    "recover-together": recover_together,
    "release-race": release_race,
    "failed-acquire-race": failed_acquire_race,
    "release-waits": release_waits,
}[case]()
PY
}
if python3 -c 'import msvcrt' 2>/dev/null; then
  assert_cmd "a stale lock is left alone while another process holds the recovery guard" recovery_case second-holder
  assert_cmd "the recovery guard is released after an error and refused as a link" recovery_case guard-exits
  assert_cmd "a release never moves the lock of an owner that took over a dead one" recovery_case release-race
  assert_cmd "a release waits for the recovery guard, then fails and keeps the lock" recovery_case release-waits
else
  skip "recovery guard held by another process, released after an error, linked, release under it (needs msvcrt)"
fi
assert_cmd "an old lock with an unreadable owner is not taken" recovery_case unreadable-owner
assert_cmd "a lock replaced while its old owner is judged is not taken" recovery_case replaced-while-judged
assert_cmd "a failed acquire never moves the lock of the owner that replaced it" recovery_case failed-acquire-race
assert_cmd "8 threads that recover a dead owner's lock hold it one at a time" recovery_case recover-together

run_acquire_bounded() {
  python3 - "$SCRIPT" "$1" "$2" "$3" "$$" <<'PY'
import subprocess
import sys
from pathlib import Path

script, root, stdout_path, stderr_path, owner_pid = sys.argv[1:]
try:
    result = subprocess.run(
        [
            sys.executable,
            script,
            "acquire",
            "--root",
            root,
            "--timeout-ms",
            "20",
            "--owner-pid",
            owner_pid,
        ],
        capture_output=True,
        text=True,
        timeout=3,
    )
except subprocess.TimeoutExpired:
    Path(stderr_path).write_text("lock command timed out\n", encoding="utf-8")
    raise SystemExit(124)
Path(stdout_path).write_text(result.stdout, encoding="utf-8")
Path(stderr_path).write_text(result.stderr, encoding="utf-8")
raise SystemExit(result.returncode)
PY
}

python3 "$SCRIPT" acquire --root "$TMPROOT" --timeout-ms 10 --owner-pid $$ > "$TMPROOT/lease.json"
nonce=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["nonce"])' "$TMPROOT/lease.json")
assert_cmd "first lock acquisition succeeds" test -d "$TMPROOT/.nase-locks/workspace-mutation.lock"

sleep 11 &
live_owner=$!
# Git Bash reports an MSYS pid; the lock checks liveness by Windows pid.
live_owner_pid=$(cat "/proc/$live_owner/winpid" 2>/dev/null || printf '%s' "$live_owner")
python3 - "$TMPROOT/.nase-locks/workspace-mutation.lock" <<'PY'
import os
import sys
import time

old = time.time() - 30
os.utime(sys.argv[1], (old, old))
PY
python3 - "$TMPROOT/.nase-locks/workspace-mutation.lock/owner.json" "$live_owner_pid" <<'PY'
import json
import sys

path, pid = sys.argv[1:3]
data = json.load(open(path, encoding="utf-8"))
data["pid"] = int(pid)
open(path, "w", encoding="utf-8").write(json.dumps(data))
PY
python3 "$SCRIPT" acquire --root "$TMPROOT" --timeout-ms 10 --owner-pid $$ > "$TMPROOT/busy.out" 2> "$TMPROOT/busy.err"
busy_rc=$?
assert_cmd "live lock fails closed" test "$busy_rc" = "5"
kill "$live_owner" 2>/dev/null || true
wait "$live_owner" 2>/dev/null || true

python3 "$SCRIPT" release --root "$TMPROOT" --nonce wrong > "$TMPROOT/wrong.out" 2> "$TMPROOT/wrong.err"
wrong_rc=$?
assert_cmd "wrong owner cannot release lock" test "$wrong_rc" = "5"
assert_cmd "wrong release leaves lock" test -d "$TMPROOT/.nase-locks/workspace-mutation.lock"

python3 "$SCRIPT" release --root "$TMPROOT" --nonce "$nonce"
assert_cmd "owner release removes lock" test ! -e "$TMPROOT/.nase-locks/workspace-mutation.lock"

for invalid_pid in 0 -1; do
  python3 "$SCRIPT" acquire --root "$TMPROOT/invalid-pid-$invalid_pid" --timeout-ms 10 --owner-pid "$invalid_pid" > "$TMPROOT/invalid-pid-$invalid_pid.out" 2> "$TMPROOT/invalid-pid-$invalid_pid.err"
  invalid_pid_rc=$?
  assert_cmd "owner PID $invalid_pid is rejected" test "$invalid_pid_rc" = "2"
  assert_cmd "owner PID $invalid_pid creates no lock" test ! -e "$TMPROOT/invalid-pid-$invalid_pid/.nase-locks/workspace-mutation.lock"
done

python3 - "$SCRIPT" "$TMPROOT" <<'PY'
import importlib.util
import sys
from pathlib import Path

script, root_arg = sys.argv[1:3]
spec = importlib.util.spec_from_file_location("workspace_lock_invalid_pid", script)
module = importlib.util.module_from_spec(spec)
assert spec.loader is not None
sys.modules[spec.name] = module
spec.loader.exec_module(module)
root = Path(root_arg) / "invalid-pid-api"
try:
    module.acquire(root, 10, owner_pid=0)
except module.LockError as exc:
    assert "owner PID" in str(exc)
else:
    raise AssertionError("expected invalid owner PID rejection")
assert not (root / ".nase-locks").exists()
PY
invalid_pid_api_rc=$?
assert_cmd "invalid owner PID API creates no lock" test "$invalid_pid_api_rc" = "0"

mkdir -p "$TMPROOT/.nase-locks/workspace-mutation.lock"
printf '{"pid":99999999,"nonce":"stale"}\n' > "$TMPROOT/.nase-locks/workspace-mutation.lock/owner.json"
python3 - "$TMPROOT/.nase-locks/workspace-mutation.lock" <<'PY'
import os
import sys
import time

old = time.time() - 30
os.utime(sys.argv[1], (old, old))
PY
python3 "$SCRIPT" acquire --root "$TMPROOT" --timeout-ms 100 --owner-pid $$ > "$TMPROOT/recovered.json"
recovered_nonce=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["nonce"])' "$TMPROOT/recovered.json")
assert_cmd "dead stale lock is recovered" test "$recovered_nonce" != "stale"
python3 "$SCRIPT" release --root "$TMPROOT" --nonce "$recovered_nonce"

# A recorded pid that cannot name a process must not read as alive. `true` is an int in
# Python and signals pid 1, 0 signals the whole process group, -1 signals everything the
# user owns, and 2**70 overflows os.kill, so each one used to hold the lock forever or crash.
for bad_pid in 1180591620717411303424 true 0 -1; do
  mkdir -p "$TMPROOT/.nase-locks/workspace-mutation.lock"
  printf '{"pid":%s,"nonce":"stale-bad-pid"}\n' "$bad_pid" > "$TMPROOT/.nase-locks/workspace-mutation.lock/owner.json"
  python3 - "$TMPROOT/.nase-locks/workspace-mutation.lock" <<'PY'
import os
import sys
import time

old = time.time() - 30
os.utime(sys.argv[1], (old, old))
PY
  python3 "$SCRIPT" acquire --root "$TMPROOT" --timeout-ms 100 --owner-pid $$ \
    > "$TMPROOT/bad-pid.json" 2> "$TMPROOT/bad-pid.err"
  bad_pid_rc=$?
  assert_cmd "stale lock owned by pid $bad_pid is reclaimed" test "$bad_pid_rc" = "0"
  assert_cmd "reclaiming pid $bad_pid raises no traceback" bash -c '! grep -q Traceback "$1"' _ "$TMPROOT/bad-pid.err"
  bad_pid_nonce=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["nonce"])' "$TMPROOT/bad-pid.json" 2>/dev/null || true)
  if [ -n "$bad_pid_nonce" ]; then
    python3 "$SCRIPT" release --root "$TMPROOT" --nonce "$bad_pid_nonce"
  else
    rm -rf "$TMPROOT/.nase-locks/workspace-mutation.lock"
  fi
done

touch "$TMPROOT/.nase-locks/workspace-mutation.recovery.guard"
mkdir -p "$TMPROOT/.nase-locks/workspace-mutation.lock"
printf '{"pid":99999999,"nonce":"stale-after-crash"}\n' > "$TMPROOT/.nase-locks/workspace-mutation.lock/owner.json"
python3 - "$TMPROOT/.nase-locks/workspace-mutation.lock" <<'PY'
import os
import sys
import time

old = time.time() - 30
os.utime(sys.argv[1], (old, old))
PY
python3 "$SCRIPT" acquire --root "$TMPROOT" --timeout-ms 100 --owner-pid $$ > "$TMPROOT/crash-recovered.json"
crash_recovered_nonce=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["nonce"])' "$TMPROOT/crash-recovered.json")
assert_cmd "orphaned recovery guard file does not block" test -n "$crash_recovered_nonce"
python3 "$SCRIPT" release --root "$TMPROOT" --nonce "$crash_recovered_nonce"

# A slow runner can spend longer than the timeout removing a stale lock. pid_alive runs
# inside that removal under both lock modes, so the first case delays it there.
mkdir -p "$TMPROOT/slow-reclaim/.nase-locks/workspace-mutation.lock"
printf '{"pid":99999999,"nonce":"stale-slow"}\n' > "$TMPROOT/slow-reclaim/.nase-locks/workspace-mutation.lock/owner.json"
python3 - "$TMPROOT/slow-reclaim/.nase-locks/workspace-mutation.lock" <<'PY'
import os
import sys
import time

old = time.time() - 30
os.utime(sys.argv[1], (old, old))
PY
python3 - "$SCRIPT" "$TMPROOT/slow-reclaim" <<'PY'
import importlib.util
import os
import sys
import time
from pathlib import Path

script, root_arg = sys.argv[1:3]
spec = importlib.util.spec_from_file_location("workspace_lock_slow_reclaim", script)
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)
real_pid_alive = module.pid_alive


def slow_pid_alive(pid):
    time.sleep(0.1)
    return real_pid_alive(pid)


module.pid_alive = slow_pid_alive
module.release(module.acquire(Path(root_arg), 10, owner_pid=os.getpid()))
PY
slow_reclaim_rc=$?
assert_cmd "a stale reclaim slower than the timeout still acquires" test "$slow_reclaim_rc" = "0"

mkdir -p "$TMPROOT/endless-reclaim/.nase-locks/workspace-mutation.lock"
python3 - "$SCRIPT" "$TMPROOT/endless-reclaim" <<'PY'
import importlib.util
import os
import sys
from pathlib import Path

script, root_arg = sys.argv[1:3]
spec = importlib.util.spec_from_file_location("workspace_lock_endless_reclaim", script)
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)
reclaims = []


def claims_success(*_args):
    reclaims.append(1)
    assert len(reclaims) < 100, "acquire never gave up"
    return True


module._weak_recover_stale = claims_success
module._quarantine_stale_at = claims_success
try:
    module.acquire(Path(root_arg), 10, owner_pid=os.getpid())
except module.LockBusyError:
    pass
else:
    raise AssertionError("expected the held lock to stay busy")
PY
endless_reclaim_rc=$?
assert_cmd "a reclaim that keeps reporting success still times out" test "$endless_reclaim_rc" = "0"

mkdir -p "$TMPROOT/.nase-locks/workspace-mutation.lock"
printf '{"pid":99999999,"nonce":"stale-race"}\n' > "$TMPROOT/.nase-locks/workspace-mutation.lock/owner.json"
python3 - "$TMPROOT/.nase-locks/workspace-mutation.lock" <<'PY'
import os
import sys
import time

old = time.time() - 30
os.utime(sys.argv[1], (old, old))
PY
for n in 1 2; do
  (
    python3 "$SCRIPT" acquire --root "$TMPROOT" --timeout-ms 50 --owner-pid $$ > "$TMPROOT/race-$n.json" 2> "$TMPROOT/race-$n.err"
    printf '%s' "$?" > "$TMPROOT/race-$n.rc"
  ) &
done
wait
race_successes=0
for n in 1 2; do
  [[ "$(cat "$TMPROOT/race-$n.rc")" = "0" ]] && race_successes=$((race_successes + 1))
done
assert_cmd "two stale recoverers produce one owner" test "$race_successes" = "1"
for n in 1 2; do
  if [[ "$(cat "$TMPROOT/race-$n.rc")" = "0" ]]; then
    race_nonce=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["nonce"])' "$TMPROOT/race-$n.json")
    python3 "$SCRIPT" release --root "$TMPROOT" --nonce "$race_nonce"
  fi
done

if [ "$STRONG_LOCK" != 1 ]; then
  for strong_case in \
    "parent swap after validation" \
    "release swap during claim" \
    "recovery guard swap" \
    "stale lock swap" \
    "failed acquire cleanup" \
    "symlinked lock parent, lock, owner, guard, and stale collision" \
    "FIFO owner, lock path, and recovery guard"; do
    skip "$strong_case (strong lock needs fcntl and dir_fd)"
  done
else
case_root="$TMPROOT/parent-swap-race"
outside="$TMPROOT/outside-parent-swap"
mkdir -p "$case_root/.nase-locks" "$outside"
printf 'outside sentinel\n' > "$outside/sentinel"
python3 - "$SCRIPT" "$case_root" "$outside" <<'PY'
import importlib.util
import os
import sys
from pathlib import Path
from unittest import mock

script, root, outside = map(Path, sys.argv[1:])
spec = importlib.util.spec_from_file_location("workspace_lock", script)
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)
real_entry_matches = module._entry_matches
locks_checks = 0


def swap_after_initial_validation(parent_fd, name, expected):
    global locks_checks
    if name == module.LOCKS_NAME:
        locks_checks += 1
        if locks_checks == 2:
            os.rename(root / module.LOCKS_NAME, root / ".nase-locks-original")
            os.symlink(outside, root / module.LOCKS_NAME, target_is_directory=True)
    return real_entry_matches(parent_fd, name, expected)


with mock.patch.object(
    module, "_entry_matches", side_effect=swap_after_initial_validation
):
    try:
        module.acquire(root, timeout_ms=20, owner_pid=os.getpid())
    except module.LockError:
        pass
    else:
        raise AssertionError("parent swap was accepted")
PY
assert_cmd "parent swap after validation fails closed" test -L "$case_root/.nase-locks"
assert_cmd "parent swap creates no outside lock" test ! -e "$outside/workspace-mutation.lock"
assert_cmd "parent swap preserves outside sentinel" grep -qx 'outside sentinel' "$outside/sentinel"
assert_cmd "parent swap creates no lock in original parent" test ! -e "$case_root/.nase-locks-original/workspace-mutation.lock"

case_root="$TMPROOT/release-lock-swap-race"
mkdir -p "$case_root"
python3 - "$SCRIPT" "$case_root" <<'PY'
import importlib.util
import json
import os
import sys
from pathlib import Path
from unittest import mock

script, root = map(Path, sys.argv[1:])
spec = importlib.util.spec_from_file_location("workspace_lock", script)
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)
lease = module.acquire(root, timeout_ms=20, owner_pid=os.getpid())
real_rename = os.rename
real_claim = module._claim_lock
swapped = False


def swap_canonical_during_claim(src, dst, *, src_dir_fd=None, dst_dir_fd=None):
    global swapped
    if src == module.LOCK_NAME and ".release-" in dst and not swapped:
        swapped = True
        real_rename(
            module.LOCK_NAME,
            "opened-old-lock",
            src_dir_fd=src_dir_fd,
            dst_dir_fd=dst_dir_fd,
        )
        os.mkdir(module.LOCK_NAME, dir_fd=src_dir_fd)
        new_lock_fd = os.open(
            module.LOCK_NAME, module._directory_flags(), dir_fd=src_dir_fd
        )
        try:
            owner_fd = os.open(
                module.OWNER_NAME,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL,
                0o600,
                dir_fd=new_lock_fd,
            )
            with os.fdopen(owner_fd, "w", encoding="utf-8") as handle:
                json.dump({"nonce": "b" * 32, "pid": os.getpid()}, handle)
        finally:
            os.close(new_lock_fd)
    return real_rename(
        src,
        dst,
        src_dir_fd=src_dir_fd,
        dst_dir_fd=dst_dir_fd,
    )


def claim_with_swap(locks_fd, expected, tag):
    with mock.patch.object(
        module.os, "rename", side_effect=swap_canonical_during_claim
    ):
        return real_claim(locks_fd, expected, tag)


with mock.patch.object(module, "_claim_lock", side_effect=claim_with_swap):
    try:
        module.release(lease)
    except module.LockError:
        pass
    else:
        raise AssertionError("swapped release claim was accepted")
PY
release_claim=$(find "$case_root/.nase-locks" -maxdepth 1 -type d -name 'workspace-mutation.lock.release-*' -print -quit)
assert_cmd "release swap preserves claimed new live lock" test -n "$release_claim"
assert_cmd "release swap preserves new owner" grep -q 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' "$release_claim/owner.json"
assert_cmd "release swap preserves opened old lock" test -f "$case_root/.nase-locks/opened-old-lock/owner.json"
assert_cmd "release swap does not report success by deleting canonical" test ! -e "$case_root/.nase-locks/workspace-mutation.lock"

case_root="$TMPROOT/guard-swap-race"
mkdir -p "$case_root/.nase-locks/workspace-mutation.lock"
printf '{"pid":99999999,"nonce":"stale"}\n' > "$case_root/.nase-locks/workspace-mutation.lock/owner.json"
touch -t 202001010000 "$case_root/.nase-locks/workspace-mutation.lock"
python3 - "$SCRIPT" "$case_root" <<'PY'
import importlib.util
import os
import sys
from pathlib import Path
from unittest import mock

script, root = map(Path, sys.argv[1:])
spec = importlib.util.spec_from_file_location("workspace_lock", script)
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)
real_flock = module.fcntl.flock
swapped = False


def swap_guard_after_flock(descriptor, operation):
    global swapped
    result = real_flock(descriptor, operation)
    if operation & module.fcntl.LOCK_EX and not swapped:
        swapped = True
        locks = root / module.LOCKS_NAME
        os.rename(locks / module.GUARD_NAME, locks / "opened-old-guard")
        (locks / module.GUARD_NAME).write_text("new guard\n", encoding="utf-8")
    return result


with mock.patch.object(module.fcntl, "flock", side_effect=swap_guard_after_flock):
    try:
        module.acquire(root, timeout_ms=20, owner_pid=os.getpid())
    except module.LockError:
        pass
    else:
        raise AssertionError("swapped recovery guard was accepted")
PY
assert_cmd "guard swap preserves new guard" grep -qx 'new guard' "$case_root/.nase-locks/workspace-mutation.recovery.guard"
assert_cmd "guard swap preserves opened guard" test -f "$case_root/.nase-locks/opened-old-guard"
assert_cmd "guard swap leaves stale lock untouched" grep -q '"nonce":"stale"' "$case_root/.nase-locks/workspace-mutation.lock/owner.json"

case_root="$TMPROOT/stale-claim-swap-race"
mkdir -p "$case_root/.nase-locks/workspace-mutation.lock"
printf '{"pid":99999999,"nonce":"stale"}\n' > "$case_root/.nase-locks/workspace-mutation.lock/owner.json"
touch -t 202001010000 "$case_root/.nase-locks/workspace-mutation.lock"
python3 - "$SCRIPT" "$case_root" <<'PY'
import importlib.util
import json
import os
import sys
from pathlib import Path
from unittest import mock

script, root = map(Path, sys.argv[1:])
spec = importlib.util.spec_from_file_location("workspace_lock", script)
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)
real_claim = module._claim_lock
real_rename = os.rename
swapped = False


def swap_stale_during_rename(src, dst, *, src_dir_fd=None, dst_dir_fd=None):
    global swapped
    if src == module.LOCK_NAME and ".stale-" in dst and not swapped:
        swapped = True
        real_rename(
            module.LOCK_NAME,
            "opened-old-lock",
            src_dir_fd=src_dir_fd,
            dst_dir_fd=dst_dir_fd,
        )
        os.mkdir(module.LOCK_NAME, dir_fd=src_dir_fd)
        new_lock_fd = os.open(
            module.LOCK_NAME, module._directory_flags(), dir_fd=src_dir_fd
        )
        try:
            owner_fd = os.open(
                module.OWNER_NAME,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL,
                0o600,
                dir_fd=new_lock_fd,
            )
            with os.fdopen(owner_fd, "w", encoding="utf-8") as handle:
                json.dump({"nonce": "c" * 32, "pid": os.getpid()}, handle)
        finally:
            os.close(new_lock_fd)
    return real_rename(
        src, dst, src_dir_fd=src_dir_fd, dst_dir_fd=dst_dir_fd
    )


def claim_with_stale_swap(locks_fd, expected, tag):
    if tag != "stale":
        return real_claim(locks_fd, expected, tag)
    with mock.patch.object(
        module.os, "rename", side_effect=swap_stale_during_rename
    ):
        return real_claim(locks_fd, expected, tag)


with mock.patch.object(module, "_claim_lock", side_effect=claim_with_stale_swap):
    try:
        module.acquire(root, timeout_ms=20, owner_pid=os.getpid())
    except module.LockError:
        pass
    else:
        raise AssertionError("swapped stale claim returned a lease")
PY
stale_claim=$(find "$case_root/.nase-locks" -maxdepth 1 -type d -name 'workspace-mutation.lock.stale-*' -print -quit)
assert_cmd "stale swap preserves claimed replacement" test -n "$stale_claim"
assert_cmd "stale swap preserves replacement owner" grep -q 'cccccccccccccccccccccccccccccccc' "$stale_claim/owner.json"
assert_cmd "stale swap preserves opened old lock" test -f "$case_root/.nase-locks/opened-old-lock/owner.json"
assert_cmd "stale swap returns no canonical lease" test ! -e "$case_root/.nase-locks/workspace-mutation.lock"

case_root="$TMPROOT/acquire-cleanup-swap-race"
mkdir -p "$case_root"
python3 - "$SCRIPT" "$case_root" <<'PY'
import importlib.util
import json
import os
import sys
from pathlib import Path
from unittest import mock

script, root = map(Path, sys.argv[1:])
spec = importlib.util.spec_from_file_location("workspace_lock", script)
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)
real_claim = module._claim_lock
real_rename = os.rename
swapped = False


def swap_cleanup_during_rename(src, dst, *, src_dir_fd=None, dst_dir_fd=None):
    global swapped
    if src == module.LOCK_NAME and ".acquire-failed-" in dst and not swapped:
        swapped = True
        real_rename(
            module.LOCK_NAME,
            "opened-old-lock",
            src_dir_fd=src_dir_fd,
            dst_dir_fd=dst_dir_fd,
        )
        os.mkdir(module.LOCK_NAME, dir_fd=src_dir_fd)
        new_lock_fd = os.open(
            module.LOCK_NAME, module._directory_flags(), dir_fd=src_dir_fd
        )
        try:
            owner_fd = os.open(
                module.OWNER_NAME,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL,
                0o600,
                dir_fd=new_lock_fd,
            )
            with os.fdopen(owner_fd, "w", encoding="utf-8") as handle:
                json.dump({"nonce": "d" * 32, "pid": os.getpid()}, handle)
        finally:
            os.close(new_lock_fd)
    return real_rename(
        src, dst, src_dir_fd=src_dir_fd, dst_dir_fd=dst_dir_fd
    )


def claim_with_cleanup_swap(locks_fd, expected, tag):
    if tag != "acquire-failed":
        return real_claim(locks_fd, expected, tag)
    with mock.patch.object(
        module.os, "rename", side_effect=swap_cleanup_during_rename
    ):
        return real_claim(locks_fd, expected, tag)


with (
    mock.patch.object(module, "_read_owner_at", return_value=None),
    mock.patch.object(module, "_claim_lock", side_effect=claim_with_cleanup_swap),
):
    try:
        module.acquire(root, timeout_ms=20, owner_pid=os.getpid())
    except module.LockError:
        pass
    else:
        raise AssertionError("failed acquisition returned a lease")
PY
cleanup_claim=$(find "$case_root/.nase-locks" -maxdepth 1 -type d -name 'workspace-mutation.lock.acquire-failed-*' -print -quit)
assert_cmd "failed acquire preserves claimed replacement" test -n "$cleanup_claim"
assert_cmd "failed acquire preserves replacement owner" grep -q 'dddddddddddddddddddddddddddddddd' "$cleanup_claim/owner.json"
assert_cmd "failed acquire preserves opened old lock" test -f "$case_root/.nase-locks/opened-old-lock/owner.json"
assert_cmd "failed acquire returns no canonical lease" test ! -e "$case_root/.nase-locks/workspace-mutation.lock"

case_root="$TMPROOT/symlink-lock-parent"
outside="$TMPROOT/outside-lock-parent"
mkdir -p "$case_root" "$outside"
printf 'outside sentinel\n' > "$outside/sentinel"
ln -s "$outside" "$case_root/.nase-locks"
run_acquire_bounded "$case_root" "$case_root/out" "$case_root/err"
parent_symlink_rc=$?
assert_cmd "symlinked lock parent is rejected" test "$parent_symlink_rc" = "5"
assert_cmd "symlinked lock parent preserves outside sentinel" grep -qx 'outside sentinel' "$outside/sentinel"
assert_cmd "symlinked lock parent creates nothing outside" test "$(find "$outside" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" = "1"

case_root="$TMPROOT/symlink-lock-dir"
outside="$TMPROOT/outside-lock-dir"
mkdir -p "$case_root/.nase-locks" "$outside"
printf 'outside sentinel\n' > "$outside/sentinel"
ln -s "$outside" "$case_root/.nase-locks/workspace-mutation.lock"
run_acquire_bounded "$case_root" "$case_root/out" "$case_root/err"
lock_symlink_rc=$?
assert_cmd "symlinked lock directory is rejected" test "$lock_symlink_rc" = "5"
assert_cmd "symlinked lock directory preserves outside sentinel" grep -qx 'outside sentinel' "$outside/sentinel"
assert_cmd "symlinked lock directory creates nothing outside" test "$(find "$outside" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" = "1"

case_root="$TMPROOT/symlink-owner"
outside_file="$TMPROOT/outside-owner.json"
mkdir -p "$case_root/.nase-locks/workspace-mutation.lock"
printf 'outside owner\n' > "$outside_file"
ln -s "$outside_file" "$case_root/.nase-locks/workspace-mutation.lock/owner.json"
touch -t 202001010000 "$case_root/.nase-locks/workspace-mutation.lock"
run_acquire_bounded "$case_root" "$case_root/out" "$case_root/err"
owner_symlink_rc=$?
assert_cmd "symlinked owner is rejected" test "$owner_symlink_rc" = "5"
assert_cmd "symlinked owner preserves outside file" grep -qx 'outside owner' "$outside_file"
assert_cmd "symlinked owner leaves lock in place" test -L "$case_root/.nase-locks/workspace-mutation.lock/owner.json"
assert_cmd "symlinked owner creates no stale path" test -z "$(find "$case_root/.nase-locks" -maxdepth 1 -name 'workspace-mutation.lock.stale-*' -print -quit)"

case_root="$TMPROOT/fifo-owner"
mkdir -p "$case_root/.nase-locks/workspace-mutation.lock"
mkfifo "$case_root/.nase-locks/workspace-mutation.lock/owner.json"
touch -t 202001010000 "$case_root/.nase-locks/workspace-mutation.lock"
run_acquire_bounded "$case_root" "$case_root/out" "$case_root/err"
owner_fifo_rc=$?
assert_cmd "FIFO owner is rejected without blocking" test "$owner_fifo_rc" = "5"
assert_cmd "FIFO owner remains untouched" test -p "$case_root/.nase-locks/workspace-mutation.lock/owner.json"

case_root="$TMPROOT/fifo-lock"
mkdir -p "$case_root/.nase-locks"
mkfifo "$case_root/.nase-locks/workspace-mutation.lock"
run_acquire_bounded "$case_root" "$case_root/out" "$case_root/err"
lock_fifo_rc=$?
assert_cmd "FIFO lock path is rejected without blocking" test "$lock_fifo_rc" = "5"
assert_cmd "FIFO lock path remains untouched" test -p "$case_root/.nase-locks/workspace-mutation.lock"

case_root="$TMPROOT/symlink-recovery-guard"
outside_file="$TMPROOT/outside-recovery-guard"
mkdir -p "$case_root/.nase-locks/workspace-mutation.lock"
printf '{"pid":99999999,"nonce":"stale"}\n' > "$case_root/.nase-locks/workspace-mutation.lock/owner.json"
printf 'outside guard\n' > "$outside_file"
ln -s "$outside_file" "$case_root/.nase-locks/workspace-mutation.recovery.guard"
touch -t 202001010000 "$case_root/.nase-locks/workspace-mutation.lock"
run_acquire_bounded "$case_root" "$case_root/out" "$case_root/err"
guard_symlink_rc=$?
assert_cmd "symlinked recovery guard is rejected" test "$guard_symlink_rc" = "5"
assert_cmd "symlinked recovery guard preserves outside file" grep -qx 'outside guard' "$outside_file"
assert_cmd "symlinked recovery guard leaves stale lock" test -d "$case_root/.nase-locks/workspace-mutation.lock"

case_root="$TMPROOT/fifo-recovery-guard"
mkdir -p "$case_root/.nase-locks/workspace-mutation.lock"
printf '{"pid":99999999,"nonce":"stale"}\n' > "$case_root/.nase-locks/workspace-mutation.lock/owner.json"
mkfifo "$case_root/.nase-locks/workspace-mutation.recovery.guard"
touch -t 202001010000 "$case_root/.nase-locks/workspace-mutation.lock"
run_acquire_bounded "$case_root" "$case_root/out" "$case_root/err"
guard_fifo_rc=$?
assert_cmd "FIFO recovery guard is rejected without blocking" test "$guard_fifo_rc" = "5"
assert_cmd "FIFO recovery guard remains untouched" test -p "$case_root/.nase-locks/workspace-mutation.recovery.guard"
assert_cmd "FIFO recovery guard leaves stale lock" test -d "$case_root/.nase-locks/workspace-mutation.lock"

case_root="$TMPROOT/symlink-stale-collision"
outside="$TMPROOT/outside-stale-collision"
mkdir -p "$case_root/.nase-locks/workspace-mutation.lock" "$outside"
printf '{"pid":99999999,"nonce":"stale"}\n' > "$case_root/.nase-locks/workspace-mutation.lock/owner.json"
printf 'outside sentinel\n' > "$outside/sentinel"
ln -s "$outside" "$case_root/.nase-locks/workspace-mutation.lock.stale-collision"
touch -t 202001010000 "$case_root/.nase-locks/workspace-mutation.lock"
python3 - "$SCRIPT" "$case_root" <<'PY'
import importlib.util
import sys
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

script, root = Path(sys.argv[1]), Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("workspace_lock", script)
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)
identifiers = iter(
    [
        SimpleNamespace(hex="a" * 32),
        SimpleNamespace(hex="collision"),
        SimpleNamespace(hex="safe-stale"),
    ]
)
with mock.patch.object(module.uuid, "uuid4", side_effect=lambda: next(identifiers)):
    lease = module.acquire(root, timeout_ms=100, owner_pid=99999998)
module.release(lease)
PY
assert_cmd "symlinked stale collision remains lexical" test -L "$case_root/.nase-locks/workspace-mutation.lock.stale-collision"
assert_cmd "symlinked stale collision preserves outside sentinel" grep -qx 'outside sentinel' "$outside/sentinel"
assert_cmd "symlinked stale collision creates nothing outside" test "$(find "$outside" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" = "1"
fi

env -u NASE_WEAK_LOCK python3 - "$SCRIPT" <<'PY'
import builtins
import importlib.util
import sys
import tempfile
from pathlib import Path
from unittest import mock

script = Path(sys.argv[1])
real_import = builtins.__import__

def import_without_fcntl(name, *args, **kwargs):
    if name == "fcntl":
        raise ImportError("simulated non-Unix platform")
    return real_import(name, *args, **kwargs)

with mock.patch("builtins.__import__", side_effect=import_without_fcntl):
    spec = importlib.util.spec_from_file_location("workspace_lock_no_fcntl", script)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)

assert module.fcntl is None
with tempfile.TemporaryDirectory() as root, mock.patch.object(sys, "platform", "linux"):
    try:
        module.acquire(Path(root), 0)
    except module.LockError as exc:
        assert "file locking support" in str(exc)
    else:
        raise AssertionError("expected unsupported-platform failure")
PY
platform_rc=$?
assert_cmd "missing fcntl fails closed without import crash" test "$platform_rc" = "0"

python3 - "$SCRIPT" <<'PY'
import builtins
import importlib.util
import json
import os
import sys
import tempfile
import time
from pathlib import Path
from unittest import mock

script = Path(sys.argv[1])
real_import = builtins.__import__

def import_without_fcntl(name, *args, **kwargs):
    if name == "fcntl":
        raise ImportError("simulated non-Unix platform")
    return real_import(name, *args, **kwargs)

with mock.patch("builtins.__import__", side_effect=import_without_fcntl):
    spec = importlib.util.spec_from_file_location("workspace_lock_weak", script)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)

assert module.fcntl is None
os.environ.pop(module.WEAK_ENV, None)
with tempfile.TemporaryDirectory() as raw:
    root = Path(raw)
    with mock.patch.object(sys, "platform", "linux"):
        try:
            module.acquire(root, 0)
        except module.LockError as exc:
            assert module.WEAK_ENV in str(exc)
        else:
            raise AssertionError("weak mode must stay off without the opt-in off Windows")
    with mock.patch.object(sys, "platform", "win32"):
        assert module._weak_mode(), "Windows must get the path-based lock by default"

    os.environ[module.WEAK_ENV] = "1"
    lease = module.acquire(root, 0)
    try:
        module.acquire(root, 20)
    except module.LockBusyError:
        pass
    else:
        raise AssertionError("second acquire must be busy")
    try:
        module.release(module.Lease(root.resolve(), "0" * 32))
    except module.LockError:
        pass
    else:
        raise AssertionError("release with a foreign nonce must fail")
    live_locks = lease.lock_dir.parent
    assert module._weak_remove(live_locks, lease.lock_dir, "stale", "f" * 32) is False
    assert lease.lock_dir.exists(), "a lock with a different nonce must be handed back"
    assert module._weak_read_owner(lease.lock_dir)["nonce"] == lease.nonce
    module.release(lease)
    assert not lease.lock_dir.exists()

    lease = module.acquire(root, 0)
    owner_file = lease.lock_dir / module.OWNER_NAME
    owner = json.loads(owner_file.read_text(encoding="utf-8"))
    owner["pid"] = 2**22 + 12345
    owner_file.write_text(json.dumps(owner), encoding="utf-8")
    old = time.time() - 60
    os.utime(lease.lock_dir, (old, old))
    recovered = module.acquire(root, 500)
    assert recovered.nonce != lease.nonce
    module.release(recovered)
    assert not recovered.lock_dir.exists()
    assert module.pid_alive(os.getpid())
PY
weak_rc=$?
assert_cmd "opt-in weak lock acquires, blocks, recovers stale, releases" test "$weak_rc" = "0"

if [[ "$skips" -gt 0 ]]; then
  printf '\n%d workspace lock case group(s) skipped on this platform.\n' "$skips"
fi
if [[ "$failures" -eq 0 ]]; then
  printf '\nworkspace lock tests passed.\n'
  exit 0
fi

printf '\n%d workspace lock assertion(s) failed.\n' "$failures" >&2
exit "$failures"
