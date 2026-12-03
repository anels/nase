#!/usr/bin/env python3
"""Read-only GitHub PR helper for nase PR workflows."""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor, as_completed
from functools import partial
from json import JSONDecodeError
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))

import nase_git
from nase_gh import run as nase_gh_run
from nase_script import utf8_stdio

# One `gh` call. Thread pagination issues many of them, so this bounds a single
# hung call, not the whole command.
GH_TIMEOUT_SECONDS = 60
# GNU `timeout`'s convention, so a caller can tell a stalled read from a gh error.
GH_TIMEOUT_EXIT = 124
# A read that ran but could not produce usable data (git timeout, bad JSON from gh,
# a pagination response without a cursor). Distinct from 2 (usage) and from gh's own
# exit code, which is passed through when gh itself fails.
READ_FAILED_EXIT = 3
# One error line, not a transcript: gh stderr can echo a request body or a header.
STDERR_MAX_CHARS = 600
_SECRET_RE = re.compile(
    r"(gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}"
    r"|(?i:bearer|token)\s+[A-Za-z0-9._~+/=-]{16,})"
)
# Concurrent `gh` reads. Bounded so a PR with many review threads cannot open one
# process per thread, and low enough to stay clear of GitHub's secondary rate limits.
GH_MAX_PARALLEL = 8
# `kb-search.sh` re-walks workspace/kb per call and is measurably the slowest thing
# this helper invokes, so it gets its own, wider bound.
KB_SEARCH_TIMEOUT_SECONDS = 45
# kb-search.sh's documented "no results" exit, per its usage header.
KB_SEARCH_NO_RESULTS_EXIT = 2

LIGHT_FIELDS = (
    "number",
    "title",
    "url",
    "body",
    "state",
    "isDraft",
    "mergeStateStatus",
    "headRefOid",
    "additions",
    "deletions",
    "changedFiles",
    "files",
    "baseRefName",
)

FULL_FIELDS = (
    "number",
    "title",
    "url",
    "body",
    "createdAt",
    "headRefOid",
    "headRefName",
    "baseRefName",
    "commits",
    "additions",
    "deletions",
    "changedFiles",
    "files",
    "state",
    "reviewDecision",
    "isDraft",
    "headRepository",
)

THREADS_QUERY = """
query($owner: String!, $repo: String!, $number: Int!, $threadCursor: String) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      headRefName
      headRefOid
      baseRefName
      headRepository {
        owner { login }
        name
        nameWithOwner
      }
      reviewThreads(first: 100, after: $threadCursor) {
        pageInfo {
          hasNextPage
          endCursor
        }
        nodes {
          id
          isResolved
          path
          line
          diffSide
          startLine
          originalLine
          originalStartLine
          subjectType
          comments(first: 100) {
            pageInfo {
              hasNextPage
              endCursor
            }
            nodes {
              id
              databaseId
              body
              author { login __typename }
              authorAssociation
              createdAt
            }
          }
        }
      }
    }
  }
}
""".strip()

THREAD_COMMENTS_QUERY = """
query($threadId: ID!, $commentCursor: String) {
  node(id: $threadId) {
    ... on PullRequestReviewThread {
      comments(first: 100, after: $commentCursor) {
        pageInfo {
          hasNextPage
          endCursor
        }
        nodes {
          id
          databaseId
          body
          author { login __typename }
          authorAssociation
          createdAt
        }
      }
    }
  }
}
""".strip()


class UsageError(ValueError):
    """Input did not identify a single GitHub PR."""


def parse_repo(repo: str) -> tuple[str, str]:
    match = re.fullmatch(r"([^/\s#?]+)/([^/\s#?]+)", repo.strip())
    if not match:
        raise UsageError(f"invalid repo '{repo}', expected owner/repo")
    return match.group(1), match.group(2)


def parse_pr_ref(ref: str, repo_hint: str | None = None) -> dict[str, Any]:
    text = ref.strip()

    patterns = (
        r"https?://github\.com/([^/\s#?]+)/([^/\s#?]+)/pull/([0-9]+)(?:[/?#].*)?",
        r"github\.com/([^/\s#?]+)/([^/\s#?]+)/pull/([0-9]+)(?:[/?#].*)?",
        r"([^/\s#?]+)/([^/\s#?]+)/pull/([0-9]+)",
        r"([^/\s#?]+)/([^/\s#?]+)#([0-9]+)",
    )
    for pattern in patterns:
        match = re.fullmatch(pattern, text)
        if match:
            owner, repo, number = match.groups()
            return normalized_pr(owner, repo, int(number))

    if re.fullmatch(r"[0-9]+", text):
        if not repo_hint:
            raise UsageError("number-only PR references require --repo owner/repo")
        owner, repo = parse_repo(repo_hint)
        return normalized_pr(owner, repo, int(text))

    raise UsageError(f"could not parse GitHub PR reference: {ref!r}")


def normalized_pr(owner: str, repo: str, number: int) -> dict[str, Any]:
    return {
        "owner": owner,
        "repo": repo,
        "repo_full_name": f"{owner}/{repo}",
        "number": number,
        "url": f"https://github.com/{owner}/{repo}/pull/{number}",
    }


def gh_metadata_args(pr: dict[str, Any], variant: str) -> list[str]:
    fields = LIGHT_FIELDS if variant == "light" else FULL_FIELDS
    return [
        "gh",
        "pr",
        "view",
        str(pr["number"]),
        "--repo",
        pr["repo_full_name"],
        "--json",
        ",".join(fields),
    ]


def gh_review_comments_args(pr: dict[str, Any]) -> list[str]:
    return [
        "gh",
        "api",
        f"repos/{pr['repo_full_name']}/pulls/{pr['number']}/comments",
        "--paginate",
    ]


def gh_reviews_args(pr: dict[str, Any]) -> list[str]:
    return [
        "gh",
        "api",
        f"repos/{pr['repo_full_name']}/pulls/{pr['number']}/reviews",
        "--paginate",
    ]


def gh_issue_comments_args(pr: dict[str, Any]) -> list[str]:
    return [
        "gh",
        "api",
        f"repos/{pr['repo_full_name']}/issues/{pr['number']}/comments",
        "--paginate",
    ]


def gh_checks_args(pr: dict[str, Any], required: bool) -> list[str]:
    """`gh pr checks` reads GraphQL `isRequired`, which a normal contributor can query.

    The branch-protection REST endpoint answers 403 to anyone without admin rights, so
    it is not used. `--required` filters to the checks branch protection waits on.
    """
    args = [
        "gh",
        "pr",
        "checks",
        str(pr["number"]),
        "--repo",
        pr["repo_full_name"],
        "--json",
        "name,bucket,state",
    ]
    if required:
        args.append("--required")
    return args


def gh_viewer_args() -> list[str]:
    """The authenticated login, for the caller's own-PR check.

    Both `/nase:discuss-pr` (review-state eligibility: GitHub forbids approving your
    own PR) and `/nase:address-comments` (drop the PR author from reviewer pings)
    needed this and each made a serial `gh api user` call at the write boundary.
    It rides along in the batch that is already fanning out.
    """
    return ["gh", "api", "user", "--jq", ".login"]


