# Ship Playbook

Owned by `/nase:ship`. It proves a stack of dependent PRs bottom-up and reports how far up the proofs reach. With `--advance`, after a human merges the bottom PR on GitHub, it moves every open PR above it onto the merge result.

## Contents

- Boundaries
- State
- Verify phases 0 to 6 (read-only)
- Advance phases 7 to 12 (the only phases that write)
- Failure rules

## Boundaries

- The agent never runs `gh pr merge`. The merge is a human action on GitHub, and `merge` is `never` at every autonomy level (`autonomy-policy.py --class merge`).
- `ship` never writes a verdict. The proof is the `/nase:validate` recap, read only through `ship-state.py recap`. A subagent's "passed" is a lead, and a subagent cannot write the recap, so validation runs in the main thread (`.claude/commands/nase/validate.md`, Invariants and section 8).
- Single-chain stacks in one repo only. A fork PR, a PR on another repo, or two PRs on one parent stops the run.
- `ship` edits no effort doc and no code.

## State

```
owner, repo, default_branch, repo_path
stack[]: { number, url, base, head, head_sha, merge_base, state, isDraft, mergeStateStatus,
           verdict, recap_path, recap_head_sha, recap_merge_base }
verified_run[], ceiling, next_to_validate
cascade[]: { number, branch, author, old_head, new_head, same_patch }   (--advance only, bottom-up)
retargeted[], force_pushed[]                                             (--advance only)
```

`merge_base` is `git -C {repo_path} merge-base {head_sha} {parent head_sha}`, or `origin/{default_branch}` for the bottom PR. It does not move when the default branch moves, so a proof survives an unrelated merge to `main`. It is the same value `/nase:validate` records as its base SHA.

`recap_path` is `workspace/recaps/validate-{repo}-{number}.md`.

## Verify phases 0 to 6 (read-only)

0. **Input guard.** Parse the argument with `.claude/docs/pr-input-guard.md`, then resolve the repo with `.claude/docs/repo-resolution.md` Part 1. No argument uses the current branch's PR. If there is none, ask for one PR with `AskUserQuestion`.
1. **Resolve the stack.** Run `git -C {repo_path} fetch origin` first. For each PR, run `python3 .claude/scripts/pr-github-helper.py metadata {ref} --variant light` for `state`, `isDraft`, `mergeStateStatus`, `headRefOid` and `baseRefName`. The light variant has no `headRefName`, so find the parent with `gh pr list --repo {o}/{r} --head {baseRefName} --state open --json number,headRefName,headRefOid,baseRefName,isCrossRepository` and the children with the same call using `--base {headRefName}`. Keep the `gh` words literal: no variable builds the noun or verb. Walk down to the default branch, then up. Stop on `parent_missing`, or on `fork_pr` when `isCrossRepository` is true. Compute `merge_base` per PR.
2. **Read recaps.** For each PR, run `python3 .claude/scripts/ship-state.py recap {recap_path}`. Exit 0 gives the verdict and both SHAs, or nulls when no recap exists. Exit 1 (`unparseable_recap`) means `not_validated`. Write the stack to a file under `workspace/tmp/` and run `python3 .claude/scripts/ship-state.py select {file}`. Exit 1 prints `{"error": "<code>", "pr": N}` with one of `no_bottom`, `branching`, `broken_chain` or `closed_pr`. Report it and stop.
3. **Ask once.** `.claude/docs/validate-integration.md` ("The ask is the caller's") requires one ask before validate runs. Ask once for the whole stack with `AskUserQuestion`. List the PRs `select` did not mark `verified`, from `next_to_validate` up, with the cost line: two worktrees plus install, build and test per PR. The options are run / run static checks only / skip. The static-only option says that static checks cannot verify a behavior claim, so a PR that makes one gets at best `PARTIAL` and the run stops there. Validate's own trust gate still asks per PR when its policy says so.
4. **Validate bottom-up.** Run `/nase:validate {pr_url}` in the main thread, one PR at a time, starting at `next_to_validate`. After each run, re-read its recap and re-run `select`. Stop at the first PR that is not `verified`. Every PR above it builds on code that cannot land yet, so proving it adds cost and no information the ceiling needs. Those PRs are not validated this run. The report shows the status `select` gives them, which can be `verified` or `stale` from an older recap, and they stay above the ceiling because `verified_run` is a prefix. If a PR's head moved during its run, the recap is `stale`; run validate on it again.
5. **Report.** Write `workspace/recaps/ship-{repo}-{bottom-pr}.md`: one row per PR (number, URL, status, verdict, recap path, `mergeStateStatus`), then `verified_run`, `ceiling`, the first blocker with its reason, and a `## Unconfirmed` list or `None`. The ceiling is a proof limit, not a merge order: the human decides what to merge. Chat gets the path and at most five lines (`.claude/docs/skill-contract.md`).
6. **Close.** `python3 .claude/scripts/daily-log-append.py ship "{N} PRs, {V} verified, ceiling #{n}, {blocker}"`.

## Advance phases 7 to 12 (the only phases that write)

Moving only the child would break the stack. The grandchild's base is still the child's branch and it still holds the child's pre-rebase commits, so its GitHub diff would mix in the parent's and the child's commits, and the next `--advance` would miss it because it does not contain the child's new head. So the whole stack above the merged PR moves in one cascade.

