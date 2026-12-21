#!/usr/bin/env python3
"""Body of the repo-guidance hooks: `notice` (after a call, PreCompact) and `gate` (before an edit).

The wrappers start this only when a call can touch another repository. File names and
paths come from that repository, so they are listed as data and no content is printed.
"""

from __future__ import annotations

import contextlib
import hashlib
import json
import os
import re
import shlex
import shutil
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

from hook_paths import windows_msys_path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))

from nase_script import utf8_stdio
from repo_guidance import (
    GuidanceFile,
    WorktreeSource,
    clean,
    resolve,
)

BLOCK = 10  # the gate wrapper turns this into exit 2
MAX_CANDIDATES = 64
MAX_REPOS = 4
MAX_FILES = 10
MAX_CHARS = 1990
MAX_PATH_CHARS = 500
STALE_SECONDS = 7 * 86400
GUIDANCE_BASENAMES = {"claude.md", "agents.md"}

_QUOTED = re.compile(r"\"([^\"\n]+)\"|'([^'\n]+)'")
_SEPARATORS = re.compile(r"[\s\"'`=;|&()<>,]+")
_PATH = re.compile(r"[A-Za-z]:[\\/]|\\\\|/|~[\\/]|(?:.*[\\/])?\.\.(?:[\\/]|$)")
_WSL = re.compile(r"(?<![\w.-])wsl(?:\.exe)?(?![\w.-])[\"']?", re.IGNORECASE)
_WSL_ENTRY = re.compile(r"(//wsl(?:\.localhost|\$)/([^/]+))(/home/[^/]+)?", re.IGNORECASE)
_WSL_HOSTS = {"wsl.localhost", "wsl$"}
_HOME = re.compile(r"\$HOME\b|\$\{HOME\}|\$env:USERPROFILE\b", re.IGNORECASE)
_COMMAND_END = re.compile(r"[;|\n]|&&")
_ARGUMENT = r"""\s+(?:"([^"]+)|'([^']+)|([^\s"'()&]+))"""
_CD = re.compile(r"(?<![\w./-])(?:cd|pushd|Set-Location)" + _ARGUMENT, re.IGNORECASE)
_GIT_C = re.compile(
    r"(?<![\w./-])git(?:\s+(?:--[\w-]+(?:=\S+)?|-c\s+\S+|-[pP])){0,8}\s+-C" + _ARGUMENT
)
_READER = re.compile(
    r"(?<![\w./-])(?:cat|bat|(?-i:head)|tail|less|more|sed|awk|nl|type|gc|Get-Content)\s",
    re.IGNORECASE,
)
_GIT_SHOW = re.compile(r"(?<![\w./-])git\s(?:.{0,300}\s)?show\s")


# --- Finding the target repo ---


def wsl_prefixes(entries: list[str]) -> dict[str, tuple[str, str]]:
    """Lower-case distro name to its UNC prefix and home, from the entries of `.local-paths`."""
    found: dict[str, tuple[str, str]] = {}
    for entry in entries:
        match = _WSL_ENTRY.match(entry.replace("\\", "/"))
        if match and not found.get(match[2].lower(), ("", ""))[1]:
            found[match[2].lower()] = (match[1], match[3] or "")
    return found


def wsl_distro(options: str) -> str:
    """The distro named by the options of `wsl`, which end where the inner command starts."""
    words = options.split()
    index = 0
    while index < len(words) and words[index].startswith("-"):
        flag, _, value = words[index].partition("=")
        if flag in ("-d", "--distribution"):
            return (value or " ".join(words[index + 1 : index + 2])).strip("\"'")
        if flag in ("-e", "--exec", "--"):
            break
        index += 2 if flag in ("-u", "--user", "--cd") and not value else 1
    return ""


