#!/usr/bin/env python3
"""Prune top-level entries of workspace/tmp/. Dry-run unless --apply.

An entry is deleted only when both hold:
  - its newest file is older than --days,
  - no durable location references it (efforts, kb, tasks, journals, recaps,
    stats, context, communication style, workspace skills, the Confluence
    publication ledger, .claude/, and the last --log-days daily logs).
Never deleted, because something reads them later by a templated name no
durable file spells out: keep/, external-actions/, .content-hashes, prune
manifests, workspace-write-guard.py move-recovery/rollback files (the only copy
of a source after a failed move), fsd phase, research, QA state, and secret-allowlist files
(kept for diagnosis next to a retained worktree), and `kb-intake-*.md` files
(the KB intake queue, read later by glob and deleted by the drain that consumes them).

Deletion is permanent. stop-backup.sh excludes workspace/tmp/ from every
archive, so no backup can restore a pruned entry. The manifest is the only
record of what was removed.

--manifest appends one `<path>\t<bytes>` line per deleted (or would-delete)
entry before anything is deleted, so several runs on one day share a file. A
relative manifest path resolves against --root. --json lists the target paths.
Exits 0 on success, including when some entries could not be deleted (they are
listed under `failed`), and 2 on an invalid invocation, a missing workspace/tmp/,
a reference scan that could not read every source, or an unwritable manifest
(nothing is deleted in those cases).
"""

from __future__ import annotations

import argparse
import codecs
import contextlib
import json
import os
import re
import shutil
import stat
import sys
import time
from collections.abc import Iterator
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from nase_fs import retry_writable
from nase_script import utf8_stdio

NEVER = {"keep", "external-actions", ".content-hashes"}
NEVER_PREFIXES = (
    "tmp-prune-",
    "move-recovery-",
    "move-rollback-",
    "fsd-phases-",
    "fsd-research-",
    "fsd-secret-allowlist-",
    "kb-intake-",
)
DURABLE = [
    "workspace/efforts",
    "workspace/kb",
    "workspace/tasks",
    "workspace/journals",
    "workspace/recaps",
    "workspace/stats",
    "workspace/context.md",
    "workspace/communication-style.md",
    "workspace/confluence-publications.jsonl",
    "workspace/skills",
    ".claude",
]
DAILY_LOG = re.compile(r"20\d\d-\d\d-\d\d\.md", re.ASCII)
PLAIN_NAME = r"[A-Za-z0-9._-]+"
SEPARATOR = r"(?:/|\\\\|\\)"  # the middle one is a backslash escaped in JSON
REFERENCE = re.compile(rf"workspace{SEPARATOR}tmp{SEPARATOR}({PLAIN_NAME})", re.IGNORECASE)


def protected(name: str) -> bool:
    return (
        name in NEVER
        or name.startswith(NEVER_PREFIXES)
        or (name.startswith("fsd-qa-") and name.endswith("-state.json"))
    )


def _raise(exc: OSError) -> None:
    raise exc


def source_files(sources: list[Path]) -> Iterator[Path]:
    """Every regular file in the durable sources. Raises OSError when one cannot be listed."""
    for source in sources:
        if not source.is_dir():
            yield source
            continue
        for folder, subfolders, names in os.walk(source, onerror=_raise):
            subfolders[:] = [name for name in subfolders if name != "__pycache__"]
            for name in names:
                path = Path(folder, name)
                if stat.S_ISREG(path.lstat().st_mode):
                    yield path


def read_text(path: Path) -> str:
    data = path.read_bytes()
    encoding = "utf-16" if data.startswith((codecs.BOM_UTF16_LE, codecs.BOM_UTF16_BE)) else "utf-8"
    text = data.decode(encoding, errors="replace")
    if "\0" not in text:
        return text
    # Dropping NUL leaves the ASCII part of UTF-16 text without a byte order mark readable.
    # The second copy is for NUL as a separator, which would join a name to the next word.
    return text.replace("\0", "") + "\n" + text.replace("\0", " ")


def fixed_text(text: str) -> str:
    return text.casefold().replace("\\\\", "/").replace("\\", "/")


def referenced(root: Path, log_days: int, names: list[str]) -> set[str] | None:
    """The casefolded names cited as workspace/tmp/<name> by a durable source, or None
    when a source could not be read. Names with spaces or other punctuation are searched
    as fixed text, because a regex cannot tell where such a name ends."""
    # lexists, because a dangling link is a source that cannot be read, not a missing one.
    sources = [root / p for p in DURABLE if os.path.lexists(root / p)]
    logs = root / "workspace" / "logs"
    if log_days > 0 and os.path.lexists(logs):
        try:
            days = sorted(name for name in os.listdir(logs) if DAILY_LOG.fullmatch(name))
        except OSError:
            return None
        sources += [logs / name for name in days[-log_days:]]
    # A name that is not UTF-8 holds lone surrogates, which no decoded text contains.
    unusual = {
        n.casefold(): fixed_text("workspace/tmp/" + n.encode("utf-8", errors="replace").decode("utf-8"))
        for n in names
        if not re.fullmatch(PLAIN_NAME, n)
    }
    found: set[str] = set()
    try:
        for path in source_files(sources):
            text = read_text(path)
            found.update(name.casefold() for name in REFERENCE.findall(text))
            if unusual:
                fixed = fixed_text(text)
                found.update(name for name, term in unusual.items() if term in fixed)
    except OSError:
        return None
    # A sentence-final period is captured with the name.
    return found | {name.rstrip(".") for name in found}


