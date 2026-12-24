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
  blocked-by-active / -placeholder / -resolved  an unresolved `blocked-by` requires status
                                              `blocked` (offline checks only: status
                                              discipline, placeholder values, done/archive
                                              slug resolution; PR and Jira referents stay
                                              out of reach offline)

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
    FRONTMATTER_RE,
    canonical_bool,
    extract_frontmatter_scalar,
    normalize_scalar,
)
from nase_script import utf8_stdio

# The contract helpers below encode the shapes
# `.claude/docs/effort-lifecycle.md` states in prose; this file owns them.
# `design-precheck.py` imports `section_line_ranges` and `repo_tokens`.
DELIVERY_PR_KEY_RE = re.compile(r"(?i)^(pr|prs|phase_[\w-]*_pr)\s*:")
PR_REFERENCE_RE = re.compile(
    r"https://github\.com/[^/\s]+/[^/\s]+/pull/[1-9]\d*|\b[^/\s]+/[^#\s]+#[1-9]\d*"
)
REPO_FULL_NAME_RE = re.compile(r"^([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)$")
BLOCKED_BY_KEY_RE = re.compile(r"(?i)^blocked[-_]by\s*:")
NOTHING_BLOCKED_BY_RE = re.compile(r"(?i)^(none|n/?a|null|nil)$")
SLUG_SHAPE_RE = re.compile(r"^[a-z0-9][a-z0-9-]*$")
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
    match = FRONTMATTER_RE.match(text)
    return match.group(1).splitlines() if match else []


def frontmatter_span(lines: list[str]) -> tuple[int, int]:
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


def _blocked_by_values(raw: str) -> list[str]:
    if raw.startswith("[") and raw.endswith("]"):
        values = [part.strip().strip("'\"") for part in raw[1:-1].split(",")]
    else:
        values = [raw.strip("'\"")]
    return [value for value in values if value]


def blocked_by_entries(text: str) -> list[tuple[int, str]]:
    """`blocked-by` frontmatter values with their line numbers (scalar, block list, or flow list)."""
    lines = text.splitlines()
    if not lines or lines[0].strip() != "---":
        return []
    entries: list[tuple[int, str]] = []
    in_list = False
    for lineno, line in enumerate(lines[1:], start=2):
        stripped = line.strip()
        if stripped == "---":
            break
        if BLOCKED_BY_KEY_RE.match(line):
            in_list = True
            entries.extend(
                (lineno, value)
                for value in _blocked_by_values(line.split(":", 1)[1].strip())
            )
        elif in_list:
            if stripped.startswith("-"):
                entries.extend(
                    (lineno, value)
                    for value in _blocked_by_values(stripped.lstrip("-").strip())
                )
            elif stripped and not stripped.startswith("#"):
                in_list = False
    return entries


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


def _non_pr_delivery(text: str, lines: list[str], path: str) -> bool:
    kind, singleton = extract_frontmatter_scalar(text, "delivery")
    if not singleton or not kind:
        return False
    rows = [line for start, end in lifecycle_line_ranges(lines) for line in lines[start - 1:end - 1]]
    if kind == "research" and extract_frontmatter_scalar(text, "scope")[0] == "exploration":
        return any(re.match(r"^- \[x\] Investigation delivered(?: - |: )\S", line) for line in rows)
    if kind == "historical-direct" and Path(path).parent.parent.name == "archive":
        return any(re.match(r"^- \[x\] Merged . \d{4}-\d\d-\d\d \(direct commit to \S", line) for line in rows)
    return False


def validate_text(text: str, path: str) -> list[Finding]:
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

    blocked_by = blocked_by_entries(text)
    if blocked_by:
        for line, value in blocked_by:
            if NOTHING_BLOCKED_BY_RE.match(value):
                add(
                    "blocked-by-placeholder",
                    '`blocked-by: none` still has no resolver; delete the key instead of writing a placeholder',
                    line,
                )
        if status and status != "blocked":
            add(
                "blocked-by-active",
                "unresolved `blocked-by` requires status `blocked`; remove the key when the referent clears",
                _key_line(lines, start, "blocked-by"),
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

    alternate = status == "completed" and _non_pr_delivery(text, lines, path)
    if status in {"awaiting-deploy", "completed"} and not alternate and not _has_delivery_pr(text, lines):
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


def repo_root(paths: list[Path]) -> Path | None:
    for path in paths:
        for candidate in (path, *path.parents):
            if (candidate / "workspace" / "efforts").is_dir():
                return candidate
    return None


def resolved_blocker_findings(path: Path, root: Path | None) -> list[Finding]:
    """A slug blocker whose effort doc is done or archived has resolved; the key must go."""
    if root is None:
        return []
    try:
        text = path.read_text(encoding="utf-8")
    except (OSError, UnicodeError):
        return []
    findings: list[Finding] = []
    done_dir = root / "workspace" / "efforts" / "done"
    archive_dir = root / "workspace" / "efforts" / "archive"
    for lineno, value in blocked_by_entries(text):
        if not SLUG_SHAPE_RE.match(value) or NOTHING_BLOCKED_BY_RE.match(value):
            continue
        if (done_dir / f"{value}.md").is_file() or any(archive_dir.glob(f"*/{value}.md")):
            findings.append(
                Finding(
                    str(path),
                    lineno,
                    "blocked-by-resolved",
                    f"`blocked-by` {value} is already done or archived; remove the key",
                    "error",
                )
            )
    return findings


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
    root = repo_root(roots)
    for doc in collect(roots):
        checked += 1
        findings = validate_file(doc) + resolved_blocker_findings(doc, root)
        for finding in findings:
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