def gh_threads_args(pr: dict[str, Any], thread_cursor: str | None = None) -> list[str]:
    args = [
        "gh",
        "api",
        "graphql",
        "-f",
        f"owner={pr['owner']}",
        "-f",
        f"repo={pr['repo']}",
        "-F",
        f"number={pr['number']}",
    ]
    if thread_cursor:
        args.extend(["-f", f"threadCursor={thread_cursor}"])
    args.extend(["-f", f"query={THREADS_QUERY}"])
    return args


def gh_thread_comments_args(
    thread_id: str, comment_cursor: str | None = None
) -> list[str]:
    args = ["gh", "api", "graphql", "-f", f"threadId={thread_id}"]
    if comment_cursor:
        args.extend(["-f", f"commentCursor={comment_cursor}"])
    args.extend(["-f", f"query={THREAD_COMMENTS_QUERY}"])
    return args


def command_plan(pr: dict[str, Any], variant: str) -> dict[str, Any]:
    return {
        "pr": pr,
        "metadata": gh_metadata_args(pr, variant),
        "diff_full": [
            "gh",
            "pr",
            "diff",
            str(pr["number"]),
            "--repo",
            pr["repo_full_name"],
        ],
        "diff_names": [
            "gh",
            "pr",
            "diff",
            str(pr["number"]),
            "--repo",
            pr["repo_full_name"],
            "--name-only",
        ],
        "review_comments": gh_review_comments_args(pr),
        "reviews": gh_reviews_args(pr),
        "issue_comments": gh_issue_comments_args(pr),
        "review_threads": gh_threads_args(pr),
    }


def redact_stderr(text: str) -> str:
    collapsed = " ".join(_SECRET_RE.sub("<redacted>", text).split())
    if len(collapsed) > STDERR_MAX_CHARS:
        return collapsed[:STDERR_MAX_CHARS] + "..."
    return collapsed


def run_gh(args: list[str]) -> str:
    completed = nase_gh_run(args, timeout=GH_TIMEOUT_SECONDS)
    if completed.returncode == 124:
        raise subprocess.TimeoutExpired(args, GH_TIMEOUT_SECONDS)
    if completed.returncode != 0:
        raise subprocess.CalledProcessError(
            completed.returncode, args, output=completed.stdout, stderr=completed.stderr
        )
    return completed.stdout


def run_bounded(tasks: dict[str, Callable[[], Any]]) -> dict[str, Any]:
    """Run independent reads concurrently, at most `GH_MAX_PARALLEL` at once.

    Every call is a separate `gh` process reading a different endpoint, so the only
    shared state is the network. The results come back keyed in plan order. The first
    call to fail, in completion order, raises at once and queued reads are cancelled.
    When several reads fail, the one reported is the first to complete, so which of two
    failures surfaces can vary from run to run; a single failure is always reported
    promptly.
    Reads already running are not interrupted: each finishes in its own thread, bounded
    by `GH_TIMEOUT_SECONDS`, and its result is dropped. The interpreter waits for those
    threads at exit.
    """
    if len(tasks) < 2:
        return {name: task() for name, task in tasks.items()}
    pool = ThreadPoolExecutor(max_workers=min(GH_MAX_PARALLEL, len(tasks)))
    try:
        pending = {name: pool.submit(task) for name, task in tasks.items()}
        for future in as_completed(pending.values()):
            future.result()
        return {name: future.result() for name, future in pending.items()}
    finally:
        pool.shutdown(wait=False, cancel_futures=True)


def run_gh_all(plan: dict[str, list[str]]) -> dict[str, str]:
    """Run independent `gh` reads concurrently and return stdout keyed by plan name."""
    return run_bounded({name: partial(run_gh, args) for name, args in plan.items()})


def run_git(
    repo: Path, *args: str, check: bool = False
) -> subprocess.CompletedProcess[str]:
    return nase_git.run(*args, repo=repo, text=True, check=check)


def parse_json_documents(raw: str) -> list[Any]:
    decoder = json.JSONDecoder()
    docs: list[Any] = []
    idx = 0
    while idx < len(raw):
        while idx < len(raw) and raw[idx].isspace():
            idx += 1
        if idx >= len(raw):
            break
        doc, idx = decoder.raw_decode(raw, idx)
        docs.append(doc)
    return docs


def flatten_json_items(raw: str) -> list[Any]:
    items: list[Any] = []
    for doc in parse_json_documents(raw):
        if isinstance(doc, list):
            items.extend(doc)
        elif isinstance(doc, dict):
            items.append(doc)
    return items


def trunc(value: Any, limit: int) -> str:
    text = "" if value is None else str(value)
    text = re.sub(r"\s+", " ", text).strip()
    if limit > 0 and len(text) > limit:
        return text[: max(0, limit - 3)].rstrip() + "..."
    return text


def comments_connection_nodes(thread: dict[str, Any]) -> list[dict[str, Any]]:
    comments = thread.get("comments") or {}
    return list(comments.get("nodes") or [])


def login_from(value: dict[str, Any], *paths: str) -> str | None:
    for path in paths:
        cur: Any = value
        for part in path.split("."):
            if not isinstance(cur, dict):
                cur = None
                break
            cur = cur.get(part)
        if cur:
            return str(cur)
    return None


def first_value(value: dict[str, Any], *keys: str) -> Any:
    for key in keys:
        item = value.get(key)
        if item:
            return item
    return None


TRUSTED_ASSOCIATIONS = frozenset({"OWNER", "MEMBER", "COLLABORATOR"})
UNTRUSTED_ASSOCIATIONS = frozenset(
    {"CONTRIBUTOR", "FIRST_TIME_CONTRIBUTOR", "FIRST_TIMER", "NONE", "MANNEQUIN"}
)


def author_trust(
    login: str, account_type: str | None, association: str | None, viewer_login: str
) -> str:
    """`self`, `bot`, `trusted`, `untrusted`, or `unknown`, checked in that order.

    The tier only adds a confirmation in the caller, so a private org member that
    GitHub reports as `NONE` costs one question and loses nothing. Unlike
    `is_bot_login`, a login suffix proves nothing here: any user can end in `-bot`.
    """
    if login and login.lower() == viewer_login.lower():
        return "self"
    if account_type == "Bot" or login.lower() in EXTRA_BOT_LOGINS:
        return "bot"
    if association in TRUSTED_ASSOCIATIONS:
        return "trusted"
    if association in UNTRUSTED_ASSOCIATIONS:
        return "untrusted"
    # Also an association this list does not know, which must not read as trusted.
    return "unknown"


def author_trust_fields(
    value: dict[str, Any], author: str | None, viewer_login: str
) -> dict[str, Any]:
    account_type = login_from(value, "author.__typename", "user.type")
    association = first_value(value, "authorAssociation", "author_association")
    return {
        "authorAssociation": association,
        "authorTrust": author_trust(
            author or "", account_type, association, viewer_login
        ),
    }


