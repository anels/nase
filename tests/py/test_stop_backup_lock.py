"""Unit tests for the stop-backup lock's stale-owner re-read and its error handling.

The end-to-end suites drive real runs; this pins the interleaving where the
owner pid dies between the first read and the reclaim decision, and the errors
a target can answer with, which a black box run cannot stage deterministically.
"""
import importlib.util
import os
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location(
    "stop_backup", ROOT / ".claude/hooks/stop-backup.py"
)
stop_backup = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
sys.modules["stop_backup"] = stop_backup  # @dataclass looks its module up here
SPEC.loader.exec_module(stop_backup)


def make_lock(tmp_path: Path, pid_text: str) -> tuple[Path, Path]:
    lock_dir = tmp_path / ".backup-lock"
    lock_dir.mkdir()
    lock_pid = lock_dir / "pid"
    lock_pid.write_text(pid_text, encoding="utf-8")
    return lock_dir, lock_pid


def test_owner_dying_during_check_is_not_reclaimed(tmp_path, monkeypatch):
    lock_dir, lock_pid = make_lock(tmp_path, "111\n")
    calls = {"n": 0}

    def fake_alive(_pid: int) -> bool:
        calls["n"] += 1
        if calls["n"] == 1:
            # The owner died and a fresh run took the lock between read and check.
            lock_pid.write_text("222\n", encoding="utf-8")
        return False

    monkeypatch.setattr(stop_backup, "pid_alive", fake_alive)
    backup = object.__new__(stop_backup.Backup)
    assert backup.lock_is_stale(lock_dir, lock_pid) is False


def test_dead_owner_with_unchanged_pid_is_stale(tmp_path, monkeypatch):
    lock_dir, lock_pid = make_lock(tmp_path, "111\n")
    monkeypatch.setattr(stop_backup, "pid_alive", lambda _pid: False)
    backup = object.__new__(stop_backup.Backup)
    assert backup.lock_is_stale(lock_dir, lock_pid) is True


def test_live_owner_is_not_stale(tmp_path, monkeypatch):
    lock_dir, lock_pid = make_lock(tmp_path, "111\n")
    monkeypatch.setattr(stop_backup, "pid_alive", lambda _pid: True)
    backup = object.__new__(stop_backup.Backup)
    assert backup.lock_is_stale(lock_dir, lock_pid) is False


LOCK_NAME = ".backup-lock"
RECLAIM_NAME = ".backup-lock.reclaim"
DEAD_PID = "2147483644\n"
IN_PROGRESS = "another backup is already in progress"


@pytest.fixture
def workspace(tmp_path, monkeypatch):
    """A workspace that is ready to back up, whose run stops once it holds the lock."""
    target = tmp_path / "target"
    target.mkdir()
    (tmp_path / "workspace").mkdir()
    (tmp_path / "workspace/context.md").write_text("notes\n", encoding="utf-8")
    (tmp_path / "tests").mkdir()
    (tmp_path / "tests/check-local-sensitive-artifacts.sh").touch()
    (tmp_path / ".local-paths").write_text(f"backup-target={target}\n", encoding="utf-8")
    (tmp_path / "home").mkdir()
    monkeypatch.setenv("NASE_ROOT", str(tmp_path))
    monkeypatch.setenv("HOME", str(tmp_path / "home"))
    monkeypatch.setattr(stop_backup, "LOCK_RETRY_SECONDS", 0.2)
    monkeypatch.setattr(stop_backup.atexit, "register", lambda _callback: None)
    monkeypatch.setattr(stop_backup, "PHASES", (lambda _run: 0,))
    return tmp_path


def run_hook() -> int:
    try:
        return stop_backup.main()
    except SystemExit as error:
        return error.code


def status(workspace: Path) -> str:
    status_file = workspace / "workspace/logs/.backup-status"
    return status_file.read_text(encoding="utf-8") if status_file.is_file() else ""


def fail_calls(monkeypatch, function: str, name: str, error: OSError, times: int | None = None):
    """Make os.{function} raise `error` for a path called `name`, `times` times or always."""
    real = getattr(os, function)
    calls = {"n": 0}

    def fake(path, *args, **kwargs):
        if Path(path).name == name and (times is None or calls["n"] < times):
            calls["n"] += 1
            raise error
        return real(path, *args, **kwargs)

    monkeypatch.setattr(os, function, fake)
    return calls


def stale_lock(target: Path) -> Path:
    lock_dir, _ = make_lock(target, DEAD_PID)
    return lock_dir


def assert_lock_error(workspace: Path, code: int) -> None:
    assert code == 1
    assert "[ERROR] cannot create the backup lock in " in status(workspace)
    assert IN_PROGRESS not in status(workspace)


def test_lock_folder_that_cannot_be_created_fails_the_backup(workspace, monkeypatch):
    fail_calls(monkeypatch, "mkdir", LOCK_NAME, PermissionError(13, "access denied"))
    assert_lock_error(workspace, run_hook())
    assert "access denied" in status(workspace)


