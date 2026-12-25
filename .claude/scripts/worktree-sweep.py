#!/usr/bin/env python3
"""Find and remove spent worktrees under the shared worktree root.

`worktree-cleanup.py` quarantines one worktree per run and never deletes, so the root
fills with locked `.{name}.nase-cleanup-{id}` directories and with live worktrees whose
PRs merged long ago. This script removes what holds no work worth keeping:

- clean, and GitHub ties its HEAD commit to a merged PR, or
- stale (HEAD commit and directory mtime both older than --max-age-days) and holding
  nothing unique: no PR holds the commit, a closed PR holds it unmerged, HEAD is a
  default branch commit, or only ignored files dirty it and no open PR holds the commit.
- unpushed but stale.

Before removing any directory, whatever its category, `apply` pins HEAD with a local
`nase-salvage/<name>` branch when no ref contains it.

Work held by an open PR, tracked or untracked changes, a foreign lock, the current
session, or an unreadable answer is always kept. `scan` is read-only and classifies
every directory under the root:

- `removable`       - nothing unique is left, see above.
- `salvageable`     - stale and unpushed.
- `keep-open-pr`    - HEAD belongs to an open PR, so address-comments may still need it.
- `keep-dirty`      - tracked, untracked, index-flag, submodule, or in-progress git
                      state, or ignored-only dirt that is not stale yet.
- `keep-unpushed`   - GitHub does not have the HEAD commit and the worktree is not
                      stale, so removal could lose young work.
- `keep-no-pr`      - GitHub has the commit but no merged or open PR contains it, or
                      HEAD is a default branch commit, and the worktree is not
                      stale.
- `keep-locked`     - locked by something other than this workflow's own quarantine.
- `keep-in-use`     - the current directory is inside it.
- `keep-unreadable` - git or GitHub could not answer; unknown is never actionable.

Merged-PR evidence comes from `commits/{sha}/pulls`, not from branch names. A squash
merge deletes the remote branch, so "branch gone" and "work lost" look identical to a
ref check. The commit-to-PR association tells them apart.

`apply` takes a `scan` report and removes only its actionable items, after re-checking
each one, because the minutes between scan and apply are long enough for a session to
commit into a worktree. It also refuses a report whose root does not match its own
`--root`, so a tampered report cannot widen the area it is allowed to delete in. It
never passes `--force`. The human gate lives in the calling skill, since deletion is
permanent.
"""

from __future__ import annotations

import argparse
import contextlib
import json
import re
import sys
from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))

import nase_git
from nase_gh import failure_category
from nase_gh import run as gh_run
from nase_script import load_script, utf8_stdio

SCRIPT_DIR = Path(__file__).resolve().parent
DEFAULT_ROOT = Path.home() / ".nase-worktrees"
QUARANTINE_MARK = ".nase-cleanup-"
SLUG_RE = re.compile(r"github\.com[:/]([\w.-]+)/([\w.-]+?)(?:\.git)?$")
WORKERS = 8
REMOVE_TIMEOUT_SECONDS = 1800
LISTED_SKIPS = 20
DEFAULT_MAX_AGE_DAYS = 14
# Always reported, so the calling skill can test `actionable 0` instead of inferring a
# zero from a missing key.
CATEGORIES = (
    "removable",
    "salvageable",
    "keep-open-pr",
    "keep-dirty",
    "keep-unpushed",
    "keep-no-pr",
    "keep-locked",
    "keep-in-use",
    "keep-unreadable",
)
ACTIONABLE = ("removable", "salvageable")

cleanup = load_script("worktree_cleanup", SCRIPT_DIR / "worktree-cleanup.py")


def git(path: Path, *args: str, timeout: float = nase_git.GIT_TIMEOUT_SECONDS):
    try:
        return nase_git.run(*args, repo=path, text=True, timeout=timeout)
    except nase_git.GitTimeout as exc:
        raise RuntimeError(str(exc)) from exc


def is_quarantine(name: str) -> bool:
    return name.startswith(".") and QUARANTINE_MARK in name


def common_repo(worktree: Path) -> tuple[Path | None, Path | None]:
    """Return (main repo, this worktree's admin dir), or (None, None) for a primary."""
    marker = worktree / ".git"
    if not marker.is_file():
        return None, None
    text = marker.read_text(errors="replace").strip()
    if not text.startswith("gitdir:"):
        return None, None
    admin = Path(text.removeprefix("gitdir:").strip())
    if not admin.is_absolute():
        admin = worktree / admin
    if admin.parent.name != "worktrees" or admin.parent.parent.name != ".git":
        return None, None
    return admin.parent.parent.parent, admin


