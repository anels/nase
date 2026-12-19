#!/usr/bin/env python3
"""Recurrence ledger for /nase:discuss-pr review patterns.

A pattern is a one-line rule a review found (class `finding`) or a declined-ledger
reason that states a repo convention (class `convention`). It may be offered for the
KB only once the same key was seen on a second, distinct PR of the same repo. The
ledger lives in workspace/stats/review-patterns.jsonl, outside workspace/kb/, so an
unconfirmed pattern is never read as KB.

Subcommands print one JSON object on stdout:
  list    keys with a `seen` event inside the TTL, for one repo
  check   whether each key would be promoted on this PR
  record  append a `seen` event (plus `promoted` or `declined`), then drop
          events older than the TTL and malformed lines

Exits 0 on success, 1 on an I/O or lock failure, 2 on invalid input.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys
from datetime import datetime, timedelta, timezone
from typing import Any, NoReturn

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

from nase_fs import atomic_write
from nase_git import resolve_root
from nase_json import parse_jsonl_objects
from nase_script import utf8_stdio
from nase_time import parse_ts
from workspace_lock import LockError, held

LEDGER = pathlib.Path("workspace") / "stats" / "review-patterns.jsonl"
REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
KEY_RE = re.compile(r"^[a-z0-9]+(-[a-z0-9]+){0,7}$")
CLASSES = ("finding", "convention")
EVENTS = ("seen", "promoted", "declined")
FIELDS = ("ts", "repo", "pr", "key", "class", "rule", "event")


class UsageError(Exception):
    pass


class Parser(argparse.ArgumentParser):
    def error(self, message: str) -> NoReturn:
        print(f"review-pattern-ledger: {message}", file=sys.stderr)
        raise SystemExit(2)


def utc_now() -> datetime:
    return datetime.now(timezone.utc)


def format_ts(value: datetime) -> str:
    return value.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def validate(args: argparse.Namespace) -> None:
    if not REPO_RE.match(args.repo):
        raise UsageError(f"--repo must be owner/name: {args.repo!r}")
    if args.ttl_days < 1:
        raise UsageError("--ttl-days must be a positive integer")
    if getattr(args, "pr", None) is not None and args.pr < 1:
        raise UsageError("--pr must be a positive integer")
    keys = getattr(args, "key", None)
    for key in [keys] if isinstance(keys, str) else keys or []:
        if len(key) > 60 or not KEY_RE.match(key):
            raise UsageError(f"--key must be lowercase kebab, 1 to 8 words, at most 60 characters: {key!r}")
    rule = getattr(args, "rule", None)
    if rule is not None and (not 1 <= len(rule) <= 200 or "\n" in rule or "\r" in rule):
        raise UsageError("--rule must be one line of 1 to 200 characters")


def valid_event(row: dict[str, Any]) -> bool:
    return (
        parse_ts(row.get("ts")) is not None
        and isinstance(row.get("repo"), str)
        and isinstance(row.get("pr"), int)
        and not isinstance(row.get("pr"), bool)
        and isinstance(row.get("key"), str)
        and row.get("class") in CLASSES
        and isinstance(row.get("rule"), str)
        and row.get("event") in EVENTS
    )


def load(root: pathlib.Path) -> tuple[list[dict[str, Any]], int]:
    """Return (well-formed events, count of skipped lines). A missing file is empty."""
    path = root / LEDGER
    if not path.is_file():
        return [], 0
    rows, skipped = parse_jsonl_objects(path.read_text(encoding="utf-8", errors="replace").splitlines())
    events = [row for row in rows if valid_event(row)]
    return events, skipped + len(rows) - len(events)


def live(events: list[dict[str, Any]], now: datetime, ttl_days: int) -> list[dict[str, Any]]:
    """Events inside the TTL, plus a key's older promoted/declined events while the key stays live.

    A terminal decision lasts until every event of its key has expired, so a key that keeps
    recurring is never offered again just because its decision aged out.
    """
    cutoff = now - timedelta(days=ttl_days)
    fresh = [event for event in events if parse_ts(event["ts"]) >= cutoff]
    live_keys = {(event["repo"], event["key"]) for event in fresh}
    return [
        event
        for event in events
        if parse_ts(event["ts"]) >= cutoff
        or (event["event"] != "seen" and (event["repo"], event["key"]) in live_keys)
    ]


def summarize(events: list[dict[str, Any]], repo: str, key: str) -> dict[str, Any]:
    """Fold one key's live events into its PRs, newest rule, last sighting, and state."""
    mine = sorted(
        (e for e in events if e["repo"] == repo and e["key"] == key),
        key=lambda e: parse_ts(e["ts"]),
    )
    seen = [e for e in mine if e["event"] == "seen"]
    terminal = [e["event"] for e in mine if e["event"] != "seen"]
    return {
        "key": key,
        "class": seen[-1]["class"] if seen else None,
        "rule": seen[-1]["rule"] if seen else None,
        "prs": sorted({e["pr"] for e in seen}),
        "last_seen": seen[-1]["ts"] if seen else None,
        "state": terminal[-1] if terminal else "open",
    }


