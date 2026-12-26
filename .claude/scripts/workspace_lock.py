#!/usr/bin/env python3
"""Lease-based repository workspace mutation lock."""

from __future__ import annotations

import argparse
import json
import os
import stat
import sys
import time
import uuid
from collections.abc import Callable, Iterator
from contextlib import contextmanager, suppress
from dataclasses import dataclass
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from nase_script import utf8_stdio

try:
    import fcntl
except ImportError:  # pragma: no cover - exercised on non-Unix Python builds.
    fcntl = None

try:
    import msvcrt
except ImportError:
    msvcrt = None


STALE_AFTER_SECONDS = 10.0
# Platforms without fcntl get a path-based lock with the same API but no inode pinning
# or no-follow guarantees. It is the default on Windows, where nothing stronger exists
# for a lease that one process acquires and another releases; elsewhere it is opt-in.
WEAK_ENV = "NASE_WEAK_LOCK"
# Windows refuses to rename or delete a path while another process has it open. An owner
# that removes its own lock also waits this long for the recovery guard.
SHARING_RETRY_SECONDS = 5.0
_REPARSE_POINT = 0x400
LOCKS_NAME = ".nase-locks"
LOCK_NAME = "workspace-mutation.lock"
OWNER_NAME = "owner.json"
GUARD_NAME = "workspace-mutation.recovery.guard"
DIR_FD_SUPPORTED = all(
    function in os.supports_dir_fd
    for function in (os.open, os.mkdir, os.stat, os.rename, os.unlink, os.rmdir)
)
FD_INSPECTION_SUPPORTED = (
    os.stat in os.supports_follow_symlinks and os.listdir in os.supports_fd
)
# ponytail: one repo-wide lock; split by path only if measured contention matters.


class LockError(RuntimeError):
    pass


class LockBusyError(LockError):
    """The canonical lock is valid and currently owned by a live process."""


@dataclass(frozen=True)
class Lease:
    root: Path
    nonce: str

    @property
    def lock_dir(self) -> Path:
        return self.root / ".nase-locks" / "workspace-mutation.lock"


def _directory_flags() -> int:
    if not hasattr(os, "O_DIRECTORY") or not hasattr(os, "O_NOFOLLOW"):
        raise LockError("platform lacks required no-follow directory open support")
    return os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW


def _no_follow_flag() -> int:
    if not hasattr(os, "O_NOFOLLOW"):
        raise LockError("platform lacks required no-follow open support")
    return os.O_NOFOLLOW


def _require_fd_platform() -> None:
    if fcntl is None:
        raise LockError(
            "platform lacks required file locking support "
            f"(set {WEAK_ENV}=1 to opt into the weaker path-based lock)"
        )
    if not DIR_FD_SUPPORTED:
        raise LockError("platform lacks required dir_fd filesystem support")
    if not FD_INSPECTION_SUPPORTED:
        raise LockError("platform lacks required no-follow FD inspection support")


def _entry_metadata(
    parent_fd: int, name: str, label: str, *, missing_ok: bool = False
) -> os.stat_result | None:
    try:
        return os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    except FileNotFoundError:
        if missing_ok:
            return None
        raise LockError(f"{label} does not exist: {name}") from None
    except OSError as exc:
        raise LockError(f"{label} cannot be inspected: {name}: {exc}") from exc


def _entry_matches(parent_fd: int, name: str, expected: os.stat_result) -> bool:
    current = _entry_metadata(parent_fd, name, name, missing_ok=True)
    return bool(
        current is not None
        and current.st_dev == expected.st_dev
        and current.st_ino == expected.st_ino
        and stat.S_IFMT(current.st_mode) == stat.S_IFMT(expected.st_mode)
    )


