# FSD Intake and Setup

## Contents

- Phase 1: Infer Context (do the homework before asking anything)
- Phase 1.5: Topology Map (before any code intent is locked in)
- Phase 2: Upfront Config - derive what the design answers, ask only the gaps
- Phase 3: Setup
- Phase 3.7: Task Decomposition (execution_mode = "Direct with Phase isolation" only)

Read this file only when /nase:fsd enters Phases 1-3.7. It owns context inference, topology, upfront options, worktree setup, and phase decomposition. Return the named state to the command entrypoint.

## Phase 1: Infer Context (do the homework before asking anything)

Research first; minimize questions. Read `workspace/context.md`, then `workspace/config.md → ## Language` for both `conversation:` (chat) and `output:` (PR/commit) languages (default English if missing).

**Effort-doc intake (design handoff):** before repo inference, scan `$ARGUMENTS` tokens for a slug matching `workspace/efforts/{slug}.md`. If found, read the effort doc and extract:
- `### Success Criteria` → store as `success_criteria_from_design`. Phase 2 drops Q0 and uses these as the done-definition.
- `### Intent` (`Why:`, `Done looks like:`, `Not wanted:`) → store as `design_intent`. It is the user's purpose and exclusions; Phase 6.4 checks the candidate against it. A run with no effort doc has no `design_intent`, which is fine: the Intent check is skipped.
- The `Validation - how to get the real number` section (lines shaped `{source} : {exact command} - expect {value}`) → store as `design_validation`. Phase 6.1 Step 3 runs these commands.
- The latest `## Grill Session → ### Constraints for implementation` block (if any) → store as `design_constraints`. These are evidence-backed decisions - carry them into Phase 4 and every subagent prompt; do not re-litigate them silently.
- `### Implementation Plan` → store as `design_impl_plan` (per-step files/tests/done + dependency graph). Seed Phase 3.7 decomposition from these steps instead of re-deriving them; the design already marked which steps are parallel vs sequential.
- `### PR Plan` → store as `design_pr_plan`. Default to the design PR plan when deciding whether to keep one PR or split; do not create extra PRs just because the implementation has multiple phases. When the plan has more than one PR, read it per `.claude/docs/pr-plan-readiness.md` and follow `.claude/docs/fsd-parallel-prs.md`: build all ready PRs together (a `yes - stacks on {PR}` row joins a later layer and opens on top of its parent's branch), with the effort-doc intake run once for the wave, repo inference and `gate_profile` run once per distinct repo, the Phase 2 prompt run once for the wave, and Phases 1.5 and 3 run per PR.
- `## Topology` (if present) → seed Phase 1.5 with it instead of rebuilding; Phase 3 finalization re-verifies the listed paths still exist in `{work_root}`.
- Frontmatter `repo:` → store as `repo_hint_from_design`; use it as the target repo unless the user explicitly named a different one.

If no slug matches, continue normally - not every fsd run comes from a design doc.

Infer target repo from explicit user text first, then `repo_hint_from_design`, then task keywords/domain/stack. Resolve the path and reuse the design’s constraints. Load only missing module constraints and the relevant verification recipe; see `.claude/docs/repo-resolution.md`. For long build notes use the compact read there. Check the selected command in its script or manifest at the task ref and keep that path and ref with the verification recipe. Then fetch latest and collect deterministic preflight context:

```bash
git -C {repo} fetch origin
python3 .claude/scripts/fsd-preflight.py --repo "{repo}" --task "$ARGUMENTS" --kb-file "{kb_file}" --json > "$TMPDIR/fsd-preflight.json"
```

Use `repo`, `moduleInventory`, `kbMentionCandidates`, `toolAvailability`, and `claudeRunSkills` from `$TMPDIR/fsd-preflight.json`. The helper output is bounded and deterministic; do not repeat the git-status/default-branch/tool-availability/run-skill probes by hand unless it failed.

**Freshness check for effort-doc work:** when a slug matched, follow `.claude/docs/open-work-freshness.md` now, using the resolved repo and the effort doc's `created:` date. Apply any `already_done` evidence through the workspace write guard, then re-read the effort doc and refresh every extracted design field. Consume `freshness_outcome` in the shared order: on `blocked`, stop and report the missing evidence; on `already_shipped`, stop before Phase 2, branch creation, or worktree creation and report the shipping evidence; on `continue`, proceed with only the repaired `still_open` scope.

**Load the PR gate profile.** Follow `.claude/docs/pr-gates-consumption.md` §1–2 to read the repo's `## Required PR Checks` KB section (with the live-fetch fallback when it is stale/empty) and the repo's own gate rules into `gate_profile`. This carries the repo's commit-format, PR-title, required-body-section, size, and local-lint rules so Phases 5.25/7/8 satisfy them before push instead of after a CI rejection. Skip only when the repo has no discoverable gates (`gate_profile = generic`).

**If repo cannot be inferred with confidence**, use AskUserQuestion immediately:
```
question: "Which repo should I work in? (I couldn't determine it from the task description)"
header: "Target Repo"
options: one option per repo in context.md, plus "Other - I'll type the path"
```
After the answer, resume Phase 1 for that repo (path, KB, `fsd-preflight`), then proceed to Phase 1.5.

## Phase 1.5: Topology Map (before any code intent is locked in)

For non-trivial tasks, write the affected surface before code intent locks in.

**Skip topology silently when:**
- Single-file edit < 50 LoC delta - skip.
- Docs / comments / README only - skip.
- The repo is unfamiliar but the task is mechanical (rename, bump version, regenerate fixture) - skip.

Otherwise set `topology = needs-work-root`; Phase 3 builds it inside `{work_root}` only.

```
topology:
  affected_files:        # files you expect to touch (grep / Glob first; prefix `?` if uncertain)
    - {path:line range}
  entry_points:          # public functions / handlers / CLI commands the task starts from
    - {symbol @ path:line}
  call_or_dep_relations: # who calls whom in 1-2 hops (use `git grep -nE`/Glob)
    - {caller} → {callee}
  invariants_to_preserve:
    - {invariant - observable behavior, persistence shape, ordering, perf budget, etc.}
  open_questions:        # things the map could not resolve (ask before Phase 4 if material)
    - {question}
```

If topology exists, Phase 4 edits only `affected_files`; add files by re-entering Phase 3 finalization. If skipped, rely on Phase 4 greps.

**Early size signal:** if `affected_files` already exceeds ~15 files, say so now and name the natural split seams - cheaper to scope down before code intent locks in than at the Phase 6.1 final diff measurement.

## Phase 2: Upfront Config - derive what the design answers, ask only the gaps

Five config decisions exist. It is not five questions: a design handoff usually settles some of them in writing, and asking a question whose answer is already in the doc the user just approved is the noise this phase removes.

**Derive first, ask the rest.** When `success_criteria_from_design` exists, score each decision against its evidence rule below. Derived means the doc *states* it; a plausible reading of the prose is not a derivation. Anything without evidence is asked.

| Decision | Derive it when | Derived value |
|---|---|---|
| Q0 done-definition | `### Success Criteria` exists | those criteria |
| Q1 execution mode | `### Implementation Plan` states the dependency graph | 1-2 steps → `Direct`. ≥3 steps, any branch marked parallel → `Team`. ≥3 steps, all sequential → `Direct with Phase isolation` |
| Q2 worktree | Frontmatter has an explicit `worktree: yes` / `worktree: no` | that value |
| Q3 draft PR and consent | Never derive `Yes`. A PR plan can say a PR is wanted, but only the user can pre-authorize creating it. Derive `No` only when the plan says "no PR" / "local only" | `No` |
| Q4 strict TDD | The plan states test-first / RED→GREEN per step, or says tests are follow-up | that value |

State each derived value in one line with its source, so the user can correct it without being re-asked the whole set:

```
Derived from workspace/efforts/{slug}.md: done-definition = Success Criteria;
execution mode = Direct with Phase isolation (4 sequential steps).
```

**Then ask the gaps** in one `AskUserQuestion` `questions` array. Four entries is the harness maximum, so: with any derivation the gaps fit in one call; with none derived, ask Q0-Q3 in the first call and Q4 in a second call immediately after - never a fifth entry in one array.

Store answers: `success_criteria` = derived criteria or Q0 answer, `execution_mode` = derived or Q1 answer, `worktree` = (Q2 = "Yes - worktree"), `open_pr` = (Q3 = "Yes - draft PR, create without asking"), `pr_preauthorized` = `open_pr` (Q3 offers no ask-before-creating option), `tdd_mode` = (Q4 = "Yes"). After the answers, freeze `canonical_task_spec` from the original task text, every `success_criteria` item, `design_intent` when present, and all `design_constraints`. Preserve their exact meaning through Phase 6.4; the final inventory and the candidate review's spec conformance audit against this complete source.

**Options for the entries you do ask:**

```
questions:
  - question: "How will we know this is done?"
    header: "Done When"
    multiSelect: false
    options:
      - label: "Tests pass"        , description: "All new + existing tests green (default for code changes)"
      - label: "Manual verify"     , description: "I'll check it myself after you push"
      - label: "Spec the criteria" , description: "I'll describe exactly what done looks like"
  - question: "How should I implement this task?"
    header: "Execution Mode"
    multiSelect: false
    options:
      - label: "Direct"                      , description: "I implement it myself (fast, good for focused tasks)"
      - label: "Team"                        , description: "Spawn coordinated agents in parallel (better for complex multi-area work)"
      - label: "Direct with Phase isolation" , description: "I orchestrate sequential subagents, one per code layer - prevents context rot on large features"
  - question: "Create an isolated git worktree for this task?"
    header: "Isolation"
    multiSelect: false
    options:
      - label: "Yes - worktree" , description: "Recommended: keeps the main branch clean while I work"
      - label: "No"             , description: "Work directly in the repo checkout"
  - question: "Open a draft PR on GitHub when done?"
    header: "Pull Request"
    multiSelect: false
    options:
      - label: "Yes - draft PR, create without asking" , description: "Push the branch and open a draft PR when the work is verified, with no second question at the end. This also covers the one edit that appends the Verification section to that PR. Marking it ready follows your autonomy level and happens only when every ready condition holds. Labels and reviewers still ask. The PR title and body are shown in the final report."
      - label: "No"             , description: "Just commit and push the branch"
  - question: "Enforce strict TDD? (RED→GREEN→Refactor hard gates per slice)"
    header: "Strict TDD"
    multiSelect: false
    options:
      - label: "No"  , description: "Advisory Red→Green→Refactor - current default behavior"
      - label: "Yes" , description: "Hard gates: test must FAIL before any implementation; PASS = stop and report"
```

**Post-answer handling:**
- If Q0 = "Spec the criteria": after the batched call returns, do a single follow-up `AskUserQuestion` with a free-text prompt to collect the criteria. Store as `success_criteria`.
- If Q1 = "Team": ignore the Q4 (Strict TDD) answer - TDD gating is per-direct-mode only.
- Q3 is the only question about creating the PR and appending its Verification section. When `pr_preauthorized = true`, Phases 8 and 8.5 never ask it again. Phase 8.6 is separate: at `guided` autonomy it asks before marking ready.
- Proceed to Phase 3 immediately; do not pause for more input.

---

## Phase 3: Setup

Print: `FSD options captured - starting implementation.`

Generate `{branch_name}` before the worktree decision: lowercase kebab-case, `feat/` or `fix/` prefix, max 50 chars, strip filler words. Build it from what the change does, never from the effort slug or a plan-internal label such as a design PR id (`pr75`), `phase-2` or `REQ-003`; a reviewer reads the branch name without the plan that defines them. If `git show-ref refs/heads/{branch_name} refs/remotes/origin/{branch_name}` finds it, append `-v2`, `-v3`, etc. until free.

Set `{base_branch}`, the branch this PR targets and branches from. It is `{default_branch}` for every run except a stacked PR (`.claude/docs/fsd-parallel-prs.md → Stacked PRs`), where it is the parent PR's `branch_name`. That covers a PR named alone whose parent is already open: take `headRefName` and `headRefOid` from the `gh pr list` read in Pick the wave. For a stacked PR, run `git -C {repo} fetch origin {base_branch}` first and confirm `git -C {repo} rev-parse origin/{base_branch}` equals the parent's `head_sha` (the agent's returned value, or `headRefOid`). A mismatch means the parent moved, so stop and report it.

Derive `{branch_slug}` only for local artifact paths: replace `/` and other characters outside `[A-Za-z0-9._-]` with `-`, trim leading/trailing `-`, and fall back to `branch` if empty. Never use `{branch_slug}` for git refs.

**If worktree = Yes:**
1. Follow the worktree pattern in `.claude/docs/worktree-pattern.md`. Suffix: `fsd`. Ref: `origin/{base_branch}`. Use the branch name generated above.
2. All subsequent git and file operations use absolute paths to `{worktree_path}`. Do NOT use `EnterWorktree` - it creates its own worktree and won't adopt this one.

**If worktree = No:**
- Confirm repo is on the default branch with a clean working tree. If not: stop and tell the user to clean up first (do not force-checkout or stash without asking).
- Create a new branch: `git -C {repo} checkout -b {branch_name} origin/{base_branch}`

Set `{work_root}` = `{worktree_path}` if worktree = Yes, else `{repo}`.

**Finalize `module_inventory`:** keep `moduleInventory` from `$TMPDIR/fsd-preflight.json`; grep inside `{work_root}` only if the helper found too little for this task. Carry into subagent prompts.

**Finalize topology (if `topology = needs-work-root`):** grep/glob inside `{work_root}` only, ≤25 lines. If this came from `/nase:design`, stage and append it to `workspace/efforts/{slug}.md` under `## Topology` using the workspace write guard; otherwise keep it in conversation context for Phase 4.

**KB mentions preflight:** start with `kbMentionCandidates` from `$TMPDIR/fsd-preflight.json`. Once touched paths are known from topology, run `bash .claude/scripts/kb-search.sh mentions:<path> --max-entry-lines 8` only for the expected touched source/config paths (cap at 10; skip generated files unless they are the primary edit target). Store hits as `kb_path_constraints`; if no hits, write `none found`. Carry this into Phase 4 prompts and the implementation constraints.

**Lessons preflight:** run `python3 .claude/scripts/lessons-lookup.py --skill fsd --repo {repo_name}` once, with one `--path <p>` per expected touched path (same cap and skips as above) and a `--term <t>` for each tool or framework the task names. Append the printed entries to `kb_path_constraints` under an `advisory lessons:` label, or write `advisory lessons: none found`. Past notes steer where you look, and they never count as a verified constraint until you check them against the repo.

---

## Phase 3.7: Task Decomposition (execution_mode = "Direct with Phase isolation" only)

**Skip entirely** if execution_mode ≠ "Direct with Phase isolation". Jump to Phase 4.

Follow `.claude/docs/fsd-phase-decomposition.md`, passing Phase 3.5 research and Phase 3.6 preflight into the state file and every subagent prompt.

If phase isolation falls back to Direct mode, continue to Phase 4 as Direct. If phase isolation completes successfully, proceed directly to Phase 5; the subagents already implemented the changes, so do not run Phase 4 again.
---
