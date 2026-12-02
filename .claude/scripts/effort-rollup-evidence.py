#!/usr/bin/env python3
"""Collect and validate count-critical evidence for monthly effort rollups."""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import time
import uuid
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from datetime import date, datetime, timedelta, timezone
from html.parser import HTMLParser
from pathlib import Path
from typing import Any, ClassVar

sys.path.insert(0, str(Path(__file__).resolve().parent))

import nase_config
from nase_fs import atomic_write, sha256_bytes, sha256_file
from nase_gh import (
    MISSING_BINARY_RETURNCODE,
    TIMEOUT_RETURNCODE,
    failure_category,
)
from nase_gh import run as gh_run
from nase_git import launch_argv
from nase_json import canonical_bytes
from nase_script import load_script, stream_secret_kind, utf8_stdio
from nase_time import utc_now_iso

SCRIPT_ROOT = Path(__file__).resolve().parents[2]
BASIS_VERSION = "effort-rollup-v2"
TOKEN_CONTINUATION = re.compile(r"[\w-]")
MAX_CAPTURE_AGE_SECONDS = 7200
GH_TIMEOUT_SECONDS = 30
GH_ATTEMPTS = 3
# Concurrent `gh` reads for the per-PR view fan-out. Bounded so a wide month cannot
# open one process per PR, and low enough to stay clear of secondary rate limits.
GH_MAX_PARALLEL = 8
CONTEXT_REPO_RE = re.compile(
    r"^\s*-\s+`([^`]+)`\s+\(([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)(?:,|\))"
)
RENAMED_FROM_RE = re.compile(r"\(([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+),[^)]*renamed from `([^`]+)`")
FULL_PR_RE = re.compile(
    r"https://github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/pull/([1-9][0-9]*)"
)
QUALIFIED_PR_RE = re.compile(
    r"(?<![A-Za-z0-9_.-])([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)#([1-9][0-9]*)"
)
JIRA_RE = re.compile(r"(?<![A-Z0-9])([A-Z][A-Z0-9]{1,9}-[1-9][0-9]*)(?![A-Z0-9-])")
PHASE_PR_KEY_RE = re.compile(r"^phase_[a-z0-9_-]+_pr$", re.IGNORECASE)
VALID_EFFORT_STATUSES = {
    "planned",
    "in-progress",
    "needs-revision",
    "blocked",
    "merge-ready",
    "awaiting-deploy",
    "tracked",
    "ready",
    "completed",
    "wontfix",
}
ACTIVE_EFFORT_STATUSES = VALID_EFFORT_STATUSES - {"completed", "wontfix"}
DONE_EFFORT_STATUSES = {"completed", "wontfix"}


class EvidenceError(ValueError):
    """Invalid scope, capture, or evidence state."""


FRONTMATTER = load_script(
    "nase_frontmatter_scalar",
    SCRIPT_ROOT / ".claude" / "scripts" / "frontmatter_scalar.py",
    EvidenceError,
)
EFFORT_STATE = load_script(
    "nase_effort_state",
    SCRIPT_ROOT / ".claude" / "scripts" / "effort-state.py",
    EvidenceError,
)
SECRET = load_script(
    "nase_effort_rollup_secret_scan",
    SCRIPT_ROOT / ".claude" / "scripts" / "verify-bundle.py",
    EvidenceError,
)


def secret_kind(data: bytes) -> str | None:
    return stream_secret_kind(SECRET, data)


def parse_time(value: str) -> datetime:
    # A non-string timestamp (a hand-edited or external bundle can hold any
    # JSON shape) used to raise AttributeError here, which main() does not
    # catch, so validate crashed with a traceback. Checking the type at this
    # one entry point covers all seven call sites: ValueError is caught by
    # the callers that validate input and by main() otherwise.
    if not isinstance(value, str):
        raise ValueError(  # noqa: TRY004
            f"timestamp must be a string, got {type(value).__name__}"
        )
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def atomic_json(path: Path, value: Any) -> None:
    data = canonical_bytes(value, trailing_newline=True)
    if secret_kind(data):
        raise EvidenceError(f"sensitive JSON refused: {path.name}")
    atomic_write(path, data)


def inside(path: Path, root: Path) -> bool:
    try:
        path.relative_to(root)
        return True
    except ValueError:
        return False


def safe_child(root: Path, relative: str) -> Path:
    path = Path(relative)
    if path.is_absolute() or any(part in {"", ".", ".."} for part in path.parts):
        raise EvidenceError(f"unsafe bundle path: {relative}")
    candidate = root / path
    if candidate.is_symlink():
        raise EvidenceError(f"bundle path is a symlink: {relative}")
    resolved = candidate.resolve()
    if not inside(resolved, root.resolve()):
        raise EvidenceError(f"bundle path escapes: {relative}")
    return resolved


def month_bounds(month: str) -> tuple[datetime, datetime]:
    if not re.fullmatch(r"[0-9]{4}-(?:0[1-9]|1[0-2])", month):
        raise EvidenceError("month must use YYYY-MM")
    year, number = map(int, month.split("-"))
    start = datetime(year, number, 1, tzinfo=timezone.utc)
    if number == 12:
        end = datetime(year + 1, 1, 1, tzinfo=timezone.utc)
    else:
        end = datetime(year, number + 1, 1, tzinfo=timezone.utc)
    return start, end


def required_file(root: Path, relative: str) -> Path:
    path = root / relative
    if path.is_symlink() or not path.is_file():
        raise EvidenceError(f"required input is missing or symlinked: {relative}")
    return path


def section_lines(text: str, heading: str) -> list[str]:
    lines = text.splitlines()
    start = None
    for index, line in enumerate(lines):
        if line.strip().lower() == f"## {heading}".lower():
            start = index + 1
            break
    if start is None:
        return []
    selected: list[str] = []
    for line in lines[start:]:
        if re.match(r"^#{1,6}\s+", line):
            break
        selected.append(line)
    return selected


def parse_scope(context: Path, repo_filter: str | None) -> list[dict[str, str]]:
    repos: list[dict[str, str]] = []
    aliases: set[str] = set()
    canonical: set[str] = set()
    for line in section_lines(context.read_text(encoding="utf-8"), "Repos"):
        if not line.lstrip().startswith("-"):
            continue
        match = CONTEXT_REPO_RE.match(line)
        if not match:
            raise EvidenceError(f"malformed repo entry in context: {line.strip()}")
        alias, full_name = match.groups()
        key = full_name.lower()
        if alias in aliases or key in canonical:
            raise EvidenceError(f"duplicate repo alias or owner/repo: {alias}")
        aliases.add(alias)
        canonical.add(key)
        owner, name = full_name.split("/", 1)
        entry = {"alias": alias, "owner": owner, "repo": name, "full_name": full_name}
        renamed = RENAMED_FROM_RE.search(line)
        if renamed and renamed.group(1) == full_name:
            entry["former_full_name"] = f"{owner}/{renamed.group(2)}"
        repos.append(entry)
    if not repos:
        raise EvidenceError("context ## Repos is empty")
    if repo_filter:
        repos = [repo for repo in repos if repo["alias"] == repo_filter]
        if not repos:
            raise EvidenceError(f"repo filter is outside declared scope: {repo_filter}")
    return repos


def config_value(lookup: Callable[[str], nase_config.Lookup], key: str) -> str | None:
    result = lookup(key)
    if result.status == nase_config.FOUND:
        return result.value
    if result.status == nase_config.ABSENT:
        if result.reason != "misplaced":
            return None
        raise EvidenceError(
            f"config key {key} is set outside the top level: "
            "top-level keys must precede the first `## ` heading"
        )
    raise EvidenceError(f"config key {key} is {result.status}: {result.reason}")


def local_path_values(path: Path, aliases: set[str]) -> dict[str, Path]:
    values: dict[str, Path] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        if "=" not in stripped:
            continue
        alias, raw = stripped.split("=", 1)
        if alias not in aliases:
            continue
        if alias in values:
            raise EvidenceError(f"duplicate .local-paths alias: {alias}")
        values[alias] = Path(raw).expanduser()
    return values


