#!/usr/bin/env python3
"""List the agent guidance files of a repository that apply to given paths.

`resolve` works over a checkout (`WorktreeSource`) or one commit (`RefSource`). PR work
uses the second form with the base ref, so a pull request cannot supply its own rules.

File names and contents come from the target repository and are treated as data: a
reference that leaves the repository is refused, and output replaces control characters.
"""

from __future__ import annotations

import argparse
import glob
import json
import os
import re
import shlex
import sys
from collections import deque
from collections.abc import Iterable
from dataclasses import asdict, dataclass
from typing import Any, Protocol

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import nase_git
from nase_script import utf8_stdio

GUIDANCE_NAMES = ("CLAUDE.md", ".claude/CLAUDE.md", "AGENTS.md", ".claude/AGENTS.md")
ROOT_EXTRAS = (("REVIEW.md", "review"), ("CONTRIBUTING.md", "optional"))
MAX_IMPORT_HOPS = 4
MAX_LINK_HOPS = 40
MAX_PATTERNS = 1000

_FENCE = re.compile(r"^ {0,3}(`{3,}|~{3,})")
_BACKTICKS = re.compile(r"`+")
_IMPORT = re.compile(r"(?:^|(?<=\s))@(\S+)")
_BRACES = re.compile(r"\{([^{}]*,[^{}]*)\}")


class GuidanceError(Exception):
    """The repository, ref, or path cannot be read."""


class OutsideRepoError(Exception):
    """A path or link leaves the repository."""


@dataclass(frozen=True)
class GuidanceFile:
    path: str  # repo-relative, forward slashes
    kind: str  # "guidance" | "rule" | "review" | "optional"
    scope: str  # directory the file governs, "." for the root
    via: str  # "" or the file that imported it
    size: int  # bytes
    target: str  # the file behind `path`; differs only when a symlink is involved


class Source(Protocol):
    def read(self, path: str) -> bytes | None: ...
    def list_rules(self, directory: str) -> tuple[list[str], list[str]]:
        """The `.md` files below a directory, and the links that can lead to another one."""
        ...

    def link_target(self, path: str) -> str | None: ...


class WorktreeSource:
    """Reads the checkout without starting a subprocess."""

    def __init__(self, root: str) -> None:
        self.root = root

    def read(self, path: str) -> bytes | None:
        full = os.path.join(self.root, path)
        try:
            if not os.path.isfile(full):
                return None
            with open(full, "rb") as handle:
                return handle.read()
        except OSError:
            return None

    def list_rules(self, directory: str) -> tuple[list[str], list[str]]:
        found, links = [], []
        for parent, folders, names in os.walk(os.path.join(self.root, directory)):
            relative = os.path.relpath(parent, self.root).replace(os.sep, "/")
            found += [f"{relative}/{name}" for name in names if name.endswith(".md")]
            links += [f"{relative}/{n}" for n in folders if os.path.islink(os.path.join(parent, n))]
        return found, links

    def link_target(self, path: str) -> str | None:
        try:
            return os.readlink(os.path.join(self.root, path)).replace(os.sep, "/")
        except (OSError, ValueError):
            return None


class RefSource:
    """Reads git objects at one commit, never the checkout."""

    def __init__(self, repo: str, ref: str) -> None:
        self.repo = repo
        self.oid = (
            self._git("rev-parse", "--verify", "--end-of-options", f"{ref}^{{commit}}")
            .decode()
            .strip()
        )
        self.entries: dict[str, tuple[str, str]] = {}
        for record in self._git("ls-tree", "-r", "-z", "--full-tree", self.oid).split(b"\0"):
            meta, _, name = record.partition(b"\t")
            if name:
                mode, _, oid = meta.decode().split()
                self.entries[os.fsdecode(name)] = (mode, oid)

    def _git(self, *args: str) -> bytes:
        try:
            done = nase_git.run(*args, repo=self.repo)
        except (nase_git.GitTimeout, OSError) as exc:
            raise GuidanceError(str(exc)) from exc
        if done.returncode != 0:
            raise GuidanceError(done.stderr.decode("utf-8", "replace").strip())
        return done.stdout

    def read(self, path: str) -> bytes | None:
        mode, oid = self.entries.get(path, ("", ""))
        return self._git("cat-file", "blob", oid) if mode.startswith("100") else None

    def list_rules(self, directory: str) -> tuple[list[str], list[str]]:
        below = [p for p in self.entries if p.startswith(f"{directory}/")]
        found = [p for p in below if p.endswith(".md")]
        return found, [p for p in below if self.entries[p][0] == "120000" and p not in found]

    def link_target(self, path: str) -> str | None:
        mode, oid = self.entries.get(path, ("", ""))
        return os.fsdecode(self._git("cat-file", "blob", oid)) if mode == "120000" else None


