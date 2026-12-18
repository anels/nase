# PR Review Verification Patterns

## Contents

- 2. Diff-scope verification
- 3. File-vs-description verification
- 3.5. Taint-to-new-sink verification
- 4. Resolved-thread HEAD verification
- 7. AI-reviewer citation + triage verification
- 10. Review Frame and Specialist Selection
- 10.5. Security Specialist Contract
- 10.7. Candidate Generation, Tiers, and Prove-It
- 11. Diff-First Investigation
- 12. Trace-Shape Self-Check
- 13. Spawn Directive (copy verbatim)

Checks to run before trusting a claim during PR review. Used by `/nase:discuss-pr`
(read-only review) and `/nase:address-comments` (write fixes).

Principle: **prose claims are hypotheses, not evidence**. Always diff-confirm against the
file at HEAD before acting (resolve a thread, drop a finding, mark something fixed).

Checks that only fire once a fix is being applied - assertion values a reviewer changed,
prior-round fix verification, suggestion-block re-derivation, the dossier contract, and the
Review-Thread Resolution Gate - live in `.claude/docs/pr-review-fix-verification.md`. They
kept their original section numbers there.

## 2. Diff-scope verification

For each agent or reviewer finding, verify the flagged line or pattern is genuinely new in this PR - not pre-existing code. Read the base-branch version: `git show origin/{base_branch}:{path}`. Pre-existing issues that the PR did not introduce or modify are not the author's responsibility - drop silently.

For discuss-pr, capture actual observations and all dependencies in Step 4c. Check the source or run that proves each behavior, independently of whether a line exists. If a lower layer may undo the apparent effect, trace it or retain a pending lead with a specific test. Static proof suffices when it closes every gap. Refuted claims are dropped.

## 3. File-vs-description verification

Read the actual file at the referenced line and confirm the reviewer's prose description matches reality. Reviewers (including AI reviewers) misread diffs. If the claim says "missing null check" but the check exists, the suggestion is based on a misread and should be declined regardless of other factors.

## 3.5. Taint-to-new-sink verification

