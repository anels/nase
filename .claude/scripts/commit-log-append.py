#!/usr/bin/env python3
"""Append a `## Commits` block to a daily log under the shared daily-log lock.

Usage: commit-log-append.py --root DIR --date YYYY-MM-DD < input

The first stdin line is the fingerprint and the rest is the block. The fingerprint
grows with the commit count, so argv could not carry it. Under
`workspace/logs/.daily-log.lock` (the lock `daily-log-append.py` takes) the script
skips when `.last-commit-fingerprint` already holds `DATE:FINGERPRINT`; otherwise it
appends a `## Commits` section holding the block and rewrites the fingerprint file
atomically. Prints `appended` or `unchanged`.
"""

from __future__ import annotations

import argparse
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

from nase_fs import atomic_write, lock_exclusive
from nase_log import commit_lines, split_activity
from nase_script import utf8_stdio


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", required=True)
    parser.add_argument("--date", required=True)
    args = parser.parse_args()
    fingerprint = sys.stdin.buffer.readline().decode("utf-8").rstrip("\r\n")
    block = sys.stdin.buffer.read()

    logs = pathlib.Path(args.root) / "workspace" / "logs"
    logs.mkdir(parents=True, exist_ok=True)
    log = logs / f"{args.date}.md"
    fp_file = logs / ".last-commit-fingerprint"
    stamp = f"{args.date}:{fingerprint}"

    with open(logs / ".daily-log.lock", "a") as lock:
        lock_exclusive(lock)
        try:
            last = fp_file.read_bytes().decode("utf-8", errors="replace").strip()
        except FileNotFoundError:
            last = ""
        if last == stamp:
            print("unchanged")
            return 0
        _, _, incoming = split_activity("## Commits\n" + block.decode("utf-8"))
        if incoming and log.is_file():
            _, _, existing = split_activity(log.read_text(encoding="utf-8"))
            delta = {key: row for key, row in incoming.items() if key not in existing}
            block = ("\n".join(commit_lines(delta)) + "\n").encode() if delta else b""
        if block:
            with open(log, "ab") as handle:
                handle.write(b"\n## Commits\n" + block + b"\n")
        atomic_write(fp_file, (stamp + "\n").encode("utf-8"))
    print("appended" if block else "unchanged")
    return 0


if __name__ == "__main__":
    utf8_stdio()
    sys.exit(main())
