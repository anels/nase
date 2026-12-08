#!/usr/bin/env python3
"""Validate effort documents against the shared lifecycle contract.

One command answers "is this effort doc well-formed" without inferring anything
live: frontmatter fields exist, their values come from the closed vocabularies in
`.claude/docs/effort-lifecycle.md`, the derived stage agrees with the status, and a
terminal status carries the delivery evidence its close required. State is the
file: this script is the offline gate, not a live reconciliation.

Checks (error unless marked warning):
  missing-frontmatter / missing-status        the one-file rule needs a header
  unknown-status / legacy-status (warning)    status vocabulary, `proposed` legacy
  unknown-scope                               scope vocabulary
  stage-mismatch                              `stage:` disagrees with the status
  invalid-tracking-only / invalid-partial     non-canonical lifecycle booleans
  missing-lifecycle-section                   non-umbrella doc with no `## Lifecycle`
  terminal-without-pr                         done state with no delivery PR recorded
  invalid-repo-token                          `repo:` is not `owner/name`
  misplaced-status                            terminal status in the active directory
                                              or an active status under done/archive

Usage: validate_effort.py [PATH ...]   (default: workspace/efforts, recursive)
Exit 0 when no errors were found; warnings do not fail the run.
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path
from typing import NamedTuple

sys.path.insert(0, str(Path(__file__).resolve().parent))

from frontmatter_scalar import (  # underscore module name, importable directly
    canonical_bool,
    extract_frontmatter_scalar,
    normalize_scalar,
)
from nase_script import utf8_stdio

# The contract helpers below encode the shapes
# `.claude/docs/effort-lifecycle.md` states in prose; this file owns them and
# `validate_effort.py` is their only consumer.
DELIVERY_PR_KEY_RE = re.compile(r"(?i)^(pr|prs|phase_[\w-]*_pr)\s*:")
PR_REFERENCE_RE = re.compile(
    r"https://github\.com/[^/\s]+/[^/\s]+/pull/[1-9]\d*|\b[^/\s]+/[^#\s]+#[1-9]\d*"
)
REPO_FULL_NAME_RE = re.compile(r"^([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)$")
REPO_KEY_RE = re.compile(r"(?i)^repo\s*:\s*(.+?)\s*$")
LIFECYCLE_HEADING_RE = re.compile(r"^(#{2,6})\s+Lifecycle\s*$", re.IGNORECASE)
HEADING_RE = re.compile(r"^(#{1,6})\s+\S")


def frontmatter_status(text: str) -> str:
    raw = extract_frontmatter_scalar(text, "status")[0]
    return "" if raw is None else normalize_scalar(raw)


def tracking_only_state(text: str) -> tuple[bool, bool]:
    """Return the ownership flag and whether its scalar is canonical.

    Terminal docs file under `archive/{year}/` instead of `done/`, so `done/`
    keeps meaning "work this workspace delivered". The flag is deliberately
    separate from `status: tracked`: status is overwritten by transitions,
    ownership is not.
    """
    raw, singleton = extract_frontmatter_scalar(text, "tracking_only")
    if not singleton:
        return False, False
    return canonical_bool(raw)


def frontmatter_lines(text: str) -> list[str]:
    """The frontmatter body as a list of lines, or [] when absent."""
    match = re.match(r"^---\s*\n(.*?)\n---\s*(?:\n|$)", text, re.DOTALL)
    return match.group(1).splitlines() if match else []


def frontmatter_span(lines: list[str]) -> tuple[int, int]:
    """1-indexed [start, end) span of the frontmatter body, or (1, 1) when absent."""
    if not lines or lines[0].strip() != "---":
        return 1, 1
    for index in range(2, len(lines) + 1):
        if lines[index - 1].strip() == "---":
            return 2, index
    return 1, 1


def repo_token(value: str) -> str:
    """The repository identifier in a `repo:` value, ignoring any trailing prose.

    Real effort docs annotate the key (`repo: acme/widget (live; was greenfield)`),
    so only the first token is the identifier. Reading the whole value instead
    rejects both as malformed, which fails the doc closed on a shape the
    frontmatter contract allows.
    """
    fields = value.split()
    return fields[0].strip("'\"") if fields else ""


def repo_tokens(lines: list[str]) -> list[str]:
    """Every frontmatter `repo:` identifier, trailing prose dropped."""
    start, end = frontmatter_span(lines)
    return [
        repo_token(match.group(1))
        for line in lines[start - 1 : end - 1]
        if (match := REPO_KEY_RE.match(line))
    ]


def section_line_ranges(
    lines: list[str], heading_re: re.Pattern[str]
) -> list[tuple[int, int]]:
    """1-indexed [start, end) spans of every section whose heading matches."""
    ranges: list[tuple[int, int]] = []
    for index, line in enumerate(lines, 1):
        match = heading_re.match(line)
        if not match:
            continue
        start = index + 1
        section_level = len(match.group(1))
        end = len(lines) + 1
        for next_index in range(start, len(lines) + 1):
            heading = HEADING_RE.match(lines[next_index - 1])
            if heading and len(heading.group(1)) <= section_level:
                end = next_index
                break
        ranges.append((start, end))
    return ranges


def lifecycle_line_ranges(lines: list[str]) -> list[tuple[int, int]]:
    """1-indexed [start, end) spans of every `## Lifecycle` section."""
    return section_line_ranges(lines, LIFECYCLE_HEADING_RE)


def stage_from_status(status: str, text: str) -> str:
    if status in {"proposed", "planned", "tracked"}:
        return "planning"
    if status in {"in-progress", "needs-revision", "blocked"}:
        return "implementing"
    if status in {"in-review", "merge-ready", "ready"}:
        return "in_review"
    if status in {"merged", "awaiting-deploy"}:
        return "awaiting_deploy"
    if PR_REFERENCE_RE.search(text):
        return "in_review"
    return "planning"

# Authoritative vocabularies, `.claude/docs/effort-lifecycle.md` -> Status Vocabulary
# and Scope Vocabulary. `proposed` predates the published list; `stage_from_status`
# still accepts it, so the validator keeps accepting it but says so.
EFFORT_STATUSES = frozenset(
    {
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
)
LEGACY_STATUSES = frozenset({"proposed"})
ACTIVE_EFFORT_STATUSES = EFFORT_STATUSES - {"completed", "wontfix"}
DONE_EFFORT_STATUSES = {"completed", "wontfix"}
EFFORT_SCOPES = frozenset({"quick-fix", "feature", "initiative", "exploration"})

ACTIVE_DOC_SOFT_LIMIT_BYTES = 60_000
CLOSURE_KEYS = ("closed_reason", "closure","resolution", "superseded_by")


class Finding(NamedTuple):
    path: str
    line: int
    code: str
    message: str
    severity: str  # "error" or "warning"


def _key_line(lines: list[str], start: int, key: str) -> int:
    """1-indexed file line of a frontmatter key, or the header start when absent."""
    pattern = re.compile(rf"^{re.escape(key)}\s*:", re.IGNORECASE)
    for offset, line in enumerate(lines):
        if pattern.match(line):
            return start + offset
    return start


def _has_delivery_pr(text: str, lines: list[str]) -> bool:
    """A delivery PR recorded in frontmatter (`pr:`/`prs:`/`phase_*_pr:`) or prose."""
    start, end = frontmatter_span(lines)
    for line in lines[start - 1 : end - 1]:
        match = DELIVERY_PR_KEY_RE.match(line)
        if match and match.group(0).split(":", 1)[1].strip():
            return True
    return PR_REFERENCE_RE.search(text) is not None


def validate_text(text: str, path: str) -> list[Finding]:
    """Run every offline check against one effort document."""
    findings: list[Finding] = []
    lines = text.splitlines()
    start, _end = frontmatter_span(lines)
    has_frontmatter = bool(frontmatter_lines(text))

    def add(code: str, message: str, line: int | None = None, severity: str = "error") -> None:
        findings.append(Finding(path, line if line is not None else start, code, message, severity))

    if not has_frontmatter:
        add("missing-frontmatter", "no YAML frontmatter; the lifecycle contract needs one")
        return findings

    status = frontmatter_status(text)
    if not extract_frontmatter_scalar(text, "status")[0]:
        add("missing-status", "frontmatter has no `status:` key", _key_line(lines, start, "status"))
    elif status and status not in EFFORT_STATUSES:
        if status in LEGACY_STATUSES:
            add(
                "legacy-status",
                f"status `{status}` predates the published vocabulary; "
                f"replace it with one of {sorted(EFFORT_STATUSES)}",
                _key_line(lines, start, "status"),
                severity="warning",
            )
        else:
            add(
                "unknown-status",
                f"status `{status}` is not in the vocabulary {sorted(EFFORT_STATUSES)}",
                _key_line(lines, start, "status"),
            )

    scope_raw = extract_frontmatter_scalar(text, "scope")[0]
    if scope_raw is not None:
        scope = normalize_scalar(scope_raw)
        if scope and scope not in EFFORT_SCOPES:
            add(
                "unknown-scope",
                f"scope `{scope}` is not in the vocabulary {sorted(EFFORT_SCOPES)}",
                _key_line(lines, start, "scope"),
            )

    stage_raw = extract_frontmatter_scalar(text, "stage")[0]
    if stage_raw is not None and status:
        stage = normalize_scalar(stage_raw)
        expected = stage_from_status(status, text)
        if stage and stage != expected:
            add(
                "stage-mismatch",
                f"stage `{stage}` disagrees with status `{status}` (expected `{expected}`)",
                _key_line(lines, start, "stage"),
            )

    _tracking_only, tracking_only_valid = tracking_only_state(text)
    if not tracking_only_valid:
        add(
            "invalid-tracking-only",
            "`tracking_only:` must be an unquoted true/false and appear at most once",
            _key_line(lines, start, "tracking_only"),
        )

    partial_raw, partial_singleton = extract_frontmatter_scalar(text, "partial_delivery")
    if partial_raw is not None and (not partial_singleton or not canonical_bool(partial_raw)[1]):
        add(
            "invalid-partial-delivery",
            "`partial_delivery:` must be an unquoted true/false and appear at most once",
            _key_line(lines, start, "partial_delivery"),
        )

    umbrella = extract_frontmatter_scalar(text, "children")[0] is not None
    if not lifecycle_line_ranges(lines) and not umbrella:
        add(
            "missing-lifecycle-section",
            "no `## Lifecycle` section; only umbrella docs (`children:`) may omit it",
        )

    for token in repo_tokens(lines):
        if not REPO_FULL_NAME_RE.match(token):
            add(
                "invalid-repo-token",
                f"`repo:` identifier `{token}` is not `owner/name`",
                _key_line(lines, start, "repo"),
            )

    if status in {"awaiting-deploy", "completed"} and not _has_delivery_pr(text, lines):
        add(
            "terminal-without-pr",
            f"status `{status}` requires a delivery PR (`pr:` frontmatter or a PR reference)",
        )
    if status == "wontfix":
        closed_reason = any(
            extract_frontmatter_scalar(text, key)[0] is not None for key in CLOSURE_KEYS
        )
        if not closed_reason and not _has_delivery_pr(text, lines):
            add(
                "terminal-without-pr",
                "status `wontfix` requires a closure key (closed_reason/closure/"
                "resolution/superseded_by) or a delivery PR",
            )

    return findings


def _placement(path: Path) -> str | None:
    """Where the doc sits relative to `workspace/efforts/`, or None when unknown."""
    if path.parent.name == "efforts":
        return "active"
    if path.parent.name == "done" or path.parent.parent.name == "archive":
        return "done"
    return None


def validate_file(path: Path) -> list[Finding]:
    try:
        text = path.read_text(encoding="utf-8")
    except (OSError, UnicodeError) as error:
        return [Finding(str(path), 1, "unreadable-file", f"cannot read the file: {error}", "error")]
    findings = validate_text(text, str(path))
    # Size is reported beside other findings, so a malformed doc cannot hide it.
    size = len(text.encode("utf-8"))
    oversized: list[Finding] = []
    if _placement(path) == "active" and size > ACTIVE_DOC_SOFT_LIMIT_BYTES:
        oversized.append(
            Finding(
                str(path),
                1,
                "oversized-effort",
                f"{size} bytes is over {ACTIVE_DOC_SOFT_LIMIT_BYTES}; move superseded "
                f"sections to history/{path.name}",
                "warning",
            )
        )
    if findings:
        return findings + oversized

    # Placement mirrors the Status Vocabulary tables: active statuses live
    # directly in `workspace/efforts/`, terminal ones under done/ or archive/.
    status = frontmatter_status(text)
    placement = _placement(path)
    if placement == "active" and status in DONE_EFFORT_STATUSES:
        findings.append(
            Finding(
                str(path),
                frontmatter_span(text.splitlines())[0],
                "misplaced-status",
                f"terminal status `{status}` belongs under done/ or archive/, not the active directory",
                "error",
            )
        )
    elif placement == "done" and status in ACTIVE_EFFORT_STATUSES:
        findings.append(
            Finding(
                str(path),
                frontmatter_span(text.splitlines())[0],
                "misplaced-status",
                f"active status `{status}` belongs directly in workspace/efforts/, not done/ or archive/",
                "error",
            )
        )
    return findings + oversized


def collect(paths: list[Path]) -> list[Path]:
    """Every effort document below the given paths, sorted for stable output.

    `history/` holds superseded sections, not effort documents, so a directory walk
    skips it.
    """
    docs: list[Path] = []
    for path in paths:
        if path.is_dir():
            docs.extend(
                sorted(
                    child
                    for child in path.rglob("*.md")
                    if child.is_file() and child.parent.name != "history"
                )
            )
        elif path.is_file() and path.suffix == ".md":
            docs.append(path)
    return docs


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Validate effort documents against the shared lifecycle contract."
    )
    parser.add_argument(
        "paths",
        nargs="*",
        help="effort documents or directories (default: workspace/efforts)",
    )
    args = parser.parse_args(argv)
    roots = [Path(argument) for argument in args.paths] or [Path("workspace/efforts")]

    errors = warnings = 0
    checked = 0
    for doc in collect(roots):
        checked += 1
        for finding in validate_file(doc):
            print(f"{finding.path}:{finding.line}: {finding.code}: {finding.message}")
            if finding.severity == "error":
                errors += 1
            else:
                warnings += 1
    print(
        f"{checked} file(s) checked, {errors} error(s), {warnings} warning(s)",
        file=sys.stderr,
    )
    return 1 if errors else 0


if __name__ == "__main__":
    utf8_stdio()
    sys.exit(main())
