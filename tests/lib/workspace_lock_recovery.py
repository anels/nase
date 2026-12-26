"""One recovery or removal case of the path-based workspace lock.

usage: workspace_lock_recovery.py <workspace_lock.py> <new root> <case>
Exit 0 means the case passed. The cases are listed at the end of the file.
"""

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


def release_error():
    try:
        module._weak_release(module.Lease(root, "d" * 32), root)
    except module.LockError as exc:
        return str(exc)
    raise AssertionError("the release succeeded")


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
    with mock.patch.object(module, "_weak_claim", side_effect=module.LockError("boom")):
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
    assert "link" in release_error()
    assert_untouched(locks, lock, owner)
    guard.rmdir()
    guard.mkdir()
    with mock.patch.object(module, "SHARING_RETRY_SECONDS", 0.2):
        assert str(guard) in release_error(), "the message hides which file is broken"
    assert_untouched(locks, lock, owner)
    try:
        module._weak_acquire(root, 0, os.getpid())
    except module.LockBusyError as exc:
        assert "workspace mutation lock is busy" in str(exc)
        assert str(guard) in str(exc), "the message hides which file blocks recovery"
    else:
        raise AssertionError("a stale lock was taken without the recovery guard")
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
        mock.patch.object(module, "_weak_claim", return_value=None) as claim,
    ):
        assert module._weak_recover_stale(locks, lock) is False
    assert not claim.called, "the replacement lock was judged by the old lock's age"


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
    real_read = module._weak_load_owner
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

    with (
        moves.patch,
        mock.patch.object(module, "_weak_load_owner", read_then_takeover),
    ):
        module._weak_release(module.Lease(root, "d" * 32), root)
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


def failed_acquire_cleans_up():
    root.mkdir()
    lock = root / module.LOCKS_NAME / module.LOCK_NAME
    real_read_text = Path.read_text
    refusals = []

    def refused_twice(self, *args, **kwargs):
        if self == lock / module.OWNER_NAME and len(refusals) < 2:
            refusals.append(self)
            raise PermissionError("owner file is in use")
        return real_read_text(self, *args, **kwargs)

    with mock.patch.object(Path, "read_text", refused_twice):
        try:
            module._weak_acquire(root, 0, os.getpid())
        except module.LockError:
            pass
        else:
            raise AssertionError("an unverified lock was handed out")
    assert len(refusals) == 2, "the cleanup did not meet the unreadable owner file"
    assert not lock.exists(), "the failed acquire left its own lock behind"


def release_refused():
    locks, lock = stale_lock(root, pid=os.getpid())
    owner = (lock / module.OWNER_NAME).read_text(encoding="utf-8")
    refused = mock.Mock(side_effect=PermissionError("sharing violation"))
    with (
        mock.patch.object(module, "SHARING_RETRY_SECONDS", 0.2),
        mock.patch.object(Path, "rename", refused),
    ):
        assert "sharing violation" in release_error()
    assert refused.called
    assert_untouched(locks, lock, owner)


def claimed_owner_unreadable():
    real_read_text = Path.read_text
    real_identity = module._weak_identity

    def refused(self, *args, **kwargs):
        if self.name == module.OWNER_NAME and self.parent.name != module.LOCK_NAME:
            raise PermissionError("owner file is in use")
        return real_read_text(self, *args, **kwargs)

    def other_directory(path):
        return real_identity(path) if path.name == module.LOCK_NAME else (0, 0)

    def release(base):
        try:
            module._weak_release(module.Lease(base, "d" * 32), base)
        except module.LockError as exc:
            return str(exc)
        return ""

    with mock.patch.object(Path, "read_text", refused):
        locks, lock = stale_lock(root / "same")
        started = time.monotonic()
        assert release(root / "same") == ""
        assert time.monotonic() - started < 2, "the lock path stayed free during retries"
        assert not lock.exists()

        locks, lock = stale_lock(root / "other")
        with mock.patch.object(module, "_weak_identity", other_directory):
            assert "changed" in release(root / "other")
        assert lock.is_dir() and not list(locks.glob("*.release-*"))

        # Its creator wrote the owner file after recovery found none.
        locks, lock = stale_lock(root / "late")
        with mock.patch.object(module, "_weak_load_owner", side_effect=[None, OSError]):
            assert module._weak_recover_stale(locks, lock) is False
        assert lock.is_dir() and not list(locks.glob("*.stale-*"))


def ownerless_acquire():
    lock = root / module.LOCKS_NAME / module.LOCK_NAME
    root.mkdir()

    def partial(_data, handle, **_kwargs):
        handle.write('{"nonce": ')
        raise OSError("disk full")

    def replaced(_data, _handle, **_kwargs):
        raise OSError("disk full")

    with mock.patch.object(module.json, "dump", partial):
        try:
            module._weak_acquire(root, 0, os.getpid())
        except module.LockError as exc:
            assert "disk full" in str(exc)
        else:
            raise AssertionError("a lock without an owner was handed out")
    assert not lock.exists(), "the failed acquire left a lock that nobody owns"

    foreign = root / "foreign"
    foreign.mkdir()
    foreign_id = foreign.stat().st_ino
    real_remove = module._weak_remove_own

    def replace_then_remove(*args, **kwargs):
        (lock / module.OWNER_NAME).unlink()
        lock.rmdir()
        foreign.rename(lock)
        return real_remove(*args, **kwargs)

    with (
        mock.patch.object(module.json, "dump", replaced),
        mock.patch.object(module, "_weak_remove_own", replace_then_remove),
    ):
        try:
            module._weak_acquire(root, 0, os.getpid())
        except module.LockError:
            pass
    assert lock.stat().st_ino == foreign_id, "another owner's new lock was removed"


def guard_cannot_be_created():
    stale_lock(root)
    real_open = os.open

    def refused(path, *args, **kwargs):
        if Path(path).name == module.GUARD_NAME:
            raise PermissionError(13, "Permission denied")
        return real_open(path, *args, **kwargs)

    with mock.patch.object(module.os, "open", refused):
        try:
            module._weak_acquire(root, 0, os.getpid())
        except module.LockBusyError as exc:
            assert module.GUARD_NAME in str(exc), str(exc)
        else:
            raise AssertionError("a stale lock was taken without the recovery guard")


def delete_frees_guard():
    real_unlink = Path.unlink
    for remove in (
        lambda locks, lock: module._weak_remove_own(locks, lock, "release", "d" * 32),
        module._weak_recover_stale,
    ):
        locks, lock = stale_lock(root / str(id(remove)))
        guard_was_free = []

        def unlink(path, *args, locks=locks, free=guard_was_free, **kwargs):
            if path.name == module.OWNER_NAME:
                with module._weak_recovery_guard(locks) as owned:
                    free.append(owned)
            return real_unlink(path, *args, **kwargs)

        with mock.patch.object(Path, "unlink", unlink):
            remove(locks, lock)
        assert guard_was_free == [True], "a slow delete would block the next owner"
        assert not lock.exists()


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
    "release-refused": release_refused,
    "failed-acquire-cleans-up": failed_acquire_cleans_up,
    "delete-frees-guard": delete_frees_guard,
    "claimed-owner-unreadable": claimed_owner_unreadable,
    "ownerless-acquire": ownerless_acquire,
    "guard-cannot-be-created": guard_cannot_be_created,
}[case]()