def summarize_comment(
    value: dict[str, Any], max_body_chars: int, *, viewer_login: str = ""
) -> dict[str, Any]:
    author = login_from(value, "author.login", "user.login")
    return {
        "id": value.get("id"),
        "databaseId": value.get("databaseId"),
        "author": author,
        # Emitted so the reviewer-facing branches in address-comments Phase 6 and Phase 9b
        # read one verdict instead of re-deriving the bot set from the login text.
        "authorIsBot": is_bot_login(author),
        **author_trust_fields(value, author, viewer_login),
        "createdAt": first_value(value, "createdAt", "created_at", "submitted_at"),
        "path": value.get("path"),
        "line": first_value(value, "line", "original_line", "originalLine"),
        "inReplyToId": value.get("in_reply_to_id"),
        "body": trunc(value.get("body"), max_body_chars),
    }


def summarize_review(
    value: dict[str, Any], max_body_chars: int, *, viewer_login: str = ""
) -> dict[str, Any]:
    author = login_from(value, "author.login", "user.login")
    return {
        "id": value.get("id"),
        "state": value.get("state"),
        "author": author,
        **author_trust_fields(value, author, viewer_login),
        "submittedAt": first_value(value, "submittedAt", "submitted_at"),
        "body": trunc(value.get("body"), max_body_chars),
    }


def summarize_thread(
    thread: dict[str, Any], max_body_chars: int, *, viewer_login: str = ""
) -> dict[str, Any]:
    comments = comments_connection_nodes(thread)
    first = comments[0] if comments else {}
    last = comments[-1] if comments else {}
    return {
        "id": thread.get("id"),
        "isResolved": bool(thread.get("isResolved")),
        "path": thread.get("path"),
        "line": first_value(thread, "line", "originalLine"),
        "startLine": first_value(thread, "startLine", "originalStartLine"),
        "diffSide": thread.get("diffSide"),
        "subjectType": thread.get("subjectType"),
        "commentCount": len(comments),
        "firstComment": summarize_comment(
            first, max_body_chars, viewer_login=viewer_login
        )
        if first
        else None,
        "lastComment": summarize_comment(
            last, max_body_chars, viewer_login=viewer_login
        )
        if last
        else None,
    }


def changed_file_paths(metadata: dict[str, Any]) -> list[str]:
    files = metadata.get("files") or []
    paths: list[str] = []
    if isinstance(files, list):
        for item in files:
            if isinstance(item, dict):
                path = item.get("path") or item.get("filename")
            else:
                path = str(item)
            if path:
                paths.append(str(path))
    return paths


def render_diff_stat(metadata: dict[str, Any]) -> str:
    """Render a git-style stat block from PR file metadata.

    `gh pr diff --stat` was removed from the gh CLI, so derive the stat from the
    `files` field the metadata call already returns instead of shelling out again.
    """
    files = metadata.get("files") or []
    rows: list[str] = []
    total_additions = 0
    total_deletions = 0
    if isinstance(files, list):
        for item in files:
            if not isinstance(item, dict):
                path = str(item)
                additions = deletions = None
            else:
                path = item.get("path") or item.get("filename")
                additions = item.get("additions")
                deletions = item.get("deletions")
            if not path:
                continue
            if additions is None and deletions is None:
                rows.append(f" {path}")
                continue
            additions = int(additions or 0)
            deletions = int(deletions or 0)
            total_additions += additions
            total_deletions += deletions
            rows.append(f" {path} | {additions + deletions} +{additions} -{deletions}")

    file_count = (
        int(metadata["changedFiles"])
        if metadata.get("changedFiles") is not None
        else len(rows)
    )
    if not rows and file_count == 0:
        return ""

    if metadata.get("additions") is not None:
        total_additions = int(metadata.get("additions") or 0)
    if metadata.get("deletions") is not None:
        total_deletions = int(metadata.get("deletions") or 0)

    if file_count > len(rows):
        omitted = file_count - len(rows)
        omitted_word = "file" if omitted == 1 else "files"
        rows.append(f" ... {omitted} more {omitted_word} omitted by gh pr view")

    file_word = "file" if file_count == 1 else "files"
    rows.append(
        f" {file_count} {file_word} changed, "
        f"{total_additions} insertions(+), {total_deletions} deletions(-)"
    )
    return "\n".join(rows)


def kb_mentions_for_paths(paths: list[str], max_paths: int) -> list[dict[str, Any]]:
    """Which KB entries mention each changed path, in one sweep rather than one per path.

    kb-search walks every KB file on each invocation, so spawning it per path multiplied a
    fixed cost by `--max-kb-paths`. Passing every path to one invocation walks the files
    once; the reply carries a section per path, keyed by its own header.
    """
    if max_paths <= 0:
        return []
    root = Path(__file__).resolve().parents[2]
    script = root / ".claude" / "scripts" / "kb-search.sh"
    if not script.is_file():
        return []
    wanted = paths[:max_paths]
    if not wanted:
        return []

    command = ["bash", str(script)]
    command += [f"mentions:{path}" for path in wanted]
    command += ["--max-entry-lines", "8"]
    try:
        result = subprocess.run(
            nase_git.launch_argv(command),
            cwd=root,
            check=False,
            text=True,
            encoding="utf-8",
            errors="replace",
            capture_output=True,
            timeout=KB_SEARCH_TIMEOUT_SECONDS,
        )
    except subprocess.TimeoutExpired:
        # KB mentions enrich the dossier; they are not what the caller asked for. A slow
        # scan drops its own rows rather than taking the whole command with it, which is
        # what happened before this bound existed. One sweep means one verdict for all
        # the paths, which is the trade for paying the file walk once.
        return [
            {"path": path, "hits": "", "unavailable": "kb-search timed out"}
            for path in wanted
        ]

    if result.returncode not in (0, KB_SEARCH_NO_RESULTS_EXIT):
        # Exit 2 is kb-search saying there are no mentions, which is an answer; any other
        # non-zero is the scan failing. Reporting a failed scan as "nothing references
        # this file" is a claim the reader acts on, so it gets its own row.
        detail = result.stderr.strip().splitlines()
        reason = f"kb-search exited {result.returncode}"
        if detail:
            reason += f": {trunc(detail[-1], 200)}"
        return [{"path": path, "hits": "", "unavailable": reason} for path in wanted]

    sections = split_kb_sections(result.stdout, wanted)
    mentions: list[dict[str, Any]] = []
    for path in wanted:
        body = sections.get(path, "").strip()
        # A path with no mentions still gets a header, so a non-empty body is not the
        # test: without this, "no results" arrives as a hit whose text is its own
        # heading. A rendered entry is what `**File:**` marks.
        if body and "**File:**" in body:
            mentions.append({"path": path, "hits": trunc(body, 1200)})
    return mentions


