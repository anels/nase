#!/usr/bin/env python3
"""Read-only reviewer evidence for /nase:request-review.

Answers three questions for one PR, so the skill ranks reviewers on facts instead of
guesses:

1. What does the base branch require to merge (approval count, code-owner review)?
2. Who can satisfy a code-owner requirement (CODEOWNERS owners, teams expanded)?
3. Who actually approved recent PRs that touched the same files?

Every call is a read. A read that fails becomes a `warnings` entry and the answer for
that question is marked unknown, because a missing signal must not look like "none".
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from functools import partial
from pathlib import Path
from typing import Any, NamedTuple
from urllib.parse import quote

sys.path.insert(0, str(Path(__file__).resolve().parent))

import nase_git
from nase_gh import failure_category
from nase_gh import run as gh_run
from nase_script import load_script, utf8_stdio

PR_HELPER = load_script(
    "pr_github_helper", Path(__file__).resolve().with_name("pr-github-helper.py")
)
FILES_API_CAP = 3000


def pr_files(owner: str, repo: str, number: int) -> dict:
    """Every path a merged PR changed, including the old path of a rename.

    `gh pr view --json files` stops at 100 paths without saying so, so the REST
    listing is paged instead. That endpoint caps at 3000 files, and a listing that
    reaches the cap is reported truncated rather than complete. A rename counts
    both paths: moving `src/a.ts` to `tests/a.ts` still edits shipped code.
    """
    proc = subprocess.run(
        [
            "gh",
            "api",
            "-X",
            "GET",
            f"repos/{owner}/{repo}/pulls/{number}/files",
            "-F",
            "per_page=100",
            "--paginate",
            "--jq",
            r'.[] | [.filename, (.previous_filename // "")] | @tsv',
        ],
        check=False, capture_output=True, text=True,
    )
    if proc.returncode != 0:
        return {"files": None, "files_truncated": False}
    entries = [line for line in proc.stdout.splitlines() if line]
    paths = sorted({path for line in entries for path in line.split("\t") if path})
    return {"files": paths, "files_truncated": len(entries) >= FILES_API_CAP}

GH_TIMEOUT_SECONDS = 60
# GitHub resolves CODEOWNERS from the first of these that exists.
CODEOWNERS_LOCATIONS = (".github/CODEOWNERS", "CODEOWNERS", "docs/CODEOWNERS")
# Aliased pullRequest lookups per GraphQL call. Larger batches hit node limits.
GRAPHQL_BATCH = 10
# `git log` takes the paths as arguments, so an unbounded list can overflow the OS limit.
MAX_PATHS = 200
MAX_TEAMS = 8
MAX_LOG_COMMITS = 600
# Reviews read per PR in one GraphQL call.
REVIEWS_PER_PR = 50


class GateFlag(NamedTuple):
    """One boolean in the merge gate and the field each source calls it.

    `classic` is None when classic branch protection has no such field on this endpoint.
    """

    key: str
    ruleset: str
    classic: str | None


GATE_FLAGS = (
    GateFlag("require_code_owner_review", "require_code_owner_review", "require_code_owner_reviews"),
    GateFlag("require_last_push_approval", "require_last_push_approval", "require_last_push_approval"),
    GateFlag("dismiss_stale_reviews_on_push", "dismiss_stale_reviews_on_push", "dismiss_stale_reviews"),
    GateFlag("require_thread_resolution", "required_review_thread_resolution", None),
)
run_bounded = PR_HELPER.run_bounded
HUMAN_REVIEW_STATES = {"APPROVED", "CHANGES_REQUESTED", "COMMENTED"}
PR_NUMBER_RES = (
    re.compile(r"\(#(\d+)\)\s*$"),
    re.compile(r"^Merge pull request #(\d+)\b"),
)
TEAM_RE = re.compile(r"^@([^/\s]+)/([^/\s]+)$")


class EvidenceError(RuntimeError):
    """A read the whole report depends on failed."""


def api_get(path: str, *extra: str) -> list[str]:
    return ["gh", "api", "-X", "GET", path, *extra]


def gh_read(args: list[str]) -> tuple[str | None, str | None]:
    """Run one `gh` read. Returns (stdout, None) or (None, failure category)."""
    completed = gh_run(args, timeout=GH_TIMEOUT_SECONDS)
    if completed.returncode == 0:
        return completed.stdout, None
    return None, failure_category(completed.stderr or "")[0]


def gh_json(args: list[str]) -> tuple[Any, str | None]:
    out, category = gh_read(args)
    if out is None:
        return None, category
    try:
        return json.loads(out or "null"), None
    except ValueError:
        return None, "command-failed"


def merge_gate(owner: str, repo: str, base: str) -> dict[str, Any]:
    """Merge the review requirements from rulesets and classic branch protection.

    Rulesets are readable with plain read access. Classic protection answers 403 to a
    caller without admin rights, which is reported as unreadable, not as "no rule".
    """
    ref = quote(base, safe="/")
    base_url = f"repos/{owner}/{repo}"
    reads = run_bounded(
        {
            "rulesets": partial(gh_json, api_get(f"{base_url}/rules/branches/{ref}")),
            "branch-protection": partial(
                gh_json,
                api_get(f"{base_url}/branches/{ref}/protection/required_pull_request_reviews"),
            ),
        }
    )

    gate: dict[str, Any] = {
        "sources": [],
        "required_approvals": 0,
        "required_reviewers": [],
        "unreadable": [],
        **{flag.key: False for flag in GATE_FLAGS},
    }
    ruleset_rules, error = reads["rulesets"]
    if error:
        gate["unreadable"].append(f"rulesets:{error}")
    classic, error = reads["branch-protection"]
    # A 404 here only means classic protection is not set up on this branch.
    if error and error != "not-found":
        gate["unreadable"].append(f"branch-protection:{error}")

    ruleset_blocks = [
        rule.get("parameters") or {}
        for rule in ruleset_rules or []
        if rule.get("type") == "pull_request"
    ]
    classic_blocks = [classic] if isinstance(classic, dict) else []
    for name, blocks in (("ruleset", ruleset_blocks), ("branch-protection", classic_blocks)):
        for block in blocks:
            gate["sources"].append(name)
            # Both sources name the approval count the same way.
            gate["required_approvals"] = max(
                gate["required_approvals"],
                int(block.get("required_approving_review_count") or 0),
            )
            for flag in GATE_FLAGS:
                field = flag.ruleset if name == "ruleset" else flag.classic
                gate[flag.key] |= bool(field and block.get(field))
    # Rulesets can name teams whose approval is mandatory. Only ids come back.
    for block in ruleset_blocks:
        gate["required_reviewers"].extend(block.get("required_reviewers") or [])
    return gate


def pattern_regex(pattern: str) -> re.Pattern[str] | None:
    """Translate one CODEOWNERS pattern to a regex, or None when it is unsupported.

    GitHub ignores lines that use `!` negation or `[...]` ranges, so they are reported
    as unresolved rather than guessed at.
    """
    if pattern.startswith("!") or "[" in pattern or "\\" in pattern:
        return None
    dir_only = pattern.endswith("/")
    body = pattern.strip("/")
    if not body:
        return None
    anchored = pattern.startswith("/") or "/" in body
    parts: list[str] = []
    i = 0
    while i < len(body):
        if body.startswith("**/", i):
            parts.append("(?:.*/)?")
            i += 3
        elif body.startswith("**", i):
            parts.append(".*")
            i += 2
        elif body[i] == "*":
            parts.append("[^/]*")
            i += 1
        elif body[i] == "?":
            parts.append("[^/]")
            i += 1
        else:
            parts.append(re.escape(body[i]))
            i += 1
    prefix = "^" if anchored else "^(?:.*/)?"
    if dir_only:
        suffix = "/.*$"
    elif body.split("/")[-1] == "*":
        # `/docs/*` owns files directly in docs/, not the ones in its subdirectories.
        suffix = "$"
    else:
        suffix = "(?:/.*)?$"
    return re.compile(prefix + "".join(parts) + suffix)


def parse_codeowners(text: str) -> tuple[list[tuple[re.Pattern[str], list[str]]], list[str]]:
    rules: list[tuple[re.Pattern[str], list[str]]] = []
    unsupported: list[str] = []
    for raw in text.splitlines():
        line = re.split(r"\s#", raw, maxsplit=1)[0].strip()
        if not line or line.startswith("#"):
            continue
        pattern, *owners = line.split()
        compiled = pattern_regex(pattern)
        if compiled is None:
            unsupported.append(pattern)
            continue
        rules.append((compiled, owners))
    return rules, unsupported


def owners_for(path: str, rules: list[tuple[re.Pattern[str], list[str]]]) -> list[str]:
    """The last matching rule wins, as on GitHub. An empty owner list means unowned."""
    for regex, owners in reversed(rules):
        if regex.match(path):
            return owners
    return []


def read_codeowners(
    owner: str, repo: str, base: str, local_repo: Path | None
) -> tuple[str | None, str | None, str | None]:
    """Read CODEOWNERS at the base branch: (location, text, why it could not be read).

    The clone's `origin/{base}` can be missing, so a miss there falls through to the API
    instead of reporting that the repo has no CODEOWNERS. The third value is set only when
    GitHub failed for a reason other than "no such file", so a rate limit or an auth error
    is not mistaken for a repo without CODEOWNERS.
    """
    problem = None
    if local_repo is not None:
        try:
            for location in CODEOWNERS_LOCATIONS:
                shown = nase_git.run(
                    "show", f"origin/{base}:{location}", repo=local_repo, text=True
                )
                if shown.returncode == 0:
                    return location, shown.stdout, None
        except nase_git.GitTimeout:
            problem = "git-timeout"
    for location in CODEOWNERS_LOCATIONS:
        out, category = gh_read(
            api_get(
                f"repos/{owner}/{repo}/contents/{location}",
                "-f",
                f"ref={base}",
                "-H",
                "Accept: application/vnd.github.raw",
            )
        )
        if out is not None:
            return location, out, None
        if category != "not-found":
            problem = category
    return None, None, problem


def expand_team(org: str, slug: str) -> tuple[list[str] | None, str | None]:
    out, category = gh_read(
        api_get(f"orgs/{org}/teams/{slug}/members", "--paginate", "--jq", ".[].login")
    )
    if out is None:
        return None, category
    return [line.strip() for line in out.splitlines() if line.strip()], None


def code_owners(
    location: str | None,
    text: str | None,
    paths: list[str],
    expand_teams: bool,
    warnings: list[str],
    read_error: str | None = None,
) -> dict[str, Any]:
    """Match `paths` to owners. Teams are expanded only when a code-owner rule needs them.

    `owner_groups` lists each distinct set of owners among the changed paths. GitHub needs
    a code-owner approval for every owned path, so one approver per group is required.
    """
    result: dict[str, Any] = {
        "file": location,
        "owners": [],
        "owner_groups": [],
        "unowned_paths": [],
        "unsupported_patterns": [],
    }
    if text is None:
        warnings.append(
            f"cannot read CODEOWNERS: {read_error}"
            if read_error
            else "CODEOWNERS not found at the base branch"
        )
        return result
    rules, unsupported = parse_codeowners(text)
    result["unsupported_patterns"] = unsupported

    by_owner: dict[str, list[str]] = {}
    groups: dict[tuple[str, ...], int] = {}
    for path in paths:
        owners = owners_for(path, rules)
        if not owners:
            result["unowned_paths"].append(path)
        else:
            groups[tuple(owners)] = groups.get(tuple(owners), 0) + 1
        for entry in owners:
            by_owner.setdefault(entry, []).append(path)
    result["owner_groups"] = [
        {"owners": list(group), "path_count": count} for group, count in groups.items()
    ]

    records: list[dict[str, Any]] = []
    for entry in sorted(by_owner):
        team = TEAM_RE.match(entry)
        records.append(
            {
                "owner": entry,
                "kind": "team" if team else "email" if "@" in entry[1:] else "user",
                "path_count": len(by_owner[entry]),
            }
        )
    teams = [r for r in records if r["kind"] == "team"]
    if expand_teams:
        listed = run_bounded(
            {
                # Team slugs are lowercase on GitHub even when CODEOWNERS capitalises them.
                r["owner"]: partial(expand_team, *r["owner"][1:].lower().split("/", 1))
                for r in teams[:MAX_TEAMS]
            }
        )
        for record in teams:
            members, status = listed.get(record["owner"], (None, "skipped"))
            record["members"] = members
            record["members_status"] = status or "ok"
            if status:
                warnings.append(f"cannot list members of {record['owner']}: {status}")
    else:
        for record in teams:
            record["members"] = None
            record["members_status"] = "not-needed"
    result["owners"] = records
    return result


def changed_files_log(
    base: str, paths: list[str], since: str, local_repo: Path
) -> list[tuple[str, int]]:
    """Recent commits on the base branch that touched `paths`: (subject, files touched)."""
    completed = nase_git.run(
        "--literal-pathspecs",
        "log",
        f"origin/{base}",
        f"--since={since}",
        "-n",
        str(MAX_LOG_COMMITS),
        "--format=%x01%H%x09%s",
        "--name-only",
        "--",
        *paths,
        repo=local_repo,
        text=True,
    )
    if completed.returncode != 0:
        raise EvidenceError(f"git log failed: {completed.stderr.strip()[:200]}")
    commits: list[tuple[str, int]] = []
    for chunk in completed.stdout.split("\x01"):
        lines = [ln for ln in chunk.splitlines() if ln.strip()]
        if not lines or "\t" not in lines[0]:
            continue
        subject = lines[0].split("\t", 1)[1]
        commits.append((subject, len(lines) - 1))
    return commits


def pr_number(subject: str) -> int | None:
    for regex in PR_NUMBER_RES:
        match = regex.search(subject)
        if match:
            return int(match.group(1))
    return None


def reviews_query(numbers: list[int]) -> str:
    fields = (
        "number author{login __typename} "
        f"reviews(first:{REVIEWS_PER_PR})"
        "{totalCount nodes{author{login __typename} state submittedAt}}"
    )
    aliases = " ".join(f"p{n}: pullRequest(number: {n}) {{ {fields} }}" for n in numbers)
    return (
        "query($owner:String!,$repo:String!){repository(owner:$owner,name:$repo){"
        + aliases
        + "}}"
    )


def gh_graphql(args: list[str]) -> tuple[Any, str | None]:
    """Run a GraphQL read. A non-zero exit with a `data` body is kept.

    One alias that cannot resolve, such as a `(#N)` that is an issue and not a PR, makes
    `gh` exit non-zero while the rest of the batch is still in the body.
    """
    completed = gh_run(args, timeout=GH_TIMEOUT_SECONDS)
    try:
        body = json.loads(completed.stdout or "null")
    except ValueError:
        body = None
    if isinstance(body, dict) and isinstance(body.get("data"), dict):
        return body, None
    if completed.returncode == 0:
        return None, "command-failed"
    return None, failure_category(completed.stderr or "")[0]


def fetch_reviews(
    owner: str, repo: str, numbers: list[int], warnings: list[str]
) -> list[dict[str, Any]]:
    batches = [
        numbers[start : start + GRAPHQL_BATCH]
        for start in range(0, len(numbers), GRAPHQL_BATCH)
    ]
    answers = run_bounded(
        {
            str(index): partial(
                gh_graphql,
                [
                    "gh",
                    "api",
                    "graphql",
                    "-f",
                    f"owner={owner}",
                    "-f",
                    f"repo={repo}",
                    "-f",
                    f"query={reviews_query(batch)}",
                ],
            )
            for index, batch in enumerate(batches)
        }
    )
    fetched: list[dict[str, Any]] = []
    for index, batch in enumerate(batches):
        data, error = answers[str(index)]
        if error or not isinstance(data, dict):
            warnings.append(f"review fetch failed for PRs {batch[0]}..{batch[-1]}: {error}")
            continue
        repository = (data.get("data") or {}).get("repository") or {}
        found = [pr for pr in repository.values() if isinstance(pr, dict)]
        if len(found) < len(batch):
            warnings.append(
                f"{len(batch) - len(found)} of {len(batch)} PRs in {batch[0]}..{batch[-1]} "
                "could not be read"
            )
        fetched.extend(found)
    over = sum(
        1 for pr in fetched if ((pr.get("reviews") or {}).get("totalCount") or 0) > REVIEWS_PER_PR
    )
    if over:
        warnings.append(f"{over} PRs have more than {REVIEWS_PER_PR} reviews; later ones are not counted")
    return fetched


def is_human(author: dict[str, Any] | None) -> bool:
    """A real user. GraphQL types some bots as `User`, so the helper's bot list applies too."""
    if not author or not author.get("login"):
        return False
    return author.get("__typename") == "User" and not PR_HELPER.is_bot_login(author["login"])


