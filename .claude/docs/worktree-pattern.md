# Git Worktree Pattern

## Contents

- Naming Convention
- Creation
- Key Rule
- Recovery: branch already used by another worktree
- Recovery: a concurrent session moved your worktree
- Cleanup
- Sweep

Shared worktree creation and cleanup pattern used by nase skills.

---

## Naming Convention

Worktrees live under one fixed root outside every repo, so no product repo's parent
directory accumulates `{repo}-fsd`, `{repo}-fsd-1`, `{repo}-address-comments` leftovers:

```
{worktree_root}/{repo_name}-{suffix}
```

`{worktree_root}` is `$HOME/.nase-worktrees`. Expand `$HOME` to its absolute value
before using the path - the skills pass these paths to `git -C` and to file tools that
do not perform shell tilde expansion.

If that path already exists, append `-1`, `-2`, etc. until an available path is found.
An existing path usually means a concurrent session, not stale garbage, so never reuse
or delete it.

Each skill uses its own suffix (e.g. `fsd`, `address-comments`, `prep-merge`).

**Do not put the root in `/tmp`.** macOS runs `com.apple.tmp_cleaner` daily at 00:00 and
deletes aged `/tmp` content regardless of Git worktree locks. That silently destroys the
retained quarantine worktrees this pattern's cleanup step deliberately keeps for human
inspection - and any uncommitted work inside a retained dirty worktree - while leaving a
stale locked entry in `git worktree list`. `$HOME` is not swept.

## Creation

```bash
mkdir -p "$HOME/.nase-worktrees"
git -C {repo_path} worktree add {worktree_path} {ref}
```

`{worktree_root}` is shared across repos, so it may already hold another repo's
worktrees. Create it with `mkdir -p` and never clear it wholesale.

Where `{ref}` is one of:
- `origin/{branch_name}` - existing remote branch (most skills, e.g. address-comments, prep-merge)
- `-b {new_branch} origin/{default_branch}` - create a new branch off default (e.g. fsd)

After creating the worktree, if you need the local branch to track the remote (not detached HEAD):

```bash
git -C {worktree_path} checkout -B {branch_name} origin/{branch_name}
```

## Key Rule

**Do NOT use `EnterWorktree`** - it creates its own worktree and won't adopt one you already created. Use absolute paths to `{worktree_path}` for all subsequent git and file operations instead.

## Recovery: branch already used by another worktree

If `git worktree add origin/{branch}` reports the branch is already checked out elsewhere (typically the main repo on the same branch), the new worktree comes up on **detached HEAD** and `checkout -B {branch} origin/{branch}` will fail with `fatal: '{branch}' is already used by worktree at '...'`.

Do **not** switch the main repo off the branch - that touches the user's working state. Instead:

1. Leave the worktree on detached HEAD.
2. Do all work (rebase with `--no-update-refs`, soft-reset, commit) there as usual.
3. Push using the remote branch ref directly, with a SHA-pinned lease:

   ```bash
   git -C {worktree_path} push \
     --force-with-lease={branch}:{expected_remote_oid} \
     origin HEAD:{branch}
   ```

   The lease verifies the remote SHA without needing a local branch ref; `HEAD:{branch}` lands the new commit on the remote branch. The main repo's branch ref auto-updates on next fetch.

4. Cleanup uses the same remote-OID verification as branch-attached worktrees.

## Recovery: a concurrent session moved your worktree

A concurrent `/nase:address-comments` (or other) session sharing repo state can check out a different branch in your worktree path between phases, silently dropping your uncommitted edits. So re-verify HEAD before commit: confirm `git -C {worktree_path} rev-parse --abbrev-ref HEAD` still equals `{branch}` before staging.

If it moved, do **not** yank the worktree back - the other session may be mid-flight on it. Create a fresh suffixed worktree (e.g. `{suffix}-1`) on `origin/{branch}` and redo the edits. `origin` HEAD is the source of truth and uncommitted edits are cheap to redo.

## Cleanup

After the branch has been pushed, capture the exact local OID and verify that the
remote branch still points to it before removing anything:

