# FSD Implementation Loop

## Contents

- Engineering Excellence Bar
- Phase 3.5: Research Gate (external dependencies only)
- Phase 3.6: Implementation Preflight (all execution modes)
- Phase 4: Implement (TDD - Red → Green → Refactor)
- Phase 5: Initial Build & Test Loop (shared max 5 iterations)
- Phase 6: Simplify
- Phase 6.1: Post-Edit Deterministic Gates and Candidate Bundle

Read this file only when /nase:fsd enters Phases 3.5-6.1. It owns research, implementation preflight, implementation, build/test, simplification, final CLI checks, diff sizing, and candidate creation.

## Engineering Excellence Bar

This workspace holds a high bar for the health of the tree we push. Three signals are **non-negotiable before push** - build/lint green, the full test suite green, and zero flaky tests - and they hold *regardless of whether this effort caused the problem*. A red or flaky gate you encounter is yours to fix the moment you see it; "not caused by my change" explains the failure, it does not license leaving it broken. Pushing on top of a known-red or flaky suite erodes the suite for everyone and hides the next real regression.

This is the one sanctioned exception to `CLAUDE.md`'s "while we're at it" rejection - and it is narrow: it covers **lint errors, test failures, and test flakiness only**, never general drive-by refactors.

**Attribute, then fix - both, not either:**
- First attribute. Is this a regression my diff introduced, or pre-existing / upstream? Per `feedback_ci-unrelated-test-check-develop-first.md`, run `git log --since='48 hours ago' origin/{base_branch} -- <test-path>` and rebase onto current `{base_branch}` with `--no-update-refs` before debugging. Attribution tells you *what kind* of failure it is; it never tells you to skip the fix.
- A regression you introduced → fix inline; it is part of this change.
- Pre-existing / upstream that survives the rebase → still fix it. **Default: fix inline in this branch and call it out in the Phase 10 report.** Isolate into a separate commit/PR (or escalate to the owning team) *only* when the fix crosses a repo or owner boundary, or would materially balloon the diff past the Phase 6.1 guardrail - but never leave the gate red to keep the diff small.

**Flakiness is a defect, not noise.** A test that passes only on re-run is broken - fix the root cause (test isolation, async/timing, shared state). Do not paper over it with retries, sleeps, or a `cy.wait` on a deduped fetch (`feedback_swr-cywait-alias-flake.md`) - that deepens the flake. If the true fix is genuinely out of scope for this branch, quarantine the test explicitly (skip + a tracked follow-up), never re-run until it happens to go green.

## Phase 3.5: Research Gate (external dependencies only)

Scan `$ARGUMENTS` for library names, API references, SDK mentions, framework-specific terms, or platform behavior. Purely internal code changes with no external dependency → **skip the gate**, but still record `research_gate_findings: none`. Anything external and unfamiliar, version-sensitive, a dependency bump, a breaking change, a deprecation/EOL, or behavior in doubt → read `.claude/docs/fsd-external-deps-gate.md` and run it before code; it owns the version pin, the source ladder, and where findings go.

---

## Phase 3.6: Implementation Preflight (all execution modes)

Before coding, read the files in the `[repo-guidance]` notice (without a notice, the files that `python3 .claude/scripts/repo_guidance.py --repo {work_root}` lists) and relevant KB architecture.

**Classify task type and pick your principle ordering** per `.claude/docs/design-principles.md` (canonical framework + the 4 dynamic orderings):

| Context | Examples | Ordering |
|---------|----------|----------|
| Architecture / requirements analysis | system redesign, new service, cross-cutting concern | First Principles → YAGNI → KISS → SOLID → DRY |
| New feature / incremental development | adding an endpoint, extending a handler, new config option | YAGNI → KISS → SOLID → DRY → First Principles |
| Small function / utility | helper, formatter, parser, extension method | KISS → DRY → YAGNI → SOLID → First Principles |
| Complex business component / OOP modelling | domain entity, stateful service, multi-class hierarchy | First Principles → SOLID → YAGNI → KISS → DRY |

Store `task_type` and the full `principle_order`. Apply the **lead** principle during Green (implement only what it requires) and walk the **full order** during Refactor - see Phase 4.