def rank_reviewers(
    prs: list[dict[str, Any]], overlap: dict[int, int], exclude: set[str]
) -> list[dict[str, Any]]:
    stats: dict[str, dict[str, Any]] = {}
    for pr in prs:
        skip = exclude | {((pr.get("author") or {}).get("login") or "").lower()}
        # One entry per person for this PR, so several reviews on it count once.
        here: dict[str, dict[str, Any]] = {}
        for review in (pr.get("reviews") or {}).get("nodes") or []:
            author = review.get("author")
            if not is_human(author) or review.get("state") not in HUMAN_REVIEW_STATES:
                continue
            key = author["login"].lower()
            if key in skip:
                continue
            seen = here.setdefault(
                key, {"login": author["login"], "approved": False, "when": ""}
            )
            if review["state"] == "APPROVED":
                seen["approved"] = True
                seen["when"] = max(seen["when"], review.get("submittedAt") or "")
        for key, seen in here.items():
            entry = stats.setdefault(
                key,
                {
                    "login": seen["login"],
                    "approvals": 0,
                    "reviewed_prs": 0,
                    "overlap_files": 0,
                    "last_approved": None,
                },
            )
            entry["reviewed_prs"] += 1
            if seen["approved"]:
                entry["approvals"] += 1
                entry["overlap_files"] += overlap.get(pr["number"], 0)
                if seen["when"] > (entry["last_approved"] or ""):
                    entry["last_approved"] = seen["when"]
    return sorted(
        stats.values(),
        key=lambda e: (e["approvals"], e["overlap_files"], e["last_approved"] or ""),
        reverse=True,
    )


