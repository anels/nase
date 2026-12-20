"""Path helpers shared by hook bodies.

Hooks run as scripts from `.claude/hooks/`, so this directory is on `sys.path`
and `from hook_paths import windows_msys_path` resolves without path games.
"""
from __future__ import annotations

import os
import shutil
import subprocess


def windows_msys_path(path: str) -> str:
    """Convert a POSIX-style path for a native subprocess on Git Bash/Windows.

    Under Git Bash, bash hands POSIX-style paths (/tmp/repo, /d/a/repo) to
    native programs through the MSYS mount table, but a subprocess spawned from
    Python does not, so `git -C /tmp/repo` would look in the wrong place and
    read no branch. cygpath is always available with Git for Windows.
    """
    if os.name != "nt" or not os.environ.get("MSYSTEM") or not path.startswith("/"):
        return path
    cygpath = shutil.which("cygpath")
    if not cygpath:
        return path
    proc = subprocess.run(
        [cygpath, "-w", "--", path],
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    )
    out = proc.stdout.decode("utf-8", "replace").strip() if proc.returncode == 0 else ""
    return out or path
