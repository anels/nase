# FSD Closeout

This reference owns the end of a `/nase:fsd` run: the Phase 10 report, the success-criteria closure ledger, the daily log line, and error handling. Load it at Phase 10.

## Contents

- [Phase 10: Report](#phase-10-report)
- [Error Handling](#error-handling)

## Phase 10: Report

For a no-worktree flow, delete `workspace/tmp/fsd-phases-{branch_slug}.md` and
`workspace/tmp/fsd-research-{branch_slug}.md` before reporting.

**First build the Success-Criteria Ledger.** When Phase 8.6 ran, it already built it, so reuse that result. One row per `success_criteria` item (from Phase 2 / the design doc), each mapped to exactly one:
- `proven` - cite the evidence: a test name, a Phase 8.5 matrix row, or a check run. A green build is not proof a criterion is met.
- `waived` - recorded reason.
- `blocked` - named blocker.

Derive `closure_state`:
- `done` - every required criterion is `proven`; the review returned `PROCEED` for the final candidate and bundle; the staged and committed trees equal `approved_candidate_tree_oid`; and final command evidence is newer than the last modification. `PROCEED` may come from the repair review, when it covers the final tree. The first review and the repair review together then cover every line.
  - `review_outcome = not-run` fails this by definition, since there is no `PROCEED` and no `approved_candidate_tree_oid`. The review gate is never skipped, so such a run stopped at Phase 6.4 and reports `not-closed`; it never reaches a waiver.
- `conditional` - every required criterion is `proven` or `waived`, with waiver reasons named.
- `not-closed` - any required criterion is `blocked` or unproven.

Never print `done ✓` when a criterion or final QA condition is unproven. If `success_criteria` = "Manual verify" (no explicit criteria), skip the ledger, but still require the review and tree-binding conditions. Note only the user-facing verification deferral.

**When `disclose_unreviewed_repair` is true,** the tree that shipped is not the tree that was reviewed. Take the value from the repair review, not from the first `AUTOFIX` decision. It is true when the repair review returns `AUTOFIX`, `NEEDS_HUMAN`, or no usable result. Say so in the report and name the files as `.claude/docs/fsd-repair-review.md` says, so whoever reads the PR can weigh it. An unreviewed repair that goes unmentioned is not acceptable. After a repair review, the `Review` line shows both results, for example `Review: AUTOFIX, repair review PROCEED` or `Review: AUTOFIX, repair review: not usable ({reason})`. `Reviewed` is the tree of the last review that returned a result, and `Bundle SHA` is the bundle of that review.

**When `review_outcome = not-run`,** the run stopped at Phase 6.4 because the first review's reviewer could not return a usable result, and nothing was committed or pushed. The report says so as an error, names the reviewer (`nase-verifier`), the attempt count, and what came back, and points at the retained candidate artifacts so the review can be re-run. It may list which deterministic gates passed, as context only, never as a substitute for the review. In the summary below, `Candidate` carries `tested_candidate_tree_oid`, `Reviewed` reads `not reviewed`, and `Review` names what came back rather than an action the reducer never returned. `disclose_unreviewed_repair` and `not-run` cannot both be set, because `not-run` ends the run before any repair reaches Phase 7.

Print a concise summary:

```
FSD {done ✓ | conditional ⚠ | not-closed ✗}

  Repo:        {repo_name}
  Branch:      {branch_name}
  Test iters:  {N} (passed on iteration N)
  Candidate:   {approved_candidate_tree_oid}
  Reviewed:    {reviewed_candidate_tree_oid} - append "(repaired after review, unreviewed)" when disclose_unreviewed_repair
  Bundle SHA:  {bundle_sha256}
  Review:      {review_action} - note the retry or context refill when the pass used one
  Tests:       {focused and canonical command evidence}; flip check: {flipped test count, skip reason, or confirmed catch}
  QA fixes:    {P0/P1 auto-fixed count}; {deferred count} deferred
  Context:     {context batch count}
  QA blocker:  {infrastructure/evidence blocker or "none"}
  PR:          {PR URL} - or "not opened"
  Ready:       {ready_state} - `n/a` when no PR was opened
  Worktree:    {worktree_report}

Criteria: - omit block if "Manual verify"
  - {criterion} - proven: {evidence}
  - {criterion} - waived: {reason} - or blocked: {blocker}

Verification matrix (full matrix appended to PR body):
  🔥 Critical:  {critical layer label} - {why} - omit if no critical row
  Caveat:      {coverage caveat} - omit if none
  Required:    {list required rows by short label}
  Recommended: {list recommended rows by short label} - omit if none

Next: {next_step}
```

Pick `next_step` from `ready_state`:
- `ready`: `request reviewers with /nase:request-review {pr_url}`.
- `draft - {reasons}`: `clear {reasons}, then run /nase:prep-merge {pr_url} or mark it ready yourself`. Print every unmet condition from Phase 8.6, not only the first.
- `ready - unverified ({reasons})`: `the PR is already ready for review but {reasons} - re-draft it or clear them before asking for review`.
- `MERGED` or `CLOSED`: `the PR was {state} while this run worked - report that state and skip the review request`.
- `n/a`: `open a PR, run the Verification matrix, then mark it ready`.

If Phase 8.5 produced no rows (pure docs / comments change), omit the entire "Verification matrix" block.

If the Phase 1 gate-profile load used the live-fetch fallback, add the stale-KB note from `.claude/docs/pr-gates-consumption.md` §2 (`Run /nase:onboard {repo} to persist`).

Append to the daily log following `.claude/docs/daily-log-format.md` (tag: `fsd`; add `large-diff` too if Phase 6.1 marked it).
Log: `{one-line task summary} -> \`{branch_name}\` [{PR URL or "no PR"}]`

If the run had a surprise/non-obvious win (novel approach, avoided near-miss, build iters > 1, ambiguous requirement resolved), append to `workspace/journals/{YYYY-MM-DD}.md`:

```
### fsd: {one-line task summary}
- **Approach**: {Direct / Team / Phase-isolated} - {why it fit this task}
- **What worked**: {key decision or technique that made implementation smooth}
- **Build iters**: {N}/5
- **Gotchas**: {any surprise or near-miss}
```

Skip failed or routine no-surprise runs; routine wins dilute downstream skill-optimization signal.

When the surprise is a rule that would help a later run, also write it as a lesson per `.claude/docs/lessons-format.md -> Writing a lesson from a run`. Phase 3 of the next run reads it back.

## Error Handling

<error_handling>

- **Continue after Phase 2** - ordinary build, test, quality, and spec failures are automatically repaired and reverified. Ask only for an approved human blocker, the existing external mutation gates, >1500-line scope choice, or secret uncertainty.
- **Protected branches** - never commit directly to `main`, `master`, `develop`, or `release/*`. FSD always works on a feature branch.
- **Worktree path** - always take it from `.claude/docs/worktree-pattern.md -> Naming Convention` (`$HOME/.nase-worktrees/{repo_name}-{suffix}`). Never create it inside the repo, which causes git nesting issues, and never under `/tmp`, which the OS sweeps.
- **Secrets** - if unsure about a file during the staging scan, stop and ask rather than committing and reverting later.
- **Test loop bound** - 5 cumulative iterations is a hard cap and the review pass does not reset it. Exhaust automatic repairs before surfacing an evidence or infrastructure terminal state.
- **PR opens as draft** - FSD never opens a ready-for-review PR. Only Phase 8.6 marks it ready, and only when all four conditions hold. No other phase runs `gh pr ready`.

</error_handling>