def github_remote(path: Path) -> str | None:
    try:
        completed = subprocess.run(
            ["git", "-C", str(path), "remote", "get-url", "origin"],
            text=True,
            encoding="utf-8",
            errors="replace",
            capture_output=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if completed.returncode != 0:
        return None
    remote = completed.stdout.strip()
    match = re.search(
        r"github\.com[:/]([^/]+)/([^/]+?)(?:\.git)?$", remote, re.IGNORECASE
    )
    return f"{match.group(1)}/{match.group(2)}" if match else None


def local_availability(
    scope: list[dict[str, str]], mappings: dict[str, Path]
) -> list[dict[str, str]]:
    records: list[dict[str, str]] = []
    for repo in scope:
        path = mappings.get(repo["alias"])
        status = "missing"
        if path is not None:
            if path.is_symlink():
                status = "symlinked"
            elif not path.is_dir():
                status = "missing"
            elif not (path / ".git").exists() and not (path / ".git").is_file():
                status = "non-git"
            elif (github_remote(path) or "").lower() not in {
                repo["full_name"].lower(),
                repo.get("former_full_name", "").lower(),
            } - {""}:
                status = "remote-mismatch"
            else:
                status = "available"
        records.append({"alias": repo["alias"], "status": status})
    return records


def discovery_account(
    repo: dict[str, str], lookup: Callable[[str], nase_config.Lookup]
) -> str | None:
    owner = repo["owner"].lower()
    if owner == (config_value(lookup, "github_org") or "").lower():
        return config_value(lookup, "work_gh_account") or config_value(
            lookup, "gh_account"
        )
    personal = config_value(lookup, "personal_gh_account") or ""
    if owner == personal.lower():
        return personal
    return None


def canonical_pr(owner: str, repo: str, number: str | int) -> str:
    return f"https://github.com/{owner}/{repo}/pull/{int(number)}"


def pr_key(url: str) -> str:
    match = FULL_PR_RE.fullmatch(url)
    if not match:
        raise EvidenceError(f"non-canonical PR URL: {url}")
    return f"{match.group(1).lower()}/{match.group(2).lower()}#{int(match.group(3))}"


def view_identity(key: str, number: int, url: str) -> tuple[str, str, str]:
    """Return the canonical (url, owner, repo) a `gh pr view` reports for `key`.

    GitHub redirects a renamed or transferred repo, so the view may carry a new
    owner/repo. The PR number must still match the requested one.
    """
    match = FULL_PR_RE.fullmatch(url)
    if not match or int(match.group(3)) != number:
        raise ValueError("view identity mismatch")
    if pr_key(url) != key and key.rsplit("#", 1)[1] != str(number):
        raise ValueError("view identity mismatch")
    owner, repo, _ = match.groups()
    return canonical_pr(owner, repo, number), owner, repo


def resolve_pr_keys(live_prs: dict[str, dict[str, Any]]) -> dict[str, str]:
    """Map each requested PR key to the canonical key its live view reports."""
    return {key: pr_key(record["url"]) for key, record in live_prs.items()}


def dedupe_prs(urls: list[str]) -> list[str]:
    deduped: dict[str, str] = {}
    for url in urls:
        deduped.setdefault(pr_key(url), url)
    return list(deduped.values())


def extract_prs(
    value: str, shorthand_owners: frozenset[str] | None = None
) -> list[str]:
    """Every PR a string names.

    A full URL always counts. `owner/repo#N` shorthand counts only when
    `shorthand_owners` is None or holds its owner, because prose such as
    `SC#2/SC#3` or `pre-/post-#4716` has the same shape and names no PR.
    """
    found = [canonical_pr(*match.groups()) for match in FULL_PR_RE.finditer(value)]
    found.extend(
        canonical_pr(*match.groups())
        for match in QUALIFIED_PR_RE.finditer(value)
        if shorthand_owners is None or match.group(1).lower() in shorthand_owners
    )
    return dedupe_prs(found)


def context_prs(
    text: str, shorthand_owners: frozenset[str] | None = None
) -> list[str]:
    """Body references for reporting, excluding shorthand in rows that deny PR meaning."""
    found: list[str] = []
    for line in text.splitlines():
        if EFFORT_STATE.BARE_PR_DENIAL_RE.search(EFFORT_STATE.deemphasize(line)):
            found.extend(
                canonical_pr(*match.groups()) for match in FULL_PR_RE.finditer(line)
            )
        else:
            found.extend(extract_prs(line, shorthand_owners))
    return dedupe_prs(found)


def scope_owners(scope: list[dict[str, str]]) -> frozenset[str]:
    return frozenset(repo["owner"].lower() for repo in scope)


def list_field(lines: list[str], key: str) -> tuple[list[str], bool]:
    starts = [
        index
        for index, line in enumerate(lines)
        if re.match(rf"^{re.escape(key)}\s*:", line, re.IGNORECASE)
    ]
    if not starts:
        return [], True
    if len(starts) != 1:
        return [], False
    index = starts[0]
    if lines[index].split(":", 1)[1].strip():
        return [], False
    values: list[str] = []
    for line in lines[index + 1 :]:
        if not line.strip():
            continue
        if line.lstrip().startswith("#"):
            continue
        if not line[:1].isspace() and not re.match(r"^-\s+", line):
            break
        match = re.match(r"^\s*-\s+(.+?)\s*$", line)
        if not match or re.search(r"(^|\s)[A-Za-z0-9_-]+:\s", match.group(1)):
            return [], False
        values.append(match.group(1))
    return values, bool(values)


def scalar(text: str, key: str, errors: list[str]) -> str | None:
    raw, valid = FRONTMATTER.extract_frontmatter_scalar(text, key)
    if not valid:
        errors.append(f"invalid-{key}")
    return raw


def effort_files(root: Path) -> list[tuple[Path, str]]:
    efforts = root / "workspace" / "efforts"
    if efforts.is_symlink() or not efforts.is_dir():
        raise EvidenceError("workspace/efforts is missing or symlinked")
    files: list[tuple[Path, str]] = [
        (path, "active") for path in sorted(efforts.glob("*.md"))
    ]
    done = efforts / "done"
    if done.is_dir() and not done.is_symlink():
        files.extend((path, "done") for path in sorted(done.glob("*.md")))
    archive = efforts / "archive"
    if archive.is_dir() and not archive.is_symlink():
        files.extend((path, "archive") for path in sorted(archive.glob("*/*.md")))
    for path, _ in files:
        if (
            path.is_symlink()
            or not path.is_file()
            or not inside(path.resolve(), root.resolve())
        ):
            raise EvidenceError(f"unsafe effort path: {path.name}")
    return files


def resolves_delivery_bare(
    value: str, resolved_delivery_numbers: set[int], *, exactly_one: bool = False
) -> bool:
    """True when every bare `#N` in `value` names a resolved delivery PR."""
    numbers = [int(number) for number in EFFORT_STATE.BARE_PR_RE.findall(value)]
    if not numbers or (exactly_one and len(numbers) != 1):
        return False
    return all(number in resolved_delivery_numbers for number in numbers)


def parse_efforts(
    root: Path, shorthand_owners: frozenset[str] | None = None
) -> list[dict[str, Any]]:
    records: list[dict[str, Any]] = []
    slugs: set[str] = set()
    for path, location in effort_files(root):
        if path.stem in slugs:
            raise EvidenceError(f"duplicate effort slug: {path.stem}")
        slugs.add(path.stem)
        text = path.read_text(encoding="utf-8")
        lines = EFFORT_STATE.frontmatter_lines(text)
        errors: list[str] = []
        status = scalar(text, "status", errors)
        owner = scalar(text, "owner", errors)
        repo_name = scalar(text, "repo", errors)
        tracking_raw = scalar(text, "tracking_only", errors)
        tracking_only, tracking_valid = FRONTMATTER.canonical_bool(tracking_raw)
        if not tracking_valid:
            errors.append("invalid-tracking_only")
        normalized_status = FRONTMATTER.normalize_scalar(status) if status else None
        if normalized_status not in VALID_EFFORT_STATUSES:
            errors.append("invalid-status")
        elif normalized_status not in (
            ACTIVE_EFFORT_STATUSES if location == "active" else DONE_EFFORT_STATUSES
        ):
            errors.append("status-location-mismatch")
        if tracking_only and not owner:
            errors.append("missing-owner")

        references = EFFORT_STATE.pr_references(text)
        errors.extend(str(error) for error in references["validation_errors"])
        resolved_delivery_numbers = {
            int(ref["number"]) for ref in references["delivery"]
        }

        for key in [
            "pr",
            *sorted(
                {
                    line.split(":", 1)[0]
                    for line in lines
                    if PHASE_PR_KEY_RE.fullmatch(line.split(":", 1)[0])
                }
            ),
        ]:
            raw = scalar(text, key, errors)
            if not raw:
                continue
            names_one_pr = len(extract_prs(raw)) == 1 or resolves_delivery_bare(
                raw, resolved_delivery_numbers, exactly_one=True
            )
            if raw.lstrip().startswith(("{", "[")) or not names_one_pr:
                errors.append(f"unresolved-{key}")
        prs, prs_valid = list_field(lines, "prs")
        if (
            any(re.match(r"^prs\s*:", line, re.IGNORECASE) for line in lines)
            and not prs_valid
        ):
            errors.append("invalid-prs")
        errors.extend(
            "unresolved-prs"
            for raw in prs
            if not extract_prs(raw)
            and not resolves_delivery_bare(raw, resolved_delivery_numbers)
        )
        blocked_fields = [
            line for line in lines if re.match(r"^blocked-by\s*:", line, re.IGNORECASE)
        ]
        if len(blocked_fields) > 1:
            errors.append("invalid-blocked-by")
        elif blocked_fields and not blocked_fields[0].split(":", 1)[1].strip():
            _, blocked_valid = list_field(lines, "blocked-by")
            if not blocked_valid:
                errors.append("invalid-blocked-by")

        delivery = [
            canonical_pr(str(ref["owner"]), str(ref["repo"]), ref["number"])
            for ref in references["delivery"]
        ]
        dependencies = [
            canonical_pr(str(ref["owner"]), str(ref["repo"]), ref["number"])
            for ref in references["dependency"]
        ]

        delivery_map = {pr_key(url): url for url in delivery}
        dependency_map = {pr_key(url): url for url in dependencies}
        all_body = {
            pr_key(url): url for url in context_prs(text, shorthand_owners)
        }
        context_only = {
            key: url
            for key, url in all_body.items()
            if key not in delivery_map and key not in dependency_map
        }
        modified = datetime.fromtimestamp(path.stat().st_mtime, timezone.utc)
        records.append(
            {
                "id": f"effort:{path.stem}",
                "slug": path.stem,
                "source_path": path.relative_to(root).as_posix(),
                "source_sha256": sha256_file(path),
                "location": location,
                "source_mtime_month": modified.strftime("%Y-%m"),
                "status": normalized_status,
                "repo_alias": repo_name,
                "owner": owner,
                "tracking_only": tracking_only,
                "delivery_prs": sorted(delivery_map.values(), key=pr_key),
                "report_only_prs": [],
                "dependency_prs": sorted(dependency_map.values(), key=pr_key),
                "context_only_prs": sorted(context_only.values(), key=pr_key),
                "jira_keys": sorted(set(JIRA_RE.findall(text))),
                "classification_errors": sorted(set(errors)),
                "bucket": None,
                "countable": False,
                "reason": None,
            }
        )
    return records


def efforts_for_scope(
    efforts: list[dict[str, Any]], scope: list[dict[str, str]]
) -> list[dict[str, Any]]:
    aliases = {repo["alias"] for repo in scope}
    repositories = {repo["full_name"].lower() for repo in scope} | {
        repo["former_full_name"].lower() for repo in scope if "former_full_name" in repo
    }
    selected: list[dict[str, Any]] = []
    for effort in efforts:
        repo_alias = EFFORT_STATE.repo_token(
            FRONTMATTER.normalize_scalar(str(effort.get("repo_alias") or ""))
        )
        delivery_repos = {
            "/".join(FULL_PR_RE.fullmatch(url).groups()[:2]).lower()
            for url in effort["delivery_prs"]
            if FULL_PR_RE.fullmatch(url)
        }
        if (
            repo_alias in aliases
            or repo_alias.lower() in repositories
            or delivery_repos & repositories
        ):
            if delivery_repos - repositories:
                effort["classification_errors"] = sorted(
                    set(effort["classification_errors"] + ["delivery-pr-outside-scope"])
                )
            selected.append(effort)
    return selected


@dataclass
class CommandResult:
    status: str
    data: Any
    raw: bytes
    attempts: int
    error: str | None


def run_json(
    args: list[str], timeout: int = GH_TIMEOUT_SECONDS, attempts: int = GH_ATTEMPTS
) -> CommandResult:
    last_category = "command-failed"
    last_raw = b""
    for attempt in range(1, attempts + 1):
        completed = gh_run(args, timeout=timeout)
        if completed.returncode == MISSING_BINARY_RETURNCODE:
            return CommandResult("failed", None, b"", attempt, "missing-gh")
        if completed.returncode == TIMEOUT_RETURNCODE:
            last_category = "timeout"
            last_raw = completed.stdout.encode()
            if attempt < attempts:
                continue
            break
        raw = completed.stdout.encode()
        last_raw = raw
        if completed.returncode == 0:
            try:
                return CommandResult(
                    "complete", json.loads(completed.stdout), raw, attempt, None
                )
            except json.JSONDecodeError:
                return CommandResult("failed", None, raw, attempt, "invalid-json")
        last_category, wait = failure_category(completed.stderr[:4096])
        if last_category == "rate-limited":
            if wait is None or wait > 60:
                return CommandResult(
                    "partial", None, raw, attempt, "rate-limit-wait-too-long"
                )
            if attempt < attempts:
                time.sleep(wait)
                continue
        elif last_category == "transient-network" and attempt < attempts:
            time.sleep(1 if attempt == 1 else 2)
            continue
        else:
            return CommandResult("failed", None, raw, attempt, last_category)
    return CommandResult(
        "partial", None, last_raw, attempts, f"retry-exhausted-{last_category}"
    )


def fetch_concurrently(plan: dict[str, list[str]]) -> dict[str, CommandResult]:
    """Run independent `gh` reads concurrently, keyed by the caller's own identifier.

    `run_json` owns no shared state - it returns its retries and its error category in
    the result - so the only thing these calls share is the network. Concurrency is
    bounded to stay clear of GitHub's secondary rate limits.
    """
    if len(plan) < 2:
        return {key: run_json(args) for key, args in plan.items()}
    with ThreadPoolExecutor(max_workers=min(GH_MAX_PARALLEL, len(plan))) as pool:
        pending = {key: pool.submit(run_json, args) for key, args in plan.items()}
        return {key: future.result() for key, future in pending.items()}


def command_ok(args: list[str]) -> str:
    completed = gh_run(args, timeout=15)
    if completed.returncode in (MISSING_BINARY_RETURNCODE, TIMEOUT_RETURNCODE):
        raise EvidenceError(f"required command unavailable: {args[0]}")
    if completed.returncode != 0:
        raise EvidenceError(f"capability check failed: {' '.join(args[:3])}")
    return completed.stdout.strip()


class Collector:
    def __init__(self, bundle: Path):
        self.bundle = bundle
        self.captures: list[dict[str, Any]] = []
        self.counter = 0

    def save(
        self,
        source_id: str,
        kind: str,
        command: list[str],
        logical_window: dict[str, Any],
        outcome: CommandResult,
    ) -> None:
        self.counter += 1
        relative = f"captures/{self.counter:04d}-{kind}.json"
        target = safe_child(self.bundle, relative)
        raw = outcome.raw if outcome.raw else b"null\n"
        kind_hit = secret_kind(raw)
        if kind_hit:
            raise EvidenceError(f"sensitive capture refused: {kind_hit}")
        atomic_write(target, raw)
        self.captures.append(
            {
                "source_id": source_id,
                "kind": kind,
                "logical_window": logical_window,
                "command": command,
                "capture_path": relative,
                "sha256": sha256_bytes(raw),
                "collected_at": utc_now_iso(),
                "attempt_count": outcome.attempts,
                "status": outcome.status,
                "error_category": outcome.error,
                "record_count": len(outcome.data)
                if isinstance(outcome.data, list)
                else (1 if isinstance(outcome.data, dict) else 0),
            }
        )


def auth_preflight() -> tuple[str, str]:
    if not shutil.which("gh"):
        raise EvidenceError("gh is unavailable")
    version = command_ok(["gh", "--version"]).splitlines()[0][:200]
    command_ok(["gh", "search", "prs", "--help"])
    command_ok(["gh", "pr", "view", "--help"])
    auth = run_json(
        [
            "gh",
            "auth",
            "status",
            "--active",
            "--hostname",
            "github.com",
            "--json",
            "hosts",
        ],
        timeout=15,
        attempts=1,
    )
    if auth.status != "complete" or not isinstance(auth.data, dict):
        raise EvidenceError("GitHub auth preflight failed")
    entries = auth.data.get("hosts", {}).get("github.com", [])
    active = next(
        (
            item
            for item in entries
            if item.get("active") is True and item.get("state") == "success"
        ),
        None,
    )
    if not active or not active.get("login"):
        raise EvidenceError("GitHub auth has no active successful account")
    return version, str(active["login"])


SEARCH_LOW_WATER = 3
SEARCH_MAX_PACE_SECONDS = 65


def pace_for_search(rate: Any, force: bool = False) -> float:
    """Sleep until GitHub's search window resets when its budget is nearly spent.

    The search API allows 30 calls a minute and a wide scope spends that before the
    month is done, so the later repos used to fail with `rate-limit-wait-too-long`.
    Returns the seconds slept. A reading that cannot be trusted sleeps nothing, and
    the existing gap handling still reports whatever the search then fails to read.
    `force` waits for the reset even when the reading still shows budget, because a
    search that was just refused is the stronger signal.
    """
    try:
        search = rate.data["resources"]["search"]
        remaining, reset = int(search["remaining"]), int(search["reset"])
    except (AttributeError, KeyError, TypeError, ValueError):
        return 0.0
    if remaining >= SEARCH_LOW_WATER and not force:
        return 0.0
    delay = reset - time.time() + 1
    if delay <= 0 or delay > SEARCH_MAX_PACE_SECONDS:
        return 0.0
    time.sleep(delay)
    return delay


SEARCH_MIN_INTERVAL_SECONDS = 3.2
_last_search_at = [0.0]


def space_searches() -> None:
    """Keep `gh search` calls 3.2s apart. 2.1s still tripped GitHub's 30 a minute."""
    interval = float(
        os.environ.get("NASE_ROLLUP_SEARCH_INTERVAL", SEARCH_MIN_INTERVAL_SECONDS)
    )
    wait = _last_search_at[0] + interval - time.monotonic()
    if wait > 0:
        time.sleep(wait)
    _last_search_at[0] = time.monotonic()


SEARCH_RATE_RETRIES = 2


def run_search(command: list[str]) -> CommandResult:
    """Run one `gh search`, waiting out the window reset when GitHub rate-limits it.

    Other tools on the same account spend the same 30-a-minute budget, so spacing
    alone cannot promise a free call. The reset time comes from `gh api rate_limit`.
    """
    for _ in range(SEARCH_RATE_RETRIES):
        space_searches()
        outcome = run_json(command)
        if outcome.error != "rate-limit-wait-too-long":
            return outcome
        rate = run_json(["gh", "api", "rate_limit"], timeout=15, attempts=1)
        if not pace_for_search(rate, force=True):
            return outcome
    space_searches()
    return run_json(command)


def search_candidates(
    collector: Collector,
    repo: dict[str, str],
    author: str,
    start: date,
    end: date,
) -> tuple[dict[str, str], list[str]]:
    query = f"{start.isoformat()}..{end.isoformat()}"
    source_id = f"github-search:{repo['alias']}:{author}:{query}"
    command = [
        "gh",
        "search",
        "prs",
        "--repo",
        repo["full_name"],
        "--author",
        author,
        "--merged-at",
        query,
        "--limit",
        "1000",
        "--json",
        "number,title,url,state,author,createdAt,closedAt",
    ]
    outcome = run_search(command)
    collector.save(
        source_id,
        "github-search",
        command,
        {"start": start.isoformat(), "end": end.isoformat()},
        outcome,
    )
    if outcome.status != "complete" or not isinstance(outcome.data, list):
        return {}, [outcome.error or "search-failed"]
    urls: dict[str, str] = {}
    schema_error = False
    for item in outcome.data:
        url = str(item.get("url", "")) if isinstance(item, dict) else ""
        match = FULL_PR_RE.fullmatch(url)
        if (
            not match
            or f"{match.group(1)}/{match.group(2)}".lower() != repo["full_name"].lower()
        ):
            schema_error = True
            continue
        urls[pr_key(url)] = url
    if schema_error:
        return urls, ["search-schema"]
    if len(outcome.data) < 1000:
        return urls, []
    if start == end:
        return urls, ["search-cap-one-day"]
    midpoint = start + timedelta(days=(end - start).days // 2)
    left, left_gaps = search_candidates(collector, repo, author, start, midpoint)
    right, right_gaps = search_candidates(
        collector, repo, author, midpoint + timedelta(days=1), end
    )
    left.update(right)
    return left, left_gaps + right_gaps


def collect_pr_views(
    collector: Collector, candidates: dict[str, str]
) -> tuple[dict[str, dict[str, Any]], list[str]]:
    records: dict[str, dict[str, Any]] = {}
    gaps: list[str] = []
    planned: list[tuple[str, str, str, list[str]]] = []
    for key, url in sorted(candidates.items()):
        match = FULL_PR_RE.fullmatch(url)
        assert match
        owner, repo, number = match.groups()
        planned.append(
            (
                key,
                owner,
                repo,
                [
                    "gh",
                    "pr",
                    "view",
                    number,
                    "--repo",
                    f"{owner}/{repo}",
                    "--json",
                    "number,title,state,mergedAt,author,url",
                ],
            )
        )
    # `Collector.save` numbers capture files off a counter, so saving in sorted key
    # order keeps the bundle byte-identical to a serial run.
    outcomes = fetch_concurrently({key: command for key, _, _, command in planned})
    for key, _owner, _repo, command in planned:
        source_id = f"github-pr:{key}"
        outcome = outcomes[key]
        collector.save(source_id, "github-pr", command, {"pr": key}, outcome)
        if outcome.status != "complete" or not isinstance(outcome.data, dict):
            gaps.append(f"{key}:{outcome.error or 'view-failed'}")
            continue
        data = outcome.data
        try:
            canonical, view_owner, view_repo = view_identity(
                key, int(data["number"]), str(data["url"])
            )
            records[key] = {
                "id": f"pr:{pr_key(canonical)}",
                "url": canonical,
                "owner": view_owner,
                "repo": view_repo,
                "number": int(data["number"]),
                "title": str(data["title"])[:1000],
                "author": (data.get("author") or {}).get("login"),
                "state": data["state"],
                "merged_at": data.get("mergedAt"),
                "source_ids": [source_id],
            }
        except (KeyError, TypeError, ValueError) as exc:
            raise EvidenceError(f"invalid canonical PR view: {key}") from exc
    return records, gaps


def classify(
    efforts: list[dict[str, Any]],
    live_prs: dict[str, dict[str, Any]],
    search_keys: set[str],
    start: datetime,
    end: datetime,
) -> tuple[list[dict[str, Any]], list[dict[str, Any]], dict[str, int]]:
    aliases = resolve_pr_keys(live_prs)

    def canonical_key(key: str) -> str:
        return aliases.get(key, key)

    memberships: dict[str, dict[str, set[str]]] = {}
    for effort in efforts:
        for role, field in (
            ("delivery", "delivery_prs"),
            ("report-only", "report_only_prs"),
            ("dependency", "dependency_prs"),
            ("context-only", "context_only_prs"),
        ):
            for url in effort[field]:
                memberships.setdefault(canonical_key(pr_key(url)), {}).setdefault(
                    role, set()
                ).add(effort["slug"])

    for effort in efforts:
        delivery = [live_prs.get(pr_key(url)) for url in effort["delivery_prs"]]
        unresolved = any(item is None for item in delivery)
        merged_dates = [
            parse_time(item["merged_at"])
            for item in delivery
            if item and item.get("state") == "MERGED" and item.get("merged_at")
        ]
        in_month = any(start <= merged < end for merged in merged_dates)
        merged_before = any(merged < start for merged in merged_dates)
        intersects_terminal_month = effort["location"] in {
            "done",
            "archive",
        } and effort["source_mtime_month"] == start.strftime("%Y-%m")
        active_tail = effort["location"] == "active" and effort["status"] in {
            "awaiting-deploy",
            "merged",
            "completed",
        }
        if effort["classification_errors"]:
            effort["bucket"], effort["reason"] = "excluded", "classification-error"
        elif effort["status"] == "wontfix":
            effort["bucket"], effort["reason"] = "excluded", "wontfix"
        elif effort["tracking_only"] and (
            in_month or intersects_terminal_month or active_tail
        ):
            effort["bucket"], effort["reason"] = "tracked-external", "tracking-only"
        elif unresolved:
            effort["bucket"], effort["reason"] = "claimed-unverified", "missing-live-pr"
        elif in_month:
            effort["bucket"], effort["reason"] = (
                "merged-in-month",
                "canonical-merged-at",
            )
            effort["countable"] = True
        elif merged_before and (intersects_terminal_month or active_tail):
            effort["bucket"], effort["reason"] = (
                "merged-earlier",
                "terminal-month-or-active-tail",
            )
            effort["countable"] = True
        else:
            effort["bucket"], effort["reason"] = "excluded", "outside-month-or-unmerged"

    priority = ("delivery", "report-only", "dependency", "context-only")
    pr_records: list[dict[str, Any]] = []
    live_by_canonical: dict[str, dict[str, Any]] = {}
    for requested in sorted(live_prs):
        merged = live_by_canonical.setdefault(
            aliases[requested], dict(live_prs[requested])
        )
        if merged["source_ids"] != live_prs[requested]["source_ids"]:
            merged["source_ids"] = sorted(
                set(merged["source_ids"]) | set(live_prs[requested]["source_ids"])
            )
    all_keys = (
        set(live_by_canonical)
        | set(memberships)
        | {canonical_key(key) for key in search_keys}
    )
    for key in sorted(all_keys):
        base = live_by_canonical.get(key)
        roles = memberships.get(key, {})
        role = next(
            (candidate for candidate in priority if candidate in roles),
            "untracked-candidate",
        )
        linked = sorted(set().union(*roles.values())) if roles else []
        countable_efforts = {
            effort["slug"] for effort in efforts if effort["countable"]
        }
        merged_in_month = bool(
            base
            and base.get("state") == "MERGED"
            and base.get("merged_at")
            and start <= parse_time(base["merged_at"]) < end
        )
        countable = (
            role == "delivery"
            and merged_in_month
            and bool(roles.get("delivery", set()) & countable_efforts)
        )
        if base:
            record = dict(base)
        else:
            owner_repo, number = key.split("#", 1)
            owner, repo = owner_repo.split("/", 1)
            record = {
                "id": f"pr:{key}",
                "url": canonical_pr(owner, repo, number),
                "owner": owner,
                "repo": repo,
                "number": int(number),
                "title": None,
                "author": None,
                "state": "UNKNOWN",
                "merged_at": None,
                "source_ids": [],
            }
        record.update(
            {
                "linked_efforts": linked,
                "role": role,
                "countable": countable,
                "exclusion_reason": None
                if countable
                else (
                    "untracked-candidate"
                    if role == "untracked-candidate"
                    else "non-delivery-role"
                    if role != "delivery"
                    else "not-merged-in-month"
                    if not merged_in_month
                    else "no-countable-effort"
                ),
            }
        )
        pr_records.append(record)
    totals = {
        "delivered_efforts": len(
            {effort["slug"] for effort in efforts if effort["countable"]}
        ),
        "merged_delivery_prs_in_month": sum(
            record["countable"] for record in pr_records
        ),
        "tracked_external_efforts": sum(
            effort["bucket"] == "tracked-external" for effort in efforts
        ),
        "untracked_merged_pr_candidates": sum(
            record["role"] == "untracked-candidate"
            and bool(record.get("merged_at"))
            and start <= parse_time(record["merged_at"]) < end
            for record in pr_records
        ),
    }
    return efforts, pr_records, totals


def inventory_capture(root: Path, month: str, bundle: Path) -> dict[str, Any]:
    commands: list[list[str]] = []
    outputs: list[bytes] = []
    script = required_file(root, ".claude/scripts/month-efforts.sh")
    directories = [
        root / "workspace" / "efforts" / "done",
        root / "workspace" / "efforts" / "archive" / month[:4],
    ]
    for directory in directories:
        if not directory.is_dir():
            continue
        command = ["bash", str(script), month, str(directory)]
        try:
            completed = subprocess.run(
                launch_argv(command),
                cwd=root,
                capture_output=True,
                timeout=30,
                check=False,
            )
        except subprocess.TimeoutExpired as exc:
            raise EvidenceError("month-efforts.sh timed out after 30s") from exc
        if completed.returncode != 0:
            raise EvidenceError("month-efforts.sh failed")
        commands.append(
            [
                "bash",
                ".claude/scripts/month-efforts.sh",
                month,
                directory.relative_to(root).as_posix(),
            ]
        )
        outputs.append(completed.stdout)
    raw = b"\n".join(outputs)
    kind_hit = secret_kind(raw)
    if kind_hit:
        raise EvidenceError(f"sensitive capture refused: {kind_hit}")
    relative = "captures/effort-inventory.txt"
    atomic_write(safe_child(bundle, relative), raw)
    return {
        "source_id": "effort-inventory",
        "kind": "effort-inventory",
        "logical_window": {"month": month},
        "command": commands,
        "capture_path": relative,
        "sha256": sha256_bytes(raw),
        "collected_at": utc_now_iso(),
        "attempt_count": 1,
        "status": "complete",
        "error_category": None,
        "record_count": len(effort_files(root)),
    }


def build_evidence(
    month: str,
    run: dict[str, Any],
    captures: list[dict[str, Any]],
    effort_records: list[dict[str, Any]],
    live_prs: dict[str, dict[str, Any]],
    search_keys: set[str],
    gaps: list[str],
) -> dict[str, Any]:
    start = parse_time(run["window"]["start"])
    end = parse_time(run["window"]["end_exclusive"])
    efforts, prs, totals = classify(effort_records, live_prs, search_keys, start, end)
    classification_gaps = [
        f"{effort['slug']}:classification-error"
        for effort in efforts
        if effort["classification_errors"]
    ]
    all_gaps = sorted(set(gaps + classification_gaps))
    coverage = {
        "status": "partial" if all_gaps else "complete-for-declared-sources",
        "gaps": all_gaps,
    }
    return {
        "schema_version": 1,
        "run_id": run["run_id"],
        "month": month,
        "measurement_basis_version": BASIS_VERSION,
        "scope": run["scope"],
        "captures": captures,
        "coverage": coverage,
        "efforts": efforts,
        "prs": prs,
        "totals": totals,
    }


def collect(args: argparse.Namespace) -> int:
    root = Path(args.root).expanduser()
    if root.is_symlink() or not root.is_dir():
        raise EvidenceError("root must be a real directory")
    root = root.resolve()
    start, end = month_bounds(args.month)
    bundle = Path(args.bundle).expanduser()
    if bundle.is_symlink():
        raise EvidenceError("bundle must not be a symlink")
    if bundle.exists() and any(bundle.iterdir()):
        raise EvidenceError("bundle must be empty; resume is unsupported")
    bundle.mkdir(parents=True, exist_ok=True)
    (bundle / "captures").mkdir(exist_ok=True)
    (bundle / "supplemental").mkdir(exist_ok=True)

    context = required_file(root, "workspace/context.md")
    config_path = required_file(root, "workspace/config.md")
    local_paths_path = required_file(root, ".local-paths")
    lookup = nase_config.load(root).get
    scope = parse_scope(context, args.repo)
    mappings = local_path_values(local_paths_path, {repo["alias"] for repo in scope})
    local = local_availability(scope, mappings)
    version, reader = auth_preflight()
    started_at = utc_now_iso()
    collector = Collector(bundle)
    collector.captures.append(inventory_capture(root, args.month, bundle))

    effort_records = efforts_for_scope(
        parse_efforts(root, scope_owners(scope)), scope
    )
    candidates: dict[str, str] = {}
    for effort in effort_records:
        for field in (
            "delivery_prs",
            "report_only_prs",
            "dependency_prs",
            "context_only_prs",
        ):
            for url in effort[field]:
                candidates.setdefault(pr_key(url), url)
    search_keys: set[str] = set()
    source_coverage: list[dict[str, Any]] = []
    for repo in scope:
        author = discovery_account(repo, lookup)
        if not author:
            reason = "discovery-account-unresolved"
            source_coverage.append(
                {
                    "alias": repo["alias"],
                    "account": None,
                    "status": "partial",
                    "reasons": [reason],
                }
            )
            continue
        rate_command = ["gh", "api", "rate_limit"]
        rate = run_json(rate_command, timeout=15, attempts=1)
        collector.save(
            f"github-rate:{repo['alias']}",
            "github-rate",
            rate_command,
            {"repo": repo["full_name"]},
            rate,
        )
        rate_valid = (
            rate.status == "complete"
            and isinstance(rate.data, dict)
            and isinstance(rate.data.get("resources"), dict)
            and isinstance(rate.data["resources"].get("search"), dict)
        )
        rate_reason = None if rate_valid else (rate.error or "invalid-rate-schema")
        if rate_valid:
            pace_for_search(rate)
        discovered, repo_gaps = search_candidates(
            collector, repo, author, start.date(), (end - timedelta(days=1)).date()
        )
        search_keys.update(discovered)
        candidates.update(discovered)
        source_coverage.append(
            {
                "alias": repo["alias"],
                "account": author,
                "status": "complete" if rate_valid and not repo_gaps else "partial",
                "reasons": sorted(
                    set(repo_gaps + ([] if rate_reason is None else [rate_reason]))
                ),
            }
        )
    live_prs, view_gaps = collect_pr_views(collector, candidates)

    finished_at = utc_now_iso()
    run = {
        "schema_version": 1,
        "run_id": str(uuid.uuid4()),
        "month": args.month,
        "window": {
            "start": start.isoformat().replace("+00:00", "Z"),
            "end_exclusive": end.isoformat().replace("+00:00", "Z"),
        },
        "collection_started_at": started_at,
        "collection_finished_at": finished_at,
        "max_capture_age_seconds": MAX_CAPTURE_AGE_SECONDS,
        "measurement_basis_version": BASIS_VERSION,
        "gh": {
            "version": version,
            "hostname": "github.com",
            "active_account": reader,
            "auth_status": "success",
        },
        "input_hashes": {
            "workspace/context.md": sha256_file(context),
            "workspace/config.md": sha256_file(config_path),
            ".local-paths": sha256_file(local_paths_path),
        },
        "scope": {
            "repo_filter": args.repo,
            "expected_repos": scope,
            "local_availability": local,
            "github_sources": source_coverage,
        },
    }
    local_gaps = [
        f"{record['alias']}:local-{record['status']}"
        for record in local
        if record["status"] != "available"
    ]
    source_gaps = [
        f"{source['alias']}:{reason}"
        for source in source_coverage
        for reason in source.get("reasons", [])
    ]
    capture_gaps = [
        f"{entry['source_id']}:{entry.get('error_category') or entry['status']}"
        for entry in collector.captures
        if entry["kind"] != "github-pr" and entry["status"] != "complete"
    ]
    evidence = build_evidence(
        args.month,
        run,
        collector.captures,
        effort_records,
        live_prs,
        search_keys,
        local_gaps + source_gaps + capture_gaps + view_gaps,
    )
    atomic_json(bundle / "run.json", run)
    atomic_json(bundle / "evidence.json", evidence)
    output = {
        "run_id": run["run_id"],
        "bundle": str(bundle.resolve()),
        "coverage": evidence["coverage"],
        "totals": evidence["totals"],
    }
    print(
        json.dumps(output, indent=2, sort_keys=True)
        if args.format == "json"
        else f"run_id={run['run_id']} coverage={evidence['coverage']['status']}"
    )
    return 0


def capture_data(
    bundle: Path, entries: list[dict[str, Any]], started: datetime, finished: datetime
) -> dict[str, Any]:
    values: dict[str, Any] = {}
    for entry in entries:
        path = safe_child(bundle, entry["capture_path"])
        if not path.is_file():
            raise EvidenceError(f"capture is missing: {entry['source_id']}")
        raw = path.read_bytes()
        if sha256_bytes(raw) != entry["sha256"]:
            raise EvidenceError(f"capture hash mismatch: {entry['source_id']}")
        kind_hit = secret_kind(raw)
        if kind_hit:
            raise EvidenceError(f"sensitive capture refused: {kind_hit}")
        collected = parse_time(entry["collected_at"])
        if (
            collected < started
            or collected > finished
            or collected > datetime.now(timezone.utc) + timedelta(seconds=5)
        ):
            raise EvidenceError(
                f"capture timestamp outside collection interval: {entry['source_id']}"
            )
        if entry["kind"] == "effort-inventory":
            continue
        try:
            value = json.loads(raw)
        except json.JSONDecodeError as exc:
            if entry["status"] == "complete":
                raise EvidenceError(
                    f"complete capture is malformed: {entry['source_id']}"
                ) from exc
            value = None
        record_count = (
            len(value)
            if isinstance(value, list)
            else (1 if isinstance(value, dict) else 0)
        )
        if entry.get("record_count") != record_count:
            raise EvidenceError(f"capture record count mismatch: {entry['source_id']}")
        values[entry["source_id"]] = value
    return values


def validate_capture_contract(
    entries: list[dict[str, Any]], run: dict[str, Any]
) -> None:
    source_ids: set[str] = set()
    capture_paths: set[str] = set()
    repos = {repo["alias"]: repo for repo in run["scope"]["expected_repos"]}
    raw_sources = run["scope"].get("github_sources", [])
    if not isinstance(raw_sources, list) or any(
        not isinstance(source, dict) for source in raw_sources
    ):
        raise EvidenceError("invalid GitHub source coverage")
    expected_sources = {
        source.get("alias"): source.get("account") for source in raw_sources
    }
    if len(expected_sources) != len(raw_sources) or set(expected_sources) != set(repos):
        raise EvidenceError("GitHub source coverage does not match scope")
    seen_inventory = False
    seen_rate: set[str] = set()
    seen_search: set[str] = set()
    for entry in entries:
        source_id = entry.get("source_id")
        capture_path = entry.get("capture_path")
        if not isinstance(source_id, str) or source_id in source_ids:
            raise EvidenceError("duplicate or invalid capture source ID")
        if not isinstance(capture_path, str) or capture_path in capture_paths:
            raise EvidenceError("duplicate or invalid capture path")
        source_ids.add(source_id)
        capture_paths.add(capture_path)
        if entry.get("status") not in {"complete", "partial", "failed"}:
            raise EvidenceError(f"invalid capture status: {source_id}")
        if (entry["status"] == "complete") != (entry.get("error_category") is None):
            raise EvidenceError(f"capture status and error disagree: {source_id}")
        attempts = entry.get("attempt_count")
        if not isinstance(attempts, int) or not 1 <= attempts <= GH_ATTEMPTS:
            raise EvidenceError(f"invalid capture attempt count: {source_id}")
        if not isinstance(entry.get("record_count"), int) or entry["record_count"] < 0:
            raise EvidenceError(f"invalid capture record count: {source_id}")
        if not re.fullmatch(r"[0-9a-f]{64}", str(entry.get("sha256", ""))):
            raise EvidenceError(f"invalid capture hash: {source_id}")
        kind = entry.get("kind")
        command = entry.get("command")
        if kind == "effort-inventory":
            if (
                seen_inventory
                or source_id != "effort-inventory"
                or capture_path != "captures/effort-inventory.txt"
            ):
                raise EvidenceError("invalid effort inventory identity")
            if (
                entry.get("logical_window") != {"month": run["month"]}
                or not isinstance(command, list)
                or any(
                    not isinstance(item, list)
                    or item[:2] != ["bash", ".claude/scripts/month-efforts.sh"]
                    or len(item) != 4
                    for item in command
                )
            ):
                raise EvidenceError("invalid effort inventory command")
            seen_inventory = True
            continue
        if not isinstance(command, list) or any(
            not isinstance(item, str) for item in command
        ):
            raise EvidenceError(f"invalid capture command: {source_id}")
        if kind == "github-rate":
            match = re.fullmatch(r"github-rate:(.+)", source_id)
            if (
                not match
                or match.group(1) not in repos
                or expected_sources.get(match.group(1)) is None
                or command != ["gh", "api", "rate_limit"]
            ):
                raise EvidenceError(f"invalid rate capture: {source_id}")
            seen_rate.add(match.group(1))
        elif kind == "github-search":
            match = re.fullmatch(
                r"github-search:([^:]+):([^:]+):([0-9-]+\.\.[0-9-]+)", source_id
            )
            if not match or match.group(1) not in repos:
                raise EvidenceError(f"invalid search capture: {source_id}")
            alias, author, query = match.groups()
            window = entry.get("logical_window", {})
            expected_query = f"{window.get('start')}..{window.get('end')}"
            expected = [
                "gh",
                "search",
                "prs",
                "--repo",
                repos[alias]["full_name"],
                "--author",
                author,
                "--merged-at",
                expected_query,
                "--limit",
                "1000",
                "--json",
                "number,title,url,state,author,createdAt,closedAt",
            ]
            if (
                query != expected_query
                or author != expected_sources.get(alias)
                or command != expected
            ):
                raise EvidenceError(f"search capture command drift: {source_id}")
            seen_search.add(alias)
        elif kind == "github-pr":
            key = entry.get("logical_window", {}).get("pr")
            if (
                source_id != f"github-pr:{key}"
                or not isinstance(key, str)
                or re.fullmatch(r"[a-z0-9_.-]+/[a-z0-9_.-]+#[1-9][0-9]*", key) is None
            ):
                raise EvidenceError(f"invalid PR capture: {source_id}")
            owner_repo, number = key.split("#", 1)
            expected = [
                "gh",
                "pr",
                "view",
                number,
                "--repo",
                command[5] if len(command) > 5 else "",
                "--json",
                "number,title,state,mergedAt,author,url",
            ]
            if command != expected or command[5].lower() != owner_repo:
                raise EvidenceError(f"PR capture command drift: {source_id}")
        else:
            raise EvidenceError(f"unsupported capture kind: {kind}")
    if not seen_inventory:
        raise EvidenceError("effort inventory capture is missing")
    for alias, account in expected_sources.items():
        if account and (alias not in seen_rate or alias not in seen_search):
            raise EvidenceError(f"missing discovery capture for {alias}")


@dataclass
class SearchPartitionWalk:
    """Walk one repo's canonical month partition, halving a window that hit the cap.

    GitHub search answers at most 1000 results, so a month that reaches the cap says
    nothing about what it left out. The walk splits such a window in half and reads
    each half, and records `search-cap-one-day` when a single day is still capped -
    the one case the partition cannot resolve.
    """

    alias: str
    account: str
    full_name: str
    searches: dict[tuple[str, str, str], dict[str, Any]]
    values: dict[str, Any]
    visited: set[tuple[str, str, str]]
    search_keys: set[str]
    reasons: list[str]

    def visit(self, window_start: date, window_end: date) -> None:
        query = f"{window_start.isoformat()}..{window_end.isoformat()}"
        index = (self.alias, self.account, query)
        entry = self.searches.get(index)
        if entry is None:
            raise EvidenceError(f"missing canonical search capture: {self.alias}:{query}")
        self.visited.add(index)
        value = self.values.get(entry["source_id"])
        if entry["status"] != "complete" or not isinstance(value, list):
            self.reasons.append(entry.get("error_category") or "search-failed")
            return
        if not self._collect(value):
            self.reasons.append("search-schema")
            return
        if len(value) < 1000:
            return
        if window_start == window_end:
            self.reasons.append("search-cap-one-day")
            return
        midpoint = window_start + timedelta(days=(window_end - window_start).days // 2)
        self.visit(window_start, midpoint)
        self.visit(midpoint + timedelta(days=1), window_end)

    def _collect(self, value: list[Any]) -> bool:
        """Record every well-formed hit; return False when any item failed the schema."""
        intact = True
        for item in value:
            url = str(item.get("url", "")) if isinstance(item, dict) else ""
            match = FULL_PR_RE.fullmatch(url)
            author = item.get("author") if isinstance(item, dict) else None
            if not (
                match
                and f"{match.group(1)}/{match.group(2)}".lower() == self.full_name.lower()
                and int(match.group(3)) == item.get("number")
                and isinstance(author, dict)
                and author.get("login") == self.account
            ):
                intact = False
                continue
            self.search_keys.add(pr_key(url))
        return intact


def reconstruct_discovery(
    entries: list[dict[str, Any]],
    values: dict[str, Any],
    scope: list[dict[str, str]],
    accounts: dict[str, str | None],
    start: date,
    end: date,
) -> tuple[list[dict[str, Any]], set[str]]:
    rates = {
        entry["source_id"].removeprefix("github-rate:"): entry
        for entry in entries
        if entry["kind"] == "github-rate"
    }
    searches: dict[tuple[str, str, str], dict[str, Any]] = {}
    for entry in entries:
        if entry["kind"] != "github-search":
            continue
        alias, author, query = entry["source_id"].split(":", 3)[1:]
        searches[(alias, author, query)] = entry

    visited: set[tuple[str, str, str]] = set()
    search_keys: set[str] = set()
    sources: list[dict[str, Any]] = []
    for repo in scope:
        alias = repo["alias"]
        account = accounts[alias]
        if not account:
            sources.append(
                {
                    "alias": alias,
                    "account": None,
                    "status": "partial",
                    "reasons": ["discovery-account-unresolved"],
                }
            )
            continue

        reasons: list[str] = []
        rate_entry = rates[alias]
        rate_value = values.get(rate_entry["source_id"])
        if rate_entry["status"] != "complete":
            reasons.append(rate_entry.get("error_category") or "rate-limit-unavailable")
        elif not (
            isinstance(rate_value, dict)
            and isinstance(rate_value.get("resources"), dict)
            and isinstance(rate_value["resources"].get("search"), dict)
        ):
            reasons.append("invalid-rate-schema")

        SearchPartitionWalk(
            alias=alias,
            account=account,
            full_name=repo["full_name"],
            searches=searches,
            values=values,
            visited=visited,
            search_keys=search_keys,
            reasons=reasons,
        ).visit(start, end)
        reasons = sorted(set(reasons))
        sources.append(
            {
                "alias": alias,
                "account": account,
                "status": "partial" if reasons else "complete",
                "reasons": reasons,
            }
        )

    if set(searches) != visited:
        raise EvidenceError(
            "unexpected search capture outside canonical month partition"
        )
    return sources, search_keys


def reconstruct_live_prs(
    entries: list[dict[str, Any]], values: dict[str, Any]
) -> tuple[dict[str, dict[str, Any]], list[str]]:
    live: dict[str, dict[str, Any]] = {}
    gaps: list[str] = []
    for entry in entries:
        value = values.get(entry["source_id"])
        if entry["kind"] != "github-pr":
            continue
        key = entry["logical_window"]["pr"]
        if entry["status"] != "complete" or not isinstance(value, dict):
            gaps.append(f"{key}:{entry.get('error_category') or 'view-failed'}")
            continue
        try:
            _, number = key.split("#", 1)
            command = entry.get("command")
            if not isinstance(command, list) or "--repo" not in command:
                raise ValueError("PR view command is missing --repo")
            owner, repo = str(command[command.index("--repo") + 1]).split("/", 1)
            if pr_key(canonical_pr(owner, repo, number)) != key:
                raise ValueError("PR view command targets another PR")
            if int(value["number"]) != int(number):
                raise ValueError("PR identity mismatch")
            canonical, owner, repo = view_identity(
                key, int(number), str(value["url"])
            )
            if not isinstance(value["title"], str) or not isinstance(
                value["state"], str
            ):
                raise TypeError("invalid PR fields")
            merged_at = value.get("mergedAt")
            if merged_at is not None:
                parse_time(merged_at)
            author = value.get("author")
            if author is not None and (
                not isinstance(author, dict) or not isinstance(author.get("login"), str)
            ):
                raise TypeError("invalid PR author")
        except (IndexError, KeyError, TypeError, ValueError) as exc:
            raise EvidenceError(f"invalid canonical PR capture: {key}") from exc
        live[key] = {
            "id": f"pr:{pr_key(canonical)}",
            "url": canonical,
            "owner": owner,
            "repo": repo,
            "number": int(number),
            "title": value["title"][:1000],
            "author": author.get("login") if author else None,
            "state": value["state"],
            "merged_at": merged_at,
            "source_ids": [entry["source_id"]],
        }
    return live, gaps


def contract_tokens(evidence: dict[str, Any], evidence_sha: str) -> list[str]:
    required = [
        f"Evidence SHA: {evidence_sha}",
        f"Measurement basis: {BASIS_VERSION}",
        f"Coverage: {evidence['coverage']['status']}",
        f"Delivered efforts: {evidence['totals']['delivered_efforts']}",
        f"Merged delivery PRs in month: {evidence['totals']['merged_delivery_prs_in_month']}",
    ]
    if evidence["scope"].get("repo_filter"):
        required.append(f"Repo filter: {evidence['scope']['repo_filter']}")
    required.extend(record["url"] for record in evidence["prs"] if record["countable"])
    required.extend(
        effort["id"] for effort in evidence["efforts"] if effort["countable"]
    )
    return required


def token_present(item: str, haystack: str) -> bool:
    # A prefix match is how a count gate passes on the wrong number: plain
    # containment reads `Delivered efforts: 4` as satisfied by `40`, and a PR
    # cited as `/pull/1` as satisfied by a link to `/pull/12`.
    return any(
        not TOKEN_CONTINUATION.match(haystack[match.end() : match.end() + 1])
        for match in re.finditer(re.escape(item), haystack)
    )


def markdown_errors(
    markdown: Path, evidence: dict[str, Any], evidence_sha: str
) -> list[str]:
    text = markdown.read_text(encoding="utf-8")
    return [
        item
        for item in contract_tokens(evidence, evidence_sha)
        if not token_present(item, text)
    ]


class HtmlContractProbe(HTMLParser):
    """Reader-visible text and link targets, plus text a table holds outside a cell.

    Cell depth is reset by `<tr>` and re-set by each `<td>`/`<th>` rather than
    counted, so an unclosed cell cannot leave the probe permanently "inside a
    cell" and silently stop reporting. A nested table therefore over-reports
    instead of hiding a finding.
    """

    MUTE_TAGS: ClassVar[set[str]] = {"script", "style", "head", "title"}
    CELL_TAGS: ClassVar[set[str]] = {"td", "th"}

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.chunks: list[str] = []
        self.link_targets: list[str] = []
        self.stray_table_text: list[str] = []
        self.table_depth = 0
        self.in_cell = False
        self.mute_depth = 0

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        if not self.mute_depth and tag == "a":
            self.link_targets.extend(
                value for name, value in attrs if name == "href" and value
            )
        if tag in self.MUTE_TAGS:
            self.mute_depth += 1
        elif tag == "table":
            self.table_depth += 1
            self.in_cell = False
        elif tag == "tr":
            self.in_cell = False
        elif tag in self.CELL_TAGS:
            self.in_cell = True

    def handle_endtag(self, tag: str) -> None:
        if tag in self.MUTE_TAGS:
            self.mute_depth = max(0, self.mute_depth - 1)
        elif tag == "table":
            self.table_depth = max(0, self.table_depth - 1)
            self.in_cell = False
        elif tag == "tr" or tag in self.CELL_TAGS:
            self.in_cell = False

    def handle_data(self, data: str) -> None:
        if self.mute_depth:
            return
        self.chunks.append(data)
        if self.table_depth and not self.in_cell and data.strip():
            self.stray_table_text.append(data.strip()[:40])


def html_errors(
    document: Path, evidence: dict[str, Any], evidence_sha: str
) -> list[str]:
    probe = HtmlContractProbe()
    probe.feed(document.read_text(encoding="utf-8"))
    probe.close()
    # Joined on a space, not concatenated: a tag boundary separates what a reader
    # sees, so gluing `<p>…: 4</p><p>Merged…` would leave the count looking like
    # `4Merged` and fail its own boundary check.
    text = re.sub(r"\s+", " ", " ".join(probe.chunks))
    errors = [f"table text outside a cell: {item}" for item in probe.stray_table_text]
    for item in contract_tokens(evidence, evidence_sha):
        # A reader reaches a counted PR by clicking it, so an `<a href>` target
        # satisfies the contract that visible text alone would fail.
        if item.startswith("https://"):
            found = any(
                token_present(item, href) for href in probe.link_targets
            ) or token_present(item, text)
        else:
            found = token_present(re.sub(r"\s+", " ", item), text)
        if not found:
            errors.append(f"missing from HTML: {item}")
    return errors


def validate(args: argparse.Namespace) -> int:
    root = Path(args.root).expanduser()
    if root.is_symlink() or not root.is_dir():
        raise EvidenceError("root must be a real directory")
    root = root.resolve()
    month_bounds(args.month)
    manifest = Path(args.manifest).expanduser()
    if (
        manifest.is_symlink()
        or not manifest.is_file()
        or manifest.name != "evidence.json"
    ):
        raise EvidenceError("manifest must be a real evidence.json file")
    bundle = manifest.resolve().parent
    run_path = safe_child(bundle, "run.json")
    if not run_path.is_file():
        raise EvidenceError("run.json is missing")
    run_bytes = run_path.read_bytes()
    evidence_bytes = manifest.read_bytes()
    kind_hit = secret_kind(run_bytes) or secret_kind(evidence_bytes)
    if kind_hit:
        raise EvidenceError(f"sensitive manifest refused: {kind_hit}")
    run = json.loads(run_bytes)
    evidence = json.loads(evidence_bytes)
    if run.get("schema_version") != 1 or evidence.get("schema_version") != 1:
        raise EvidenceError("unsupported schema version")
    try:
        parsed_run_id = uuid.UUID(str(run.get("run_id")))
    except ValueError as exc:
        raise EvidenceError("invalid run ID") from exc
    if str(parsed_run_id) != run.get("run_id"):
        raise EvidenceError("non-canonical run ID")
    if (
        run.get("run_id") != evidence.get("run_id")
        or run.get("month") != args.month
        or evidence.get("month") != args.month
    ):
        raise EvidenceError("foreign run ID or month")
    if (
        run.get("measurement_basis_version") != BASIS_VERSION
        or evidence.get("measurement_basis_version") != BASIS_VERSION
    ):
        raise EvidenceError("measurement basis mismatch")
    if run.get("max_capture_age_seconds") != MAX_CAPTURE_AGE_SECONDS:
        raise EvidenceError("capture age contract drift")
    gh = run.get("gh")
    if not (
        isinstance(gh, dict)
        and isinstance(gh.get("version"), str)
        and bool(gh["version"])
        and gh.get("hostname") == "github.com"
        and isinstance(gh.get("active_account"), str)
        and bool(gh["active_account"])
        and gh.get("auth_status") == "success"
    ):
        raise EvidenceError("invalid GitHub collection metadata")
    expected_start, expected_end = month_bounds(args.month)
    expected_window = {
        "start": expected_start.isoformat().replace("+00:00", "Z"),
        "end_exclusive": expected_end.isoformat().replace("+00:00", "Z"),
    }
    if run.get("window") != expected_window:
        raise EvidenceError("month window drift")
    input_hashes = run.get("input_hashes")
    required_hashes = {"workspace/context.md", "workspace/config.md", ".local-paths"}
    if not isinstance(input_hashes, dict) or set(input_hashes) != required_hashes:
        raise EvidenceError("input hash set drift")
    for relative, expected in input_hashes.items():
        if sha256_file(required_file(root, relative)) != expected:
            raise EvidenceError(f"input hash drift: {relative}")
    started = parse_time(run["collection_started_at"])
    finished = parse_time(run["collection_finished_at"])
    now = datetime.now(timezone.utc)
    if started > finished or finished > now + timedelta(seconds=5):
        raise EvidenceError("invalid collection interval")
    if (now - finished).total_seconds() > run.get("max_capture_age_seconds", 0):
        raise EvidenceError("evidence bundle is stale")
    validate_capture_contract(evidence["captures"], run)
    values = capture_data(bundle, evidence["captures"], started, finished)
    required_file(root, "workspace/config.md")
    lookup = nase_config.load(root).get
    current_scope = parse_scope(
        required_file(root, "workspace/context.md"), run["scope"].get("repo_filter")
    )
    if current_scope != run["scope"].get("expected_repos"):
        raise EvidenceError("scope drift")
    expected_accounts = {
        repo["alias"]: discovery_account(repo, lookup) for repo in current_scope
    }
    recorded_accounts = {
        source["alias"]: source.get("account")
        for source in run["scope"].get("github_sources", [])
    }
    if expected_accounts != recorded_accounts:
        raise EvidenceError("discovery account drift")
    current_local = local_availability(
        current_scope,
        local_path_values(
            required_file(root, ".local-paths"),
            {repo["alias"] for repo in current_scope},
        ),
    )
    if current_local != run["scope"].get("local_availability"):
        raise EvidenceError("local availability drift")
    derived_sources, search_keys = reconstruct_discovery(
        evidence["captures"],
        values,
        current_scope,
        expected_accounts,
        expected_start.date(),
        (expected_end - timedelta(days=1)).date(),
    )
    if derived_sources != run["scope"].get("github_sources"):
        raise EvidenceError("GitHub source coverage does not match captures")
    live, view_gaps = reconstruct_live_prs(evidence["captures"], values)
    capture_gaps = [
        f"{entry['source_id']}:{entry.get('error_category') or entry['status']}"
        for entry in evidence["captures"]
        if entry["kind"] != "github-pr" and entry["status"] != "complete"
    ]
    source_gaps = [
        f"{source['alias']}:{reason}"
        for source in derived_sources
        for reason in source.get("reasons", [])
    ]
    local_gaps = [
        f"{record['alias']}:local-{record['status']}"
        for record in run["scope"].get("local_availability", [])
        if record["status"] != "available"
    ]
    current_efforts = efforts_for_scope(
        parse_efforts(root, scope_owners(current_scope)), current_scope
    )
    required_views = {
        pr_key(url)
        for effort in current_efforts
        for field in (
            "delivery_prs",
            "report_only_prs",
            "dependency_prs",
            "context_only_prs",
        )
        for url in effort[field]
    } | search_keys
    captured_views = {
        entry.get("logical_window", {}).get("pr")
        for entry in evidence["captures"]
        if entry.get("kind") == "github-pr"
    }
    if required_views != captured_views:
        detail = "missing" if required_views - captured_views else "unexpected"
        raise EvidenceError(f"{detail} canonical PR view capture")
    derived = build_evidence(
        args.month,
        run,
        evidence["captures"],
        current_efforts,
        live,
        search_keys,
        local_gaps + source_gaps + capture_gaps + view_gaps,
    )
    compared = (
        "measurement_basis_version",
        "scope",
        "coverage",
        "efforts",
        "prs",
        "totals",
    )
    mismatches = [
        field for field in compared if evidence.get(field) != derived.get(field)
    ]
    evidence_sha = sha256_file(manifest)
    missing_markdown: list[str] = []
    if args.markdown:
        markdown = Path(args.markdown).expanduser()
        if (
            markdown.is_symlink()
            or not markdown.is_file()
            or not inside(markdown.resolve(), bundle)
        ):
            raise EvidenceError("markdown must be a real file inside the bundle")
        missing_markdown = markdown_errors(markdown, evidence, evidence_sha)
    missing_html: list[str] = []
    if args.html:
        document = Path(args.html).expanduser()
        if (
            document.is_symlink()
            or not document.is_file()
            or not inside(document.resolve(), bundle)
        ):
            raise EvidenceError("html must be a real file inside the bundle")
        missing_html = html_errors(document, evidence, evidence_sha)
    validation = {
        "schema_version": 1,
        "run_id": run["run_id"],
        "validated_at": utc_now_iso(),
        "evidence_sha256": evidence_sha,
        "measurement_basis_version": BASIS_VERSION,
        "coverage": evidence["coverage"],
        "totals": evidence["totals"],
        "mismatched_fields": mismatches,
        "missing_markdown_contract": missing_markdown,
        "missing_html_contract": missing_html,
        "ok": not mismatches and not missing_markdown and not missing_html,
    }
    atomic_json(bundle / "validation.json", validation)
    print(
        json.dumps(validation, indent=2, sort_keys=True)
        if args.format == "json"
        else f"ok={str(validation['ok']).lower()} evidence_sha256={evidence_sha}"
    )
    return 0 if validation["ok"] else 1


def parser() -> argparse.ArgumentParser:
    root = argparse.ArgumentParser(description=__doc__)
    subparsers = root.add_subparsers(dest="command", required=True)
    command = subparsers.add_parser("collect")
    command.add_argument("--root", required=True)
    command.add_argument("--month", required=True)
    command.add_argument("--bundle", required=True)
    command.add_argument("--repo")
    command.add_argument("--format", choices=("text", "json"), default="text")
    command.set_defaults(handler=collect)
    command = subparsers.add_parser("validate")
    command.add_argument("--root", required=True)
    command.add_argument("--month", required=True)
    command.add_argument("--manifest", required=True)
    command.add_argument("--markdown")
    command.add_argument("--html")
    command.add_argument("--format", choices=("text", "json"), default="text")
    command.set_defaults(handler=validate)
    return root


def main() -> int:
    args = parser().parse_args()
    try:
        return int(args.handler(args))
    except (
        EvidenceError,
        OSError,
        UnicodeDecodeError,
        json.JSONDecodeError,
        KeyError,
        TypeError,
        ValueError,
    ) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    utf8_stdio()
    raise SystemExit(main())