def mark_gate_eligibility(
    ranked: list[dict[str, Any]],
    gate: dict[str, Any],
    owners: dict[str, Any],
    paths_complete: bool = True,
) -> None:
    """Tag each reviewer with whether their approval satisfies a code-owner rule.

    An unreadable gate source may hide a code-owner rule, so the check stays on then.
    `paths_complete` is False when the changed-file list was cut short. Owners of the
    missing paths are unknown, so a `True` is downgraded to unknown.

    GitHub wants an approval from an owner of every owned path, so a person satisfies the
    rule alone only when they belong to every owner group. `covers_owner_groups` says how
    many groups they belong to. `None` means unknown or not applicable: no code-owner rule,
    no owned path, or a group whose owners could not all be listed.
    """
    groups = owners["owner_groups"]
    if not (gate["require_code_owner_review"] or gate.get("unreadable")) or not groups:
        for entry in ranked:
            entry["satisfies_code_owner_review"] = None
            entry["covers_owner_groups"] = None
        return
    # Logins per owner. None marks an owner that cannot be matched to logins.
    logins: dict[str, set[str] | None] = {}
    for record in owners["owners"]:
        if record["kind"] == "user":
            logins[record["owner"]] = {record["owner"].lstrip("@").lower()}
        elif record["kind"] == "team" and record.get("members") is not None:
            logins[record["owner"]] = {m.lower() for m in record["members"]}
        else:
            logins[record["owner"]] = None
    for entry in ranked:
        who = entry["login"].lower()
        covered = unknown = 0
        for group in groups:
            sets = [logins.get(name) for name in group["owners"]]
            if any(found is not None and who in found for found in sets):
                covered += 1
            elif any(found is None for found in sets):
                unknown += 1
        entry["covers_owner_groups"] = covered
        if covered == len(groups):
            entry["satisfies_code_owner_review"] = True if paths_complete else None
        elif covered + unknown == len(groups):
            entry["satisfies_code_owner_review"] = None
        else:
            entry["satisfies_code_owner_review"] = False


