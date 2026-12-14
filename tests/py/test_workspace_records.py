"""Regression coverage for durable workspace records, with synthetic fixtures only."""

import hashlib
import json
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

SCRIPTS = Path(__file__).resolve().parents[2] / ".claude/scripts"
DAY = "2026-01-02"


def cli(script, *args, stdin=""):
    return subprocess.run(
        [sys.executable, script, *args],
        input=stdin,
        capture_output=True,
        text=True,
        check=False,
    )


def test_closed_work_is_not_an_open_task(tmp_path):
    scripts = tmp_path / ".claude/scripts"
    scripts.mkdir(parents=True)
    for name in ("check-effort-pointer-integrity.py", "nase_script.py"):
        shutil.copy(SCRIPTS / name, scripts)
    target = "workspace/efforts/done/example.md"
    path = tmp_path / target
    path.parent.mkdir(parents=True)
    path.write_text("---\nstatus: completed\n---\n")
    todo = tmp_path / "workspace/tasks/todo.md"
    todo.parent.mkdir()
    todo.write_text(f"## Effort-backed\n- [ ] Build -> {target}\n")
    result = cli(scripts / "check-effort-pointer-integrity.py")
    assert "terminal" in result.stderr and result.returncode == 1, result
    todo.write_text(
        f"## Independent (no effort doc)\n- [ ] Check rollout, background {target}\n"
    )
    assert cli(scripts / "check-effort-pointer-integrity.py").returncode == 0


def test_commit_delta_and_log_fallback(tmp_path):
    append = SCRIPTS / "commit-log-append.py"
    args = ("--root", tmp_path, "--date", DAY)
    for snapshot in (
        "a\n**[one]**\nabcdef1 first\n",
        "b\n**[one]**\nabcdef1 first\nabcdef2 next\n**[two]**\nabcdef1 other\n",
    ):
        assert cli(append, *args, stdin=snapshot).returncode == 0
    log = tmp_path / "workspace/logs" / f"{DAY}.md"
    body = log.read_text()
    assert body.count("abcdef1 first") == 1
    assert "abcdef1 other" in body and "abcdef2 next" in body
    log.write_text(
        "# Work Log\n## Sessions\n- 08:00 | task: start\n"
        + body * 40
        + "- 23:59 | task: decision complete\n"
    )
    result = cli(
        SCRIPTS / "workspace-data-scan.py",
        DAY,
        DAY,
        "--root",
        tmp_path,
        "--max-day-chars",
        "180",
    )
    data = json.loads(result.stdout)["days"][0]
    assert "decision complete" in data["content"] and "task: start" in data["content"]
    assert len(data["content"]) <= 180
    assert data["content"].count("abcdef1 first") <= 1
    if "## Commits" in data["content"]:
        assert data["content"].index("decision complete") < data["content"].index(
            "## Commits"
        )


def test_long_session_tail(tmp_path):
    log = tmp_path / "workspace/logs" / f"{DAY}.md"
    log.parent.mkdir(parents=True)
    log.write_text(
        "## Sessions\n"
        + "- 09:00 | task: long entry\n" * 50
        + "## Commits\n- 23:59 | task: final decision\n"
    )
    result = cli(
        SCRIPTS / "workspace-data-scan.py",
        DAY,
        DAY,
        "--root",
        tmp_path,
        "--max-day-chars",
        "125",
    )
    day = json.loads(result.stdout)["days"][0]
    assert day["truncated"] and day["session_count"] == 51
    assert len(day["content"]) <= 125 and day["content"].endswith("final decision")


def test_source_digest_and_moved_effort(tmp_path):
    script = SCRIPTS / "confluence-publish.py"
    ledger = tmp_path / "ledger.jsonl"
    src = tmp_path / "workspace/efforts/example.md"
    src.parent.mkdir(parents=True)
    src.write_bytes(b"published\r\n")
    result = cli(
        script,
        "ledger-append",
        "--ledger",
        ledger,
        "--source",
        src,
        "--page-index",
        "0",
        "--page-id",
        "42",
        "--published-at",
        DAY,
    )
    assert result.returncode == 0, result
    assert (
        json.loads(ledger.read_text())["source_sha256"]
        == hashlib.sha256(src.read_bytes()).hexdigest()
    )
    for change in ("modify", "delete"):
        if change == "modify":
            src.write_text("new content")
        else:
            src.unlink()
        result = cli(
            script,
            "ledger-append",
            "--ledger",
            ledger,
            "--source",
            src,
            "--source-sha256",
            json.loads(ledger.read_text())["source_sha256"],
            "--page-index",
            "0",
            "--page-id",
            "42",
            "--published-at",
            DAY,
        )
        assert result.returncode == 2, result
        assert len(ledger.read_text().splitlines()) == 1
    src.write_bytes(b"published\r\n")
    moved = src.parent / "done/example.md"
    moved.parent.mkdir()
    src.rename(moved)
    result = cli(
        script, "ledger-lookup", "--ledger", ledger, "--source", moved, "--pages", "1"
    )
    assert json.loads(result.stdout)["actions"][0]["action"] == "create"
    prior = (
        "ledger-lookup",
        "--ledger",
        ledger,
        "--source",
        moved,
        "--pages",
        "2",
        "--include-prior-effort",
    )
    assert json.loads(cli(script, *prior).stdout)["actions"][0]["page_id"] == "42"
    record = json.loads(ledger.read_text())
    with ledger.open("a") as f:
        f.write(json.dumps(dict(record, page_index=1, page_id="43")) + "\n")
        f.write(json.dumps(dict(record, source_path=str(moved), page_id="44")) + "\n")
    actions = json.loads(cli(script, *prior).stdout)["actions"]
    assert [a["page_id"] for a in actions] == ["44", "43"]
    src.write_text("new work")
    assert cli(script, *prior).returncode == 2


@pytest.mark.parametrize(
    ("scope", "kind", "row", "accepted"),
    [
        (
            "exploration",
            "research",
            "Investigation delivered - decision recorded in Findings",
            True,
        ),
        (
            "feature",
            "research",
            "Investigation delivered - decision recorded in Findings",
            False,
        ),
        ("exploration", "research", "Review passed", False),
        (
            "feature",
            "historical-direct",
            "Merged - 2025-01-01 (direct commit to trunk)",
            True,
        ),
        ("feature", "historical-direct", "Merged", False),
    ],
)
def test_non_pr_evidence(tmp_path, scope, kind, row, accepted):
    doc = tmp_path / "workspace/efforts/archive/2025/example.md"
    doc.parent.mkdir(parents=True)
    doc.write_text(
        f"---\nstatus: completed\ncreated: 2025-01-01\nrepo: org/demo\nscope: {scope}\n"
        f"delivery: {kind}\n---\n## Lifecycle\n- [x] {row}\n"
    )
    result = cli(SCRIPTS / "validate_effort.py", doc)
    assert (result.returncode == 0) == accepted, result
    if not accepted:
        assert "terminal-without-pr" in result.stdout
