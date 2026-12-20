#!/usr/bin/env python3
"""Validate live, git-ignored workspace data that the repo gate must not read.

CI has no workspace/, so this runs locally: from /nase:validate, or by hand.
It reports only entry keys and note lengths, never the note text: an over-long
note is usually pasted findings, and echoing it reprints whatever it picked up.

Exit 0 when the map is absent or clean, 1 on a contract violation.
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from nase_domain_map import ROW_RE, read_domain_map_text, strip_comments
from nase_script import utf8_stdio

SCOPE_NOTE_CAP = 80
PROJECT_ROW_RE = re.compile(r"^- [A-Za-z0-9._-]+ ")


def ungrouped_projects(assembled: str) -> list[str]:
    """Projects entries that sit under no `### ` group heading."""
    ungrouped: list[str] = []
    in_projects = False
    group = ""
    for line in assembled.splitlines():
        if line.startswith("## Projects"):
            in_projects, group = True, ""
            continue
        if line.startswith("## "):
            in_projects = False
        if not in_projects:
            continue
        if line.startswith("### "):
            group = line
            continue
        if not group and PROJECT_ROW_RE.match(line):
            ungrouped.append(line.split()[1])
    return ungrouped


def oversized_scope_notes(assembled: str, cap: int = SCOPE_NOTE_CAP) -> list[str]:
    """`key(length)` for every scope note over the cap."""
    oversized: list[str] = []
    for line in strip_comments(assembled).splitlines():
        match = ROW_RE.match(line)
        cut = line.find(" (", match.end()) if match else -1
        if cut > 0 and line.endswith(")") and len(line) - cut - 3 > cap:
            oversized.append(f"{match.group(1)}({len(line) - cut - 3})")
    return oversized


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", default=".", help="workspace root (default: cwd)")
    args = parser.parse_args()
    root = Path(args.root)

    map_path = root / "workspace/kb/.domain-map.md"
    if not map_path.is_file():
        print(f"SKIP  live domain map not present ({map_path})")
        return 0

    assembled = read_domain_map_text(map_path)
    failed = False

    ungrouped = ungrouped_projects(assembled)
    if ungrouped:
        failed = True
        print(
            f"FAIL  ungrouped Projects entries in {map_path}: "
            + " ".join(ungrouped),
            file=sys.stderr,
        )
    else:
        print("PASS  every Projects entry in the live map sits under a group heading")

    oversized = oversized_scope_notes(assembled)
    if oversized:
        failed = True
        print(
            f"FAIL  scope notes over {SCOPE_NOTE_CAP} chars in {map_path}: "
            + " ".join(oversized),
            file=sys.stderr,
        )
    else:
        print(f"PASS  every live scope note is within the {SCOPE_NOTE_CAP}-character cap")

    return 1 if failed else 0


if __name__ == "__main__":
    utf8_stdio()
    raise SystemExit(main())
