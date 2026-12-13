#!/usr/bin/env python3
"""Shared reader for `workspace/kb/.domain-map.md`.

Every script that asks "which KB files does the map route to?" must agree on three
things: what counts as a comment, what counts as a row, and how the map file is
assembled. When each reader carries its own answer, a path inside a comment or an
indented row is mapped for one script and missing for another, and nothing reports
the disagreement.

The map on disk is an index plus shards: `.domain-map.md` carries the format rules
and a `Shard: <path>` line per shard, and the rows live in `.domain-map.d/*.md`
next to it, one shard per top-level section. Readers that need the whole map read
it through `read_domain_map_text`, never by opening the index alone. Readers that
need one entry resolve through `kb-domain-resolve.sh` and never load the map whole.
"""

from __future__ import annotations

import re
from pathlib import Path

# A comment on its own lines takes its newline with it; an inline one leaves the row break alone.
COMMENT_RE = re.compile(r"^[ \t]*<!--.*?-->[ \t]*\n?|[ \t]*<!--.*?-->", re.S | re.M)
# Same row shape `kb-domain-resolve.sh` accepts: optional indent, `- key → target`.
ROW_RE = re.compile(r"^\s*-\s+(.+?)\s*→\s+([^ \t\[]+)")
SHARD_DIR_NAME = ".domain-map.d"
SHARD_LINE_RE = re.compile(r"^\s*Shard:\s+(\S+)")
# Folders under workspace/kb that only named commands read (kb-verification-recipe.md -> Consumers).
# The map has no row for them and every KB scanner skips them. kb-search.sh repeats this list in shell.
RESERVED_KB_SUBTREES = ("projects/verification/",)


def is_reserved_kb_path(path_in_kb: str) -> bool:
    return path_in_kb.startswith(RESERVED_KB_SUBTREES)


def strip_comments(text: str) -> str:
    return COMMENT_RE.sub("", text)


def shard_paths(map_path: Path) -> list[Path]:
    """Shard files in reading order: index-listed first, then any unlisted sorted.

    The index is the authority on order and membership; an unlisted shard still
    sorts in at the end so a writer cannot hide rows by forgetting the index line.
    A missing shard directory (single-file map) yields no shards.
    """
    shard_dir = map_path.parent / SHARD_DIR_NAME
    ordered: list[Path] = []
    seen: set[Path] = set()
    if map_path.is_file():
        for line in map_path.read_text(encoding="utf-8", errors="replace").splitlines():
            match = SHARD_LINE_RE.match(line)
            if match:
                candidate = map_path.parent / match.group(1)
                if candidate.is_file() and candidate not in seen:
                    seen.add(candidate)
                    ordered.append(candidate)
    if shard_dir.is_dir():
        for candidate in sorted(shard_dir.glob("*.md")):
            if candidate not in seen:
                seen.add(candidate)
                ordered.append(candidate)
    return ordered


def read_domain_map_text(map_path: Path) -> str:
    """Assembled map text: index first, then each shard, newline-joined."""
    parts = [map_path.read_text(encoding="utf-8", errors="replace")]
    parts.extend(
        shard.read_text(encoding="utf-8", errors="replace") for shard in shard_paths(map_path)
    )
    return "\n".join(part.rstrip("\n") for part in parts) + "\n"
