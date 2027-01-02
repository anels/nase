"""Tests for .claude/scripts/recurrence-report.py: what counts, what is kept, and the verdict."""

from __future__ import annotations

import datetime
import importlib.util
import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / ".claude" / "scripts" / "recurrence-report.py"
SPEC = importlib.util.spec_from_file_location("recurrence_report", SCRIPT)
report = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(report)

GUARD = "PreToolUse:Bash hook error: BLOCKED by gh-api-read-guard: a GET that carries a write flag."
GLOB = "Exit code 1\n(eval):1: no matches found: --include=*.ts"


def result(use_id: str, text: str = "ok", *, error: bool = False, day: str = "2026-12-01") -> str:
    part = {"type": "tool_result", "tool_use_id": use_id, "content": text, "is_error": error}
    return json.dumps({"timestamp": f"{day}T10:00:00Z", "message": {"content": [part]}})


def write(path: Path, *lines: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def run(root: Path, *args: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(SCRIPT), "--root", str(root), *args],
        capture_output=True, encoding="utf-8", env={**os.environ, **(env or {})}, check=False,
    )


def ledger(root: Path) -> Path:
    return root / "workspace" / "stats" / "recurrence.jsonl"


def test_scan_counts_each_call_once_and_reads_subagents(tmp_path: Path) -> None:
    write(tmp_path / "a.jsonl", result("1", GUARD, error=True), result("2"))
    write(tmp_path / "resumed.jsonl", result("1", GUARD, error=True), result("2"))
    write(tmp_path / "a" / "subagents" / "b.jsonl", result("3", GLOB, error=True))
    rows, unread = report.scan(tmp_path, report.KINDS)
    assert unread == 0
    assert rows == {
        "2026-12-01": {"day": "2026-12-01", "calls": 3, "kinds": {"gh-api-read": 1, "zsh-glob": 1}}
    }


def test_scan_reads_block_content(tmp_path: Path) -> None:
    part = {"type": "tool_result", "tool_use_id": "1", "is_error": True,
            "content": [{"type": "text", "text": GLOB}]}
    write(tmp_path / "a.jsonl",
          json.dumps({"timestamp": "2026-12-01T10:00:00Z", "message": {"content": [part]}}))
    rows, _ = report.scan(tmp_path, report.KINDS)
    assert rows["2026-12-01"]["kinds"]["zsh-glob"] == 1


@pytest.mark.parametrize(
    "reason",
    ["could not inspect this command", "python3 is required", "hook-common.sh is missing"],
)
def test_scan_ignores_a_broken_guard_setup(tmp_path: Path, reason: str) -> None:
    write(tmp_path / "a.jsonl", result("1", f"BLOCKED by gh-api-read-guard: {reason}", error=True))
    rows, _ = report.scan(tmp_path, report.KINDS)
    assert rows["2026-12-01"]["kinds"]["gh-api-read"] == 0