def wsl_path(command: str, path: str, prefixes: dict[str, tuple[str, str]]) -> str | None:
    """The UNC form of a `/home` or `~` path in a `wsl` command, or None when it is unclear."""
    calls = [match.end() for match in _WSL.finditer(command)][:MAX_CANDIDATES]
    if not calls or not path.startswith(("/home/", "~/")):
        return None
    distro = next(filter(None, (wsl_distro(command[end:]) for end in calls)), "").lower()
    if not distro and len(prefixes) == 1:
        distro = next(iter(prefixes))
    prefix, home = prefixes.get(distro, ("", ""))
    if path.startswith("~"):
        path = home and home + path[1:]
    return prefix + path if prefix and path else None


def local_paths(workspace: str) -> list[str]:
    try:
        lines = Path(workspace, ".local-paths").read_text("utf-8", "replace").splitlines()
    except OSError:
        return []
    return [line.partition("=")[2].strip() for line in lines if not line.lstrip().startswith("#")]


def words_of(command: str) -> list[str]:
    quoted = [a or b for a, b in _QUOTED.findall(command)]
    return [word for word in dict.fromkeys([*quoted, *_SEPARATORS.split(command)]) if word]


def absolute(path: str, cwd: str) -> str:
    """`path` as an absolute native path."""
    if path.startswith("~"):
        path = os.path.expanduser(path)
    if os.name == "nt":
        drive = re.match(r"/([A-Za-z])(?=/|$)", path)
        if drive:
            path = f"{drive[1]}:{path[2:] or '/'}"
        elif path.startswith("/tmp/"):  # noqa: S108 - Git Bash mount, mapped rather than used
            path = windows_msys_path(path)
    return os.path.normpath(os.path.join(cwd, path))


class Shell:
    """One shell command and where the paths in it point."""

    def __init__(self, command: str, workspace: str) -> None:
        self.command = _HOME.sub("~", command)
        entries = local_paths(workspace)
        self.prefixes = wsl_prefixes(entries)
        self.hosts = _WSL_HOSTS | {
            entry[2:].split("/")[0].lower()
            for entry in (e.replace("\\", "/") for e in entries)
            if entry.startswith("//")
        }

    def places(self, word: str, base: str) -> list[str]:
        """The absolute paths `word` can mean; empty when it cannot or must not be looked up."""
        mapped = wsl_path(self.command, word, self.prefixes)
        found = [absolute(mapped, base)] if mapped else []
        if mapped and not word.startswith("~"):
            return found
        # `~` next to `wsl` can be either home, and the command does not say which.
        if os.name == "nt":
            if word.startswith("/home/"):
                return []
            # Looking up a UNC name contacts that host, and a command can hold any `//text`.
            text = word.replace("\\", "/")
            if text.startswith("//") and text.lstrip("/").split("/")[0].lower() not in self.hosts:
                return []
        return [*found, absolute(word, base)]

    def locate(self, word: str, base: str) -> str | None:
        """The one place `word` most likely means, or None."""
        places = self.places(word, base)
        return next(filter(os.path.exists, places), places[0] if places else None)

    def paths(self, cwd: str) -> list[str]:
        """Each word that is shaped like a path outside the current directory."""
        words = [word for word in words_of(self.command) if _PATH.match(word)]
        return [path for word in words[:MAX_CANDIDATES] for path in self.places(word, cwd)]

    def files_read(self, cwd: str) -> list[str]:
        """Existing files named in a part of the command that prints file contents."""
        found: list[str] = []
        checks = 0
        outer = None  # the directory to return to when a `( ... )` or `$( ... )` group ends
        depth = 0
        for part in _COMMAND_END.split(self.command):
            change = _CD.search(part)
            if outer is None and "(" in _QUOTED.sub("", part[: change.start() if change else None]):
                outer, depth = cwd, 0
            if change:
                checks += 1
                if checks > MAX_CANDIDATES:
                    return found
                # An unknown folder must not leave later names pointing at the old one.
                target = self.locate(change[change.lastindex or 0], cwd)
                cwd = target or os.path.join(cwd, "?")
            places: list[tuple[str, str]] = []
            if _GIT_SHOW.search(part):
                # `git show REF:PATH` prints a file. PATH starts at the repo root unless it is
                # written with a dot.
                inner = _GIT_C.search(part)
                base = self.locate(inner[inner.lastindex or 0], cwd) if inner else cwd
                if base and os.path.isdir(base):
                    top = find_root(base, os.path.realpath(os.path.expanduser("~"))) or base
                    names = [w.partition(":")[2] for w in words_of(part) if not _PATH.match(w)]
                    places = [(n, base if n.startswith(("./", "../")) else top) for n in names if n]
            elif _READER.search(part):
                places = [(word, cwd) for word in words_of(part)]
            for name, base in places:
                path = self.locate(name, base)
                checks += 1
                if checks > MAX_CANDIDATES:
                    return found
                if path and os.path.isfile(path):
                    found.append(path)
            bare = _QUOTED.sub("", part)
            depth += bare.count("(") - bare.count(")")
            if outer is not None and depth <= 0:
                cwd, outer = outer, None
        return found


