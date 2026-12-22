#!/usr/bin/env python3
"""Prove that a KB cleanup kept every gotcha and constraint entry.

`snapshot` records each entry worth protecting before a cleanup: every line under a
constraint, gotcha, or boundary heading, plus any line worded like a gotcha wherever it
sits, because inventory sections being deleted often hide one. `diff` then looks for each
entry anywhere in the KB after the cleanup. An entry that moved or was reformatted still
counts; one that is gone fails the run unless `--accept-lost` gives its id and a reason.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import re
import sys
from typing import Any

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

from nase_script import load_script, utf8_stdio

SCAN = load_script("kb_hygiene_scan", pathlib.Path(__file__).resolve().parent / "kb-hygiene-scan.py")

SCHEMA = "nase.kb-entry-snapshot.v1"
PROTECTED_SECTION_RE = re.compile(
    r"\b(constraints?|gotchas?|footguns?|pitfalls?|caveats?|brittle|boundar(?:y|ies)|invariants?|known issues?)\b",
    re.I,
)
GOTCHA_LINE_RE = re.compile(
    r"\b(never|must|do not|don't|cannot|can't|fails?|failing|breaks?|silently|avoid|beware|gotcha|footgun"
    r"|only works|requires?)\b",
    re.I,
)
TABLE_SEPARATOR_RE = re.compile(r"^\s*\|?\s*:?-{3,}")
LIST_MARKER_RE = re.compile(r"^\s*(?:[-*+]|\d+[.)])\s+")
MIN_KEY_CHARS = 12


class UsageError(Exception):
    pass


def normalize(line: str) -> str:
    text = LIST_MARKER_RE.sub("", line)
    text = re.sub(r"[|`]|\*\*", " ", text)
    return re.sub(r"\s+", " ", text).strip().lower().rstrip(".;:, ")


def visible_lines(text: str) -> list[tuple[int, str]]:
    """(line number, text) for lines outside fences, with HTML comments removed."""
    lines = text.removeprefix("\ufeff").splitlines()
    fenced = SCAN.fenced_lines(lines)
    visible: list[tuple[int, str]] = []
    in_comment = False
    for idx, raw in enumerate(lines, start=1):
        if idx in fenced:
            continue
        line, in_comment = SCAN.strip_html_comments(raw, in_comment)
        visible.append((idx, line))
    return visible


def file_entries(text: str, rel_path: str) -> list[dict[str, Any]]:
    entries: list[dict[str, Any]] = []
    stack: list[tuple[int, str, int]] = []
    visible = visible_lines(text)
    for pos, (idx, line) in enumerate(visible):
        heading = SCAN.HEADING_RE.match(line)
        if heading:
            level = len(heading.group(1))
            while stack and stack[-1][0] >= level:
                stack.pop()
            stack.append((level, heading.group(2).strip(), idx))
            continue
        following = visible[pos + 1][1] if pos + 1 < len(visible) else ""
        if TABLE_SEPARATOR_RE.match(line) or TABLE_SEPARATOR_RE.match(following):
            continue
        key = normalize(line)
        if len(key) < MIN_KEY_CHARS:
            continue
        section = SCAN.section_text(stack)
        if PROTECTED_SECTION_RE.search(section) or GOTCHA_LINE_RE.search(line):
            entries.append(
                {
                    "id": hashlib.sha256(key.encode("utf-8")).hexdigest()[:12],
                    "path": rel_path,
                    "line": idx,
                    "section": section,
                    "text": line.strip(),
                    "key": key,
                }
            )
    return entries


def kb_texts(root: pathlib.Path) -> dict[str, str]:
    return {
        path.relative_to(root).as_posix(): path.read_text(encoding="utf-8", errors="replace")
        for path in SCAN.kb_markdown_files(root)
    }


def cmd_snapshot(args: argparse.Namespace) -> int:
    root = pathlib.Path(args.root).resolve()
    texts = kb_texts(root)
    seen: set[str] = set()
    entries: list[dict[str, Any]] = []
    for rel_path, text in texts.items():
        for entry in file_entries(text, rel_path):
            if entry["id"] not in seen:
                seen.add(entry["id"])
                entries.append(entry)
    out = pathlib.Path(args.out)
    out.write_text(json.dumps({"schema": SCHEMA, "entries": entries}, indent=2) + "\n", encoding="utf-8")
    files = len({entry["path"] for entry in entries})
    print(f"{len(entries)} entries from {files} file{'' if files == 1 else 's'} -> {out}")
    return 0


def read_accepted(path: pathlib.Path, known: set[str]) -> dict[str, str]:
    accepted: dict[str, str] = {}
    for number, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        entry_id, _, reason = line.partition(" ")
        if not reason.strip():
            raise UsageError(f"{path}:{number}: accepted id {entry_id} needs a reason")
        if entry_id not in known:
            raise UsageError(f"{path}:{number}: id {entry_id} is not in the snapshot")
        accepted[entry_id] = reason.strip()
    return accepted


def cmd_diff(args: argparse.Namespace) -> int:
    root = pathlib.Path(args.root).resolve()
    before = json.loads(pathlib.Path(args.before).read_text(encoding="utf-8"))
    if before.get("schema") != SCHEMA:
        raise UsageError(f"{args.before} is not a {SCHEMA} snapshot")
    entries = before["entries"]
    accepted = read_accepted(pathlib.Path(args.accept_lost), {e["id"] for e in entries}) if args.accept_lost else {}
    corpus = "\n".join(normalize(line) for text in kb_texts(root).values() for _, line in visible_lines(text))

    missing = [entry for entry in entries if entry["key"] not in corpus]
    lost = [entry for entry in missing if entry["id"] not in accepted]
    kept_by_reason = [dict(entry, reason=accepted[entry["id"]]) for entry in missing if entry["id"] in accepted]
    summary = f"{len(entries) - len(missing)} survived, {len(lost)} lost, {len(kept_by_reason)} accepted"
    if args.json:
        print(json.dumps({"summary": summary, "lost": lost, "accepted": kept_by_reason}, indent=2))
    else:
        print(summary)
        for entry in lost:
            print(f"LOST {entry['id']} {entry['path']}:{entry['line']} [{entry['section']}] {entry['text']}")
    return 1 if lost else 0


def parse_args(argv: list[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)
    snap = sub.add_parser("snapshot", help="Record protected KB entries before a cleanup.")
    snap.add_argument("--root", default=".", help="Workspace root holding workspace/kb.")
    snap.add_argument("--out", required=True, help="Snapshot JSON to write; keep it outside workspace/kb.")
    diff = sub.add_parser("diff", help="Fail when a snapshot entry is gone from the KB.")
    diff.add_argument("--root", default=".", help="Workspace root holding workspace/kb.")
    diff.add_argument("--before", required=True, help="Snapshot JSON written by `snapshot`.")
    diff.add_argument("--accept-lost", help="File of `<id> <reason>` lines for entries removed on purpose.")
    diff.add_argument("--json", action="store_true", help="Emit machine-readable JSON.")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    try:
        return cmd_snapshot(args) if args.command == "snapshot" else cmd_diff(args)
    except UsageError as exc:
        print(f"kb-entry-snapshot: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    utf8_stdio()
    sys.exit(main())
