---
name: nase:design
description: "Research and write an implementation design without coding. Use for design, brainstorm, plan feature, kickoff, grill a plan, or review a design."
argument-hint: "<feature/request> [--auto|--interactive|--grill|--review]"
category: Design & implementation
---

Turn a request into a concrete, tracked, junior-implementable design. This command never edits product code.

Follow `.claude/docs/workspace-write-guard.md` and `.claude/docs/effort-lifecycle.md`. Use `python3 .claude/scripts/workspace-write-guard.py stage` for effort writes; auto mode may skip the prompt, never staging, preview, or drift checks. Read `.claude/docs/effort-lifecycle.md` only when this run creates an effort doc or writes its frontmatter `status:`, `## Lifecycle` rows, or `## TL;DR`; grill loads it only to repair `## TL;DR` in its hygiene pass, and review loads it for its Step 1b and Step 4 write-backs. Every mode except interactive Step 8 declares external mutation out of scope, so `.claude/docs/external-mutation-policy.md` loads at that step, not here.

## Core contract

1. Use `conversation:` for chat and `output:` for the effort doc.
2. Apply `.claude/docs/design-principles.md`. Choose the simplest high-quality long-term shape. Development cost informs the ETA when one is requested, never design selection.
3. Default to one PR. Split into multiple PRs only when a repo, compatibility/rollout, mechanical-noise, 1500-changed-line (the `git diff --stat` total for the PR), or distinct-owner boundary makes one PR harder to review safely.
4. Record `Target PR count`, `Reviewability`, and `Validation - how to get the real number`. Write the `### PR Plan` as the table in `.claude/docs/pr-plan-readiness.md`: each PR row with `Scope`, `Depends on`, `External blockers`, `Touches`, and a derived `fsd-ready` flag. `/nase:fsd` builds every ready PR (`yes` or `yes - stacks on {PR}`) in layers: independent PRs in parallel, and a PR that only builds on a same-repo parent opens stacked on the parent's branch without waiting for its merge. A flag that is wrong either holds back work that could start or starts work that cannot finish.
5. Ask only questions that code, KB, docs, history, telemetry, or official sources cannot answer. Batch genuine human decisions.
6. When the request does not say why the user wants it, ask why before proposing approaches in interactive mode. A linked Jira ticket, effort doc, or spec often states it, so read those first. Ask open-ended, with no example reasons. `--auto` queues it for the Step 4.5 batch instead, where the recommended option states the reason the design inferred from evidence. Write every intent question in short sentences, one idea each.
7. Write an `### Intent` section immediately before `### Success Criteria`, with three bullets: `Why:` (the reason for the work), `Done looks like:` (the observable end state), and `Not wanted:` (what is explicitly out). The design stays inside it. `/nase:fsd` and `/nase:address-comments` read it as `design_intent`. In interactive mode show the Intent at the approach-choice checkpoint; in `--auto` mode the inferred Intent goes into the Step 4.5 batch for confirmation. `fsd` treats `Not wanted:` as binding, so it never goes unconfirmed.
8. The ETA is optional. A new design asks once, before any research, whether to include it, per `.claude/docs/eta-estimation.md → Asking`. `--grill` and `--review` never ask.
9. Open the effort doc with `## TL;DR` (`Now:`, `Blocker:`, `Next:`), then `## Lifecycle`, per `.claude/docs/effort-lifecycle.md → Lifecycle Block`.

## Mode routing

Strip the first matching flag and route in this order:

- `--grill`: read `.claude/docs/design-grill-mode.md`.
- `--review`, or an argument that exactly names an active `workspace/efforts/{arg}.md` (not `done/`, not `archive/`): read `.claude/docs/design-review-mode.md`. A partial or fuzzy name is a new request, not a slug.
- `--interactive`: follow the workflow below with one approach-choice checkpoint.
- `--auto`, or no flag: read `.claude/docs/design-auto-mode.md`.

Suggested effort: `--interactive`/`--auto` `low`; `--grill`/`--review`/verifier `high`. The model and effort the user picks for the run governs over this suggestion.

If `$ARGUMENTS` is empty, ask for the request. Resolve repo and KB context before asking any design question, apart from the ETA opt-in, which comes first.

## Interactive workflow

Read `.claude/docs/design-research.md` for external research, plan gates, and implementation readiness. Read `.claude/docs/eta-estimation.md` only when the user asked for the ETA.

For non-trivial work, run read-only `nase-context-kb-researcher`, `nase-repo-state-scanner`, and `nase-workspace-state-scanner` in parallel. They hold `Read, Grep, Glob` and deliberately no `Bash`, so any CLI-derived fact this step needs - git history, commit lists, `gh` output - is run by the main thread and passed into the agent's prompt. The main thread owns design synthesis and workspace writes. Reconcile conflicting evidence before presenting options.