def _open_child_directory(
    parent_fd: int, name: str, label: str
) -> tuple[int, os.stat_result]:
    expected = _entry_metadata(parent_fd, name, label)
    assert expected is not None
    if not stat.S_ISDIR(expected.st_mode):
        raise LockError(f"{label} is not a lexical directory: {name}")
    try:
        descriptor = os.open(name, _directory_flags(), dir_fd=parent_fd)
    except OSError as exc:
        raise LockError(f"{label} cannot be opened safely: {name}: {exc}") from exc
    opened = os.fstat(descriptor)
    if (
        not stat.S_ISDIR(opened.st_mode)
        or opened.st_dev != expected.st_dev
        or opened.st_ino != expected.st_ino
        or not _entry_matches(parent_fd, name, opened)
    ):
        os.close(descriptor)
        raise LockError(f"{label} changed while opening: {name}")
    return descriptor, opened


def _open_lock_roots(
    root: Path, *, create: bool
) -> tuple[int, os.stat_result, int, os.stat_result]:
    _require_fd_platform()
    try:
        root_fd = os.open(root, _directory_flags())
    except OSError as exc:
        raise LockError(
            f"repository root cannot be opened safely: {root}: {exc}"
        ) from exc
    root_metadata = os.fstat(root_fd)
    if not stat.S_ISDIR(root_metadata.st_mode):
        os.close(root_fd)
        raise LockError(f"repository root is not a directory: {root}")
    try:
        locks_metadata = _entry_metadata(
            root_fd, LOCKS_NAME, "lock parent", missing_ok=True
        )
        if locks_metadata is None:
            if not create:
                raise LockError(f"lock parent does not exist: {root / LOCKS_NAME}")
            try:
                os.mkdir(LOCKS_NAME, dir_fd=root_fd)
            except FileExistsError:
                pass
            except OSError as exc:
                raise LockError(f"lock parent cannot be created safely: {exc}") from exc
        locks_fd, locks_metadata = _open_child_directory(
            root_fd, LOCKS_NAME, "lock parent"
        )
    except Exception:
        os.close(root_fd)
        raise
    return root_fd, root_metadata, locks_fd, locks_metadata


def _open_regular_at(
    parent_fd: int,
    name: str,
    label: str,
    *,
    flags: int = os.O_RDONLY,
    missing_ok: bool = False,
) -> int | None:
    expected = _entry_metadata(parent_fd, name, label, missing_ok=missing_ok)
    if expected is None:
        return None
    if not stat.S_ISREG(expected.st_mode):
        raise LockError(f"{label} is not a lexical regular file: {name}")
    safe_flags = flags | getattr(os, "O_NONBLOCK", 0) | _no_follow_flag()
    try:
        descriptor = os.open(name, safe_flags, dir_fd=parent_fd)
    except OSError as exc:
        raise LockError(f"{label} cannot be opened safely: {name}: {exc}") from exc
    opened = os.fstat(descriptor)
    if (
        not stat.S_ISREG(opened.st_mode)
        or opened.st_dev != expected.st_dev
        or opened.st_ino != expected.st_ino
        or not _entry_matches(parent_fd, name, opened)
    ):
        os.close(descriptor)
        raise LockError(f"{label} changed while opening: {name}")
    return descriptor


def _open_recovery_guard_at(locks_fd: int) -> int:
    flags = (
        os.O_RDWR
        | os.O_CREAT
        | os.O_EXCL
        | getattr(os, "O_NONBLOCK", 0)
        | _no_follow_flag()
    )
    try:
        descriptor = os.open(GUARD_NAME, flags, 0o600, dir_fd=locks_fd)
    except FileExistsError:
        existing = _open_regular_at(
            locks_fd, GUARD_NAME, "recovery guard", flags=os.O_RDWR
        )
        assert existing is not None
        return existing
    except OSError as exc:
        raise LockError(f"recovery guard cannot be created safely: {exc}") from exc
    opened = os.fstat(descriptor)
    if not stat.S_ISREG(opened.st_mode) or not _entry_matches(
        locks_fd, GUARD_NAME, opened
    ):
        os.close(descriptor)
        raise LockError("recovery guard changed while creating")
    return descriptor


