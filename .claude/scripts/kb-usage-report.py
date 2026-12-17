#!/usr/bin/env python3
"""Build a KB usage report from workspace/stats/kb-usage.jsonl."""

from __future__ import annotations

import argparse
import pathlib
import re
import sys
from collections import Counter, defaultdict
from datetime import datetime, timedelta, timezone
from typing import Any

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

from nase_domain_map import read_domain_map_text, strip_comments
from nase_git import resolve_root
from nase_json import read_jsonl_objects
from nase_script import load_script, utf8_stdio
from nase_time import parse_ts

KB_EXTENSIONS = {".md", ".sql"}
usage = load_script("kb_usage_log", pathlib.Path(__file__).with_name("kb-usage-log.py"))
READ_ACCESS = {"read", "section-read"}

# Skills that sweep the whole KB as their job. Their reads say nothing about whether a
# file helps real work, and they mark every file "read" (one run of kb-review alone
# covered 149 of 150), which hides the files nobody else touches.
MAINTENANCE_SKILLS = {
    "kb-review",
    "kb-update",
    "onboard",
    "learn",
    "terminology",
    "extract-skills",
    "doctor",
    "workspace:sync-skill-docs",
    "workspace:optimize-skills-from-lessons",
}
IDLE_DAYS = 60


def parse_now(value: str | None) -> datetime:
    if not value:
        return datetime.now(timezone.utc)
    parsed = parse_ts(value)
    if parsed is None:
        raise SystemExit(f"invalid --now value: {value}")
    return parsed


def normalize_kb_file(value: str) -> str | None:
    path = pathlib.PurePosixPath(value)
    parts = path.parts
    if len(parts) < 3 or parts[0] != "workspace" or parts[1] != "kb":
        return None
    normalized = path.as_posix()
    if normalized == "workspace/kb/.domain-map.md":
        return None
    if path.suffix.lower() not in KB_EXTENSIONS:
        return None
    return normalized


def load_events(
    root: pathlib.Path, now: datetime, window: str
) -> tuple[list[dict[str, Any]], int]:
    jsonl = root / "workspace" / "stats" / "kb-usage.jsonl"
    if not jsonl.exists():
        return [], 0

    cutoff: datetime | None = None
    if window != "all":
        cutoff = now - timedelta(days=int(window))

    events: list[dict[str, Any]] = []
    payloads, malformed = read_jsonl_objects(jsonl)
    for payload in payloads:
        ts = parse_ts(str(payload.get("ts", "")))
        file_path = normalize_kb_file(str(payload.get("file", "")))
        skill = str(payload.get("skill", "") or "unknown")
        access = str(payload.get("access", ""))
        source = str(payload.get("source", ""))
        session = str(payload.get("session", "") or "unknown")
        chars = payload.get("chars")
        if (
            ts is None
            or file_path is None
            or access not in usage.ALLOWED_ACCESS
            or source not in usage.ALLOWED_SOURCE
        ):
            malformed += 1
            continue
        if cutoff is not None and ts < cutoff:
            continue
        events.append(
            {
                "ts": ts,
                "skill": skill,
                "file": file_path,
                "access": access,
                "source": source,
                "session": session,
                "chars": chars if isinstance(chars, int) and chars >= 0 else None,
                "section": _clean_section(payload.get("section")),
            }
        )
    return events, malformed


def _clean_section(raw: Any) -> str | None:
    if not isinstance(raw, str):
        return None
    title = " ".join(raw.split())
    return title[:200] or None


def load_mapped_files(root: pathlib.Path) -> set[str]:
    path = root / "workspace" / "kb" / ".domain-map.md"
    if not path.exists():
        return set()
    mapped: set[str] = set()
    pattern = re.compile(r"workspace/kb/[^\s`)]+?\.(?:md|sql)\b")
    text = strip_comments(read_domain_map_text(path))
    for line in text.splitlines():
        for match in pattern.findall(line):
            normalized = normalize_kb_file(match)
            if normalized:
                mapped.add(normalized)
    return mapped


