#!/usr/bin/env python3
"""Stage and apply durable workspace writes with drift checks."""

from __future__ import annotations

import argparse
import contextlib
import difflib
import functools
import json
import os
import re
import shutil
import stat
import sys
import time
from collections.abc import Iterator
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))

from nase_fs import fsync_dir, sha256_file
from nase_script import load_script, utf8_stdio
from workspace_lock import LockError, held

ALLOWED_DIRS = (
    "workspace/kb",
    "workspace/tasks",
    "workspace/skills",
    "workspace/efforts",
    "workspace/journals",
    "workspace/logs",
    # `skill-contract.md` names journals/, recaps/, stats/ and tmp/ as the canonical
    # artifact destinations. recaps/ and stats/ were missing here, so every skill that
    # writes a recap, a scorecard or a usage report had to bypass the guard entirely -
    # no staging, no diff, no drift check - and a re-run silently clobbered the prior
    # artifact. tmp/ stays out on purpose: it is scratch, and DISALLOWED_DIRS below
    # rejects it explicitly.
    "workspace/recaps",
    "workspace/stats",
    ".claude/commands/nase/workspace",
)
ALLOWED_FILES = (
    "workspace/context.md",
    "workspace/communication-style.md",
    "workspace/confluence-publications.jsonl",
)
DISALLOWED_DIRS = ("workspace/tmp",)
PREVIEW_LINES = 40
APPLY_OPTIONS = (
    "target",
    "staged",
    "expected_mtime_ns",
    "expected_sha256",
    "expected_staged_sha256",
)


class GuardError(Exception):
    def __init__(self, message: str, code: int = 2) -> None:
        super().__init__(message)
        self.code = code


def die(message: str, code: int = 2) -> None:
    raise GuardError(message, code)


@contextlib.contextmanager
def reported_lock(root: Path, timeout_ms: int, not_applied: str = "") -> Iterator[None]:
    """Hold the workspace lock; a failed release never hides what the body did."""
    failure: Exception | None = None
    applied = False
    try:
        with held(root, timeout_ms=timeout_ms):
            try:
                yield
                applied = True
            except (GuardError, OSError) as exc:
                failure = exc
                raise
    except (LockError, OSError) as exc:
        if exc is failure:
            raise
        if failure is not None:
            die(f"{failure}; {exc}", code=getattr(failure, "code", 5))
        if applied:
            die(f"The change was applied, but the lock release failed: {exc}", code=5)
        if isinstance(exc, OSError):
            raise
        die(f"{exc}{not_applied}", code=5)


def relpath(path: Path, root: Path) -> str:
    try:
        return path.relative_to(root).as_posix()
    except ValueError:
        return str(path)


def root_path(value: str | None) -> Path:
    if value:
        return Path(value).expanduser().resolve()
    return Path.cwd().resolve()


def resolve_under_root(root: Path, value: str, label: str) -> Path:
    raw = Path(value).expanduser()
    candidate = raw if raw.is_absolute() else root / raw
    resolved = candidate.resolve(strict=False)
    if not resolved.is_relative_to(root):
        die(f"{label} is outside workspace root: {value}")
    return resolved


def lexical_under_root(root: Path, value: str, label: str) -> Path:
    raw = Path(value).expanduser()
    candidate = raw if raw.is_absolute() else root / raw
    lexical = Path(os.path.abspath(candidate))
    if not lexical.is_relative_to(root):
        die(f"{label} is outside workspace root: {value}")
    return lexical


ADMISSION_EXIT = 6
KB_DIR = "workspace/kb/"


@functools.cache
def admission_scanner() -> Any:
    return load_script(
        "kb_hygiene_scan",
        Path(__file__).resolve().parent / "kb-hygiene-scan.py",
        GuardError,
    )


def kb_admission_target(root: Path, target: Path) -> str | None:
    """The target's repo-relative path when admission rules apply to it, else None."""
    rel = relpath(target, root)
    if not rel.startswith(KB_DIR) or not admission_scanner().is_kb_content_path(
        rel[len(KB_DIR) :]
    ):
        return None
    return rel


def read_text(path: Path | None) -> str:
    if path is None or not path.is_file():
        return ""
    return path.read_text(encoding="utf-8", errors="replace")