def candidates(data: dict[str, Any], workspace: str) -> list[str]:
    tool_input = data.get("tool_input") or {}
    cwd = absolute(str(data.get("cwd") or workspace), workspace)
    found = [absolute(str(tool_input[k]), cwd) for k in ("file_path", "path") if tool_input.get(k)]
    shell = Shell(str(tool_input.get("command") or ""), workspace)
    # The part of a Glob pattern before its first wildcard names a directory.
    pattern = re.split(r"[*?\[{]", str(tool_input.get("pattern") or ""), maxsplit=1)[0]
    if data.get("tool_name") == "Glob" and _PATH.match(pattern):
        found += filter(None, [shell.locate(pattern, cwd)])
    return list(dict.fromkeys([*found, *shell.paths(cwd), cwd]))


def same(left: str, right: str) -> bool:
    return os.path.normcase(left) == os.path.normcase(right)


def inside(path: str, parent: str) -> bool:
    path, parent = os.path.normcase(path), os.path.normcase(parent)
    return path == parent or path.startswith(parent.rstrip(os.sep) + os.sep)


def find_root(path: str, home: str) -> str | None:
    """The nearest ancestor holding `.git`, never the home directory or a filesystem root."""
    current = path
    while not same(current, home):
        parent = os.path.dirname(current)
        if parent == current:
            return None
        if os.path.exists(os.path.join(current, ".git")):
            return current
        current = parent
    return None


def common_dir(root: str) -> str:
    """The git common directory of a checkout, read from its files without starting git."""
    git = os.path.join(root, ".git")
    try:
        if os.path.isfile(git):
            text = Path(git).read_text("utf-8", "replace")
            git = os.path.join(root, text.partition("gitdir:")[2].strip())
            common = Path(git, "commondir")
            if common.is_file():
                git = os.path.join(git, common.read_text("utf-8", "replace").strip())
    except OSError:
        pass
    return os.path.realpath(git)


def target_repos(data: dict[str, Any], workspace: str) -> dict[str, list[str]]:
    """Each target repo the call touches, with the repo-relative paths it touched."""
    workspace = os.path.realpath(workspace)
    home = os.path.realpath(os.path.expanduser("~"))
    claude_home = os.path.realpath(os.path.join(home, ".claude"))
    workspace_common = common_dir(workspace)
    repos: dict[str, list[str]] = {}
    for candidate in candidates(data, workspace):
        # The last component stays as written, because a guidance file can be a symlink.
        folder, name = os.path.split(candidate)
        path = os.path.join(os.path.realpath(folder), name)
        root = find_root(path, home)
        if root is None or inside(path, claude_home):
            continue
        if root not in repos:
            if same(root, workspace) or same(common_dir(root), workspace_common):
                continue
            if len(repos) == MAX_REPOS:
                continue
            repos[root] = []
        relative = os.path.relpath(path, root)
        repos[root].append("" if relative == "." else relative)
    return repos


# --- State ---


