---
name: nase:fsd
description: "Implement and verify a feature or fix through a PR, marked ready once every gate passes. Use for fsd, just do it, run autonomously, or fire and forget."
argument-hint: "<task description or effort doc>"
category: Design & implementation
---

Confirm execution options upfront, then continue through implementation until done or blocked.

**Input:** $ARGUMENTS - the task description or implementation plan

Load shared docs when needed, before the gate each owns:

- `.claude/docs/repo-task-flow.md` (repo, branch, build, push): Phase 1.
- `.claude/docs/workspace-write-guard.md` (effort, topology, KB writes): before the first, Phase 3.7 or 8b.
- `.claude/docs/external-mutation-policy.md` (external writes): before the first, by Phase 7.

**Language:** Use `conversation:` for chat and `output:` for commits, PRs, and GitHub text.

## Standing invariants

- Before push, build/lint, the full test suite, and flake checks must be green. Attribute failures, then fix them. Full rule: `.claude/docs/fsd-implementation-loop.md -> Engineering Excellence Bar`.
- Never commit to `main`, `master`, `develop`, or `release/*`; use a feature branch.
- A PR is optional and opens as draft. The intake asks once (Q3). A pre-authorized run (`pr_preauthorized`) creates it and appends its Verification section without asking again. Only Phase 8.6 marks it ready, when every ready condition holds. Label and reviewer keep their own approval gates.
- Follow the design PR plan unless a repo, rollout, churn, owner, or size boundary forces a split. A PR that only builds on another plan PR is not blocked by it: it opens stacked on the parent's branch, and several ready PRs run as one wave in layers: `.claude/docs/fsd-parallel-prs.md`.
- For touched source/config paths, preserve the KB lookup shape `mentions:<path>`.
- Continue after upfront configuration unless blocked at a named checkpoint (Phase 6.1 Step 3; Phase 6.5 when its ask fires).

## Phase map and state contract

Phase exits append a progress line to `workspace/tasks/TASKS.md` (contract: `.claude/docs/task-progress-file.md`).

Every name a phase populates stays live for later phases; the owning document defines each, and this table says who produces it.

| Phase | Owner and load point | State it must return |
|---|---|---|
| 0 | This entrypoint: validate input. | - |
| 1-3 and 3.7 | Read `.claude/docs/fsd-intake-and-setup.md` when entering Phase 1. | `success_criteria`, `success_criteria_from_design`, `design_intent`, `design_validation`, `design_constraints`, `canonical_task_spec`, `design_impl_plan`, `design_pr_plan`, `repo_hint_from_design`, `execution_mode`, `worktree`, `open_pr`, `pr_preauthorized`, `tdd_mode`, `topology`, `gate_profile`, `module_inventory`, `base_branch`, `branch_name`, `branch_slug`, `work_root`, `kb_path_constraints` |
| 3.5-6.1 | Read `.claude/docs/fsd-implementation-loop.md` when entering Phase 3.5. | `research_gate_findings`, `task_type`, `principle_order`, `reuse_findings`, `pre_impl_grep_findings`, `tested_candidate_tree_oid`, `candidate_tree_oid`, `changed_path_count`, `total_lines_changed`, `bundle_sha256` |
| 6.4 | Read `.claude/docs/fsd-candidate-review.md` at Phase 6.4 and follow the named sections. | `qa_round`, `review_action`, `review_outcome`, `reviewed_candidate_tree_oid`, `disclose_unreviewed_repair`, `approved_candidate_tree_oid` |
| 6.5 | Read `.claude/docs/validate-integration.md` at Phase 6.5. | `validate_decision`, `validate_outcome` |
| 7 | This entrypoint plus `commit-push-pattern.md`. | - |
| 8-8.6 | Read `.claude/docs/fsd-pr-delivery.md` at Phase 8; skip all when `open_pr = false`. | `pr_url`, `verification_in_body`, `ready_state` |
| 8c | `fsd-pr-delivery.md -> Phase 8c`, read on **every** run. | - |
| 8b | `effort-lifecycle.md -> Per-Skill Edits`. | - |
| 9-10 | This entrypoint owns Phase 9 worktree quarantine; `.claude/docs/fsd-closeout.md` owns Phase 10 closeout, closure ledger, report, logging, and error handling. Phase 8.6 already read it when it ran. | `worktree_report` |

Suggested effort: interview (2) and first pass (3.5-6.1) `low`; candidate review (6.4), reducer, verification (8.5) `high`. The model and effort the user picks for the run governs over this suggestion.

## Phase 0: Input Guard

If `$ARGUMENTS` is empty, output `Usage: /nase:fsd <task description or plan>` and stop.