def cmd_list(args: argparse.Namespace, root: pathlib.Path) -> dict[str, Any]:
    events, skipped = load(root)
    current = live(events, utc_now(), args.ttl_days)
    keys = sorted({e["key"] for e in current if e["repo"] == args.repo and e["event"] == "seen"})
    return {
        "repo": args.repo,
        "patterns": [summarize(current, args.repo, key) for key in keys],
        "skipped_lines": skipped,
    }


def cmd_check(args: argparse.Namespace, root: pathlib.Path) -> dict[str, Any]:
    events, _ = load(root)
    current = live(events, utc_now(), args.ttl_days)
    results = []
    for key in dict.fromkeys(args.key):
        summary = summarize(current, args.repo, key)
        prs_before = [pr for pr in summary["prs"] if pr != args.pr]
        results.append(
            {
                "key": key,
                "prs_before": prs_before,
                "state": summary["state"],
                "would_promote": summary["state"] == "open" and bool(prs_before),
            }
        )
    return {"repo": args.repo, "pr": args.pr, "keys": results}


def cmd_record(args: argparse.Namespace, root: pathlib.Path) -> dict[str, Any]:
    now = utc_now()
    base = {"ts": format_ts(now), "repo": args.repo, "pr": args.pr, "key": args.key, "class": args.cls, "rule": args.rule}
    new = [{**base, "event": "seen"}]
    if args.promoted:
        new.append({**base, "event": "promoted"})
    elif args.declined:
        new.append({**base, "event": "declined"})
    with held(root):
        events, skipped = load(root)
        kept = live(events, now, args.ttl_days)
        kept += new
        text = "".join(json.dumps({f: e[f] for f in FIELDS}, separators=(",", ":")) + "\n" for e in kept)
        atomic_write(root / LEDGER, text.encode("utf-8"))
    summary = summarize(kept, args.repo, args.key)
    return {
        "recorded": True,
        "distinct_prs": len(summary["prs"]),
        "state": summary["state"],
        "pruned": skipped + len(events) - (len(kept) - len(new)),
    }


def build_parser() -> Parser:
    parser = Parser(description="Recurrence ledger for discuss-pr review patterns")
    subparsers = parser.add_subparsers(dest="command", required=True, parser_class=Parser)

    def common(sub: argparse.ArgumentParser) -> None:
        sub.add_argument("--repo", required=True)
        sub.add_argument("--ttl-days", type=int, default=180)
        sub.add_argument("--root")

    list_parser = subparsers.add_parser("list", help="keys seen inside the TTL for one repo")
    common(list_parser)
    list_parser.set_defaults(func=cmd_list)

    check_parser = subparsers.add_parser("check", help="would each key be promoted on this PR")
    common(check_parser)
    check_parser.add_argument("--pr", type=int, required=True)
    check_parser.add_argument("--key", action="append", required=True)
    check_parser.set_defaults(func=cmd_check)

    record_parser = subparsers.add_parser("record", help="append a sighting and prune expired events")
    common(record_parser)
    record_parser.add_argument("--pr", type=int, required=True)
    record_parser.add_argument("--key", required=True)
    record_parser.add_argument("--class", dest="cls", choices=CLASSES, required=True)
    record_parser.add_argument("--rule", required=True)
    outcome = record_parser.add_mutually_exclusive_group()
    outcome.add_argument("--promoted", action="store_true")
    outcome.add_argument("--declined", action="store_true")
    record_parser.set_defaults(func=cmd_record)
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        validate(args)
    except UsageError as exc:
        print(f"review-pattern-ledger: {exc}", file=sys.stderr)
        return 2
    # GitHub owner and repo names are case-insensitive, so one repo keeps one ledger.
    args.repo = args.repo.lower()
    try:
        result = args.func(args, resolve_root(args.root))
    except (LockError, OSError) as exc:
        print(f"review-pattern-ledger: {exc}", file=sys.stderr)
        return 1
    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    utf8_stdio()
    sys.exit(main())