def require_admission(
    root: Path, target: Path, proposed: Path, current: Path | None
) -> None:
    """Refuse a KB write that adds a block-class admission finding."""
    rel = kb_admission_target(root, target)
    if rel is None:
        return
    added = admission_scanner().added_block_findings(
        read_text(current), read_text(proposed), rel
    )
    if added:
        findings = "\n".join(
            f"  {rel}:{row['line']} {row['category']}: {row['message']}"
            for row in added
        )
        die(
            "KB admission refused (kb-template.md -> Writing Conventions):\n"
            f"{findings}\nFix the content and stage it again.",
            code=ADMISSION_EXIT,
        )


def validate_target(root: Path, value: str) -> Path:
    target = resolve_under_root(root, value, "target")
    rel = relpath(target, root)

    for directory in DISALLOWED_DIRS:
        if target == root / directory or target.is_relative_to(root / directory):
            die(f"target is not a durable workspace path: {rel}")

    if rel in ALLOWED_FILES:
        return target

    for directory in ALLOWED_DIRS:
        allowed = root / directory
        if target.is_relative_to(allowed):
            return target

    die(f"target is not managed by workspace-write-guard: {rel}")
    return target


def validate_staged(root: Path, value: str) -> Path:
    staged = resolve_under_root(root, value, "staged")
    tmp_root = root / "workspace" / "tmp"
    if not staged.is_relative_to(tmp_root):
        die(f"staged file must be under workspace/tmp: {relpath(staged, root)}")
    if not staged.is_file():
        die(f"staged file does not exist: {relpath(staged, root)}")
    return staged


def file_state(path: Path) -> dict[str, object]:
    if not path.exists():
        return {
            "exists": False,
            "mtime_ns": "missing",
            "mode": "missing",
            "sha256": "missing",
        }
    if not path.is_file():
        die(f"target is not a regular file: {path}")
    stat = path.stat()
    return {
        "exists": True,
        "mtime_ns": str(stat.st_mtime_ns),
        "mode": format(stat.st_mode & 0o7777, "o"),
        "sha256": sha256_file(path),
    }


def slugify(value: str) -> str:
    slug = re.sub(r"[^A-Za-z0-9._-]+", "-", value.strip())
    slug = slug.strip("-._")
    return slug[:80] or "write"


def staged_path(root: Path, target: Path, skill: str) -> Path:
    tmp_dir = root / "workspace" / "tmp"
    tmp_dir.mkdir(parents=True, exist_ok=True)
    target_slug = slugify(relpath(target, root).replace("/", "-"))
    skill_slug = slugify(skill)
    suffix = target.suffix or ".txt"
    return tmp_dir / f"staged-{skill_slug}-{target_slug}-{time.time_ns()}{suffix}"


def receipt_path(root: Path, value: str) -> Path:
    raw = Path(value).expanduser()
    candidate = raw if raw.is_absolute() else root / raw
    receipt = candidate.parent.resolve() / candidate.name
    if (
        receipt.parent != root / "workspace" / "tmp"
        or not re.fullmatch(r"receipt-.*\.json", receipt.name)
        or (os.path.lexists(receipt) and not stat.S_ISREG(receipt.lstat().st_mode))
    ):
        die(f"receipt must be a regular file workspace/tmp/receipt-*.json: {value}")
    return receipt


def print_preview(root: Path, target: Path, staged: Path, exists: bool) -> None:
    if exists:
        lines = list(diff_lines(root, target, staged))
    else:
        content = text_lines(staged)
        lines = [f"new file: {relpath(target, root)} ({len(content)} lines)\n"]
        lines += content[:PREVIEW_LINES]
        hidden = len(content) - PREVIEW_LINES
        if hidden > 0:
            lines.append(f"... {hidden} more lines in {relpath(staged, root)}\n")
    for line in lines:
        print(line.removesuffix("\n"))
        if not line.endswith("\n"):
            print("\\ No newline at end of file")


