# Grill Mode (`/nase:design --grill`)

## Contents

- Activation
- Step 1: Resolve Target Plan
- Step 2: Confirm Target Repo
- Step 2.5: Ground the mechanism premise
- Step 3: Build Decision Tree
- Step 3.4: Persona Lenses (multi-perspective grill)
- Step 4: Grill Loop (frontier rounds)
- Step 5: Termination
- Step 5.6: Convergence loop
- Step 6: Write Back to Effort Doc
- Grill Session - {YYYY-MM-DD}
- Step 6.5: Doc Hygiene Pass (auto-cleanup)
- Step 7: Report
- Notes

Stress-test an existing plan via a relentless frontier-round interview. Goal: walk every branch of the decision tree until shared understanding, resolving each round's frontier (facts first, then a batched ask) and recording resolutions back to the effort doc so `/nase:fsd` can pick up the constraints.

## Activation

Trigger: `$ARGUMENTS` contains `--grill` (anywhere in the args). Strip `--grill` from `$ARGUMENTS` before parsing the rest. Skip the base interactive workflow and follow this algorithm instead.

## Step 1: Resolve Target Plan

Resolve the plan to grill, in priority order:

1. **Slug match** - if remaining `$ARGUMENTS` contains a token matching `workspace/efforts/{slug}.md`, that is the target.
2. **Raw text** - if remaining `$ARGUMENTS` is non-empty free-form text describing a plan, treat it as the plan body. Per the design contract, grill writes back into an existing effort doc - invoke `AskUserQuestion`:
   - "Which existing effort doc should I attach the grill session to?"
   - Options: list `workspace/efforts/*.md` files (recent first), plus "Cancel - I'll run /nase:design first to create one".
   - If user picks "Cancel": stop.
3. **Conversation fallback** - if remaining `$ARGUMENTS` is empty, scan the last 50 messages of the conversation (or back to the most recent `/nase:design` invocation, whichever is shorter) for plan/design content. Same `AskUserQuestion` for effort doc target. If no plan can be inferred from conversation, stop and tell user to provide a plan or slug.

Read the resolved effort doc into context. Hold the path as `effort_path`.

## Step 2: Confirm Target Repo

Read the effort doc's frontmatter `repo:` field.

- If present, resolve via `.claude/docs/repo-resolution.md` Part 1.
- If absent or `multiple` → invoke `AskUserQuestion`:
  - "Which repo should I explore while grilling this plan?"
  - Options: list repos from `workspace/context.md`, plus "Other - type the path".

Hold the resolved absolute path as `repo_path`. All codebase exploration in Step 4 runs against `repo_path`.

## Step 2.5: Ground the mechanism premise

Before building the decision tree, verify the plan's **load-bearing mechanism premise** - the 1-2 assumptions about how an external repo, pipeline, or system actually works that the plan's core approach rests on (e.g. "the cert job is separate", "AppGw config is imperative az", "this pipeline stage runs before that gate"). Fetch + grep the authority repo/pipeline (`repo_path` or the external source named in the plan) for those specific decision points and confirm each holds. If a premise is wrong, correct the plan body first, then build the tree. A premise that says a shape is the only one must list the environments not probed. Probe them or mark the premise unproven.

A grill run on an ungrounded premise multiplies the wrong model across every branch - the whole tree, and the rounds spent resolving it, are wasted when the premise flips only late (the failure this guards against). Step 4b resolves per-branch questions but does **not** re-validate the shared premise the tree is built from, so it must be grounded here. Keep this scoped to the load-bearing premise only. A full re-research of the design is out of scope for grill entirely - that is what a fresh `/nase:design` run does, and grill does not fall back into the base interactive workflow it skipped at Activation.

Remaining work is also a load-bearing premise. Follow `.claude/docs/open-work-freshness.md` before ranking any item as open. Use the fetched-ref implementation and test mechanism, not the current checkout or a name-only grep. Consume `freshness_outcome` before building the decision tree: on `blocked`, skip the tree, carry the missing evidence into **Open after grill**, and do not suggest FSD; on `already_shipped`, skip the tree, report the shipping evidence, and do not suggest FSD; on `continue`, exclude `already_done` items from the tree and retain their shipping evidence for Step 6.5.

