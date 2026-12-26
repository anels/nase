#!/usr/bin/env python3
"""Inspect, apply, and recover atomic workspace restores."""

from __future__ import annotations

import argparse
import contextlib
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unicodedata
import uuid
import zipfile
from pathlib import Path, PurePosixPath
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))

from nase_fs import (
    atomic_write,
    fsync_dir,
    retry_writable,
    sha256_bytes,
    sha256_file,
    zip_member_name,
)
from nase_json import canonical_bytes
from nase_script import utf8_stdio
from workspace_lock import LockError, held

VERSION = 1
JOURNAL_RELATIVE = Path(".nase-restore/transaction.json")
SNAPSHOT_TIMESTAMP_RE = re.compile(r"^\d{8}T\d{6}$")
BACKUP_NAME_RE = re.compile(r"^nase-backup-\d{8}-\d{6}\.zip$")
# Unix file types by number, in the letters that 7-Zip prints (kPosixTypes in PropIDUtils.cpp).
SEVEN_ZIP_UNIX_TYPES = "0pc3d5b7-9lBsDEF"
SEVEN_ZIP_MODE_RE = re.compile(rf"[{re.escape(SEVEN_ZIP_UNIX_TYPES)}][-rwxsStT]{{9}}")
SEVEN_ZIP_EXTRA_BITS_RE = re.compile(r"[0-9A-F]{8}")
SEVEN_ZIP_WINDOWS_LETTERS_RE = re.compile(r"[A-Za-z8._]+")
# Reading the member table touches metadata only.
SEVEN_ZIP_LIST_TIMEOUT_SECONDS = 120
# Unpacking a whole workspace archive is legitimately slow, so this only catches a
# 7z waiting on a password prompt it will never receive.
SEVEN_ZIP_EXTRACT_TIMEOUT_SECONDS = 1800
# Declared-size ceiling. Restore runs on a file the user picked, but a corrupt or
# hand-crafted archive must not be able to fill the disk before validation runs.
MAX_RESTORE_MEMBERS = 200_000
MAX_RESTORE_UNCOMPRESSED_BYTES = 10 * 1024**3


class RestoreError(RuntimeError):
    pass


def atomic_write_json(path: Path, payload: dict[str, Any]) -> None:
    parent_existed = path.parent.exists()
    path.parent.mkdir(parents=True, exist_ok=True)
    if not parent_existed:
        fsync_dir(path.parent.parent)
    text = json.dumps(payload, indent=2, sort_keys=True) + "\n"
    atomic_write(path, text.encode("utf-8"))


def load_json(path: Path) -> dict[str, Any]:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise RestoreError(f"cannot read JSON {path}: {exc}") from exc
    if not isinstance(data, dict):
        raise RestoreError(f"JSON object required: {path}")
    return data


def normalize_member(raw: str) -> str:
    if not raw or "\x00" in raw:
        raise RestoreError("archive contains an empty or NUL member path")
    if raw.startswith(("/", "\\", "//")):
        raise RestoreError(f"archive contains an absolute or UNC path: {raw!r}")
    if re.match(r"^[A-Za-z]:[\\/]", raw):
        raise RestoreError(f"archive contains a Windows drive path: {raw!r}")
    raw = raw.replace("\\", "/")
    parts: list[str] = []
    for part in raw.split("/"):
        if part in ("", "."):
            continue
        if part == "..":
            raise RestoreError(f"archive contains parent traversal: {raw!r}")
        if sys.platform == "win32" and ":" in part:
            raise RestoreError(f"archive contains a Windows drive or stream path: {raw!r}")
        parts.append(unicodedata.normalize("NFC", part))
    if not parts:
        raise RestoreError(f"archive member has no usable path: {raw!r}")
    return str(PurePosixPath(*parts))


def zip_members(archive: Path) -> list[dict[str, Any]]:
    records: list[dict[str, Any]] = []
    try:
        with zipfile.ZipFile(archive) as source:
            for info in source.infolist():
                mode = (info.external_attr >> 16) & 0xFFFF
                kind_bits = stat.S_IFMT(mode)
                is_dir = info.is_dir()
                if info.create_system == 3 and kind_bits:
                    if stat.S_ISDIR(mode):
                        is_dir = True
                    elif not stat.S_ISREG(mode):
                        raise RestoreError(
                            f"zip member is not a regular file or directory: {info.filename!r}"
                        )
                records.append(
                    {
                        "archive_path": zip_member_name(info),
                        "type": "directory" if is_dir else "file",
                        "size": 0 if is_dir else info.file_size,
                        "mode": stat.S_IMODE(mode) if mode else None,
                    }
                )
    except (OSError, zipfile.BadZipFile) as exc:
        raise RestoreError(f"cannot inspect zip archive: {exc}") from exc
    return records


def seven_zip_binary() -> str:
    binary = shutil.which("7z") or shutil.which("7zz")
    if not binary:
        raise RestoreError("7z or 7zz is required for legacy .7z restore")
    return binary


def seven_zip_unix_type(word: str, windows_letters: str) -> str:
    """Unix type letter of a mode or extra-bits word, or "?" when it is neither."""
    if SEVEN_ZIP_MODE_RE.fullmatch(word):
        return word[0]
    if not SEVEN_ZIP_EXTRA_BITS_RE.fullmatch(word):
        return "?"
    # 7-Zip 26.06 prints bit 29 as the letter B, so a link stored as 0xA1FF0000 reads
    # "vXPUMB 81A40000", which without that bit is a regular file.
    return SEVEN_ZIP_UNIX_TYPES[int(word[0], 16) | (2 if "B" in windows_letters else 0)]