**Complexity self-check:** if a senior engineer would call it overcomplicated, simplify first. Signals: single-implementor abstraction, single-value config, impossible-error handling, >3 indirection layers.

**DRY scan:** Grep overlapping utilities/helpers/patterns; reuse or extend before creating. Store `reuse_findings`.

**Pre-implementation greps:** Follow `.claude/docs/fsd-pre-impl-greps.md` when applicable to the task type. Store `pre_impl_grep_findings`; if skipped, record why.

Carry `task_type`, `principle_order`, `reuse_findings`, and `pre_impl_grep_findings` into Team, Direct, and phase-isolation prompts/state.

---

## Phase 4: Implement (TDD - Red → Green → Refactor)

Use the `task_type`, `principle_order`, `reuse_findings`, and `pre_impl_grep_findings` captured in Phase 3.6, plus `design_constraints` and `success_criteria_from_design` from Phase 1 when present - implementation must satisfy the design's constraints or stop and report the conflict, never silently diverge. Do not re-run the preflight unless the implementation scope changed.
If `design_pr_plan` exists, preserve it unless the diff-size hard gate, repo boundary, release boundary, or a reviewer-owner boundary clearly forces a split. Implementation phases are not PR boundaries by themselves.

**Comments - follow `.claude/docs/code-comment-policy.md`.** Default to none. Phase 6.4's `comment_quality` lens scores against that policy, so an unearned comment comes back as a finding.

**If execution mode = Team:**
Invoke `/team` with the task, `task_type`, and `principle_order`. **Each agent prompt MUST include:**
- Configured build/lint/typecheck/test commands; verify every configured gate, and state evidence for skipped gates.
- Final `module_inventory`; grep it before new helpers and require 3+ usages for new abstractions.
- Final `topology` (if any); edit only `affected_files` unless you stop and report back.
- Phase 3.6 `reuse_findings` and `pre_impl_grep_findings`; reuse patterns and preserve surfaced invariants.
- `design_constraints` from Phase 1 (if present); each constraint is binding - report back instead of diverging.
- `design_pr_plan` from Phase 1 (if present); implement toward the target PR count and report before expanding into extra branches/PRs.
- `kb_path_constraints` from Phase 1 (if present); the KB already recorded a constraint on these paths - honor it or report back, do not rediscover it.

If Phase 3.5 wrote `workspace/tmp/fsd-research-{branch_slug}.md`, each Team prompt must tell agents to read it before coding.

After agents finish, immediately run configured gates. Failures count as Phase 5 iteration 1.

**If execution mode = Direct - follow Red → Green → Refactor in vertical slices:**

**If tdd_mode = true (Q4=Yes) - strict TDD gates are MANDATORY, not advisory:**

| Gate | Requirement |
|------|-------------|
| **RED** | Run test after writing it. Must fail with assertion failure (not compile error). If it PASSES: STOP - report `"RED gate blocked: test '{test_name}' passed immediately. Behavior may already exist, or test doesn't exercise the right code path."` Do not proceed. |
| **GREEN** | After implementation: test must GREEN + full suite zero new failures. Full suite failures: fix before proceeding - no deferrals. |
| **Refactor** | Re-run full suite after each refactor pass. All green before Phase 5. |
| **Non-testable** | Config/docs/infra → skip RED gate. Mark `[RED skip: non-testable]` in progress notes and proceed directly to implementation. |
| **Prospective assertion** | A tripwire that is green the moment it is written - a debt cap, a count assertion, an inventory ceiling - cannot produce a RED. Mark `[RED skip: prospective assertion]`, then substitute two named mutations: neutralise the filter the count depends on, and blank one field a per-row assertion reads. Each must fail, and you record its exact failure message. Revert and confirm the file is byte-identical before proceeding. Carry both mutations and their messages into the PR body - an assertion's value is which mutation it rejects, not that it is green today. |

**Vertical-slice rule:** one test → one implementation → repeat. Never write all tests up front. See `workspace/kb/general/system-design.md` § Vertical Slices.

For each behavior, do one full Red→Green cycle before starting the next:

