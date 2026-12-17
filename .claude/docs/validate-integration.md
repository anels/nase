# Runtime Validation Integration (`/nase:validate`)

> Shared contract for `/nase:discuss-pr` and `/nase:fsd` deciding whether to run
> `/nase:validate`, and what to do with its verdict. `validate.md` owns how
> validate runs: worktrees, trust gate, claim table, report format, invariants.
> Nothing here restates that; the caller invokes the skill and reads its recap.

## Trigger (judgment call)

The caller decides after its analysis: discuss-pr after Steps 1-5.7 and before
Step 6; fsd after Phase 6.4 and before Phase 7. Propose runtime validation when
reading cannot settle at least one claim that matters:

- a high-confidence or blocking finding is a behavioral claim (the crash fires,
  the field is written, the regression appears) the diff cannot prove
- a bugfix, feature or perf claim has no base-versus-head runtime evidence
- discuss-pr: review threads or the PR description contain contradictory
  behavioral statements that a run would settle
- fsd: the change touches public surface, migration, config or concurrency
  paths, and the Phase 6.1 real run does not already cover the claim. The
  Phase 8.5 verification matrix is not built yet at this point; it reuses this
  gate's recap later instead of re-running the same commands.

Do not propose when the diff is docs-only or formatting-only, when every claim
is already settled by test or verification evidence, or when the change cannot
run locally. A skipped gate records the reason; silence is not a decision.

## The ask (mechanical)

One `AskUserQuestion` before anything runs:

- Question: run `/nase:validate` on `{target}`?
- Options: run / run static checks only / skip
- One line on the cost: validate creates two worktrees and runs install, build
  and test on both sides.

This ask is the caller's. Validate's own trust gate still governs what a run
may execute inside that run; neither ask replaces the other.

## Invocation (mechanical)

- discuss-pr invokes `/nase:validate {pr_url}`; fsd invokes
  `/nase:validate {work_root}` in local mode against the approved candidate
  tree.
- Do not inline validate's steps. Read the recap it writes
  (`workspace/recaps/validate-*.md`); the file is the artifact, the chat reply
  carries the verdict and highlights only.
- Record `validate_decision` (proposed, run or skip, with the reason) and
  `validate_outcome` (verdict and recap path) in the caller's state contract.

## Folding the verdict (decision table)

| Verdict per claim | discuss-pr | fsd |
|---|---|---|
| verified | finding keeps a run-verified badge; its confidence and severity rules still decide disposition | claim recorded as verified in the PR Verification section (Phase 8.5) |
| refuted | downgrade to non-blocking or drop; a refuted claim is never submitted as a comment | the approved tree is invalidated; disposition below |
| not verified | keep as a chat-only lead with the unresolved premise and next verification step unless independent evidence already settles it | claim stays not verified; listed under Unconfirmed in the PR body |

For discuss-pr, attach current-head observations to Step 4c and rerun `review_evidence.py`. Mark refuted claims `refuted: true`. Keeping a lead authorizes no draft, summary assertion or inline question.

## Disposition when refuted (fsd)

State the judgment, then let the user pick:

- small fix (a few lines, no new claims): repair in this run, return to
  Phase 6 for the deterministic gates and a fresh review. Never push a tree
  whose validation refuted one of its claims.
- larger fix: close the run without pushing and record the fix as a follow-up
  in `workspace/tasks/TASKS.md`, taken up after fsd ends.

discuss-pr never fixes code: refuted findings only shape the review, and
submission still goes through the manifest gate at Step 8.

## Checklist

- [ ] trigger criteria met, or a recorded reason they are not
- [ ] one ask, cost line included
- [ ] invoke validate, read its recap
- [ ] fold per the table
- [ ] `validate_decision` and `validate_outcome` recorded
