#!/usr/bin/env python3
"""Report how often known repeat errors happen, per 1000 tool calls.

Counts the error kinds in `KINDS` in this workspace's Claude Code transcripts and keeps one
row of counts per UTC day in workspace/stats/recurrence.jsonl, because old transcripts
disappear. A kind with a `fixed_on` day gets a before and after rate.

Exit 0 on a report, 1 when nothing could be measured.

Usage: recurrence-report.py [--root ROOT] [--transcripts DIR] [--no-write]
"""

from __future__ import annotations

import argparse
import collections
import datetime
import json
import os
import pathlib
import re
import sys
from collections.abc import Iterable, Sequence
from typing import Any, NamedTuple

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

from nase_fs import atomic_write
from nase_json import read_jsonl_objects
from nase_script import utf8_stdio

DAY_RE = re.compile(r"\d{4}-\d{2}-\d{2}")
WAIT_DAYS = 28
TARGET_DROP = 0.7


class Kind(NamedTuple):
    name: str
    pattern: re.Pattern[str]
    # First full day on which the error could happen. Earlier days would dilute the rate.
    since: str = ""
    fixed_on: str | None = None


KINDS = (
    # A "failing closed" message of the same guard reports a broken setup, not a refused command.
    Kind(
        "gh-api-read",
        re.compile(r"BLOCKED by gh-api-read-guard: (?!.*failing closed)"),
        since="2026-12-08",
    ),
    Kind("zsh-glob", re.compile(r"^\(eval\):\d+: no matches found: ", re.MULTILINE)),
)


def transcript_dir(root: pathlib.Path) -> pathlib.Path:
    config = os.environ.get("CLAUDE_CONFIG_DIR") or pathlib.Path.home() / ".claude"
    return pathlib.Path(config) / "projects" / re.sub(r"[^A-Za-z0-9]", "-", str(root))


def result_text(content: Any) -> str:
    if isinstance(content, list):
        return "\n".join(
            str(part.get("text", "")) for part in content if isinstance(part, dict)
        )
    return str(content)


def tool_results(line: str) -> Iterable[tuple[str, dict[str, Any]]]:
    """Yield (UTC day, tool result) for each dated result in one transcript line."""
    if '"tool_result"' not in line:
        return
    try:
        entry = json.loads(line)
    except ValueError:
        return
    message = entry.get("message") if isinstance(entry, dict) else None
    content = message.get("content") if isinstance(message, dict) else None
    day = str(entry.get("timestamp"))[:10] if isinstance(entry, dict) else ""
    if not isinstance(content, list) or not DAY_RE.fullmatch(day):
        return
    for part in content:
        if (
            isinstance(part, dict)
            and part.get("type") == "tool_result"
            and isinstance(part.get("tool_use_id"), str)
        ):
            yield day, part


def scan(folder: pathlib.Path, kinds: Sequence[Kind]) -> tuple[dict[str, dict], int]:
    """Return (one row per day, number of files and folders that could not be read)."""
    calls: collections.Counter[str] = collections.Counter()
    hits: dict[str, collections.Counter[str]] = collections.defaultdict(collections.Counter)
    # A resumed session copies the earlier entries into a new file.
    seen: set[str] = set()
    errors: list[OSError] = []
    paths = [
        parent / name
        for parent, _, names in folder.walk(on_error=errors.append)
        for name in names
        if name.endswith(".jsonl")
    ]
    for path in sorted(paths):
        try:
            with path.open(encoding="utf-8", errors="replace") as handle:
                for line in handle:
                    for day, result in tool_results(line):
                        if result["tool_use_id"] in seen:
                            continue
                        seen.add(result["tool_use_id"])
                        calls[day] += 1
                        if result.get("is_error") is not True:
                            continue
                        text = result_text(result.get("content"))
                        hits[day].update(k.name for k in kinds if k.pattern.search(text))
        except OSError as error:
            errors.append(error)
    rows = {
        day: {"day": day, "calls": n, "kinds": {k.name: hits[day][k.name] for k in kinds}}
        for day, n in calls.items()
    }
    return rows, len(errors)


