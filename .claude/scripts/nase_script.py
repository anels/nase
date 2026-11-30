#!/usr/bin/env python3
"""Load a hyphenated sibling script, set up UTF-8 standard streams, and scan bytes for secrets.

Scripts such as `verify-bundle.py` cannot be imported by name, so consumers load them by
path. The loader raises the caller's own exception type, because each consumer reports
failure through its own error class and an unrelated one would escape its handler.
"""

from __future__ import annotations

import importlib.util
import io
import sys
from pathlib import Path
from typing import Any


def load_script(name: str, path: Path, error: type[Exception] = ImportError) -> Any:
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise error(f"cannot load helper: {path.name}")
    module = importlib.util.module_from_spec(spec)
    # Python before 3.14 reads `sys.modules[cls.__module__]` while building a dataclass, so
    # the module must be registered before its body runs.
    previous = sys.modules.get(name)
    sys.modules[name] = module
    try:
        spec.loader.exec_module(module)
    except BaseException:
        if previous is None:
            sys.modules.pop(name, None)
        else:
            sys.modules[name] = previous
        raise
    return module


def utf8_stdio() -> None:
    """Read and write the standard streams as UTF-8, whatever the locale says.

    Windows gives a redirected stream the ANSI code page, which cannot encode the arrows,
    box drawing, or non-Latin titles these scripts print, and which garbles the UTF-8
    text they are sent.
    """
    for stream in (sys.stdin, sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8", errors="replace")


def stream_secret_kind(scanner: Any, data: bytes) -> str | None:
    """Kind of the first secret in `data`, scanned in chunks like a file or blob.

    `scanner` is the loaded `verify-bundle.py`. This is the streamed read, which is not
    the same call as that script's own whole-buffer `secret_kind`: the two can disagree
    on a large buffer, so a caller must keep the one it already used.
    """
    hit = scanner.scan_stream_for_secret(io.BytesIO(data))
    return str(hit[0]) if hit else None
