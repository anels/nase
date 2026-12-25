#!/usr/bin/env python3
"""SessionEnd backup hook: snapshot workspace/, validate, publish, retain.

Ported from stop-backup.sh. The .sh entry point stays for hook-dispatch and
handles --detach; everything else lives here.

Exit codes: 0 for success or a deliberate skip (throttled, unchanged, another
run holds the lock), 1 for a failed backup.
"""
from __future__ import annotations

import atexit
import contextlib
import datetime
import hashlib
import json
import os
import re
import secrets
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import traceback
import unicodedata
from collections.abc import Callable, Iterable
from dataclasses import dataclass, field
from pathlib import Path
from typing import NoReturn

HOOK_LABEL = "stop-backup"
ARCHIVE_RE = re.compile(r"nase-backup-(\d{8})-(\d{6})\.zip")
ARCHIVE_NAME_RE = re.compile(r"^nase-backup-\d{8}-\d{6}\.zip$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
DRIVE_RE = re.compile(r"^[A-Za-z]:")
LOCK_RETRY_SECONDS = 1.0


def native_path(raw: str) -> Path:
    """The path the shell meant.

    Under Git Bash, HOME and values in .local-paths are MSYS paths
    (/c/Users/..., /tmp/...), and a native Windows Python would read /tmp as
    C:\\tmp. cygpath knows the real mount, but it refuses a path whose
    intermediate component does not exist (e.g. /tmp/x/..), so convert the
    longest existing prefix and keep the rest lexical.
    """
    if os.name == "nt" and raw.startswith("/") and not raw.startswith("//"):
        # Split the string, not a Path: on Windows Path("/tmp") anchors on the
        # current drive and would turn the MSYS path into "\\tmp".
        parts = raw.split("/")
        for cut in range(len(parts), 1, -1):
            try:
                result = subprocess.run(
                    ["cygpath", "-w", "/".join(parts[:cut])],
                    check=False,
                    capture_output=True,
                    text=True, encoding="utf-8", errors="replace",
                )
            except OSError:
                return Path(raw)
            if result.returncode == 0 and result.stdout.strip():
                return Path(result.stdout.strip()).joinpath(*parts[cut:])
    return Path(raw)


def pid_alive(pid: int) -> bool:
    """True when `pid` is a running process.

    Never use os.kill(pid, 0) on Windows: CPython implements it with
    TerminateProcess, so the liveness probe would kill the owner.
    """
    if pid <= 0:
        return False
    if os.name != "nt":
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False
        except PermissionError:
            return True
        return True
    import ctypes
    from ctypes import wintypes

    access = 0x1000 | 0x100000  # QUERY_LIMITED_INFORMATION | SYNCHRONIZE
    wait_timeout = 0x102
    error_access_denied = 5
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
    kernel32.OpenProcess.restype = wintypes.HANDLE
    kernel32.WaitForSingleObject.argtypes = [wintypes.HANDLE, wintypes.DWORD]
    kernel32.WaitForSingleObject.restype = wintypes.DWORD
    kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    handle = kernel32.OpenProcess(access, False, pid)
    if not handle:
        # Access denied still means the process exists.
        return ctypes.get_last_error() == error_access_denied
    try:
        return kernel32.WaitForSingleObject(handle, 0) == wait_timeout
    finally:
        kernel32.CloseHandle(handle)


def remove_path(path: Path) -> None:
    """Remove a file, symlink or directory; the reclaim mutex has been both."""
    if path.is_dir() and not path.is_symlink():
        shutil.rmtree(path, ignore_errors=True)
    else:
        with contextlib.suppress(OSError):
            path.unlink()


def timestamp() -> str:
    return datetime.datetime.now().astimezone().strftime("%Y-%m-%dT%H:%M:%S")


def resolve_tool(name: str) -> str | None:
    """First PATH entry named `name`, like the shell's `command -v`.

    shutil.which() only sees PATHEXT executables on Windows, while bash also
    finds extensionless scripts (the archiver stubs the tests install). Keep
    the shell's answer so the port and the suites see the same tool.
    """
    for directory in os.environ.get("PATH", "").split(os.pathsep):
        if not directory:
            continue
        candidate = Path(directory) / name
        if candidate.is_file():
            return str(candidate)
        if os.name == "nt":
            for ext in (".exe", ".cmd", ".bat", ".com"):
                alternate = Path(directory) / (name + ext)
                if alternate.is_file():
                    return str(alternate)
    return None


def bash_bin() -> str:
    """The bash that runs this hook, not whatever CreateProcess finds first.

    On Windows, System32\\\\bash.exe is the WSL launcher, and spawning it from
    Python prints "WSL has no installed distributions". The .sh shim exports
    NASE_BASH with its own interpreter.
    """
    return os.environ.get("NASE_BASH") or resolve_tool("bash") or "bash"


def tool_argv(tool: str, *args: str) -> list[str]:
    """argv that runs `tool`; a Windows script stub goes through bash, which owns it."""
    if os.name == "nt" and Path(tool).suffix.lower() not in (".exe", ".cmd", ".bat", ".com"):
        return [bash_bin(), tool, *args]
    return [tool, *args]


def positive_or_none(value: str) -> int | None:
    """`value` as a non-negative int. isdigit() alone also accepts "\u00b2", and int() caps the length."""
    if not value.isdigit():
        return None
    try:
        return int(value)
    except ValueError:
        return None


def name_collisions(names: Iterable[str]) -> list[tuple[str, str]]:
    """Pairs of names that restore-workspace.py refuses to restore side by side."""
    first_with_key: dict[str, str] = {}
    pairs = []
    for name in names:
        key = unicodedata.normalize("NFC", name).casefold()
        first = first_with_key.setdefault(key, name)
        if first != name:
            pairs.append((first, name))
    return pairs


def create_unless_present(create: Callable[[], None]) -> bool:
    """Run `create`; False when its path is already there.

    Windows answers "access denied" for a path that is still being deleted, so
    other errors are retried before they are raised. A missing parent folder is
    raised at once: another run may put its own folder there during the wait.
    """
    deadline = time.monotonic() + LOCK_RETRY_SECONDS
    while True:
        try:
            create()
        except FileExistsError:
            return False
        except FileNotFoundError:
            raise
        except OSError:
            if time.monotonic() >= deadline:
                raise
            time.sleep(0.05)
        else:
            return True


class Backup:
    def __init__(self) -> None:
        self.root = self._root()
        self.status_file = self.root / "workspace/logs/.backup-status"
        self.lock_dir: Path | None = None
        self.lock_pid: Path | None = None
        self.snapshot_dir: Path | None = None
        self.running_mark: Path | None = None
        self._owner_pid = ""

    # --- basics -----------------------------------------------------------
    @staticmethod
    def _root() -> Path:
        value = os.environ.get("NASE_ROOT")
        if value:
            return native_path(value)
        try:
            result = subprocess.run(
                ["git", "rev-parse", "--show-toplevel"], check=False, capture_output=True, text=True, encoding="utf-8", errors="replace"
            )
        except OSError:
            result = None
        if result is not None and result.returncode == 0 and result.stdout.strip():
            return Path(result.stdout.strip())
        print(f"[{HOOK_LABEL}] ERROR: not in a git repo - cannot determine workspace", file=sys.stderr)
        raise SystemExit(1)

    def log_status(self, level: str, message: str) -> None:
        entry = f"{timestamp()} [{level}] {message}"
        print(f"[{HOOK_LABEL}] {entry}")
        if not (self.root / ".nase-restore/transaction.json").exists():
            (self.root / "workspace/logs").mkdir(parents=True, exist_ok=True)
            with open(self.status_file, "a", encoding="utf-8") as handle:
                handle.write(entry + "\n")

    def cleanup(self) -> None:
        if self.lock_pid is not None and self.lock_dir is not None:
            try:
                if self.lock_pid.read_text(encoding="utf-8").strip() == str(os.getpid()):
                    if self.running_mark is not None:
                        self.running_mark.unlink(missing_ok=True)
                    shutil.rmtree(self.lock_dir, ignore_errors=True)
            except OSError:
                pass
        if self.snapshot_dir is not None and self.snapshot_dir.is_dir():
            shutil.rmtree(self.snapshot_dir, ignore_errors=True)

    # --- path validation --------------------------------------------------
    @staticmethod
    def canonicalize(raw: str) -> Path:
        # Expand ~ against HOME like the shell did: native Windows Python would
        # otherwise use USERPROFILE, a different directory when HOME is overridden.
        home = os.environ.get("HOME")
        if home and (raw == "~" or raw.startswith("~/")):
            raw = home + raw[1:]
        return native_path(raw).expanduser().resolve()

    @staticmethod
    def path_key(path: str) -> str:
        # Case-insensitive everywhere: macOS APFS and Windows are, and on a
        # case-sensitive volume this only refuses more targets, never fewer.
        # NFD + casefold, because APFS also folds Unicode normalization and
        # lower() maps neither "ß" to "ss" nor the composed accents.
        return unicodedata.normalize("NFD", path).casefold()

    @staticmethod
    def path_contains(outer: str, inner: str) -> bool:
        outer = Backup.path_key(outer).rstrip("/")
        inner = Backup.path_key(inner).rstrip("/")
        return inner == outer or inner.startswith(outer + "/")

    def validate_target(self, raw: str, target: Path, home: Path, source: Path) -> None:
        key = self.path_key(target.as_posix())
        shown = target.as_posix()
        home_key = self.path_key(home.as_posix())
        denied = {
            "/",
            home_key.rstrip("/"),
            "/Users",
            "/home",
            "/tmp",  # noqa: S108 - a denylist entry for unsafe backup targets, not a temp file
            "/private/tmp",
            "/var",
            "/etc",
            "/usr",
        }
        letters = "abcdefghijklmnopqrstuvwxyz"
        denied |= {f"{d}:" for d in letters}
        denied |= {f"{d}:/" for d in letters}
        denied |= {
            f"{d}:{suffix}"
            for d in letters
            for suffix in ("/users", "/windows", "/program files", "/program files (x86)", "/programdata")
        }
        home_keys = {home.as_posix(), home_key}
        if key in {self.path_key(p) for p in denied} or key in {self.path_key(p) for p in home_keys}:
            self.log_status("ERROR", f"unsafe target path: {raw} (resolves to: {shown})")
            raise SystemExit(1)

        depth_path = key[2:] if DRIVE_RE.match(key) else key
        min_depth = 1 if DRIVE_RE.match(key) else 3
        depth = len([part for part in depth_path.split("/") if part])
        if depth < min_depth:
            self.log_status(
                "ERROR",
                f"target path too shallow (depth {depth}) - refusing: {raw} (resolves to: {shown})",
            )
            raise SystemExit(1)

        for guarded in (home, home.resolve()):
            if self.path_contains(key, guarded.as_posix()):
                self.log_status("ERROR", f"target is ancestor of HOME: {shown}")
                raise SystemExit(1)
        for guarded in (self.root, self.root.resolve()):
            if self.path_contains(key, guarded.as_posix()):
                self.log_status("ERROR", f"target is ancestor of NASE_ROOT: {shown}")
                raise SystemExit(1)
        if self.path_contains(source.as_posix(), key):
            self.log_status(
                "ERROR", f"backup target must be outside workspace/: {raw} (resolves to: {shown})"
            )
            raise SystemExit(1)

    # --- locking ----------------------------------------------------------
    @staticmethod
    def claim_file(path: Path) -> bool:
        def create() -> None:
            # Windows reports an existing folder as PermissionError, and the
            # reclaim mutex of older hooks was a folder.
            if path.is_dir():
                raise FileExistsError(path)
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
            try:
                with os.fdopen(fd, "w", encoding="utf-8") as handle:
                    handle.write(f"{os.getpid()}\n")
            except OSError:
                remove_path(path)
                raise

        return create_unless_present(create)

    def lock_is_stale(self, lock_dir: Path, lock_pid: Path) -> bool:
        self._owner_pid = ""
        with contextlib.suppress(OSError):
            self._owner_pid = lock_pid.read_text(encoding="utf-8").strip()
        if self._owner_pid:
            try:
                owner = int(self._owner_pid)
            except ValueError:
                owner = -1
            if pid_alive(owner):
                return False
            try:
                return lock_pid.read_text(encoding="utf-8").strip() == self._owner_pid
            except OSError:
                return False
        try:
            age = time.time() - lock_dir.stat().st_mtime
        except OSError:
            return False
        return age >= 60

    def _yield_to_other_run(self) -> NoReturn:
        self.log_status("WARNING", "another backup is already in progress - skipping this run")
        raise SystemExit(0)

    def _replace_stale_lock(self, lock_dir: Path, lock_pid: Path, reclaim: Path) -> None:
        if not self.lock_is_stale(lock_dir, lock_pid):
            self._yield_to_other_run()
        if not self.claim_file(reclaim):
            try:
                if time.time() - reclaim.stat().st_mtime >= 60:
                    remove_path(reclaim)
            except OSError:
                pass
            self._yield_to_other_run()
        try:
            if not self.lock_is_stale(lock_dir, lock_pid):
                self._yield_to_other_run()
            self.log_status(
                "WARNING", f"removing stale backup lock (pid={self._owner_pid or 'unknown'})"
            )
            # A failure is raised, because no other run is active and every later run would skip too.
            shutil.rmtree(lock_dir)
            if not self._try_mkdir(lock_dir):
                self._yield_to_other_run()
        finally:
            remove_path(reclaim)

    def acquire_lock(self, target: Path) -> None:
        lock_dir = target / ".backup-lock"
        lock_pid = lock_dir / "pid"
        reclaim = target / ".backup-lock.reclaim"
        made_lock_dir = False
        try:
            if not self._try_mkdir(lock_dir):
                self._replace_stale_lock(lock_dir, lock_pid, reclaim)
            made_lock_dir = True
            try:
                claimed = self.claim_file(lock_pid)
            except FileNotFoundError:
                claimed = False
            if not claimed:
                self._yield_to_other_run()
        except OSError as error:
            if made_lock_dir:
                # Not rmtree: a pid file in it belongs to a run that took the lock over.
                with contextlib.suppress(OSError):
                    lock_dir.rmdir()
            self.log_status("ERROR", f"cannot create the backup lock in {target}: {error}")
            raise SystemExit(1) from error
        self.lock_dir = lock_dir
        self.lock_pid = lock_pid
        self.running_mark = self.root / ".nase-locks/backup-running"
        try:
            self.running_mark.parent.mkdir(parents=True, exist_ok=True)
            self.running_mark.write_text(timestamp(), encoding="utf-8")
        except OSError:
            self.running_mark = None

    @staticmethod
    def _try_mkdir(path: Path) -> bool:
        return create_unless_present(path.mkdir)

    # --- helpers ----------------------------------------------------------
    @staticmethod
    def manifest_sha(path: Path) -> str:
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_BINARY", 0) | getattr(os, "O_NOFOLLOW", 0))
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise OSError("hash input is not a regular file")
            digest = hashlib.sha256()
            with os.fdopen(fd, "rb", closefd=False) as handle:
                for chunk in iter(lambda: handle.read(1024 * 1024), b""):
                    digest.update(chunk)
            return digest.hexdigest()
        finally:
            os.close(fd)

    @staticmethod
    def content_fingerprint(manifest_path: Path) -> str:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest.pop("logs/.backup-status", None)
        payload = json.dumps(manifest, ensure_ascii=False, sort_keys=True).encode("utf-8")
        return hashlib.sha256(payload).hexdigest()

    @staticmethod
    def archive_age(name: str) -> int | None:
        match = ARCHIVE_RE.fullmatch(name)
        if not match:
            return None
        try:
            raw_stamp = match.group(1) + match.group(2)
            stamp = datetime.datetime.strptime(raw_stamp, "%Y%m%d%H%M%S")  # noqa: DTZ007 - local wall-clock name, made aware below
        except ValueError:
            return None
        return int((datetime.datetime.now().astimezone() - stamp.astimezone()).total_seconds())

    def config_get(self, key: str) -> tuple[int, str]:
        cli = Path(__file__).resolve().parent.parent / "scripts/nase_config.py"
        result = subprocess.run(
            [sys.executable, str(cli), "get", "--root", str(self.root), key],
            check=False, capture_output=True,
            text=True, encoding="utf-8", errors="replace",
        )
        return result.returncode, result.stdout.strip()

    @staticmethod
    def local_repo_paths(local_paths: Path) -> list[str]:
        repos: list[str] = []
        try:
            lines = local_paths.read_text(encoding="utf-8", errors="replace").splitlines()
        except OSError:
            return repos
        for line in lines:
            stripped = line.strip()
            if not stripped or stripped.startswith("#") or "=" not in stripped:
                continue
            key, value = stripped.split("=", 1)
            key = key.strip()
            if key in ("backup-target", "validate-trusted-owners") or key.endswith("-ai-attribution"):
                continue
            repos.append(value)
        return repos

    @staticmethod
    def human_size(path: Path) -> str:
        result = subprocess.run(["du", "-sh", str(path)], check=False, capture_output=True, text=True, encoding="utf-8", errors="replace")
        return result.stdout.split("\t", 1)[0].strip()


@dataclass
class Run:
    backup: Backup
    local_paths: Path
    source: Path
    target: Path
    sensitive_scan: Path
    advisory_warned: bool = False
    snapshot_workspace: Path = field(init=False)
    source_manifest: Path = field(init=False)
    post_archive_manifest: Path = field(init=False)
    snapshot_dir: Path = field(init=False)
    source_manifest_sha: str = field(init=False)
    retention: str = field(init=False)
    retention_count: int | None = field(init=False)
    retention_days: int | None = field(init=False)
    retention_cutoff: str | None = field(init=False)
    state_file: Path = field(init=False)
    content_fingerprint: str = field(init=False)
    zip_name: str = field(init=False)
    zip_path: Path = field(init=False)
    local_zip: Path = field(init=False)

    def note_advisory(self, output: str) -> None:
        if "WARN: credential-like" in output and not self.advisory_warned:
            self.advisory_warned = True
            self.backup.log_status(
                "WARNING",
                "credential-like values in workspace were backed up; list them with: bash tests/check-local-sensitive-artifacts.sh --workspace --advisory",
            )


def _prepare(backup: Backup) -> Run | int:
    local_paths = backup.root / ".local-paths"
    if not local_paths.is_file():
        return 0
    target_raw = ""
    try:
        local_paths_text = local_paths.read_text(encoding="utf-8", errors="replace")
    except OSError:
        backup.log_status("ERROR", f"cannot read {local_paths}")
        return 1
    for line in local_paths_text.splitlines():
        match = re.match(r"^\s*backup-target\s*=\s*(.*)$", line)
        if match:
            target_raw = match.group(1).strip()
            break
    if not target_raw:
        backup.log_status("ERROR", f"backup target path is empty in {local_paths}")
        return 1

    home = native_path(os.environ.get("HOME", "~"))
    source = backup.root / "workspace"
    target = backup.canonicalize(target_raw)
    backup.validate_target(target_raw, target, home, source)

    if not source.is_dir() or not ((source / "context.md").is_file() or (source / "kb").is_dir()):
        backup.log_status(
            "ERROR",
            "source workspace/ is missing or empty (no context.md and no kb/) - aborting to protect backup",
        )
        return 1

    sensitive_scan = backup.root / "tests/check-local-sensitive-artifacts.sh"
    if not sensitive_scan.is_file():
        backup.log_status(
            "ERROR", "workspace security preflight is missing: tests/check-local-sensitive-artifacts.sh"
        )
        return 1

    try:
        target.mkdir(parents=True, exist_ok=True)
    except OSError:
        backup.log_status("ERROR", f"cannot create target directory: {target}")
        return 1

    backup.acquire_lock(target)
    return Run(
        backup=backup,
        local_paths=local_paths,
        source=source,
        target=target,
        sensitive_scan=sensitive_scan,
    )


def _commit_summary(run: Run) -> None:
    backup = run.backup
    # --- commit summary ---------------------------------------------------
    commit_date = datetime.datetime.now().astimezone().date().strftime("%Y-%m-%d")
    commit_log = backup.root / f"workspace/logs/{commit_date}.md"
    repos = backup.local_repo_paths(run.local_paths)
    commits = ""
    commit_hashes = ""
    for repo in repos:
        if not repo:
            continue
        repo_path = native_path(repo)
        if not repo_path.is_dir():
            backup.log_status(
                "WARNING", f"configured repo path not found, skipping commit summary: {repo_path}"
            )
            continue
        result = subprocess.run(
            tool_argv(
                resolve_tool("git") or "git",
                "-C",
                str(repo_path),
                "log",
                "--since=midnight",
                "--format=%H %s",
                "--branches",
            ),
            check=False,
            capture_output=True,
            text=True, encoding="utf-8", errors="replace",
        )
        repo_log = result.stdout if result.returncode == 0 else ""
        if not repo_log.strip():
            continue
        scan = subprocess.run(
            [bash_bin(), str(run.sensitive_scan), "--stdin"], check=False, input=repo_log, capture_output=True, text=True, encoding="utf-8", errors="replace"
        )
        if scan.returncode != 0:
            backup.log_status("WARNING", "skipped a commit summary containing a credential-like value")
            continue
        repo_name = repo_path.name
        display = []
        hashes = []
        for line in repo_log.splitlines():
            parts = line.split(" ", 1)
            if not parts:
                continue
            hashes.append(parts[0])
            rest = re.sub(r"^[^ ]+ ?", "", line, count=1)
            display.append(f"{parts[0][:7]} {rest}")
        commits += f"**[{repo_name}]**\n" + "\n".join(display) + "\n"
        commit_hashes += "\n".join(hashes) + "\n"
    if commits:
        fingerprint = ",".join(sorted({h for h in commit_hashes.split() if h}))
        append_py = backup.root / ".claude/scripts/commit-log-append.py"
        result = subprocess.run(
            [sys.executable, str(append_py), "--root", str(backup.root), "--date", commit_date],
            check=False, input=f"{fingerprint}\n{commits}",
            capture_output=True,
            text=True, encoding="utf-8", errors="replace",
        )
        append_result = result.stdout.strip() if result.returncode == 0 else ""
        if append_result == "appended":
            print(f"[{HOOK_LABEL}] appended commit summary in {commit_log}")
        elif append_result == "unchanged":
            print(f"[{HOOK_LABEL}] commit summary unchanged - skipping")
        else:
            backup.log_status("WARNING", f"commit summary append failed: {commit_log}")


def _throttle(run: Run) -> int | None:
    backup = run.backup
    # --- throttle ---------------------------------------------------------
    min_interval = 30
    if (backup.root / "workspace/config.md").is_file():
        rc, value = backup.config_get("backup_min_interval_minutes")
        value = value.replace(" ", "")
        if rc == 0:
            if value:
                configured = positive_or_none(value)
                if configured is not None:
                    min_interval = configured
                else:
                    backup.log_status(
                        "WARNING",
                        f"invalid backup_min_interval_minutes '{value}' - using default 30",
                    )
        elif rc == 4:
            backup.log_status(
                "WARNING",
                "backup_min_interval_minutes is ambiguous in workspace/config.md (conflicting values, a repeated heading, or an unclosed comment or code fence) - using default 30",
            )
        elif rc == 5:
            backup.log_status(
                "WARNING",
                "workspace/config.md is unreadable or not valid UTF-8, so backup_min_interval_minutes was not read - using default 30",
            )
        elif rc == 6:
            backup.log_status(
                "WARNING",
                "backup_min_interval_minutes is set outside the top level of workspace/config.md (top-level keys must precede the first ## heading) and was ignored - using default 30",
            )
        elif rc != 3:
            backup.log_status(
                "WARNING",
                f"nase_config.py failed (exit {rc}), so backup_min_interval_minutes was not read - using default 30",
            )
    if min_interval > 0:
        archives = sorted(run.target.glob("nase-backup-*.zip"))
        if archives:
            newest = archives[-1]
            if newest.is_file() and not newest.is_symlink():
                age = Backup.archive_age(newest.name)
                if age is not None and 0 <= age < min_interval * 60:
                    backup.log_status(
                        "OK",
                        f"last archive is {age}s old - throttled (backup_min_interval_minutes: {min_interval})",
                    )
                    return 0
    return None


def _preflight(run: Run) -> int | None:
    backup = run.backup
    env = dict(os.environ, NASE_SENSITIVE_SCAN_ROOT=str(backup.root))
    scan = subprocess.run(
        [bash_bin(), str(run.sensitive_scan), "--workspace", "--advisory"],
        check=False, capture_output=True,
        text=True, encoding="utf-8", errors="replace",
        env=env,
    )
    if scan.returncode != 0:
        sys.stderr.write(scan.stdout + scan.stderr)
        backup.log_status("ERROR", "workspace security preflight failed; backup not created")
        return 1
    run.note_advisory(scan.stdout + scan.stderr)
    return None


def _snapshot(run: Run) -> int | None:
    backup = run.backup
    # --- snapshot -----------------------------------------------------------
    tmpdir = native_path(os.environ.get("TMPDIR", "/tmp"))  # noqa: S108 - mirrors the shell's ${TMPDIR:-/tmp}  # mirrors the shell's ${TMPDIR:-/tmp}
    for stale in tmpdir.glob("nase-backup.*"):
        if stale.is_symlink() or not (stale / "workspace").is_dir():
            continue
        try:
            if time.time() - stale.stat().st_mtime <= 1440 * 60:
                continue
        except OSError:
            continue
        shutil.rmtree(stale, ignore_errors=True)
    try:
        run.snapshot_dir = Path(tempfile.mkdtemp(prefix="nase-backup.", dir=tmpdir))
    except OSError:
        backup.log_status("ERROR", "cannot create local backup snapshot directory")
        return 1
    backup.snapshot_dir = run.snapshot_dir
    run.snapshot_workspace = run.snapshot_dir / "workspace"
    run.source_manifest = run.snapshot_dir / "source-manifest.json"
    run.post_archive_manifest = run.snapshot_dir / "post-archive-manifest.json"
    run.snapshot_workspace.mkdir()

    entries_seen = 0
    copy_failed = False
    for entry in run.source.iterdir():
        if entry.name == "tmp":
            continue
        entries_seen += 1
        try:
            destination = run.snapshot_workspace / entry.name
            if entry.is_symlink():
                os.symlink(os.readlink(entry), destination)
            elif entry.is_dir():
                shutil.copytree(entry, destination, symlinks=True)
            else:
                shutil.copy2(entry, destination, follow_symlinks=False)
        except (OSError, shutil.Error):
            copy_failed = True
    if copy_failed:
        backup.log_status("ERROR", "workspace could not be copied into the private snapshot")
        return 1
    if entries_seen == 0:
        backup.log_status("ERROR", "workspace snapshot is empty; refusing to publish an empty archive")
        return 1

    env = dict(os.environ, NASE_SENSITIVE_SCAN_ROOT=str(run.snapshot_dir))
    scan = subprocess.run(
        [bash_bin(), str(run.sensitive_scan), "--workspace", "--advisory"],
        check=False, capture_output=True,
        text=True, encoding="utf-8", errors="replace",
        env=env,
    )
    if scan.returncode != 0:
        sys.stderr.write(scan.stdout + scan.stderr)
        backup.log_status("ERROR", "private workspace snapshot failed security validation")
        return 1
    run.note_advisory(scan.stdout + scan.stderr)

    if subprocess.run(
        [bash_bin(), str(run.sensitive_scan), "--manifest", str(run.snapshot_workspace), str(run.source_manifest)], check=False
    ).returncode != 0:
        backup.log_status("ERROR", "private workspace snapshot manifest could not be created")
        return 1
    try:
        run.source_manifest_sha = Backup.manifest_sha(run.source_manifest)
    except OSError:
        backup.log_status("ERROR", "private workspace snapshot manifest could not be bound")
        return 1
    _warn_about_collisions(run)
    return None


def _warn_about_collisions(run: Run) -> None:
    collisions = name_collisions(
        path.relative_to(run.snapshot_workspace).as_posix()
        for path in sorted(run.snapshot_workspace.rglob("*"))
    )
    if collisions:
        first, second = collisions[0]
        run.backup.log_status(
            "WARNING",
            f"{len(collisions)} pair(s) of names differ only in case or Unicode form, first {first!r} and {second!r} - restore will refuse this backup until one is renamed",
        )


def _retention_config(run: Run) -> None:
    backup = run.backup
    # --- retention config ---------------------------------------------------
    run.retention = "count:100"
    retention_skip = ""
    if (backup.root / "workspace/config.md").is_file():
        rc, value = backup.config_get("backup_retention")
        value = value.replace(" ", "")
        if rc == 0:
            if value:
                run.retention = value
        elif rc == 4:
            retention_skip = "backup_retention is ambiguous in workspace/config.md (conflicting values, a repeated heading, or an unclosed comment or code fence)"
        elif rc == 5:
            retention_skip = "workspace/config.md is unreadable or not valid UTF-8, so backup_retention was not read"
        elif rc == 6:
            retention_skip = "backup_retention is set outside the top level of workspace/config.md (top-level keys must precede the first ## heading)"
        elif rc != 3:
            retention_skip = f"nase_config.py failed (exit {rc}), so backup_retention was not read"
    if retention_skip:
        backup.log_status("WARNING", f"{retention_skip} - retention cleanup skipped for this run")
        run.retention = ""
    run.retention_count = None
    run.retention_days = None
    invalid_clause = ""
    for clause in run.retention.split(","):
        if not clause:
            continue
        clause_type, _, clause_value = clause.partition(":")
        amount = positive_or_none(clause_value)
        if not amount:
            invalid_clause = clause
            continue
        if clause_type == "count":
            run.retention_count = amount
        elif clause_type == "days":
            run.retention_days = amount
        else:
            invalid_clause = clause
    if invalid_clause:
        backup.log_status("WARNING", f"invalid retention clause '{invalid_clause}' - ignored")
    if not retention_skip and run.retention_count is None and run.retention_days is None:
        backup.log_status(
            "WARNING", f"no usable retention clause in '{run.retention}' - retention cleanup skipped for this run"
        )
    run.retention_cutoff = None
    if run.retention_days:
        try:
            run.retention_cutoff = (
                datetime.datetime.now().astimezone().date() - datetime.timedelta(days=run.retention_days)
            ).strftime("%Y%m%d")
        except OverflowError:
            run.retention_cutoff = "00000000"


def _dedup(run: Run) -> int | None:
    backup = run.backup
    # --- dedup --------------------------------------------------------------
    run.state_file = backup.root / ".nase-backup-state"
    try:
        run.content_fingerprint = Backup.content_fingerprint(run.source_manifest)
    except (OSError, json.JSONDecodeError):
        backup.log_status(
            "ERROR", "private workspace snapshot content fingerprint could not be computed"
        )
        return 1
    last_fingerprint = last_archive = last_archive_sha = ""
    if run.state_file.is_file():
        seen: set[str] = set()
        try:
            state_text = run.state_file.read_text(encoding="utf-8", errors="replace")
        except OSError:
            state_text = ""
        for line in state_text.splitlines():
            for prefix, slot in (
                ("last-content-fingerprint=", "last_fingerprint"),
                ("last-archive=", "last_archive"),
                ("last-archive-sha256=", "last_archive_sha"),
            ):
                if line.startswith(prefix) and slot not in seen:
                    seen.add(slot)
                    if slot == "last_fingerprint":
                        last_fingerprint = line.split("=", 1)[1]
                    elif slot == "last_archive":
                        last_archive = line.split("=", 1)[1]
                    else:
                        last_archive_sha = line.split("=", 1)[1]
    survives = False
    if (
        ARCHIVE_NAME_RE.match(last_archive)
        and SHA256_RE.match(last_archive_sha)
        and (run.target / last_archive).is_file()
        and not (run.target / last_archive).is_symlink()
    ):
        try:
            survives = Backup.manifest_sha(run.target / last_archive) == last_archive_sha
        except OSError:
            survives = False
        if survives and run.retention_days:
            archive_date = last_archive[12:20]
            if not run.retention_cutoff or not archive_date or int(archive_date) < int(run.retention_cutoff):
                survives = False
    if last_fingerprint and last_fingerprint == run.content_fingerprint and survives:
        backup.log_status("OK", f"workspace unchanged since last archive - skipped ({last_archive} retained)")
        return 0
    return None


def _archive(run: Run) -> int | None:
    backup = run.backup
    # --- archive name -------------------------------------------------------
    run.zip_name = ""
    run.zip_path = run.target / "unset.zip"
    for attempt in range(3):
        run.zip_name = f"nase-backup-{datetime.datetime.now().astimezone().strftime('%Y%m%d-%H%M%S')}.zip"
        run.zip_path = run.target / run.zip_name
        if not run.zip_path.exists() and not run.zip_path.is_symlink():
            break
        if attempt == 2:
            backup.log_status("ERROR", "could not allocate a collision-free backup name")
            return 1
        time.sleep(1)
    run.local_zip = run.snapshot_dir / run.zip_name

    # --- archive ------------------------------------------------------------
    seven_zip = resolve_tool("7z")
    zip_tool = resolve_tool("zip")
    if seven_zip:
        rc = subprocess.run(
            tool_argv(
                seven_zip,
                "a",
                "-tzip",
                "-mx=1",
                "-snl",
                "-bso0",
                "-bsp0",
                str(run.local_zip),
                ".",
                "-x!tmp",
            ),
            check=False,
            cwd=run.snapshot_workspace,
        ).returncode
    elif zip_tool:
        rc = subprocess.run(
            tool_argv(zip_tool, "-qry", str(run.local_zip), ".", "-x", "tmp/*"),
            check=False,
            cwd=run.snapshot_workspace,
        ).returncode
    else:
        backup.log_status("ERROR", "neither 7z nor zip found - install one for backups")
        return 1
    if rc != 0:
        backup.log_status("ERROR", f"archive tool failed (exit {rc}) - backup not created")
        return 1
    try:
        current_manifest_sha = Backup.manifest_sha(run.source_manifest)
    except OSError:
        current_manifest_sha = ""
    if current_manifest_sha != run.source_manifest_sha:
        backup.log_status(
            "ERROR", "private workspace snapshot authority changed during archive creation"
        )
        return 1
    if (
        subprocess.run(
            [
                bash_bin(),
                str(run.sensitive_scan),
                "--manifest",
                str(run.snapshot_workspace),
                str(run.post_archive_manifest),
            ], check=False
        ).returncode
        != 0
        or run.source_manifest.read_bytes() != run.post_archive_manifest.read_bytes()
    ):
        backup.log_status("ERROR", "private workspace snapshot changed during archive creation")
        return 1
    scan = subprocess.run(
        [bash_bin(), str(run.sensitive_scan), "--archive", str(run.local_zip), str(run.source_manifest), "--advisory"],
        check=False, capture_output=True,
        text=True, encoding="utf-8", errors="replace",
    )
    if scan.returncode != 0:
        sys.stderr.write(scan.stdout + scan.stderr)
        backup.log_status(
            "ERROR", "local backup snapshot failed security validation; backup not published"
        )
        return 1
    run.note_advisory(scan.stdout + scan.stderr)

    for partial in run.target.glob(".nase-backup-*.partial"):
        try:
            if partial.is_file() and time.time() - partial.stat().st_mtime > 60 * 60:
                partial.unlink()
        except OSError:
            pass
    return None


def _publish(run: Run) -> int | None:
    backup = run.backup
    # --- publish ------------------------------------------------------------
    try:
        local_sha = Backup.manifest_sha(run.local_zip)
        partial_path = run.target / f".nase-backup-{secrets.token_hex(6)}.partial"
        source_fd = os.open(
            run.local_zip,
            os.O_RDONLY | getattr(os, "O_BINARY", 0) | getattr(os, "O_NOFOLLOW", 0),
        )
        partial_fd = None
        try:
            partial_fd = os.open(
                partial_path,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_BINARY", 0),
                0o600,
            )
            with os.fdopen(source_fd, "rb", closefd=False) as src, os.fdopen(
                partial_fd, "wb", closefd=False
            ) as dst:
                shutil.copyfileobj(src, dst, 1024 * 1024)
                dst.flush()
                os.fsync(dst.fileno())
            os.close(partial_fd)
            partial_fd = None
            # Before the rename, so that a bad copy never gets the name of a backup.
            published_sha = ""
            with contextlib.suppress(OSError):
                published_sha = Backup.manifest_sha(partial_path)
            if published_sha and published_sha != local_sha:
                raise OSError("the copy does not match the local archive")
            if os.path.lexists(run.zip_path):
                raise FileExistsError(run.zip_path)
            os.rename(partial_path, run.zip_path)
        except Exception:
            with contextlib.suppress(OSError):
                partial_path.unlink()
            raise
        finally:
            os.close(source_fd)
            if partial_fd is not None:
                os.close(partial_fd)
        try:
            dir_fd = os.open(run.target, os.O_RDONLY)
            try:
                os.fsync(dir_fd)
            finally:
                os.close(dir_fd)
        except OSError:
            pass
    except OSError as error:
        backup.log_status("ERROR", f"validated backup snapshot could not be published: {error}")
        return 1

    backup.log_status("OK", f"created {run.zip_name} ({Backup.human_size(run.zip_path)})")
    if not published_sha:
        backup.log_status(
            "WARNING", "could not verify published backup fingerprint - next run will re-archive"
        )
        return 0
    try:
        tmp_state = run.state_file.with_suffix(".tmp")
        tmp_state.write_text(
            f"last-content-fingerprint={run.content_fingerprint}\n"
            f"last-archive={run.zip_name}\n"
            f"last-archive-sha256={published_sha}\n",
            encoding="utf-8",
        )
        os.replace(tmp_state, run.state_file)
    except OSError:
        backup.log_status(
            "WARNING", "could not record backup fingerprint - next run will re-archive"
        )
    return None


def _remove_old_backup(backup: Backup, archive: Path) -> bool:
    try:
        archive.unlink(missing_ok=True)
    except OSError:
        backup.log_status("WARNING", f"could not remove old backup {archive.name}")
        return False
    return True


def _retention(run: Run) -> int | None:
    backup = run.backup
    # --- retention ------------------------------------------------------------
    backups = []
    for candidate in sorted(run.target.glob("nase-backup-*.zip")):
        if not candidate.exists() and not candidate.is_symlink():
            continue
        if not ARCHIVE_NAME_RE.match(candidate.name):
            continue
        backups.append(candidate)
    deleted = 0
    undeletable: set[Path] = set()
    if (run.retention_count or run.retention_days) and backups:
        new_bytes = run.zip_path.stat().st_size
        largest = 0
        for candidate in backups:
            try:
                largest = max(largest, candidate.stat().st_size)
            except OSError:
                continue
        if new_bytes * 2 < largest:
            backup.log_status(
                "WARNING",
                f"{run.zip_name} is {new_bytes} bytes, under half of the largest kept archive ({largest} bytes) - retention cleanup skipped; check workspace/ for lost files, then move the larger archives out of {run.target} to resume cleanup",
            )
            return 0
    if run.retention_days:
        kept = []
        for candidate in backups:
            date_part = candidate.name[12:20]
            if date_part and int(date_part) < int(run.retention_cutoff) and candidate.name != run.zip_name:
                if _remove_old_backup(backup, candidate):
                    deleted += 1
                    continue
                undeletable.add(candidate)
            kept.append(candidate)
        backups = kept
    if run.retention_count is not None and len(backups) > run.retention_count:
        to_delete = len(backups) - run.retention_count
        for candidate in backups[:to_delete]:
            if candidate.name == run.zip_name or candidate in undeletable:
                continue
            if _remove_old_backup(backup, candidate):
                deleted += 1
    if deleted:
        backup.log_status("OK", f"retention cleanup: removed {deleted} old backup(s) (policy: {run.retention})")
    return None


PHASES = (
    _commit_summary,
    _throttle,
    _preflight,
    _snapshot,
    _retention_config,
    _dedup,
    _archive,
    _publish,
    _retention,
)


def main() -> int:
    for stream in (sys.stdout, sys.stderr):
        with contextlib.suppress(AttributeError, OSError):
            stream.reconfigure(encoding="utf-8", errors="replace")
    backup = Backup()
    atexit.register(backup.cleanup)

    phase_name = "prepare"
    try:
        run = _prepare(backup)
        if isinstance(run, int):
            return run
        for phase in PHASES:
            phase_name = phase.__name__.removeprefix("_")
            code = phase(run)
            if code is not None:
                return code
    except Exception as error:
        with contextlib.suppress(OSError):
            traceback.print_exc()
        try:
            backup.log_status("ERROR", f"backup failed in {phase_name}: {type(error).__name__}")
        except Exception:
            traceback.print_exc()
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