def clean(text: str) -> str:
    """Replace control characters, so a file name cannot add a line to the output."""
    return "".join(c if c.isprintable() else "?" for c in text)


def _is_absolute(path: str) -> bool:
    return path.startswith(("/", "\\", "~")) or re.match(r"[A-Za-z]:", path) is not None


def follow(source: Source, path: str) -> str:
    """Resolve `..` and every symlink in `path`; raise OutsideRepoError when it leaves the repo."""
    pending = deque(path.split("/"))
    done: list[str] = []
    hops = 0
    while pending:
        part = pending.popleft()
        if part in ("", "."):
            continue
        if part == "..":
            if not done:
                raise OutsideRepoError(path)
            done.pop()
            continue
        done.append(part)
        target = source.link_target("/".join(done))
        if target is None:
            continue
        hops += 1
        if hops > MAX_LINK_HOPS or _is_absolute(target):
            raise OutsideRepoError(path)
        done.pop()
        pending.extendleft(reversed(target.split("/")))
    return "/".join(done)


def _without_code_spans(text: str) -> str:
    """Drop each run of backticks up to the next run of the same length, in linear time."""
    runs = [match.span() for match in _BACKTICKS.finditer(text)]
    closing: dict[int, int] = {}
    partner: list[int | None] = [None] * len(runs)
    for index in reversed(range(len(runs))):
        length = runs[index][1] - runs[index][0]
        partner[index] = closing.get(length)
        closing[length] = index
    kept, position, index = [], 0, 0
    while index < len(runs):
        end = partner[index]
        if end is not None:
            kept.append(text[position : runs[index][0]])
            position = runs[end][1]
            index = end
        index += 1
    return " ".join([*kept, text[position:]])


def imports(text: str) -> list[str]:
    """`@path` references outside code spans and fenced blocks."""
    kept: list[str] = []
    fence = ""
    for line in text.splitlines():
        marker = _FENCE.match(line)
        if fence:
            if marker and marker[1].startswith(fence) and not line.strip(" \t" + fence[0]):
                fence = ""
        elif marker:
            fence = marker[1]
        else:
            kept.append(line)
    return _IMPORT.findall(_without_code_spans("\n".join(kept)))


def _split_patterns(text: str) -> list[str]:
    """Split on commas outside braces and drop quotes around each item."""
    items, depth, start = [], 0, 0
    for index, char in enumerate(text):
        depth += (char == "{") - (char == "}")
        if char == "," and depth <= 0:
            items.append(text[start:index])
            start = index + 1
    items.append(text[start:])
    return [item.strip().strip("\"'").strip() for item in items if item.strip()]


def rule_patterns(text: str) -> list[str] | None:
    """The `paths` patterns of a rule, or None when the rule applies everywhere.

    Frontmatter that cannot be parsed also gives None, which is what Claude Code does.
    """
    lines = text.removeprefix("\ufeff").splitlines()
    if not lines or lines[0].rstrip() != "---":
        return None
    end = next((i for i, line in enumerate(lines[1:], 1) if line.rstrip() == "---"), None)
    start = next((i for i, line in enumerate(lines) if line.startswith("paths:")), None)
    if end is None or start is None or start > end:
        return None
    comment = re.compile(r"(^|\s+)#.*$")
    value = comment.sub("", lines[start].removeprefix("paths:")).strip()
    if value.startswith(("|", ">", "&", "!")):
        return None
    if value.startswith("["):
        for line in lines[start + 1 : end]:
            if value.endswith("]"):
                break
            value += comment.sub("", line).strip()
        return _split_patterns(value[1:-1]) or None if value.endswith("]") else None
    if value:
        quoted = value[0] in "\"'"
        if quoted and (len(value) < 2 or value[-1] != value[0]):
            return None
        return _split_patterns(value) or None
    patterns = []
    for line in lines[start + 1 : end]:
        body = comment.sub("", line).strip()
        if not body:
            continue
        if not body.startswith("- "):
            if line[0].isspace():
                return None
            break
        patterns += _split_patterns(body[2:])
    return patterns or None


