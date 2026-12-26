#!/usr/bin/env python3
"""Check that a change's tests flip: fail with the product files at base, pass at head.

run      copy the work tree twice, put the product files back to --base in one copy, run CMD
         in both. Exit 0 flipped, 1 not flipped, 2 could not run.
confirm  run CMD on a copy at --before and at --after. Exit 0 when before fails and
         after passes, which confirms a caught defect.
skip     record why no flip check ran.
summary  count runs, skips, median run time and confirmed catches in a log.
"""

import argparse
import json
import os
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager, suppress
from datetime import UTC, datetime
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from nase_fs import retry_writable
from nase_git import launch_argv
from nase_script import utf8_stdio

SKIP_REASONS = ("docs-only", "config-only", "refactor-no-behavior-change", "prospective-assertion")
NOT_RUNNABLE = "not-runnable: "
TAIL_LINES = 30


class UnusableError(Exception):
    pass


def git(repo: Path, *args: str) -> bytes:
    done = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, check=False)
    if done.returncode:
        raise UnusableError(f"git {args[0]} failed: {done.stderr.decode(errors='replace').strip()}")
    return done.stdout


def names(raw: bytes) -> set[str]:
    return {os.fsdecode(name) for name in raw.split(b"\0") if name}


def changed_since(repo: Path, oid: str) -> set[str]:
    return names(git(repo, "diff", "--name-only", "--no-renames", "-z", oid, "--")) | names(
        git(repo, "ls-files", "--others", "--exclude-standard", "-z")
    )


def repo_root(path: str) -> Path:
    repo = Path(path).resolve()
    top = Path(os.fsdecode(git(repo, "rev-parse", "--show-toplevel").rstrip(b"\n"))).resolve()
    if repo != top:
        raise UnusableError(f"--repo must be the repository root {top}")
    return repo


def copy_tree(source: Path, target: Path) -> None:
    """Copy the work tree, ignored dependencies included, copy-on-write where the OS has it.

    The top-level .git is left out: in a linked worktree it points at the real index, and
    Git's read-only objects cannot be removed again on Windows.
    """
    command = {"darwin": ["cp", "-cR"], "linux": ["cp", "-R", "--reflink=auto"]}.get(sys.platform)
    entries = [str(entry) for entry in source.iterdir() if entry.name != ".git"]
    if command and entries and not subprocess.run([*command, *entries, str(target)], check=False).returncode:
        return
    shutil.rmtree(target)
    shutil.copytree(
        source, target, symlinks=True, ignore=lambda folder, _names: [".git"] if Path(folder) == source else []
    )


def redirect(source: Path, tree: Path, link: Path) -> None:
    """Point an absolute symlink that leads into the real repository at the copy instead."""
    if not link.is_symlink() or not os.path.isabs(os.readlink(link)):
        return
    # Not realpath(readlink()): on Windows that keeps a \\?\ prefix, so nothing is inside source.
    target = link.resolve()
    if target.is_relative_to(source):
        link.unlink()
        link.symlink_to(tree / target.relative_to(source))


def relink(source: Path, tree: Path) -> None:
    for folder, dirs, files in os.walk(tree):
        for name in dirs + files:
            redirect(source, tree, Path(folder, name))


def contained(tree: Path, rel: str) -> Path:
    target = tree / rel
    if not target.parent.resolve().is_relative_to(tree.resolve()):
        raise UnusableError(f"{rel} leaves the copy through a symlinked directory")
    return target


def discard(tree: Path, target: Path) -> None:
    """Delete a file from the copy and, as Git does, the folders that this leaves empty."""
    try:
        target.unlink()
    except PermissionError as error:
        retry_writable(os.unlink, str(target), error)
    for folder in target.parents:
        if folder == tree or any(folder.iterdir()):
            break
        folder.rmdir()


def materialize(repo: Path, tree: Path, oid: str, paths: set[str]) -> None:
    """Make each path in the copied tree match its content at oid."""
    # Delete everything first: where case is ignored, a.py and A.py are one file, and a
    # path can be a file on one side and a folder on the other.
    for rel in sorted(paths):
        target = contained(tree, rel)
        if target.is_symlink() or target.is_file():
            discard(tree, target)
    for rel in sorted(paths):
        target = contained(tree, rel)
        if target.is_symlink():
            raise UnusableError(f"{rel} differs only in case from a symlink at {oid}")
        mode = git(repo, "ls-tree", "-z", oid, "--", f":(literal){rel}").split(b" ", 1)[0]
        if mode not in (b"100644", b"100755", b"120000"):
            continue
        # --filters gives what a checkout writes (line endings, LFS), not the stored blob.
        content = git(repo, "cat-file", "--filters", f"{oid}:{rel}")
        target.parent.mkdir(parents=True, exist_ok=True)
        if mode == b"120000":
            target.symlink_to(os.fsdecode(content))
            redirect(repo, tree, target)
        else:
            target.write_bytes(content)
            target.chmod(0o755 if mode == b"100755" else 0o644)