When the diff introduces a **new sink** - a REST path, file read/open, query, or shell argument - fed by an **untrusted field** (a finding's `file`, a webhook value, a user/tenant id), a fresh-context verifier PASS does **not** mean taint-clean. A from-scratch verifier reasons about the slice's stated contract and is blind to taint reaching a sink it authored in the same diff; that is exactly the traversal/injection class it misses. So for any diff that adds a sink: keep authoring and review as separate passes, run the review layer (second reviewer / Copilot / claude) even after a clean verifier, and grep every untrusted field that reaches the new sink for the missing normalization or guard - e.g. `..` surviving `encodeURIComponent` on a contents path, or a file read whose scope falls back to an untrusted value instead of a server-derived one.

## 4. Resolved-thread HEAD verification

Resolved threads (closed by author or `isResolved: true`) are a hypothesis, not evidence. For each resolved thread that touches code-correctness (not pure style/nit), pull the file at HEAD and grep/read the exact filter, branch, condition, or symbol the thread referenced. If the claimed fix is NOT in HEAD, surface as a new 🔧 needs-fix with note `claimed fixed but not in HEAD`.

## 7. AI-reviewer citation + triage verification

Before echoing or accepting any bot-flagged finding - lint citation, SDK behavior claim, "unused import", cross-pattern asymmetry - run three checks against the file at HEAD. The gate decides whether to echo, accept, or decline. Record the verification command + result in the inline reply so the reviewer can audit.

- (a) **Trigger reachability** - grep call sites / consumer repos for the exact pattern that would trigger the issue. Zero matches → the finding is theoretical; follow-up, not blocker.
- (b) **Runtime contract** - read the installed version's source / types, or the artifact the claim is about (a run log, a spec, CLI output). That artifact is the source of truth, not the bot's generic rule citation.
- (c) **Historical precedent** - grep the codebase for the same pre-existing pattern. If it lives elsewhere since a vendor commit, the asymmetry is informational, not a regression introduced by this PR.

Examples of (b) - real artifact vs. claimed behavior:

- **Lint rule citations** - run the cited linter on the file at HEAD. Bots routinely attach a rule code to patterns that rule doesn't cover. Sanitized pattern: a bot flagged a bash `for` loop as triggering `SC2206/SC2207`, but `shellcheck` exited 0 on the file - those codes only fire on array-assignment patterns, not `for` loops.
- **SDK method behavior** - read the installed version's type definitions / source. Sanitized pattern: a bot suggested `{timeout: 30_000}` on `Playwright.Locator.isVisible()`, but the installed `types.d.ts` marked the option deprecated/ignored. The proposed fix does nothing; the correct shape is `await expect(...).toBeVisible({timeout})`.
- **Unused-using / CS8019** - enumerate types declared in the suspect namespace via `grep -hE "^(public|internal|abstract|sealed)( +(abstract|sealed|partial|static))*( +(class|interface|enum|struct|record))" -- 'path/to/ns-dir/*.cs'`, then `grep -nFwf type-list.txt {flagged-file}`. Any match → the using is needed; decline. Bonus signal: if `build-test` at PR head is already green, CS8019 cannot be triggering on that line; the bot is wrong by construction. Sanitized pattern: bot flagged a transformer's `using …Models` as unused; the file referenced `MetricResponseEntryDto` (defined in that namespace) at multiple lines. Accepting would have broken every call site.
- **CI check characterization** - when a bot, an author, or a PR body says what a check proves, or that a run is red, missing or passing, open that check's run log at the PR's head. The check's colour and its description are not evidence. Sanitized pattern: a lint bot said a smoke task would hard-fail without a new verb; the log showed it passed, because its only executed gate targeted a verb that already shipped. On another PR a stale body said no passing run existed while the head's own run had passed.
- **Cited spec as output-shape proof** - when a claim cites a unit spec for what a command emits (field names, casing, envelope), open the spec and check whether it observes the output or the input to the producer. A spec that stubs the formatter pins the object handed to it, not what is printed. Look for a test that runs the real binary and parses stdout. Sanitized pattern: a guide documented camelCase JSON fields on the strength of a spec that mocked the formatter, while the real formatter converted keys to PascalCase.

Common failure mode: the bot's *structural* concern is sometimes valid (lint cleanup needed, timeout handling needed) even when the *specific* citation is wrong. Treat citation verification as separate from the underlying concern.

## 10. Review Frame and Specialist Selection

### Sense Check

Mandatory private evaluation before Step 3. The result must be surfaced early in Step 6 - even when every pillar passes. This block exists because diff-scope (4a), code-matches-description (4b), and verification matrix (5.5) live in different sections and reviewers (and you) miss them when scattered.

Use this to answer four explicit questions about the PR before any specialist runs:

**Pillar 1 - Scope alignment**
- Extract Jira keys from PR body / title / branch name. Match `[A-Z]+-\d+`; also accept Linear keys when the repo KB references Linear.
- If a Jira key is found: fetch the ticket via Atlassian MCP `getJiraIssue` (`cloudId` from `workspace/config.md`). Compare ticket summary + description + acceptance criteria against diff scope.
  - Diff is a strict subset of Jira AC and PR body does not document the partial delivery → flag as ⚠️ partial scope.
  - Diff exceeds Jira AC (extra files, unrelated edits) and PR body does not justify the extension → flag as ⚠️ scope creep.
  - MCP unavailable / ticket access denied → mark `Scope` evidence as `Jira fetch skipped: MCP unreachable` and fall back to description-only comparison.
- If no Jira key is found: compare diff against the PR body's stated change list. Every diff file should map to a body claim; every body claim should map to at least one diff file. Asymmetries become findings.
- **Body claims that bear on risk** (auth behavior, merge conditions such as "stays a draft", dependency or publish state) are checked against the PR HEAD, not read as given. A claim the HEAD contradicts is a stale-claim finding with the `path:line` or state that refutes it. Prose claims stay hypotheses (see the principle above).

**Pillar 2 - Rationale soundness**
- Read Step 2.5 Problem/Old/New/Constraints and ask: given that problem statement, does the chosen approach make sense?
- Consider one realistic alternative reachable from KB or adjacent code (e.g., feature flag instead of full removal, targeted patch instead of refactor, library upgrade instead of vendoring). If the alternative is concretely simpler/safer/cheaper, surface it as ⚠️; otherwise note the rationale is sound.
- Do **not** invent alternatives that contradict known platform prohibitions or that the PR body explicitly addresses.

**Pillar 3 - Out-of-scope changes**
- Walk the changed-file list. For each file, ask: is this directly required by the stated problem?
- Flag drive-by formatting, unrelated refactors, surprise dependency bumps, leftover debug code, generated-file churn, and unrelated config edits. One ⚠️ per cluster, not per file.
- Test fixtures and tests for the changed surface are in-scope by default - do not flag.

**Pillar 4 - Test sufficiency**
- Reuse the Step 5.5 verification matrix result. Verdict here is a one-symbol summary:
  - ✅ - recommended bar met **and** PR-description test plan present
  - ⚠️ - partial: either plan missing or one matrix layer untested
  - ❌ - no plan and no executed verification for non-trivial behavior change
- ❌ on a non-trivial change is automatically a `[MED]` finding (already emitted by Step 5.5 §4 as `Verification gap`) - do not duplicate as a separate finding here.

Record each pillar's verdict + evidence in a private scratchpad; render in Step 6.

### Build Risk Map, Select Specialists, and Engage Existing Comments

Before launching any specialist agents, build a private risk map. This avoids running every specialist on every PR.

Risk map rows:

| Area | Signals | Risk | Specialist(s) |
|------|---------|------|---------------|
| Problem fit | unclear body, linked issue mismatch, core path not touched | low/med/high | Problem fit |
| Logic | state transitions, null/default changes, async, retries, persistence | low/med/high | Logic correctness |
| Design | new abstraction, duplicated flow, changed boundary, many files | low/med/high | Design/elegance, Architecture |
| Security | auth, tenant isolation, secrets, external input, telemetry export | low/med/high | Security |
| Verification | non-trivial behavior, missing tests, migration/deploy path | low/med/high | Testability |
| Review history | recurring comments, same files recently reverted, old decisions | low/med/high | Git history |
| Comments/docs | comments changed or code contradicts existing comments | low/med/high | Code comments |
| Pipeline/data | ETL, SQL, EventHub/Queue/Timer, LookerML, Avro/Parquet | low/med/high | Pipeline gates |
| AI-slop self-review | self-authored PR; no-op/churn-only diff, filler description, leaked assistant phrasing, agent-report voice | low/med | AI-slop self-check |

Selection rule:
- Always cover `Problem fit`, `Logic correctness`, and `Testability` in the main review pass - these plus `Security` (whenever its signals fire) are the always-on hard gate; every other lens is change-scoped.
- Spawn a specialist only when its risk row is `med` or `high`, or the user explicitly requested that focus.
- Skip `Security`, `Git history`, `Code comments`, and `Pipeline gates` when their trigger signals are absent - match the lens to the change class (e.g. a backend-only PR skips any UI/design lens).
- Run `AI-slop self-check` **only when the PR author login is one of the user's own GitHub accounts** (`work_gh_account` / `personal_gh_account` from `workspace/config.md`). Never run it on a teammate's PR - judging whether someone else's contribution "looks AI-generated" is low-value and adversarial. It is a self-nudge, not a reviewer verdict.
- Show the selected specialist list in the final output so omissions are auditable.

**Pipeline-touch detection:** if diff touches `*.sql`, ETL/ingestion/aggregation paths, Avro/Parquet, Databricks notebooks, LookerML, or EventHub/Queue/Timer Functions, add the Pipeline gates agent.

| Agent | Focus |
|-------|-------|
| **Problem fit** | Whether the PR solves the framed problem end-to-end without overreaching or leaving the main gap open |
| **Logic correctness** | Branch conditions, state transitions, null/default behavior, async/race risks, idempotency, data loss, bad fallbacks; error paths: an error swallowed or only logged while the caller still sees success, a side effect applied before the durable write, a silent coercion of null or empty input to a default |
| **Design/elegance** | Whether a simpler local pattern, clearer API boundary, smaller abstraction, or less duplicated flow that passes the merge gate would solve the same problem better |
| **Architecture** | DRY violations (apply the merge gate in `.claude/docs/design-principles.md` first: copies that change for different reasons are not a violation, and a merged module growing `mode`/`variant` flags is a finding), KISS violations, layering issues, SRP violations, abstraction quality |
| **Security** | Input validation, header injection, credential exposure, SSRF, auth bypass risks |
| **Testability** | Missing coverage for new paths, tests that only chase signatures, untestable designs. **Also emit a verification-bar recommendation** (see Step 5.5 classification) and check the PR body for a test plan section - if absent for any non-trivial change, emit a `[MED]` finding tagged `Verification gap`. |
| **Git history** | Patterns rejected in past PRs, recurring comments on the same files, regressions |
| **Code comments** | Violations of guidance in inline comments, stale or contradicted comments |
| **Pipeline gates** (conditional) | Three Meta-style gates for pipeline changes - see below |
| **AI-slop self-check** (conditional, self-authored only) | Heuristic self-nudge that the PR reads like unedited AI output - see below |

**Pipeline gates agent** - spawn only when pipeline-touch detected:

1. **Correctness** - does the PR show evidence of row-count + checksum + business-aggregate comparison vs the prior pipeline on a representative window (≥ 7 days of partitions)? Acceptable evidence: backfill diff log linked in PR body, a comparison query referenced in description, a validation test added. Missing → flag as 🔧 needs-fix with severity proportional to blast radius.
2. **Landing latency** - does the change risk regressing landing latency vs legacy? Look for: new joins on large tables without explicit index, removed parallelism, additional serial waits, new external calls in the hot path. Flag candidates and ask author for evidence (perf test result, EXPLAIN ANALYZE, prior-run timing).
3. **Resource utilization** - does the change increase compute / IO / cost vs legacy? Look for: new full scans, removed pushdown filters, larger shuffle, additional materialization, more aggressive retry. Flag candidates and ask author for evidence (warehouse credit estimate, DBU diff, query profile).

Output exactly the three gates plus per-gate verdict: ✅ evidenced / ⚠️ unclear / 🔧 missing. If any gate is 🔧 missing for a production pipeline, score as `[HIGH]` (≥80) at minimum.

**AI-slop self-check** - spawn only on a self-authored PR (gate above). Adapted from SlopGuard's static heuristics, scoped to *your own* output so you fix it before reviewers see it. Scan the diff + PR description for:

- **No-op / churn-only** - whitespace, reorder-only, comment-only, or generated-file churn with no behavior change masquerading as a real change.
- **Filler description** - content-free praise ("comprehensive solution", "robust implementation"), restating the diff in prose, or a body that never states the actual problem.
- **Leaked assistant phrasing** - "Here's the…", "I've implemented…", "Let me…", "Note that…", emoji-section headers, or other unedited-LLM tells in code comments, the PR body, or commit messages.
- **Agent-report voice** - narrating what was done as a transcript ("First I…, then I…") instead of describing the change.
- **Comment slop** - comments restating the code line they sit above, or `// TODO`/placeholder left by generation. (Cross-check `Code comments` lens; do not double-count.)

This lens is **advisory only**: cap every finding at `[MED]`, render in the Step 6 findings tier tagged `self-review`, and never draft an inline comment from it. Skip any signal already raised by another pillar - scope creep is Pillar 3, premature abstraction is Design/elegance. If nothing fires, say so in one line. The point is a pre-reviewer cleanup pass (`/nase:simplify` territory), not a severity gate.

**While agents run - triage existing comments** (if any):

Auto-classify unresolved threads and present a confirmation table:

| # | File:Line | Author | Summary | Auto-classification |
|---|-----------|--------|---------|-------------------|
| 1 | `foo.ts:42` | @alice | "null check missing" | 🔧 needs-fix |
| 2 | `bar.ts:10` | @bob | "why not use X?" | 💬 needs-reply |
| 3 | `baz.ts:99` | @alice | "nit: rename" | ✅ can-resolve |

Classification rules:
- 🔧 **needs-fix** - reviewer identified a concrete defect or missing guard; code change required
- 💬 **needs-reply** - a question or design discussion; reply needed, may or may not require code change
- ✅ **can-resolve** - nit/style/already addressed; safe to resolve without action
- 🔍 **needs-research** - unclear without more context; look into code or Confluence before deciding

Ask "Does this look right? Any to change?" Research each 🔍 item before final classification.

Apply §4 on every classification pass, and `.claude/docs/pr-review-fix-verification.md` §5 whenever a thread carries a fix claimed in an earlier round - that section moved out of this file, so the bare number no longer resolves here.

**Bot-comment batch-verify (read-only):** when the PR has ≥10 prior bot inline comments with concrete file:line claims, spawn one investigator agent (role `checker` per `.claude/roles.yaml` - read-only, and each claim takes one state from a fixed list) for a single-pass table: `file:line | claim text | state`, where state is `CONFIRMED` / `FIXED` / `WRONG` / `INCONCLUSIVE` for the PR's current head. Cite the table for context; do not echo confirmed claims as net-new findings. The step grades the PR's current head only, so `FIXED` and `WRONG` get the same treatment and neither becomes a finding. This gate stays read-only; do not react, reply, resolve, or post a review.

**Duplicate-of-N reframe check:** when a candidate finding would be dismissed as "duplicate of PR #N" or "superseded by #N", open #N's body + commits first. If #N explicitly defers the surface now being changed (`This PR does NOT change X`, unchecked `[ ]` items, "follow-up planned"), the PRs are complementary, not duplicate - the finding stands.

Collect the final classifications. This step is read-only - nothing is posted here. The classifications are the batch `/nase:discuss-pr` Step 8 draws from: any reaction, reply, or resolve the user approved lands there, each through its own `external-write-action.py` manifest, after the review submits.

## 10.5. Security Specialist Contract

Use this contract when the risk map selects Security. It is a specialist lens
inside `/nase:discuss-pr`, not a separate review workflow.

Classify changed files before reading beyond the diff:

| Risk | Signals | Required checks |
|------|---------|-----------------|
| Critical | auth middleware, token/session handling, RBAC | bypass, privilege escalation, token leakage |
| High | tenant scoping, data export, telemetry routing | cross-tenant access, PII routing, redaction |
| Medium | endpoints, serialization, outbound requests | injection, SSRF, mass assignment, resource bounds |
| Low | config, CI, tests, docs | secrets, unsafe fixtures, weakened defaults |

For Critical and High paths, trace flag-bypass paths first. Search changed entry
points for `bypass`, `skip.*auth`, `isAdmin`, `override.*tenant`, and equivalent
flags. Prove that request-controlled values reach an organization-admin or
system-admin authorization check before they can relax access. Treat an
unguarded bypass as privilege escalation.

For each removed composite security header such as CSP, Permissions-Policy, or
Feature-Policy, enumerate every load-bearing directive and
verify an equivalent standalone defense remains. For example, removing
`frame-ancestors` requires proving an equivalent clickjacking defense such as
`X-Frame-Options`; do not accept the revert based only on application startup or
tests.

For new or changed backend endpoints, check the touched trust boundary for:

- authentication and object-level authorization, including tenant filters;
- request size and rate limits for unauthenticated or expensive paths;
- CORS credentials without a wildcard origin;
- outbound request validation against loopback, private, link-local, and cloud
  metadata destinations, repeated on every redirect hop;
- explicit JWT algorithm, issuer, and audience constraints;
- secret, PII, and telemetry redaction before logs or export;
- untrusted model or serialized output reaching shell, SQL, HTML, or file paths.

Use scanners only to generate leads. Verify the exact changed file, line,
reachability, and PR introduction before reporting a finding. Keep severity,
confidence, and blocking disposition independent, and keep all findings anchored
to the PR intent and changed code.

## 10.7. Candidate Generation, Tiers, and Prove-It

Used by `/nase:discuss-pr` Steps 3, 4, and 5.7. It raises recall (more independent looks at the diff) and keeps precision (every candidate must show how it fails). The §10 lenses say what to look at. This section says how many independent passes look, what each one sees, and what a candidate must carry before it survives.

### Tier and coverage ledger

Build the ledger once the changed-file list is known. `review-context` JSON in, ledger out:

```bash
python3 .claude/scripts/review-coverage.py plan --context "$TMPDIR/pr-review-context.json" --out "$TMPDIR/pr-ledger.json"
```

`tier.bug_passes` is 2 for a small change, 3 or 4 for a medium one, and 4 for a large or sensitive-path one. `tier.per_bundle` is true above 8 files, and then the informed pass runs once per bundle. `packs` holds the text of each language rule pack the change needs (`.claude/docs/review-rule-packs.md`). Generated and lock files are pre-marked `skipped`.

Every changed file must end `reviewed` or `skipped` with a reason before Step 6. Record each agent's covered paths with `review-coverage.py mark`, and run `review-coverage.py check "$TMPDIR/pr-ledger.json" --context "$TMPDIR/pr-review-context.json"`. A `pending` file means an agent failed or skipped it. Rerun that file or report partial coverage. If `changedFilesOmitted` is above zero, fetch the full path list and rebuild the ledger first.

### Independent passes

The passes differ in what they see, on purpose. Two copies of the same prompt find the same bugs.

| Pass | Sees | Looks for |
|------|------|-----------|
| 1. Sweep | Every changed file, the rule packs, and the dossier's KB rows. | Four dimensions over each file: security, performance, correctness, maintainability. Candidates and a first confidence only; no call-chain tracing and no deep dive - that is the deep dives' job. |
| 2. Blind | The diff and the rule packs. Not the PR body, review frame, or dossier. | Defects a framing would hide. The author's stated intent cannot excuse them. |
| 3. Informed | The diff, review frame, Behavior Delta, dossier `constraint` and `lead` rows, rule packs. | Intent mismatches, broken constraints, repeated past mistakes. |
| 4. Consumer (medium and above) | Behavior Delta and the contract-edge JSON, plus the changed hunks. | For each changed public symbol, which caller or consumer breaks. |
| 5. Security or data (sensitive paths, large, or a pipeline change) | §10.5 and the pipeline gates. | Trust-boundary and data-integrity defects. |

Every tier runs the sweep (pass 1) on top of its tier count, so small tier runs passes 2 and 3. The sweep is the recall layer and stays cheap and wide. When the dossier carries KB rules or base-branch rule files, the sweep checks them first, and a candidate that hits a recorded repo rule gains confidence; every rule it applies must trace to a KB entry or a base-branch rule file, never to the PR under review - a PR does not write the rules that judge it. Each pass is a read-only subagent with role `worker` from `.claude/roles.yaml`, spawned with the §13 directive and the block below. All passes run in parallel. Do not tell a pass what the others found.

Merge by root cause: same path within three lines, or the same claim. Record `found_by` for each merged candidate. Agreement between passes is a hint to look harder, not evidence. It never raises `confidence` by itself.

### Confidence bands and the declined ledger (Step 4)

Band every merged candidate; the band is an output label, never a drop rule:

- `confidence >= 80` - confirmed band, reviewed as before.
- `confidence 50-79` - suggestion band. Report it as a suggestion; never delete it and never downgrade it to a vague question.
- `confidence < 50` - declined band. The candidate does not vanish: it takes one declined-ledger line (claim plus why it was dropped) in the Step 4c record, and Step 6 renders that ledger.

The sweep's output is candidates, not verdicts: it may report below the Prove-it bar, and Step 4 applies that bar. `would-fix` - would the reviewer actually want to fix this now - is an exit ordering for the report, not an entry gate: it sorts findings and suggestions, it never decides what survives. A deep dive that overturns the sweep's verdict records its own declined-ledger line. Drop reasons that repeat across PRs (a class of nit this repo treats as convention, for example) become candidates for the KB's not-a-problem-here list through the normal KB write gate, and the next sweep reads them back as confidence suppressors.

### Behavior Delta (Step 2.6, before the passes)

For each changed public symbol, write a row: trigger, old behavior, new behavior, who is affected. Then list at most five risk hypotheses, each as `[high|medium|low] claim -> the one check that would settle it`. Write `none` when the change carries no identifiable risk. Do not invent a risk to fill the list. Passes 3 and 4 receive the table and the hypotheses.

### Pass directive (append after the §13 block)

```text
Report a defect only if you can state a concrete trigger: the input or state, the
code path with file:line, and the wrong result. If you cannot, do not report it.

Do not speculate that this change may break other code. Name the specific affected
file and call path, or drop the point. For another repo, cite repo:path:line from the
contract-edge JSON or from a file you opened.

Report only code this change introduced or modified. A deleted line is context only.
Skip anything a formatter or linter in this repo already enforces. A rule pack bullet
with an exception is not a finding when the exception applies.

Review every changed file in your slice on its own. Reading an implementation file
does not cover its interface, config, test, or i18n counterpart. Return the list of
paths you covered and the list you did not.

Prefer no finding over a weak one. For each finding return: path:line, claim, trigger
scenario, evidence (file:line), and what you could not verify.
```

### Prove-it gate (Step 4)

A candidate with `kind: issue` and `confidence >= 50` needs one more field in the Step 4c record, `Trigger scenario`: the input or state, the path with `file:line`, and the observable wrong result. The main thread opens those lines and checks the scenario itself. It does not copy the agent's wording. A scenario that cannot be written, or that the code contradicts, moves the candidate to `question` or drops it.

### Protected subjects

These categories are where a wrongly dropped finding costs most and where a reviewer's confidence that "the runtime handles it" is least reliable: null dereference and bounds, concurrency and ordering, declaration or contract consistency, a behavior or compatibility change (a field, status, default, or error path the old code produced), and a parameter the function accepts and never uses.

A doubt pass or a trace may not remove a candidate on a protected subject on inference alone. It can lower it to `question (needs-answer)` and keep it visible. Only a single diff line that literally contradicts the claim, with no chain of reasoning, removes it.

## 11. Diff-First Investigation

Reusable directive for PR-review code investigation - referenced by `/nase:discuss-pr` and `/nase:address-comments`, and inlined (compact form) into any `Explore` agent they spawn for PR code investigation, because a spawned subagent does not load this doc. Distinct from §2 (which verifies the *scope of findings*); this governs *how you investigate*.

Review investigation is **diff-first**: start from the diff and a specific question, `rg`/`glob` to narrow **before** reading, read exact line ranges, and batch discovery searches before file reads. This is diff-**first**, not diff-**only** - widen deliberately by the rules below, never by default.

- **Narrow before read.** Form the specific question the diff raises, then `rg`/`glob` to locate; do not read whole files or scan neighboring directories to "get oriented". Batch the discovery searches, then read the exact ranges they point to.
- **Failed-search recovery (bounded).** If an `rg`/`glob` returns nothing or errors, retry **once** using the changed symbol or path from the diff. If that also finds nothing, mark the concern evidence-missing / ask the author. Never guess neighboring paths and never fall into repeated broad sweeps - that is the exploration-loop failure mode.
- **Positive widening rule.** Widen beyond the diff only to a contract the changed hunk itself evidences - a caller of a changed public symbol, an imported config key, a schema field, a deployment contract - and cite the diff→widen linkage. Absent such a signal, stay in the diff.
- **Activation-PR carve-out.** For a §10 / Step 5a activation-PR candidate (last PR in a multi-PR migration, small diff / large blast radius), the activation transition **is** the diff-evidenced contract: enumerate every newly-live entry point and its load-bearing auth/scope/test path. Do not widen to dormant or unrelated migration components - the broad walk is bounded to what this PR activates.

## 12. Trace-Shape Self-Check

A short self-check on *how* the investigation ran - applied by **the agent that did the investigation, before it emits findings** (its own search sequence is in its own context). For a spawned `Explore` agent this rides in the spawn prompt as a pre-return self-check; the main thread never sees a subagent's trace, so this is **not** a fresh-context-verifier gate. It is behavior-shaping self-check guidance, not a scored gate.

Before returning findings, confirm:

- **Narrowed, not widened** - investigation started from the diff + a specific question and narrowed with `rg`/`glob`, rather than reading broadly to orient.
- **Batched discovery** - discovery searches ran before file reads, not interleaved read-by-read.
- **Diff-anchored** - every read traces back to the diff or a hunk-evidenced contract (positive widening rule), not a guessed path.
- **Recovered without guessing** - any failed search was retried once with the changed symbol/path, then abandoned to evidence-missing - no neighboring-path guessing.

A "widen-first / path-guessing" trace is a **WEAK** signal even when the final finding looked right: it means the finding survived a noisy process and the next one may not.

## 13. Spawn Directive (copy verbatim)

A spawned subagent does not load this doc, so §11 and §12 have to travel inside the spawn prompt. Paraphrasing them at each spawn site is what let three call sites drift apart. Copy this block verbatim into every `Explore` / investigator prompt spawned for PR code investigation, then append the agent's specific question:

```text
Investigate diff-first. Start from the diff and the specific question below. Use rg/glob
to narrow BEFORE reading; batch the discovery searches, then read only the exact line
ranges they point at. Do not read whole files or scan neighboring directories to orient.

Widen beyond the diff only to a contract the changed hunk itself evidences - a caller of
a changed public symbol, an imported config key, a schema field, a deployment contract -
and cite the diff-to-widen link. Absent that signal, stay in the diff.

If a search returns nothing or errors, retry ONCE with the changed symbol or path from
the diff. If that also finds nothing, report evidence-missing. Never guess neighboring
paths and never fall back to broad sweeps.

When the claim rests on a pinned action, template, or dependency, verify it at the exact
revision actually consumed (tag/SHA/version), not the source repo's default branch.

Before returning findings, self-check your own trace and say which of these hold:
narrowed not widened; batched discovery before file reads; every read traces back to the
diff or a hunk-evidenced contract; any failed search recovered without path-guessing.
Flag your own result WEAK if the trace was widen-first or path-guessing.

Report: the concrete code path, whether the concern is confirmed or refuted, and
evidence as file:line.
```