def cmd_stage(args: argparse.Namespace) -> None:
    root = root_path(args.root)
    if args.show_diff and args.receipt is None:
        die("--show-diff needs --receipt")
    receipt = receipt_path(root, args.receipt) if args.receipt is not None else None
    if receipt is not None:
        if (root / Path(args.content_file).expanduser()).resolve() == receipt:
            die("receipt and content file are the same path")
        try:
            receipt.unlink(missing_ok=True)
        except OSError as exc:
            die(f"cannot delete the old receipt, do not apply it: {exc}")
    target = validate_target(root, args.target)
    content = resolve_under_root(root, args.content_file, "content file")
    if not content.is_file():
        die(f"content file does not exist: {relpath(content, root)}")

    require_admission(root, target, content, target)
    staged = staged_path(root, target, args.skill)
    shutil.copyfile(content, staged)
    staged_sha256 = sha256_file(staged)
    state = file_state(target)

    output = {
        "mode": "stage",
        "target_path": relpath(target, root),
        "target_abs": str(target),
        "staged": relpath(staged, root),
        "staged_abs": str(staged),
        "staged_sha256": staged_sha256,
        "target": state,
        "diff_command": (
            "python3 .claude/scripts/workspace-write-guard.py diff "
            f"--target {relpath(target, root)} --staged {relpath(staged, root)}"
        ),
    }
    if receipt is None:
        print(json.dumps(output, indent=2, sort_keys=True))
        return
    print(f"receipt: {relpath(receipt, root)}")
    print(f"staged: {output['staged']}")
    if args.show_diff:
        print_preview(root, target, staged, bool(state["exists"]))
    # The receipt allows an apply, so it must not exist before the preview is out.
    sys.stdout.flush()
    # "x" never replaces a receipt that another run just wrote.
    try:
        with receipt.open("x", encoding="utf-8") as handle:
            json.dump(
                {**output, "previewed": args.show_diff}, handle, indent=2, sort_keys=True
            )
    except OSError as exc:
        die(f"cannot write the receipt, run stage again: {exc}")


def text_lines(path: Path) -> list[str]:
    if not path.exists():
        return []
    # Not splitlines(): it also splits at form feeds and U+2028, which end no line in a file.
    with path.open(encoding="utf-8", errors="replace") as handle:
        return list(handle)


def diff_lines(root: Path, target: Path, staged: Path) -> Iterator[str]:
    return difflib.unified_diff(
        text_lines(target),
        text_lines(staged),
        fromfile=relpath(target, root),
        tofile=relpath(staged, root),
    )


def cmd_diff(args: argparse.Namespace) -> None:
    root = root_path(args.root)
    target = validate_target(root, args.target)
    staged = validate_staged(root, args.staged)
    sys.stdout.writelines(diff_lines(root, target, staged))


def states_match(
    state: dict[str, object], expected_mtime_ns: str, expected_sha256: str
) -> bool:
    return state["mtime_ns"] == expected_mtime_ns and state["sha256"] == expected_sha256


def require_staged_sha(staged: Path, expected_sha256: str, root: Path) -> None:
    if sha256_file(staged) != expected_sha256:
        die(
            "Staged file changed after review; "
            f"staged file preserved at {relpath(staged, root)}; rerun stage",
            code=3,
        )


def positive_int(value: str) -> int:
    parsed = int(value)
    if parsed <= 0:
        raise argparse.ArgumentTypeError("value must be greater than zero")
    return parsed


def fsync_file(path: Path) -> None:
    # Windows rejects fsync on a read-only handle with EBADF, so open for update there.
    with path.open("r+b" if sys.platform == "win32" else "rb") as handle:
        os.fsync(handle.fileno())


def read_receipt(receipt: Path) -> tuple[str, str, str, str, str]:
    if not receipt.is_file():
        die(f"receipt does not exist: {receipt.name}")
    try:
        data = json.loads(receipt.read_text(encoding="utf-8"))
    except OSError as exc:
        die(f"cannot read the receipt: {exc}")
    except ValueError as exc:
        die(f"receipt is not valid JSON: {receipt.name}: {exc}")
    if not isinstance(data, dict):
        die(f"receipt is not a JSON object: {receipt.name}")
    if data.get("previewed") is not True:
        die("receipt has no preview; run stage with --show-diff")
    state = data.get("target")
    if not isinstance(state, dict):
        state = {}
    fields = {
        "target_path": data.get("target_path"),
        "staged": data.get("staged"),
        "target.mtime_ns": state.get("mtime_ns"),
        "target.sha256": state.get("sha256"),
        "staged_sha256": data.get("staged_sha256"),
    }
    missing = [name for name, value in fields.items() if not isinstance(value, str)]
    if missing:
        die(f"receipt lacks {', '.join(missing)}: {receipt.name}")
    return tuple(fields.values())


