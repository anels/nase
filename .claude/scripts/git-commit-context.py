#!/usr/bin/env python3
"""Collect HEAD state, publish state, and commitlint config for commit-message rewrites.

One JSON document on stdout, so the caller runs a single command instead of a git sequence
plus reading commitlint config files into context.

Usage:
  python3 .claude/scripts/git-commit-context.py [--repo PATH] [--no-fetch]

Publish state is fail-closed: every configured remote is refreshed first, and a refresh
that fails - or is skipped with `--no-fetch` - yields `push_state: "unknown"` (treated as
published) rather than a silent "not pushed". Only a successful refresh with no containing
remote branch yields `not-pushed`, because that value is what authorizes an unattended
amend of history.

Commitlint discovery reports every candidate in documented priority order and parses the
JSON ones. It never picks a winner: when CI loads a specific config, the caller confirms
that against the commitlint job log.
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))

import nase_git
from nase_script import utf8_stdio

# Every file name commitlint's cosmiconfig search reads, plus the package.json key.
CONFIG_FILES = (
    ".commitlintrc",
    ".commitlintrc.json",
    ".commitlintrc.yaml",
    ".commitlintrc.yml",
    ".commitlintrc.js",
    ".commitlintrc.cjs",
    ".commitlintrc.mjs",
    ".commitlintrc.ts",
    ".commitlintrc.cts",
    "commitlint.config.js",
    "commitlint.config.mjs",
    "commitlint.config.cjs",
    "commitlint.config.ts",
    "commitlint.config.cts",
)
PACKAGE_JSON = "package.json"

RULE_KEYS = ("header-max-length", "type-enum", "subject-case", "subject-full-stop")
PROTECTED_BRANCHES = ("main", "master", "develop", "release")
PROTECTED_BRANCH_PREFIXES = ("release/",)


class ContextError(RuntimeError):
    pass


def git(
    repo: Path, *args: str, timeout: float = nase_git.GIT_TIMEOUT_SECONDS
) -> subprocess.CompletedProcess[str]:
    return nase_git.run(*args, repo=repo, text=True, timeout=timeout)


def git_out(repo: Path, *args: str) -> str:
    result = git(repo, *args)
    if result.returncode != 0:
        raise ContextError(f"git {' '.join(args)} failed: {result.stderr.strip()}")
    return result.stdout.rstrip("\n")


def head_state(repo: Path) -> dict[str, Any]:
    full_message = git_out(repo, "log", "-1", "--format=%B")
    parents = git_out(repo, "log", "-1", "--format=%P").split()
    rev_list_count = int(git_out(repo, "rev-list", "--count", "HEAD"))
    lines = full_message.splitlines()
    return {
        "sha": git_out(repo, "rev-parse", "HEAD"),
        "subject": lines[0] if lines else "",
        "body": "\n".join(lines[1:]).strip("\n"),
        "full_message": full_message,
        "parent_count": len(parents),
        "is_merge": len(parents) > 1,
        "rev_list_count": rev_list_count,
        "is_initial_commit": rev_list_count == 1,
    }


def push_state(repo: Path, fetch: bool) -> dict[str, Any]:
    remotes = [r for r in git_out(repo, "remote").splitlines() if r]
    state = "not-pushed"
    if remotes:
        # Skipping the refresh is the same epistemic state as a failed one: the
        # remote-tracking refs may be stale, so freshness is not established. Only a
        # successful refresh may produce "not-pushed", because that value is what
        # authorizes an unattended amend of history.
        fetch_ok = fetch
        if fetch:
            for remote in remotes:
                try:
                    result = git(
                        repo,
                        "fetch",
                        "--prune",
                        remote,
                        f"+refs/heads/*:refs/remotes/{remote}/*",
                        timeout=nase_git.GIT_NETWORK_TIMEOUT_SECONDS,
                    )
                except nase_git.GitTimeout:
                    # A killed fetch establishes nothing about the remote, which is the
                    # same epistemic state as one that failed, so it takes the same
                    # fail-closed branch rather than aborting the whole context read.
                    fetch_ok = False
                    continue
                if result.returncode != 0:
                    fetch_ok = False
        if not fetch_ok:
            state = "unknown"
        else:
            contains = git(repo, "branch", "-r", "--contains", "HEAD")
            if contains.returncode != 0:
                # A query that errored says nothing about containment. Reading that as
                # "not pushed" would be fail-open on the value that authorizes an
                # unattended amend.
                state = "unknown"
            elif contains.stdout.strip():
                state = "pushed"
    return {
        "remotes": remotes,
        "fetched": fetch,
        "push_state": state,
        "is_pushed": state in ("pushed", "unknown"),
    }


def branch_state(repo: Path) -> dict[str, Any]:
    # `push_state` answers "is HEAD on a remote already", which is a different
    # question from "would amending HEAD rewrite a protected branch". An
    # unpushed commit on `main` is exactly the case both answers diverge on, and
    # it is the one an unattended amend must refuse.
    result = git(repo, "rev-parse", "--abbrev-ref", "HEAD")
    name = result.stdout.strip()
    if result.returncode != 0 or not name:
        # A branch that cannot be resolved cannot be cleared as unprotected, and
        # this value authorizes an unattended amend, so fail closed. Checked
        # before the "HEAD" test below, which an ambiguous ref also prints.
        return {"branch": None, "is_protected": True}
    if name == "HEAD":
        # Detached: no branch ref moves when HEAD is amended, so no protected
        # branch can be rewritten from here. `push_state` still gates the amend.
        return {"branch": None, "is_protected": False}
    # Compare case-folded: git refs are case-sensitive, so `MAIN` is a distinct
    # ref from `main`, but it is just as clearly a protected branch, and on a
    # case-insensitive filesystem the two can even be the same ref. Letting an
    # unattended amend through on a capitalization is not a tradeoff worth making.
    folded = name.casefold()
    protected = folded in PROTECTED_BRANCHES or folded.startswith(
        PROTECTED_BRANCH_PREFIXES
    )
    return {"branch": name, "is_protected": protected}


def extract_rules(entry: dict[str, Any], config: Any) -> None:
    # Valid JSON that is not an object, or carries no rules object, reports as
    # parsed with nothing extracted rather than failing the whole run.
    if not isinstance(config, dict):
        config = {}
    rules = config.get("rules")
    if not isinstance(rules, dict):
        rules = {}
    entry["parsed"] = True
    entry["extends"] = config.get("extends")
    entry["rules"] = {key: rules[key] for key in RULE_KEYS if key in rules}


def commitlint(repo: Path) -> dict[str, Any]:
    candidates: list[dict[str, Any]] = []
    for name in CONFIG_FILES:
        path = repo / name
        if not path.is_file():
            continue
        entry: dict[str, Any] = {
            "file": name,
            "parsed": False,
            "rules": None,
            "note": None,
        }
        # `.commitlintrc` has no extension and may hold JSON or YAML; try JSON and
        # fall through to the read-it-directly note for the YAML form.
        if name.endswith(".json") or name == ".commitlintrc":
            try:
                config = json.loads(path.read_text(encoding="utf-8"))
            except json.JSONDecodeError as exc:
                entry["note"] = (
                    "non-JSON config: read it directly if CI loads this file"
                    if name == ".commitlintrc"
                    else f"parse error: {exc}"
                )
            except OSError as exc:
                entry["note"] = f"parse error: {exc}"
            else:
                extract_rules(entry, config)
        else:
            entry["note"] = "non-JSON config: read it directly if CI loads this file"
        candidates.append(entry)
    package = repo / PACKAGE_JSON
    if package.is_file():
        try:
            manifest = json.loads(package.read_text(encoding="utf-8"))
        except (json.JSONDecodeError, OSError):
            manifest = None
        if isinstance(manifest, dict) and "commitlint" in manifest:
            entry = {
                "file": f"{PACKAGE_JSON}#commitlint",
                "parsed": False,
                "rules": None,
                "note": None,
            }
            extract_rules(entry, manifest["commitlint"])
            candidates.append(entry)
    return {"candidates": candidates, "found": bool(candidates)}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", default=".")
    parser.add_argument(
        "--no-fetch",
        action="store_true",
        help="skip the remote refresh; a repo with remotes then reports push_state=unknown",
    )
    args = parser.parse_args()
    repo = Path(args.repo).expanduser().resolve(strict=False)
    try:
        payload = head_state(repo)
        payload.update(push_state(repo, fetch=not args.no_fetch))
        payload.update(branch_state(repo))
        payload["commitlint"] = commitlint(repo)
    except (ContextError, OSError, ValueError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2
    print(json.dumps(payload, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    utf8_stdio()
    raise SystemExit(main())