def _validate_lock_contents_at(lock_fd: int) -> None:
    try:
        children = os.listdir(lock_fd)
    except OSError as exc:
        raise LockError(f"workspace mutation lock cannot be listed: {exc}") from exc
    for child in children:
        if child != OWNER_NAME:
            raise LockError(f"workspace mutation lock has an unexpected entry: {child}")
        metadata = _entry_metadata(lock_fd, child, "workspace mutation lock owner")
        assert metadata is not None
        if not stat.S_ISREG(metadata.st_mode):
            raise LockError(
                "workspace mutation lock owner is not a lexical regular file"
            )


def _read_owner_record_at(
    lock_fd: int,
) -> tuple[dict[str, object] | None, os.stat_result] | None:
    descriptor = _open_regular_at(
        lock_fd,
        OWNER_NAME,
        "workspace mutation lock owner",
        missing_ok=True,
    )
    if descriptor is None:
        return None
    owner_metadata = os.fstat(descriptor)
    try:
        with os.fdopen(descriptor, "r", encoding="utf-8") as handle:
            data = json.load(handle)
    except (UnicodeError, json.JSONDecodeError):
        return None, owner_metadata
    except OSError as exc:
        raise LockError(f"lock owner cannot be read safely: {exc}") from exc
    return (data if isinstance(data, dict) else None), owner_metadata


def _read_owner_at(lock_fd: int) -> dict[str, object] | None:
    record = _read_owner_record_at(lock_fd)
    return record[0] if record is not None else None


def _claim_lock(locks_fd: int, expected: os.stat_result, tag: str) -> str:
    while True:
        claim_name = f"{LOCK_NAME}.{tag}-{uuid.uuid4().hex}"
        if (
            _entry_metadata(locks_fd, claim_name, f"{tag} claim", missing_ok=True)
            is None
        ):
            break
    if not _entry_matches(locks_fd, LOCK_NAME, expected):
        raise LockError(f"workspace mutation lock changed before {tag} claim")
    try:
        os.rename(
            LOCK_NAME,
            claim_name,
            src_dir_fd=locks_fd,
            dst_dir_fd=locks_fd,
        )
    except OSError as exc:
        raise LockError(
            f"workspace mutation lock cannot be claimed for {tag}: {exc}"
        ) from exc
    if not _entry_matches(locks_fd, claim_name, expected):
        raise LockError(
            f"{tag} claim does not match opened lock; preserved: {claim_name}"
        )
    return claim_name