def receipt_arg(args: argparse.Namespace) -> Path | None:
    # Callers that build their own Namespace may leave the option out.
    value = getattr(args, "receipt", None)
    return receipt_path(root_path(args.root), value) if value is not None else None


def apply_inputs(args: argparse.Namespace) -> tuple[str, str, str, str, str]:
    """Target, staged path and the three expected values, from the receipt or the options."""

    def names(given: bool) -> str:
        return ", ".join(
            f"--{option.replace('_', '-')}"
            for option in APPLY_OPTIONS
            if (getattr(args, option) is not None) is given
        )

    receipt = receipt_arg(args)
    if receipt is not None:
        if names(given=True):
            die(f"--receipt cannot be combined with {names(given=True)}")
        return read_receipt(receipt)
    if names(given=False):
        die(f"--receipt or these options are required: {names(given=False)}")
    return (
        args.target,
        args.staged,
        args.expected_mtime_ns,
        args.expected_sha256,
        args.expected_staged_sha256,
    )


def discard_receipt(args: argparse.Namespace) -> None:
    """Drop a used receipt while the lock is still held, because the release can fail.

    A receipt for a new file that stays could write the file again after someone deletes it.
    """
    with contextlib.suppress(OSError, GuardError):
        receipt = receipt_arg(args)
        if receipt is not None:
            receipt.unlink()


def cmd_apply(args: argparse.Namespace) -> None:
    root = root_path(args.root)
    target_arg, staged_arg, expected_mtime_ns, expected_sha256, expected_staged_sha256 = (
        apply_inputs(args)
    )
    target = validate_target(root, target_arg)
    staged = validate_staged(root, staged_arg)
    kb_admission_target(root, target)  # load the scanner before the target is claimed
    nonce = f"{os.getpid()}-{time.time_ns()}"
    target.parent.mkdir(parents=True, exist_ok=True)
    tmp_target = target.parent / f".{target.name}.tmp-{nonce}"
    backup = target.parent / f".{target.name}.write-backup-{nonce}"
    claimed = False
    published_identity: tuple[int, int] | None = None

    def restore_backup() -> str:
        if not claimed or not backup.exists():
            return ""
        if target.exists():
            return f"; original preserved at {relpath(backup, root)}"
        try:
            os.link(backup, target)
            fsync_dir(target.parent)
            backup.unlink()
            fsync_dir(target.parent)
            return ""
        except OSError:
            if os.path.lexists(target):
                return f"; original preserved at {relpath(backup, root)}"
        try:
            os.rename(backup, target)
        except OSError:
            return f"; original preserved at {relpath(backup, root)}"
        with contextlib.suppress(OSError):
            fsync_dir(target.parent)
        return ""

    try:
        with reported_lock(root, 5000, f"; staged file preserved at {relpath(staged, root)}"):
            try:
                require_staged_sha(staged, expected_staged_sha256, root)
                shutil.copyfile(staged, tmp_target)
                current = file_state(target)
                mode = (
                    int(str(current["mode"]), 8)
                    if current["exists"]
                    else staged.stat().st_mode & 0o7777
                )
                os.chmod(tmp_target, mode)
                fsync_file(tmp_target)
                if sha256_file(tmp_target) != expected_staged_sha256:
                    die("Staged file changed while copying; staged file preserved", code=3)

                if current["exists"]:
                    os.rename(target, backup)
                    claimed = True
                    claimed_state = file_state(backup)
                    if not states_match(
                        claimed_state, expected_mtime_ns, expected_sha256
                    ):
                        die(
                            "Target changed while drafting; "
                            f"staged file preserved at {relpath(staged, root)}",
                            code=3,
                        )
                elif not states_match(
                    current, expected_mtime_ns, expected_sha256
                ):
                    die(
                        "Target changed while drafting; "
                        f"staged file preserved at {relpath(staged, root)}",
                        code=3,
                    )

                require_admission(root, target, tmp_target, backup if claimed else None)

                try:
                    tmp_stat = tmp_target.stat()
                    published_identity = (tmp_stat.st_dev, tmp_stat.st_ino)
                    os.link(tmp_target, target)
                except FileExistsError:
                    die(
                        "Target was recreated while applying; "
                        f"staged file preserved at {relpath(staged, root)}",
                        code=5,
                    )
                stat = target.stat()
                if (stat.st_dev, stat.st_ino) != published_identity:
                    die("Published target was replaced while applying", code=5)
                if sha256_file(target) != expected_staged_sha256:
                    die("Published target changed while applying", code=5)
                fsync_dir(target.parent)
                if backup.exists():
                    backup.unlink()
                    fsync_dir(target.parent)
            except GuardError as exc:
                with contextlib.suppress(OSError):
                    if published_identity is not None and target.exists():
                        stat = target.stat()
                        if (stat.st_dev, stat.st_ino) == published_identity:
                            target.unlink()
                note = restore_backup()
                die(f"{exc}{note}", code=exc.code)
            except OSError as exc:
                note = restore_backup()
                die(
                    f"Apply failed: {exc}; staged file preserved at {relpath(staged, root)}{note}",
                    code=5,
                )
            discard_receipt(args)
    except OSError as exc:
        die(f"Apply failed: {exc}; staged file preserved at {relpath(staged, root)}", code=5)
    finally:
        if tmp_target.exists():
            tmp_target.unlink()

    output = {
        "applied": True,
        "target": relpath(target, root),
        "target_abs": str(target),
        "staged": relpath(staged, root),
        "target_state": file_state(target),
    }
    print(json.dumps(output, indent=2, sort_keys=True))


