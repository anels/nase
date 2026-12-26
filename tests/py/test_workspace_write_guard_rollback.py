"""A failed lock release must not hide or undo what the command itself did."""

from __future__ import annotations

import importlib.util
import os
import sys
from pathlib import Path

import pytest

SCRIPTS = Path(__file__).resolve().parents[2] / ".claude/scripts"


@pytest.fixture
def guard(monkeypatch: pytest.MonkeyPatch):
    monkeypatch.syspath_prepend(str(SCRIPTS))
    spec = importlib.util.spec_from_file_location(
        "workspace_write_guard_rollback", SCRIPTS / "workspace-write-guard.py"
    )
    module = importlib.util.module_from_spec(spec)
    monkeypatch.setitem(sys.modules, spec.name, module)
    spec.loader.exec_module(module)
    return module


@pytest.fixture
def failing_release(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.syspath_prepend(str(SCRIPTS))
    import workspace_lock

    real_release = workspace_lock.release

    def release(lease) -> None:
        real_release(lease)
        raise workspace_lock.LockError("recovery guard is busy")

    monkeypatch.setattr(workspace_lock, "release", release)


@pytest.fixture
def files(tmp_path: Path) -> tuple[Path, Path]:
    target = tmp_path.resolve() / "workspace/kb/general/note.md"
    staged = tmp_path.resolve() / "workspace/tmp/staged.md"
    for path, text in ((target, "original\n"), (staged, "proposed\n")):
        path.parent.mkdir(parents=True)
        path.write_text(text, encoding="utf-8")
    return target, staged


def run(guard, command: str, files: tuple[Path, Path], *extra: str) -> int:
    target, staged = files
    state = guard.file_state(target)
    return guard.main(
        [
            command,
            "--root", str(target.parents[3]),
            "--target", str(target),
            "--staged", str(staged),
            "--expected-mtime-ns", str(state["mtime_ns"]),
            "--expected-sha256", str(state["sha256"]),
            "--expected-staged-sha256", guard.sha256_file(staged),
            *extra,
        ]
    )  # fmt: skip


@pytest.mark.parametrize(
    ("failure", "code", "reason"),
    [
        ("refused", 6, "KB admission refused"),
        ("os-error", 5, "disk full"),
        ("replaced", 5, "Published target changed"),
    ],
)
@pytest.mark.usefixtures("failing_release")
def test_apply_restores_the_target_and_reports_why(
    guard, files, monkeypatch: pytest.MonkeyPatch, capsys, failure, code, reason
) -> None:
    target, _ = files

    def admission(*_args) -> None:
        if failure == "refused":
            guard.die("KB admission refused", code=6)
        if failure == "os-error":
            raise OSError("disk full")

    monkeypatch.setattr(guard, "require_admission", admission)
    if failure == "replaced":
        real_link = os.link

        def link_then_change(source, destination, **kwargs) -> None:
            real_link(source, destination, **kwargs)
            if Path(destination) == target and ".tmp-" in Path(source).name:
                target.write_text("changed\n", encoding="utf-8")

        monkeypatch.setattr(os, "link", link_then_change)

    assert run(guard, "apply", files) == code
    stderr = capsys.readouterr().err
    assert reason in stderr
    assert "recovery guard is busy" in stderr
    assert target.read_text(encoding="utf-8") == "original\n"
    assert [path.name for path in target.parent.iterdir()] == [target.name]


@pytest.mark.usefixtures("failing_release")
def test_apply_names_the_backup_it_could_not_restore(
    guard, files, monkeypatch: pytest.MonkeyPatch, capsys
) -> None:
    target, _ = files

    def recreate_then_refuse(*_args) -> None:
        target.write_text("someone else\n", encoding="utf-8")
        guard.die("KB admission refused", code=6)

    monkeypatch.setattr(guard, "require_admission", recreate_then_refuse)
    assert run(guard, "apply", files) == 6
    (backup,) = target.parent.glob(".note.md.write-backup-*")
    assert capsys.readouterr().err.count(backup.name) == 1
    assert backup.read_text(encoding="utf-8") == "original\n"
    assert target.read_text(encoding="utf-8") == "someone else\n"


@pytest.mark.parametrize("command", ["apply", "apply-move", "move-existing"])
@pytest.mark.usefixtures("failing_release")
def test_a_finished_write_is_not_reported_as_undone(
    guard, files, monkeypatch: pytest.MonkeyPatch, capsys, command: str
) -> None:
    monkeypatch.setattr(guard, "require_admission", lambda *_args: None)
    target, _ = files
    moved = target.with_name("moved.md")
    if command == "move-existing":
        os.utime(target, (1, 1))
        code = guard.main(
            [
                command,
                "--root", str(target.parents[3]),
                "--target", str(target),
                "--destination", str(moved),
                "--older-than-days", "1",
            ]
        )  # fmt: skip
    else:
        extra = ("--destination", str(moved)) if command == "apply-move" else ()
        code = run(guard, command, files, *extra)

    assert code == 5
    stderr = capsys.readouterr().err
    assert "was applied" in stderr
    assert "preserved" not in stderr
    written = target if command == "apply" else moved
    expected = "original\n" if command == "move-existing" else "proposed\n"
    assert written.read_text(encoding="utf-8") == expected


def test_an_io_error_from_the_lock_still_says_that_apply_failed(
    guard, files, monkeypatch: pytest.MonkeyPatch, capsys
) -> None:
    def refused(*_args, **_kwargs):
        raise OSError("lock folder is offline")

    monkeypatch.setattr(guard, "held", refused)
    assert run(guard, "apply", files) == 5
    assert "Apply failed: lock folder is offline" in capsys.readouterr().err
    assert files[0].read_text(encoding="utf-8") == "original\n"


@pytest.mark.usefixtures("failing_release")
def test_apply_keeps_its_reason_when_the_published_file_cannot_be_removed(
    guard, files, monkeypatch: pytest.MonkeyPatch, capsys
) -> None:
    target, _ = files
    monkeypatch.setattr(guard, "require_admission", lambda *_args: None)
    real_link, real_unlink = os.link, Path.unlink

    def link_then_change(source, destination, **kwargs) -> None:
        real_link(source, destination, **kwargs)
        if Path(destination) == target:
            target.write_text("changed\n", encoding="utf-8")

    def refused(self, *args, **kwargs) -> None:
        if self == target:
            raise PermissionError("target is in use")
        real_unlink(self, *args, **kwargs)

    monkeypatch.setattr(os, "link", link_then_change)
    monkeypatch.setattr(Path, "unlink", refused)
    assert run(guard, "apply", files) == 5
    (backup,) = target.parent.glob(".note.md.write-backup-*")
    stderr = capsys.readouterr().err
    assert "Published target changed" in stderr
    assert backup.name in stderr
    assert backup.read_text(encoding="utf-8") == "original\n"


def test_the_jira_guard_says_why_a_release_failed(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys
) -> None:
    hooks = SCRIPTS.parent / "hooks"
    monkeypatch.syspath_prepend(str(hooks))
    monkeypatch.chdir(SCRIPTS.parents[1])
    spec = importlib.util.spec_from_file_location(
        "jira_write_guard_release", hooks / "jira-write-guard.py"
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)

    assert module.release_workspace_lock(str(tmp_path), "0" * 32, 0) == 2
    stderr = capsys.readouterr().err
    assert "could not release workspace mutation lock: " in stderr
    assert "lock parent" in stderr