def split_kb_sections(output: str, paths: list[str]) -> dict[str, str]:
    """Split kb-search's multi-path output into one body per path.

    Each section opens with a header naming its own `mentions:<path>`, so the split keys
    on that rather than on position: a path with no hits still gets a header, and reading
    by order would silently shift every later path by one if it did not.
    """
    wanted = {f'"mentions:{path}"': path for path in paths}
    sections: dict[str, list[str]] = {}
    current: str | None = None
    for line in output.splitlines():
        if line.startswith("## KB Search"):
            current = None
            for marker, path in wanted.items():
                if marker in line:
                    current = path
                    break
            if current is not None:
                sections[current] = [line]
            continue
        if current is not None:
            sections[current].append(line)
    # A single path renders without a `mentions:` header, since the path is the query, so
    # the whole output is that one path's section.
    if len(paths) == 1 and not sections:
        return {paths[0]: output}
    return {path: "\n".join(lines) for path, lines in sections.items()}


def line_excerpt(text: str, line_no: int | None, context_lines: int) -> dict[str, Any]:
    lines = text.splitlines()
    if not lines:
        return {"available": True, "start": 0, "end": 0, "content": ""}
    if not line_no or line_no < 1:
        line_no = 1
    start = max(1, line_no - context_lines)
    end = min(len(lines), line_no + context_lines)
    content = "\n".join(f"{idx}: {lines[idx - 1]}" for idx in range(start, end + 1))
    return {"available": True, "start": start, "end": end, "content": content}


def file_at_ref(repo: Path, ref: str, path: str) -> tuple[bool, str]:
    result = run_git(repo, "show", f"{ref}:{path}")
    return result.returncode == 0, result.stdout


def diff_for_file(repo: Path, base_ref: str, head_ref: str, path: str) -> str:
    """What the PR changed in one path - merge-base to head, not base tip to head.

    Three dots, not two. `base..head` diffs the two tips, so every commit that landed on
    the base branch after this PR forked reads as a change this PR made (inverted). PR
    scope is measured from the merge-base, which is what `...` selects.
    """
    result = run_git(
        repo, "diff", "--no-ext-diff", f"{base_ref}...{head_ref}", "--", path
    )
    return result.stdout if result.returncode == 0 else ""


def ref_commit(repo: Path, ref: str) -> str | None:
    result = run_git(repo, "rev-parse", "--verify", f"{ref}^{{commit}}")
    return result.stdout.strip() if result.returncode == 0 else None


def ref_matches_oid(repo: Path, ref: str, oid: str | None) -> bool:
    """Whether the local `ref` names the PR's live head commit.

    A ref that merely resolves can be a stale copy from before the last push, and every
    excerpt and diff read from it then describes code the PR no longer has. A missing
    `oid` is unknown, not a match.
    """
    return bool(oid) and ref_commit(repo, ref) == oid


def mark_unverified(excerpt: dict[str, Any], verified: bool) -> dict[str, Any]:
    if not verified and excerpt.get("available"):
        excerpt["verified"] = False
    return excerpt


def thread_dossier(
    repo: Path,
    base_ref: str,
    head_ref: str,
    thread: dict[str, Any],
    context_lines: int,
    max_body_chars: int,
    head_verified: bool = True,
    *,
    viewer_login: str = "",
) -> dict[str, Any]:
    path = str(thread.get("path") or "")
    line_no = first_value(thread, "line", "originalLine")
    try:
        line_int = int(line_no) if line_no else None
    except (TypeError, ValueError):
        line_int = None

    head_ok, head_text = file_at_ref(repo, head_ref, path) if path else (False, "")
    base_ok, base_text = file_at_ref(repo, base_ref, path) if path else (False, "")
    diff = diff_for_file(repo, base_ref, head_ref, path) if path else ""

    return {
        **summarize_thread(thread, max_body_chars, viewer_login=viewer_login),
        "comments": [
            summarize_comment(item, max_body_chars, viewer_login=viewer_login)
            for item in comments_connection_nodes(thread)
        ],
        "headRef": head_ref,
        "baseRef": base_ref,
        "headVerified": head_verified,
        "headExcerpt": mark_unverified(
            line_excerpt(head_text, line_int, context_lines)
            if head_ok
            else {"available": False},
            head_verified,
        ),
        "baseExcerpt": line_excerpt(base_text, line_int, context_lines)
        if base_ok
        else {"available": False},
        "diffAvailable": bool(diff.strip()),
        "kbMentions": kb_mentions_for_paths([path], 1) if path else [],
    }


def other_feedback_surfaces(
    pr: dict[str, Any], max_body_chars: int, *, viewer_login: str
) -> dict[str, Any]:
    """The two PR feedback surfaces that are not inline review threads.

    Bots split across all three: SonarCloud posts its verdict as an issue comment and
    `claude-code-review` posts findings in a review submission body, so a thread-only
    read returns an honest zero while real feedback sits one API call away.
    Submissions with an empty body carry nothing a thread does not already hold.
    """
    raw = run_gh_all(
        {
            "reviews": gh_reviews_args(pr),
            "issue_comments": gh_issue_comments_args(pr),
        }
    )
    reviews = flatten_json_items(raw["reviews"])
    issue_comments = flatten_json_items(raw["issue_comments"])
    submissions = [
        summarize_review(item, max_body_chars, viewer_login=viewer_login)
        for item in reviews
    ]
    return {
        "reviewSubmissions": [item for item in submissions if item["body"]],
        "issueComments": [
            summarize_comment(item, max_body_chars, viewer_login=viewer_login)
            for item in issue_comments
        ],
    }


CHECK_NAMES_MAX = 10
_FAIL_BUCKETS = ("fail", "cancel")


def read_checks(args: list[str]) -> tuple[str, list[dict[str, Any]]]:
    """One `gh pr checks` read as `(status, rows)`; status is ok, none, or unknown.

    gh exits 1 when a check failed and 8 while one is pending, and still prints the
    rows, so a non-zero exit with JSON on stdout is data. An empty stdout is `none`
    only when gh says so on stderr. Anything else (403, timeout, bad JSON) is
    `unknown`, never a guess.
    """
    try:
        out = run_gh(args)
    except subprocess.CalledProcessError as exc:
        out = exc.output or ""
        if not out.strip():
            stderr = str(exc.stderr or "")
            if "no required checks reported" in stderr or "no checks reported" in stderr:
                return "none", []
            return "unknown", []
    except (subprocess.TimeoutExpired, OSError):
        return "unknown", []
    try:
        rows = json.loads(out)
    except JSONDecodeError:
        return "unknown", []
    if not isinstance(rows, list):
        return "unknown", []
    return "ok", [row for row in rows if isinstance(row, dict)]


def summarize_checks(status: str, rows: list[dict[str, Any]]) -> dict[str, Any]:
    if status != "ok":
        return {"status": status, "total": 0, "failing": [], "pending": []}
    failing = [str(r.get("name")) for r in rows if r.get("bucket") in _FAIL_BUCKETS]
    pending = [str(r.get("name")) for r in rows if r.get("bucket") == "pending"]
    return {
        "status": "fail" if failing else "pending" if pending else "pass",
        "total": len(rows),
        "failing": failing[:CHECK_NAMES_MAX],
        "pending": pending[:CHECK_NAMES_MAX],
    }


def ci_tasks(pr: dict[str, Any]) -> dict[str, Callable[[], Any]]:
    return {
        "checks_required": partial(read_checks, gh_checks_args(pr, True)),
        "checks_all": partial(read_checks, gh_checks_args(pr, False)),
    }