def cmd_apply_move_unlocked(args: argparse.Namespace) -> dict[str, object]:  # noqa: C901 - one branch per move precondition and recovery step
    root = root_path(args.root)
    source = validate_target(root, args.target)
    destination = validate_target(root, args.destination)
    staged = validate_staged(root, args.staged)
    current = file_state(source)
    if not current["exists"]:
        die(
            f"Source does not exist; staged file preserved at {relpath(staged, root)}",
            code=3,
        )
    if not states_match(current, args.expected_mtime_ns, args.expected_sha256):
        die(
            "Target changed while drafting; "
            f"staged file preserved at {relpath(staged, root)}",
            code=3,
        )
    if destination.exists():
        die(
            "Destination already exists; "
            f"staged file preserved at {relpath(staged, root)}",
            code=4,
        )

    require_admission(
        root, destination, staged, source if kb_admission_target(root, source) else None
    )
    destination.parent.mkdir(parents=True, exist_ok=True)
    nonce = f"{os.getpid()}-{time.time_ns()}"
    tmp_destination = destination.parent / f".{destination.name}.tmp-{nonce}"
    backup_source = source.parent / f".{source.name}.move-backup-{nonce}"
    recovery_source = (
        root / "workspace" / "tmp" / f"move-recovery-{nonce}{source.suffix}"
    )
    rollback_path = (
        root / "workspace" / "tmp" / f"move-rollback-{nonce}{destination.suffix}"
    )
    destination_created = False
    destination_identity: tuple[int, int] | None = None
    source_moved = False
    restored = False
    preserve_backup = False
    committed = False
    staged_sha256 = sha256_file(staged)
    source_mode = int(str(current["mode"]), 8)
    raw_preserve_mtime_ns = getattr(args, "preserve_mtime_ns", None)
    preserve_mtime_ns = (
        None if raw_preserve_mtime_ns is None else int(raw_preserve_mtime_ns)
    )

    def path_is_created_destination(path: Path) -> bool:
        if not destination_created or destination_identity is None:
            return False
        try:
            stat = path.stat()
            return (
                (stat.st_dev, stat.st_ino) == destination_identity
                and (stat.st_mode & 0o7777) == source_mode
                and sha256_file(path) == staged_sha256
            )
        except OSError:
            return False

    def created_destination_is_intact() -> bool:
        return path_is_created_destination(destination)

    def restore_source() -> tuple[bool, bool]:
        if source.exists():
            return False, False
        candidate = backup_source if backup_source.exists() else recovery_source
        if not candidate.exists():
            return False, False
        try:
            os.link(candidate, source)
        except OSError:
            if not candidate.is_dir():
                return False, False
            try:
                shutil.copytree(candidate, source)
                fsync_dir(source.parent)
            except OSError:
                return False, False
            return True, True
        try:
            fsync_dir(source.parent)
        except OSError:
            return False, False
        return True, False

    def rollback_destination() -> tuple[bool, Path | None]:
        if not destination_created:
            return False, None
        try:
            os.rename(destination, rollback_path)
        except OSError:
            return False, None
        try:
            fsync_dir(destination.parent)
            if rollback_path.parent != destination.parent:
                fsync_dir(rollback_path.parent)
        except OSError:
            return False, rollback_path
        return True, rollback_path

    def abort(message: str, code: int) -> None:
        nonlocal preserve_backup, restored
        restored, preserve_backup = restore_source()
        destination_rolled_back, displaced_destination = rollback_destination()
        recovery_note = ""
        if source_moved and (not restored or preserve_backup):
            preserved = backup_source if backup_source.exists() else recovery_source
            recovery_note = f"; original preserved at {relpath(preserved, root)}"
        destination_note = ""
        if displaced_destination is not None:
            destination_note = (
                "; rolled-back destination preserved at "
                f"{relpath(displaced_destination, root)}"
            )
        elif (
            destination_created and not destination_rolled_back and destination.exists()
        ):
            destination_note = (
                f"; destination preserved at {relpath(destination, root)}"
            )
        raise GuardError(
            f"{message}; staged file preserved at {relpath(staged, root)}"
            f"{recovery_note}{destination_note}",
            code,
        )

    try:
        shutil.copyfile(staged, tmp_destination)
        os.chmod(tmp_destination, source_mode)
        # `month-efforts.sh` reads an effort's terminal
        # month off the doc mtime, so a pure relocation must not re-date it.
        if preserve_mtime_ns is not None:
            os.utime(tmp_destination, ns=(preserve_mtime_ns, preserve_mtime_ns))
        fsync_file(tmp_destination)
        stat = tmp_destination.stat()
        destination_identity = (stat.st_dev, stat.st_ino)
        os.link(tmp_destination, destination)
        destination_created = True
        fsync_dir(destination.parent)
        tmp_destination.unlink()
        fsync_dir(destination.parent)
        if not created_destination_is_intact():
            abort("Destination changed while moving", 5)

        os.rename(source, backup_source)
        source_moved = True
        fsync_dir(source.parent)
        try:
            backup_state = file_state(backup_source)
        except GuardError as exc:
            abort(str(exc), exc.code)
        if (
            not states_match(backup_state, args.expected_mtime_ns, args.expected_sha256)
            or int(str(backup_state["mode"]), 8) != source_mode
        ):
            abort("Target changed while moving", 3)

        shutil.copy2(backup_source, recovery_source)
        fsync_file(recovery_source)
        fsync_dir(recovery_source.parent)
        try:
            backup_state = file_state(backup_source)
        except GuardError as exc:
            abort(str(exc), exc.code)
        if (
            not states_match(backup_state, args.expected_mtime_ns, args.expected_sha256)
            or int(str(backup_state["mode"]), 8) != source_mode
        ):
            abort("Target changed while preserving recovery copy", 3)

        if source.exists():
            abort("Source path was recreated while moving", 5)
        if not created_destination_is_intact():
            abort("Destination changed while moving", 5)

        backup_source.unlink()
        fsync_dir(source.parent)
        if source.exists():
            abort("Source path was recreated while committing move", 5)
        if not created_destination_is_intact():
            abort("Destination changed while committing move", 5)
        committed = True
    except FileExistsError:
        abort("Destination already exists", 4)
    except OSError as exc:
        abort(f"Move failed: {exc}", 5)
    finally:
        if tmp_destination.exists():
            tmp_destination.unlink()
        if (committed or (restored and not preserve_backup)) and backup_source.exists():
            backup_source.unlink()
        if (
            committed or (restored and not preserve_backup)
        ) and recovery_source.exists():
            recovery_source.unlink()

    return {
        "applied": True,
        "source": relpath(source, root),
        "destination": relpath(destination, root),
        "staged": relpath(staged, root),
        "destination_state": file_state(destination),
    }


