#!/usr/bin/env python3
"""Append-only KB usage telemetry helper.

This script is intentionally small and non-fatal. Callers use it from hooks and
deterministic KB scripts, so logging failures should never block the original
workflow.
"""

from __future__ import annotations

import argparse
import contextlib
import hashlib
import json
import os
import pathlib
import sys
from datetime import datetime, timezone
from typing import Any

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

from nase_git import resolve_root
from nase_json import parse_jsonl_objects
from nase_script import utf8_stdio
from nase_time import parse_ts

ALLOWED_ACCESS = {"read", "resolve", "search-result", "section-read"}
ALLOWED_SOURCE = {
    "read-hook",
    "grep-hook",
    "bash-hook",
    "kb-domain-resolve",
    "kb-search",
    "kb-section",
}
KB_EXTENSIONS = {".md", ".sql"}
DEDUP_SECONDS = 60


def utc_now() -> datetime:
    return datetime.now(timezone.utc)


def format_ts(value: datetime) -> str:
    return value.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def session_id(explicit: str | None = None) -> str:
    return stable_session_id(explicit) or f"local-{os.getppid()}"


def stable_session_id(explicit: str | None = None) -> str | None:
    # CLAUDE_CODE_SESSION_ID is the variable Claude Code sets; the other two are
    # legacy names. Keep this order in step with nase_session_id in
    # .claude/lib/hook-common.sh.
    return (
        explicit
        or os.environ.get("CLAUDE_CODE_SESSION_ID")
        or os.environ.get("CLAUDE_SESSION_ID")
        or os.environ.get("CLAUDE_SESSIONID")
    )


def session_slug(session: str) -> str:
    return hashlib.sha256(session.encode("utf-8")).hexdigest()[:16]


def context_path(root: pathlib.Path, session: str) -> pathlib.Path:
    return root / "workspace" / "tmp" / f"kb-active-skill-{session_slug(session)}.json"


def fallback_context_path(root: pathlib.Path) -> pathlib.Path:
    return root / "workspace" / "tmp" / "kb-active-skill-current.json"


# A context older than this resolves to "unknown" rather than attributing a stale
# skill, so past the TTL the file is inert and only takes up space.
CONTEXT_TTL_SECONDS = 12 * 60 * 60


def reap_stale_contexts(root: pathlib.Path, now: datetime) -> int:
    """Delete per-session context files past the TTL. Returns how many were removed.

    Without this, `activate` is write-only: every session leaves a
    `kb-active-skill-{slug}.json` behind for good. A live workspace had accumulated
    149 of them, 70 already past the TTL. They never corrupted attribution -
    `read_context` ages them out - but nothing ever bounded the directory.

    Best-effort by construction: a failure here must never break the activation
    that triggered it, and a concurrent reaper deleting the same file is a no-op,
    not an error.
    """
    removed = 0
    keep = fallback_context_path(root).name
    try:
        entries = sorted((root / "workspace" / "tmp").glob("kb-active-skill-*.json"))
    except OSError:
        return 0
    for entry in entries:
        if entry.name == keep:
            continue
        try:
            payload = json.loads(entry.read_text(encoding="utf-8"))
            ts = parse_ts(str(payload.get("ts", ""))) if isinstance(payload, dict) else None
        except (OSError, ValueError):
            ts = None
        try:
            if ts is None or (now - ts).total_seconds() > CONTEXT_TTL_SECONDS:
                entry.unlink()
                removed += 1
        except FileNotFoundError:
            continue
        except OSError:
            continue
    return removed


def normalize_skill(skill: str | None) -> str:
    value = (skill or "").strip()
    if value.startswith("/nase:"):
        value = value[len("/nase:") :]
    elif value.startswith("nase:"):
        value = value[len("nase:") :]
    return value or "unknown"


def normalize_kb_file(root: pathlib.Path, file_path: str) -> str | None:
    if not file_path:
        return None

    raw = pathlib.Path(file_path).expanduser()
    full = raw if raw.is_absolute() else root / raw
    try:
        rel = full.resolve(strict=False).relative_to(root.resolve(strict=False))
    except ValueError:
        return None

    parts = rel.parts
    if len(parts) < 3 or parts[0] != "workspace" or parts[1] != "kb":
        return None

    rel_posix = rel.as_posix()
    if rel_posix == "workspace/kb/.domain-map.md" or rel_posix.startswith(
        "workspace/kb/.domain-map.d/"
    ):
        return None
    if pathlib.PurePosixPath(rel_posix).suffix.lower() not in KB_EXTENSIONS:
        return None
    return rel_posix


def activate(args: argparse.Namespace) -> int:
    root = resolve_root(args.root)
    session = session_id(args.session)
    payload = {
        "ts": format_ts(utc_now()),
        "skill": normalize_skill(args.skill),
        "source": args.source or "unknown",
        "session": session,
        # Whether this activation could be keyed to a real session. It decides who
        # may later read the shared fallback — see `active_skill`.
        "sessionless": stable_session_id(args.session) is None,
    }
    serialized = json.dumps(payload, separators=(",", ":")) + "\n"
    try:
        path = context_path(root, session)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(serialized, encoding="utf-8")
        # The fallback is written unconditionally, not only when this activation
        # lacked a stable session id. `kb-search.sh` and `kb-domain-resolve.sh`
        # run as plain subprocesses without a session id, so they resolve a
        # `local-{ppid}` session that no activation ever keyed. Writing the
        # fallback only in the no-stable-id case left them with nothing to fall
        # back to, which is why nearly every kb-search event logged as `unknown`.
        fallback_context_path(root).write_text(serialized, encoding="utf-8")
    except Exception:
        return 0
    # After the write, so a reaper failure can never cost us this activation.
    with contextlib.suppress(Exception):
        reap_stale_contexts(root, utc_now())
    return 0


