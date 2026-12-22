#!/usr/bin/env python3
"""
kb-direct-write-check.py - Reject a direct Edit, Write or MultiEdit that adds a KB admission violation.

Reads one PreToolUse payload on stdin. When the target is a KB entry file under
`workspace/kb/`, it builds the file as the call would leave it and runs the same
comparison `workspace-write-guard.py` runs: only block findings the current file does not
already carry count (`kb-hygiene-scan.py added_block_findings`).

Exit codes:
  0  allowed, or the payload could not be checked (a quality check must not block a write
     on its own breakage)
  2  the call adds at least one block finding

Escape hatch is handled by the hook wrapper: NASE_KB_DIRECT_WRITE_GUARD=0.
"""

from __future__ import annotations

import json
import os
import pathlib
import sys

_here = pathlib.Path(__file__).resolve().parent
try:
    sys.path.insert(0, str(_here))
    from nase_script import load_script, utf8_stdio

    _scan = load_script("kb_hygiene_scan", _here / "kb-hygiene-scan.py")
except Exception as exc:
    print(f"[kb-direct-write-guard] not checked: {type(exc).__name__}", file=sys.stderr)
    sys.exit(0)

KB_DIR = "workspace/kb/"
SHOW = 5


def kb_rel(path: pathlib.Path) -> str | None:
    """The `workspace/kb/...` path of a KB entry file, else None."""
    root = os.environ.get("NASE_ROOT")
    if root:
        try:
            rel = path.relative_to(pathlib.Path(root).resolve()).as_posix()
        except ValueError:
            return None
    else:
        posix = path.as_posix()
        marker = posix.rfind("/" + KB_DIR)
        if marker < 0:
            return None
        rel = posix[marker + 1 :]
    if not rel.startswith(KB_DIR) or not _scan.is_kb_content_path(rel[len(KB_DIR) :]):
        return None
    return rel


def proposed_text(tool: str, tool_input: dict, current: str) -> str | None:
    """The file as the call would leave it, or None when the call would fail anyway."""
    if tool == "Write":
        return str(tool_input["content"])
    edits = tool_input["edits"] if tool == "MultiEdit" else [tool_input]
    text = current
    for edit in edits:
        old, new = str(edit["old_string"]), str(edit["new_string"])
        if old not in text:
            return None
        text = (
            text.replace(old, new)
            if edit.get("replace_all")
            else text.replace(old, new, 1)
        )
    return text


def main() -> int:
    try:
        payload = json.load(sys.stdin)
        tool_input = payload.get("tool_input") or {}
        path = pathlib.Path(str(tool_input.get("file_path", ""))).resolve()
        rel = kb_rel(path)
        if rel is None:
            return 0
        current = (
            path.read_text(encoding="utf-8", errors="replace") if path.exists() else ""
        )
        proposed = proposed_text(str(payload.get("tool_name", "")), tool_input, current)
        if proposed is None:
            return 0
        added = _scan.added_block_findings(current, proposed, rel)
    except Exception as exc:
        print(
            f"[kb-direct-write-guard] not checked: {type(exc).__name__}",
            file=sys.stderr,
        )
        return 0
    if not added:
        return 0
    print(
        "BLOCKED by kb-direct-write-guard: this write adds a KB admission violation (kb-template.md -> Writing Conventions).",
        file=sys.stderr,
    )
    for row in added[:SHOW]:
        print(
            f"  {rel}:{row['line']} {row['category']}: {row['message']}",
            file=sys.stderr,
        )
    if len(added) > SHOW:
        print(f"  ... and {len(added) - SHOW} more", file=sys.stderr)
    print(
        "Verify or drop the flagged entry; never strip only its marker. Rules: .claude/docs/kb-hygiene.md -> Admission Scan.",
        file=sys.stderr,
    )
    print(
        "Set NASE_KB_DIRECT_WRITE_GUARD=0 only for a one-off repair.", file=sys.stderr
    )
    return 2


if __name__ == "__main__":
    utf8_stdio()
    sys.exit(main())
