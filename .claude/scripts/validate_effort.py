#!/usr/bin/env python3
"""Validate effort documents against the shared lifecycle contract.

One command answers "is this effort doc well-formed" without inferring anything
live: frontmatter fields exist, their values come from the closed vocabularies in
`.claude/docs/effort-model.md`, the derived stage agrees with the status, and a
terminal status carries the delivery evidence the transition that wrote it
required. Structural classification itself stays in `effort-state.py` - this
script reads the same contract instead of restating it.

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
from nase_script import load_script, utf8_stdio

# `effort-state.py` owns the contract; the hyphenated file name needs load_script.
effort_state = load_script(
    "nase_effort_state", Path(__file__).resolve().parent / "effort-state.py"
)
DELIVERY_PR_KEY_RE = effort_state.DELIVERY_PR_KEY_RE
PR_REFERENCE_RE = effort_state.PR_REFERENCE_RE
REPO_FULL_NAME_RE = effort_state.REPO_FULL_NAME_RE
frontmatter_lines = effort_state.frontmatter_lines
frontmatter_span = effort_state.frontmatter_span
frontmatter_status = effort_state.frontmatter_status
lifecycle_line_ranges = effort_state.lifecycle_line_ranges
repo_tokens = effort_state.repo_tokens
stage_from_status = effort_state.stage_from_status
tracking_only_state = effort_state.tracking_only_state

# Authoritative vocabularies, `.claude/docs/effort-model.md` -> Status Vocabulary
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

CLOSURE_KEYS = ("closed_reason", "closure", "resolution", "superseded_by")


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
    if findings:
        return findings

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
    return findings


def collect(paths: list[Path]) -> list[Path]:
    """Every effort document below the given paths, sorted for stable output."""
    docs: list[Path] = []
    for path in paths:
        if path.is_dir():
            docs.extend(sorted(child for child in path.rglob("*.md") if child.is_file()))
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