def seven_zip_kind(record: dict[str, str]) -> str:
    path = record.get("Path")
    words = record.get("Attributes", "").split()
    letters = ""
    if (
        words
        and seven_zip_unix_type(words[0], "") == "?"
        and SEVEN_ZIP_WINDOWS_LETTERS_RE.fullmatch(words[0])
    ):
        letters = words.pop(0)
    unix_types = {seven_zip_unix_type(word, letters) for word in words}
    if any("Link" in key for key in record) or "L" in letters or "l" in unix_types:
        return "link"
    if "d" in letters or unix_types - {"-", "0", "d"}:
        raise RestoreError(f"7z member type is not a regular file: {path!r}")
    if record.get("Folder") == "+" or "D" in letters or "d" in unix_types:
        return "directory"
    if not letters and not words and "Folder" not in record:
        raise RestoreError(f"7z cannot prove member type is safe: {path!r}")
    return "file"


def seven_zip_members(archive: Path) -> list[dict[str, Any]]:
    try:
        result = subprocess.run(
            [seven_zip_binary(), "l", "-slt", "-sccUTF-8", str(archive)],
            text=True,
            encoding="utf-8",
            errors="replace",
            capture_output=True,
            check=False,
            timeout=SEVEN_ZIP_LIST_TIMEOUT_SECONDS,
        )
    except subprocess.TimeoutExpired as exc:
        raise RestoreError(
            f"7z listing timed out after {SEVEN_ZIP_LIST_TIMEOUT_SECONDS}s; the archive may be "
            "corrupt or prompting for a password"
        ) from exc
    if result.returncode:
        raise RestoreError(f"7z listing failed: {result.stderr.strip()}")
    lines = result.stdout.splitlines()
    try:
        start = (
            next(
                index
                for index, line in enumerate(lines)
                if re.fullmatch(r"-{10,}", line.strip())
            )
            + 1
        )
    except StopIteration as exc:
        raise RestoreError("7z listing has no member metadata separator") from exc
    records: list[dict[str, Any]] = []
    current: dict[str, str] = {}
    for line in [*lines[start:], ""]:
        if not line.strip():
            if current:
                path = current.get("Path")
                if not path:
                    raise RestoreError("7z member record is missing Path")
                kind = seven_zip_kind(current)
                if kind == "link":
                    raise RestoreError(f"7z link member is not allowed: {path!r}")
                try:
                    size = int(current.get("Size", "0"))
                except ValueError as exc:
                    raise RestoreError(f"invalid 7z member size for {path!r}") from exc
                records.append(
                    {
                        "archive_path": path,
                        "type": kind,
                        "size": 0 if kind == "directory" else size,
                        "mode": None,
                    }
                )
                current = {}
            continue
        if " = " in line:
            key, value = line.split(" = ", 1)
            current[key] = value
    if not records:
        raise RestoreError("archive has no members")
    return records


def validated_members(
    records: list[dict[str, Any]],
    *,
    mixed_is_flat: bool = False,
) -> tuple[str, list[dict[str, Any]]]:
    normalized: list[tuple[dict[str, Any], str]] = [
        (record, normalize_member(str(record["archive_path"]))) for record in records
    ]
    has_wrapped = any(
        path == "workspace" or path.startswith("workspace/") for _, path in normalized
    )
    has_flat = any(
        path != "workspace" and not path.startswith("workspace/")
        for _, path in normalized
    )
    if has_wrapped and has_flat and not mixed_is_flat:
        raise RestoreError(
            "archive mixes flat payload with top-level workspace/ payload"
        )
    shape = "flat" if has_flat else "wrapped"
    output: list[dict[str, Any]] = []
    seen_exact: set[str] = set()
    seen_folded: dict[str, str] = {}
    types: dict[str, str] = {}
    for record, archive_path in normalized:
        relative = archive_path
        if shape == "wrapped":
            if archive_path == "workspace":
                if record["type"] != "directory":
                    raise RestoreError("top-level workspace member must be a directory")
                continue
            relative = archive_path.removeprefix("workspace/")
        if relative in seen_exact:
            raise RestoreError(
                f"archive contains duplicate normalized path: {relative!r}"
            )
        folded = unicodedata.normalize("NFC", relative).casefold()
        if folded in seen_folded and seen_folded[folded] != relative:
            raise RestoreError(f"archive contains Unicode/case collision: {relative!r}")
        seen_exact.add(relative)
        seen_folded[folded] = relative
        types[relative] = str(record["type"])
        item = dict(record)
        item["archive_path"] = archive_path
        item["path"] = relative
        output.append(item)
    if not output:
        raise RestoreError("archive payload is empty")
    if len(output) > MAX_RESTORE_MEMBERS:
        raise RestoreError(
            f"archive has {len(output)} members, above the {MAX_RESTORE_MEMBERS} limit"
        )
    declared_bytes = sum(
        int(item.get("size") or 0) for item in output if item["type"] == "file"
    )
    if declared_bytes > MAX_RESTORE_UNCOMPRESSED_BYTES:
        raise RestoreError(
            f"archive declares {declared_bytes} uncompressed bytes, above the "
            f"{MAX_RESTORE_UNCOMPRESSED_BYTES} limit"
        )
    for path in types:
        parts = PurePosixPath(path).parts
        for index in range(1, len(parts)):
            parent = str(PurePosixPath(*parts[:index]))
            if types.get(parent) == "file":
                raise RestoreError(f"archive has file-directory conflict at {parent!r}")
    return shape, sorted(output, key=lambda item: str(item["path"]))