## Phases 1-3.7: Intake and setup

Read `.claude/docs/fsd-intake-and-setup.md` once and execute its phases in order: effort-doc intake, repo inference, topology, the batched options prompt, branch/worktree setup, and phase-isolation decomposition.

Before Phase 3.5, confirm the applicable state above is populated; if phase isolation completes implementation, skip Phase 4 per that document.

## Phases 3.5-6.4: Implementation and final QA

At Phase 3.5, read `.claude/docs/fsd-implementation-loop.md` once. Execute its research, preflight, Direct/Team/TDD implementation, initial build/test loop, simplification, post-edit deterministic gates, final size guard, and candidate bundle rules in order.

At Phase 6.4, read `.claude/docs/fsd-candidate-review.md`. It owns the single fresh independent review (code quality and spec conformance), the operator preflight, the deterministic reducer, and the retry budget. Only reducer-approved human blockers and `blocked-evidence` interrupt the user. A reviewer that cannot return a usable result sets `review_outcome = not-run` and stops the run with an error before Phase 7 - see that document's *When the review did not run* section.

## Phase 6.5: Runtime validation gate

Follow `.claude/docs/validate-integration.md`: decide whether any claim needs runtime proof, ask once, run `/nase:validate {work_root}` against `approved_candidate_tree_oid`, take its disposition on a refuted claim.

## Phase 7: Commit & Push

Follow `.claude/docs/commit-push-pattern.md`. Deviation: first push uses `push -u origin {branch_name}` to set upstream tracking.

Step 4 conforms the commit subject per `.claude/docs/fsd-commit-message-conformance.md`.

Both assertions bind `approved_candidate_tree_oid`; the review gate never skips, so `not-run` never reaches Phase 7.

Substitute the literal 40-character OID into both commands: shell variables do not survive between Bash calls, so the variable form would compare against an empty string and the gate would fail or pass for the wrong reason. `{work_root}` is the Phase 1-3.7 state name for the checkout being committed.

After its explicit-file staging step and before commit, assert the real index matches the reviewed tree:

```bash
test "$(git -C {work_root} write-tree)" = "{approved_candidate_tree_oid}"
```

After the initial commit and again after `/nase:improve-commit-message`, assert:

```bash
test "$(git -C {work_root} rev-parse 'HEAD^{tree}')" = "{approved_candidate_tree_oid}"
```

Any mismatch invalidates `review_action` and the bound tree. Do not push. Restart at Phase 6 and repeat the deterministic gates plus a fresh review.

---

## Phases 8-8.6: Pull request, verification, ready gate (if PR = Yes)

Follow `.claude/docs/fsd-pr-delivery.md`: Phase 8 creates the draft PR, Phase 8.5 runs the verification matrix and updates the PR body, Phase 8.6 marks ready only when every ready condition holds.

---

## Phase 8b: Effort Doc Update

Follow `.claude/docs/effort-lifecycle.md -> Per-Skill Edits`. If $ARGUMENTS contains a slug that matches `workspace/efforts/{slug}.md`, stage the lifecycle/status edit with the workspace write guard. No inferable slug skips silently.

## Phase 8c: KB Update

Follow `.claude/docs/fsd-pr-delivery.md → Phase 8c`. Persist research and
implementation discoveries before cleanup. Keep any team-mode research artifact
with a retained worktree; delete it at the start of Phase 10 when no worktree
was created.

This phase runs on **every** FSD run, including `open_pr = false`; on a no-PR run, read only that document's Phase 8c section.

## Phase 9: Worktree Quarantine (if worktree = Yes)

Follow `.claude/docs/worktree-pattern.md -> Cleanup` with remote `origin`, remote
ref `refs/heads/{branch_name}`, and the full OID from
`git -C {worktree_path} rev-parse HEAD`.

`worktree-cleanup.py` has no success-and-removed exit: only `3` (retained) and
`2` (invalid). This phase quarantines and reports; it never removes a worktree.

Consume the return code per that document's *Return codes* section. FSD adds only
this: keep both artifacts on either code, and on `2` stop before Phase 10.

Set `worktree_report` for Phase 10 from the actual outcome:

- no worktree flow: `n/a`
- return `3`: `retained at {exact returned worktree path}`
- return `2`: `n/a (stopped at invalid)` - set it before stopping, so the terminal error
  handler reports a value rather than a missing one

---

## Phase 10: Report and Error Handling

Follow `.claude/docs/fsd-closeout.md -> Phase 10`. It owns no-worktree
artifact cleanup, the closure ledger, final report, daily log, optional journal,
and terminal error handling.