class State:
    """Facts about one session and agent, each an empty file that is created once.

    No file is rewritten, so parallel tool calls cannot lose an update.
    """

    def __init__(self, data: dict[str, Any]) -> None:
        session = str(data.get("session_id") or "no-session")
        name = f"{session}.{data.get('agent_id') or 'main'}"
        # A shared temp directory needs one directory per user.
        user = os.getuid() if hasattr(os, "getuid") else "user"
        self.base = os.path.join(tempfile.gettempdir(), f"nase-repo-guidance-{user}")
        self.dir = os.path.join(self.base, re.sub(r"[^A-Za-z0-9._-]", "_", name)[:150])

    def _file(self, fact: str, root: str, path: str) -> str:
        key = f"{fact}|{os.path.normcase(root)}|{path}"
        return os.path.join(
            self.dir, hashlib.sha1(key.encode("utf-8", "replace"), usedforsecurity=False).hexdigest()
        )

    def has(self, fact: str, root: str, path: str = "") -> bool:
        return os.path.exists(self._file(fact, root, path))

    def mark(self, fact: str, root: str, path: str = "") -> bool:
        """Record the fact. False when it was already recorded."""
        if not os.path.isdir(self.dir):
            os.makedirs(self.base, mode=0o700, exist_ok=True)
            if os.path.islink(self.base) or os.path.isjunction(self.base):
                raise OSError(f"{self.base} is a link")
            os.makedirs(self.dir, mode=0o700, exist_ok=True)
            self._drop_stale()
        try:
            os.close(os.open(self._file(fact, root, path), os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600))
        except FileExistsError:
            return False
        return True

    def forget(self, fact: str, root: str, path: str = "") -> None:
        Path(self._file(fact, root, path)).unlink(missing_ok=True)

    def reset(self) -> None:
        shutil.rmtree(self.dir, ignore_errors=True)

    def _drop_stale(self) -> None:
        limit = time.time() - STALE_SECONDS
        # Another session can delete the same entry first.
        with contextlib.suppress(OSError), os.scandir(self.base) as entries:
            for entry in list(entries):
                if entry.stat(follow_symlinks=False).st_mtime < limit:
                    shutil.rmtree(entry.path, ignore_errors=True)


# --- Entry points ---


def mark_reads(data: dict[str, Any], state: State, workspace: str) -> None:
    """Record each file this call read.

    Every file counts, because an import can lie outside the folder of the file naming it. A
    shell command counts only for a file it prints, so `ls` or `find` never hides a notice.
    """
    tool_input = data.get("tool_input") or {}
    cwd = absolute(str(data.get("cwd") or workspace), workspace)
    read: list[str] = []
    if data.get("tool_name") in ("Bash", "PowerShell"):
        read = Shell(str(tool_input.get("command") or ""), workspace).files_read(cwd)
    elif data.get("tool_name") == "Read" and data.get("hook_event_name") != "PostToolUseFailure":
        read = [absolute(str(tool_input.get("file_path") or ""), cwd)]
    for path in read:
        state.mark("read", os.path.realpath(path))


def was_read(state: State, root: str, item: GuidanceFile) -> bool:
    return state.has("read", os.path.realpath(os.path.join(root, item.target)))


def required(files: list[GuidanceFile]) -> list[GuidanceFile]:
    return [item for item in files if item.kind in ("guidance", "rule")]