def inventory(path: Path) -> dict[str, Any]:
    if not path.exists() and not path.is_symlink():
        payload = {"exists": False, "entries": []}
    else:
        entries: list[dict[str, Any]] = []
        if not path.is_dir() or path.is_symlink():
            raise RestoreError(f"workspace is not a real directory: {path}")
        for current, dirs, files in os.walk(path, topdown=True, followlinks=False):
            current_path = Path(current)
            names = sorted([*dirs, *files])
            for name in names:
                entry_path = current_path / name
                relative = entry_path.relative_to(path).as_posix()
                info = entry_path.lstat()
                if stat.S_ISDIR(info.st_mode):
                    kind = "directory"
                    content_hash = None
                elif stat.S_ISREG(info.st_mode):
                    kind = "file"
                    content_hash = sha256_file(entry_path)
                elif stat.S_ISLNK(info.st_mode):
                    kind = "symlink"
                    content_hash = os.readlink(entry_path)
                    if name in dirs:
                        dirs.remove(name)
                else:
                    kind = "special"
                    content_hash = None
                entries.append(
                    {
                        "path": relative,
                        "type": kind,
                        "mode": stat.S_IMODE(info.st_mode),
                        "size": info.st_size,
                        "mtime_ns": info.st_mtime_ns,
                        "sha256": content_hash,
                    }
                )
        payload = {
            "exists": True,
            "entries": sorted(entries, key=lambda item: str(item["path"])),
        }
    payload["inventory_hash"] = sha256_bytes(canonical_bytes(payload, ensure_ascii=True))
    payload["file_count"] = sum(item["type"] == "file" for item in payload["entries"])
    return payload


def archive_records(archive: Path) -> list[dict[str, Any]]:
    suffix = archive.suffix.lower()
    if suffix == ".zip":
        return zip_members(archive)
    if suffix == ".7z":
        return seven_zip_members(archive)
    raise RestoreError("archive must have .zip or .7z extension")


def inspect_archive(root: Path, archive: Path, manifest_out: Path) -> dict[str, Any]:
    root = root.expanduser().resolve()
    archive = archive.expanduser().resolve(strict=True)
    if not archive.is_file():
        raise RestoreError(f"archive is not a regular file: {archive}")
    archive_stat = archive.stat()
    shape, members = validated_members(
        archive_records(archive), mixed_is_flat=bool(BACKUP_NAME_RE.match(archive.name))
    )
    current = inventory(root / "workspace")
    archive_files = {str(item["path"]) for item in members if item["type"] == "file"}
    local_files = {
        str(item["path"]) for item in current["entries"] if item["type"] == "file"
    }
    manifest = {
        "version": VERSION,
        "root": str(root),
        "archive": {
            "path": str(archive),
            "size": archive_stat.st_size,
            "sha256": sha256_file(archive),
        },
        "payload_shape": shape,
        "members": members,
        "workspace": current,
        "local_only": sorted(local_files - archive_files),
    }
    atomic_write_json(manifest_out.expanduser().resolve(), manifest)
    return manifest


def verify_manifest(root: Path, manifest: dict[str, Any]) -> Path:
    if manifest.get("version") != VERSION or manifest.get("root") != str(root):
        raise RestoreError("manifest version or repository root does not match")
    archive_data = manifest.get("archive")
    if not isinstance(archive_data, dict):
        raise RestoreError("manifest archive metadata is missing")
    archive = Path(str(archive_data.get("path", ""))).resolve(strict=True)
    info = archive.stat()
    if info.st_size != archive_data.get("size") or sha256_file(
        archive
    ) != archive_data.get("sha256"):
        raise RestoreError("archive changed after inspect; inspect and confirm again")
    expected_workspace = manifest.get("workspace")
    if not isinstance(expected_workspace, dict):
        raise RestoreError("manifest workspace metadata is missing")
    if inventory(root / "workspace")["inventory_hash"] != expected_workspace.get(
        "inventory_hash"
    ):
        raise RestoreError("workspace changed after inspect; inspect and confirm again")
    shape, members = validated_members(
        archive_records(archive), mixed_is_flat=bool(BACKUP_NAME_RE.match(archive.name))
    )
    if shape != manifest.get("payload_shape") or members != manifest.get("members"):
        raise RestoreError("archive member metadata changed after inspect")
    return archive


def expected_tree(members: list[dict[str, Any]]) -> tuple[set[str], set[str]]:
    files = {str(item["path"]) for item in members if item["type"] == "file"}
    directories = {str(item["path"]) for item in members if item["type"] == "directory"}
    for path in [*files, *directories]:
        parts = PurePosixPath(path).parts
        directories.update(
            str(PurePosixPath(*parts[:index])) for index in range(1, len(parts))
        )
    return files, directories