7. **Find the child.** Read the merged PR with `gh pr view {n} -R {o}/{r} --json headRefName,headRefOid,state`. It must be `MERGED`. Its `headRefOid` is `old_parent_head`. List open PRs with `gh pr list --repo {o}/{r} --state open --json number,headRefName,headRefOid,baseRefName,isCrossRepository,author`. Keep only those whose `baseRefName` is the merged PR's `headRefName` or `{default_branch}`, which covers a child GitHub has retargeted and one it has not. For each, run `git -C {repo_path} fetch origin pull/{n}/head:refs/remotes/origin/pr/{n}` and keep it only if `git -C {repo_path} merge-base --is-ancestor {old_parent_head} origin/pr/{n}` holds. A kept PR with `isCrossRepository` true stops with `fork_pr`. Zero left means nothing to do. Two or more is `branching`. Exactly one is the child.
8. **Re-read the chain above.** The child must be `OPEN`; a `CLOSED` child stops with `child_closed`. What GitHub does to a child whose base branch is deleted on merge is not documented, so read the state and do not assume it. Walk up from the child with phase 1's `--base {headRefName}` lookup to build `cascade[]`, bottom-up. Run `select` on it, with the merged PR included as `state: MERGED`, so that an unretargeted child still resolves as the bottom. Read the viewer with `gh api user --jq .login`. If a PR's `author.login` differs from the viewer, cut `cascade[]` just below it and record `foreign_author` with that PR's number. If the child itself is foreign, stop before any rebase.
9. **Rebase the cascade.** Create a worktree per `.claude/docs/worktree-pattern.md` with suffix `ship`, on `origin/{default_branch}`, detached. In it, run `git branch ship/{n} {old_head}` for each cascade PR. These refs are new, so no other worktree has them checked out. Then, bottom-up, run `git rebase --no-update-refs --onto {below_new_head} {below_old_head} ship/{n}` for each one. For the child, `below_new_head` is `origin/{default_branch}` and `below_old_head` is `old_parent_head`; above it, they are the new head (`ship/` ref) and the old head of the PR below. Never pass `--update-refs`: it also moves the user's own local branches of the stack, before step 11 asks. Each `ship/{n}` then holds that PR's `new_head`. A conflict runs `git rebase --abort`, keeps the worktree, names the PR whose commits conflicted, and stops.
10. **Same patch?** For each cascade PR, bottom-up, run `python3 .claude/scripts/content-identity.py same-patch --repo {work_root} --old-base {below_old_head} --old-head {old_head} --new-base {below_new_head} --new-head {new_head}`. For the child, `below_old_head` is `old_parent_head` and `below_new_head` is `origin/{default_branch}`. Exit 0 means that PR's own diff is unchanged. Exit 1 or 2 on any PR stops before any push with `revalidate_needed`, naming the kept worktree, the PR whose patch changed, and the exact push command from step 11, so the user can inspect it and push by hand. The check ignores whitespace and cannot see how the moved base interacts with the branch; CI covers that.
11. **Approve once, then write.** `python3 .claude/scripts/autonomy-policy.py --class force-push` answers `never`, so this stop is mandatory at every level. One `AskUserQuestion` lists, per cascade PR, the old and new head and the same-patch result, plus the retarget when the child's base is not the default branch, the exact push command, and any `foreign_author` cut. On approval:
    - **Retarget** (only when needed): `gh pr edit {n} -R {o}/{r} --base {default_branch}` through an `external-write-action.py` manifest per `.claude/docs/external-mutation-policy.md`. The class is not in the autonomy table, so it is `ask`, and this approval covers it.
    - **Push**: one `git -C {work_root} push --atomic origin` with, per cascade PR, `--force-with-lease=refs/heads/{branch}:{old_head}` and the refspec `ship/{n}:refs/heads/{branch}`. `git` is not a manifest-guarded executable, so the approval and the leases are the gate, as for `address-comments` in `.claude/docs/commit-push-pattern.md`. `--atomic` moves every branch or none, so a lease that fails on one PR cannot leave the stack half-pushed. Never pass `--admin` or a bare `--force`.
    - If the retarget succeeds and the push fails, say so in the report. Re-running `--advance` is safe, because step 7 finds the child by base and ancestry either way.
12. **Report and close.** Write `workspace/recaps/ship-{repo}-{merged-pr}-advance.md`: one row per cascade PR (number, old head, new head, same-patch result, pushed or not), the retarget result, the push result, any `foreign_author` cut with the command its author runs (`git rebase --no-update-refs --onto {new_head of the PR below} {old_head of the PR below}`), and a `## Unconfirmed` list or `None`. The push restarts CI on every pushed PR and turns their recaps stale, so end with "re-run `/nase:ship` when checks are green". Append the daily-log line. Clean this run's worktree with `.claude/docs/worktree-pattern.md → Cleanup`.

## Failure rules

Every phase stops before any downstream change, keeps the worktree, and names the exact failing step and stop code. A stop in phases 7 to 11 still writes the advance report from step 12, naming the stop code. A `/nase:validate` that cannot run is `validate_unavailable`, and `ship` never replaces it with its own claim.
