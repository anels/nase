#!/usr/bin/env python3
"""Repo self-checks that used to be Python heredocs inside validate-workspace.sh.

- Every command file carries `name`, `description`, and (outside the generated
  `workspace/` wrappers) `category`, parsed the same way `command_catalog.py`
  parses it.
- Every `/nase:<command>` reference in README, CLAUDE.md, commands, and shared
  docs resolves to a command file.

Wiring checks live in `hook_catalog.py`. Exit 0 = clean, 1 = findings.
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from command_catalog import parse_frontmatter
from nase_script import utf8_stdio

COMMAND_REF_RE = re.compile(r"/nase:([a-z][a-z0-9-]*)(?::[a-z0-9-]+)?")


def check_frontmatter(root: Path) -> list[str]:
    errors: list[str] = []
    for path in sorted((root / ".claude/commands/nase").rglob("*.md")):
        try:
            fields = parse_frontmatter(path)
        except ValueError as exc:
            errors.append(str(exc))
            continue
        errors += [
            f"{path}: missing frontmatter field: {required}"
            for required in ("name", "description")
            if not fields.get(required)
        ]
        if path.parent.name != "workspace" and not fields.get("category"):
            errors.append(f"{path}: missing frontmatter field: category")
    return errors


def check_command_refs(root: Path) -> list[str]:
    commands = root / ".claude/commands/nase"
    known = {path.stem for path in commands.glob("*.md")}
    paths = [root / "README.md", root / "CLAUDE.md"]
    paths.extend(sorted(commands.glob("*.md")))
    paths.extend(sorted((root / ".claude/docs").glob("*.md")))

    errors: list[str] = []
    for path in paths:
        if not path.is_file():
            continue
        text = path.read_text(encoding="utf-8", errors="replace")
        for lineno, line in enumerate(text.splitlines(), 1):
            for match in COMMAND_REF_RE.finditer(line):
                command = match.group(1)
                if command == "workspace":
                    continue
                if command not in known:
                    errors.append(f"{path}:{lineno}: unknown command reference /nase:{command}")
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", default=str(Path(__file__).resolve().parents[2]))
    args = parser.parse_args()
    root = Path(args.root)

    errors = check_frontmatter(root) + check_command_refs(root)
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    utf8_stdio()
    raise SystemExit(main())