def validate_candidate(
    candidate: Path, members: list[dict[str, Any]]
) -> dict[str, Any]:
    expected_files, expected_dirs = expected_tree(members)
    actual_files: set[str] = set()
    actual_dirs: set[str] = set()
    inodes: set[tuple[int, int]] = set()
    for current, dirs, files in os.walk(candidate, topdown=True, followlinks=False):
        current_path = Path(current)
        for name in [*dirs, *files]:
            path = current_path / name
            relative = path.relative_to(candidate).as_posix()
            info = path.lstat()
            if stat.S_ISDIR(info.st_mode):
                actual_dirs.add(relative)
            elif stat.S_ISREG(info.st_mode):
                inode = (info.st_dev, info.st_ino)
                if info.st_nlink != 1 or inode in inodes:
                    raise RestoreError(
                        f"candidate contains a hard-link alias: {relative!r}"
                    )
                inodes.add(inode)
                actual_files.add(relative)
            else:
                raise RestoreError(
                    f"candidate contains a link or special file: {relative!r}"
                )
    if actual_files != expected_files or actual_dirs != expected_dirs:
        raise RestoreError(
            "extracted candidate does not match inspected archive members"
        )
    return inventory(candidate)


def validate_recovery_candidate(
    candidate: Path, expected_hash: object
) -> dict[str, Any]:
    if not candidate.is_dir() or candidate.is_symlink():
        raise RestoreError(f"validated candidate is missing or unsafe: {candidate}")
    inodes: set[tuple[int, int]] = set()
    for current, dirs, files in os.walk(candidate, topdown=True, followlinks=False):
        current_path = Path(current)
        for name in [*dirs, *files]:
            path = current_path / name
            info = path.lstat()
            if stat.S_ISDIR(info.st_mode):
                continue
            if not stat.S_ISREG(info.st_mode):
                raise RestoreError(f"candidate contains a link or special file: {path}")
            inode = (info.st_dev, info.st_ino)
            if info.st_nlink != 1 or inode in inodes:
                raise RestoreError(f"candidate contains a hard-link alias: {path}")
            inodes.add(inode)
    candidate_inventory = inventory(candidate)
    if candidate_inventory["inventory_hash"] != expected_hash:
        raise RestoreError(f"candidate inventory changed after validation: {candidate}")
    return candidate_inventory


def extract_zip(archive: Path, candidate: Path, members: list[dict[str, Any]]) -> None:
    by_archive = {str(item["archive_path"]): item for item in members}
    written_bytes = 0
    with zipfile.ZipFile(archive) as source:
        for info in source.infolist():
            normalized = normalize_member(zip_member_name(info))
            item = by_archive.get(normalized)
            if item is None and normalized == "workspace":
                continue
            if item is None:
                raise RestoreError(
                    f"zip member was not in inspected manifest: {info.filename!r}"
                )
            destination = candidate / str(item["path"])
            if item["type"] == "directory":
                destination.mkdir(parents=True, exist_ok=True)
                continue
            destination.parent.mkdir(parents=True, exist_ok=True)
            with (
                source.open(info) as read_handle,
                destination.open("xb") as write_handle,
            ):
                # Copy in chunks so a zip whose declared size lies still stops at the
                # ceiling instead of filling the disk.
                while chunk := read_handle.read(1024 * 1024):
                    written_bytes += len(chunk)
                    if written_bytes > MAX_RESTORE_UNCOMPRESSED_BYTES:
                        raise RestoreError(
                            "archive exceeded the uncompressed byte ceiling while "
                            "extracting"
                        )
                    write_handle.write(chunk)
                write_handle.flush()
                os.fsync(write_handle.fileno())
            mode = item.get("mode")
            if isinstance(mode, int) and mode:
                destination.chmod(mode)
            # Zip stores local wall-clock time. Keep it so month-based effort
            # signals do not read every restored file as modified at restore time.
            with contextlib.suppress(ValueError, OverflowError, OSError):
                stamp = time.mktime((*info.date_time, 0, 0, -1))
                os.utime(destination, (stamp, stamp))


def copy_verified_archive(
    root: Path, archive: Path, expected_sha256: str, transaction_id: str
) -> Path:
    snapshot = (
        root.parent
        / f".{root.name}-restore-archive-{transaction_id}{archive.suffix.lower()}"
    )
    digest = hashlib.sha256()
    try:
        with archive.open("rb") as source, snapshot.open("xb") as destination:
            for chunk in iter(lambda: source.read(1024 * 1024), b""):
                digest.update(chunk)
                destination.write(chunk)
            destination.flush()
            os.fsync(destination.fileno())
        if digest.hexdigest() != expected_sha256:
            raise RestoreError(
                "archive changed while preparing restore; inspect and confirm again"
            )
        fsync_dir(root.parent)
        return snapshot
    except Exception:
        with contextlib.suppress(FileNotFoundError):
            snapshot.unlink()
        raise


def extraction_usage(path: Path) -> tuple[int, int]:
    """Bytes and entries written under path, without following links."""
    total = entries = 0
    for current, dirs, files in os.walk(path, topdown=True, followlinks=False):
        for name in [*dirs, *files]:
            entries += 1
            with contextlib.suppress(OSError):
                info = (Path(current) / name).lstat()
                if stat.S_ISREG(info.st_mode):
                    total += info.st_size
    return total, entries


