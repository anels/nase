"""Exercise the actual command fences against isolated fixture workspaces."""

from __future__ import annotations

import os
import re
import shlex
import shutil
import subprocess
import sys
import zipfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / ".claude/scripts"


def shell(root: Path, command: str) -> str:
    return subprocess.run(
        # A bare "bash" on Windows can resolve to the WSL launcher.
        [shutil.which("bash") or "bash", "-ec", command],
        cwd=root,
        check=True,
        capture_output=True,
        text=True,
        timeout=30,
    ).stdout


def fences(command: str) -> list[str]:
    source = (ROOT / f".claude/commands/nase/{command}.md").read_text(encoding="utf-8")
    return re.findall(r"```bash\n(.*?)```", source, re.S)


@pytest.fixture
def checkout(tmp_path: Path) -> Path:
    shell(tmp_path, "git init -q")
    shutil.copytree(
        SCRIPTS,
        tmp_path / ".claude/scripts",
        ignore=shutil.ignore_patterns("__pycache__"),
    )
    return tmp_path


def field(output: str, name: str) -> str:
    return next(
        line.removeprefix(name + "=")
        for line in output.splitlines()
        if line.startswith(name + "=")
    )


@pytest.mark.skipif(
    os.name == "nt",
    reason="restore requires the Unix workspace mutation lock by default",
)
def test_restore_applies_the_manifest_that_was_previewed(checkout: Path) -> None:
    first, listing, resolve, inspect, apply, _ = fences("restore")
    archives = checkout / "fixture backups"
    archives.mkdir()
    (checkout / ".local-paths").write_text(
        f"backup-target={archives}\n", encoding="utf-8"
    )
    manifests = []
    for digit, content in ((1, "archive A"), (2, "archive B")):
        archive = archives / f"nase-backup-2026121{digit}-000000.zip"
        with zipfile.ZipFile(archive, "w") as handle:
            handle.writestr("context.md", content)
        target = shlex.quote(field(shell(checkout, first), "TARGET"))
        shell(checkout, listing.replace("'<listed backup target>'", target))
        resolved = shell(
            checkout,
            resolve.replace("'<listed backup target>'", target).replace(
                "nase-backup-YYYYMMDD-HHMMSS.zip", archive.name
            ),
        ).strip()
        output = shell(
            checkout,
            inspect.replace("'<resolved archive path>'", shlex.quote(resolved)),
        )
        assert f"Backup: {archive.resolve()}\n" in output
        manifests.append(field(output, "MANIFEST"))

    assert manifests[0] != manifests[1]
    chosen = apply.replace("'<confirmed manifest path>'", shlex.quote(manifests[0]))
    missing = apply.replace(
        "'<confirmed manifest path>'", shlex.quote(str(checkout / "missing.json"))
    )
    with pytest.raises(subprocess.CalledProcessError):
        shell(checkout, missing)
    assert not (checkout / "workspace").exists()
    shell(checkout, chosen)
    assert (checkout / "workspace/context.md").read_text(
        encoding="utf-8"
    ) == "archive A"

    with pytest.raises(subprocess.CalledProcessError) as stale:
        shell(
            checkout,
            apply.replace("'<confirmed manifest path>'", shlex.quote(manifests[1])),
        )
    assert "workspace changed after inspect" in stale.value.stderr
    assert (checkout / "workspace/context.md").read_text(
        encoding="utf-8"
    ) == "archive A"


def test_stats_keeps_two_runs_of_the_same_range_separate(checkout: Path) -> None:
    blocks = fences("stats")
    initial = blocks[0]
    # Only the first day gets data, so its label must not depend on today's date.
    week = initial.replace("<spec>", "2026-12-07 to 2026-12-13")
    run_a = shell(checkout, week)
    run_b = shell(checkout, week)
    portable_a = field(run_a, "STATS_DIR")
    portable_b = field(run_b, "STATS_DIR")
    scratch = checkout / "workspace/tmp"
    directory_a = scratch / Path(portable_a).name
    directory_b = scratch / Path(portable_b).name
    assert directory_a != directory_b
    assert field(run_a, "START_DATE") == field(run_b, "START_DATE") == "2026-12-07"
    assert field(run_a, "END_DATE") == field(run_b, "END_DATE") == "2026-12-13"
    for directory in (directory_a, directory_b):
        (directory / "daily.csv").write_text(
            "date,sessions,commits,prs\n", encoding="utf-8"
        )

    cleanup = next(block for block in blocks if "rmdir " in block)
    shell(
        checkout,
        cleanup.replace("'<this run stats directory>'", shlex.quote(portable_a)),
    )
    assert not directory_a.exists()
    assert (directory_b / "daily.csv").is_file()

    render = next(block for block in blocks if "stats-chart.py" in block)
    for output, label in (
        (run_b, "Mon"),
        (shell(checkout, initial.replace("<spec>", "2026-12-08 to 2026-12-14")), "Tue"),
        (shell(checkout, initial.replace("<spec>", "2026-12-01 to 2026-12-30")), "W49"),
    ):
        portable_dir = field(output, "STATS_DIR")
        directory = scratch / Path(portable_dir).name
        start = field(output, "START_DATE")
        end = field(output, "END_DATE")
        (directory / "daily.csv").write_text(
            f"date,sessions,commits,prs\n{start},2,0,0\n", encoding="utf-8"
        )
        command = (
            render.replace("'<this run stats directory>'", shlex.quote(portable_dir))
            .replace("'<this run start date>'", shlex.quote(start))
            .replace("'<this run end date>'", shlex.quote(end))
        )
        assert label in shell(checkout, command)


def test_schedule_serializes_two_cli_updates(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    todo = tmp_path / "workspace/tasks/todo.md"
    todo.parent.mkdir(parents=True)
    original = (
        "## Scheduled Maintenance\n"
        "- [ ] 2026-12-01 -- `/nase:onboard` (every 10d)\n"
        "- [ ] 2026-12-01 -- `/nase:kb-review` (every 7d)\n"
    )
    todo.write_text(original, encoding="utf-8")
    monkeypatch.syspath_prepend(str(SCRIPTS))

    def done(skill: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [
                sys.executable,
                str(SCRIPTS / "maintenance-schedule.py"),
                "done",
                skill,
                "--date",
                "2026-12-13",
                "--root",
                str(tmp_path),
            ],
            check=False,
            capture_output=True,
            text=True,
            timeout=30,
        )

    if os.name != "nt":
        from workspace_lock import held

        workspace = tmp_path / "workspace"
        snapshot = tmp_path / "pre-restore"
        with held(tmp_path):
            workspace.rename(snapshot)
            try:
                blocked = done("onboard")
            finally:
                snapshot.rename(workspace)
            assert blocked.returncode == 5
            assert "workspace mutation lock is busy" in blocked.stderr
            assert todo.read_text(encoding="utf-8") == original

    with ThreadPoolExecutor(2) as pool:
        results = list(pool.map(done, ("onboard", "kb-review")))
    assert all(result.returncode == 0 for result in results)
    updated = todo.read_text(encoding="utf-8")
    assert "2026-12-23 -- `/nase:onboard` (every 10d) (last run 2026-12-13)" in updated
    assert "2026-12-20 -- `/nase:kb-review` (every 7d) (last run 2026-12-13)" in updated