def cmd_apply_move(args: argparse.Namespace) -> None:
    root = root_path(args.root)
    move_args = argparse.Namespace(
        root=args.root,
        destination=args.destination,
        **dict(zip(APPLY_OPTIONS, apply_inputs(args), strict=True)),
    )
    staged = validate_staged(root, move_args.staged)
    with reported_lock(root, 5000, f"; staged file preserved at {relpath(staged, root)}"):
        require_staged_sha(staged, move_args.expected_staged_sha256, root)
        output = cmd_apply_move_unlocked(move_args)
        discard_receipt(args)
    print(json.dumps(output, indent=2, sort_keys=True))


def cmd_move_existing(args: argparse.Namespace) -> None:
    root = root_path(args.root)
    lexical_source = lexical_under_root(root, args.target, "target")
    source = validate_target(root, args.target)
    destination = validate_target(root, args.destination)
    try:
        with reported_lock(root, args.lock_timeout_ms):
            try:
                source_mode = lexical_source.lstat().st_mode
            except OSError as exc:
                die(
                    f"Source cannot be inspected: {relpath(lexical_source, root)}: {exc}",
                    code=3,
                )
            if (
                lexical_source != source
                or not stat.S_ISREG(source_mode)
                or lexical_source.suffix != ".md"
            ):
                die(
                    "Source must be a lexical regular .md file: "
                    f"{relpath(lexical_source, root)}",
                    code=3,
                )
            age_seconds = time.time() - source.stat().st_mtime
            if age_seconds <= args.older_than_days * 86400:
                die(f"Source is not older than {args.older_than_days} days", code=3)
            if destination.exists():
                die(f"Destination already exists: {relpath(destination, root)}", code=4)
            state = file_state(source)
            staged = staged_path(root, source, "archive-existing")
            shutil.copyfile(source, staged)
            move_args = argparse.Namespace(
                root=str(root),
                target=relpath(source, root),
                destination=relpath(destination, root),
                staged=relpath(staged, root),
                expected_mtime_ns=state["mtime_ns"],
                expected_sha256=state["sha256"],
                expected_staged_sha256=sha256_file(staged),
                preserve_mtime_ns=state["mtime_ns"],
            )
            cmd_apply_move_unlocked(move_args)
            staged.unlink(missing_ok=True)
    except OSError as exc:
        die(f"Move failed: {exc}", code=5)
    print(
        json.dumps(
            {
                "moved": True,
                "source": relpath(source, root),
                "destination": relpath(destination, root),
                "destination_state": file_state(destination),
            },
            indent=2,
            sort_keys=True,
        )
    )