def extraction_ceiling_error(written: int, entries: int) -> str | None:
    """Message for the first extraction ceiling that `written` or `entries` passes."""
    if written > MAX_RESTORE_UNCOMPRESSED_BYTES:
        return "archive exceeded the uncompressed byte ceiling while extracting"
    if entries > MAX_RESTORE_MEMBERS + 1:
        return "archive exceeded the member ceiling while extracting"
    return None


def extract_seven_zip(archive: Path, extraction: Path) -> None:
    """Run 7z and kill it once the output passes the listing ceilings.

    The member table is checked before this runs, but a header can understate what
    the data streams hold, so the ceilings are enforced again on what lands on disk.
    """
    min_poll_seconds = 0.1
    with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err:
        process = subprocess.Popen(
            [seven_zip_binary(), "x", "-y", f"-o{extraction}", str(archive)],
            stdout=out,
            stderr=err,
        )
        deadline = time.monotonic() + SEVEN_ZIP_EXTRACT_TIMEOUT_SECONDS
        try:
            while process.poll() is None:
                walk_started = time.monotonic()
                exceeded = extraction_ceiling_error(*extraction_usage(extraction))
                if exceeded is None and time.monotonic() > deadline:
                    exceeded = (
                        f"7z extraction timed out after {SEVEN_ZIP_EXTRACT_TIMEOUT_SECONDS}s; "
                        "the live workspace was not touched"
                    )
                if exceeded:
                    raise RestoreError(exceeded)
                # The walk stats every entry, so wait at least twice as long as it took.
                time.sleep(max(min_poll_seconds, 2 * (time.monotonic() - walk_started)))
        except BaseException:
            process.kill()
            process.wait()
            raise
        exceeded = extraction_ceiling_error(*extraction_usage(extraction))
        if exceeded:
            raise RestoreError(exceeded)
        if process.returncode:
            err.seek(0)
            detail = err.read().decode("utf-8", "replace").strip()
            raise RestoreError(f"7z extraction failed: {detail}")


def extract_candidate(
    root: Path, archive: Path, manifest: dict[str, Any], transaction_id: str
) -> tuple[Path, dict[str, Any]]:
    parent = root.parent
    candidate = parent / f".{root.name}-restore-candidate-{transaction_id}"
    if candidate.exists():
        raise RestoreError(f"candidate path already exists: {candidate}")
    members = manifest["members"]
    extraction: Path | None = None
    try:
        if archive.suffix.lower() == ".zip":
            candidate.mkdir(mode=0o700)
            try:
                extract_zip(archive, candidate, members)
            except (RestoreError, OSError):
                raise
            except Exception as exc:
                # Each codec has its own error type, and zipfile adds plain RuntimeError
                # and UnicodeDecodeError, so a list of types would miss some.
                raise RestoreError(f"cannot extract zip archive: {exc}") from exc
        else:
            extraction = parent / f".{root.name}-restore-extract-{transaction_id}"
            extraction.mkdir(mode=0o700)
            extract_seven_zip(archive, extraction)
            source = (
                extraction / "workspace"
                if manifest["payload_shape"] == "wrapped"
                else extraction
            )
            if not source.is_dir() or source.is_symlink():
                raise RestoreError("7z payload root is not a real directory")
            if source == extraction:
                extraction.rename(candidate)
                extraction = None
            else:
                source.rename(candidate)
                extraction.rmdir()
                extraction = None
        candidate_inventory = validate_candidate(candidate, members)
        fsync_dir(candidate)
        fsync_dir(parent)
        return candidate, candidate_inventory
    except Exception:
        # These paths are UUID-scoped and contain only uncommitted archive output.
        for generated in (candidate, extraction):
            if generated and generated.is_dir() and not generated.is_symlink():
                shutil.rmtree(generated, onexc=retry_writable)
        raise


def write_journal(root: Path, journal: dict[str, Any]) -> None:
    atomic_write_json(root / JOURNAL_RELATIVE, journal)


def clear_journal(root: Path) -> None:
    journal_path = root / JOURNAL_RELATIVE
    journal_path.unlink()
    fsync_dir(journal_path.parent)