def expand_braces(pattern: str) -> list[str] | None:
    """Every expansion of `{a,b}` groups, or None above MAX_PATTERNS."""
    pending, done = [pattern], []
    while pending:
        current = pending.pop()
        group = _BRACES.search(current)
        if group is None:
            done.append(current)
        else:
            head, tail = current[: group.start()], current[group.end() :]
            pending += [head + option.strip() + tail for option in group[1].split(",")]
        if len(pending) + len(done) > MAX_PATTERNS:
            return None
    return done


def matches(pattern: str, path: str) -> bool:
    expanded = expand_braces(pattern)
    if expanded is None:
        return True
    for item in expanded:
        glob_path = item.removeprefix("./").removeprefix("/")
        if glob_path.endswith("/"):
            glob_path += "**"
        if "/" not in glob_path and not item.startswith("/"):
            glob_path = f"**/{glob_path}"
        regex = glob.translate(glob_path, recursive=True, include_hidden=True, seps="/")
        if re.match(regex, path):
            return True
    return False


def _directories(touched: Iterable[str]) -> list[str]:
    """The root and every directory above or at a touched path, shallowest first."""
    found = {""}
    for path in touched:
        parts = path.split("/")
        found.update("/".join(parts[: n + 1]) for n in range(len(parts)))
    return sorted(found, key=lambda d: (d.count("/") + bool(d), d))


def normalize(path: str) -> str:
    """A repo-relative path with forward slashes; raise OutsideRepoError when it is not one."""
    path = path.replace(os.sep, "/")
    if path.startswith("/"):
        raise OutsideRepoError(path)
    parts: list[str] = []
    for part in path.split("/"):
        if part == "..":
            if not parts:
                raise OutsideRepoError(path)
            parts.pop()
        elif part not in ("", "."):
            parts.append(part)
    if os.name == "nt" and parts and re.match(r"[A-Za-z]:", parts[0]):
        raise OutsideRepoError(path)
    return "/".join(parts)


class _Collector:
    def __init__(self, source: Source) -> None:
        self.source = source
        self.files: list[GuidanceFile] = []
        self.depth: dict[str, int] = {}

    def refuse(self, holder: str) -> None:
        print(f"repo_guidance: {clean(holder)}: skipped a reference that is not inside the repo", file=sys.stderr)

    def add(self, path: str, kind: str, scope: str, touched: list[str] | None = None) -> None:
        """Add one file and what it imports. `touched` applies the `paths` scope of a rule."""
        queue = deque([(path, "", 0)])
        while queue:
            name, via, depth = queue.popleft()
            try:
                target = follow(self.source, name)
            except OutsideRepoError:
                self.refuse(via or name)
                continue
            known = self.depth.get(target)
            if known is not None and known <= depth:
                continue
            data = self.source.read(target)
            if data is None:
                continue
            text = data.decode("utf-8", "replace")
            if not via and touched is not None:
                patterns = rule_patterns(text)
                if patterns is not None and not any(
                    matches(p, t) for p in patterns for t in touched
                ):
                    return
            self.depth[target] = depth
            if known is None:
                self.files.append(GuidanceFile(name, kind, scope or ".", via, len(data), target))
            if kind in ("guidance", "rule") and depth < MAX_IMPORT_HOPS:
                queue.extend((ref, name, depth + 1) for ref in self._imports(text, name, target))

    def rule_files(self, directory: str) -> list[str]:
        """The rule files of one folder, including folders it links to inside the repo."""
        pending, seen, found = [directory], set(), []
        while pending:
            name = pending.pop()
            try:
                folder = follow(self.source, name)
            except OutsideRepoError:
                folder = ""
            if not folder:  # a link to the repo root would make every Markdown file a rule
                self.refuse(name)
            elif folder not in seen:
                seen.add(folder)
                files, links = self.source.list_rules(folder)
                found += files
                pending += links
        return sorted(found)

    def _imports(self, text: str, name: str, target: str) -> Iterable[str]:
        base = target.rpartition("/")[0]
        for raw in imports(text):
            reference = raw.replace("\\", "/")
            if _is_absolute(reference):
                self.refuse(name)
                continue
            path = f"{base}/{reference}" if base else reference
            # A sentence can end right after an import. The stripped form goes first because
            # Windows opens `a.md.` as `a.md`, which would list the wrong name.
            for option in dict.fromkeys((path.rstrip(".,;:!?)\"'"), path)):
                try:
                    normal = normalize(option)
                    exists = self.source.read(follow(self.source, normal)) is not None
                except OutsideRepoError:
                    self.refuse(name)
                    break
                if exists:
                    yield normal
                    break