def history(
    owner: str,
    repo: str,
    base: str,
    paths: list[str],
    exclude: set[str],
    current_number: int,
    local_repo: Path,
    since: str,
    max_prs: int,
    warnings: list[str],
) -> dict[str, Any]:
    commits = changed_files_log(base, paths, since, local_repo)
    if len(commits) >= MAX_LOG_COMMITS:
        warnings.append(
            f"history hit the {MAX_LOG_COMMITS}-commit cap; older approvals are not counted"
        )
    overlap: dict[int, int] = {}
    without_pr = 0
    for subject, files in commits:
        number = pr_number(subject)
        if number is None:
            without_pr += 1
        elif number != current_number:
            overlap[number] = overlap.get(number, 0) + files
    numbers = list(overlap)[:max_prs]
    overlap = {n: overlap[n] for n in numbers}
    prs = fetch_reviews(owner, repo, numbers, warnings) if numbers else []
    ranked = rank_reviewers(prs, overlap, exclude)
    return {
        "window": since,
        "commits_scanned": len(commits),
        "commits_without_pr_number": without_pr,
        "prs_scanned": len(prs),
        "reviewers": ranked,
    }


def clone_is_this_repo(local_repo: Path, owner: str, repo: str, warnings: list[str]) -> bool:
    """False when the clone's `origin` is some other repo, such as a fork.

    `origin/{base}` there is the wrong history, and its `(#N)` numbers would resolve to
    unrelated PRs in the real repo. An origin that cannot be read is allowed with a warning.
    """
    try:
        done = nase_git.run("remote", "get-url", "origin", repo=local_repo, text=True)
    except nase_git.GitTimeout:
        done = None
    url = (done.stdout or "").strip() if done is not None and done.returncode == 0 else ""
    if not url:
        warnings.append("cannot read the clone's origin URL; the clone is assumed to match")
        return True
    if re.search(rf"[:/]{re.escape(owner)}/{re.escape(repo)}(?:\.git)?/?$", url, re.IGNORECASE):
        return True
    warnings.append(f"the clone's origin is not {owner}/{repo}; ignoring the clone")
    return False


