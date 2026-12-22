#!/usr/bin/env python3
"""
skill-load-budget.py - Measure how many bytes each command pulls in on its default path.

A command's load is its own file plus every `.claude/docs/*.md` it names in backticks,
one level deep. A doc named only as `.claude/docs/x.md → Heading` (or `->`) counts only those
sections, resolved the way `kb-section.py get` resolves them; a doc named once without
an anchor counts whole. This over-approximates: mutually exclusive mode docs all count.

Usage:
  skill-load-budget.py measure [--root DIR]            JSON per command
  skill-load-budget.py check [--root DIR]              compare with the budget file
  skill-load-budget.py write-baseline [--root DIR]     rewrite the budget file

Exit codes: 0 ok, 1 a command is over its ceiling, has no budget entry, or names an
anchor that resolves to no heading, 2 usage error.
"""

from __future__ import annotations

import argparse
import json
import math
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from nase_script import load_script, utf8_stdio

_sections = load_script("kb_section", Path(__file__).resolve().parent / "kb-section.py")

SCHEMA = "nase.skill-load-budget.v1"
BUDGET_FILE = ".claude/skill-load-budget.json"
COMMANDS_DIR = ".claude/commands/nase"
REF_RE = re.compile(
    r"`(\.claude/docs/[A-Za-z0-9_./-]+\.md)(?:\s*(?:→|->)\s*([^`]+?))?\s*`"
)
HEADROOM = 1.1
ROUND_TO = 500


def doc_bytes(path: Path, anchors: set[str]) -> tuple[int, list[str]]:
    """Bytes the named sections of one doc cost, and the anchors that matched nothing."""
    raw = path.read_bytes()
    if not anchors:
        return len(raw), []
    lines = raw.decode("utf-8", errors="replace").splitlines(keepends=True)
    sections = _sections.parse_sections([line.rstrip("\r\n") for line in lines])
    covered: set[int] = set()
    unresolved = []
    for anchor in sorted(anchors):
        try:
            section = _sections.find_section(sections, anchor)
        except (LookupError, ValueError):  # no match, or more than one heading matches
            unresolved.append(anchor)
            continue
        covered.update(range(section["start"], section["end"] + 1))
    if unresolved:
        return len(raw), unresolved
    return sum(len(lines[n - 1].encode("utf-8")) for n in covered), []


def measure_command(root: Path, command: Path) -> dict[str, object]:
    text = command.read_text(encoding="utf-8", errors="replace")
    refs: dict[str, set[str] | None] = {}
    for match in REF_RE.finditer(text):
        rel, anchor = match.group(1), match.group(2)
        if anchor is None:
            refs[rel] = None
        elif refs.get(rel, set()) is not None:
            refs.setdefault(rel, set()).add(anchor.strip())
    docs: dict[str, int] = {}
    missing: list[str] = []
    unresolved: list[str] = []
    for rel, anchors in sorted(refs.items()):
        path = root / rel
        if not path.is_file():
            missing.append(rel)
            continue
        size, bad = doc_bytes(path, anchors or set())
        docs[rel] = size
        unresolved += [f"{rel} → {anchor}" for anchor in bad]
    entry = len(command.read_bytes())
    return {
        "entry_bytes": entry,
        "docs": docs,
        "total_bytes": entry + sum(docs.values()),
        "missing": missing,
        "unresolved": unresolved,
    }


def measure(root: Path) -> dict[str, dict[str, object]]:
    return {
        path.stem: measure_command(root, path)
        for path in sorted((root / COMMANDS_DIR).glob("*.md"))
    }


def ceiling_for(total: int) -> int:
    return int(math.ceil(total * HEADROOM / ROUND_TO) * ROUND_TO)


def check(root: Path) -> int:
    budget_path = root / BUDGET_FILE
    try:
        budget = json.loads(budget_path.read_text(encoding="utf-8"))["skills"]
    except (OSError, ValueError, KeyError) as exc:
        print(f"skill-load-budget: cannot read {BUDGET_FILE}: {exc}", file=sys.stderr)
        return 1
    problems = []
    for name, row in measure(root).items():
        total = int(row["total_bytes"])
        entry = budget.get(name)
        if entry is None:
            problems.append(
                f"{name}: no budget entry; run write-baseline and review the diff"
            )
        elif total > int(entry["ceiling"]):
            problems.append(
                f"{name}: {total} bytes, over its ceiling of {entry['ceiling']}"
            )
        problems += [
            f"{name}: anchor matches no single heading: {ref}"
            for ref in row["unresolved"]
        ]
    for line in problems:
        print(f"FAIL  {line}", file=sys.stderr)
    if not problems:
        print(f"skill-load-budget: {len(budget)} commands within budget")
    return 1 if problems else 0


def write_baseline(root: Path) -> int:
    skills = {
        name: {
            "baseline": row["total_bytes"],
            "ceiling": ceiling_for(int(row["total_bytes"])),
        }
        for name, row in measure(root).items()
    }
    payload = {"schema": SCHEMA, "headroom": HEADROOM, "skills": skills}
    (root / BUDGET_FILE).write_text(
        json.dumps(payload, indent=2) + "\n", encoding="utf-8", newline="\n"
    )
    print(f"skill-load-budget: wrote {len(skills)} commands to {BUDGET_FILE}")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[1])
    parser.add_argument("action", choices=["measure", "check", "write-baseline"])
    parser.add_argument("--root", default=str(Path(__file__).resolve().parents[2]))
    args = parser.parse_args()
    root = Path(args.root).resolve()
    if args.action == "measure":
        print(json.dumps(measure(root), indent=2, ensure_ascii=False))
        return 0
    if args.action == "check":
        return check(root)
    return write_baseline(root)


if __name__ == "__main__":
    utf8_stdio()
    sys.exit(main())