def validate_journal_paths(
    root: Path, journal: dict[str, Any]
) -> dict[str, Path | None]:
    transaction_id = journal.get("transaction_id")
    if not isinstance(transaction_id, str):
        raise RestoreError("restore journal transaction ID is missing")
    try:
        if uuid.UUID(transaction_id).hex != transaction_id:
            raise ValueError
    except ValueError as exc:
        raise RestoreError(
            "restore journal transaction ID is not a canonical UUID"
        ) from exc

    expected_candidate = (
        root.parent / f".{root.name}-restore-candidate-{transaction_id}"
    )
    if journal.get("candidate") != str(expected_candidate):
        raise RestoreError(
            "restore journal candidate path is outside its transaction namespace"
        )

    snapshot_timestamp = journal.get("snapshot_timestamp")
    snapshot_dir_raw = journal.get("snapshot_dir")
    snapshot_workspace_raw = journal.get("snapshot_workspace")
    if journal.get("had_old_content"):
        if not isinstance(
            snapshot_timestamp, str
        ) or not SNAPSHOT_TIMESTAMP_RE.fullmatch(snapshot_timestamp):
            raise RestoreError("restore journal snapshot timestamp is invalid")
        expected_snapshot_dir = (
            root.parent / f"workspace-pre-restore-{snapshot_timestamp}-{transaction_id}"
        )
        expected_snapshot_workspace = expected_snapshot_dir / "workspace"
        if snapshot_dir_raw != str(expected_snapshot_dir):
            raise RestoreError(
                "restore journal snapshot path is outside its transaction namespace"
            )
        if snapshot_workspace_raw != str(expected_snapshot_workspace):
            raise RestoreError("restore journal snapshot workspace path is malformed")
        if expected_snapshot_dir.is_symlink():
            raise RestoreError("restore snapshot directory cannot be a symlink")
    else:
        if (
            snapshot_timestamp is not None
            or snapshot_dir_raw is not None
            or snapshot_workspace_raw is not None
        ):
            raise RestoreError("restore journal unexpectedly contains snapshot paths")
        expected_snapshot_dir = None
        expected_snapshot_workspace = None

    if root.parent.resolve() != root.parent or expected_candidate.parent != root.parent:
        raise RestoreError("restore transaction parent is not canonical")
    if expected_candidate.is_symlink():
        raise RestoreError("restore candidate cannot be a symlink")
    return {
        "candidate": expected_candidate,
        "snapshot_dir": expected_snapshot_dir,
        "snapshot_workspace": expected_snapshot_workspace,
    }


def verified_snapshot(
    journal: dict[str, Any], paths: dict[str, Path | None]
) -> Path | None:
    snapshot = paths["snapshot_workspace"]
    if snapshot is None or not snapshot.exists():
        return None
    if not snapshot.is_dir() or snapshot.is_symlink():
        raise RestoreError(f"restore snapshot is missing or unsafe: {snapshot}")
    if inventory(snapshot)["inventory_hash"] != journal.get("old_inventory_hash"):
        raise RestoreError(f"restore snapshot inventory changed: {snapshot}")
    return snapshot


def rollback_snapshot(
    root: Path, journal: dict[str, Any], paths: dict[str, Path | None] | None = None
) -> bool:
    workspace = root / "workspace"
    paths = paths or validate_journal_paths(root, journal)
    if workspace.exists():
        return False
    snapshot = verified_snapshot(journal, paths)
    if snapshot is None:
        return False
    snapshot.rename(workspace)
    fsync_dir(root)
    fsync_dir(snapshot.parent)
    return True


def promote_candidate(root: Path, journal: dict[str, Any]) -> None:
    workspace = root / "workspace"
    paths = validate_journal_paths(root, journal)
    candidate = paths["candidate"]
    assert candidate is not None
    if workspace.exists() or workspace.is_symlink():
        raise RestoreError(
            "foreign workspace appeared during restore; preserving workspace, snapshot, and candidate: "
            f"{workspace}, {journal.get('snapshot_workspace') or 'none'}, {candidate}"
        )
    validate_recovery_candidate(candidate, journal.get("candidate_inventory_hash"))
    candidate.rename(workspace)
    try:
        fsync_dir(root)
        fsync_dir(root.parent)
        journal["state"] = "new_promoted"
        write_journal(root, journal)
    except Exception:
        # Recovery refuses a live workspace that the journal does not call promoted.
        with contextlib.suppress(OSError):
            workspace.rename(candidate)
        raise


def finish_promoted(root: Path, journal: dict[str, Any]) -> dict[str, Any]:
    try:
        live = validate_recovery_candidate(
            root / "workspace", journal.get("candidate_inventory_hash")
        )
    except RestoreError as exc:
        raise RestoreError(
            "promoted workspace inventory changed; preserving journal and recovery artifacts: "
            f"{root / 'workspace'}, {journal.get('snapshot_workspace') or 'none'}, {journal.get('candidate')}"
        ) from exc
    clear_journal(root)
    return {
        "status": "restored",
        "workspace": str(root / "workspace"),
        "snapshot": journal.get("snapshot_dir"),
        "file_count": live["file_count"],
        "transaction_id": journal["transaction_id"],
    }