## Step 3: Build Decision Tree

Read the plan content (effort doc body or raw text). Extract every branch where a real decision is implied or unresolved. Sources of branches:

- Explicit `## Open Questions` section → each item is a branch.
- Ambiguous wording in design body ("we could", "either X or Y", "TBD", "later") → each is a branch. Items under `### Not yet specified` are fog and are not branches, unless an in-scope decision depends on one. Then graduate it into the design body first.
- Missing constraints - invariants the plan asserts without specifying (error mode, retry semantics, idempotency, ordering, concurrency, schema migration, rollout, observability, ownership).
- Architectural choices the plan glosses over - interface shape, seam location, data path.
- Review packaging ambiguity - proposed multi-PR split without a merge/release/owner boundary, missing `Target PR count`, a PR row missing `Depends on` / `External blockers` / `Touches` / `fsd-ready` (`.claude/docs/pr-plan-readiness.md`), an `External blockers: none` with no evidence, two ready PRs that are not stacked on each other sharing a `Touches` path in the same repo with no safe-overlap note, a `Depends on` row marked `waits on {PR} to merge` although the dependency is stackable per `pr-plan-readiness.md` *Stacking*, a `yes - stacks on {PR}` row whose parent is not ready, or implementation phases being treated as PRs without justification.

Output internally: a list `branches: [{id, topic, why-it-matters, persona, load_bearing, depends_on: [branch-id]}]`. Assign each branch a stable `id`. Set `depends_on: []` only when the branch can be resolved independently; when a branch's valid options or recommendation depend on another decision, list that prerequisite's id. Set `load_bearing: true` for security, data-loss, irreversibility, and cross-team-coordination branches.

Do not validate or cap the graph by hand - `.claude/scripts/grill-frontier.py` owns it:

```bash
python3 .claude/scripts/grill-frontier.py --file "$BRANCHES_JSON"
```

It rejects missing dependency ids, self-dependency, and cycles (exit 1, naming the branches); applies the dependency-closed 15-cap, keeping each kept branch's full prerequisite chain; and returns `kept_ids`, `cap_dropped_ids`, `open_after_grill_ids`, `frontier_ids`, `blocked_ids`, and `budget_remaining`. Everything in `cap_dropped_ids` and `open_after_grill_ids` goes to `## Open after grill`. The 15-cap protects the 25-branch budget in Step 5 from being burned on shallow branches before the load-bearing ones are reached.

## Step 3.4: Persona Lenses (multi-perspective grill)

Run the plan past five reviewer personas; each catches a different failure class, and a design that survives all five is far harder to break than one grilled from a single angle. Walk the lenses, generate the sharpest 1–3 questions per persona that the plan does not already answer, and fold them into `branches` (tag each with its `persona` and preserve or add `depends_on` edges). Re-run `grill-frontier.py` on the enlarged list; it re-validates and re-caps. A question a persona answers from the codebase/KB is resolved in Step 4 like any other branch; only genuine forks reach the user.

Lead with whichever personas matter most for this design (a CLI util needs little PM/SRE; a tenant-facing service needs all five). End with a **pre-mortem**: assume it's six months out and this design caused an incident - what was the cause? Treat each answer as a branch.

**ARCHITECT** - scalability, coupling, boundaries, tech debt
- Where are the system boundaries, and which interfaces are load-bearing - what breaks if one moves?
- Blast radius of coupling: if component X changes, how many others must change with it?
- Which competing quality attribute did this sacrifice (modifiability vs performance vs availability), and was that explicit?
- Does each new module pass the deletion test (delete it: does complexity vanish, or reappear in several callers)? Is any seam backed by only one adapter? (`design-principles.md → Module shape`)
- Does this belong in this service/codebase, or is it a library/platform concern leaking in?
- What's the 10× failure point - which dimension (data, traffic, fan-out) saturates first?
- What tech debt does this create, and what's the documented paydown trigger?