def read_ledger(path: pathlib.Path) -> tuple[dict[str, dict], int]:
    """Return (rows by day, number of lines that are not a row)."""
    if not path.exists():
        return {}, 0
    entries, bad = read_jsonl_objects(path)
    rows: dict[str, dict] = {}
    for entry in entries:
        if (
            isinstance(entry.get("day"), str)
            and isinstance(entry.get("calls"), int)
            and isinstance(entry.get("kinds"), dict)
        ):
            rows = merge(rows, {entry["day"]: entry})
        else:
            bad += 1
    return rows, bad


def merge(old: dict[str, dict], new: dict[str, dict]) -> dict[str, dict]:
    """Keep the row that saw more calls, because a later scan can miss deleted transcripts."""
    return old | {
        day: row
        for day, row in new.items()
        if day not in old or row["calls"] >= old[day]["calls"]
    }


def rate(rows: Iterable[dict], name: str) -> float | None:
    """Hits per 1000 calls over the days that counted this kind, or None without calls."""
    counted = [row for row in rows if name in row["kinds"]]
    calls = sum(row["calls"] for row in counted)
    return 1000 * sum(row["kinds"][name] for row in counted) / calls if calls else None


def describe(kind: Kind, rows: Sequence[dict], today: datetime.date) -> str:
    rows = [row for row in rows if row["day"] >= kind.since]
    if kind.fixed_on is None:
        now = rate(rows, kind.name)
        start = f" (from {kind.since})" if kind.since else ""
        return f"{kind.name}: " + ("no calls" if now is None else f"{now:.2f}{start}")
    before = rate((row for row in rows if row["day"] < kind.fixed_on), kind.name)
    after = rate((row for row in rows if row["day"] > kind.fixed_on), kind.name)
    if not before or after is None:
        return f"{kind.name}: not enough data around the fix on {kind.fixed_on}"
    drop = 1 - after / before
    if (today - datetime.date.fromisoformat(kind.fixed_on)).days < WAIT_DAYS:
        verdict = "too early"
    else:
        verdict = "met" if drop >= TARGET_DROP else "not met"
    return (
        f"{kind.name}: {before:.2f} -> {after:.2f} ({-drop:+.1%}) "
        f"since {kind.fixed_on}, target -{TARGET_DROP:.0%}: {verdict}"
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", default=".")
    parser.add_argument("--transcripts", type=pathlib.Path)
    parser.add_argument("--no-write", action="store_true")
    args = parser.parse_args()

    root = pathlib.Path(args.root).resolve()
    ledger = root / "workspace" / "stats" / "recurrence.jsonl"
    found, unread = scan(args.transcripts or transcript_dir(root), KINDS)
    try:
        old, bad = read_ledger(ledger)
    except OSError as error:
        print(f"recurrence: cannot read the ledger: {error}", file=sys.stderr)
        return 1
    merged = merge(old, found)
    if not merged:
        print("recurrence: no transcripts and no saved counts", file=sys.stderr)
        return 1

    rows = [merged[day] for day in sorted(merged)]
    calls = sum(row["calls"] for row in rows)
    print(f"Repeat errors per 1000 tool calls ({rows[0]['day']} to {rows[-1]['day']} UTC, calls: {calls})")
    today = datetime.datetime.now(datetime.UTC).date()
    for kind in KINDS:
        print(f"  {describe(kind, rows, today)}")
    if unread:
        print(f"  warning: transcript files or folders that could not be read: {unread}")
    if bad:
        # A rewrite would drop the damaged lines, and their days may be gone from the transcripts.
        print(f"  warning: damaged lines in {ledger.name}: {bad}; counts not saved")
    elif not args.no_write and merged != old:
        data = "".join(json.dumps(row, sort_keys=True) + "\n" for row in rows)
        try:
            atomic_write(ledger, data.encode("utf-8"))
        except OSError as error:
            print(f"  warning: counts not saved: {error}")
    return 0


if __name__ == "__main__":
    utf8_stdio()
    sys.exit(main())
