#!/usr/bin/env python3
"""Text pre-check of a design draft, run before /nase:design scores it.

It reports shapes a script can see and never produces a verdict.

Usage: design-precheck.py DRAFT [--slug SLUG] [--efforts-dir DIR] [--format text|json]
Exits 0 with no finding, 1 with findings, 2 on an unreadable file or bad arguments.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys
from fnmatch import fnmatchcase
from typing import NamedTuple

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

from nase_git import resolve_root
from nase_script import utf8_stdio
from validate_effort import repo_tokens, section_line_ranges

PR_HEADER = ["PR", "Scope", "Depends on", "External blockers", "Touches", "fsd-ready"]
FENCE_RE = re.compile(r"^\s*(`{3,}|~{3,})(.*)$")
CELL_PART_RE = re.compile(r"`[^`]*`|\\\||.")
QUOTED_RE = re.compile(r"`([^`]+)`")
NUMBERED_RE = re.compile(r"^(\d+)[.)]\s")
COVERS_RE = re.compile(r"^- Criteri(?:on|a)\s+(\d+(?:(?:\s*,\s*and\s+|\s*,\s*|\s+and\s+|\s+to\s+)\d+)*)")
TARGET_RE = re.compile(r"Target PR count:\s*(\d+)")
OVERLAP_REASON_RE = re.compile(r" - (?:safe|dependency): \s*\S")


class Finding(NamedTuple):
    id: str
    line: int
    message: str


class Section(NamedTuple):
    heading: int
    lines: list[tuple[int, str]]


class Table(NamedTuple):
    header: list[str]
    line: int
    rows: list[tuple[int, dict[str, str]]]


def mask_fences(lines: list[str]) -> list[str]:
    masked: list[str] = []
    fence = ""
    for line in lines:
        match = FENCE_RE.match(line)
        if fence:
            masked.append("")
            if match and match.group(1).startswith(fence) and not match.group(2).strip():
                fence = ""
        elif match:
            masked.append("")
            fence = match.group(1)
        else:
            masked.append(line)
    return masked


def find_section(lines: list[str], name: str) -> Section | None:
    for tail in (r"\s*$", r" - "):
        ranges = section_line_ranges(lines, re.compile(rf"^(#{{2,3}})\s+{re.escape(name)}{tail}"))
        if ranges:
            start, end = ranges[0]
            return Section(start - 1, [(number, lines[number - 1]) for number in range(start, end)])
    return None


def split_row(line: str) -> list[str]:
    cells = [""]
    for part in CELL_PART_RE.findall(line.strip()):
        if part == "|":
            cells.append("")
        else:
            cells[-1] += part
    if not cells[-1].strip():
        cells.pop()
    return [cell.strip() for cell in cells[1:]]


def find_table(section: Section, column: str) -> Table | None:
    table: Table | None = None
    for number, line in section.lines:
        if not line.lstrip().startswith("|"):
            if table:
                break
            continue
        cells = split_row(line)
        if table is None:
            if column in cells:
                table = Table(cells, number, [])
        elif not all(re.fullmatch(r":?-+:?", cell) for cell in cells):
            table.rows.append((number, dict(zip(table.header, cells, strict=False))))
    return table


def check_tldr(lines: list[str]) -> list[Finding]:
    headings = [(n, line.rstrip()) for n, line in enumerate(lines, 1) if re.match(r"##\s", line)]
    if not headings or not re.fullmatch(r"##\s+TL;DR", headings[0][1]):
        return [Finding("tldr-shape", headings[0][0] if headings else 1, "the first ## heading is not ## TL;DR")]
    section = find_section(lines, "TL;DR")
    assert section
    missing = [
        label for label in ("- Now:", "- Blocker:", "- Next:")
        if not any(line.startswith(label) for _, line in section.lines)
    ]
    if missing:
        return [Finding("tldr-shape", section.heading, f"TL;DR lacks {', '.join(missing)}")]
    if len(headings) < 2 or not re.fullmatch(r"##\s+Lifecycle", headings[1][1]):
        line = headings[1][0] if len(headings) > 1 else section.heading
        return [Finding("tldr-shape", line, "the second ## heading is not ## Lifecycle")]
    return []


def check_intent(lines: list[str]) -> list[Finding]:
    section = find_section(lines, "Intent")
    if not section:
        return [Finding("intent-shape", 1, "no Intent section")]
    text = "\n".join(line for _, line in section.lines)
    missing = [label for label in ("Why:", "Done looks like:", "Not wanted:") if label not in text]
    if missing:
        return [Finding("intent-shape", section.heading, f"Intent lacks {', '.join(missing)}")]
    return []


def covered_criteria(lines: list[str]) -> set[int]:
    section = find_section(lines, "Validation")
    covered: set[int] = set()
    for _, line in section.lines if section else []:
        match = COVERS_RE.match(line)
        if not match:
            continue
        previous = 0
        for word, digits in re.findall(r"(to\s+)?(\d+)", match.group(1)):
            number = int(digits)
            covered.update(range(previous if word else number, number + 1))
            previous = number
    return covered


def check_criteria(lines: list[str]) -> list[Finding]:
    section = find_section(lines, "Success Criteria")
    if not section:
        return [Finding("criteria-shape", 1, "no Success Criteria section")]
    findings: list[Finding] = []
    table = find_table(section, "Check")
    numbered = [(n, int(match.group(1))) for n, line in section.lines if (match := NUMBERED_RE.match(line))]
    if table:
        for number, row in table.rows:
            cell = row.get("Check", "")
            if not QUOTED_RE.search(cell) and not cell.startswith("manual:"):
                findings.append(Finding(
                    "criterion-without-check", number,
                    "Check cell has no backtick-quoted command and does not start with manual:",
                ))
    elif numbered:
        covered = covered_criteria(lines)
        findings += [
            Finding("criterion-without-check", number, f"no Validation line starts with - Criterion {item}")
            for number, item in numbered if item not in covered
        ]
    else:
        findings.append(Finding(
            "criteria-shape", section.heading, "neither a table with a Check column nor a numbered list",
        ))
    headers: set[int] = set()
    previous_is_row = False
    for number, line in section.lines:
        is_row = line.lstrip().startswith("|")
        if is_row and not previous_is_row:
            headers.add(number)
        previous_is_row = is_row
    if not any(
        re.search(r"\bbaseline\b", line, re.IGNORECASE)
        for number, line in section.lines
        if number in headers or not line.lstrip().startswith("|")
    ):
        findings.append(Finding("baseline-missing", section.heading, "Success Criteria names no baseline"))
    return findings


def check_pr_plan(section: Section | None) -> list[Finding]:
    if not section:
        return [Finding("pr-plan-shape", 1, "no PR Plan section")]
    findings: list[Finding] = []

    def shape(line: int, message: str) -> None:
        findings.append(Finding("pr-plan-shape", line, message))

    target = next((match for _, line in section.lines if (match := TARGET_RE.search(line))), None)
    if not target:
        shape(section.heading, "lacks Target PR count: N")
    table = find_table(section, "Touches")
    if not table or table.header != PR_HEADER:
        shape(table.line if table else section.heading, f"lacks the header | {' | '.join(PR_HEADER)} |")
    if not table:
        return findings
    if target and len(table.rows) != int(target.group(1)):
        shape(table.line, f"{len(table.rows)} rows, Target PR count: {target.group(1)}")
    for number, row in table.rows:
        ready = row.get("fsd-ready")
        if ready is not None and not ready.startswith(("yes", "no - ")):
            shape(number, "fsd-ready starts with neither yes nor no - ")
    return findings


def notes(section: Section) -> list[str]:
    return [line for _, line in section.lines if not line.lstrip().startswith("|")]


def check_none_evidence(section: Section, table: Table) -> list[Finding]:
    if any(re.search(r"\b(?:evidence|none)\b", line, re.IGNORECASE) for line in notes(section)):
        return []
    return [
        Finding("none-without-evidence", number, "none has no evidence note in Scope or under the table")
        for number, row in table.rows
        if "none" in (row.get("Depends on", "").lower(), row.get("External blockers", "").lower())
        and not re.search(r"\bevidence\b", row.get("Scope", ""), re.IGNORECASE)
    ]


def paths_overlap(left: str, right: str) -> bool:
    return (
        left == right
        or fnmatchcase(left, right)
        or fnmatchcase(right, left)
        or (left.endswith("/") and right.startswith(left))
        or (right.endswith("/") and left.startswith(right))
    )


def touched(table: Table) -> list[tuple[int, str]]:
    return [(number, path) for number, row in table.rows for path in QUOTED_RE.findall(row.get("Touches", ""))]


def read_doc(path: pathlib.Path) -> tuple[str, list[str]]:
    lines = path.read_text(encoding="utf-8-sig").splitlines()
    repos = repo_tokens(lines)
    return repos[0] if repos else "", mask_fences(lines)


def own_slug(path: pathlib.Path) -> str:
    return path.stem.removeprefix("draft-")


def check_overlap(
    draft: pathlib.Path, repo: str, section: Section, table: Table, slug: str, efforts: pathlib.Path
) -> list[Finding]:
    if not repo:
        return []
    mine = touched(table)
    declared = [
        line for line in notes(section)
        if line.startswith("- Overlap with") and OVERLAP_REASON_RE.search(line)
    ]
    findings: list[Finding] = []
    for other in sorted(efforts.glob("*.md")):
        other_slug = own_slug(other)
        if other_slug == slug or other.resolve() == draft.resolve():
            continue
        other_repo, other_lines = read_doc(other)
        other_plan = find_section(other_lines, "PR Plan")
        other_table = find_table(other_plan, "Touches") if other_plan else None
        if other_repo != repo or not other_table:
            continue
        theirs = [path for _, path in touched(other_table)]
        reported: set[str] = set()
        for number, path in mine:
            if path in reported or not any(paths_overlap(path, their) for their in theirs):
                continue
            reported.add(path)
            if not any(f"`{other_slug}`" in line and f"`{path}`" in line for line in declared):
                findings.append(Finding(
                    "touches-overlap", number,
                    f"`{path}` overlaps `{other_slug}` and no - Overlap with line covers it",
                ))
    return findings


def check(draft: pathlib.Path, slug: str, efforts: pathlib.Path) -> list[Finding]:
    repo, lines = read_doc(draft)
    plan = find_section(lines, "PR Plan")
    table = find_table(plan, "Touches") if plan else None
    findings = check_tldr(lines) + check_intent(lines) + check_criteria(lines) + check_pr_plan(plan)
    if plan and table:
        findings += check_none_evidence(plan, table)
        findings += check_overlap(draft, repo, plan, table, slug, efforts)
    return findings


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="design-precheck", description="Text pre-check of a design draft")
    parser.add_argument("draft", type=pathlib.Path)
    parser.add_argument("--slug")
    parser.add_argument("--efforts-dir", type=pathlib.Path)
    parser.add_argument("--format", choices=("text", "json"), default="text")
    args = parser.parse_args(argv)
    if args.efforts_dir and not args.efforts_dir.is_dir():
        parser.error(f"not a directory: {args.efforts_dir}")
    efforts = args.efforts_dir or resolve_root() / "workspace" / "efforts"
    try:
        findings = check(args.draft, args.slug or own_slug(args.draft), efforts)
    except (OSError, UnicodeDecodeError) as exc:
        print(f"design-precheck: {exc}", file=sys.stderr)
        return 2
    if args.format == "json":
        print(json.dumps({"findings": [finding._asdict() for finding in findings]}))
    else:
        for finding in findings:
            print(f"{finding.id}: line {finding.line}: {finding.message}")
    return 1 if findings else 0


if __name__ == "__main__":
    utf8_stdio()
    raise SystemExit(main())