def test_scan_counts_what_it_cannot_read(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    write(tmp_path / "a.jsonl", result("1"))
    write(tmp_path / "b.jsonl", result("2"))
    real_open = Path.open

    def fail_on_a(path: Path, *args: object, **kwargs: object) -> object:
        if path.name == "a.jsonl":
            raise PermissionError(path)
        return real_open(path, *args, **kwargs)

    monkeypatch.setattr(Path, "open", fail_on_a)
    rows, unread = report.scan(tmp_path, report.KINDS)
    assert (rows["2026-12-01"]["calls"], unread) == (1, 1)
    assert report.scan(tmp_path / "missing", report.KINDS) == ({}, 1)


def test_scan_ignores_quoted_errors_and_broken_lines(tmp_path: Path) -> None:
    write(
        tmp_path / "a.jsonl",
        result("1", GUARD),
        result("2"),
        result("3", "see (eval):1: no matches found: x", error=True),
        '{"tool_result" broken',
        '["tool_result"]',
        json.dumps({"message": {"content": [{"type": "tool_result", "tool_use_id": "4"}]}}),
    )
    rows, _ = report.scan(tmp_path, report.KINDS)
    assert rows["2026-12-01"] == {
        "day": "2026-12-01", "calls": 3, "kinds": {"gh-api-read": 0, "zsh-glob": 0}
    }


def test_a_smaller_later_scan_keeps_the_saved_day(tmp_path: Path) -> None:
    logs = tmp_path / "logs"
    write(logs / "a.jsonl", result("1", GUARD, error=True), result("2"))
    assert run(tmp_path, "--transcripts", str(logs)).returncode == 0
    saved = ledger(tmp_path).read_text(encoding="utf-8")
    write(logs / "a.jsonl", result("2"))
    assert run(tmp_path, "--transcripts", str(logs)).returncode == 0
    assert ledger(tmp_path).read_text(encoding="utf-8") == saved
    write(logs / "a.jsonl", result("1"), result("2"), result("3"), result("9", day="2026-12-02"))
    assert run(tmp_path, "--transcripts", str(logs)).returncode == 0
    rows = [json.loads(line) for line in ledger(tmp_path).read_text(encoding="utf-8").splitlines()]
    assert [(row["day"], row["calls"]) for row in rows] == [("2026-12-01", 3), ("2026-12-02", 1)]


def test_finds_the_transcripts_of_this_workspace(tmp_path: Path) -> None:
    root = tmp_path / "my.work_space"
    root.mkdir()
    slug = "".join(c if c.isascii() and c.isalnum() else "-" for c in str(root.resolve()))
    write(tmp_path / "config" / "projects" / slug / "a.jsonl", result("1", GUARD, error=True))
    write(tmp_path / "config" / "projects" / "other" / "a.jsonl", result("2"))
    done = run(root, "--no-write", env={"CLAUDE_CONFIG_DIR": str(tmp_path / "config")})
    assert "calls: 1)" in done.stdout
    assert "gh-api-read: 1000.00" in done.stdout
    assert not ledger(root).exists()


def test_a_damaged_ledger_is_reported_and_not_rewritten(tmp_path: Path) -> None:
    write(tmp_path / "logs" / "a.jsonl", result("1"))
    write(ledger(tmp_path), '{"day": "2026-11-01", "calls": 5, "ki')
    done = run(tmp_path, "--transcripts", str(tmp_path / "logs"))
    assert done.returncode == 0
    assert "damaged lines in recurrence.jsonl: 1" in done.stdout
    assert ledger(tmp_path).read_text(encoding="utf-8") == '{"day": "2026-11-01", "calls": 5, "ki\n'


def test_a_day_saved_twice_keeps_the_row_with_more_calls(tmp_path: Path) -> None:
    rows = [{"day": "2026-11-01", "calls": calls, "kinds": {}} for calls in (9, 1)]
    write(ledger(tmp_path), *(json.dumps(row) for row in rows))
    assert report.read_ledger(ledger(tmp_path)) == ({"2026-11-01": rows[0]}, 0)


def test_a_failed_save_still_reports(tmp_path: Path) -> None:
    write(tmp_path / "logs" / "a.jsonl", result("1"))
    write(tmp_path / "workspace" / "stats", "a file where the folder should be")
    done = run(tmp_path, "--transcripts", str(tmp_path / "logs"))
    assert done.returncode == 0
    assert "zsh-glob: 0.00" in done.stdout
    assert "counts not saved" in done.stdout


def test_nothing_to_measure_exits_1(tmp_path: Path) -> None:
    done = run(tmp_path, "--transcripts", str(tmp_path / "missing"))
    assert done.returncode == 1
    assert "no transcripts" in done.stderr
    assert not ledger(tmp_path).exists()


@pytest.mark.parametrize(
    ("days_after", "hits_after", "verdict"),
    [(27, 3, "too early"), (28, 3, "met"), (28, 4, "not met")],
)
def test_verdict(days_after: int, hits_after: int, verdict: str) -> None:
    kind = report.KINDS[0]._replace(fixed_on="2026-12-10")
    rows = [
        {"day": "2026-12-09", "calls": 1000, "kinds": {kind.name: 10}},
        # The day of the fix counts on neither side.
        {"day": "2026-12-10", "calls": 1000, "kinds": {kind.name: 500}},
        {"day": "2026-12-11", "calls": 1000, "kinds": {kind.name: hits_after}},
    ]
    today = datetime.date(2026, 12, 10) + datetime.timedelta(days=days_after)
    line = report.describe(kind, rows, today)
    assert line.startswith(f"{kind.name}: 10.00 -> {hits_after}.00 (-{100 - 10 * hits_after}.0%)")
    assert line.endswith(f": {verdict}")


def test_a_day_that_never_counted_a_kind_is_left_out_of_its_rate() -> None:
    rows = [{"day": "2026-12-01", "calls": 900, "kinds": {}},
            {"day": "2026-12-02", "calls": 100, "kinds": {"new": 1}}]
    assert report.rate(rows, "new") == 10
    assert report.rate(rows, "absent") is None