**PRODUCT MANAGER** - user value, scope, requirements, edge cases, metrics
- What user problem does this solve, and how do we know it's prioritized over what we're not building?
- What's explicitly out of scope - is the omission a recorded decision or a silent gap?
- Which non-happy-path users does this degrade for, and is that acceptable?
- What's the success metric, and what threshold would tell us this was the wrong bet?
- What's the cost of being wrong, and how reversible is the decision?

**SENIOR / STAFF ENGINEER** - correctness, maintainability, testability, ops
- What's the simplest thing that works - where are we solving a hypothetical future problem?
- Walk the concurrency / ordering / partial-failure cases; which can corrupt state?
- Will the tests actually fail when this breaks, or are they asserting the mock?
- Six months out, what will a new engineer misread - does the code explain *why*, not *what*?
- What's the rollback story if this ships and is wrong?
- Which invariant, if violated, makes the whole thing unsound - and where is it enforced?

**SRE / OPERABILITY** - reliability, observability, rollout
- How does this degrade under dependency failure or overload vs failing hard?
- Can on-call diagnose a 2am incident from the signals this emits, or is it a black box?
- Redundancy / horizontal-scaling story - has failure recovery been tested, not just assumed?
- What new alert does this introduce, and what's its expected false-positive rate?
- Deploy + rollback mechanism, and the blast radius of a bad rollout?

**SECURITY** - STRIDE
- *Spoofing:* how is every actor across each trust boundary authenticated - where can identity be forged?
- *Tampering:* where can data be modified in transit or at rest without detection?
- *Repudiation:* if a privileged action is disputed, what audit trail proves who did it?
- *Information Disclosure:* impact if an attacker reads this store / payload - is it tenant-isolated?
- *Denial of Service:* cheapest request that consumes the most work - where's the rate limit?
- *Elevation of Privilege:* where could an unprivileged user reach privileged paths; is least-privilege enforced at each hop?

When recording resolutions (Step 6), keep the `persona` tag and a **severity** - `blocking` (real correctness/security/data risk), `suggestion`, or `nit` - so downstream skills can triage. Don't over-escalate: `blocking` needs concrete evidence the design is broken, not a stylistic preference.

## Step 4: Grill Loop (frontier rounds)

Work the decision tree in **rounds**, not one question at a time. The **frontier** is every unresolved branch whose `depends_on` ids are all resolved - the decisions you can settle *now* without guessing at answers you have not heard yet. Re-run `grill-frontier.py` each round with the accumulated `resolved` and `deferred` id lists **and the running `budget_spent`** - the cumulative count of user-answerable branches put to the user since this grill started, summed across every round so far, not the current round's count. `budget_spent` defaults to 0, so omitting it pins `budget_remaining` at 25 every round and removes the bound entirely. It returns the new `frontier_ids`, moves the transitive dependents of any deferral into `open_after_grill_ids` rather than treating the missing decision as settled, and reports `budget_remaining`. Resolve the whole current frontier each round (facts first, then a single batched ask), then re-run it and repeat. This front-loads evidence lookups and cuts the user's turn count versus asking serially. (Adapted from mattpocock/skills `batch-grill-me`; see `workspace/kb/general/workflow.md` §2026-07-16.)

### 4a. Classify the frontier

For every branch on the current frontier, classify how it can be resolved:
- **codebase-answerable** - can be answered by reading the repo (file structure, existing patterns, current behavior)
- **config-answerable** - answered by KB / repo guidance files / Confluence runbooks
- **user-answerable** - only the user / stakeholder can decide

### 4b. Resolve facts before asking (codebase + config branches) - parallel, non-blocking

Finding *facts* is the agent's job, never the user's. Dispatch codebase/config lookups for the frontier **in parallel** (one read-only `lookup` sub-agent per independent branch, or batched Grep/Read/Glob in `repo_path`), and **don't block the round on them**: a running exploration is an unsettled prerequisite, so only the branches *downstream* of that exploration wait - ask the rest of the frontier now.

- codebase-answerable → resolve via Grep / Read / Glob in `repo_path`; record the evidence-backed decision in `grill_resolutions` with file/line evidence. Never ask the user to confirm what the codebase answers.
- config-answerable → read the relevant KB / repo guidance file / Confluence runbook; record with the source reference. Never ask the user to confirm documented constraints.