def apply_restore(root: Path, manifest_path: Path) -> dict[str, Any]:
    root = root.expanduser().resolve()
    manifest_path = manifest_path.expanduser().resolve(strict=True)
    manifest = load_json(manifest_path)
    verify_manifest(root, manifest)
    try:
        with held(root, timeout_ms=5000):
            archive = verify_manifest(root, manifest)
            journal_path = root / JOURNAL_RELATIVE
            if journal_path.exists():
                raise RestoreError(
                    f"restore journal already exists; run recover: {journal_path}"
                )
            transaction_id = uuid.uuid4().hex
            archive_snapshot = copy_verified_archive(
                root, archive, str(manifest["archive"]["sha256"]), transaction_id
            )
            try:
                candidate, candidate_inventory = extract_candidate(
                    root, archive_snapshot, manifest, transaction_id
                )
            finally:
                try:
                    archive_snapshot.unlink()
                    fsync_dir(root.parent)
                except FileNotFoundError:
                    pass
            workspace = root / "workspace"
            old_inventory = inventory(workspace)
            has_old_content = bool(old_inventory["entries"])
            snapshot_timestamp = time.strftime("%Y%m%dT%H%M%S")
            snapshot_dir = (
                root.parent
                / f"workspace-pre-restore-{snapshot_timestamp}-{transaction_id}"
            )
            journal: dict[str, Any] = {
                "version": VERSION,
                "state": "prepared",
                "transaction_id": transaction_id,
                "root": str(root),
                "archive": str(archive),
                "manifest": str(manifest_path),
                "old_inventory_hash": old_inventory["inventory_hash"],
                "candidate": str(candidate),
                "candidate_inventory_hash": candidate_inventory["inventory_hash"],
                "snapshot_timestamp": snapshot_timestamp if has_old_content else None,
                "snapshot_dir": str(snapshot_dir) if has_old_content else None,
                "snapshot_workspace": str(snapshot_dir / "workspace")
                if has_old_content
                else None,
                "had_live_workspace": old_inventory["exists"],
                "had_old_content": has_old_content,
            }
            write_journal(root, journal)
            try:
                if has_old_content:
                    snapshot_dir.mkdir(mode=0o700)
                    fsync_dir(root.parent)
                    workspace.rename(snapshot_dir / "workspace")
                elif workspace.exists():
                    workspace.rmdir()
            except OSError as exc:
                with contextlib.suppress(OSError):
                    snapshot_dir.rmdir()
                with contextlib.suppress(OSError):
                    shutil.rmtree(candidate, onexc=retry_writable)
                # The first stuck file ends the delete above. This one skips it and goes on.
                shutil.rmtree(candidate, ignore_errors=True)
                clear_journal(root)
                raise RestoreError(
                    f"workspace cannot be moved aside, nothing was restored: {exc}. "
                    f"Close programs that have files open under {workspace} and retry"
                ) from exc
            fsync_dir(root)
            if has_old_content:
                fsync_dir(snapshot_dir)
            journal["state"] = "old_moved"
            write_journal(root, journal)
            try:
                promote_candidate(root, journal)
            except RestoreError as exc:
                paths = validate_journal_paths(root, journal)
                candidate_path = paths["candidate"]
                assert candidate_path is not None
                if rollback_snapshot(root, journal, paths):
                    snapshot_path = paths["snapshot_dir"]
                    if snapshot_path:
                        with contextlib.suppress(OSError):
                            snapshot_path.rmdir()
                    clear_journal(root)
                    raise RestoreError(
                        f"{exc}; prior workspace restored; candidate retained at {candidate_path}"
                    ) from exc
                raise
            except Exception:
                paths = validate_journal_paths(root, journal)
                if rollback_snapshot(root, journal, paths):
                    candidate_path = paths["candidate"]
                    assert candidate_path is not None
                    if candidate_path.is_dir() and not candidate_path.is_symlink():
                        shutil.rmtree(candidate_path, onexc=retry_writable)
                    snapshot_path = paths["snapshot_dir"]
                    if snapshot_path:
                        with contextlib.suppress(OSError):
                            snapshot_path.rmdir()
                    clear_journal(root)
                raise
            return finish_promoted(root, journal)
    except LockError as exc:
        raise RestoreError(str(exc)) from exc


def discard_prepared(
    root: Path, journal: dict[str, Any], paths: dict[str, Path | None]
) -> dict[str, Any]:
    candidate = paths["candidate"]
    assert candidate is not None
    validate_recovery_candidate(candidate, journal.get("candidate_inventory_hash"))
    if candidate.is_dir():
        shutil.rmtree(candidate, onexc=retry_writable)
    clear_journal(root)
    return {"status": "rolled_back", "workspace": str(root / "workspace")}


def finish_rollback(
    root: Path,
    paths: dict[str, Path | None],
    retained_candidate: Path | None = None,
) -> dict[str, Any]:
    snapshot_dir = paths["snapshot_dir"]
    if snapshot_dir is not None:
        with contextlib.suppress(OSError):
            snapshot_dir.rmdir()
    clear_journal(root)
    result: dict[str, Any] = {
        "status": "rolled_back",
        "workspace": str(root / "workspace"),
    }
    if retained_candidate is not None:
        result["retained_candidate"] = str(retained_candidate)
    return result


def rollback_invalid_candidate(
    root: Path,
    journal: dict[str, Any],
    paths: dict[str, Path | None],
    cause: RestoreError,
) -> dict[str, Any]:
    candidate = paths["candidate"]
    assert candidate is not None
    try:
        rolled_back = rollback_snapshot(root, journal, paths)
    except RestoreError as snapshot_error:
        raise RestoreError(
            "candidate and rollback snapshot both failed validation; preserving recovery artifacts"
        ) from snapshot_error
    if not rolled_back:
        raise RestoreError(
            "candidate failed validation and no verified rollback snapshot is available; "
            "preserving recovery artifacts"
        ) from cause
    return finish_rollback(root, paths, retained_candidate=candidate)


def foreign_workspace_error(root: Path, paths: dict[str, Path | None]) -> RestoreError:
    return RestoreError(
        "foreign workspace blocks recovery; preserving workspace, snapshot, and candidate: "
        f"{root / 'workspace'}, {paths['snapshot_workspace'] or 'none'}, {paths['candidate']}"
    )


