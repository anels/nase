#!/usr/bin/env python3
"""Start a command that keeps running after the caller exits.

usage: detach-run.py <program> [args...]
"""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from nase_script import utf8_stdio


def main(argv: list[str]) -> int:
    if not argv:
        print("usage: detach-run.py <program> [args...]", file=sys.stderr)
        return 2
    options: dict[str, object] = {
        "stdin": subprocess.DEVNULL,
        "stdout": subprocess.DEVNULL,
        "stderr": subprocess.DEVNULL,
    }
    if sys.platform != "win32":
        subprocess.Popen(argv, start_new_session=True, **options)  # type: ignore[call-overload]
        return 0
    # CREATE_NO_WINDOW rather than DETACHED_PROCESS: children such as 7z inherit the
    # hidden console instead of each opening a visible one.
    flags = subprocess.CREATE_NO_WINDOW | subprocess.CREATE_NEW_PROCESS_GROUP
    try:
        subprocess.Popen(
            argv,
            creationflags=flags | subprocess.CREATE_BREAKAWAY_FROM_JOB,
            **options,  # type: ignore[call-overload]
        )
    except PermissionError:
        # The parent's job object does not allow breakaway.
        subprocess.Popen(argv, creationflags=flags, **options)  # type: ignore[call-overload]
    return 0


if __name__ == "__main__":
    utf8_stdio()
    raise SystemExit(main(sys.argv[1:]))
