"""Read legacy daily snapshots without changing historical files."""

from __future__ import annotations

import re

SESSION = re.compile(r"^- \d{2}:\d{2} \| \S")
COMMIT = re.compile(r"^[a-f0-9]{7,40} ")


def split_activity(
    text: str,
) -> tuple[list[str], list[str], dict[tuple[str, str], str]]:
    sessions, other = [], []
    commits = {}
    in_commits = False
    repo = ""
    for line in text.splitlines():
        if line.startswith("## "):
            in_commits = line == "## Commits"
            repo = ""
        if SESSION.match(line):
            sessions.append(line)
        elif in_commits and line.startswith("**[") and line.endswith("]**"):
            repo = line
        elif repo and COMMIT.match(line):
            commits.setdefault((repo, line), line)
        elif line.strip() and line not in ("## Commits", "## Sessions"):
            other.append(line)
    return sessions, other, commits


def commit_lines(commits: dict[tuple[str, str], str]) -> list[str]:
    result = []
    previous = ""
    for (repo, _), row in commits.items():
        if repo != previous:
            result.append(repo)
            previous = repo
        result.append(row)
    return result
