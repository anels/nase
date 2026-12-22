#!/usr/bin/env python3
"""Decide how far up a stack of dependent PRs the proofs reach, for /nase:ship.

`select` reads a stack as JSON and returns its bottom-up order, a status per PR, the
verified run (the longest all-verified prefix), its ceiling and the next PR to validate.
A proof counts only when its recorded head SHA and merge base both match the PR's
current values, so a rebase or a new push turns it stale.

`recap` reads the one proof line /nase:validate writes, so no SHA is ever taken from
prose. A missing recap is not an error: it means the PR was never validated.

Both are pure: no gh, no git, no writes. Exit 0 is data, 1 is a structural error or an
unparseable recap (printed as JSON), 2 is a usage or input error.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from nase_script import utf8_stdio

EXIT_OK = 0
EXIT_STRUCTURE = 1
EXIT_USAGE = 2

VERDICT_STATUS = {"PASS": "verified", "PARTIAL": "partial", "FAIL": "failed"}
PR_STATES = {"OPEN", "MERGED", "CLOSED"}
PR_FIELDS = ("number", "base", "head", "head_sha", "merge_base", "state")
RECAP_LINE = re.compile(
    r"^Verdict: (PASS|PARTIAL|FAIL) \| base: ([0-9a-f]{40}) \| head: ([0-9a-f]{40})$"
)


class UsageError(Exception):
    pass


class StructureError(Exception):
    def __init__(self, code: str, pr: int | None) -> None:
        super().__init__(code)
        self.code = code
        self.pr = pr


def load_stack(path: str) -> tuple[str, list[dict]]:
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise UsageError(f"cannot read stack {path}: {exc}") from exc
    if not isinstance(data, dict) or not isinstance(data.get("default_branch"), str):
        raise UsageError("stack needs a string default_branch")
    prs = data.get("prs")
    if not isinstance(prs, list):
        raise UsageError("stack needs a prs list")
    for pr in prs:
        if not isinstance(pr, dict) or any(field not in pr for field in PR_FIELDS):
            raise UsageError(f"each PR needs {', '.join(PR_FIELDS)}: {pr!r}")
        if pr["state"] not in PR_STATES:
            raise UsageError(f"PR {pr['number']}: unknown state {pr['state']!r}")
        if pr.get("verdict") is not None and pr["verdict"] not in VERDICT_STATUS:
            raise UsageError(f"PR {pr['number']}: unknown verdict {pr['verdict']!r}")
    return data["default_branch"], prs


def chain_order(default_branch: str, prs: list[dict]) -> list[dict]:
    for pr in prs:
        if pr["state"] == "CLOSED":
            raise StructureError("closed_pr", pr["number"])
    merged = {pr["head"]: pr for pr in prs if pr["state"] == "MERGED"}
    open_prs = [pr for pr in prs if pr["state"] == "OPEN"]
    if not open_prs:
        return []

    for pr in open_prs:
        parent = merged.get(pr["base"])
        if parent is not None and parent["base"] != default_branch:
            raise StructureError("broken_chain", pr["number"])

    def on_default(pr: dict) -> bool:
        return pr["base"] == default_branch or pr["base"] in merged

    bottoms = [pr for pr in open_prs if on_default(pr)]
    if not bottoms:
        raise StructureError("no_bottom", open_prs[0]["number"])
    if len(bottoms) > 1:
        raise StructureError("branching", bottoms[1]["number"])

    order = [bottoms[0]]
    while True:
        children = [pr for pr in open_prs if pr["base"] == order[-1]["head"]]
        if not children:
            break
        if len(children) > 1:
            raise StructureError("branching", children[1]["number"])
        order.append(children[0])

    placed = {pr["number"] for pr in order}
    for pr in open_prs:
        if pr["number"] not in placed:
            raise StructureError("broken_chain", pr["number"])
    return order


def pr_status(pr: dict) -> str:
    verdict = pr.get("verdict")
    if verdict is None:
        return "not_validated"
    if pr.get("recap_head_sha") != pr["head_sha"] or pr.get("recap_merge_base") != pr["merge_base"]:
        return "stale"
    return VERDICT_STATUS[verdict]


def select(default_branch: str, prs: list[dict]) -> dict:
    order = chain_order(default_branch, prs)
    status = {str(pr["number"]): pr_status(pr) for pr in order}
    verified_run: list[int] = []
    for pr in order:
        if status[str(pr["number"])] != "verified":
            break
        verified_run.append(pr["number"])
    rest = order[len(verified_run):]
    return {
        "order": [pr["number"] for pr in order],
        "status": status,
        "verified_run": verified_run,
        "ceiling": verified_run[-1] if verified_run else None,
        "next_to_validate": rest[0]["number"] if rest else None,
    }


def read_recap(path: str) -> dict:
    recap = Path(path)
    if not recap.exists():
        return {"verdict": None, "base_sha": None, "head_sha": None}
    try:
        lines = recap.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeDecodeError):
        return {"error": "unparseable_recap"}
    found = {match.groups() for match in map(RECAP_LINE.match, lines) if match}
    if len(found) != 1:
        return {"error": "unparseable_recap"}
    verdict, base_sha, head_sha = found.pop()
    return {"verdict": verdict, "base_sha": base_sha, "head_sha": head_sha}


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Order a PR stack and read its proofs for /nase:ship.")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("select", help="order the stack and find its verified run").add_argument("stack")
    sub.add_parser("recap", help="read the proof line of a validate recap").add_argument("recap")
    return parser


def main(argv: list[str] | None = None) -> int:
    try:
        args = build_parser().parse_args(argv)
    except SystemExit as exc:
        return EXIT_USAGE if exc.code else EXIT_OK
    if args.command == "recap":
        result = read_recap(args.recap)
        print(json.dumps(result))
        return EXIT_STRUCTURE if "error" in result else EXIT_OK
    try:
        print(json.dumps(select(*load_stack(args.stack))))
    except UsageError as exc:
        print(f"ship-state: {exc}", file=sys.stderr)
        return EXIT_USAGE
    except StructureError as exc:
        print(json.dumps({"error": exc.code, "pr": exc.pr}))
        return EXIT_STRUCTURE
    return EXIT_OK


if __name__ == "__main__":
    utf8_stdio()
    sys.exit(main())
