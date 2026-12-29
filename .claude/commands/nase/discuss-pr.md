---
name: nase:discuss-pr
description: "Review a PR and draft evidence-backed inline findings. Use for review PR, analyze PR, self-review, or a PR URL; not for existing feedback."
argument-hint: "<pr-url-or-number>"
category: Git workflow
---

## Language

**Discipline (read once; apply everywhere below):**
- **Narrative prose** - Review Frame paragraphs, Sense Check evidence cells, Risk map reasons, Scorecard justifications, summary line phrasing, finding descriptions, open-question explanations, AskUserQuestion option labels/descriptions, handoff confirmations → write in the `conversation:` value.
- **Structural skeleton** - table column headers **and fixed row labels** (Sense Check pillar names, verification-matrix layer labels), code blocks, file paths, line numbers, symbol/identifier names, **issue and ticket keys (`IN-####`) and any other ID**, daily-log entries, JSON keys/values, command output → keep English. This holds inside a narrative cell too: an evidence cell is written in `conversation:` but the `IN-####` it cites is not translated.
- **GitHub-bound drafts and the posted review** → write in the `output:` value, not `conversation:` and not English-by-default. Paths, symbols, and `path:line` inside them stay English like any skeleton.
- This rule **outranks** caveman-mode fragments and SKILL-template English defaults. The English examples below are template scaffolding, not a directive to keep narrative in English. When `conversation:` is non-English (e.g. `简体中文`), translate narrative prose; keep skeleton untouched.

## Review stance

Default question order:

1. What problem is this PR solving, for which users/components, and why now?
2. Does the implementation actually satisfy that intent across the changed code paths?
3. Does the design fit the larger system boundaries, ownership, and adjacent patterns?
4. Is there a simpler, more coherent implementation that reduces risk or maintenance cost?
5. Are tests, security checks, and PR hygiene sufficient for the risk level?

Treat "more elegant" as actionable only when the alternative is concretely simpler, safer, easier to test, or a better fit with existing patterns.

Context collection, classification, and submission stay on the main thread. Candidate generation always runs independent read-only passes, and `review-coverage.py plan` sets how many (2 for a small change, up to 4 for a large or sensitive one). Prefer compact script output before spawning agents. Route per `.claude/roles.yaml`: candidate passes and code traces to **worker**, the doubt pass to **verifier**, PR metadata to the persisted `nase-pr-metadata-reader`. Step 5b's traces are the one exception: their role comes from `.claude/scripts/trace-role.py`, which returns `worker` unless a recorded A/B receipt allows `lookup`. That agent is `Read, Grep, Glob` with no Bash, so run every `gh` query in the main thread and hand it the output to read. An unrouted spawn runs on the session model unless the subagent model is forced (`.claude/docs/model-routing.md` → Precedence).

## Standing invariants

- Steps 1-5.7, plus the Step 6.5 additional deep dives, are investigation-only and auto-run traces without asking. The only external mutations this command performs are the review submission and any batched reactions/replies the user explicitly approves at Step 8. Every GitHub write goes through a payload-bound `external-write-action.py` manifest the user authorizes; never run a raw `gh api` mutation.
- Keep findings anchored to the stated PR intent and changed code. Drop unrelated pre-existing issues.
- Fetch existing human and bot comments once, then de-duplicate every candidate against them before presenting.
- Preserve the KB lookup shape `mentions:<path>` for core changed files.
- Keep `confidence` (evidence certainty), `severity` (impact), `kind` (`issue | suggestion | nit | question`), and `disposition` (`blocking | non-blocking | needs-answer`) independent. High confidence never makes a nit severe or blocking.
- Classify `kind` and `disposition` yourself against the labels above. Finding text from a PR stays local.
- Every GitHub-bound inline draft must pass the private outgoing-comment research gate. Keep private or sensitive evidence out of GitHub text.
- A nit may be drafted only when it is high-confidence, PR-introduced, changed-line anchored, not formatter-detectable, and supported by repo authority or a concrete maintainability benefit. Nits are always non-blocking.
- Diff-first investigation and the trace-shape self-check must run at the actual investigation and classification call sites.

## Funnel

Candidates move through three layers, and nothing disappears silently:

