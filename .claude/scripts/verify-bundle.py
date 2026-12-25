#!/usr/bin/env python3
"""Build a tree-bound markdown bundle for the FSD verification gates."""

from __future__ import annotations

import argparse
import codecs
import contextlib
import hashlib
import json
import posixpath
import sys
import tempfile
import unicodedata
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))

import nase_git
from nase_fs import sha256_bytes
from nase_json import canonical_bytes
from nase_script import utf8_stdio
from nase_secrets import (
    ALLOWLIST_BUDGET_EXHAUSTED,
    ALLOWLIST_MAX_SKIPS,
    SCAN_CHUNK,
    credential_line_is_self_contained,
    parse_secret_scan_allowlist,
    scan_source_for_secret,
    scan_stream_for_secret,
    secret_kind,
    secret_match,
)

ITEM_LIMIT = 64 * 1024
CONTEXT_LIMIT = 256 * 1024
BUNDLE_LIMIT = 512 * 1024
JSON_INPUT_LIMIT = 512 * 1024
FULL_DIFF_BYTE_LIMIT = 128 * 1024

def git(
    repo: Path,
    *args: str,
    check: bool = True,
    env: dict[str, str] | None = None,
) -> bytes:
    try:
        result = nase_git.run(*args, repo=repo, env=env)
    except nase_git.GitTimeout as exc:
        raise SystemExit(str(exc)) from exc
    if check and result.returncode != 0:
        message = result.stderr.decode("utf-8", "replace").strip()
        raise SystemExit(message or f"git {' '.join(args)} failed")
    return result.stdout


def git_text(repo: Path, *args: str, **kwargs: Any) -> str:
    return git(repo, *args, **kwargs).decode("utf-8", "strict")


def safe_display_path(path: str) -> str:
    encoded = path.encode("utf-8", "surrogateescape")
    if secret_kind(encoded):
        return f"<redacted-path:{sha256_bytes(encoded)[:12]}>"
    return path


def redact_sensitive_lines(value: str) -> str:
    lines = []
    for line in value.splitlines():
        encoded = line.encode("utf-8", "surrogateescape")
        lines.append(
            f"<redacted-line:{sha256_bytes(encoded)[:12]}>" if secret_kind(encoded) else line
        )
    return "\n".join(lines)