1. **Red** - write ONE test for the next behavior (skip for non-testable tasks like configuration, documentation, or infrastructure files):
   - Scan existing test files to understand conventions (location, naming, assertion style, mocking patterns).
   - Write one failing test for observable behavior through the public interface. For an edited guard or filter, also assert the allowed path (`.claude/docs/flip-check.md`).
   - Run the test. Confirm it fails *for the right reason* (not a compile error - the behavior genuinely doesn't exist yet).

2. **Green** - implement the minimum to pass THIS test:
   - Apply the top-ranked principle from Phase 3.6. Implement only what the current test requires.
   - Write the smallest implementation that makes this single test pass.
   - Re-run the test. It must be green; no existing tests may regress.
   - After each fix, sweep its siblings before moving on: other construction sites of the changed type, other hits on the old name or prefix (grep the whole repo, not one file, and read every hit), other loop exits that skip the new check, and try/catch scope (narrow the try, not only the catch).
   - Loop back to Red for the next behavior. Stop when all planned behaviors are covered.

3. **Refactor** - apply the lead principles from Phase 3.6 once all Red→Green cycles are done:
   - Never refactor while RED. Get to GREEN first.
   - Walk the lead principles: does the code satisfy each? If not, refactor until it does before moving on.
   - Re-run the full test suite after each refactor pass to confirm nothing broke.

---

## Phase 5: Initial Build & Test Loop (shared max 5 iterations)

Get configured build, lint, typecheck, and test commands from KB, `CLAUDE.md`, or `AGENTS.md`. Follow `.claude/docs/build-test-loop.md`; every configured gate must pass, and missing gates need documented absence. The exit condition is the **Engineering Excellence Bar** above: green build/lint/test and zero flakes, including pre-existing or upstream failures and flakes the run surfaces. Attribute with the default-branch check, then fix. The five-iteration budget is cumulative for the whole FSD run. QA rounds and Phase 6 restarts never reset it.

After all gates pass, apply the Step 2.6 test-presence soft gate against the merge-base diff. Skip it when `tdd_mode = true` because the RED gate already covers it.

If `claudeRunSkills.recipes` from preflight is non-empty and this task changes runtime behavior, prefer Claude Code `/verify` as the first behavioral smoke check after local gates. Record the exact command result as preliminary evidence. The binding real-run gate is Phase 6.1 Step 3, which runs after the last edit.

**Dependency-bump consumer fixes:** build the full solution, including `*Tests.csproj`, and run affected suites. A single-project or Release-only build is insufficient because CI may stop before compiling test consumers.

On success, proceed to Phase 6.

---

## Phase 6: Simplify

Run `/nase:simplify` on changed files. It uses `code-simplifier` when installed and self-reviews otherwise. Apply improvements before final verification. Do not skip because the change seems small; invoke the skill and let it decide.

Any edit after this point, including an autofix, formatter write, test correction, or commit-tree mismatch, invalidates the candidate bundle and all review results. Restart at Phase 6 so simplification and every final gate run against one final candidate.

---

## Phase 6.1: Post-Edit Deterministic Gates and Candidate Bundle

Run these steps in order. Any candidate write restarts Phase 6. A read-only failure uses the remaining shared build/test iteration budget, fixes the root cause, then restarts Phase 6.

### 1. CLI and formatter gates

Run the changed-file-type gates from `.claude/docs/cli-tooling.md -> Skill Integration Map` (`fsd` / `address-comments` row), probing as that document's *Running the post-edit gates* section specifies - for FSD that means reading `toolAvailability` out of `$TMPDIR/fsd-preflight.json` rather than probing again. Then run any repo-specific gate named by `gate_profile.lint_gates`.

For edited YAML, TOML, XML, HCL, or JSON, parse the exact depended-on fields rather than only linting the file. Missing optional tools are warning-only unless the task explicitly depends on their evidence.

### 2. Freeze the base and tested candidate

Capture the candidate metadata once, then extract both values used by the final bundle:

```bash
BASE=$(git -C {worktree_or_repo} merge-base origin/{base_branch} HEAD)
candidate_metadata=$(python3 .claude/scripts/verify-bundle.py \
  --repo "{worktree_or_repo}" --base "$BASE" --candidate-tree-only)
tested_candidate_tree_oid=$(printf '%s\n' "$candidate_metadata" | jq -er '.candidate_tree_oid')
changed_path_count=$(printf '%s\n' "$candidate_metadata" | jq -er '.changed_path_count')
total_lines_changed=$(printf '%s\n' "$candidate_metadata" | jq -er '.total_lines_changed')
```

This uses the same temporary-index algorithm as the final bundle and performs the redacted candidate secret preflight. An unresolved secret match stops before any reviewer payload is written.

### 3. Focused behavioral evidence

Run the smallest regression test for every changed user path or reported bug, plus the original reproduction or strict-TDD RED evidence when available. For a bug fix without captured RED evidence, record the smallest plausible mutation the regression test would reject.

**Real run (hard gate).** After the final edit, run the user path once for real. Use, in order: the `design_validation` commands when present; else the repo's verification recipe in the KB (`kb-verification-recipe.md -> Consumers`: run its Drive commands; a missing or unproven recipe is handled by its Missing recipe rule, and a skip falls through to the next option); else the repo's `/verify` recipe (`claudeRunSkills.recipes` from preflight); else the smallest real invocation of the changed behavior. Record each command, with `exit_code` 0 and a bounded summary, as a `commands` record in the Step 6 evidence JSON. `verify-bundle.py` rejects a non-zero exit code, so a failing run cannot be recorded: fix the root cause and restart Phase 6, or stop and ask the user. For a bug fix, capture the original reproduction failing before the fix when you can (strict-TDD RED evidence counts); otherwise use the mutation check above. A change that touches no runtime behavior (docs or config only) records the check that proves the edited content, not a skipped row. Run only commands that are local or read-only: a validation command that writes to a shared or production system, or deploys, deletes, or publishes, stops the run for the user instead of running.

If the path cannot be run locally (it needs credentials, a deployment, or another environment), STOP and ask the user how to proceed. Do not continue with a `not run` row. Phase 8.5 reuses this evidence instead of re-running the same commands.

Do not delete, weaken, or rewrite an assertion merely to make an existing failing test green. Adding or strengthening tests for the real contract is allowed. **Flip check (hard gate):** run `.claude/docs/flip-check.md` on every test file the change adds or modifies.

Use scoped mutation, property, or fuzz evidence only when the target repository already configures the tool and the changed risk surface clearly fits it. Never install a new tool for FSD.

### 4. Canonical gates and flake evidence

Rerun the complete build, lint, typecheck, and test command set after the last edit. Then run the repo's documented flake or repeat strategy. Record command, exit code, and a bounded normalized result in canonical JSON. All evidence must come from after the last modification.

### 5. Final diff-size guard

Use `total_lines_changed` from Step 2. It is the helper's own measurement - `base_oid` against the candidate tree, so untracked text is already counted and binary paths count zero - and it is the number the bundle reports. Do not re-derive it from `git diff --stat` plus `ls-files --others`: that pair compares the base against tracked worktree changes only, so it is a different number than the one the gate below is specified against.

| Bucket | Action |
|---|---|
| <= 100 | Proceed silently. |
| 101-250 | Report the advisory and continue. |
| 251-500 | Report the caution with `git diff --stat` and continue. |
| 501-1500 | Report strong caution, continue only for one coherent design slice, and add `large-diff` to Phase 10. |
| > 1500 | Preserve the existing explicit human gate: show the stat and ask whether to split, proceed as one PR, or show the file list. |

### 6. Freeze inventory and build the candidate bundle

Build `canonical_task_spec` from the original task plus every Phase 2/design success criterion and constraint. Derive a non-empty fixed inventory from that complete source as canonical JSON with `ref`, `id`, and exact `summary` for every requirement. Every inventory item must be checkable from the BASE tree, the CANDIDATE tree, or a command record in the evidence. A claim about content outside the BASE and CANDIDATE trees, such as "copied from commit X of another repo", is not an inventory item. Record the command that proves it (for example `git diff --no-index --stat <source> <candidate>`) in the evidence, and state the requirement as behavior the candidate shows. Write command evidence with exact keys `candidate_tree_oid` and `commands`; every command record has `command`, zero `exit_code`, and bounded `summary`. Bind it to `tested_candidate_tree_oid`.

Bind the evidence to `tested_candidate_tree_oid`. `verify-bundle.py` re-resolves the candidate tree itself and exits non-zero with `evidence candidate_tree_oid does not match the bundled candidate tree` when a test, build, formatter, or tool changed candidate content after Step 2 - so do not hand-compare the two OIDs; on that error, restart Phase 6. Keep inventory, evidence, result, state, and bundle under `workspace/tmp/`, outside the target repository.

```bash
python3 .claude/scripts/verify-bundle.py \
  --repo "{worktree_or_repo}" \
  --base "$BASE" \
  --task "$canonical_task_spec" \
  --inventory-file "{inventory_json}" \
  --evidence-file "{command_evidence_json}" \
  --max-files "$changed_path_count" \
  --reviewer-identity-output "{nase_workspace}/workspace/tmp/fsd-qa-{branch_slug}-r{qa_round}-identity.json" \
  --output "{nase_workspace}/workspace/tmp/fsd-qa-{branch_slug}-r{qa_round}.md"
```

Use `changed_path_count` from Step 2 as a safe upper bound. The helper rejects stale evidence, secret-like candidate/evidence content, silently omitted text paths, unbounded binary patches, and oversized output before writing the reviewer artifact. It writes the trusted reviewer identity JSON from the exact completed bundle bytes. Preserve that file outside the candidate bundle and proceed to Phase 6.4 with its immutable `base_oid`, `candidate_tree_oid`, `contract_inventory_sha256`, and `bundle_sha256`.

When a changed file carries a credential-shaped constant the repository already reviewed, the build stops with `possible ... secret in CANDIDATE:{path} at line N`. Do not edit the file to get past it. Write `{nase_workspace}/workspace/tmp/fsd-secret-allowlist-{branch_slug}.txt` in the format `.claude/docs/verification-bundle.md` specifies, pass it as `--secret-scan-allowlist`, and tell the user which line you acknowledged. That path is separate from the workspace allowlist `tests/check-local-sensitive-artifacts.sh` reads; the two spell paths differently. The bundle then embeds that file's diff with each acknowledged line shown as a `<redacted-line:hash>` marker and declares no gap, so the reducer can return `PROCEED`. That holds only when every credential-shaped line on both sides is acknowledged and self-contained; a private-key header, a line ending in `\`, or a quoted value left open at the line end keeps the diff out with a `credential_like_diff_omitted` gap, and the reducer returns `CONTEXT`. `.claude/docs/verification-bundle.md` → Acknowledged lines lists every condition. A deleted file does not stop the build; it avoids the `BASE` gap only when every credential-shaped line it held is acknowledged under its path and the other conditions in `.claude/docs/verification-bundle.md` → Acknowledged deletion hold.

`.claude/docs/verification-bundle.md` is the artifact contract this call produces: what each section holds, how the candidate tree and evidence are bound, which context blobs the reviewer is allowed to see, and the closure binding Phase 7 asserts against. Read it when a bundle field or a reviewer-visibility question is in doubt.

### Anti-rationalization gate (apply before deciding to skip any sub-step in Phases 5–7)

| Rationalization | Reality |
|---|---|
| "Linting / format warning is a false positive - leave it." | The CI gate doesn't read intent. Either silence it with a justified `// noqa: <code>`-style comment or fix it. |
| "Failing CI test is flaky / unrelated - I'll re-run it." | The **Engineering Excellence Bar** above already answers this: attribute, then fix either way. Re-running until green is not a fix. |
| "This comment / TODO is obvious - Phase 6 doesn't need to touch it." | `.claude/docs/code-comment-policy.md -> Existing comments` owns this: editing code under a comment makes that comment yours. |
| "Simplifier didn't find anything - diff is already clean." | Verify by reading the simplifier's output, not by inferring from silence. If the run produced no diff, log `simplify: no changes` once and proceed. Skipping the invocation is not equivalent. |
| "I'm confident the change is small enough to skip final QA." | Follow `.claude/docs/fsd-candidate-review.md`; the candidate review is mandatory and binds to the candidate tree. |

---