def resolve(source: Source, touched: list[str]) -> list[GuidanceFile]:
    """The guidance files that apply to the `touched` repo-relative paths, root first."""
    paths = [p for p in map(normalize, touched) if p]
    collector = _Collector(source)
    for directory in _directories(paths):
        prefix = f"{directory}/" if directory else ""
        for name in GUIDANCE_NAMES:
            collector.add(prefix + name, "guidance", directory)
        below = [p.removeprefix(prefix) for p in paths if p.startswith(prefix)]
        for rule in collector.rule_files(f"{prefix}.claude/rules"):
            collector.add(rule, "rule", directory, below)
    for name, kind in ROOT_EXTRAS:
        collector.add(name, kind, "")
    return collector.files


def read_command(repo: str, oid: str | None, item: GuidanceFile) -> str:
    if oid is None:
        return os.path.join(repo, *item.path.split("/"))
    return f"git -C {shlex.quote(repo)} show {shlex.quote(f'{oid}:{item.target}')}"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=(__doc__ or "").splitlines()[0])
    parser.add_argument("--repo", required=True, help="absolute path of the repository")
    parser.add_argument("--ref", help="read this commit instead of the checkout")
    parser.add_argument("--path", action="append", default=[], help="repo-relative touched path")
    parser.add_argument(
        "--paths-from",
        choices=["-"],
        help="also read touched paths from stdin, separated by NUL or, without any NUL, by newlines",
    )
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)
    repo = os.path.abspath(args.repo)
    touched = list(args.path)
    if args.paths_from:
        data = sys.stdin.buffer.read()
        for name in map(os.fsdecode, data.split(b"\0") if b"\0" in data else data.splitlines()):
            # One odd name must not hide the rules for the others.
            try:
                touched.append(normalize(name))
            except OutsideRepoError:
                print(f"repo_guidance: skipped a path outside the repo: {clean(name)}", file=sys.stderr)
    source: WorktreeSource | RefSource
    oid = None
    try:
        if args.ref is None:
            if not os.path.exists(os.path.join(repo, ".git")):
                raise GuidanceError(f"not a repository root: {repo}")
            source = WorktreeSource(repo)
        else:
            source = RefSource(repo, args.ref)
            oid = source.oid
        files = resolve(source, touched)
    except OutsideRepoError as exc:
        print(f"repo_guidance: path is outside the repo: {clean(str(exc))}", file=sys.stderr)
        return 2
    except GuidanceError as exc:
        print(f"repo_guidance: {clean(str(exc))}", file=sys.stderr)
        return 2

    if args.json:
        rows: list[dict[str, Any]] = [
            {**asdict(f), "read_command": read_command(repo, oid, f)} for f in files
        ]
        print(json.dumps({"repo": repo, "oid": oid, "files": rows}, indent=2))
        return 0
    if oid:
        print(f"commit\t{oid}")
    for f in files:
        fields = (f.kind, f.path, f.scope, str(f.size), read_command(repo, oid, f))
        print("\t".join(map(clean, fields)))
    if not files:
        print("none")
    return 0


if __name__ == "__main__":
    utf8_stdio()
    raise SystemExit(main())
