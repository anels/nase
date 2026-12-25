"""Unit tests for how the stop-backup hook behaves when a step goes wrong.

The end-to-end suites drive real runs; these stage failures a black box run cannot:
an exception inside a phase, a target that stores wrong bytes, and an old archive
that refuses to be deleted.
"""
import importlib.util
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

NEW_ARCHIVE = "nase-backup-20260105-000000.zip"
OLD_ARCHIVES = [f"nase-backup-2026010{day}-000000.zip" for day in (1, 2, 3, 4)]
ARCHIVE_BYTES = b"validated archive bytes"


@pytest.fixture
def backup(tmp_path, monkeypatch):
    monkeypatch.setenv("NASE_ROOT", str(tmp_path))
    monkeypatch.setattr(stop_backup.atexit, "register", lambda _callback: None)
    monkeypatch.setattr(stop_backup.Backup, "human_size", staticmethod(lambda _path: "1K"))
    return stop_backup.Backup()


def status_lines(backup) -> list[str]:
    if not backup.status_file.is_file():
        return []
    return backup.status_file.read_text(encoding="utf-8").splitlines()


def levels(lines: list[str]) -> list[str]:
    return [line.split("[", 1)[1].split("]", 1)[0] for line in lines]


def raising(name: str, error: BaseException):
    def phase(_arg):
        raise error

    phase.__name__ = name
    return phase


def test_exception_in_a_phase_is_recorded(backup, monkeypatch, capsys):
    monkeypatch.setattr(stop_backup, "_prepare", lambda _backup: object())
    monkeypatch.setattr(
        stop_backup, "PHASES", (raising("_archive", RuntimeError("private note text")),)
    )

    assert stop_backup.main() == 1

    lines = status_lines(backup)
    assert len(lines) == 1
    assert lines[0].endswith("[ERROR] backup failed in archive: RuntimeError")
    assert "private note text" in capsys.readouterr().err


def test_exception_in_prepare_is_recorded(backup, monkeypatch):
    monkeypatch.setattr(stop_backup, "_prepare", raising("_prepare", KeyError("private")))

    assert stop_backup.main() == 1

    lines = status_lines(backup)
    assert len(lines) == 1
    assert lines[0].endswith("[ERROR] backup failed in prepare: KeyError")


@pytest.mark.parametrize("code", [0, 1])
def test_deliberate_exit_keeps_its_code_and_logs_nothing(backup, monkeypatch, code):
    monkeypatch.setattr(stop_backup, "_prepare", raising("_prepare", SystemExit(code)))

    with pytest.raises(SystemExit) as exit_info:
        stop_backup.main()

    assert exit_info.value.code == code
    assert status_lines(backup) == []


def test_failure_to_log_the_crash_is_visible_on_stderr(backup, monkeypatch, capsys):
    backup.status_file.mkdir(parents=True)
    monkeypatch.setattr(stop_backup, "_prepare", raising("_prepare", KeyError("first failure")))

    assert stop_backup.main() == 1

    stderr = capsys.readouterr().err
    assert "first failure" in stderr
    assert ".backup-status" in stderr


def test_crash_is_recorded_when_stderr_is_closed(backup, monkeypatch):
    class BrokenPipe:
        def write(self, _text):
            raise BrokenPipeError(32, "broken pipe")

    monkeypatch.setattr(stop_backup, "_prepare", raising("_prepare", KeyError("private")))
    monkeypatch.setattr(sys, "stderr", BrokenPipe())

    assert stop_backup.main() == 1
    assert levels(status_lines(backup)) == ["ERROR"]


@pytest.fixture
def publish_run(backup, tmp_path, monkeypatch):
    """A run that is ready to publish, against a target that holds four older archives."""
    target = tmp_path / "target"
    snapshot = tmp_path / "snapshot"
    target.mkdir()
    snapshot.mkdir()
    for name in OLD_ARCHIVES:
        (target / name).write_bytes(ARCHIVE_BYTES)
    run = stop_backup.Run(
        backup=backup,
        local_paths=tmp_path / ".local-paths",
        source=tmp_path / "workspace",
        target=target,
        sensitive_scan=tmp_path / "unused.sh",
    )
    run.zip_name = NEW_ARCHIVE
    run.zip_path = target / NEW_ARCHIVE
    run.local_zip = snapshot / NEW_ARCHIVE
    run.local_zip.write_bytes(ARCHIVE_BYTES)
    run.state_file = tmp_path / ".nase-backup-state"
    run.content_fingerprint = "f" * 64
    run.retention = "count:1"
    run.retention_count = 1
    run.retention_days = None
    run.retention_cutoff = None
    monkeypatch.setattr(stop_backup, "_prepare", lambda _backup: run)
    monkeypatch.setattr(stop_backup, "PHASES", (stop_backup._publish, stop_backup._retention))
    return run


def archives(run) -> list[str]:
    return sorted(path.name for path in run.target.glob("nase-backup-*.zip"))