1. Resolve the repo with `.claude/docs/repo-resolution.md`. Load relevant KB, repo `CLAUDE.md`/README/docs, code paths, callers, tests, history, active efforts, and primary external sources.
2. Prove applicable reproduction, root cause, scale/usage, coverage, rollout, and observability assumptions. Mark missing evidence as a gap that cannot support another claim.
3. Map entry points, changed functions/types, downstream callers, tests, and operational surfaces. Do not invent paths.
4. Present 2-3 materially distinct options together with principle alignment, operational tradeoffs, KB/source citations, PR shape, and a recommendation. At least one option fixes the root cause at the system level. Quick fixes keep the compact format (one line per option), but an option that treats a symptom is labelled as such and defaults to rejected. Model routing: default to `verifier` (sonnet) for scoring and `worker` (sonnet) for traces; route to `architect` (opus) only when the decision is a cross-repo or security-shaped architecture call with no local precedent a verifier pass cannot cover (see `.claude/roles.yaml` → `architect` use_when). "This feels important" is not a trigger.
5. Produce the design with: TL;DR and Lifecycle first; context; goals/non-goals (each non-goal with its reason); scope; fog under `### Not yet specified` when any; exact files/interfaces/data contracts; intent (why, done looks like, not wanted); success criteria; runnable validation; risks; ordered implementation steps with tests/done conditions; ETA (or `Not requested.`); PR plan; open questions.
6. Self-review up to three times against the quality criteria and the Approval bar below, scoring each round with a **verifier** subagent (`Agent(model="sonnet", effort="high")` with the `verifier` `prompt_prefix`, started with a fresh context window, the role `.claude/roles.yaml` assigns to draft scoring) so the pass is read-only and independent. Give it only the draft, the criteria, and the cited references, never the authoring reasoning, as `.claude/docs/design-auto-mode.md → 4a` specifies. Research fixable gaps before asking the user. After APPROVED, run the naive-reader check in `.claude/docs/design-comprehension-reader.md`, including its re-score after a fix, and ask the user only about a gap you cannot decide.
7. Stage the complete effort doc, show the diff, and apply with recorded mtime/hash/staged hash. Run `citation-validator.py` and `validate_effort.py` against the staged content first, as `.claude/docs/design-auto-mode.md → 5a` specifies. Follow `.claude/docs/effort-lifecycle.md -> Lifecycle Block` for frontmatter and initial state.
8. Optional Jira creation: read `.claude/docs/external-mutation-policy.md`, then use a fresh payload-bound token and a concrete approval immediately before the write. Skip this step, and that read, when no Jira issue is being created.
9. Stop after saving. Chat returns the file path and a short decision summary.
10. Append one line to `workspace/logs/{YYYY-MM-DD}.md` per `.claude/docs/daily-log-format.md` with tag `design`. The three mode documents each own their own log entry; this is the one for the interactive mode.

## Quality criteria

- Specificity: measurable values replace vague adjectives.
- Testability: success criteria are observable and have runnable checks. A count or match criterion records its baseline: the value the same check returns at the current HEAD, so a gate that already holds is caught before implementation starts.
- Grounding: load-bearing claims cite paths, commands, telemetry, or primary sources.
- Scope: goals and non-goals define clear boundaries, and each non-goal says why it is out. An in-scope decision that cannot be stated precisely yet sits under `### Not yet specified`, not in open questions (`.claude/docs/design-research.md → C1b`).
- Root cause: bug designs include reproduction evidence and fix the originating cause.
- Intent: the `### Intent` section is written (why, done looks like, not wanted) and the design stays within it.
- System-level fix: the chosen option fixes the cause, not the symptom, per `.claude/docs/design-principles.md` → Solution selection.
- Risk: failure, migration, rollout, security, observability, and recovery paths are addressed where applicable.
- Elegance: few moving parts, clear ownership, existing patterns, no speculative layer. A new module passes the deletion test and a new seam has two adapters, per `.claude/docs/design-principles.md → Module shape`.
- Reviewability: one PR by default; justified splits include order and independent value.
- PR readiness: every PR has `Depends on`, `External blockers`, `Touches`, and `fsd-ready`, each `none` backed by evidence; a code-only dependency on a same-repo PR is `yes - stacks on {PR}`, not a wait for the merge; no two ready PRs that are not stacked on each other share a path in the same repo unless the overlap is marked safe.
- Readiness: a junior can implement without making another design decision.
- ETA: when requested, derived from the implementation steps with an honest confidence range. `Not requested.` scores `N/A`.
- TL;DR: `## TL;DR` is the first section, `## Lifecycle` follows it, and `Now:`, `Blocker:`, `Next:` agree with the frontmatter `status:` and the Lifecycle rows.

## Approval bar

Score each criterion `PASS`, `WEAK`, or `FAIL`, plus `N/A` where `.claude/docs/design-review-mode.md` Step 3 allows it. A design is APPROVED when it has no `FAIL`, no unresolved staleness or freshness blocker, and no blocking `WEAK`. The number of `WEAK` rows does not decide the verdict.

A `WEAK` is blocking only when one of these holds.
- It conflicts with `Intent` or `Not wanted`.
- An implementer would have to make a decision that is hard to reverse, touches security, or writes to an external system, and the design gives no rule for it.
- The missing information would send the implementation in the wrong direction.

Items under `### Not yet specified` are fog, not gaps, so they are neither `WEAK` nor blocking. The exception is a step, PR row, or success criterion that depends on one. Then it is not fog and scores as a gap under Scope or Readiness.

Every other `WEAK` is non-blocking. Record it under `### Implementation notes` in the effort doc (placed after `### Resolved Decisions`, or at the end of `## Open Questions` when there is no such table) with the gap and the safe default, and do not loop on it. The scorer labels each `WEAK` blocking or non-blocking and names which of the three rules applies, and the author never downgrades that label.
## Lifecycle

This command creates or updates the effort design. `/nase:fsd`, `/nase:prep-merge`, and `/nase:wrap-up` own later lifecycle edits through `.claude/docs/effort-lifecycle.md`.

Scale depth to the task: a quick fix gets a compact design with a one-line Intent; an initiative gets full decomposition. The durable artifact is the effort doc, not the chat transcript.