```bash
NASE_ROOT=$(git rev-parse --show-toplevel)
EXPECTED_HEAD=$(git -C {worktree_path} rev-parse HEAD)
python3 "$NASE_ROOT/.claude/scripts/worktree-cleanup.py" \
  --repo {repo_path} \
  --worktree {worktree_path} \
  --remote origin \
  --remote-ref refs/heads/{branch_name} \
  --expected-head "$EXPECTED_HEAD"
```

The helper refuses the primary or locked worktree, in-progress Git operations,
remote drift or an unavailable remote, and any tracked, untracked, ignored, or
recursive submodule content. NUL-delimited index inspection also rejects
assume-unchanged, skip-worktree, and fsmonitor-valid entries before the claim.
It never uses `--force`.

The helper uses plain `git worktree move` to claim the clean worktree at a unique
sibling path and repeats the HEAD, remote, and dirty checks.
If another process recreates the old path, both the registered worktree and the
foreign path are preserved. A temporary local safety ref pins HEAD through the
claim and remote recheck. It then locks and retains the claimed worktree:
portable Git has no atomic delete-if-clean operation, so a final scan cannot
prove that another process will not write immediately before deletion. Inspect
the claimed path manually only after confirming no process can still write to
it, then explicitly unlock and remove it.

Return codes - there is no `0`. The helper never removes a worktree, so "cleanup"
here means quarantine-and-report:

- `3`: safely retained. Report the returned path as a non-failure outcome, plus up
  to 20 dirty items and the count of any items omitted past that cap. Never
  summarize `3` as removed or cleaned up; for a verified-clean worktree it is the
  normal locked-quarantine result.
- `2`: invalid input or unparseable Git state; stop the workflow and report the error.

Automated consumers must keep cleanup-only state and research artifacts on
return `3`. Never run cleanup at all when the workflow used the primary checkout.

## Sweep

Cleanup quarantines and never deletes, so `{worktree_root}` accumulates locked
`.{name}.nase-cleanup-{id}` directories and live worktrees whose PRs merged long ago.
`/nase:worktree-sweep` removes them; `/nase:wrap-up` Step 13 calls that skill:

```bash
python3 "$NASE_ROOT/.claude/scripts/worktree-sweep.py" scan --out {report}
python3 "$NASE_ROOT/.claude/scripts/worktree-sweep.py" apply --report {report}
```

`scan` is read-only and sorts every directory into one category. Two categories are
actionable, and only those are ever deleted:

- `removable` - the worktree holds nothing unique. Either it is clean and GitHub ties
  its HEAD commit to a merged PR, or it is stale and one of these holds: no PR contains
  the commit, a closed PR contains it without merging, HEAD is a default branch commit,
  or only ignored files dirty it and no open PR contains the commit.
- `salvageable` - stale and unpushed (GitHub lacks the HEAD commit). `apply` pins the
  commit with a local `nase-salvage/{name}` branch unless another local ref already
  contains it, then removes the directory. The commit survives; only the checkout goes.

Stale means both the HEAD commit and the directory mtime are older than
`--max-age-days` (default 14). The directory mtime guards a worktree someone still uses
at an old commit; the commit age guards a new worktree whose build junk keeps the mtime
fresh.

Every `keep-*` category is a reason to leave the worktree: `keep-open-pr`,
`keep-dirty` (tracked, untracked, index-flag, or submodule state, and ignored-only dirt
that is not stale yet), `keep-unpushed` (the commit is young), `keep-no-pr` (not stale, and
no merged or open PR has the commit or it is a default branch commit), `keep-locked`
(locked by something other than the quarantine, however old), `keep-in-use`, and
`keep-unreadable`. An unknown answer from git or GitHub is `keep-unreadable`, never actionable.

The evidence for PR state is the commit-to-PR association, not a branch ref. A squash
merge deletes the remote branch, so a ref check cannot tell a merged branch from lost
work.

`apply` re-checks each item before removal because a session can commit into a worktree
after the scan. It skips anything that now holds tracked or untracked changes, holds
ignored files while it is not stale, moved HEAD, or sits outside the root, refuses a report whose root differs from its own
`--root`, never passes `--force`, and prunes afterwards. Deletion is permanent, so the
skill asks the user once between the two commands; the script never prompts. Ignored
files inside a removed worktree, `.env`-style local-only files included, are deleted
with it.
`tests/scripts/test-worktree-sweep.sh` covers each category, the stale threshold, and
the skip cases.
