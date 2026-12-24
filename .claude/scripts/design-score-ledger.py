#!/usr/bin/env python3
"""Score ledger for /nase:design scoring rounds.

The verdict is computed here from the verifier's scorecard files, never by the caller.
The contract of those files is .claude/docs/design-scorecard.md.

Subcommands print one JSON object on stdout:
  record  merge the scorecards of one round, compute the verdict, append one line
  tally   count the recorded rounds and the criteria that cause Needs Revision

Exits 0 on success, 1 on an I/O or lock failure, 2 on invalid input.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import sys
from datetime import UTC, datetime, timedelta
from typing import Any, NamedTuple, NoReturn

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

from nase_git import resolve_root
from nase_json import parse_jsonl_objects
from nase_script import utf8_stdio
from nase_time import parse_ts
from workspace_lock import held

LEDGER = pathlib.Path("workspace") / "stats" / "design-scores.jsonl"
CRITERIA = (
    "Specificity", "Testability", "Grounding", "Scope", "Root cause", "Intent", "System-level fix",
    "Risk", "Elegance", "Reviewability", "PR readiness", "Readiness", "ETA", "TL;DR",
)
HEADER = ["Criterion", "Score", "Blocking", "Rule", "Gap"]
SCORES = ("PASS", "WEAK", "FAIL", "N/A", "NS")
NA_ALLOWED = ("Root cause", "Risk", "ETA")
RULES = ("intent", "decision", "direction")
VERDICTS = ("approved", "needs-revision")
GAP_LIMIT = 300


class UsageError(Exception):
    pass


class Parser(argparse.ArgumentParser):
    def error(self, message: str) -> NoReturn:
        print(f"design-score-ledger: {message}", file=sys.stderr)
        raise SystemExit(2)


class Row(NamedTuple):
    score: str
    blocking: str
    rule: str
    gap: str

    def severity(self) -> int:
        if self.score == "FAIL":
            return 3
        if self.score == "WEAK":
            return 2 if self.blocking == "yes" else 1
        return 0


def cells(line: str) -> list[str] | None:
    text = line.rstrip()
    if len(text) < 2 or not (text.startswith("|") and text.endswith("|")):
        return None
    return [cell.strip() for cell in text[1:-1].split("|")]


def row_error(name: str, row: Row, first: bool) -> str | None:
    if row.score not in SCORES:
        return f"Score must be one of {', '.join(SCORES)}"
    if row.score == "N/A" and name not in NA_ALLOWED:
        return "N/A is not allowed on this criterion"
    if row.score == "NS" and first:
        return "NS is not allowed in the first file"
    if row.score == "WEAK":
        if row.blocking not in ("yes", "no"):
            return "Blocking must be yes or no on a WEAK row"
        if row.blocking == "yes" and row.rule not in RULES:
            return f"Rule must be one of {', '.join(RULES)} on a blocking row"
    if row.score in ("FAIL", "WEAK", "N/A") and row.gap in ("", "-"):
        return f"Gap is required on a {row.score} row"
    return None


def parse_scorecard(path: str, first: bool) -> tuple[dict[str, Row], list[str]]:
    try:
        lines = pathlib.Path(path).read_text(encoding="utf-8-sig").splitlines()
    except (OSError, UnicodeDecodeError) as exc:
        raise UsageError(f"{path}: cannot read: {type(exc).__name__}") from exc
    start = next((i for i, line in enumerate(lines) if cells(line) == HEADER), None)
    if start is None:
        raise UsageError(f"{path}: no table with the header row {' | '.join(HEADER)}")

    rows: dict[str, Row] = {}
    end = start + 1
    while end < len(lines) and lines[end].startswith("|"):
        found = cells(lines[end])
        number = end + 1
        end += 1
        if number == start + 2 and found and all(cell and not cell.strip(":-") for cell in found):
            continue
        if found is None or len(found) != len(HEADER):
            raise UsageError(f"{path}: row {lines[number - 1]!r} (line {number}): needs five cells")
        name, row = found[0], Row(*found[1:])
        if name not in CRITERIA:
            raise UsageError(f"{path}: row {name!r}: unknown criterion")
        if name in rows:
            raise UsageError(f"{path}: row {name}: repeated")
        if problem := row_error(name, row, first):
            raise UsageError(f"{path}: row {name}: {problem}")
        rows[name] = row
    if missing := [name for name in CRITERIA if name not in rows]:
        raise UsageError(f"{path}: row {', '.join(missing)}: missing")

    unread = next((line[len("Unread:") :].strip() for line in lines[end:] if line.startswith("Unread:")), "")
    if not unread:
        raise UsageError(f"{path}: no Unread: line after the table")
    parts = [] if unread.rstrip(".").lower() == "none" else [part.strip() for part in unread.split(",") if part.strip()]
    return rows, parts


def merge(paths: list[str]) -> tuple[dict[str, Row], list[str]]:
    merged, unread = parse_scorecard(paths[0], first=True)
    for path in paths[1:]:
        rows, unread = parse_scorecard(path, first=False)
        for name, row in rows.items():
            if row.severity() > merged[name].severity():
                merged[name] = row
    return merged, unread


def append_line(root: pathlib.Path, entry: dict[str, Any]) -> None:
    path = root / LEDGER
    with held(root):
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("a", encoding="utf-8", newline="\n") as handle:
            handle.write(json.dumps(entry, separators=(",", ":")) + "\n")


def cmd_record(args: argparse.Namespace, root: pathlib.Path) -> int:
    rows, unread = merge(args.scorecard_file)
    fail = [name for name in CRITERIA if rows[name].severity() == 3]
    blocking = [name for name in CRITERIA if rows[name].severity() == 2]
    if unread and not args.accept_unread:
        verdict = "incomplete"
    elif fail or blocking or args.blocker:
        verdict = "needs-revision"
    else:
        verdict = "approved"
    result = {
        "verdict": verdict,
        "fail": fail,
        "blocking_weak": blocking,
        "non_blocking_weak": [name for name in CRITERIA if rows[name].severity() == 1],
        "unread": unread,
        "recorded": False,
    }

    status = 0
    if verdict != "incomplete" and not args.check:
        entry = {
            "ts": datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "slug": args.slug,
            "mode": args.mode,
            "round": args.round,
            "verdict": verdict,
            "scores": {name: rows[name].score for name in CRITERIA},
            "blocking": blocking,
            "gaps": {name: rows[name].gap[:GAP_LIMIT] for name in CRITERIA if rows[name].severity()},
            "unread": unread,
            "verifiers": len(args.scorecard_file),
            "blocker": args.blocker,
            "precheck_findings": args.precheck_findings,
        }
        try:
            append_line(root, entry)
            result["recorded"] = True
        except Exception as exc:  # the ledger must never cost the caller its verdict
            print(f"design-score-ledger: write not confirmed: {exc}", file=sys.stderr)
            status = 1
    print(json.dumps(result))
    return status


def valid_entry(entry: dict[str, Any]) -> bool:
    return (
        parse_ts(entry.get("ts")) is not None
        and isinstance(entry.get("slug"), str)
        and type(entry.get("round")) is int
        and entry.get("verdict") in VERDICTS
        and isinstance(entry.get("scores"), dict)
        and isinstance(entry.get("blocking"), list)
        and isinstance(entry.get("unread"), list)
        and type(entry.get("verifiers")) is int
    )


def cmd_tally(args: argparse.Namespace, root: pathlib.Path) -> int:
    if args.days < 1:
        raise UsageError("--days must be a positive integer")
    try:
        with (root / LEDGER).open(encoding="utf-8", errors="replace") as handle:
            entries, skipped = parse_jsonl_objects(handle)
    except FileNotFoundError:
        entries, skipped = [], 0

    unique: dict[tuple[str, str, int], dict[str, Any]] = {}
    for entry in entries:
        if not valid_entry(entry):
            skipped += 1
        elif args.slug is None or entry["slug"] == args.slug:
            unique.setdefault((entry["slug"], entry["ts"], entry["round"]), entry)
    ordered = sorted(unique.values(), key=lambda e: parse_ts(e["ts"]))
    cutoff = datetime.now(UTC) - timedelta(days=args.days)
    window = [e for e in ordered if parse_ts(e["ts"]) >= cutoff]
    earliest: dict[str, dict[str, Any]] = {}
    for entry in ordered:
        earliest.setdefault(entry["slug"], entry)
    firsts = [e for e in earliest.values() if parse_ts(e["ts"]) >= cutoff]

    by_criterion = [
        {
            "criterion": name,
            "fail": sum(e["scores"].get(name) == "FAIL" for e in window),
            "blocking_weak": sum(name in e["blocking"] for e in window),
        }
        for name in CRITERIA
    ]
    by_criterion = [c for c in by_criterion if c["fail"] + c["blocking_weak"]]
    by_criterion.sort(key=lambda c: (-(c["fail"] + c["blocking_weak"]), c["criterion"]))

    print(
        json.dumps(
            {
                "rounds": len(window),
                "approved": sum(e["verdict"] == "approved" for e in window),
                "needs_revision": sum(e["verdict"] == "needs-revision" for e in window),
                "first_rounds": len(firsts),
                "first_rounds_approved": sum(e["verdict"] == "approved" for e in firsts),
                "by_criterion": by_criterion,
                "rounds_with_unread": sum(e["verifiers"] > 1 or bool(e["unread"]) for e in window),
                "extra_verifiers": sum(e["verifiers"] - 1 for e in window),
                "skipped_lines": skipped,
            }
        )
    )
    return 0


def build_parser() -> Parser:
    parser = Parser(description="Score ledger for design scoring rounds")
    subparsers = parser.add_subparsers(dest="command", required=True, parser_class=Parser)

    record = subparsers.add_parser("record", help="compute the verdict of one round and append it")
    record.add_argument("--slug", required=True)
    record.add_argument("--mode", choices=("auto", "interactive", "review"), required=True)
    record.add_argument("--round", type=int, required=True)
    record.add_argument("--scorecard-file", action="append", required=True)
    record.add_argument("--blocker", action="append", default=[])
    record.add_argument("--accept-unread", action="store_true")
    record.add_argument("--check", action="store_true")
    record.add_argument("--precheck-findings", type=int, default=0)
    record.add_argument("--root")
    record.set_defaults(func=cmd_record)

    tally = subparsers.add_parser("tally", help="count recorded rounds and their failing criteria")
    tally.add_argument("--days", type=int, default=90)
    tally.add_argument("--slug")
    tally.add_argument("--root")
    tally.set_defaults(func=cmd_tally)
    return parser


def main() -> int:
    args = build_parser().parse_args()
    try:
        return args.func(args, resolve_root(args.root))
    except UsageError as exc:
        print(f"design-score-ledger: {exc}", file=sys.stderr)
        return 2
    except OSError as exc:
        print(f"design-score-ledger: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    utf8_stdio()
    raise SystemExit(main())