Only fall through to 4c for branches that are genuinely user-answerable, or where evidence lookup revealed a real fork with 2+ valid paths and no clear local precedent.

### 4c. Ask the frontier's user-answerable branches (batched round)

Batch the round's user-answerable branches into a **single `AskUserQuestion` call** per `.claude/docs/design-human-input.md` → AskUserQuestion rules: recommendation-first options, ordered by load-bearingness. Grill adds two bounds: the harness cap of 4 questions per call, and `ask_allowance` from the latest `grill-frontier.py` run (which is why Step 4 must pass `budget_spent`). If the frontier exceeds either, ask the most load-bearing branches that fit and carry the rest into the next round.

Grill-specific rules on top of those AskUserQuestion rules:
- If you genuinely cannot form a recommendation, that is a signal to explore the codebase more before asking - not a reason to ask without one.
- 1-3 alternatives is the working range. Drop the second when the decision is binary (sync vs async); drop both when the question is yes/no on a recommendation and let the harness-added "Other" carry disagreement.
- "Other" is also the signal-channel for termination (Step 5).
- Never compound questions. "Should X be sync or async, and where does it live?" → split into two grill iterations.
- **`<thinking>` invite for ambiguous user answers**: if a prior user answer was vague, contradictory, or you sense the user's mental model differs from yours in ways the option list cannot capture, append a one-line note before the `AskUserQuestion`:
  > `If you'd rather walk me through the reasoning than pick an option, wrap it in <thinking>...</thinking> in your reply and I'll parse the shape instead of asking again.`

  Trigger only when needed - overuse trains the user to ignore it. Good triggers: previous "Other" with a long free-form rebuttal, two consecutive grill iterations resolving the same branch differently, the recommended answer scoring < 60% in your own confidence check.

### 4d. Record + recompute frontier

After each round's answers:
0. Apply the Step 5 stop-token rule first. If it matches, record the same batch's non-termination answers as specified there, then skip the steps below and end the grill.
1. Append to internal buffer `grill_resolutions: [{persona, severity, topic, question, answer, rationale}]` (Step 6 does the single write; `persona`/`severity` default to `—`/`suggestion` for non-persona branches). Record a number a stakeholder calls agreed as claimed by that person, with its two measurement endpoints, until a note, ticket, or doc is cited.
2. Each answered decision reshapes the tree: settled branches push the frontier outward and unblock branches that depended on them. If an answer implies a new follow-up decision, add it as a branch. Re-run `grill-frontier.py` and start the next round (4a–4d).

## Step 5: Termination

The loop ends when `grill-frontier.py` reports `terminated: true` - every branch resolved or deferred - or when the user explicitly stops the grill.

If every branch has been handled by evidence lookup, user answer, or `open_after_grill`, proceed to Step 5.6 with `termination = branches exhausted`. Do not ask a synthetic final question just to collect a stop token.

If a user-facing question batch is active, the user can also stop via any question's harness-added `Other` free-form. Evaluate each returned answer independently and match each trimmed `Other` payload (case-insensitive) against this exact-token list:

- `done`
- `enough`
- `stop`
- `done grilling`
- `好了`
- `够了`
- `停`
- `停止`

`good` is **not** a terminator - it's too easily produced as filler ("good, next question"). Require explicit termination.

If any answer matches, record the other non-termination answers returned in the same batch, set `termination` to the first matching stop token in question order, and end the grill before adding follow-up branches or recomputing the frontier. The stop-token answer itself is not a branch resolution. If an `Other` payload does not match (e.g. a long free-form override of the recommendation), treat it as a non-termination answer and continue the loop with it.

Hard cap: 25 user-answerable branches resolved total (across all rounds) - the `budget_total` `grill-frontier.py` defaults to. It is reached when the script returns `ask_allowance: 0` with `terminated: false`. Say so and ask whether to continue or stop. On **continue**, pass an explicitly raised `budget_total` on every subsequent call; without it `budget_remaining` stays 0, each round allows no questions, and `terminated` never flips - the loop spins on empty rounds after the user agreed to keep going. This is a safety bound, not a normal exit.