def remove_copy(holder: Path) -> None:
    def force(delete, path: str, error: OSError) -> None:
        with suppress(OSError):
            retry_writable(delete, path, error)

    # Windows releases the folder of a killed process a moment after the kill.
    for _ in range(20):
        shutil.rmtree(holder, onexc=force)
        if not holder.exists():
            return
        time.sleep(0.1)
    print(f"flip-check: could not remove the temp copy {holder}", file=sys.stderr)


@contextmanager
def temp_copy(repo: Path):
    holder = Path(tempfile.mkdtemp(prefix="flip-"))
    try:
        tree = holder / "tree"
        tree.mkdir()
        copy_tree(repo, tree)
        relink(repo, tree)
        yield tree
    finally:
        remove_copy(holder)


def kill_tree(process: subprocess.Popen) -> None:
    if os.name == "nt":
        subprocess.run(["taskkill", "/T", "/F", "/PID", str(process.pid)], capture_output=True, check=False)
    else:
        # macOS refuses a group that holds only processes that have just exited.
        with suppress(ProcessLookupError, PermissionError):
            os.killpg(process.pid, signal.SIGKILL)


def execute(command: list[str], cwd: Path) -> tuple[int, str, bool]:
    """Return (exit code, last output lines, timed out). The command never goes through a shell."""
    try:
        timeout = float(os.environ.get("FLIP_CHECK_TIMEOUT_S", "900"))
    except ValueError as error:
        raise UnusableError(f"FLIP_CHECK_TIMEOUT_S: {error}") from error
    # A file, not a pipe: a background child that keeps the pipe open would hang the read.
    with tempfile.TemporaryFile() as output:
        try:
            process = subprocess.Popen(
                launch_argv(command),
                cwd=cwd,
                stdin=subprocess.DEVNULL,
                stdout=output,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
        except OSError as error:
            raise UnusableError(f"cannot start {command[0]}: {error}") from error
        timed_out = False
        try:
            process.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            timed_out = True
        finally:
            kill_tree(process)
            process.wait()
        output.seek(0)
        lines = output.read().decode(errors="replace").splitlines()
    return process.returncode, "\n".join(lines[-TAIL_LINES:]), timed_out


def pre_command(raw: str | None) -> list[str]:
    if raw is None:
        return []
    try:
        command = json.loads(raw)
    except ValueError as error:
        raise UnusableError(f"--pre-cmd is not JSON: {error}") from error
    if not isinstance(command, list) or not command or not all(isinstance(part, str) for part in command):
        raise UnusableError("--pre-cmd must be a non-empty JSON list of strings")
    return command


def build_and_run(pre: list[str], command: list[str], tree: Path, side: str) -> tuple[int, str, bool]:
    if pre:
        code, tail, timed_out = execute(pre, tree)
        if code or timed_out:
            print(json.dumps({"pre_failed": side, "timed_out": timed_out, "tail": tail}))
            raise UnusableError(f"--pre-cmd failed in the {side} tree")
    return execute(command, tree)


def now() -> str:
    return datetime.now(UTC).isoformat(timespec="seconds")


def append(log: str | None, entry: dict) -> None:
    if not log:
        return
    path = Path(log).expanduser()
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a", encoding="utf-8") as handle:
        handle.write(json.dumps(entry) + "\n")


def relative(repo: Path, given: list[str]) -> set[str]:
    """Resolve each given file to the exact path Git lists, so a wrong-case name is not reverted."""
    listed = names(git(repo, "ls-files", "--cached", "--others", "--exclude-standard", "-z"))
    paths = set()
    for name in given:
        # Resolve the folder only: a symlink given by name must stay that symlink.
        path = (repo / name).parent.resolve() / Path(name).name
        rel = path.relative_to(repo).as_posix() if path.is_relative_to(repo) else ""
        if not path.is_file() or rel not in listed:
            raise UnusableError(f"{name} is not a file Git lists in {repo}")
        paths.add(rel)
    return paths


def cmd_run(args: argparse.Namespace) -> int:
    started = time.monotonic()
    repo = repo_root(args.repo)
    tests = relative(repo, args.test)
    product = changed_since(repo, args.base) - tests - relative(repo, args.keep)
    pre = pre_command(args.pre_cmd)
    with temp_copy(repo) as tree:
        materialize(repo, tree, args.base, product)
        base_rc, base_tail, base_timeout = build_and_run(pre, args.command, tree, "base")
    # Head runs in a copy too, so the two sides differ only in the product files.
    with temp_copy(repo) as tree:
        head_rc, head_tail, head_timeout = build_and_run(pre, args.command, tree, "head")
    timed_out = base_timeout or head_timeout
    flipped = not timed_out and base_rc != 0 and head_rc == 0
    wall_s = round(time.monotonic() - started, 1)
    print(
        json.dumps(
            {
                "flipped": flipped,
                "base_rc": base_rc,
                "head_rc": head_rc,
                "timed_out": timed_out,
                "base_tail": base_tail,
                "head_tail": head_tail,
                "tests": sorted(tests),
                "product_files": sorted(product),
                "wall_s": wall_s,
            }
        )
    )
    head = git(repo, "rev-parse", "HEAD").decode().strip()
    append(
        args.log,
        {"ts": now(), "kind": "run", "repo": repo.name, "head": head, "flipped": flipped, "wall_s": wall_s, "tests": len(tests)},
    )
    return 0 if flipped else 1


def cmd_confirm(args: argparse.Namespace) -> int:
    repo = repo_root(args.repo)
    pre = pre_command(args.pre_cmd)
    kept = relative(repo, args.test) | relative(repo, args.keep)
    results = {}
    for side, oid in (("before", args.before), ("after", args.after)):
        with temp_copy(repo) as tree:
            # These come from the work tree, so a test or fixture absent at an OID cannot count as a failure.
            materialize(repo, tree, oid, changed_since(repo, oid) - kept)
            results[side] = build_and_run(pre, args.command, tree, side)
    before_rc, before_tail, before_timeout = results["before"]
    after_rc, after_tail, after_timeout = results["after"]
    confirmed = not (before_timeout or after_timeout) and before_rc != 0 and after_rc == 0
    print(
        json.dumps(
            {"confirmed": confirmed, "before_rc": before_rc, "after_rc": after_rc, "before_tail": before_tail, "after_tail": after_tail}
        )
    )
    if confirmed:
        append(
            args.log,
            {"ts": now(), "kind": "catch", "repo": repo.name, "before": args.before, "after": args.after, "confirmed_by": "test"},
        )
    return 0 if confirmed else 1


def cmd_skip(args: argparse.Namespace) -> int:
    reason = args.reason
    if reason not in SKIP_REASONS and not (reason.startswith(NOT_RUNNABLE) and reason[len(NOT_RUNNABLE) :].strip()):
        raise UnusableError(f"reason must be one of {', '.join(SKIP_REASONS)}, or '{NOT_RUNNABLE}<why>'")
    repo = repo_root(args.repo)
    entry = {"ts": now(), "kind": "skip", "repo": repo.name, "head": git(repo, "rev-parse", "HEAD").decode().strip(), "reason": reason}
    print(json.dumps(entry))
    append(args.log, entry)
    return 0


def cmd_summary(args: argparse.Namespace) -> int:
    path = Path(args.log).expanduser()
    lines = path.read_text(encoding="utf-8").splitlines() if path.exists() else []
    try:
        entries = [json.loads(line) for line in lines if line.strip()]
        entries = [e for e in entries if e["ts"][:10] >= (args.since or "")]
        times = [e["wall_s"] for e in entries if e["kind"] == "run"]
        skips = sum(e["kind"] == "skip" for e in entries)
        catches = sum(e["kind"] == "catch" for e in entries)
    except (ValueError, KeyError, TypeError) as error:
        raise UnusableError(f"malformed log {path}: {error}") from error
    median = statistics.median(times) if times else 0
    print(f"runs={len(times)} skips={skips} median_wall_s={median:g} catches={catches}")
    return 0


def parse(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Check that a change's tests flip between base and head.")
    sub = parser.add_subparsers(dest="action", required=True)
    for name, handler in (("run", cmd_run), ("confirm", cmd_confirm), ("skip", cmd_skip), ("summary", cmd_summary)):
        action = sub.add_parser(name)
        action.set_defaults(handler=handler)
        if name != "summary":
            action.add_argument("--repo", required=True)
        action.add_argument("--log", required=name == "summary")
        if name in ("run", "confirm"):
            action.add_argument("--pre-cmd", help="JSON argv list run before CMD in each tree")
            action.add_argument("--test", action="append", required=True)
            action.add_argument("--keep", action="append", default=[])
        if name == "run":
            action.add_argument("--base", required=True)
        if name == "confirm":
            action.add_argument("--before", required=True)
            action.add_argument("--after", required=True)
        if name == "skip":
            action.add_argument("--reason", required=True)
        if name == "summary":
            action.add_argument("--since")
    split = argv.index("--") if "--" in argv else len(argv)
    args = parser.parse_args(argv[:split])
    args.command = argv[split + 1 :]
    if args.action in ("run", "confirm") and not args.command:
        parser.error("a command is required after --")
    return args


def stop(signum: int, _frame: object) -> None:
    # Raising lets the finally blocks remove the temp copies and kill the test process group.
    sys.exit(128 + signum)


def main(argv: list[str]) -> int:
    args = parse(argv)
    for name in ("SIGTERM", "SIGHUP"):
        if hasattr(signal, name):
            signal.signal(getattr(signal, name), stop)
    try:
        return args.handler(args)
    except (UnusableError, OSError) as error:
        print(f"flip-check: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    utf8_stdio()
    sys.exit(main(sys.argv[1:]))
