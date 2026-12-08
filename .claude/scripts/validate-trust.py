#!/usr/bin/env python3
"""Decide whether /nase:validate may run a PR's code without asking.

Prints {"decision": "run" | "ask", "reasons": [...]}. Anything the script cannot
prove is "ask". This is a tripwire for the obvious cases, not a sandbox.
"""

from __future__ import annotations

import argparse
import fnmatch
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from nase_script import utf8_stdio

CONFIG_KEY = "validate-trusted-owners"
TRUSTED_ASSOCIATIONS = {"OWNER", "MEMBER", "COLLABORATOR"}

# Files that run code during install, build, test setup or CI. Patterns match the
# basename; directories match any path segment sequence.
EXEC_BASENAMES = (
    "package.json",
    "package-lock.json",
    "npm-shrinkwrap.json",
    "pnpm-lock.yaml",
    "yarn.lock",
    "bun.lock*",
    ".npmrc",
    ".yarnrc*",
    ".pnpmfile.*",
    "setup.py",
    "setup.cfg",
    "pyproject.toml",
    "requirements*.txt",
    "uv.lock",
    "poetry.lock",
    "conftest.py",
    "Makefile",
    "CMakeLists.txt",
    "Justfile",
    "Taskfile*.yml",
    "build.rs",
    "Cargo.toml",
    "Package.swift",
    "Dockerfile*",
    "compose.y*ml",
    "docker-compose*.yml",
    "*.sh",
    "*.ps1",
    "*.props",
    "*.targets",
    "*.csproj",
    "nuget.config",
    "*.gradle",
    "*.gradle.kts",
    "pom.xml",
    "*.config.js",
    "*.config.cjs",
    "*.config.mjs",
    "*.config.ts",
    "*.config.mts",
    "*.config.cts",
    "azure-pipelines*.yml",
    ".gitlab-ci.yml",
    "Jenkinsfile",
    "*.setup.js",
    "*.setup.ts",
    "*.bat",
    "*.cmd",
    "gradlew",
    "mvnw",
    "Gemfile*",
    "Podfile",
    "mix.exs",
    "Rakefile",
    "noxfile.py",
    "tox.ini",
    ".envrc",
    ".pre-commit-config.yaml",
    ".mcp.json",
)
EXEC_DIRS = (
    ".github/workflows",
    ".github/actions",
    ".pipelines",
    ".husky",
    ".githooks",
    ".claude",
    ".vscode",
    ".devcontainer",
    ".cargo",
)


def runs_code(path: str) -> bool:
    name = path.rsplit("/", 1)[-1].lower()
    if any(fnmatch.fnmatchcase(name, p.lower()) for p in EXEC_BASENAMES):
        return True
    return any(f"/{d}/" in f"/{path.lower()}" for d in EXEC_DIRS)


def trusted_owners(local_paths: Path) -> set[str]:
    try:
        lines = local_paths.read_text(encoding="utf-8").splitlines()
    except OSError:
        return set()
    for line in lines:
        key, sep, value = line.partition("=")
        if sep and key.strip() == CONFIG_KEY:
            return {o.strip().lower() for o in value.split(",") if o.strip()}
    return set()


def read_files(path: Path) -> list[list[str]]:
    """One changed file per line, as JSON [filename, previous_filename or null].

    Split on newline only, because a filename may hold U+2028.
    """
    entries = []
    for line in path.read_text(encoding="utf-8").split("\n"):
        if not line.strip():
            continue
        names = json.loads(line)
        if not isinstance(names, list) or not names or not isinstance(names[0], str):
            raise TypeError("changed-file entry is not [filename, previous]")
        entries.append([n for n in names if isinstance(n, str)])
    return entries


def decide(pr: dict, files: list[list[str]], owners: set[str]) -> list[str]:
    """Return the reasons to ask. An empty list means run."""
    reasons = []
    base = ((pr.get("base") or {}).get("repo") or {}).get("full_name")
    head = ((pr.get("head") or {}).get("repo") or {}).get("full_name")
    if not base or not head or base.lower() != head.lower():
        reasons.append(f"head repo {head or 'unknown'} is not the base repo {base or 'unknown'}")
    if not owners:
        reasons.append(f"{CONFIG_KEY} is not set in .local-paths")
    elif not base or base.split("/")[0].lower() not in owners:
        reasons.append(f"owner of {base or 'unknown'} is not a trusted owner")
    association = pr.get("author_association")
    if association not in TRUSTED_ASSOCIATIONS:
        reasons.append(f"author association is {association or 'unknown'}")
    expected = pr.get("changed_files")
    if not files or not isinstance(expected, int) or len({f[0] for f in files}) < expected:
        reasons.append("changed-file list is missing or incomplete")
    executable = sorted({name for f in files for name in f if runs_code(name)})
    if executable:
        shown = ", ".join(executable[:5])
        more = f" (+{len(executable) - 5} more)" if len(executable) > 5 else ""
        reasons.append(f"changes files that run code: {shown}{more}")
    return reasons


def main() -> int:
    parser = argparse.ArgumentParser(description="Trust gate for /nase:validate")
    parser.add_argument("--pr-json", required=True, help="REST pulls/{n} response")
    parser.add_argument("--files", required=True, help="changed files, one JSON array per line")
    parser.add_argument("--local-paths", required=True, help="workspace .local-paths")
    args = parser.parse_args()

    try:
        pr = json.loads(Path(args.pr_json).read_text(encoding="utf-8"))
        files = read_files(Path(args.files))
        if not isinstance(pr, dict):
            raise TypeError("PR JSON is not an object")
        reasons = decide(pr, files, trusted_owners(Path(args.local_paths)))
    except (OSError, ValueError, TypeError, AttributeError) as error:
        reasons = [f"cannot read PR facts: {error}"]

    print(json.dumps({"decision": "ask" if reasons else "run", "reasons": reasons}))
    return 0


if __name__ == "__main__":
    utf8_stdio()
    sys.exit(main())