def _quarantine_stale_at(
    root_fd: int,
    locks_fd: int,
    locks_metadata: os.stat_result,
) -> bool:
    if not _entry_matches(root_fd, LOCKS_NAME, locks_metadata):
        raise LockError("lock parent changed before stale recovery")
    guard_fd = _open_recovery_guard_at(locks_fd)
    try:
        fcntl.flock(guard_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(guard_fd)
        return False
    lock_fd: int | None = None
    try:
        guard_metadata = os.fstat(guard_fd)
        if not _entry_matches(locks_fd, GUARD_NAME, guard_metadata):
            raise LockError("recovery guard changed after flock")
        if not _entry_matches(root_fd, LOCKS_NAME, locks_metadata):
            raise LockError("lock parent changed during stale recovery")
        current = _entry_metadata(
            locks_fd, LOCK_NAME, "workspace mutation lock", missing_ok=True
        )
        if current is None:
            return True
        try:
            lock_fd, lock_metadata = _open_child_directory(
                locks_fd, LOCK_NAME, "workspace mutation lock"
            )
            _validate_lock_contents_at(lock_fd)
            owner = _read_owner_at(lock_fd)
        except LockError:
            # Release renames the lock before removing owner.json. A waiter
            # can lose either path mid-inspection. Retry only a departed lock.
            if not _entry_matches(locks_fd, LOCK_NAME, current):
                return False
            raise
        age = time.time() - os.fstat(lock_fd).st_mtime
        pid = owner.get("pid") if owner else None
        if age <= STALE_AFTER_SECONDS or pid_alive(pid):
            return False
        if (
            not _entry_matches(root_fd, LOCKS_NAME, locks_metadata)
            or not _entry_matches(locks_fd, LOCK_NAME, lock_metadata)
            or not _entry_matches(locks_fd, GUARD_NAME, guard_metadata)
        ):
            raise LockError("lock path changed before stale quarantine")
        stale_name = _claim_lock(locks_fd, lock_metadata, "stale")
        _validate_lock_contents_at(lock_fd)
        owner_fd = _open_regular_at(
            lock_fd,
            OWNER_NAME,
            "quarantined lock owner",
            missing_ok=True,
        )
        if owner_fd is not None:
            os.close(owner_fd)
            try:
                os.unlink(OWNER_NAME, dir_fd=lock_fd)
            except OSError as exc:
                raise LockError(
                    f"quarantined lock owner cannot be removed: {exc}"
                ) from exc
        if not _entry_matches(locks_fd, stale_name, lock_metadata):
            raise LockError("stale lock changed before removal")
        try:
            os.rmdir(stale_name, dir_fd=locks_fd)
        except OSError as exc:
            raise LockError(f"quarantined lock cannot be removed: {exc}") from exc
        return True
    finally:
        if lock_fd is not None:
            os.close(lock_fd)
        fcntl.flock(guard_fd, fcntl.LOCK_UN)
        os.close(guard_fd)


def _windows_pid_alive(pid: int) -> bool:
    # os.kill(pid, 0) is CTRL_C_EVENT on Windows, so probe with OpenProcess instead.
    import ctypes
    from ctypes import wintypes

    # A process that exits with code 259 (STILL_ACTIVE) must not read as alive, so
    # test the process handle's signaled state instead of the exit code. A reused PID
    # is a known limit: the owner file cannot tell the old process from the new one.
    access = 0x1000 | 0x100000  # QUERY_LIMITED_INFORMATION | SYNCHRONIZE
    wait_timeout = 0x102
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
    kernel32.OpenProcess.restype = wintypes.HANDLE
    kernel32.WaitForSingleObject.argtypes = [wintypes.HANDLE, wintypes.DWORD]
    kernel32.WaitForSingleObject.restype = wintypes.DWORD
    kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    handle = kernel32.OpenProcess(access, False, pid)
    if not handle:
        # Access denied still means the process exists.
        return ctypes.get_last_error() == 5
    try:
        return kernel32.WaitForSingleObject(handle, 0) == wait_timeout
    finally:
        kernel32.CloseHandle(handle)


def pid_alive(pid: object) -> bool:
    if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 0:
        return False
    if sys.platform == "win32":
        try:
            return _windows_pid_alive(pid)
        except (OSError, OverflowError, ValueError):
            return False
    try:
        os.kill(pid, 0)
    except PermissionError:
        return True
    except (OSError, OverflowError, ValueError):
        return False
    return True


def _valid_nonce(value: object) -> bool:
    return bool(
        isinstance(value, str)
        and len(value) == 32
        and all(character in "0123456789abcdef" for character in value)
    )


def _positive_pid(value: str) -> int:
    pid = int(value)
    if pid <= 0:
        raise argparse.ArgumentTypeError("owner PID must be greater than zero")
    return pid


def _cleanup_created_lock(
    locks_fd: int, lock_fd: int, lock_metadata: os.stat_result
) -> None:
    if not _entry_matches(locks_fd, LOCK_NAME, lock_metadata):
        return
    claim_name = _claim_lock(locks_fd, lock_metadata, "acquire-failed")
    owner_fd = _open_regular_at(
        lock_fd,
        OWNER_NAME,
        "workspace mutation lock owner",
        missing_ok=True,
    )
    if owner_fd is not None:
        os.close(owner_fd)
        os.unlink(OWNER_NAME, dir_fd=lock_fd)
    if not _entry_matches(locks_fd, claim_name, lock_metadata):
        raise LockError("failed acquisition claim changed during cleanup")
    os.rmdir(claim_name, dir_fd=locks_fd)


def _weak_mode() -> bool:
    return fcntl is None and (
        sys.platform == "win32" or os.environ.get(WEAK_ENV) == "1"
    )


def _retry_sharing(action: Callable[[], object]) -> None:
    deadline = time.monotonic() + SHARING_RETRY_SECONDS
    while True:
        try:
            action()
            return
        except PermissionError:
            if time.monotonic() >= deadline:
                raise
            time.sleep(0.02)


def _is_link_like(path: Path) -> bool:
    try:
        metadata = path.lstat()
    except FileNotFoundError:
        return False
    return stat.S_ISLNK(metadata.st_mode) or bool(
        getattr(metadata, "st_file_attributes", 0) & _REPARSE_POINT
    )


def _weak_dirs(root: Path, *, create: bool) -> tuple[Path, Path]:
    locks = root / LOCKS_NAME
    if _is_link_like(locks):
        raise LockError("lock parent is a link")
    if create:
        try:
            locks.mkdir(exist_ok=True)
        except OSError as exc:
            raise LockError(f"lock parent cannot be created: {exc}") from exc
    elif not locks.is_dir():
        raise LockError(f"lock parent does not exist: {locks}")
    return locks, locks / LOCK_NAME


def _weak_load_owner(lock: Path) -> dict[str, object] | None:
    """None when the owner file is missing or invalid; other read errors are raised."""
    try:
        data = json.loads((lock / OWNER_NAME).read_text(encoding="utf-8"))
    except (FileNotFoundError, UnicodeError, json.JSONDecodeError):
        return None
    return data if isinstance(data, dict) else None


def _weak_read_owner(lock: Path) -> dict[str, object] | None:
    try:
        return _weak_load_owner(lock)
    except OSError:
        return None


def _weak_identity(lock: Path) -> tuple[int, int] | None:
    try:
        metadata = lock.stat()
    except OSError:
        return None
    return metadata.st_dev, metadata.st_ino


def _weak_claim(locks: Path, lock: Path, tag: str) -> Path:
    """Rename the lock directory out of the way, in one attempt.

    The caller's owner check holds only while it keeps the recovery guard, so a retry
    has to check the owner again: it could land on the live lock that replaced this one.
    """
    claim = locks / f"{LOCK_NAME}.{tag}-{uuid.uuid4().hex}"
    lock.rename(claim)
    return claim


def _weak_keep_claim(
    claim: Path, lock: Path, nonce: object, checked: tuple[int, int] | None
) -> bool:
    """True when the claim is the lock that the caller checked; else put it back.

    `checked` identifies the directory that carried `nonce`. It decides when the owner
    file cannot be read, because the lock path is free until this returns: a retry would
    let another process take it.
    """
    try:
        kept = (_weak_load_owner(claim) or {}).get("nonce") == nonce
    except OSError:
        kept = (
            nonce is not None
            and checked is not None
            and checked == _weak_identity(claim)
        )
    if not kept:
        try:
            _retry_sharing(lambda: claim.rename(lock))
        except OSError as exc:
            raise LockError(
                f"a live lock was claimed by mistake and preserved: {claim}"
            ) from exc
    return kept


def _weak_delete_claim(claim: Path) -> None:
    """Call this without the recovery guard: a slow delete must not block other owners."""
    with suppress(OSError):
        _retry_sharing((claim / OWNER_NAME).unlink)
    try:
        _retry_sharing(claim.rmdir)
    except OSError as exc:
        raise LockError(f"claimed lock cannot be removed, preserved: {claim}") from exc


@contextmanager
def _weak_recovery_guard(locks: Path) -> Iterator[bool]:
    """True while this process alone may remove a lock; False when another one is.

    Without `msvcrt` (NASE_WEAK_LOCK=1 on a Unix build that lacks `fcntl`) there is
    nothing to lock with, so it is always True and removal stays unguarded.
    """
    if msvcrt is None:
        yield True
        return
    guard = locks / GUARD_NAME
    if _is_link_like(guard):
        raise LockError("recovery guard is a link")
    try:
        descriptor = os.open(guard, os.O_RDWR | os.O_CREAT, 0o600)
    except OSError:
        yield False
        return
    owned = False
    try:
        with suppress(OSError):
            msvcrt.locking(descriptor, msvcrt.LK_NBLCK, 1)
            owned = True
        yield owned
    finally:
        if owned:
            with suppress(OSError):
                msvcrt.locking(descriptor, msvcrt.LK_UNLCK, 1)
        os.close(descriptor)


def _weak_guard_problem(locks: Path) -> str:
    """Say why recovery cannot run at all, which waiting longer does not fix."""
    if msvcrt is None:
        return ""
    guard = locks / GUARD_NAME
    try:
        os.close(os.open(guard, os.O_RDWR | os.O_CREAT, 0o600))
    except OSError as exc:
        return f"; recovery guard cannot be opened: {guard} ({exc.strerror})"
    return ""


def _weak_recover_stale(locks: Path, lock: Path) -> bool:
    with _weak_recovery_guard(locks) as owned:
        if not owned:
            return False
        try:
            checked = _weak_identity(lock)
            owner = _weak_load_owner(lock) or {}
            if pid_alive(owner.get("pid")):
                return False
            # Read the age last: a live owner can release while it is judged, and the
            # lock that replaces its own is then fresh.
            age = time.time() - lock.stat().st_mtime
            if age <= STALE_AFTER_SECONDS:
                return False
            claim = _weak_claim(locks, lock, "stale")
        except OSError:
            return False
    if not _weak_keep_claim(claim, lock, owner.get("nonce"), checked):
        return False
    _weak_delete_claim(claim)
    return True


def _weak_remove_own(
    locks: Path,
    lock: Path,
    tag: str,
    nonce: str,
    created: tuple[int, int] | None = None,
) -> None:
    """Remove the lock that carries `nonce`, and never touch one that does not.

    `created` identifies the directory that the caller made, so a lock whose owner file
    was never completed can still be told from another owner's.

    Only recovery can replace a lock behind its owner's back, so holding the recovery
    guard keeps the lock the same between the owner check and the rename.
    """
    deadline = time.monotonic() + SHARING_RETRY_SECONDS
    while True:
        claim = None
        problem = f"recovery guard is busy or cannot be opened: {locks / GUARD_NAME}"
        with _weak_recovery_guard(locks) as owned:
            if owned:
                try:
                    checked = _weak_identity(lock)
                    owner = _weak_load_owner(lock)
                    found = (owner or {}).get("nonce")
                    unfinished = (
                        owner is None
                        and created is not None
                        and created == checked
                    )
                    if found != nonce and not unfinished:
                        raise LockError("workspace mutation lock ownership changed")
                    claim = _weak_claim(locks, lock, tag)
                except OSError as exc:
                    problem = f"workspace mutation lock cannot be claimed: {exc}"
        if claim is not None:
            if not _weak_keep_claim(claim, lock, found, checked):
                raise LockError("workspace mutation lock changed before release claim")
            _weak_delete_claim(claim)
            return
        if time.monotonic() >= deadline:
            raise LockError(problem)
        time.sleep(0.02)


_WEAK_WARNED: list[bool] = []


def _weak_acquire(root: Path, timeout_ms: int, pid: int) -> Lease:
    if not _WEAK_WARNED and sys.platform != "win32":
        _WEAK_WARNED.append(True)
        print(
            f"WARNING: {WEAK_ENV}=1: using the path-based workspace lock, which "
            "lacks inode pinning and no-follow checks; a crashed holder blocks "
            f"writers for up to {STALE_AFTER_SECONDS:.0f}s",
            file=sys.stderr,
        )
    locks, lock = _weak_dirs(root, create=True)
    deadline = time.monotonic() + max(timeout_ms, 0) / 1000
    nonce = uuid.uuid4().hex
    reclaimed = False
    while True:
        try:
            lock.mkdir()
        except PermissionError as exc:
            # A directory that another process is still deleting refuses to be recreated.
            if time.monotonic() >= deadline:
                raise LockError(f"workspace mutation lock cannot be created: {exc}") from exc
            time.sleep(0.05)
            continue
        except FileExistsError:
            # Removing a stale lock can outlast the timeout, so the first removal
            # always gets one more attempt at the lock.
            if _weak_recover_stale(locks, lock) and not reclaimed:
                reclaimed = True
                continue
            if time.monotonic() >= deadline:
                raise LockBusyError(
                    f"workspace mutation lock is busy{_weak_guard_problem(locks)}"
                ) from None
            time.sleep(0.05)
            continue
        except OSError as exc:
            raise LockError(f"workspace mutation lock cannot be created: {exc}") from exc
        owner = {
            "pid": pid,
            "nonce": nonce,
            "created_at": time.time(),
            "root": str(root),
        }
        created = None
        try:
            created = _weak_identity(lock)
            with open(lock / OWNER_NAME, "x", encoding="utf-8") as handle:
                json.dump(owner, handle, sort_keys=True)
                handle.flush()
                os.fsync(handle.fileno())
            verified = _weak_read_owner(lock)
            if not verified or verified.get("nonce") != nonce:
                raise LockError("lock path changed before acquisition completed")
        except (LockError, OSError) as exc:
            with suppress(LockError, OSError):
                _weak_remove_own(locks, lock, "acquire-failed", nonce, created)
            if isinstance(exc, LockError):
                raise
            raise LockError(f"lock owner cannot be created: {exc}") from exc
        return Lease(root=root, nonce=nonce)


def _weak_release(lease: Lease, root: Path) -> None:
    locks, lock = _weak_dirs(root, create=False)
    _weak_remove_own(locks, lock, f"release-{lease.nonce}", lease.nonce)


def acquire(root: Path, timeout_ms: int, owner_pid: int | None = None) -> Lease:
    root = root.expanduser().resolve()
    effective_pid = owner_pid if owner_pid is not None else os.getpid()
    if effective_pid <= 0:
        raise LockError("workspace mutation lock owner PID must be greater than zero")
    if _weak_mode():
        return _weak_acquire(root, timeout_ms, effective_pid)
    root_fd, _, locks_fd, locks_metadata = _open_lock_roots(root, create=True)
    deadline = time.monotonic() + max(timeout_ms, 0) / 1000
    nonce = uuid.uuid4().hex
    reclaimed = False
    try:
        while True:
            if not _entry_matches(root_fd, LOCKS_NAME, locks_metadata):
                raise LockError("lock parent changed before acquisition")
            try:
                os.mkdir(LOCK_NAME, dir_fd=locks_fd)
            except FileExistsError:
                # As in _weak_acquire: the first removal gets one more attempt.
                if (
                    _quarantine_stale_at(root_fd, locks_fd, locks_metadata)
                    and not reclaimed
                ):
                    reclaimed = True
                    continue
                if time.monotonic() >= deadline:
                    raise LockBusyError("workspace mutation lock is busy") from None
                time.sleep(0.05)
                continue
            except OSError as exc:
                raise LockError(
                    f"workspace mutation lock cannot be created: {exc}"
                ) from exc
            lock_fd, lock_metadata = _open_child_directory(
                locks_fd, LOCK_NAME, "workspace mutation lock"
            )
            owner = {
                "pid": effective_pid,
                "nonce": nonce,
                "created_at": time.time(),
                "root": str(root),
            }
            try:
                flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | _no_follow_flag()
                owner_fd = os.open(OWNER_NAME, flags, 0o600, dir_fd=lock_fd)
                with os.fdopen(owner_fd, "w", encoding="utf-8") as handle:
                    json.dump(owner, handle, sort_keys=True)
                    handle.flush()
                    os.fsync(handle.fileno())
                verified_owner = _read_owner_at(lock_fd)
                if (
                    not _entry_matches(root_fd, LOCKS_NAME, locks_metadata)
                    or not _entry_matches(locks_fd, LOCK_NAME, lock_metadata)
                    or not verified_owner
                    or verified_owner.get("nonce") != nonce
                ):
                    raise LockError("lock path changed before acquisition completed")
            except (LockError, OSError) as exc:
                with suppress(LockError, OSError):
                    _cleanup_created_lock(locks_fd, lock_fd, lock_metadata)
                if isinstance(exc, LockError):
                    raise
                raise LockError(f"lock owner cannot be created safely: {exc}") from exc
            finally:
                os.close(lock_fd)
            return Lease(root=root, nonce=nonce)
    finally:
        os.close(locks_fd)
        os.close(root_fd)


def release(lease: Lease) -> None:
    root = lease.root.expanduser().resolve()
    if not _valid_nonce(lease.nonce):
        raise LockError("workspace mutation lock nonce is invalid")
    if _weak_mode():
        return _weak_release(lease, root)
    root_fd, _, locks_fd, locks_metadata = _open_lock_roots(root, create=False)
    lock_fd: int | None = None
    try:
        lock_fd, lock_metadata = _open_child_directory(
            locks_fd, LOCK_NAME, "workspace mutation lock"
        )
        _validate_lock_contents_at(lock_fd)
        owner_record = _read_owner_record_at(lock_fd)
        if owner_record is None:
            raise LockError("workspace mutation lock ownership changed")
        owner, owner_metadata = owner_record
        if not owner or owner.get("nonce") != lease.nonce:
            raise LockError("workspace mutation lock ownership changed")
        if (
            not _entry_matches(root_fd, LOCKS_NAME, locks_metadata)
            or not _entry_matches(locks_fd, LOCK_NAME, lock_metadata)
            or not _entry_matches(lock_fd, OWNER_NAME, owner_metadata)
        ):
            raise LockError("workspace mutation lock changed before release")
        if not _entry_matches(
            root_fd, LOCKS_NAME, locks_metadata
        ) or not _entry_matches(locks_fd, LOCK_NAME, lock_metadata):
            raise LockError("workspace mutation lock changed before release claim")
        claim_name = _claim_lock(locks_fd, lock_metadata, f"release-{lease.nonce}")
        try:
            os.unlink(OWNER_NAME, dir_fd=lock_fd)
        except OSError as exc:
            raise LockError(
                f"workspace mutation lock owner cannot be removed: {exc}"
            ) from exc
        if not _entry_matches(locks_fd, claim_name, lock_metadata):
            raise LockError("workspace mutation lock claim changed during release")
        try:
            os.rmdir(claim_name, dir_fd=locks_fd)
        except OSError as exc:
            raise LockError(
                f"workspace mutation lock cannot be released: {exc}"
            ) from exc
        if _entry_metadata(
            locks_fd, claim_name, "workspace mutation lock claim", missing_ok=True
        ) is not None or not _entry_matches(root_fd, LOCKS_NAME, locks_metadata):
            raise LockError("workspace mutation lock path changed after release")
    finally:
        if lock_fd is not None:
            os.close(lock_fd)
        os.close(locks_fd)
        os.close(root_fd)


@contextmanager
def held(root: Path, timeout_ms: int = 5000) -> Iterator[Lease]:
    lease = acquire(root, timeout_ms)
    try:
        yield lease
    finally:
        release(lease)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    acquire_parser = sub.add_parser("acquire")
    acquire_parser.add_argument("--root", required=True)
    acquire_parser.add_argument("--timeout-ms", type=int, default=5000)
    acquire_parser.add_argument("--owner-pid", type=_positive_pid, required=True)
    release_parser = sub.add_parser("release")
    release_parser.add_argument("--root", required=True)
    release_parser.add_argument("--nonce", required=True)
    args = parser.parse_args()
    try:
        if args.command == "acquire":
            lease = acquire(Path(args.root), args.timeout_ms, owner_pid=args.owner_pid)
            print(json.dumps({"nonce": lease.nonce, "lock_dir": str(lease.lock_dir)}))
        else:
            release(Lease(Path(args.root).expanduser().resolve(), args.nonce))
    except LockError as exc:
        print(str(exc), file=sys.stderr)
        return 5
    return 0


if __name__ == "__main__":
    utf8_stdio()
    raise SystemExit(main())
