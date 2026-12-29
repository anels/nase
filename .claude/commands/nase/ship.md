---
name: nase:ship
description: "Prove a stack of dependent PRs bottom-up and report how far up it can merge; --advance moves the rest onto a merged PR. Use for ship a stack, stacked PRs, merge order, or restack after a merge; not for a single PR or merging."
argument-hint: "[pr-url | owner/repo#N] | --advance <merged-pr-url | owner/repo#N>"
category: Git workflow
---

Take a stack of dependent PRs from "ready" to "merged in order" without anyone tracking by hand which PR is proven, which proof went stale, and what each next PR's base must become after a squash merge.

**Input:**

```
/nase:ship [<pr-url> | owner/repo#N]
/nase:ship --advance <merged-pr-url | owner/repo#N>
```

The first form takes any PR in the stack; no argument uses the current branch's PR. The second form takes the PR a human just merged on GitHub.

Boundaries: `/nase:fsd` builds the PRs and opens each stacked PR on its parent. `/nase:validate` proves one target by running it. `/nase:prep-merge` prepares one PR and stops on a stacked one. This command owns the stack: the order, which proofs still hold, how far up they reach, and the rebase each PR needs after the one below it merges.

## Rules

- **The first form makes no external write.** It reads PR state, runs `/nase:validate`, and writes one local report.
- **The agent never merges.** The human merges on GitHub, then runs `--advance`.
- **A proof counts only at its SHAs.** A PR is `verified` only when its validate recap says `PASS` for its current head SHA and merge base. A rebase or a new push makes the proof `stale`.
- **`--advance` asks once before it writes.** One approval covers the retarget and one atomic force-push with a lease per branch. A PR authored by someone else is never pushed.
- Fork PRs, cross-repo stacks and branching stacks stop the run.

## Phases

Follow `.claude/docs/ship-playbook.md`. It owns the state, each phase, and the failure rules.

**S02 Safe stopping point.** In verify mode, when stacked changes can ship separately, trace the consumer at each affected boundary with the next PR delayed. Report the first prefix that cannot stand alone and the prerequisite it lacks alongside the computed ceiling. Keep validation and advance gates intact. Skip proven atomic deployments.

| Phase | What it does | Writes |
|---|---|---|
| 0-1 | Parse input, resolve the chain from the PR's base branches | none |
| 2 | Read each validate recap with `ship-state.py recap`, order the stack with `ship-state.py select` | none |
| 3-4 | Ask once for the whole stack, then run `/nase:validate` bottom-up until the first PR that is not `verified` | validate's own recaps |
| 5-6 | Report `verified_run`, `ceiling` and the first blocker; log | local report and log |
| 7-10 | `--advance`: find the child, rebase every open PR above the merged one, bottom-up, check each patch is unchanged | local worktree |
| 11 | One approval, then retarget the child if needed and push the cascade atomically | GitHub |
| 12 | Advance report, log, worktree cleanup | local report and log |

Stop codes: `parent_missing`, `fork_pr`, `no_bottom`, `branching`, `broken_chain`, `closed_pr`, `child_closed`, `foreign_author`, `revalidate_needed`, `validate_unavailable`.

## Report

Verify writes `workspace/recaps/ship-{repo}-{bottom-pr}.md`; `--advance` writes `workspace/recaps/ship-{repo}-{merged-pr}-advance.md`. Chat gets the path and at most five lines, per `.claude/docs/skill-contract.md`.