def remove(path: Path) -> None:
    if path.is_dir() and not path.is_symlink():
        shutil.rmtree(path, onexc=retry_writable)
        return
    try:
        os.unlink(path)
    except OSError as exc:
        retry_writable(os.unlink, str(path), exc)


def tree_stats(path: Path) -> tuple[float, int]:
    """Newest mtime and total bytes of an entry, without following symlinks."""
    st = path.lstat()
    if not path.is_dir() or path.is_symlink():
        return st.st_mtime, st.st_size
    newest, total = st.st_mtime, 0
    for dirpath, _, files in os.walk(path):
        for name in files:
            with contextlib.suppress(OSError):
                fst = os.lstat(os.path.join(dirpath, name))
                newest = max(newest, fst.st_mtime)
                total += fst.st_size
    return newest, total


def main() -> int:
    parser = argparse.ArgumentParser(description="Prune top-level entries of workspace/tmp/.")
    parser.add_argument("--root", default=".", help="nase repository root")
    parser.add_argument("--days", type=float, default=3, help="minimum age of an entry's newest file")
    parser.add_argument("--log-days", type=int, default=7, help="recent daily logs that protect references")
    parser.add_argument("--apply", action="store_true", help="delete permanently; default is a dry-run")
    parser.add_argument("--manifest", help="append deleted entries as <path>\\t<bytes> lines")
    parser.add_argument("--json", action="store_true", help="print the summary as JSON")
    args = parser.parse_args()

    root = Path(args.root).resolve()
    tmp = root / "workspace" / "tmp"
    if not tmp.is_dir():
        print(f"tmp-prune: {tmp} not found", file=sys.stderr)
        return 2
    if not args.days > 0:  # also rejects nan, which would make every entry old
        print("tmp-prune: --days must be positive", file=sys.stderr)
        return 2

    cutoff = time.time() - args.days * 86400
    kept = {"never": 0, "referenced": 0, "recent": 0}
    old: list[tuple[str, int]] = []
    for entry in sorted(tmp.iterdir()):
        if protected(entry.name):
            kept["never"] += 1
            continue
        try:
            newest, size = tree_stats(entry)
        except FileNotFoundError:
            continue
        if newest >= cutoff:
            kept["recent"] += 1
        else:
            old.append((entry.name, size))

    # A name with a newline would split its manifest line, so it is never a target.
    old = [(n, b) for n, b in old if "\n" not in n]
    refs = referenced(root, args.log_days, [n for n, _ in old]) if old else set()
    if refs is None:
        print("tmp-prune: reference scan failed; nothing deleted", file=sys.stderr)
        return 2
    targets = [(name, size) for name, size in old if name.casefold() not in refs]
    kept["referenced"] = len(old) - len(targets)

    if args.manifest:
        # Written before deleting, so an interrupted run still leaves its record.
        try:
            with open(root / args.manifest, "a", encoding="utf-8") as handle:
                handle.writelines(f"workspace/tmp/{n}\t{b}\n" for n, b in targets)
        except OSError as exc:
            print(f"tmp-prune: cannot write manifest: {exc}; nothing deleted", file=sys.stderr)
            return 2

    failed: dict[str, str] = {}
    if args.apply:
        for name, _ in targets:
            path = tmp / name
            try:
                remove(path)
            except OSError as exc:
                failed[name] = str(exc)

    summary = {
        "mode": "apply" if args.apply else "dry-run",
        "days": args.days,
        "targets": len(targets),
        "bytes": sum(b for n, b in targets if n not in failed),
        "removed": len(targets) - len(failed) if args.apply else 0,
        "failed": [f"{n}: {e}" for n, e in failed.items()],
        "target_paths": [f"workspace/tmp/{n}" for n, _ in targets],
        "kept": kept,
    }
    if args.json:
        print(json.dumps(summary, indent=2))
    else:
        print(f"mode: {summary['mode']}  days: {args.days:g}")
        print(f"targets: {len(targets)}  size: {summary['bytes'] / 1e6:.1f} MB  removed: {summary['removed']}")
        print("kept: " + "  ".join(f"{k}={v}" for k, v in kept.items()))
        for line in summary["failed"]:
            print(f"FAILED {line}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    utf8_stdio()
    sys.exit(main())