def sorted_counter(counter: Counter[str]) -> list[tuple[str, int]]:
    return sorted(counter.items(), key=lambda item: (-item[1], item[0]))


def last_used(events: list[dict[str, Any]], key: str, value: str) -> str:
    timestamps = [event["ts"] for event in events if event[key] == value]
    if not timestamps:
        return "-"
    return max(timestamps).strftime("%Y-%m-%dT%H:%M:%SZ")


def file_size(root: pathlib.Path, rel: str) -> str:
    try:
        return f"{(root / rel).stat().st_size / 1024:.0f}KB"
    except OSError:
        return "missing"


def table(headers: list[str], rows: list[list[str]]) -> list[str]:
    lines = [
        "| " + " | ".join(headers) + " |",
        "| " + " | ".join(["---"] * len(headers)) + " |",
    ]
    if rows:
        lines.extend("| " + " | ".join(row) + " |" for row in rows)
    else:
        lines.append("| none |" + " |".join([""] * (len(headers) - 1)) + " |")
    return lines


def build_report(
    root: pathlib.Path, args: argparse.Namespace
) -> tuple[str, dict[str, Any]]:
    now = parse_now(args.now)
    events, malformed = load_events(root, now, args.window)
    mapped = load_mapped_files(root)
    accessed_files = {event["file"] for event in events}
    read_files = {event["file"] for event in events if event["access"] in READ_ACCESS}
    surfaced_files = {
        event["file"]
        for event in events
        if event["access"] in {"resolve", "search-result"}
    }
    accessing_skills = {event["skill"] for event in events}
    unread_mapped = sorted(mapped - read_files)
    unobserved_mapped = sorted(mapped - accessed_files)

    consumer_events = [e for e in events if e["skill"] not in MAINTENANCE_SKILLS]
    consumer_read_files = {e["file"] for e in consumer_events if e["access"] in READ_ACCESS}
    consumer_read_events = sum(1 for e in consumer_events if e["access"] == "read")
    consumer_unread_mapped = sorted(mapped - consumer_read_files)
    idle_cutoff = now - timedelta(days=IDLE_DAYS)
    # Idle needs 60 days of history to mean anything. A ledger that started later than
    # that would list every file it never saw as idle.
    idle_applicable = (args.window == "all" or int(args.window) >= IDLE_DAYS) and any(
        e["ts"] <= idle_cutoff for e in events
    )
    consumer_recent_files = {
        e["file"] for e in consumer_events if e["ts"] >= idle_cutoff
    }
    idle_mapped = sorted(mapped - consumer_recent_files) if idle_applicable else []
    chars_by_file: Counter[str] = Counter()
    chars_reads: Counter[str] = Counter()
    for event in events:
        if event["access"] == "read" and event["chars"] is not None:
            chars_by_file[event["file"]] += event["chars"]
            chars_reads[event["file"]] += 1

    file_counts = Counter(event["file"] for event in events)
    skill_counts = Counter(event["skill"] for event in events)
    source_counts = Counter((event["access"], event["source"]) for event in events)
    skills_by_file: dict[str, set[str]] = defaultdict(set)
    files_by_skill: dict[str, set[str]] = defaultdict(set)
    for event in events:
        skills_by_file[event["file"]].add(event["skill"])
        files_by_skill[event["skill"]].add(event["file"])

    section_counts: Counter[tuple[str, str]] = Counter()
    section_last: dict[tuple[str, str], list[str]] = defaultdict(list)
    for event in consumer_events:
        if event["access"] == "section-read" and event["section"]:
            key = (event["file"], event["section"])
            section_counts[key] += 1
            section_last[key].append(event["ts"])
    top_n = int(args.top)
    top_files = sorted_counter(file_counts)[:top_n]
    top_skills = sorted_counter(skill_counts)[:top_n]
    source_rows = sorted(
        source_counts.items(), key=lambda item: (item[0][0], item[0][1])
    )
    report_date = now.date().isoformat()
    window_label = "all time" if args.window == "all" else f"last {args.window} days"

    lines: list[str] = [
        f"# KB Usage - {report_date}",
        "",
        "## Summary",
        f"- Window: {window_label}",
        f"- Events: {len(events)}",
        f"- KB files accessed: {len(accessed_files)}",
        f"- KB files read: {len(read_files)}",
        f"- KB files surfaced: {len(surfaced_files)}",
        f"- Skills accessing KB: {len(accessing_skills)}",
        f"- Unread mapped KB files: {len(unread_mapped)}",
        f"- Unobserved mapped KB files: {len(unobserved_mapped)}",
        f"- Consumer reads (maintenance skills excluded): {consumer_read_events}",
        f"- Consumer section reads: {sum(section_counts.values())}",
        "- File hooks and section retrievals can overlap. Do not add their counts.",
        f"- Mapped KB files never read by a consumer: {len(consumer_unread_mapped)}",
        "- Mapped KB files with no consumer event in the last "
        + (
            f"{IDLE_DAYS} days: {len(idle_mapped)}"
            if idle_applicable
            else f"{IDLE_DAYS} days: n/a (window or ledger is shorter)"
        ),
        f"- Malformed lines skipped: {malformed}",
        "",
    ]

    if not events:
        lines.extend(["No KB usage data yet.", ""])

    file_rows = [
        [
            f"`{file_path}`",
            str(count),
            ", ".join(sorted(skills_by_file[file_path])) or "unknown",
            last_used(events, "file", file_path),
        ]
        for file_path, count in top_files
    ]
    lines.extend(
        [
            "## Top KB Files by Access Event",
            *table(["File", "Events", "Skills", "Last accessed"], file_rows),
            "",
        ]
    )

    skill_rows = [
        [
            f"`{skill}`",
            str(count),
            str(len(files_by_skill[skill])),
            last_used(events, "skill", skill),
        ]
        for skill, count in top_skills
    ]
    lines.extend(
        [
            "## Top Skills",
            *table(["Skill", "Events", "Files", "Last accessed"], skill_rows),
            "",
        ]
    )

    source_table_rows = [
        [access, source, str(count)] for (access, source), count in source_rows
    ]
    lines.extend(
        [
            "## Access Source Breakdown",
            *table(["Access", "Source", "Events"], source_table_rows),
            "",
        ]
    )

    if section_counts:
        section_rows = [
            [
                f"`{file_path}`",
                section_title,
                str(count),
                max(section_last[(file_path, section_title)]).strftime("%Y-%m-%d"),
            ]
            for (file_path, section_title), count in sorted_counter(section_counts)[:top_n]
        ]
        lines.extend(
            [
                "## Top KB Sections Retrieved by Consumers",
                "Only explicit `kb-section.py get` events identify retrieved sections. Searches and file hooks cannot establish this.",
                *table(["File", "Section", "Events", "Last accessed"], section_rows),
                "",
            ]
        )

    lines.append("## Mapped KB Files Never Read By A Consumer")
    lines.append(
        f"Maintenance skills ({', '.join(sorted(MAINTENANCE_SKILLS))}) are left out, because "
        "they sweep every file."
    )
    if consumer_unread_mapped:
        lines.extend(
            f"- `{file_path}` ({file_size(root, file_path)})"
            for file_path in consumer_unread_mapped
        )
    else:
        lines.append("- none")
    lines.append("")

    if idle_applicable:
        lines.append(f"## Mapped KB Files Idle For {IDLE_DAYS} Days")
        if idle_mapped:
            lines.extend(
                f"- `{file_path}` ({file_size(root, file_path)})"
                for file_path in idle_mapped
            )
        else:
            lines.append("- none")
        lines.append("")

    top_chars = sorted_counter(chars_by_file)[:top_n]
    if top_chars:
        lines.extend(
            [
                "## Context Loaded By Read (characters)",
                *table(
                    ["File", "Characters", "Reads"],
                    [
                        [f"`{file_path}`", str(total), str(chars_reads[file_path])]
                        for file_path, total in top_chars
                    ],
                ),
                "",
            ]
        )

    lines.append("## Unread Mapped KB Files")
    lines.append(
        "Counts every skill, so one maintenance sweep marks the whole KB read. Use the "
        "consumer list above to investigate coverage."
    )
    if unread_mapped:
        lines.extend(f"- `{file_path}`" for file_path in unread_mapped)
    else:
        lines.append("- none")
    lines.append("")

    lines.append("## Unobserved Mapped KB Files")
    if unobserved_mapped:
        lines.extend(f"- `{file_path}`" for file_path in unobserved_mapped)
    else:
        lines.append("- none")
    lines.append("")

    lines.extend(
        [
            "`resolve` and `search-result` prove discovery only. Hook reads and explicit section retrievals show access, not influence. In this report, absence of a read event means unread, while absence of any event means unobserved. Neither proves obsolescence.",
            "",
        ]
    )

    summary = {
        "window_label": window_label,
        "events": len(events),
        "accessed_files": len(accessed_files),
        "read_files": len(read_files),
        "surfaced_files": len(surfaced_files),
        "skills": len(accessing_skills),
        "unread": len(unread_mapped),
        "unobserved": len(unobserved_mapped),
        "consumer_unread": len(consumer_unread_mapped),
        "idle": len(idle_mapped) if idle_applicable else None,
        "top_files": top_files,
        "top_skills": top_skills,
        "malformed": malformed,
    }
    return "\n".join(lines), summary