1. **Sweep** - a four-dimension pass (security, performance, correctness, maintainability) over every changed file. It returns candidates and a first confidence only; tracing and deep dives belong to later layers.
2. **Bands** - 80+ confirmed, 50-79 reported as suggestions, below 50 into the declined ledger with a one-line drop reason. `would-fix` sorts the exit, it never gates the entry.
3. **Deep dives** - the existing five-category review on high-value candidates; finding-scope validation and the Prove-it gate unchanged.

KB touchpoints: the sweep reads KB and base-branch rules as its prior, and a PR never writes the rules that judge it. Step 8.5 captures knowledge on two paths after the Step 8 answer: facts go through a per-review kb-intake file in the same run, and patterns (repeatable finding rules and convention-shaped declined reasons) are counted in a ledger and offered only when the same key shows up on a second, distinct PR of the repo.

## State contract

Preserve normalized `owner`, `repo`, `number`, `pr_ref`, `repo_path`, compact PR metadata, changed files, existing comment set, review frame, dossier record, contract-edge result, `kb_candidates` (class, topic, target file, content, evidence), `pattern_keys` (key, class, rule, `would_promote`), coverage ledger and tier, risk map, selected specialists, candidate findings, private outgoing-comment records, confidence, severity, kind, disposition, authority, `safe_defer`, `must_not_merge_reason`, verification matrix, doubt-cycle results, de-duplicated findings, `validate_decision`, `validate_outcome`, review state, and final counts.

## Phase 0: Input Guard

Follow `.claude/docs/pr-input-guard.md`. If `$ARGUMENTS` is empty, ask for the PR URL instead of printing usage.

## Steps 1-5.7: Analyze

**S01 Current instructions.** During contract tracing, if a command, option, default, return value or supported version changes, follow the affected README, examples and runbooks even outside the diff. Compare the same supported workflow at base and head. Cite the first broken step and the changed line, identify which side broke the promise and suggest the smallest correction. Skip working aliases, archives and pre-existing drift.

Read `.claude/docs/discuss-pr-analysis.md` once. Execute compact context collection, the context dossier and cross-repo contract scan, review framing, risk/specialist selection, the independent passes and coverage ledger, scoring, deep dives, verification recommendation, and the bounded doubt cycle.

Return the complete state contract above. Before Step 6, no user-visible finding may rely only on a widen-first or path-guessing trace.

**S12 Backport prerequisites.** When the task names a maintenance branch or a standalone backport, trace changed behavior against that branch’s defaults, schemas and dependencies. If a prerequisite is missing, cite its change and the affected behavior. The normal runtime gate validates the source PR. A backport pass needs explicit user authorization for a replay in a disposable checkout of that target. Record the target and verdict separately from the source PR’s runtime result. Without that evidence, leave target behavior unverified.

## Runtime validation gate

After Steps 1-5.7 and before Step 6, decide whether any finding holds a claim reading cannot settle. Follow `.claude/docs/validate-integration.md` for the trigger criteria, the single ask, and how the verdict folds back into the findings. State carries `validate_decision` and `validate_outcome`; a skipped gate records its reason there too. When the gate triggers, the turn ends on its ask; the review resumes with the verdict folded in, and Steps 6-8 then run in one turn as before.

## Steps 6-Final: Present and hand off

At Step 6, read `.claude/docs/discuss-pr-output.md` once. Follow its exact output order, scorecard, severity/disposition grouping, automatic additional deep dives, automatic drafting, the single submission gate, completion message, KB capture (Step 8.5), error handling, notes, and daily log.

Run `review_evidence.py` on the private Step 4c record before Step 6 and after Step 6.5. Draft only the returned IDs in Step 7. Pending claims stay in chat. The user confirms the review state and the exact payload once, at Step 8, before any write. Step 8 is entered even when no inline draft survives; the review body is then one sentence with the verdict (approve evidence, or the one reason it cannot yet), and a self-authored PR gets the verdict in chat only. All writes go through the `external-write-action.py` manifest gate.

Steps 6, 6.5, 7, and 8 run in one turn. The findings report and the drafts are the setup for the submission gate, not the deliverable, so the turn ends on Step 8's `AskUserQuestion` - never on the report itself. A self-authored PR has nothing to submit, so its turn ends on the chat verdict. Stopping after the report reads to the user as an abandoned review and costs them a round trip to say "continue". Step 8.5 Apply and Step 9 run after the answer.