def size_kb(path: Path) -> int:
    total = 0
    for item in path.rglob("*"):
        try:
            if not item.is_symlink() and item.is_file():
                info = item.stat()
                # Windows reports no block count, so the file length stands in.
                blocks = getattr(info, "st_blocks", None)
                total += info.st_size if blocks is None else blocks * 512
        except OSError:
            continue
    return total // 1024


def inside(child: Path, parent: Path) -> bool:
    try:
        child.resolve().relative_to(parent.resolve())
    except ValueError:
        return False
    return True


def default_tips(repo: Path) -> set[str]:
    """Commits at the tip of the remote default branch, as far as local refs know."""
    result = git(
        repo,
        "for-each-ref",
        "--format=%(objectname)",
        "refs/remotes/origin/HEAD",
        "refs/remotes/origin/main",
        "refs/remotes/origin/master",
    )
    if result.returncode != 0:
        return set()
    return {line.strip() for line in result.stdout.splitlines() if line.strip()}


def on_default_history(repo: Path, head: str, tips: set[str]) -> bool:
    """Whether `head` was itself a default branch commit, so a merged PR that holds it
    is not this worktree's work."""
    if head in tips:
        return True
    if not tips:
        raise RuntimeError("no default branch ref; run: git remote set-head origin --auto")
    result = git(repo, "rev-list", "--first-parent", *sorted(tips))
    if result.returncode != 0:
        raise RuntimeError("git could not read the default branch history")
    return head in result.stdout.split()


def dirt_kind(worktree: Path) -> tuple[str, int]:
    """Return ("clean" | "ignored-only" | "dirty", item count).

    Ignored files are reproducible junk or local config, so only they can be swept;
    tracked, untracked, index-flag, and submodule state is work and keeps the worktree.
    """
    items = cleanup.index_flag_items(worktree) + cleanup.dirty_items(worktree)
    if not items:
        return "clean", 0
    if any(not item.startswith("!! ") for item in items):
        return "dirty", sum(1 for item in items if not item.startswith("!! "))
    return "ignored-only", len(items)


def staleness(worktree: Path, head: str, max_age_days: int) -> str | None:
    """Reason string when both the HEAD commit and the directory are older than the
    threshold. The directory mtime guards a worktree someone still uses at an old
    commit; the commit age guards a worktree whose build junk keeps the mtime fresh."""
    try:
        stamp = git(worktree, "log", "-1", "--format=%cI", head)
        if stamp.returncode != 0:
            return None
        commit_at = datetime.fromisoformat(stamp.stdout.strip())
        dir_at = datetime.fromtimestamp(worktree.stat().st_mtime, tz=UTC)
    except (RuntimeError, OSError, ValueError):
        return None
    cutoff = datetime.now(UTC) - timedelta(days=max_age_days)
    if commit_at >= cutoff or dir_at >= cutoff:
        return None
    idle = (datetime.now(UTC) - max(commit_at, dir_at)).days
    return f"stale, idle {max(idle, 0)}+ days"


def pr_evidence(slug: str, head: str) -> tuple[str, str, int | None]:
    """Return (category, reason, pr number) from the PRs GitHub ties to `head`."""
    result = gh_run(["gh", "api", "-X", "GET", f"repos/{slug}/commits/{head}/pulls"])
    if result.returncode != 0:
        if "No commit found" in result.stderr:
            return "keep-unpushed", "GitHub has no such commit", None
        kind, _ = failure_category(result.stderr)
        return "keep-unreadable", f"gh {kind}", None
    try:
        prs = json.loads(result.stdout or "[]")
    except json.JSONDecodeError:
        return "keep-unreadable", "gh returned unparseable output", None
    if not isinstance(prs, list):
        return "keep-unreadable", "gh returned unexpected JSON", None
    prs = [p for p in prs if isinstance(p, dict)]
    open_prs = [p for p in prs if p.get("state") == "open"]
    if open_prs:
        return "keep-open-pr", "PR still open", open_prs[0].get("number")
    merged = [p for p in prs if p.get("merged_at")]
    if merged:
        return "removable", "commit is in a merged PR", merged[0].get("number")
    return "keep-no-pr", "no merged or open PR contains the commit", None