def recover_restore(root: Path) -> dict[str, Any]:
    root = root.expanduser().resolve()
    journal_path = root / JOURNAL_RELATIVE
    try:
        with held(root, timeout_ms=5000):
            journal = load_json(journal_path)
            if journal.get("version") != VERSION or journal.get("root") != str(root):
                raise RestoreError("restore journal version or root does not match")
            paths = validate_journal_paths(root, journal)
            candidate = paths["candidate"]
            assert candidate is not None
            state = journal.get("state")
            workspace = root / "workspace"
            if state == "prepared":
                snapshot_dir = paths["snapshot_dir"]
                snapshot_artifact = snapshot_dir is not None and (
                    snapshot_dir.exists() or snapshot_dir.is_symlink()
                )
                if workspace.exists():
                    if not journal.get("had_live_workspace"):
                        raise foreign_workspace_error(root, paths)
                    if snapshot_artifact:
                        if (
                            snapshot_dir is None
                            or not snapshot_dir.is_dir()
                            or snapshot_dir.is_symlink()
                            or any(snapshot_dir.iterdir())
                        ):
                            raise foreign_workspace_error(root, paths)
                        validate_recovery_candidate(
                            candidate, journal.get("candidate_inventory_hash")
                        )
                        snapshot_dir.rmdir()
                        fsync_dir(root.parent)
                    return discard_prepared(root, journal, paths)
                if journal.get("had_old_content") and not snapshot_artifact:
                    raise RestoreError(
                        "prepared restore lost its prior workspace snapshot; preserving candidate and journal"
                    )
                try:
                    promote_candidate(root, journal)
                except RestoreError as exc:
                    return rollback_invalid_candidate(root, journal, paths, exc)
                return finish_promoted(root, journal)
            if (
                state == "new_promoted"
                and not workspace.exists()
                and candidate.exists()
            ):
                # The journal reached the disk, then its write failed and undid the rename.
                state = "old_moved"
            if state == "old_moved":
                if workspace.exists():
                    raise foreign_workspace_error(root, paths)
                if candidate.exists():
                    try:
                        validate_recovery_candidate(
                            candidate, journal.get("candidate_inventory_hash")
                        )
                    except RestoreError as exc:
                        return rollback_invalid_candidate(root, journal, paths, exc)
                    promote_candidate(root, journal)
                    return finish_promoted(root, journal)
                if rollback_snapshot(root, journal, paths):
                    return finish_rollback(root, paths)
                raise RestoreError(
                    "candidate and rollback snapshot are both unavailable"
                )
            if state == "new_promoted":
                if workspace.exists():
                    return finish_promoted(root, journal)
                if rollback_snapshot(root, journal, paths):
                    return finish_rollback(root, paths)
                raise RestoreError(
                    "promoted workspace and rollback snapshot are both unavailable"
                )
            raise RestoreError(f"unknown restore journal state: {state!r}")
    except LockError as exc:
        raise RestoreError(str(exc)) from exc


def canonicalize_path(raw: str) -> Path:
    return Path(raw).expanduser().resolve(strict=False)


def resolve_backup(target_raw: str, selection: str) -> str:
    """Resolve a user-selected backup to a canonical path inside the backup target.

    A selection is either an absolute/`~` path or a name relative to the backup target.
    The resolved path must live strictly under the resolved target, and the filename must
    be a nase backup archive.
    """
    if not selection:
        raise RestoreError("no backup selected")
    target_real = canonicalize_path(target_raw)
    if selection.startswith(("/", "~")) or Path(selection).is_absolute():
        candidate = selection
    else:
        candidate = f"{target_raw}/{selection}"
    resolved = canonicalize_path(candidate)
    if not str(resolved).startswith(f"{target_real}{os.sep}"):
        raise RestoreError("selected backup is outside backup-target")
    if not re.fullmatch(r"nase-backup-.*\.(zip|7z)", resolved.name):
        raise RestoreError(
            "selected backup name must be nase-backup-*.zip or nase-backup-*.7z"
        )
    return str(resolved)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    subcommands = parser.add_subparsers(dest="command", required=True)
    resolve_parser = subcommands.add_parser("resolve-backup")
    resolve_parser.add_argument("--target", required=True)
    resolve_parser.add_argument("--selection", required=True)
    inspect_parser = subcommands.add_parser("inspect")
    inspect_parser.add_argument("--root", required=True)
    inspect_parser.add_argument("--archive", required=True)
    inspect_parser.add_argument("--manifest-out", required=True)
    apply_parser = subcommands.add_parser("apply")
    apply_parser.add_argument("--root", required=True)
    apply_parser.add_argument("--manifest", required=True)
    recover_parser = subcommands.add_parser("recover")
    recover_parser.add_argument("--root", required=True)
    return parser


def main() -> int:
    args = build_parser().parse_args()
    try:
        if args.command == "resolve-backup":
            print(resolve_backup(args.target, args.selection))
        elif args.command == "inspect":
            result = inspect_archive(
                Path(args.root), Path(args.archive), Path(args.manifest_out)
            )
            print(
                json.dumps(
                    {
                        "manifest": str(Path(args.manifest_out).expanduser().resolve()),
                        "local_only": result["local_only"],
                    }
                )
            )
        elif args.command == "apply":
            print(
                json.dumps(
                    apply_restore(Path(args.root), Path(args.manifest)), sort_keys=True
                )
            )
        else:
            print(json.dumps(recover_restore(Path(args.root)), sort_keys=True))
    except (RestoreError, FileNotFoundError, OSError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    utf8_stdio()
    raise SystemExit(main())