CheckRead = tuple[str, list[dict[str, Any]]]


def ci_summary(required: CheckRead, everything: CheckRead) -> dict[str, Any]:
    """Required vs non-required check state, with `unknown` where it cannot be read.

    Reported to the reviewer as evidence only. Branch protection still owns the merge
    gate, so nothing here changes a review state.
    """
    req_status, req_rows = required
    all_status, all_rows = everything
    # Without the required list the two groups cannot be split, so say so for both.
    if "unknown" in (req_status, all_status):
        shared = "unknown"
    elif all_status == "none":
        shared = "none"
    else:
        shared = None
    if shared:
        return {
            key: summarize_checks(shared, []) for key in ("required", "nonRequired")
        }
    required_names = {row.get("name") for row in req_rows}
    others = [row for row in all_rows if row.get("name") not in required_names]
    return {
        "required": summarize_checks(req_status, req_rows),
        "nonRequired": summarize_checks("ok" if others else "none", others),
    }


def read_review_inputs(pr: dict[str, Any]) -> tuple[dict[str, Any], dict[str, Any]]:
    """The raw `gh` reads for one review and the CI summary, in one bounded plan."""
    reads: dict[str, list[str]] = {
        "metadata": gh_metadata_args(pr, "light"),
        "comments": gh_review_comments_args(pr),
        "reviews": gh_reviews_args(pr),
        "issue_comments": gh_issue_comments_args(pr),
        "viewer": gh_viewer_args(),
    }
    raw = run_bounded(
        {name: partial(run_gh, args) for name, args in reads.items()} | ci_tasks(pr)
    )
    return raw, ci_summary(raw["checks_required"], raw["checks_all"])


def review_context(
    pr: dict[str, Any], max_body_chars: int, max_kb_paths: int
) -> dict[str, Any]:
    raw, ci = read_review_inputs(pr)
    metadata = json.loads(raw["metadata"])
    paths = changed_file_paths(metadata)
    file_count = (
        int(metadata["changedFiles"])
        if metadata.get("changedFiles") is not None
        else len(paths)
    )
    comments = flatten_json_items(raw["comments"])
    reviews = flatten_json_items(raw["reviews"])
    viewer_login = raw["viewer"].strip()
    submissions = [
        summarize_review(item, max_body_chars, viewer_login=viewer_login)
        for item in reviews
    ]
    return {
        "pr": pr,
        "viewerLogin": viewer_login,
        "metadata": metadata,
        "isDraft": bool(metadata.get("isDraft")),
        # GitHub computes this lazily, so UNKNOWN is a real answer, not a guess.
        "mergeStateStatus": metadata.get("mergeStateStatus") or "UNKNOWN",
        "ci": ci,
        "sizeGate": size_gate(metadata, 1500, 1500),
        "changedFiles": paths,
        "changedFilesOmitted": max(0, file_count - len(paths)),
        "diffStat": render_diff_stat(metadata),
        "reviewComments": [
            summarize_comment(item, max_body_chars, viewer_login=viewer_login)
            for item in comments
        ],
        # Same empty-body filter the other two callers get from
        # other_feedback_surfaces: a body-less APPROVED carries nothing a thread
        # does not already hold, and reading it as feedback inflates the count.
        "reviewSubmissions": [item for item in submissions if item["body"]],
        "issueComments": [
            summarize_comment(item, max_body_chars, viewer_login=viewer_login)
            for item in flatten_json_items(raw["issue_comments"])
        ],
        "kbMentions": kb_mentions_for_paths(paths, max_kb_paths),
    }


def normalize_repo_slug(url: str) -> str:
    """`owner/repo`, lowercased, from any GitHub remote spelling."""
    slug = url.strip()
    for prefix in ("ssh://git@github.com/", "git@github.com:", "git://github.com/"):
        if slug.startswith(prefix):
            slug = slug[len(prefix) :]
            break
    else:
        match = re.match(r"^https?://(?:[^/@]+@)?github\.com/", slug)
        if match:
            slug = slug[match.end() :]
    slug = slug.rstrip("/")
    if slug.endswith(".git"):
        slug = slug[: -len(".git")]
    return slug.lower()


def same_repo_guards(
    pr: dict[str, Any], local_repo: Path, response: dict[str, Any]
) -> dict[str, Any]:
    """Whether this PR is safe for a single-repo write flow.

    /nase:address-comments mutates exactly one repo, so three things have to agree:
    the local `origin`, the PR head repo, and the PR reference itself. Returning them
    as booleans keeps the check a field comparison the caller can re-assert on a
    re-read, instead of prose it may skip.
    """
    expected = pr["repo_full_name"].lower()
    origin = run_git(local_repo, "remote", "get-url", "origin")
    origin_slug = (
        normalize_repo_slug(origin.stdout) if origin.returncode == 0 else None
    )
    head_repo = (response.get("headRepository") or {}).get("nameWithOwner")
    head_ref = response.get("headRefName")
    ref_ok = False
    if head_ref:
        ref_ok = (
            run_git(local_repo, "rev-parse", "--verify", f"origin/{head_ref}").returncode
            == 0
        )
    return {
        "expectedRepo": expected,
        "originRepo": origin_slug,
        "originOk": origin_slug == expected,
        "sameRepoOk": bool(head_repo) and head_repo.lower() == expected,
        "headRefOk": ref_ok,
    }