def classify(worktree: Path, max_age_days: int) -> dict[str, Any]:
    item: dict[str, Any] = {"name": worktree.name, "path": str(worktree)}

    def done(category: str, reason: str, **extra: Any) -> dict[str, Any]:
        return {**item, "category": category, "reason": reason, **extra}

    try:
        repo, admin = common_repo(worktree)
    except OSError as exc:
        return done("keep-unreadable", f".git unreadable: {exc.strerror or exc}")
    if repo is None or admin is None:
        return done("keep-unreadable", "not a linked worktree")
    item["repo"] = str(repo)
    if inside(Path.cwd(), worktree):
        return done("keep-in-use", "current directory is inside it")
    if (admin / "locked").exists() and not is_quarantine(worktree.name):
        return done("keep-locked", "locked outside this workflow")
    try:
        kind, dirt_count = dirt_kind(worktree)
        head = git(worktree, "rev-parse", "HEAD")
        origin = git(repo, "remote", "get-url", "origin")
        tips = default_tips(repo)
    except (RuntimeError, cleanup.GitError) as exc:
        return done("keep-unreadable", str(exc))
    if head.returncode != 0 or origin.returncode != 0:
        return done("keep-unreadable", "git could not read the worktree")
    item["head"] = head.stdout.strip()
    try:
        default_commit = on_default_history(repo, item["head"], tips)
    except RuntimeError as exc:
        return done("keep-unreadable", str(exc))
    if any((admin / marker).exists() for marker in cleanup.IN_PROGRESS):
        return done("keep-dirty", "git operation in progress")
    match = SLUG_RE.search(origin.stdout.strip())
    if not match:
        return done("keep-unreadable", "origin is not a GitHub remote")
    stale = staleness(worktree, item["head"], max_age_days)
    if kind == "dirty":
        return done("keep-dirty", f"{dirt_count} changed paths")
    if kind == "ignored-only" and not stale:
        return done("keep-dirty", f"{dirt_count} ignored files, not stale yet")
    if default_commit:
        if stale:
            return done("removable", f"default branch commit; {stale}")
        return done(
            "keep-no-pr",
            "HEAD is a default branch commit, so the merged PR is not this worktree's work",
        )
    category, reason, number = pr_evidence("/".join(match.groups()), item["head"])
    if category in ("keep-open-pr", "keep-unreadable"):
        return done(category, reason, pr=number)
    if kind == "ignored-only":
        return done("removable", f"only {dirt_count} ignored files; {stale}")
    if category == "removable" or not stale:
        return done(category, reason, pr=number)
    if category == "keep-unpushed":
        return done("salvageable", f"{reason}; {stale}")
    return done("removable", f"{reason}; {stale}", pr=number)


def scan(args: argparse.Namespace) -> int:
    root = Path(args.root)
    dirs = sorted(p for p in root.iterdir() if p.is_dir()) if root.is_dir() else []
    with ThreadPoolExecutor(max_workers=WORKERS) as pool:
        items = list(pool.map(lambda d: classify(d, args.max_age_days), dirs))
    counts: dict[str, int] = dict.fromkeys(CATEGORIES, 0)
    for item in items:
        category = str(item["category"])
        counts[category] = counts.get(category, 0) + 1
        if category in ACTIONABLE:
            item["size_kb"] = size_kb(Path(str(item["path"])))
    freed_mb = sum(int(i.get("size_kb", 0)) for i in items) // 1024
    actionable = sum(counts[k] for k in ACTIONABLE)
    report = {
        "generated_at": datetime.now(UTC).isoformat(timespec="seconds"),
        "root": str(root),
        "max_age_days": args.max_age_days,
        "counts": counts,
        "actionable": actionable,
        "actionable_mb": freed_mb,
        "items": items,
    }
    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(report, indent=1) + "\n")
    summary = ", ".join(f"{k}={v}" for k, v in sorted(counts.items()))
    print(
        f"worktree-sweep scan: {summary}; actionable {actionable} "
        f"({freed_mb} MB); report {out}"
    )
    return 0


def salvage_ref_name(name: str) -> str:
    slug = re.sub(r"[^A-Za-z0-9._/]+", "-", name.lstrip(".")).strip("-.")
    return f"nase-salvage/{slug}"


def salvage_commit(repo: Path, head: str, name: str) -> str | None:
    """Pin `head` with a local branch when no ref contains it, so removing the
    worktree directory cannot lose the commit. Returns a skip reason, or None."""
    refs = git(repo, "for-each-ref", "--contains", head, "--format=%(refname)")
    if refs.returncode != 0:
        return "could not list refs containing HEAD"
    if refs.stdout.strip():
        return None
    branch = salvage_ref_name(name)
    created = git(repo, "branch", branch, head)
    if created.returncode != 0:
        return f"could not create {branch}: {created.stderr.strip()[:120]}"
    return None