def notice_text(
    root: str, new: list[GuidanceFile], optional: list[GuidanceFile], touched: list[str], workspace: str
) -> tuple[str, list[GuidanceFile]]:
    """The notice, and the files that neither it nor its command shows."""
    script = os.path.join(workspace, ".claude", "scripts", "repo_guidance.py")
    command = f"python3 {shlex.quote(script)} --repo {shlex.quote(root)}"
    extra = [f"Optional: {', '.join(item.path for item in optional)}"] if optional else []
    if not new:
        head = (
            f"[repo-guidance] {root} is outside the workspace, and no agent guidance file applies to "
            "the paths touched so far. Rules for other paths are announced when you touch them."
        )
        return "\n".join(map(clean, [head, *extra])), []
    head = (
        f"[repo-guidance] {root} is outside the workspace, so its rules were not loaded. "
        "Read these now, before you decide, edit, or report anything about this repo:"
    )
    extra.append(
        f"For a PR review or PR comments, use the base-ref copies: {command} --ref origin/{{base}}"
    )
    options = [f" --path {shlex.quote(path)}" for path in dict.fromkeys(touched) if path]
    paths = ""
    while options and len(paths) + len(options[0]) <= MAX_PATH_CHARS:
        paths += options.pop(0)
    more = f"- and N more: {command}{paths}"
    room = MAX_CHARS - sum(len(line) + 1 for line in (head, *extra, more)) - 4
    lines: list[str] = []
    for item in new[:MAX_FILES]:
        line = f"- {os.path.join(root, *item.path.split('/'))}"
        room -= len(line) + 1
        if room < 0:
            break
        lines.append(line)
    hidden = new[len(lines) :]
    if hidden:
        lines.append(more.replace("N more", f"{len(hidden)} more", 1))
    return "\n".join(map(clean, [head, *lines, *extra])), hidden if options else []


def notice(data: dict[str, Any], workspace: str) -> int:
    state = State(data)
    if data.get("hook_event_name") == "PreCompact":
        state.reset()
        return 0
    texts = []
    repos = target_repos(data, workspace)
    if repos:
        mark_reads(data, state, workspace)
    for root, touched in repos.items():
        files = resolve(WorktreeSource(root), touched)
        needed = required(files)
        new = [
            item
            for item in needed
            if not was_read(state, root, item) and state.mark("announced", root, item.target)
        ]
        first = state.mark("seen", root)
        if new or (first and not needed):
            optional = [
                item
                for item in files
                if item.kind == "optional" and state.mark("announced", root, item.target)
            ]
            text, unseen = notice_text(root, new, optional, touched, workspace)
            texts.append(text)
            for item in unseen:
                state.forget("announced", root, item.target)
    if texts:
        event = data.get("hook_event_name") or "PostToolUse"
        output = {"hookEventName": event, "additionalContext": "\n\n".join(texts)}
        print(json.dumps({"hookSpecificOutput": output}))
    return 0


def gate(data: dict[str, Any], workspace: str) -> int:
    state = State(data)
    edited = str((data.get("tool_input") or {}).get("file_path") or "")
    if os.path.basename(edited.replace("\\", "/")).lower() in GUIDANCE_BASENAMES:
        return 0
    # Only the edited file decides, not the directory the session is in.
    cwd = absolute(str(data.get("cwd") or workspace), workspace)
    edited = absolute(edited, cwd)
    call = {"tool_input": {"file_path": edited}, "cwd": workspace}
    for root, touched in target_repos(call, workspace).items():
        needed = required(resolve(WorktreeSource(root), touched))
        path = os.path.realpath(edited)
        if any(same(path, os.path.realpath(os.path.join(root, i.target))) for i in needed):
            return 0
        unread = [item for item in needed if not was_read(state, root, item)]
        if unread and state.mark("gated", root):
            print(
                f"BLOCKED once by repo-guidance-gate: read these rules of {clean(root)}, then retry.",
                file=sys.stderr,
            )
            for item in unread[:MAX_FILES]:
                full = os.path.join(root, *item.path.split("/"))
                print(f"- {clean(full)}", file=sys.stderr)
            return BLOCK
    return 0


def main(argv: list[str]) -> int:
    try:
        data = json.loads(sys.stdin.buffer.read())
        workspace = os.path.abspath(os.environ["NASE_ROOT"])
        return {"notice": notice, "gate": gate}[argv[0]](data, workspace)
    except Exception as exc:
        # Advisory hook: any failure lets the call through.
        print(f"[repo-guidance] skipped: {clean(f'{type(exc).__name__}: {exc}')}", file=sys.stderr)
        return 0


if __name__ == "__main__":
    utf8_stdio()
    raise SystemExit(main(sys.argv[1:]))
