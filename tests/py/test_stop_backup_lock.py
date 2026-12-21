"""Unit tests for the stop-backup lock's stale-owner re-read.

The end-to-end suites drive real runs; this pins the interleaving where the
owner pid dies between the first read and the reclaim decision, which a black
box run cannot stage deterministically.
"""
import importlib.util
import sys
from pathlib import Path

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