## Step 5.6: Convergence loop

Fixed two rounds under-converge. Empirically (nase design sessions), each successive round can still surface NEW blocking/correctness findings - a design grilled twice was still shipping latent bugs (lagging-atom reads, invalid readiness signals, deeper coupling) that a third round caught. So loop; do not hard-code the round count.

Each round revises the design, then reruns the relevant Step 3.4 persona lenses against the updated snapshot. Record those findings in `grill_resolutions` and repeat only when a round adds a NEW `blocking` or `suggestion`-severity finding (a real correctness/design gap, not a nit).

Stop when either:
- a full round yields **zero new `blocking`/`suggestion` findings** (only nits) - the design is stable, or
- **5 rounds total** have run (hard cap).

Rules:
- **Severity gate** - only `blocking`/`suggestion` re-open the loop; `nit`s are recorded but never trigger another round (else it chases wording forever).
- **Change substrate when reasoning saturates** - this applies only when the design states a contract that can run over real inputs, such as a parser, a matcher, or a query. When two re-read rounds in a row found fewer issues than the round before, run that contract once as a throwaway script under `workspace/tmp/` on the real inputs. Compare the inputs it ran on against every spec-named source and name the ones it skipped. The run is not a round and does not count toward the cap. Its findings follow the severity gate like any other finding.
- **Structural-stability check** - evaluate convergence only after the design's shape is stable. A round that changes the shape (new component, new seam, scope change) opens new surface; its findings are the *first* round of the new shape, not proof the old shape "failed to converge". Expect the loop to run longer whenever a round restructures the design.
- **Non-convergence = decompose signal** - if the cap is hit with blocking findings still appearing, do NOT keep grinding: that means the design is too large / entangled to converge as one doc. Recommend splitting into separate, independently-grillable efforts, record the still-open findings in `## Open after grill`, and say so.

## Step 6: Write Back to Effort Doc

Append a single block to `effort_path`. Place it AFTER the `## TL;DR` and `## Lifecycle` sections (so both stay adjacent to the top of the doc) and BEFORE any prior `## Grill Session` block (latest-first).

Block format:

```markdown
## Grill Session — {YYYY-MM-DD}

**Repo explored:** `{repo_path}` ({N} codebase lookups, {M} auto-resolutions)
**Branches walked:** {count}
**Termination:** {user signal verbatim, or "branches exhausted"}
**Cleaned:** {N lines auto-removed (superseded/duplicate/session-artifact), M flagged for the user — or "nothing needed cleaning"}

### Resolutions

| # | Persona | Sev | Topic | Question | Decision | Rationale |
|---|---------|-----|-------|----------|----------|-----------|
| 1 | {architect/pm/eng/sre/security/—} | {blocking/suggestion/nit} | {topic} | {question} | {answer} | {1-sentence why} |
| 2 | ... | ... | ... | ... | ... | ... |

### Constraints for implementation

Distill the resolutions into ≤7 imperative constraints downstream skills (e.g. `/nase:fsd`) can read directly:

- {Imperative constraint 1}
- {Imperative constraint 2}
- ...

### Open after grill

Anything still unresolved (codebase exploration was inconclusive, or user deferred):
- {item, if any — else "None."}

```

The `## Grill Session — {YYYY-MM-DD}` heading written above is the lifecycle record for this pass; do not add a separate `- [x] Plan grilled` line.

## Step 6.5: Doc Hygiene Pass (auto-cleanup)

An effort doc that has been through several grill/review rounds accumulates cruft - the resolutions you just wrote often supersede older wording, and iterative edits leave duplicates and session-process artifacts. Clean it in the same write-back so the doc stays the durable spec `/nase:fsd` reads, not an audit log of how it got there. Everything here goes through the normal workspace-write-guard diff, so it is reviewable, not silent.

