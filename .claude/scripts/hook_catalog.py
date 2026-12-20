#!/usr/bin/env python3
"""One checker for hook wiring facts.

`.claude/settings.json` is the single source of what is registered. This script
checks both directions and the documented surface:

- every registered hook exists under `.claude/hooks/`,
- every hook file on disk is registered somewhere,
- every registered hook is named in `docs/architecture.md`,
- the critical wirings below are still present,
- each PreToolUse guard still selects the tool names it guards, and the guard
  body still recognizes them,
- `worktree-log.sh` is never wired to `WorktreeCreate`.

`validate-workspace.sh` and `tests/check-all.sh` both call `--check`, so the
wiring policy lives here once instead of in two hand-kept lists.

Exit 0 = wiring intact, 1 = at least one broken fact, 2 = unreadable input.
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from nase_script import utf8_stdio

DISPATCH_RE = re.compile(r'hook-dispatch\.sh["\']?\s+([A-Za-z0-9_.-]+\.sh)')

# (event, hook file, matcher fragment or None). These are the wirings a behavior
# depends on; everything else is covered by the two-direction check above.
REQUIRED_WIRINGS = (
    ("SessionStart", "session-start.sh", None),
    ("SessionEnd", "stop-backup.sh", None),
    ("Stop", "stop-todos.sh", None),
    ("StopFailure", "track-session-failure.sh", None),
    ("PreCompact", "pre-compact-archive.sh", None),
    ("WorktreeRemove", "worktree-log.sh", None),
    ("UserPromptSubmit", "track-skill-prompt.sh", None),
    ("UserPromptExpansion", "track-skill-prompt.sh", "nase:"),
    ("UserPromptSubmit", "style-edit-detect.sh", None),
    ("PreToolUse", "block-dangerous-git.sh", "Bash"),
    ("PreToolUse", "external-cli-write-guard.sh", "Bash"),
    ("PreToolUse", "slack-send-guard.sh", "slack_"),
    ("PreToolUse", "atlassian-generic-write-guard.sh", "execute"),
    ("PreToolUse", "jira-write-guard.sh", "JiraIssue"),
    ("PreToolUse", "confluence-size-guard.sh", "Confluence"),
    ("PreToolUse", "daily-log-format-guard.sh", "Edit|Write"),
    ("PostToolUse", "track-kb-read.sh", "Read"),
    ("PostToolUse", "track-skill.sh", "Skill"),
    ("PostToolUse", "post-edit-shellcheck.sh", "Edit|Write"),
    ("PostToolUseFailure", "track-tool-failure.sh", None),
    ("SubagentStop", "track-subagent.sh", None),
)

# (hook file, tool names the matcher must still select, body file holding them).
# A guarded MCP write path that gets renamed upstream silently stops matching,
# and the guard then exits 0 on every call.
GUARDED_TOOL_NAMES = (
    (
        "confluence-size-guard.sh",
        (
            "updateConfluencePage",
            "updateConfluenceContent",
            "createConfluencePage",
            "createConfluenceContent",
        ),
        None,
    ),
    (
        "jira-write-guard.sh",
        (
            "addCommentToJiraIssue",
            "addOrEditJiraIssueComment",
            "transitionJiraIssue",
            "editJiraIssue",
            "createJiraIssue",
            "createIssueLink",
            "addGraphContext",
        ),
        "jira-write-guard.py",
    ),
    ("slack-send-guard.sh", ("slack_send_message", "slack_schedule_message"), None),
    ("atlassian-generic-write-guard.sh", ("executeWrite", "executeDestructive"), None),
)


def registered(settings: dict) -> list[tuple[str, str, str]]:
    """(event, matcher, hook file) for every registration."""
    rows: list[tuple[str, str, str]] = []
    for event, groups in settings.get("hooks", {}).items():
        for group in groups:
            matcher = group.get("matcher", "")
            rows.extend(
                (event, matcher, name)
                for hook in group.get("hooks", [])
                for name in DISPATCH_RE.findall(hook.get("command", ""))
            )
    return rows


def unreadable_commands(settings: dict) -> list[str]:
    """Dispatcher commands whose hook argument the regex cannot read.

    A command written with a new quoting style would otherwise validate nothing.
    """
    found: list[str] = []
    for groups in settings.get("hooks", {}).values():
        for group in groups:
            for hook in group.get("hooks", []):
                command = hook.get("command", "")
                if "hook-dispatch.sh" in command and not DISPATCH_RE.search(command):
                    found.append(command)
    return found


def wiring_map(rows: list[tuple[str, str, str]]) -> dict[str, list[dict[str, object]]]:
    events: dict[str, list[dict[str, object]]] = {}
    for event, matcher, name in rows:
        entries = events.setdefault(event, [])
        for entry in entries:
            if entry["matcher"] == matcher:
                entry["hooks"].append(name)  # type: ignore[union-attr]
                break
        else:
            entries.append({"matcher": matcher, "hooks": [name]})
    return events


def check(root: Path, settings: dict, architecture: str, architecture_name: str) -> list[str]:
    problems: list[str] = []
    rows = registered(settings)
    names = {name for _, _, name in rows}
    disk = {path.name for path in (root / ".claude/hooks").glob("*.sh")}

    problems += [
        f"cannot read the hook name from: {command}" for command in unreadable_commands(settings)
    ]

    problems += [
        f"{name} is registered in settings.json but missing from .claude/hooks/"
        for name in sorted(names - disk)
    ]
    problems += [
        f"{name} exists in .claude/hooks/ but is not registered in settings.json"
        for name in sorted(disk - names)
    ]
    problems += [
        f"{name} is registered in settings.json but not named in {architecture_name}"
        for name in sorted(names)
        if name not in architecture
    ]

    problems += [
        f"missing required wiring: {event} -> {hook}"
        + (f" with matcher containing {fragment!r}" if fragment else "")
        for event, hook, fragment in REQUIRED_WIRINGS
        if not any(
            e == event and name == hook and (fragment is None or fragment in matcher)
            for e, matcher, name in rows
        )
    ]

    for hook, tool_names, body_file in GUARDED_TOOL_NAMES:
        matchers = [matcher for _, matcher, name in rows if name == hook]
        body_path = root / ".claude/hooks" / (body_file or hook)
        try:
            body = body_path.read_text(encoding="utf-8")
        except OSError:
            problems.append(f"{hook}: cannot read guard body {body_path}")
            continue
        patterns = [re.compile(matcher) for matcher in matchers if matcher]
        for tool_name in tool_names:
            probe = f"mcp__server__{tool_name}"
            if not any(pattern.search(probe) for pattern in patterns):
                problems.append(f"{hook}: matcher no longer selects {tool_name}")
            if tool_name not in body:
                problems.append(f"{hook}: body no longer recognizes {tool_name}")

    if any(event == "WorktreeCreate" and name == "worktree-log.sh" for event, _, name in rows):
        problems.append("worktree-log.sh must not be wired to WorktreeCreate")

    return problems


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", default=str(Path(__file__).resolve().parents[2]))
    parser.add_argument("--settings", help="default: <root>/.claude/settings.json")
    parser.add_argument("--architecture", help="default: <root>/docs/architecture.md")
    parser.add_argument("--check", action="store_true", help="check the wiring (default)")
    parser.add_argument("--json", action="store_true", help="print the wiring map instead")
    args = parser.parse_args()
    root = Path(args.root)
    settings_path = Path(args.settings) if args.settings else root / ".claude/settings.json"
    architecture_path = (
        Path(args.architecture) if args.architecture else root / "docs/architecture.md"
    )

    try:
        settings = json.loads(settings_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        print(f"ERROR: cannot read {settings_path}: {exc}", file=sys.stderr)
        return 2

    if args.json:
        rows = registered(settings)
        print(
            json.dumps(
                {
                    "events": wiring_map(rows),
                    "disk_hooks": sorted(
                        path.name for path in (root / ".claude/hooks").glob("*.sh")
                    ),
                    "registered_count": len(rows),
                },
                indent=2,
                sort_keys=True,
            )
        )
        return 0

    try:
        architecture = architecture_path.read_text(encoding="utf-8")
    except OSError as exc:
        print(f"ERROR: cannot read {architecture_path}: {exc}", file=sys.stderr)
        return 2

    problems = check(
        root,
        settings,
        architecture,
        architecture_path.name,
    )
    if problems:
        for problem in problems:
            print(f"FAIL  {problem}", file=sys.stderr)
        return 1
    print(f"OK  hook wiring: {len(registered(settings))} registration(s) match disk and docs")
    return 0


if __name__ == "__main__":
    utf8_stdio()
    raise SystemExit(main())