def add_apply_options(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--receipt", help="Receipt of a previewed stage; replaces the rest.")
    for option in APPLY_OPTIONS:
        parser.add_argument(f"--{option.replace('_', '-')}")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    stage = sub.add_parser("stage", help="Stage a proposed full-file replacement.")
    stage.add_argument("--root", default=None)
    stage.add_argument("--target", required=True)
    stage.add_argument("--content-file", required=True)
    stage.add_argument("--skill", required=True)
    stage.add_argument("--receipt", help="Write the stage result to this file for apply.")
    stage.add_argument("--show-diff", action="store_true", help="Preview; needs --receipt.")
    stage.set_defaults(func=cmd_stage)

    diff = sub.add_parser(
        "diff", help="Print a unified diff from target to staged file."
    )
    diff.add_argument("--root", default=None)
    diff.add_argument("--target", required=True)
    diff.add_argument("--staged", required=True)
    diff.set_defaults(func=cmd_diff)

    apply = sub.add_parser(
        "apply", help="Apply a staged file if target metadata still matches."
    )
    apply.add_argument("--root", default=None)
    add_apply_options(apply)
    apply.set_defaults(func=cmd_apply)

    apply_move = sub.add_parser(
        "apply-move",
        help="Apply a staged file at a new path without overwriting an existing file.",
    )
    apply_move.add_argument("--root", default=None)
    apply_move.add_argument("--destination", required=True)
    add_apply_options(apply_move)
    apply_move.set_defaults(func=cmd_apply_move)

    move_existing = sub.add_parser(
        "move-existing",
        help="Move an old file without overwriting an existing destination.",
    )
    move_existing.add_argument("--root", default=None)
    move_existing.add_argument("--target", required=True)
    move_existing.add_argument("--destination", required=True)
    move_existing.add_argument("--older-than-days", type=positive_int, required=True)
    move_existing.add_argument("--lock-timeout-ms", type=positive_int, default=5000)
    move_existing.set_defaults(func=cmd_move_existing)

    return parser


def main(argv: list[str]) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        args.func(args)
        return 0
    except GuardError as exc:
        print(str(exc), file=sys.stderr)
        return exc.code


if __name__ == "__main__":
    utf8_stdio()
    raise SystemExit(main(sys.argv[1:]))