def test_lock_folder_still_being_deleted_is_retried(workspace, monkeypatch):
    calls = fail_calls(monkeypatch, "mkdir", LOCK_NAME, PermissionError(13, "busy"), times=2)
    assert run_hook() == 0
    assert calls["n"] == 2
    assert status(workspace) == ""
    pid_text = (workspace / "target" / LOCK_NAME / "pid").read_text(encoding="utf-8")
    assert pid_text.strip() == str(os.getpid())


def test_held_lock_is_still_in_progress(workspace):
    (workspace / "target" / LOCK_NAME).mkdir()
    assert run_hook() == 0
    assert IN_PROGRESS in status(workspace)


def test_pid_file_that_cannot_be_written_removes_the_lock_folder(workspace, monkeypatch):
    fail_calls(monkeypatch, "open", "pid", PermissionError(13, "access denied"))
    assert_lock_error(workspace, run_hook())
    assert not (workspace / "target" / LOCK_NAME).exists()


def test_pid_write_error_is_not_read_as_a_held_lock(workspace, monkeypatch):
    real_fdopen = os.fdopen

    class FullDisk:
        def __init__(self, handle):
            self.handle = handle

        def __enter__(self):
            return self

        def __exit__(self, *_exc):
            self.handle.close()

        def write(self, _text):
            raise OSError(28, "no space left on device")

    monkeypatch.setattr(os, "fdopen", lambda *args, **kwargs: FullDisk(real_fdopen(*args, **kwargs)))
    code = run_hook()
    monkeypatch.undo()
    assert_lock_error(workspace, code)
    assert not (workspace / "target" / LOCK_NAME).exists()


def test_lock_folder_removed_by_another_run_is_in_progress(workspace, monkeypatch):
    fail_calls(monkeypatch, "open", "pid", FileNotFoundError(2, "gone"))
    assert run_hook() == 0
    assert IN_PROGRESS in status(workspace)
    assert "[ERROR]" not in status(workspace)


def test_failed_run_keeps_a_lock_another_run_put_in_its_place(workspace, monkeypatch):
    real_open = os.open
    lock_dir = workspace / "target" / LOCK_NAME

    def fake_open(path, *args, **kwargs):
        if Path(path) == lock_dir / "pid":
            if not (lock_dir / "pid").exists():
                os.close(real_open(path, os.O_WRONLY | os.O_CREAT, 0o644))
            raise PermissionError(13, "access denied")
        return real_open(path, *args, **kwargs)

    monkeypatch.setattr(os, "open", fake_open)
    assert_lock_error(workspace, run_hook())
    assert (lock_dir / "pid").exists()


def test_reclaim_file_that_cannot_be_written_keeps_the_stale_lock(workspace, monkeypatch):
    lock_dir = stale_lock(workspace / "target")
    fail_calls(monkeypatch, "open", RECLAIM_NAME, PermissionError(13, "access denied"))
    assert_lock_error(workspace, run_hook())
    assert (lock_dir / "pid").read_text(encoding="utf-8") == DEAD_PID


def test_stale_lock_that_cannot_be_deleted_is_an_error(workspace, monkeypatch):
    lock_dir = stale_lock(workspace / "target")
    fail_calls(monkeypatch, "unlink", "pid", PermissionError(13, "access denied"))
    assert_lock_error(workspace, run_hook())
    assert (lock_dir / "pid").read_text(encoding="utf-8") == DEAD_PID
    assert not (workspace / "target" / RECLAIM_NAME).exists()


def test_failed_reclaim_removes_its_reclaim_file(workspace, monkeypatch):
    lock_dir = stale_lock(workspace / "target")
    real_mkdir = os.mkdir

    def fake_mkdir(path, *args, **kwargs):
        if Path(path) == lock_dir and not lock_dir.exists():
            raise PermissionError(13, "access denied")
        return real_mkdir(path, *args, **kwargs)

    monkeypatch.setattr(os, "mkdir", fake_mkdir)
    assert_lock_error(workspace, run_hook())
    assert not (workspace / "target" / RECLAIM_NAME).exists()


def test_failed_reclaim_keeps_a_new_empty_lock_folder(workspace, monkeypatch):
    lock_dir = stale_lock(workspace / "target")
    real_mkdir = os.mkdir

    def fake_mkdir(path, *args, **kwargs):
        if Path(path) == lock_dir and not (lock_dir / "pid").exists():
            if not lock_dir.exists():
                real_mkdir(path, *args, **kwargs)  # another run, before it writes its pid
            raise PermissionError(13, "access denied")
        return real_mkdir(path, *args, **kwargs)

    monkeypatch.setattr(os, "mkdir", fake_mkdir)
    assert_lock_error(workspace, run_hook())
    assert lock_dir.is_dir()


def test_missing_parent_folder_is_not_retried():
    calls = []

    def create():
        calls.append(1)
        raise FileNotFoundError(2, "gone")

    with pytest.raises(FileNotFoundError):
        stop_backup.create_unless_present(create)
    assert len(calls) == 1


def test_reclaim_folder_of_an_older_hook_is_in_progress(workspace):
    lock_dir = stale_lock(workspace / "target")
    (workspace / "target" / RECLAIM_NAME).mkdir()
    assert run_hook() == 0
    assert IN_PROGRESS in status(workspace)
    assert (lock_dir / "pid").is_file()
