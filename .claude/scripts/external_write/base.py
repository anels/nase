from __future__ import annotations

from datetime import datetime
from pathlib import Path
from typing import Any

from nase_fs import atomic_write, sha256_bytes
from nase_json import canonical_bytes
from nase_time import parse_ts


class ActionError(Exception):
    """A caller supplied an unsafe or invalid action."""


def sha256(value: Any) -> str:
    return sha256_bytes(canonical_bytes(value, ensure_ascii=True))


def parse_timestamp(value: str) -> datetime:
    parsed = parse_ts(value)
    if parsed is None:
        raise ActionError("token created_at is invalid")
    return parsed


def write_json(path: Path, value: dict[str, Any]) -> None:
    atomic_write(
        path,
        canonical_bytes(value, ensure_ascii=True, trailing_newline=True),
        mode=0o600,
    )