def test_matching_archive_is_recorded_and_retention_runs(publish_run):
    assert stop_backup.main() == 0

    assert archives(publish_run) == [NEW_ARCHIVE]
    assert f"last-archive={NEW_ARCHIVE}" in publish_run.state_file.read_text(encoding="utf-8")
    assert levels(status_lines(publish_run.backup)) == ["OK", "OK"]


def store_wrong_bytes(monkeypatch):
    monkeypatch.setattr(
        stop_backup.shutil,
        "copyfileobj",
        lambda _src, dst, _length=0: dst.write(ARCHIVE_BYTES[::-1]),
    )


def test_copy_with_wrong_bytes_is_never_published(publish_run, monkeypatch):
    store_wrong_bytes(monkeypatch)

    assert stop_backup.main() == 1

    assert archives(publish_run) == OLD_ARCHIVES
    assert not publish_run.state_file.exists()
    lines = status_lines(publish_run.backup)
    assert len(lines) == 1
    assert lines[0].endswith(
        "[ERROR] validated backup snapshot could not be published: "
        "the copy does not match the local archive"
    )
    assert list(publish_run.target.glob(".nase-backup-*.partial")) == []


def refuse_unlink(monkeypatch, *names: str):
    real_unlink = Path.unlink

    def unlink(self, missing_ok=False):
        if self.name in names or self.suffix in names:
            raise PermissionError(13, "held open by another process", str(self))
        real_unlink(self, missing_ok=missing_ok)

    monkeypatch.setattr(Path, "unlink", unlink)


def test_wrong_copy_that_cannot_be_removed_has_no_backup_name(publish_run, monkeypatch):
    store_wrong_bytes(monkeypatch)
    refuse_unlink(monkeypatch, ".partial")

    assert stop_backup.main() == 1

    assert archives(publish_run) == OLD_ARCHIVES
    assert levels(status_lines(publish_run.backup)) == ["ERROR"]


def test_archive_that_cannot_be_read_back_keeps_older_archives(publish_run, monkeypatch):
    real_sha = stop_backup.Backup.manifest_sha

    def manifest_sha(path):
        if path.suffix == ".partial":
            raise PermissionError(13, "cannot read back", str(path))
        return real_sha(path)

    monkeypatch.setattr(stop_backup.Backup, "manifest_sha", staticmethod(manifest_sha))

    assert stop_backup.main() == 0

    assert archives(publish_run) == [*OLD_ARCHIVES, NEW_ARCHIVE]
    assert not publish_run.state_file.exists()
    lines = status_lines(publish_run.backup)
    assert levels(lines) == ["OK", "WARNING"]
    assert "could not verify published backup fingerprint" in lines[1]


@pytest.mark.parametrize(
    ("policy", "count", "cutoff"),
    [
        ("count:1", 1, None),
        ("days:1", None, "20260105"),
        ("days:1,count:1", 1, "20260105"),
        ("days:1,count:2", 2, "20260103"),
    ],
)
def test_undeletable_archive_does_not_stop_retention(
    publish_run, monkeypatch, policy, count, cutoff
):
    publish_run.retention = policy
    publish_run.retention_count = count
    publish_run.retention_days = 1 if cutoff else None
    publish_run.retention_cutoff = cutoff
    refuse_unlink(monkeypatch, OLD_ARCHIVES[0])

    assert stop_backup.main() == 0

    kept_by_count = [OLD_ARCHIVES[-1]] if count == 2 else []
    assert archives(publish_run) == [OLD_ARCHIVES[0], *kept_by_count, NEW_ARCHIVE]
    lines = status_lines(publish_run.backup)
    warnings = [line for line in lines if "[WARNING]" in line]
    assert len(warnings) == 1
    assert warnings[0].endswith(f"could not remove old backup {OLD_ARCHIVES[0]}")
    assert f"removed {3 - len(kept_by_count)} old backup(s)" in lines[-1]


@pytest.mark.parametrize(
    ("value", "expected"),
    [("30", 30), ("0", 0), ("\u00b2", None), ("", None), ("-1", None), ("9" * 5000, None)],
)
def test_positive_or_none(value, expected):
    assert stop_backup.positive_or_none(value) == expected


@pytest.mark.parametrize(
    ("names", "expected"),
    [
        (["a.md", "b.md", "docs/a.md"], []),
        (["Notes.md", "notes.md"], [("Notes.md", "notes.md")]),
        (["caf\u00e9.md", "cafe\u0301.md"], [("caf\u00e9.md", "cafe\u0301.md")]),
        (["stra\u00dfe.md", "STRASSE.md"], [("stra\u00dfe.md", "STRASSE.md")]),
        (["A.md", "a.md", "x.md", "X.md"], [("A.md", "a.md"), ("x.md", "X.md")]),
        (["same.md", "same.md"], []),
    ],
)
def test_name_collisions(names, expected):
    assert stop_backup.name_collisions(names) == expected