def load_json(path: str | None, default: Any) -> Any:
    if not path:
        return default
    try:
        source = Path(path)
        if source.stat().st_size > JSON_INPUT_LIMIT:
            raise SystemExit(f"JSON input exceeds 512 KiB: {path}")
        return json.loads(source.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        raise SystemExit(f"invalid JSON file {path}: {exc}") from exc


def normalize_path(value: Any) -> str:
    if not isinstance(value, str):
        # ValueError, not TypeError: every rejection this function makes is a
        # ValueError and its one caller catches exactly that.
        raise ValueError("path must be a string")  # noqa: TRY004
    path = unicodedata.normalize("NFC", value).replace("\\", "/")
    if "\0" in path or path.startswith("/"):
        raise ValueError("path must be a relative UTF-8 repository path")
    while path.startswith("./"):
        path = path[2:]
    if not path or any(part == ".." for part in path.split("/")):
        raise ValueError("path must not be empty or traverse parents")
    path = posixpath.normpath(path)
    if path in ("", ".") or path.startswith("../"):
        raise ValueError("path must name a repository file")
    return path


def candidate_tree(repo: Path) -> tuple[str, str]:
    head_oid = git_text(repo, "rev-parse", "HEAD^{commit}").strip()
    with tempfile.TemporaryDirectory(prefix="fsd-index-") as temp_dir:
        index = str(Path(temp_dir) / "index")
        env = {"GIT_INDEX_FILE": index}
        git(repo, "read-tree", "HEAD", env=env)
        git(repo, "add", "-A", "--", ".", env=env)
        tree_oid = git_text(repo, "write-tree", env=env).strip()
    return head_oid, tree_oid


def changed_lines(repo: Path, base_oid: str, tree_oid: str) -> tuple[int, list[dict[str, Any]]]:
    total = 0
    per_file: list[dict[str, Any]] = []
    fields = git(
        repo, "diff", "--no-ext-diff", "--no-textconv", "--numstat", "-z", base_oid, tree_oid
    ).split(b"\0")
    index = 0
    while index < len(fields) - 1:
        header = fields[index]
        index += 1
        added, deleted, path_bytes = header.split(b"\t", 2)
        if path_bytes:
            source = destination = path_bytes.decode("utf-8", "strict")
        else:
            source = fields[index].decode("utf-8", "strict")
            destination = fields[index + 1].decode("utf-8", "strict")
            index += 2
        entries = (
            tree_entry(repo, base_oid, source),
            tree_entry(repo, tree_oid, destination),
        )
        binary = any(
            entry is not None
            and (
                entry["type"] != "blob"
                or project_blob(repo, entry, 0)["encoding"] != "utf-8"
            )
            for entry in entries
        )
        if binary:
            count = 0
        elif added == b"-" or deleted == b"-":
            # Git attributes can force `- -` numstat for renderable text. Blob byte limits,
            # not this display-only count, decide whether the full diff is safe to embed.
            count = 1
        else:
            count = int(added) + int(deleted)
        total += count
        per_file.append(
            {
                "binary": binary,
                "count": count,
                "display": destination if source == destination else f"{source} -> {destination}",
                "path": destination,
                "source_path": source,
            }
        )
    per_file.sort(key=lambda item: (item["count"], item["path"]), reverse=True)
    return total, per_file


def changed_paths(repo: Path, base_oid: str, tree_oid: str) -> list[str]:
    raw = git(repo, "diff", "--no-ext-diff", "--no-textconv", "--name-only", "-z", base_oid, tree_oid)
    return [item.decode("utf-8", "strict") for item in raw.split(b"\0") if item]


def tree_entry(repo: Path, tree_oid: str, path: str) -> dict[str, str] | None:
    raw = git(repo, "ls-tree", "-z", tree_oid, "--", f":(literal){path}")
    if not raw:
        return None
    header, actual_path = raw.split(b"\t", 1)
    mode, kind, oid = header.decode("ascii").split(" ")
    return {
        "mode": mode,
        "type": kind,
        "oid": oid,
        "path": actual_path.rstrip(b"\0").decode("utf-8", "strict"),
    }


def blob_size(repo: Path, entry: dict[str, str] | None) -> int:
    if not entry or entry["type"] != "blob":
        return 0
    raw = git(repo, "cat-file", "-s", entry["oid"], check=False).strip()
    return int(raw) if raw.isdigit() else 0


def path_metadata(
    repo: Path, base_oid: str, tree_oid: str, source_path: str, destination_path: str
) -> dict[str, Any]:
    result: dict[str, Any] = {"path": safe_display_path(destination_path)}
    for label, oid, path in (
        ("base", base_oid, source_path),
        ("candidate", tree_oid, destination_path),
    ):
        entry = tree_entry(repo, oid, path)
        result[label] = None if entry is None else {
            "mode": entry["mode"],
            "type": entry["type"],
            "oid": entry["oid"],
            "byte_count": blob_size(repo, entry),
        }
    return result






@contextlib.contextmanager
def blob_stream(repo: Path, oid: str) -> Any:
    """A fresh readable stream over one blob, re-openable per call.

    `scan_source_for_secret` reopens its source to resume past an acknowledged
    line, so a single `cat-file` process cannot serve it.
    """
    with nase_git.streaming("cat-file", "blob", oid, repo=repo) as process:
        assert process.stdout is not None
        yield process.stdout


def scan_blob_for_secret(repo: Path, oid: str) -> tuple[str, int] | None:
    with blob_stream(repo, oid) as stream:
        return scan_stream_for_secret(stream)


def load_secret_scan_allowlist(path: str | None) -> set[tuple[str, str]]:
    """Read `<sha256>  <path>` acknowledgements, or an empty set when unasked.

    A missing or malformed file is fatal, because an allowlist the caller named
    and the scan then ignored would report clean over lines nobody reviewed.
    """
    if not path:
        return set()
    try:
        text = Path(path).read_text(encoding="utf-8")
    except OSError as exc:
        raise SystemExit(f"--secret-scan-allowlist could not be read: {exc}") from exc
    entries, error = parse_secret_scan_allowlist(text)
    if error is not None:
        raise SystemExit(f"--secret-scan-allowlist is unusable: {error}")
    return entries


def secret_preflight(
    repo: Path,
    tree_oid: str,
    paths: list[str],
    task: str,
    inventory: Any,
    evidence: Any,
    allowlist: set[tuple[str, str]],
) -> None:
    for label, data in (
        ("task", task.encode("utf-8")),
        ("inventory", canonical_bytes(inventory)),
        ("evidence", canonical_bytes(evidence)),
    ):
        kind = secret_kind(data)
        if kind:
            raise SystemExit(f"possible {kind} secret in {label}; bundle was not written")
    for path in paths:
        entry = tree_entry(repo, tree_oid, path)
        if not entry or entry["type"] != "blob":
            continue
        oid = entry["oid"]
        hit = scan_source_for_secret(lambda oid=oid: blob_stream(repo, oid), path, allowlist)
        if hit is ALLOWLIST_BUDGET_EXHAUSTED:
            raise SystemExit(
                f"CANDIDATE:{safe_display_path(path)} acknowledges more than {ALLOWLIST_MAX_SKIPS} "
                "credential-shaped lines; bundle was not written"
            )
        if hit:
            kind, line_number = hit
            raise SystemExit(
                f"possible {kind} secret in CANDIDATE:{safe_display_path(path)} at line {line_number}; bundle was not written"
            )


def redact_acknowledged_lines(content: str, path: str, allowlist: set[tuple[str, str]]) -> str:
    """Replace each credential-shaped line that the allowlist acknowledges for `path`.

    The marker matches `redact_sensitive_lines`, so the reviewer still sees where the line sits
    and the assembled-bundle scan has nothing left to trip on. An unacknowledged line is kept,
    which leaves it for the preflight to reject.
    """
    lines = content.split("\n")
    acknowledged = 0
    for index, line in enumerate(lines):
        encoded = line.rstrip("\r").encode("utf-8", "surrogateescape")
        if not secret_kind(encoded):
            continue
        digest = hashlib.sha256(encoded).hexdigest()
        if (digest, path) not in allowlist:
            continue
        acknowledged += 1
        if acknowledged > ALLOWLIST_MAX_SKIPS:
            raise SystemExit(
                f"context {safe_display_path(path)} acknowledges more than {ALLOWLIST_MAX_SKIPS} "
                "credential-shaped lines; bundle was not written"
            )
        lines[index] = f"<redacted-line:{digest[:12]}>"
    return "\n".join(lines)


def context_secret_preflight(
    contexts: list[dict[str, Any]], allowlist: set[tuple[str, str]]
) -> None:
    for item in contexts:
        content = item.get("content")
        if content is None:
            continue
        content = redact_acknowledged_lines(content, item["path"], allowlist)
        item["content"] = content
        kind = secret_kind(content.encode("utf-8"))
        if kind:
            raise SystemExit(
                f"possible {kind} secret in {item['tree']}:{item['path']}; bundle was not written"
            )


def validate_evidence(value: Any, tree_oid: str, supplied: bool) -> dict[str, Any]:
    if not supplied:
        return {"candidate_tree_oid": tree_oid, "commands": []}
    if not isinstance(value, dict) or set(value) != {"candidate_tree_oid", "commands"}:
        raise SystemExit("evidence must contain exactly candidate_tree_oid and commands")
    if value["candidate_tree_oid"] != tree_oid:
        raise SystemExit("evidence candidate_tree_oid does not match the bundled candidate tree")
    commands = value["commands"]
    if not isinstance(commands, list) or not commands:
        raise SystemExit("evidence commands must be a non-empty array")
    for index, command in enumerate(commands):
        if not isinstance(command, dict) or set(command) != {"command", "exit_code", "summary"}:
            raise SystemExit(f"evidence commands[{index}] has invalid keys")
        if not isinstance(command["command"], str) or not command["command"].strip():
            raise SystemExit(f"evidence commands[{index}].command must be non-empty")
        if type(command["exit_code"]) is not int:
            raise SystemExit(f"evidence commands[{index}].exit_code must be an integer")
        if command["exit_code"] != 0:
            raise SystemExit(f"evidence commands[{index}].exit_code must be zero")
        if not isinstance(command["summary"], str) or not command["summary"].strip():
            raise SystemExit(f"evidence commands[{index}].summary must be non-empty")
    try:
        canonical_bytes(value)
    except UnicodeEncodeError as exc:
        raise SystemExit("evidence must be valid UTF-8") from exc
    return value


def project_payload(data: bytes, limit: int = ITEM_LIMIT) -> dict[str, Any]:
    result: dict[str, Any] = {"byte_count": len(data), "sha256": sha256_bytes(data)}
    try:
        text = data.decode("utf-8", "strict")
    except UnicodeDecodeError:
        result.update({"encoding": "binary", "truncated": True, "content": None})
        return result
    result["encoding"] = "utf-8"
    if limit <= 0:
        result.update({"truncated": bool(data), "content": None})
    elif len(data) <= limit:
        result.update({"truncated": False, "content": text})
    else:
        marker = "\n... truncated ...\n"
        available = max(0, limit - len(marker.encode("utf-8")))
        head_bytes = available // 2
        tail_bytes = available - head_bytes
        head = data[:head_bytes].decode("utf-8", "ignore")
        tail = data[-tail_bytes:].decode("utf-8", "ignore") if tail_bytes else ""
        result.update({"truncated": True, "content": f"{head}{marker}{tail}"})
    return result


def project_blob(
    repo: Path, entry: dict[str, str], limit: int = ITEM_LIMIT
) -> dict[str, Any]:
    """Project a Git blob without buffering untrusted blob contents in memory."""
    byte_count = blob_size(repo, entry)
    marker = b"\n... truncated ...\n"
    available = max(0, limit - len(marker)) if limit >= len(marker) else 0
    head_limit = available // 2
    tail_limit = available - head_limit
    keep_full = limit > 0 and byte_count <= limit
    full = bytearray()
    head = bytearray()
    tail = bytearray()
    digest = hashlib.sha256()
    decoder = codecs.getincrementaldecoder("utf-8")("strict")
    utf8 = True
    actual_count = 0
    # This loop drains stdout to EOF before it ever reads stderr, which is the shape
    # `nase_git.streaming` documents as deadlocking on a stderr pipe.
    with tempfile.TemporaryFile() as stderr_sink:
        with nase_git.streaming(
            "cat-file", "blob", entry["oid"], repo=repo, stderr=stderr_sink
        ) as process:
            assert process.stdout is not None
            while chunk := process.stdout.read(SCAN_CHUNK):
                actual_count += len(chunk)
                digest.update(chunk)
                if b"\0" in chunk:
                    utf8 = False
                if utf8:
                    try:
                        decoder.decode(chunk, final=False)
                    except UnicodeDecodeError:
                        utf8 = False
                if keep_full:
                    full.extend(chunk)
                else:
                    if len(head) < head_limit:
                        head.extend(chunk[: head_limit - len(head)])
                    if tail_limit:
                        tail.extend(chunk)
                        del tail[:-tail_limit]
            returncode = process.wait(timeout=nase_git.GIT_TIMEOUT_SECONDS)
        stderr_sink.seek(0)
        stderr = stderr_sink.read()
    if returncode or actual_count != byte_count:
        message = stderr.decode("utf-8", "replace").strip()
        raise SystemExit(message or f"failed to read Git blob {entry['oid']}")
    if utf8:
        try:
            decoder.decode(b"", final=True)
        except UnicodeDecodeError:
            utf8 = False
    result: dict[str, Any] = {
        "byte_count": byte_count,
        "sha256": digest.hexdigest(),
        "encoding": "utf-8" if utf8 else "binary",
    }
    if not utf8:
        result.update({"truncated": True, "content": None})
    elif keep_full:
        result.update({"truncated": False, "content": bytes(full).decode("utf-8")})
    elif limit < len(marker):
        result.update({"truncated": bool(byte_count), "content": None})
    else:
        result.update(
            {
                "truncated": byte_count > limit,
                "content": (bytes(head) + marker + bytes(tail)).decode("utf-8", "ignore"),
            }
        )
    return result


def collect_changed_path_gaps(
    repo: Path, tree_oid: str, paths: list[str]
) -> list[dict[str, str]]:
    gaps: list[dict[str, str]] = []
    for path in paths:
        entry = tree_entry(repo, tree_oid, path)
        if secret_kind(path.encode("utf-8", "surrogateescape")):
            gaps.append(
                {
                    "path": safe_display_path(path),
                    "reason": "credential_like_path_redacted",
                    "tree": "CANDIDATE" if entry else "BASE",
                }
            )
        if entry is None:
            continue
        if entry["mode"] == "120000":
            gaps.append({"path": safe_display_path(path), "reason": "symlink", "tree": "CANDIDATE"})
        elif entry["mode"] == "160000":
            status = git_text(repo, "status", "--porcelain", "--ignore-submodules=none", "--", path)
            reason = "dirty_submodule" if status.strip() else "gitlink"
            gaps.append({"path": safe_display_path(path), "reason": reason, "tree": "CANDIDATE"})
        elif git(repo, "cat-file", "-t", entry["oid"], check=False).strip() != b"blob":
            gaps.append({"path": safe_display_path(path), "reason": "missing_blob", "tree": "CANDIDATE"})
    return gaps


def dirty_submodule_gaps(repo: Path, tree_oid: str) -> list[dict[str, str]]:
    gaps: list[dict[str, str]] = []
    for line in git_text(repo, "submodule", "status", "--recursive", check=False).splitlines():
        parts = line.lstrip("-+U ").split()
        if len(parts) < 2:
            continue
        path = parts[1]
        entry = tree_entry(repo, tree_oid, path)
        status = git_text(repo, "status", "--porcelain", "--ignore-submodules=none", "--", path)
        if entry and entry["mode"] == "160000" and status.strip():
            gaps.append(
                {"path": safe_display_path(path), "reason": "dirty_submodule", "tree": "CANDIDATE"}
            )
    return gaps


def blob_has_secret(repo: Path, tree_oid: str, path: str) -> bool:
    entry = tree_entry(repo, tree_oid, path)
    return bool(
        entry and entry["type"] == "blob" and scan_blob_for_secret(repo, entry["oid"])
    )


def acknowledged_line_count(
    content: str, path: str, allowlist: set[tuple[str, str]]
) -> int | None:
    """Count the credential-shaped lines of a blob, or `None` unless every one may be redacted.

    Each line is judged on its own, so no acknowledgement answers for another line, and a
    line whose value runs onto the next lines does not qualify. The whole blob is then
    rescanned with the acknowledged lines blanked, which catches a hit that shows only
    across the remaining lines.
    """
    lines = content.split("\n")
    acknowledged = 0
    for index, line in enumerate(lines):
        encoded = line.rstrip("\r").encode("utf-8")
        if not secret_kind(encoded):
            continue
        if (sha256_bytes(encoded), path) not in allowlist:
            return None
        if not credential_line_is_self_contained(encoded):
            return None
        lines[index] = ""
        acknowledged += 1
    if acknowledged > ALLOWLIST_MAX_SKIPS:
        return None
    if secret_kind("\n".join(lines).encode("utf-8")):
        return None
    return acknowledged


def acknowledged_blob(
    repo: Path, entry: dict[str, str] | None, path: str, allowlist: set[tuple[str, str]]
) -> dict[str, Any] | None:
    """Project a regular UTF-8 blob whose credential-shaped lines may all be redacted."""
    if entry is None or entry["mode"] not in ("100644", "100755"):
        return None
    projection = project_blob(repo, entry)
    if projection["encoding"] != "utf-8" or projection["truncated"]:
        return None
    count = acknowledged_line_count(projection["content"], path, allowlist)
    if count is None:
        return None
    return {**projection, "acknowledged_line_count": count}


def acknowledged_removal(
    repo: Path,
    base_oid: str,
    tree_oid: str,
    path: str,
    allowlist: set[tuple[str, str]],
) -> dict[str, Any] | None:
    """Describe a deleted file whose every credential-shaped base line is acknowledged.

    `None` leaves the path to the ordinary omitted-diff handling.
    """
    if secret_kind(path.encode("utf-8", "surrogateescape")):
        return None
    if tree_entry(repo, tree_oid, path) is not None:
        return None
    entry = tree_entry(repo, base_oid, path)
    blob = acknowledged_blob(repo, entry, path, allowlist)
    if entry is None or not blob or not blob["acknowledged_line_count"]:
        return None
    return {
        "path": path,
        "base_mode": entry["mode"],
        "base_blob_oid": entry["oid"],
        "byte_count": blob["byte_count"],
        "acknowledged_line_count": blob["acknowledged_line_count"],
    }


def acknowledged_diff(
    repo: Path,
    base_oid: str,
    tree_oid: str,
    source_path: str,
    destination_path: str,
    allowlist: set[tuple[str, str]],
    diff: bytes,
) -> str | None:
    """Rewrite one path's diff with each acknowledged line replaced by a redaction marker.

    `None` keeps the diff omitted. Both sides must pass the blob check, which catches a hit
    spread over lines that each pass alone, and the rewritten text must scan clean.
    """
    paths = (source_path, destination_path)
    if any(secret_kind(path.encode("utf-8", "surrogateescape")) for path in paths):
        return None
    acknowledged = 0
    for oid, path in zip((base_oid, tree_oid), paths, strict=True):
        entry = tree_entry(repo, oid, path)
        if entry is None:
            continue
        blob = acknowledged_blob(repo, entry, path, allowlist)
        if blob is None:
            return None
        acknowledged += blob["acknowledged_line_count"]
    if not acknowledged:
        return None
    try:
        diff_text = diff.decode("utf-8", "strict")
    except UnicodeDecodeError:
        return None
    text = redact_acknowledged_diff_lines(diff_text, source_path, destination_path, allowlist)
    return None if text is None or secret_kind(text.encode("utf-8")) else text


def redact_acknowledged_diff_lines(
    diff_text: str, source_path: str, destination_path: str, allowlist: set[tuple[str, str]]
) -> str | None:
    """Replace each credential-shaped hunk line acknowledged for its side; `None` on any other hit.

    A removed line belongs to the source path, an added line to the destination, and an
    unchanged line to either. A hit in a header line is never redacted.
    """
    owners = {"-": (source_path,), "+": (destination_path,), " ": (source_path, destination_path)}
    rewritten: list[str] = []
    in_hunk = False
    for line in diff_text.split("\n"):
        if line.startswith("diff --git "):
            in_hunk = False
        elif line.startswith("@@"):
            in_hunk = True
        elif in_hunk and line[:1] in owners:
            payload = line[1:].rstrip("\r").encode("utf-8")
            if not secret_kind(payload):
                rewritten.append(line)
                continue
            digest = sha256_bytes(payload)
            if not any((digest, path) in allowlist for path in owners[line[0]]):
                return None
            rewritten.append(f"{line[0]}<redacted-line:{digest[:12]}>")
            continue
        if secret_kind(line.encode("utf-8")):
            return None
        rewritten.append(line)
    return "\n".join(rewritten)


def acknowledged_removals(
    repo: Path, base_oid: str, tree_oid: str, allowlist: set[tuple[str, str]]
) -> tuple[dict[str, dict[str, Any]], list[str]]:
    """Split the changed paths into acknowledged removals and everything else.

    Rename detection is forced on, so the source of a rename is never read as a deletion.
    """
    removals: dict[str, dict[str, Any]] = {}
    others: list[str] = []
    if not allowlist:
        return removals, others
    fields = git(
        repo,
        "diff",
        "--no-ext-diff",
        "--no-textconv",
        "--name-status",
        "-z",
        "--find-renames",
        base_oid,
        tree_oid,
    ).split(b"\0")
    index = 0
    while index < len(fields) - 1:
        status = fields[index].decode("ascii")
        width = 2 if status.startswith(("R", "C")) else 1
        names = [item.decode("utf-8", "strict") for item in fields[index + 1 : index + 1 + width]]
        index += 1 + width
        record = (
            acknowledged_removal(repo, base_oid, tree_oid, names[0], allowlist)
            if status == "D"
            else None
        )
        if record:
            removals[names[0]] = record
        else:
            others.extend(names)
    return removals, others


def diff_omission_gaps(
    repo: Path, base_oid: str, tree_oid: str, paths: list[str]
) -> list[dict[str, str]]:
    """Declare an omitted diff on whichever side carries the credential-like bytes.

    The scan ignores the `--secret-scan-allowlist`. A path whose acknowledged lines can be
    redacted never reaches this: `acknowledged_removals` and `acknowledged_diff` decide
    that first, so every path here is one whose diff the reviewer cannot see. When no
    blob explains the omission, every path is declared on the candidate side rather than
    leaving a diff-less bundle with no gap.
    """
    gaps: list[dict[str, str]] = []
    for path in paths:
        for tree, oid in (("BASE", base_oid), ("CANDIDATE", tree_oid)):
            if blob_has_secret(repo, oid, path):
                gaps.append(
                    {
                        "path": safe_display_path(path),
                        "reason": "credential_like_diff_omitted",
                        "tree": tree,
                    }
                )
    if not gaps:
        gaps = [
            {
                "path": safe_display_path(path),
                "reason": "credential_like_diff_omitted",
                "tree": "CANDIDATE",
            }
            for path in paths
        ]
    return gaps


def unique_gaps(items: list[dict[str, str]]) -> list[dict[str, str]]:
    result: list[dict[str, str]] = []
    seen: set[tuple[str, str, str]] = set()
    for item in items:
        key = (item["tree"], item["path"], item["reason"])
        if key not in seen:
            seen.add(key)
            result.append(item)
    return result


def load_context_requests(
    path: str | None,
) -> tuple[list[dict[str, Any]], str | None, str | None, str | None]:
    if not path:
        return [], None, None, None
    document = load_json(path, {})
    if not isinstance(document, dict):
        raise SystemExit("context request file must be a reducer result object")
    for key in ("candidate_tree_oid", "base_oid", "contract_inventory_sha256", "context_requests"):
        if key not in document:
            raise SystemExit(f"context request file is missing {key}")
    bound_tree = document["candidate_tree_oid"]
    bound_base = document["base_oid"]
    inventory_sha = document["contract_inventory_sha256"]
    value = document["context_requests"]
    if not isinstance(value, list):
        raise SystemExit("context_requests must be a list")
    for name, oid in (("candidate_tree_oid", bound_tree), ("base_oid", bound_base)):
        if (
            not isinstance(oid, str)
            or len(oid) not in (40, 64)
            or any(character not in "0123456789abcdef" for character in oid)
        ):
            raise SystemExit(f"context request {name} is invalid")
    if (
        not isinstance(inventory_sha, str)
        or len(inventory_sha) != 64
        or any(character not in "0123456789abcdef" for character in inventory_sha)
    ):
        raise SystemExit("context request contract_inventory_sha256 is invalid")
    return value, bound_tree, bound_base, inventory_sha


def resolve_contexts(
    repo: Path,
    base_oid: str,
    tree_oid: str,
    requests: list[dict[str, Any]],
) -> list[dict[str, Any]]:
    contexts: list[dict[str, Any]] = []
    seen: set[tuple[str, str]] = set()
    embedded = 0
    for request in requests:
        try:
            selector = request["tree"]
            path = normalize_path(request["path"])
        except (KeyError, ValueError) as exc:
            raise SystemExit(f"invalid context request: {exc}") from exc
        if selector not in ("BASE", "CANDIDATE"):
            raise SystemExit("context tree must be BASE or CANDIDATE")
        key = (selector, path)
        if key in seen:
            continue
        seen.add(key)
        bound_oid = base_oid if selector == "BASE" else tree_oid
        entry = tree_entry(repo, bound_oid, path)
        item: dict[str, Any] = {"tree": selector, "tree_oid": bound_oid, "path": path}
        if entry is None:
            item["evidence_gap"] = "missing_path"
        elif entry["mode"] == "120000":
            item.update(entry, evidence_gap="symlink")
        elif entry["mode"] == "160000":
            item.update(entry, evidence_gap="gitlink")
        elif entry["type"] != "blob":
            item.update(entry, evidence_gap="special_file")
        else:
            object_type = git(repo, "cat-file", "-t", entry["oid"], check=False).strip()
            if object_type != b"blob":
                item.update(entry, evidence_gap="missing_blob")
            else:
                remaining = max(0, CONTEXT_LIMIT - embedded)
                projection = project_blob(repo, entry, min(ITEM_LIMIT, remaining))
                content = projection.get("content")
                if content is not None:
                    embedded += len(content.encode("utf-8"))
                item.update(entry, **projection)
                if projection["encoding"] == "binary":
                    item["evidence_gap"] = "non_utf8_blob"
                elif remaining == 0 or (content is None and projection["byte_count"]):
                    item["evidence_gap"] = "context_total_limit"
        contexts.append(item)
    return contexts


DIFF_TRUNCATED_MARK = "\n... diff truncated at 64 KiB ...\n"
# Changed files of these types carry no reviewable text, so omitting them is not a gap.
ASSET_SUFFIXES = frozenset(
    [".avif", ".bmp", ".eot", ".gif", ".ico", ".jpeg", ".jpg", ".mov", ".mp3", ".mp4", ".ogg", ".otf", ".pdf", ".png", ".tif", ".tiff", ".ttf", ".wav", ".webm", ".webp", ".woff", ".woff2"]
)


def unreadable_diff_gaps(
    repo: Path, tree_oid: str, items: list[dict[str, Any]]
) -> list[dict[str, str]]:
    """Declare changed text the reviewer cannot see because it is not UTF-8."""
    gaps: list[dict[str, str]] = []
    for item in items:
        path = item["path"]
        if Path(path).suffix.lower() in ASSET_SUFFIXES:
            continue
        entry = tree_entry(repo, tree_oid, path)
        if entry is not None and entry["type"] != "blob":
            continue
        gaps.append(
            {
                "path": safe_display_path(path),
                "reason": "non_utf8_diff_omitted",
                "tree": "CANDIDATE" if entry else "BASE",
            }
        )
    return gaps


def limited_diff(
    repo: Path,
    base_oid: str,
    tree_oid: str,
    source_path: str,
    destination_path: str,
    excluded: tuple[str, ...] = (),
    allowlist: set[tuple[str, str]] | None = None,
) -> tuple[str, bool]:
    pathspecs = [f":(literal){source_path}"]
    if destination_path != source_path:
        pathspecs.append(f":(literal){destination_path}")
    # A literal pathspec also matches everything under a directory of that name, so the
    # acknowledged removals have to be excluded here as well.
    pathspecs.extend(excluded)
    # Same reason as `project_blob`: stderr must not be a pipe when stdout is read first.
    # `wait` cannot block on a full stdout pipe here either - a read that did not hit the
    # limit means git already finished writing, and one that did kills the process first.
    with tempfile.TemporaryFile() as stderr_sink:
        with nase_git.streaming(
            "diff",
            "--no-ext-diff",
            "--no-textconv",
            "--text",
            "--find-renames",
            base_oid,
            tree_oid,
            "--",
            *pathspecs,
            repo=repo,
            stderr=stderr_sink,
        ) as process:
            assert process.stdout is not None
            data = process.stdout.read(ITEM_LIMIT + 1)
            truncated = len(data) > ITEM_LIMIT
            if truncated:
                process.kill()
                data = data[:ITEM_LIMIT]
            returncode = process.wait(timeout=nase_git.GIT_TIMEOUT_SECONDS)
        stderr_sink.seek(0)
        stderr = stderr_sink.read()
    if not truncated and returncode:
        raise SystemExit(stderr.decode("utf-8", "replace").strip() or "git diff failed")
    hit = secret_kind(data) is not None
    if not hit and allowlist and not truncated:
        # A hit split across lines can pass the diff scan; only the blobs show it.
        hit = any(
            blob_has_secret(repo, oid, path)
            for oid, path in ((base_oid, source_path), (tree_oid, destination_path))
        )
    if hit:
        redacted = None
        if allowlist and not truncated:
            redacted = acknowledged_diff(
                repo, base_oid, tree_oid, source_path, destination_path, allowlist, data
            )
        if redacted is None:
            return "(diff omitted because it contains credential-like bytes)", True
        return redacted, False
    try:
        if truncated:
            # The cut can land inside a multibyte character; hold back the
            # incomplete tail instead of treating the whole diff as non-UTF-8.
            text = codecs.getincrementaldecoder("utf-8")("strict").decode(data, final=False)
        else:
            text = data.decode("utf-8", "strict")
    except UnicodeDecodeError:
        return "(non-UTF-8 diff omitted)", False
    return text + (DIFF_TRUNCATED_MARK if truncated else ""), False


def fenced(label: str, content: str, language: str = "") -> str:
    return f"### {label}\n\n```{language}\n{content.rstrip()}\n```\n"


def build_artifact(args: argparse.Namespace) -> tuple[dict[str, Any], dict[str, Any]]:
    repo = Path(args.repo).resolve()
    # From a subdirectory `ls-tree` paths are cwd-relative while `diff --name-only` paths are
    # root-relative, so no changed file resolves and the secret preflight passes vacuously.
    toplevel = Path(git_text(repo, "rev-parse", "--show-toplevel").strip()).resolve()
    if toplevel != repo:
        raise SystemExit(
            f"--repo must be the repository root {toplevel}, not the subdirectory {repo}"
        )
    if args.base_tree is None:
        base_type, base_rev = "commit", f"{args.base}^{{commit}}"
    else:
        if git(repo, "cat-file", "-t", args.base_tree, check=False).strip() != b"tree":
            raise SystemExit("--base-tree must name a tree in the repository")
        base_type, base_rev = "tree", args.base_tree
    current_base_oid = git_text(repo, "rev-parse", base_rev).strip()
    head_oid, current_tree_oid = candidate_tree(repo)
    inventory = load_json(args.inventory_file, [])
    raw_evidence = load_json(args.evidence_file, {})
    requests, bound_tree_oid, bound_base_oid, bound_inventory_sha = load_context_requests(
        args.context_request_file
    )
    inventory_sha = sha256_bytes(canonical_bytes(inventory))
    if bound_inventory_sha is not None and bound_inventory_sha != inventory_sha:
        raise SystemExit("context request inventory does not match --inventory-file")
    tree_oid = bound_tree_oid or current_tree_oid
    base_oid = bound_base_oid or current_base_oid
    if git(repo, "cat-file", "-t", tree_oid, check=False).strip() != b"tree":
        raise SystemExit("bound candidate tree is not available in the repository")
    if git(repo, "cat-file", "-t", base_oid, check=False).strip() != base_type.encode():
        raise SystemExit(f"bound base {base_type} is not available in the repository")
    if args.base_tree is not None and tree_oid == base_oid:
        raise SystemExit("the repair changed nothing")
    paths = changed_paths(repo, base_oid, tree_oid)
    evidence = validate_evidence(raw_evidence, tree_oid, args.evidence_file is not None)
    task = args.task or ""
    try:
        task_bytes = task.encode("utf-8", "strict")
    except UnicodeEncodeError as exc:
        raise SystemExit("task must be valid UTF-8") from exc
    if len(task_bytes) > ITEM_LIMIT:
        raise SystemExit("task exceeds the 64 KiB bundle item limit")
    allowlist = load_secret_scan_allowlist(args.secret_scan_allowlist)
    secret_preflight(repo, tree_oid, paths, task, inventory, evidence, allowlist)
    contexts = resolve_contexts(
        repo,
        base_oid,
        tree_oid,
        requests,
    )
    context_secret_preflight(contexts, allowlist)
    evidence_projection = project_payload(canonical_bytes(evidence))
    # Computed here rather than in build_bundle so --candidate-tree-only reports it too:
    # the diff-size gate in fsd-implementation-loop.md reads this number before a bundle
    # exists, and a hand-rolled `git diff --stat` + `ls-files --others` sum is a different
    # measurement (base vs worktree, untracked uncounted) than base_oid vs candidate tree.
    total_lines_changed, per_file_lines = changed_lines(repo, base_oid, tree_oid)
    metadata = {
        "schema_version": 1,
        "base_oid": base_oid,
        "current_base_oid": current_base_oid,
        "head_oid": head_oid,
        "candidate_tree_oid": tree_oid,
        "contract_inventory_sha256": inventory_sha,
        "current_candidate_tree_oid": current_tree_oid,
        "changed_path_count": len(paths),
        "total_lines_changed": total_lines_changed,
        "changed_paths_sha256": sha256_bytes(canonical_bytes(paths)),
        "evidence_candidate_tree_oid": evidence["candidate_tree_oid"],
        "evidence": {key: value for key, value in evidence_projection.items() if key != "content"},
        "context_blob_metadata": [
            {key: value for key, value in item.items() if key != "content"} for item in contexts
        ],
        "evidence_gaps": unique_gaps(
            collect_changed_path_gaps(repo, tree_oid, paths)
            + dirty_submodule_gaps(repo, tree_oid)
        ),
        "binary_path_metadata": [],
    }
    return metadata, {
        "repo": repo,
        "base_oid": base_oid,
        "tree_oid": tree_oid,
        "paths": paths,
        "evidence": evidence_projection,
        "contexts": contexts,
        "per_file_lines": per_file_lines,
        "allowlist": allowlist,
    }


def build_bundle(args: argparse.Namespace, metadata: dict[str, Any], data: dict[str, Any]) -> str:
    repo = data["repo"]
    base_oid = data["base_oid"]
    tree_oid = data["tree_oid"]
    total = metadata["total_lines_changed"]
    per_file = data["per_file_lines"]
    binary_files = [item for item in per_file if item["binary"]]
    metadata["binary_path_metadata"] = [
        path_metadata(repo, base_oid, tree_oid, item["source_path"], item["path"])
        for item in binary_files
    ]
    metadata["evidence_gaps"].extend(unreadable_diff_gaps(repo, tree_oid, binary_files))
    stat = redact_sensitive_lines(
        git_text(repo, "diff", "--no-ext-diff", "--no-textconv", "--stat", base_oid, tree_oid)
    )
    name_status = redact_sensitive_lines(
        git_text(
            repo,
            "diff",
            "--no-ext-diff",
            "--no-textconv",
            "--name-status",
            "--find-renames",
            base_oid,
            tree_oid,
        )
    )
    untracked = redact_sensitive_lines(git_text(repo, "ls-files", "--others", "--exclude-standard"))
    lines = [
        f"<!-- fsd-artifact: {canonical_bytes(metadata).decode('utf-8')} -->",
        "# Verification Bundle",
        "",
        f"Repo: `{repo}`",
        f"Base OID: `{base_oid}`",
        f"Candidate tree OID: `{tree_oid}`",
        f"Contract inventory SHA-256: `{metadata['contract_inventory_sha256']}`",
        f"Changed lines: {total}",
        "",
        "## Task Spec",
        "",
        args.task.strip() or "(no task spec provided)",
        "",
        "## Deterministic Verification Evidence",
        "",
        "```json",
        json.dumps(data["evidence"], ensure_ascii=False, sort_keys=True, indent=2),
        "```",
        "",
        "## Bound Context Blobs",
        "",
        "```json",
        json.dumps(data["contexts"], ensure_ascii=False, sort_keys=True, indent=2),
        "```",
        "",
        "## Evidence Gaps",
        "",
        "```json",
        json.dumps(metadata["evidence_gaps"], ensure_ascii=False, sort_keys=True, indent=2),
        "```",
        "",
        "## Binary Path Metadata",
        "",
        "```json",
        json.dumps(metadata["binary_path_metadata"], ensure_ascii=False, sort_keys=True, indent=2),
        "```",
        "",
        "## Diff Stat",
        "",
        "```",
        stat.rstrip(),
        "```",
        "",
        "## Name Status",
        "",
        "```",
        name_status.rstrip(),
        "```",
        "",
        "## Untracked Files",
        "",
        "```",
        untracked.rstrip() or "(none)",
        "```",
        "",
    ]
    changed_blob_bytes = sum(
        blob_size(repo, tree_entry(repo, tree_oid, path))
        + blob_size(repo, tree_entry(repo, base_oid, path))
        for path in data["paths"]
    )
    removals, other_paths = acknowledged_removals(repo, base_oid, tree_oid, data["allowlist"])
    excluded = tuple(f":(exclude,literal){path}" for path in removals)
    sample_candidates = [candidate for candidate in per_file if not candidate["binary"]]
    per_path = True
    if not binary_files and total <= args.max_full_diff_lines and changed_blob_bytes <= FULL_DIFF_BYTE_LIMIT:
        full_diff = git(
            repo,
            "diff",
            "--no-ext-diff",
            "--no-textconv",
            "--text",
            base_oid,
            tree_oid,
            *(["--", ".", *excluded] if excluded else []),
        )
        # A clean diff scan alone does not clear what is left after excluding the
        # removals; the blobs of every other changed path must be clean as well.
        unsafe_remainder = bool(removals) and any(
            blob_has_secret(repo, oid, path)
            for path in other_paths
            for oid in (base_oid, tree_oid)
        )
        if not (secret_kind(full_diff) or unsafe_remainder):
            per_path = False
            lines.extend(
                [
                    "## Full Diff",
                    "",
                    "```diff",
                    full_diff.decode("utf-8", "strict").rstrip(),
                    "```",
                    "",
                ]
            )
        elif not data["allowlist"] or len(sample_candidates) > args.max_files:
            # Per-path diffs can carry acknowledged lines as markers. Without an allowlist
            # there is nothing to redact, and past --max-files that layout would stop.
            per_path = False
            removals = {}
            metadata["evidence_gaps"].extend(
                diff_omission_gaps(repo, base_oid, tree_oid, data["paths"])
            )
            lines.extend(
                [
                    "## Full Diff Omitted",
                    "",
                    "Candidate diff omitted because it contains credential-like bytes. Candidate blobs were scanned separately.",
                    "",
                ]
            )
    if per_path:
        if len(sample_candidates) > args.max_files:
            raise SystemExit(
                f"large diff has {len(sample_candidates)} text paths; "
                f"--max-files {args.max_files} would omit review evidence"
            )
        lines.extend(
            [
                "## Large Diff Sample",
                "",
                "Per-path diffs: the full diff exceeds the inline threshold or holds acknowledged credential-shaped lines.",
                "",
            ]
        )
        for item in sample_candidates:
            if item["path"] in removals:
                projection, credential_omitted = "(removal diff withheld; see Acknowledged Removals)", False
            else:
                projection, credential_omitted = limited_diff(
                    repo,
                    base_oid,
                    tree_oid,
                    item["source_path"],
                    item["path"],
                    excluded,
                    data["allowlist"],
                )
                if projection.endswith(DIFF_TRUNCATED_MARK):
                    metadata["evidence_gaps"].append(
                        {
                            "path": safe_display_path(item["path"]),
                            "reason": "diff_truncated",
                            "tree": "CANDIDATE",
                        }
                    )
            if credential_omitted:
                omitted_paths = [item["source_path"]]
                if item["path"] != item["source_path"]:
                    omitted_paths.append(item["path"])
                metadata["evidence_gaps"].extend(
                    diff_omission_gaps(repo, base_oid, tree_oid, omitted_paths)
                )
            lines.append(fenced(safe_display_path(item["display"]), projection, "diff"))
    if removals:
        lines.extend(
            [
                "## Acknowledged Removals",
                "",
                "The candidate deletes these files. Every credential-shaped line in each base blob is "
                "acknowledged, so no removal diff is embedded and no evidence gap is declared. "
                "Request a path as BASE context to read it with those lines redacted.",
                "",
                "```json",
                json.dumps(list(removals.values()), ensure_ascii=False, sort_keys=True, indent=2),
                "```",
                "",
            ]
        )
    metadata["evidence_gaps"] = unique_gaps(metadata["evidence_gaps"])
    # The diff sections above can append gaps, so rewrite the already-emitted JSON payload
    # and the leading metadata comment. Offset 3 skips the heading, blank line, and fence.
    evidence_gap_index = lines.index("## Evidence Gaps") + 3
    lines[evidence_gap_index] = json.dumps(
        metadata["evidence_gaps"], ensure_ascii=False, sort_keys=True, indent=2
    )
    lines[0] = f"<!-- fsd-artifact: {canonical_bytes(metadata).decode('utf-8')} -->"
    bundle = "\n".join(lines)
    if len(bundle.encode("utf-8")) > BUNDLE_LIMIT:
        raise SystemExit("bundle exceeds the 512 KiB total limit")
    final_match = secret_match(bundle.encode("utf-8"))
    if final_match:
        raise SystemExit(
            f"possible {final_match[0]} secret in assembled bundle; bundle was not written"
        )
    return bundle


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", required=True)
    base = parser.add_mutually_exclusive_group(required=True)
    base.add_argument("--base")
    base.add_argument("--base-tree", metavar="OID")
    parser.add_argument("--task")
    parser.add_argument("--output")
    parser.add_argument("--inventory-file")
    parser.add_argument("--evidence-file")
    parser.add_argument("--context-request-file")
    parser.add_argument("--reviewer-identity-output")
    parser.add_argument("--candidate-tree-only", action="store_true")
    parser.add_argument(
        "--secret-scan-allowlist",
        help=(
            "path to a `<sha256>  <path>  # reason` file whose lines the candidate "
            "secret scan acknowledges (default: none, every hit blocks the bundle)"
        ),
    )
    parser.add_argument("--max-full-diff-lines", type=int, default=2000)
    parser.add_argument("--max-files", type=int, default=5)
    return parser


def main() -> int:
    args = build_parser().parse_args()
    metadata, data = build_artifact(args)
    if args.candidate_tree_only:
        print(canonical_bytes(metadata).decode("utf-8"))
        return 0
    if args.task is None or args.output is None:
        raise SystemExit("--task and --output are required unless --candidate-tree-only is used")
    bundle = build_bundle(args, metadata, data)
    bundle_bytes = bundle.encode("utf-8")
    output = Path(args.output)
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_bytes(bundle_bytes)
    if args.reviewer_identity_output:
        identity = {
            "base_oid": metadata["base_oid"],
            "candidate_tree_oid": metadata["candidate_tree_oid"],
            "bundle_sha256": sha256_bytes(bundle_bytes),
            "contract_inventory_sha256": metadata["contract_inventory_sha256"],
        }
        identity_output = Path(args.reviewer_identity_output)
        identity_output.parent.mkdir(parents=True, exist_ok=True)
        identity_output.write_bytes(canonical_bytes(identity))
    print(output)
    return 0


if __name__ == "__main__":
    utf8_stdio()
    raise SystemExit(main())