def read_context(path: pathlib.Path, now: datetime) -> tuple[str, bool]:
    """Return the context's active skill and whether it was recorded session-less."""
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return "unknown", False

    ts = parse_ts(str(payload.get("ts", "")))
    if ts is None or (now - ts).total_seconds() > CONTEXT_TTL_SECONDS:
        return "unknown", False
    return normalize_skill(str(payload.get("skill", ""))), bool(
        payload.get("sessionless", True)
    )


def active_skill_from_path(path: pathlib.Path, now: datetime) -> str:
    return read_context(path, now)[0]


def active_skill(
    root: pathlib.Path, session: str, now: datetime, sessionless_caller: bool = False
) -> str:
    skill = active_skill_from_path(context_path(root, session), now)
    if skill != "unknown":
        return skill

    # The shared fallback is not a free-for-all: borrowing another session's active
    # skill would be a wrong attribution, not a missing one. It applies in exactly
    # two cases.
    #
    # 1. The activation itself had no session to key on, so the fallback is the
    #    only record of it and any reader may use it.
    # 2. The *caller* has no session id. `kb-search.sh` and `kb-domain-resolve.sh`
    #    run as plain subprocesses without a session id and resolve a
    #    `local-{ppid}` session that no activation ever keyed, so a session-keyed
    #    activation is unreachable for them by construction. This is the path that
    #    logged 385 of 429 `unknown` events in a 30-day sample.
    fallback, fallback_sessionless = read_context(fallback_context_path(root), now)
    if fallback_sessionless or sessionless_caller:
        return fallback
    return "unknown"


def recent_duplicate(jsonl: pathlib.Path, event: dict[str, Any], now: datetime) -> bool:
    try:
        lines = jsonl.read_text(encoding="utf-8").splitlines()[-200:]
    except Exception:
        return False

    recent, _ = parse_jsonl_objects(lines)
    for existing in reversed(recent):
        if not all(
            existing.get(k) == event.get(k)
            for k in ("skill", "file", "access", "source", "session", "chars", "section")
        ):
            continue
        ts = parse_ts(str(existing.get("ts", "")))
        if ts is None:
            continue
        delta = (now - ts).total_seconds()
        if 0 <= delta <= DEDUP_SECONDS:
            return True
    return False


def record(args: argparse.Namespace) -> int:
    if args.access not in ALLOWED_ACCESS or args.source not in ALLOWED_SOURCE:
        return 0

    root = resolve_root(args.root)
    normalized_files = []
    for raw in args.file:
        normalized = normalize_kb_file(root, raw)
        if normalized is not None and normalized not in normalized_files:
            normalized_files.append(normalized)
    if not normalized_files:
        return 0

    now = utc_now()
    session = session_id(args.session)
    sessionless = stable_session_id(args.session) is None
    skill = (
        normalize_skill(args.skill)
        if args.skill
        else active_skill(root, session, now, sessionless_caller=sessionless)
    )
    jsonl = root / "workspace" / "stats" / "kb-usage.jsonl"

    try:
        jsonl.parent.mkdir(parents=True, exist_ok=True)
        for normalized_file in normalized_files:
            event = {
                "ts": format_ts(now),
                "skill": skill,
                "file": normalized_file,
                "access": args.access,
                "source": args.source,
                "session": session,
            }
            if args.chars is not None and len(normalized_files) == 1:
                event["chars"] = args.chars
            if args.section and len(normalized_files) == 1:
                title = " ".join(args.section.split())[:200]
                if title:
                    event["section"] = title
            if recent_duplicate(jsonl, event, now):
                continue
            with jsonl.open("a", encoding="utf-8", newline="\n") as handle:
                handle.write(json.dumps(event, separators=(",", ":")) + "\n")
    except Exception:
        return 0
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Record KB usage telemetry")
    subparsers = parser.add_subparsers(dest="command", required=True)

    activate_parser = subparsers.add_parser(
        "activate", help="store active skill context for this session"
    )
    activate_parser.add_argument("--skill", required=True)
    activate_parser.add_argument("--source", default="unknown")
    activate_parser.add_argument("--session")
    activate_parser.add_argument("--root")
    activate_parser.set_defaults(func=activate)

    record_parser = subparsers.add_parser("record", help="append one KB usage event")
    record_parser.add_argument("--file", required=True, nargs="+")
    record_parser.add_argument(
        "--access", required=True, choices=sorted(ALLOWED_ACCESS)
    )
    record_parser.add_argument(
        "--source", required=True, choices=sorted(ALLOWED_SOURCE)
    )
    record_parser.add_argument(
        "--chars",
        type=int,
        help="size of the tool result, only recorded for a single file",
    )
    record_parser.add_argument(
        "--section",
        help="section title of the match or read, only recorded for a single file",
    )
    record_parser.add_argument("--skill")
    record_parser.add_argument("--session")
    record_parser.add_argument("--root")
    record_parser.set_defaults(func=record)
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return int(args.func(args))
    except Exception:
        return 0


if __name__ == "__main__":
    utf8_stdio()
    sys.exit(main())