def remove_one(
    root: Path, item: dict[str, Any], max_age_days: int
) -> tuple[bool, str, int, str]:
    raw_path = item.get("path")
    if not isinstance(raw_path, str):
        return False, "item has no path", 0, ""
    path = Path(raw_path)
    if path.parent.resolve() != root.resolve():
        return False, "path is not a direct child of the root", 0, ""
    if not path.is_dir():
        return False, "path missing", 0, ""
    if inside(Path.cwd(), path):
        return False, "current directory is inside it", 0, ""
    try:
        repo, admin = common_repo(path)
    except OSError as exc:
        return False, f".git unreadable: {exc.strerror or exc}", 0, ""
    if repo is None or admin is None:
        return False, "not a linked worktree", 0, ""
    try:
        kind, _count = dirt_kind(path)
        head = git(path, "rev-parse", "HEAD")
    except (RuntimeError, cleanup.GitError) as exc:
        return False, str(exc), 0, ""
    if kind == "dirty":
        return False, "changed since scan", 0, ""
    if head.returncode != 0:
        return False, "git could not read the worktree", 0, ""
    if head.stdout.strip() != item.get("head"):
        return False, "HEAD moved since scan", 0, ""
    if kind == "ignored-only" and not staleness(path, item["head"], max_age_days):
        return False, "ignored files, not stale", 0, ""
    if any((admin / marker).exists() for marker in cleanup.IN_PROGRESS):
        return False, "git operation in progress", 0, ""
    locked = (admin / "locked").exists()
    if locked and not is_quarantine(path.name):
        return False, "locked outside this workflow", 0, ""
    # Every category, not only `salvageable`: a detached HEAD can hold an unpushed
    # commit and still classify as removable (ignored-only dirt, or no PR).
    why = salvage_commit(repo, head.stdout.strip(), path.name)
    if why:
        return False, why, 0, ""
    try:
        freed = int(item.get("size_kb", 0))
    except (TypeError, ValueError):
        freed = 0
    try:
        if locked:
            git(repo, "worktree", "unlock", str(path))
        removed = git(
            repo, "worktree", "remove", str(path), timeout=REMOVE_TIMEOUT_SECONDS
        )
    except RuntimeError as exc:
        if locked:
            with contextlib.suppress(RuntimeError):
                git(repo, "worktree", "lock", str(path))
        return False, str(exc), 0, ""
    if removed.returncode != 0:
        if locked:
            with contextlib.suppress(RuntimeError):
                git(repo, "worktree", "lock", str(path))
        return False, removed.stderr.strip()[:200], 0, ""
    return True, "", freed, str(repo)


def apply(args: argparse.Namespace) -> int:
    root = Path(args.root).resolve()
    try:
        report = json.loads(Path(args.report).read_text())
        report_root = Path(str(report["root"])).resolve()
        items = [i for i in report["items"] if i.get("category") in ACTIONABLE]
        max_age_days = int(report["max_age_days"])
    except (OSError, KeyError, TypeError, AttributeError, ValueError) as exc:
        print(f"worktree-sweep: unreadable report: {exc}", file=sys.stderr)
        return 2
    if report_root != root:
        print(
            f"worktree-sweep: report root {report_root} does not match --root {root}",
            file=sys.stderr,
        )
        return 2
    removed = 0
    freed_kb = 0
    skipped: list[tuple[str, str]] = []
    repos: set[str] = set()
    for item in items:
        ok, why, freed, repo = remove_one(root, item, max_age_days)
        if ok:
            removed += 1
            freed_kb += freed
            if repo:
                repos.add(repo)
        else:
            skipped.append((str(item.get("name", item.get("path", "?"))), why))
    for repo in sorted(repos):
        try:
            pruned = git(Path(repo), "worktree", "prune")
        except RuntimeError as exc:
            print(f"  WARN prune {repo} - {exc}", file=sys.stderr)
            continue
        if pruned.returncode != 0:
            detail = pruned.stderr.strip() or f"exit {pruned.returncode}"
            print(f"  WARN prune {repo} - {detail}", file=sys.stderr)
    print(
        f"worktree-sweep apply: removed {removed}, skipped {len(skipped)}, "
        f"freed {freed_kb // 1024} MB"
    )
    for name, why in skipped[:LISTED_SKIPS]:
        print(f"  SKIP {name} - {why}")
    if len(skipped) > LISTED_SKIPS:
        print(f"  ... {len(skipped) - LISTED_SKIPS} more")
    return 0


def parser() -> argparse.ArgumentParser:
    top = argparse.ArgumentParser(description=(__doc__ or "").split("\n\n")[0])
    sub = top.add_subparsers(dest="command", required=True)
    scan_p = sub.add_parser("scan", help="classify worktrees, read-only")
    scan_p.add_argument("--root", default=str(DEFAULT_ROOT))
    scan_p.add_argument("--out", required=True, help="where to write the JSON report")
    scan_p.add_argument(
        "--max-age-days",
        type=int,
        default=DEFAULT_MAX_AGE_DAYS,
        help="both commit and directory must be older than this to be stale",
    )
    scan_p.set_defaults(func=scan)
    apply_p = sub.add_parser("apply", help="remove the report's actionable items")
    apply_p.add_argument("--root", default=str(DEFAULT_ROOT))
    apply_p.add_argument("--report", required=True)
    apply_p.set_defaults(func=apply)
    return top


def main() -> int:
    args = parser().parse_args()
    return args.func(args)


if __name__ == "__main__":
    utf8_stdio()
    sys.exit(main())