def finding_scope(
    pr: dict[str, Any],
    local_repo: Path,
    candidates: list[dict[str, Any]],
    context_lines: int,
) -> dict[str, Any]:
    """Base/head evidence for the reviewer's OWN candidate findings.

    `thread_dossier` already assembles exactly this shape, but only for threads that
    already exist on the PR. A review that produced its own candidates had no way in,
    so the diff-scope and file-vs-description checks ran as one hand-typed
    `git show origin/{base}:{path}` per candidate. Same primitives, keyed by the
    candidate's own `path`/`line`.
    """
    # "full", not "light": LIGHT_FIELDS carries baseRefName but not headRefName, and
    # `gh pr view --json` returns only the keys it was asked for, so the light variant
    # resolves the head to the literal "origin/None" and every candidate reads as
    # untouched by the PR.
    metadata = json.loads(run_gh(gh_metadata_args(pr, "full")))
    base_ref = f"origin/{metadata['baseRefName']}"
    # `refs/pull/{n}/head` is the PR's head whoever owns the branch; `origin/{headRefName}`
    # is only the same commit when the PR is same-repo. For a fork PR whose branch name
    # collides with one this origin already has - `main` and `develop` collide constantly -
    # the name resolves fine and silently names the WRONG commit. Base and head then land
    # on the same tree, every candidate reads `touchedByPr: false`, and the whole review
    # empties with nothing to show it happened. Checking "both refs resolve" does not catch
    # that, so prefer the pull ref and say which one was used.
    pull_ref = f"refs/pull/{pr['number']}/head"
    pull_ref_ok = ref_commit(local_repo, pull_ref) is not None
    head_ref = pull_ref if pull_ref_ok else f"origin/{metadata['headRefName']}"
    # `diff_for_file` returns "" on ANY non-zero git exit, so an unfetched or missing
    # ref is indistinguishable from "the PR did not touch this path" at the per-candidate
    # level - and the caller's rule is to drop untouched candidates silently. Resolve both
    # refs once and say so explicitly; a false here invalidates every verdict below.
    refs_resolved = all(ref_commit(local_repo, ref) for ref in (base_ref, head_ref))
    # Resolving is not enough: a local ref from before the PR's last push resolves fine and
    # yields stale excerpts and a `touchedByPr: false` for a file the new commits changed.
    head_matches_pr = ref_matches_oid(local_repo, head_ref, metadata.get("headRefOid"))
    head_repo = (metadata.get("headRepository") or {}).get("nameWithOwner")
    # None means a deleted fork, not a same-repo PR. Reporting that as same-repo would
    # tell the caller the `origin/{headRefName}` fallback is sound at exactly the moment
    # it is least sound, so an unknown head repo counts as cross-repo.
    cross_repo = head_repo is None or head_repo.lower() != pr["repo_full_name"].lower()
    scoped = []
    for index, candidate in enumerate(candidates):
        path = str(candidate.get("path") or "")
        raw_line = candidate.get("line")
        try:
            line_int = int(raw_line) if raw_line else None
        except (TypeError, ValueError):
            line_int = None
        head_ok, head_text = file_at_ref(local_repo, head_ref, path) if path else (False, "")
        base_ok, base_text = file_at_ref(local_repo, base_ref, path) if path else (False, "")
        diff = diff_for_file(local_repo, base_ref, head_ref, path) if path else ""
        touched = bool(diff.strip())
        scoped.append(
            {
                "index": index,
                "id": candidate.get("id"),
                "path": path,
                "line": line_int,
                # inBase is the diff-scope answer: a path absent from base is new in
                # this PR, and a path present in base with an empty diff was not
                # touched by it at all.
                "inBase": base_ok,
                "inHead": head_ok,
                "diffAvailable": touched,
                # None, not False, when the head is stale: callers drop `false` silently,
                # and a stale diff cannot say whether the PR touched the path.
                "touchedByPr": touched if head_matches_pr else None,
                "headExcerpt": mark_unverified(
                    line_excerpt(head_text, line_int, context_lines)
                    if head_ok
                    else {"available": False},
                    head_matches_pr,
                ),
                "baseExcerpt": line_excerpt(base_text, line_int, context_lines)
                if base_ok
                else {"available": False},
            }
        )
    return {
        "pr": pr,
        "baseRef": base_ref,
        "headRef": head_ref,
        "refsResolved": refs_resolved,
        "headRefOid": metadata.get("headRefOid"),
        "headMatchesPr": head_matches_pr,
        "headFromPullRef": pull_ref_ok,
        "crossRepo": cross_repo,
        "candidates": scoped,
        "kbMentions": kb_mentions_for_paths(
            sorted({item["path"] for item in scoped if item["path"]}), 10
        ),
    }


def comment_dossiers(
    pr: dict[str, Any],
    local_repo: Path,
    unresolved_only: bool,
    context_lines: int,
    max_body_chars: int,
) -> dict[str, Any]:
    response = unresolved_threads_from_response(
        fetch_review_threads(pr), unresolved_only
    )
    base_ref = f"origin/{response['baseRefName']}"
    head_ref = f"origin/{response['headRefName']}"
    head_matches_pr = ref_matches_oid(local_repo, head_ref, response["headRefOid"])
    viewer_login = run_gh(gh_viewer_args()).strip()
    return {
        "pr": pr,
        "baseRefName": response["baseRefName"],
        "headRefName": response["headRefName"],
        "headRefOid": response["headRefOid"],
        "headMatchesPr": head_matches_pr,
        "headRepository": response["headRepository"],
        "guards": same_repo_guards(pr, local_repo, response),
        "threads": [
            thread_dossier(
                local_repo,
                base_ref,
                head_ref,
                thread,
                context_lines,
                max_body_chars,
                head_matches_pr,
                viewer_login=viewer_login,
            )
            for thread in response["threads"]
        ],
        **other_feedback_surfaces(pr, max_body_chars, viewer_login=viewer_login),
    }


BOT_LOGINS = {
    "copilot-pull-request-reviewer[bot]",
    "copilot-pull-request-reviewer",
    "github-actions[bot]",
    "codex-bot",
    "chatgpt-codex-connector",
    "coderabbitai",
    "sonarcloud",
    "claude",
    "claude[bot]",
}
# Org review bots whose login carries no `[bot]`/`-bot` suffix have to be named, and the
# suffix rule below cannot infer them. Naming one org's accounts in a shared file would ship
# that org's internals to every other user, so they come from the environment instead:
# `NASE_BOT_LOGINS=severity-reviewer,another-bot` (comma-separated, case-insensitive).
EXTRA_BOT_LOGINS = frozenset(
    entry.strip().lower()
    for entry in os.environ.get("NASE_BOT_LOGINS", "").split(",")
    if entry.strip()
)


def is_bot_login(login: str | None) -> bool:
    if not login:
        return False
    lowered = login.lower()
    return (
        lowered in BOT_LOGINS
        or lowered in EXTRA_BOT_LOGINS
        or lowered.endswith(("[bot]", "-bot"))
    )


def bot_decline_candidates(
    threads: list[dict[str, Any]], max_body_chars: int, *, viewer_login: str
) -> list[dict[str, Any]]:
    candidates: list[dict[str, Any]] = []
    for thread in threads:
        if thread.get("isResolved"):
            continue
        comments = comments_connection_nodes(thread)
        if len(comments) < 2:
            continue
        first_author = login_from(comments[0], "author.login", "user.login")
        last_author = login_from(comments[-1], "author.login", "user.login")
        if is_bot_login(first_author) and not is_bot_login(last_author):
            candidates.append(
                summarize_thread(thread, max_body_chars, viewer_login=viewer_login)
            )
    return candidates


def read_abort_state(
    state_dir: Path,
    pr: dict[str, Any],
    current_branch_sha: str | None = None,
    current_base_sha: str | None = None,
) -> dict[str, Any]:
    path = (
        state_dir / f"prep-merge-{pr['owner']}-{pr['repo']}-{pr['number']}-abort.json"
    )
    if not path.is_file():
        return {"path": str(path), "exists": False}
    try:
        content = json.loads(path.read_text(encoding="utf-8"))
        # Compare only against shas we actually resolved. A failed `rev-parse`
        # leaves both current values None, and a record with absent or null shas
        # would then "match" and read as a resume point for the current state.
        branch_matches = (
            current_branch_sha is not None
            and content.get("branch_sha") == current_branch_sha
        )
        base_matches = (
            current_base_sha is not None and content.get("base_sha") == current_base_sha
        )
        return {
            "path": str(path),
            "exists": True,
            "content": content,
            "matchesCurrent": bool(branch_matches and base_matches),
        }
    except (OSError, JSONDecodeError) as exc:
        return {"path": str(path), "exists": True, "error": str(exc)}