def format_summary(summary: dict[str, Any], output: pathlib.Path | None) -> str:
    def render_top(items: list[tuple[str, int]]) -> str:
        if not items:
            return "none"
        return ", ".join(f"{name} ({count})" for name, count in items[:5])

    lines = [
        f"KB usage summary ({summary['window_label']})",
        f"- Events: {summary['events']}",
        f"- KB files accessed: {summary['accessed_files']}",
        f"- KB files read: {summary['read_files']}",
        f"- KB files surfaced: {summary['surfaced_files']}",
        f"- Skills accessing KB: {summary['skills']}",
        f"- Unread mapped KB files: {summary['unread']}",
        f"- Unobserved mapped KB files: {summary['unobserved']}",
        f"- Mapped KB files never read by a consumer: {summary['consumer_unread']}",
        f"- Top files: {render_top(summary['top_files'])}",
        f"- Top skills: {render_top(summary['top_skills'])}",
    ]
    if summary["malformed"]:
        lines.append(f"- Malformed lines skipped: {summary['malformed']}")
    if output is not None:
        lines.append(f"- Report: {output.as_posix()}")
    return "\n".join(lines)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Generate KB usage telemetry report")
    parser.add_argument("--root")
    parser.add_argument("--window", default="30", help="day window, or all")
    parser.add_argument("--top", default=10, type=int)
    parser.add_argument("--output")
    parser.add_argument("--now", help="test-only current timestamp")
    parser.add_argument(
        "--verbose", action="store_true", help="print the full report to stdout"
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.window != "all":
        try:
            if int(args.window) < 0:
                raise ValueError
        except ValueError:
            parser.error("--window must be a non-negative integer or all")
    if args.top < 1:
        parser.error("--top must be a positive integer")

    root = resolve_root(args.root)
    report, summary = build_report(root, args)
    output_path = pathlib.Path(args.output).expanduser() if args.output else None
    if output_path is not None:
        output_path.parent.mkdir(parents=True, exist_ok=True)
        output_path.write_text(report + "\n", encoding="utf-8")

    if args.verbose or output_path is None:
        print(report)
    else:
        print(format_summary(summary, output_path))
    return 0


if __name__ == "__main__":
    utf8_stdio()
    raise SystemExit(main())