def fetch_base(local_repo: Path, base: str, warnings: list[str]) -> None:
    """Refresh `origin/{base}` so the history and the local CODEOWNERS copy are current."""
    try:
        done = nase_git.run("fetch", "-q", "origin", base, repo=local_repo, text=True)
    except nase_git.GitTimeout:
        warnings.append(f"git fetch origin {base} timed out; the clone may be stale")
        return
    if done.returncode != 0:
        detail = (done.stderr or "").strip()[:120]
        warnings.append(f"git fetch origin {base} failed; the clone may be stale: {detail}")


def build_report(args: argparse.Namespace) -> dict[str, Any]:
    pr = PR_HELPER.parse_pr_ref(args.ref, args.repo)
    owner, repo = pr["owner"], pr["repo"]
    local_repo = Path(args.local_repo).resolve() if args.local_repo else None
    # These reads do not depend on each other. The requester is looked up here too: they
    # cannot usefully be asked to review their own request, and in a busy repo they are
    # often the top approver, so they would crowd out everyone else.
    first = run_bounded(
        {
            "meta": partial(
                gh_json,
                [
                    "gh",
                    "pr",
                    "view",
                    str(pr["number"]),
                    "-R",
                    pr["repo_full_name"],
                    "--json",
                    "baseRefName,author",
                ],
            ),
            "files": partial(pr_files, owner, repo, pr["number"]),
            "viewer": partial(gh_read, PR_HELPER.gh_viewer_args()),
        }
    )
    meta, error = first["meta"]
    if error or not isinstance(meta, dict):
        raise EvidenceError(f"cannot read PR metadata: {error}")
    base = meta["baseRefName"]
    author = (meta.get("author") or {}).get("login") or ""
    viewer_out, viewer_error = first["viewer"]
    viewer = (viewer_out or "").strip()
    exclude = {name.lower() for name in (author, viewer) if name}

    listing = first["files"]
    if listing["files"] is None:
        raise EvidenceError("cannot list the PR's changed files")
    files = listing["files"]
    warnings: list[str] = []
    if viewer_error:
        warnings.append(
            f"cannot read the requester login ({viewer_error}); they are not excluded from the ranking"
        )
    paths_complete = not listing["files_truncated"] and len(files) <= MAX_PATHS
    if listing["files_truncated"]:
        warnings.append("GitHub's file listing hit its cap; evidence may miss paths")
    if len(files) > MAX_PATHS:
        warnings.append(f"only the first {MAX_PATHS} of {len(files)} paths are scanned")
        files = files[:MAX_PATHS]

    if local_repo is not None and not clone_is_this_repo(local_repo, owner, repo, warnings):
        local_repo = None
    if local_repo is not None:
        fetch_base(local_repo, base, warnings)
    second = run_bounded(
        {
            "gate": partial(merge_gate, owner, repo, base),
            "codeowners": partial(read_codeowners, owner, repo, base, local_repo),
        }
    )
    gate = second["gate"]
    location, text, read_error = second["codeowners"]
    # Members matter only when a code-owner review may be required, so skip the calls
    # otherwise. An unreadable gate source could hide that rule.
    owners = code_owners(
        location,
        text,
        files,
        gate["require_code_owner_review"] or bool(gate["unreadable"]),
        warnings,
        read_error,
    )
    report: dict[str, Any] = {
        "pr": pr["url"],
        "base": base,
        "author": author,
        "viewer": viewer or None,
        "paths": len(files),
        "merge_gate": gate,
        "code_owners": owners,
        "history": None,
        "warnings": warnings,
    }
    if local_repo is None:
        warnings.append("no --local-repo: review history skipped")
    elif files:
        try:
            report["history"] = history(
                owner,
                repo,
                base,
                files,
                exclude,
                pr["number"],
                local_repo,
                args.since,
                args.max_prs,
                warnings,
            )
        except (EvidenceError, nase_git.GitTimeout) as exc:
            warnings.append(f"review history unavailable: {exc}")
        else:
            mark_gate_eligibility(
                report["history"]["reviewers"], gate, owners, paths_complete
            )
    return report


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ref", help="PR URL, owner/repo#N, or a number with --repo")
    parser.add_argument("--repo", help="owner/repo, required for number-only refs")
    parser.add_argument(
        "--local-repo",
        help="local clone; needed for review history, and CODEOWNERS is read from it",
    )
    parser.add_argument("--since", default="6 months ago", help="git --since value")
    parser.add_argument("--max-prs", type=int, default=30)
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    try:
        print(json.dumps(build_report(args), indent=2, sort_keys=True))
        return 0
    except PR_HELPER.UsageError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    except (EvidenceError, nase_git.GitTimeout, OSError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 3


if __name__ == "__main__":
    utf8_stdio()
    raise SystemExit(main(sys.argv[1:]))