def adjacent_same_file_overlap(
    repo: Path, base_branch: str, pr_branch: str, opened_at: str | None
) -> dict[str, Any]:
    if not opened_at:
        return {"scanRan": False, "reason": "PR opened time unavailable", "files": []}
    file_result = run_git(
        repo, "diff", f"origin/{base_branch}...origin/{pr_branch}", "--name-only"
    )
    if file_result.returncode != 0:
        return {"scanRan": False, "reason": file_result.stderr.strip(), "files": []}

    overlaps: list[dict[str, Any]] = []
    for path in [line for line in file_result.stdout.splitlines() if line.strip()]:
        log = run_git(
            repo,
            "log",
            f"origin/{base_branch}",
            f"--since={opened_at}",
            "--oneline",
            "--",
            path,
        )
        if log.returncode == 0 and log.stdout.strip():
            overlaps.append({"path": path, "commits": log.stdout.splitlines()})
    return {"scanRan": True, "files": overlaps}


def prep_state(
    pr: dict[str, Any], local_repo: Path, state_dir: Path, max_body_chars: int
) -> dict[str, Any]:
    # Metadata does not feed thread pagination, so the two reads can overlap.
    with ThreadPoolExecutor(max_workers=2) as pool:
        pending_metadata = pool.submit(run_gh, gh_metadata_args(pr, "full"))
        pending_viewer = pool.submit(run_gh, gh_viewer_args())
        response = unresolved_threads_from_response(
            fetch_review_threads(pr), unresolved_only=False
        )
        metadata = json.loads(pending_metadata.result())
        viewer_login = pending_viewer.result().strip()
    threads = response["threads"]
    unresolved = [thread for thread in threads if not thread.get("isResolved")]
    remote_ref = f"origin/{metadata.get('headRefName')}"
    remote_head = run_git(local_repo, "rev-parse", remote_ref)
    remote_sha = remote_head.stdout.strip() if remote_head.returncode == 0 else None
    base_head = run_git(
        local_repo, "rev-parse", f"origin/{metadata.get('baseRefName')}"
    )
    base_sha = base_head.stdout.strip() if base_head.returncode == 0 else None

    return {
        "pr": pr,
        "metadata": metadata,
        "baseRefName": response.get("baseRefName"),
        "headRefName": response.get("headRefName"),
        "headRepository": response.get("headRepository"),
        "remoteHead": {
            "ref": remote_ref,
            "sha": remote_sha,
            "matchesMetadata": bool(
                remote_sha and remote_sha == metadata.get("headRefOid")
            ),
            "error": remote_head.stderr.strip() if remote_head.returncode else None,
        },
        "reviewThreads": {
            "total": len(threads),
            "unresolved": [
                summarize_thread(thread, max_body_chars, viewer_login=viewer_login)
                for thread in unresolved
            ],
            "botDeclineCandidates": bot_decline_candidates(
                threads, max_body_chars, viewer_login=viewer_login
            ),
        },
        **other_feedback_surfaces(pr, max_body_chars, viewer_login=viewer_login),
        "priorAbort": read_abort_state(state_dir, pr, remote_sha, base_sha),
        "adjacentSameFileOverlap": adjacent_same_file_overlap(
            local_repo,
            str(metadata.get("baseRefName") or response.get("baseRefName") or ""),
            str(metadata.get("headRefName") or response.get("headRefName") or ""),
            metadata.get("createdAt"),
        ),
    }


def size_gate(
    metadata: dict[str, Any], warn_threshold: int, stat_threshold: int
) -> dict[str, Any]:
    additions = int(metadata.get("additions") or 0)
    deletions = int(metadata.get("deletions") or 0)
    total = additions + deletions
    result = {
        "additions": additions,
        "deletions": deletions,
        "total_lines": total,
        "review_warning": total > warn_threshold,
        "diff_mode": "stat" if total > stat_threshold else "full",
        "warn_threshold": warn_threshold,
        "stat_threshold": stat_threshold,
    }
    if result["review_warning"]:
        result["warning"] = (
            f"This PR is {total} lines; single-pass review reliability drops significantly."
        )
    return result


def unresolved_threads_from_response(
    response: dict[str, Any], unresolved_only: bool
) -> dict[str, Any]:
    pull_request = response["data"]["repository"]["pullRequest"]
    nodes = pull_request.get("reviewThreads", {}).get("nodes") or []
    if unresolved_only:
        nodes = [node for node in nodes if not node.get("isResolved")]
    return {
        "headRefName": pull_request.get("headRefName"),
        "headRefOid": pull_request.get("headRefOid"),
        "baseRefName": pull_request.get("baseRefName"),
        "headRepository": pull_request.get("headRepository"),
        "threads": nodes,
    }


def _connection_page_info(connection: dict[str, Any]) -> dict[str, Any]:
    page_info = connection.get("pageInfo") or {}
    return {
        "hasNextPage": bool(page_info.get("hasNextPage")),
        "endCursor": page_info.get("endCursor"),
    }


def _fetch_remaining_comments(thread: dict[str, Any]) -> dict[str, Any]:
    comments = thread.get("comments") or {}
    page_info = _connection_page_info(comments)
    nodes = list(comments.get("nodes") or [])
    cursor = page_info["endCursor"]

    while page_info["hasNextPage"]:
        if not cursor:
            raise RuntimeError(
                f"thread {thread.get('id')} comments page is missing endCursor"
            )
        raw = run_gh(gh_thread_comments_args(str(thread["id"]), str(cursor)))
        response = json.loads(raw)
        node = response.get("data", {}).get("node")
        if not isinstance(node, dict):
            # A malformed GraphQL response is a runtime failure of the call, not a
            # type error the caller could have avoided.
            raise RuntimeError(  # noqa: TRY004
                f"could not fetch comments for thread {thread.get('id')}"
            )
        page = node.get("comments") or {}
        nodes.extend(page.get("nodes") or [])
        page_info = _connection_page_info(page)
        cursor = page_info["endCursor"]

    merged_thread = dict(thread)
    merged_thread["comments"] = {
        "nodes": nodes,
        "pageInfo": {
            "hasNextPage": False,
            "endCursor": cursor,
        },
    }
    return merged_thread