**Auto-remove (safe, mechanical):**
- Wording this grill just **superseded** - once a resolution records the new decision, delete the old line it replaced (e.g. a decision the session overturned). The Grill Session table is the audit trail; the body should state the current decision once.
- **Exact-duplicate** claims/bullets repeated across sections - keep the canonical instance, leave a one-line pointer if it was cross-referenced.
- **Session/process artifacts** that aren't durable design - one-off `workspace/tmp/*` pointers, "appended this session / near end of file"-style meta, transient scaffolding notes.
- **Dead/duplicated non-citation links** - the same artifact URL cited three times: keep one and point to it. Never remove a citation.
- **Resolved `[NEEDS CLARIFICATION]` markers** whose answer is now recorded in a resolution.

**List-only (judgment calls - never auto-delete, surface in the report):**
- A section that looks redundant but carries unique detail, or a transitional subsection (e.g. a "research refinements" block) mostly folded inline but with some unique bits - propose a collapse, let the user decide.

**Never touch:** any MUST / constraint / Success Criterion / Risk / citation, unless a recorded superseding decision explicitly replaces it.

**Consistency check:** if the pass finds two lines asserting different values for the same thing (a drift, e.g. two different thresholds), **flag it, don't silently pick** - surface as a judgment call.

**Reconcile derived sections:** whenever this session rewrote the body, a resolution, or a constraint, re-read every section *derived* from those decisions - TL;DR, Files list, implementation-plan steps, ETA rows, Reviewability, Intent, Success Criteria - and repair each one that still states a pre-rewrite conclusion. Grill and review both read for correctness of the argument, so these tables silently retain the old decision (a rewrite that forbade `Task.WhenAll` left three places still instructing it, and survived two full passes). A contradiction with a current decision is a repair, not a judgment call; a value drift with no current decision behind it stays a flag per the consistency check. Re-anchor any line numbers the session cited if the remote moved. Check that each validation command in these sections still selects the new work by matching its path or name filter against the paths and test names that the doc's own Files list and plan steps name for that work, comparing text with text and running nothing. A command that no longer selects the new work counts as a repair. Also check any Context or Current-state sentence that states the doc's own status or phase against the frontmatter, and repair the sentence when they differ. Re-derive every positional expression (step ranges, "all three criteria", "scope item 3") against the revised body, because an insertion shifts them in sentences nobody edited. Count these repairs in the `**Cleaned:**` line.

Record the result in the Grill Session block's `**Cleaned:**` line (N auto-removed, M flagged). If nothing needed cleaning, say so - silence is a valid outcome.

## Step 7: Report

Report to the user (conversation language):
- Path of effort doc
- Number of branches walked + lookups + auto-resolutions
- 1-line summary of the most load-bearing constraint added
- Only suggest `/nase:fsd {slug}` when `freshness_outcome = continue`; otherwise report the blocker or shipped evidence and no implementation handoff.

When the loop ran 8+ branches, or the design touches CI/CD, infra, or cross-team coordination, close the report with:
> "Recommend a follow-up human grill once the design body is updated - this pass caught {N} structural issues; a later reread typically surfaces representational drift (cache keys, ordering, hardcoded names) only visible against the revised body."

That is a different pass from the Step 5.6 convergence loop: 5.6 re-runs persona lenses against the revised snapshot, this one re-reads the written body with a human. Skip it for ≤4 branches or purely greenfield code with no infra/CI artifacts to drift against.

Daily log entry per `.claude/docs/daily-log-format.md` (tag: `grill` - ad-hoc, not in canonical tag table; add to that table if grill becomes a regular workflow):
`grilled {slug} — {N} branches, {top constraint} → effort doc updated`

## Notes

- The Hard Gate from `/nase:design` still applies: grill writes to the effort doc only. No code edits, no PR, no Jira.
- If the effort doc already contains a `## Grill Session — {today's date}` block, append resolutions to it rather than creating a duplicate same-day block.
- Never ask the user something the codebase or KB can answer (Q5 contract). When in doubt, explore first.
- Recommendations must be opinionated - "I don't know, you choose" is a failure mode. If you genuinely can't form an opinion, that's a signal the branch needs more codebase exploration before asking.
- A persona lens is a challenger, not the owner. Claude/NASE owns evidence gathering and final write-back; a lens question is tagged with its `persona` and treated as unverified until it is resolved against the codebase, config, or KB.