def fetch_review_threads(pr: dict[str, Any]) -> dict[str, Any]:
    """Fetch every review thread and every comment page for a PR."""
    merged_pull_request: dict[str, Any] | None = None
    all_threads: list[dict[str, Any]] = []
    cursor: str | None = None

    while True:
        raw = run_gh(gh_threads_args(pr, cursor))
        response = json.loads(raw)
        data = response.get("data") if isinstance(response, dict) else None
        repository = data.get("repository") if isinstance(data, dict) else None
        pull_request = (
            repository.get("pullRequest") if isinstance(repository, dict) else None
        )
        if not isinstance(pull_request, dict):
            # A deleted or never-existing PR answers `pullRequest: null`; that
            # is a failed read, not a crash: main() turns RuntimeError into
            # READ_FAILED_EXIT.
            raise RuntimeError(  # noqa: TRY004
                "could not fetch review threads for "
                f"{pr.get('owner')}/{pr.get('repo')}#{pr.get('number')}: "
                "GitHub returned no pull request"
            )
        threads_connection = pull_request.get("reviewThreads") or {}

        if merged_pull_request is None:
            merged_pull_request = {
                key: value
                for key, value in pull_request.items()
                if key != "reviewThreads"
            }

        nodes = threads_connection.get("nodes") or []
        # Each thread pages its own comments; the pages of one thread say nothing about
        # another's.
        if nodes:
            with ThreadPoolExecutor(
                max_workers=min(GH_MAX_PARALLEL, len(nodes))
            ) as pool:
                all_threads.extend(pool.map(_fetch_remaining_comments, nodes))

        page_info = _connection_page_info(threads_connection)
        if not page_info["hasNextPage"]:
            break
        if not page_info["endCursor"]:
            raise RuntimeError("reviewThreads page is missing endCursor")
        cursor = str(page_info["endCursor"])

    assert merged_pull_request is not None
    merged_pull_request["reviewThreads"] = {
        "nodes": all_threads,
        "pageInfo": {
            "hasNextPage": False,
            "endCursor": cursor,
        },
    }
    return {"data": {"repository": {"pullRequest": merged_pull_request}}}


def emit_json(value: Any) -> None:
    print(json.dumps(value, indent=2, sort_keys=True))


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    parse = sub.add_parser("parse", help="Parse a GitHub PR reference")
    parse.add_argument("ref")
    parse.add_argument("--repo", help="owner/repo, required for number-only refs")

    commands = sub.add_parser("commands", help="Print the read-only gh command plan")
    commands.add_argument("ref")
    commands.add_argument("--repo", help="owner/repo, required for number-only refs")
    commands.add_argument("--variant", choices=("light", "full"), default="light")

    metadata = sub.add_parser("metadata", help="Fetch PR metadata via gh pr view")
    metadata.add_argument("ref")
    metadata.add_argument("--repo", help="owner/repo, required for number-only refs")
    metadata.add_argument("--variant", choices=("light", "full"), default="light")

    threads = sub.add_parser(
        "review-threads", help="Fetch PR review threads via gh api graphql"
    )
    threads.add_argument("ref")
    threads.add_argument("--repo", help="owner/repo, required for number-only refs")
    threads.add_argument("--unresolved-only", action="store_true")

    review = sub.add_parser(
        "review-context", help="Fetch compact read-only context for PR review"
    )
    review.add_argument("ref")
    review.add_argument("--repo", help="owner/repo, required for number-only refs")
    review.add_argument("--max-body-chars", type=int, default=400)
    review.add_argument("--max-kb-paths", type=int, default=10)

    dossiers = sub.add_parser(
        "comment-dossiers", help="Build compact unresolved review-thread dossiers"
    )
    dossiers.add_argument("ref")
    dossiers.add_argument("--repo", help="owner/repo, required for number-only refs")
    dossiers.add_argument("--local-repo", required=True)
    dossiers.add_argument("--unresolved-only", action="store_true")
    dossiers.add_argument("--context-lines", type=int, default=4)
    dossiers.add_argument("--max-body-chars", type=int, default=400)

    scope = sub.add_parser(
        "finding-scope",
        help="Base/head excerpts and diff-scope verdicts for your own candidate findings",
    )
    scope.add_argument("ref")
    scope.add_argument("--repo", help="owner/repo, required for number-only refs")
    scope.add_argument("--local-repo", required=True)
    scope.add_argument(
        "--candidates",
        required=True,
        help='JSON file: [{"id": "...", "path": "src/a.ts", "line": 42}, ...]',
    )
    scope.add_argument("--context-lines", type=int, default=4)

    prep = sub.add_parser("prep-state", help="Fetch compact state for prep-merge")
    prep.add_argument("ref")
    prep.add_argument("--repo", help="owner/repo, required for number-only refs")
    prep.add_argument("--local-repo", required=True)
    prep.add_argument("--state-dir", default="workspace/tmp")
    prep.add_argument("--max-body-chars", type=int, default=300)

    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    try:
        pr = parse_pr_ref(args.ref, getattr(args, "repo", None))
        if args.command == "parse":
            emit_json(pr)
        elif args.command == "commands":
            emit_json(command_plan(pr, args.variant))
        elif args.command == "metadata":
            sys.stdout.write(run_gh(gh_metadata_args(pr, args.variant)))
        elif args.command == "review-threads":
            emit_json(
                unresolved_threads_from_response(
                    fetch_review_threads(pr), args.unresolved_only
                )
            )
        elif args.command == "review-context":
            emit_json(review_context(pr, args.max_body_chars, args.max_kb_paths))
        elif args.command == "comment-dossiers":
            emit_json(
                comment_dossiers(
                    pr,
                    Path(args.local_repo).resolve(),
                    args.unresolved_only,
                    args.context_lines,
                    args.max_body_chars,
                )
            )
        elif args.command == "finding-scope":
            try:
                candidates = json.loads(
                    Path(args.candidates).read_text(encoding="utf-8")
                )
            except (OSError, ValueError) as exc:
                raise UsageError(
                    f"--candidates is not readable JSON: {args.candidates}: {exc}"
                ) from exc
            if not isinstance(candidates, list):
                raise UsageError("--candidates must contain a JSON array")
            emit_json(
                finding_scope(
                    pr,
                    Path(args.local_repo).resolve(),
                    candidates,
                    args.context_lines,
                )
            )
        elif args.command == "prep-state":
            state_dir = Path(args.state_dir)
            if not state_dir.is_absolute():
                state_dir = Path.cwd() / state_dir
            emit_json(
                prep_state(
                    pr, Path(args.local_repo).resolve(), state_dir, args.max_body_chars
                )
            )
        return 0
    except UsageError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    except subprocess.TimeoutExpired as exc:
        # Every call here is a read, so a kill loses nothing but the answer. Name the
        # command: a stalled `gh` looks identical to a slow network from the outside.
        # `cmd` is a list for every call site here, but subprocess also allows a bare
        # string, and joining that would print the command one character at a time.
        if isinstance(exc.cmd, (list, tuple)):
            command = " ".join(map(str, exc.cmd))
        else:
            command = str(exc.cmd)
        print(
            f"error: command timed out after {exc.timeout:.0f}s: {command}",
            file=sys.stderr,
        )
        return GH_TIMEOUT_EXIT
    except subprocess.CalledProcessError as exc:
        detail = redact_stderr(exc.stderr or "") or "no stderr"
        command = " ".join(map(str, exc.cmd)) if isinstance(exc.cmd, (list, tuple)) else str(exc.cmd)
        print(f"error: command exited {exc.returncode}: {command}: {detail}", file=sys.stderr)
        return exc.returncode
    except (nase_git.GitTimeout, OSError, ValueError, RuntimeError) as exc:
        print(f"error: read failed: {type(exc).__name__}: {exc}", file=sys.stderr)
        return READ_FAILED_EXIT


if __name__ == "__main__":
    utf8_stdio()
    raise SystemExit(main(sys.argv[1:]))
