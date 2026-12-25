# Discuss PR Output

## Contents

- Step 6 - Present findings and open discussion
- Sense Check
- Step 6.5 - Stage 2: automatic additional deep dives
- Step 7 - Stage 3: draft automatically
- Step 8 - Stage 4: choose the state and submit (one gate)
- Step 8.5 - KB capture
- Step 9 - Stage 5: completion message
- Error Handling
- KB capture after the run
- Notes
- Final - Daily Log

Read this file only when /nase:discuss-pr reaches Step 6. It owns the user-visible review report, automatic additional deep dives, automatic drafting, the single submission gate, completion message, KB handoff, and daily log. Steps 6-6.5 are investigation-only; all external writes go through the `external-write-action.py` manifest gate per the command's standing invariants.

## Step 6 - Present findings and open discussion

**Mandatory de-duplication filter (apply before presenting):** map each candidate finding against the existing comment set already fetched in Step 2; do not re-fetch. Drop candidates whose `(file, line, claim)` overlaps an existing open or resolved thread from a human or bot reviewer. If every candidate drops out, output `0 inline + 0 top-level` and state that prior reviewers already covered the diff.

Run `python3 .claude/scripts/review_evidence.py "$REVIEW_DIR/record.json"` before presentation and again after Step 6.5 on the current head. Treat errors as unverified and stop draft generation. If the head changed, refresh the inputs and repeat the review. Resolve the returned IDs against Step 4c privately.

**Output discipline:** chat only, no report file. The narrative/skeleton split is the entrypoint's Discipline block; it applies to every render below without restating.

Order in chat:
1. Summary line - counts per severity/disposition + dropped count
2. Problem framing table with rows: `Problem`, `Larger context`, `Core change`, `Verdict`
3. **Sense Check block** (from Step 2.6) - four-pillar table
4. Risk map - selected specialist list + one-line reason for any skipped optional specialist, then one line each for the review tier and passes run, ledger coverage (`{reviewed}/{total}`, skipped count), dossier sources used (with any `not queried`), and the contract-edge result (repos scanned, symbols with hits, or `no contract surface`)
5. **Verification block** (from Step 5.5) - recommended bar + PR-description plan status
6. PR Quality Scorecard (table below)
7. Separate **Verified** from **Pending verification**. Group by severity/disposition, show confidence separately. For each pending lead give its reason and a specific next check. Keep it out of external titles, verdict claims, questions and drafts. Count dropped and refuted items separately.
8. Triage classifications from Step 3 - if any unresolved comments existed
9. Inline open questions - one bullet each for domain inputs code tracing cannot answer.
10. **Declined ledger** - one line per dropped candidate (claim plus why it was dropped), from the Step 4c record; chat-only, and its convention-shaped reasons feed the pattern ledger at Step 8.5.
11. `## Unconfirmed` - one line per pending lead from item 7 and per other claim labelled `unconfirmed:`, or `None`. Always present and chat-only.

Render the eleven items as one block and continue through the automatic traces and drafts in the same turn. Step 8 owns the submission question.

### Sense Check block

Render after Problem framing, before Risk map. Always present even when every pillar passes - this is the explicit "did you actually check the four things" surface.

```
## Sense Check
| Pillar | Status | Evidence |
|---|---|---|
| Scope vs Jira/description | ✅/⚠️/❌ | IN-#### AC fully covered by diff; or PR body claim {X} matches files {a,b,c}; or Jira fetch skipped: MCP unreachable |
| Rationale | ✅/⚠️ | why-now traceable to {trigger}; alternative {A} considered, rejected because {reason} |
| Out-of-scope | ✅/⚠️ | diff confined to {N} files in scope; or drive-by edit at {file:line} |
| Tests | ✅/⚠️/❌ | plan present + L1/L2 covered; or gap at {layer} |
```

### Verification block

Render after summary, before scorecard. Shape follows `verification-matrix.md §5`.

If §2 produced no rows (pure docs / comments-only change), omit the entire block.

### PR Quality Scorecard

Rate each dimension 1-5 from diff/tests/PR description. One phrase per row; average rounded.

| Dimension | Score | Justification |
|------|------|------|
| Problem fit | N/5 | clarity of intent and whether the implementation solves it |
| Logic | N/5 | correctness of branches, state, contracts, and edge cases |
| Design | N/5 | simplicity, local patterns, abstraction quality, maintainability |
| Code quality | N/5 | naming, conventions, cleanliness |
| Tests | N/5 | coverage, case quality, edge cases; recommended verification bar met (see Step 5.5); PR-description test plan present |
| Security | N/5 | input validation, auth, no leaked secrets |
| PR hygiene | N/5 | description clarity, size, commit quality |
| **Overall** | **N/5** | **one-sentence verdict** |

Score guide: 5 exemplary, 4 solid, 3 adequate, 2 needs work, 1 significant gaps. N/A dimensions excluded.

**Do not blend spec-fit into a code-quality average.** A failing **Problem fit** (implements the wrong thing / doesn't solve the stated problem) is not offset by high Logic/Design/Code-quality - a PR can be clean *and* wrong (adapted from `mattpocock/skills → code-review` two-axis "never pick a cross-axis winner"). The **Overall** verdict must state a low Problem-fit explicitly rather than averaging it away; when spec-fit and code-quality diverge, name both in the one-sentence verdict.

**Internal only - never post this scorecard to GitHub.** It is a reader-facing verdict surface: no later step consumes it. The review state at Step 8 is decided by blocking / needs-answer counts alone, so a low score never gates a submission and a high one never excuses a blocking finding.

---

**Summary line** - one line showing severity/disposition counts and how many were dropped:
```
Found: {N} critical, {N} high, {N} medium, {N} low; {N} blocking, {N} non-blocking, {N} needs-answer ({N} dropped)
```

**Findings - group by severity/disposition.** Confidence is displayed separately and never determines the group. Within a severity group, order by would-fix - would the reviewer actually want to fix this now - then by category: bugs → security → architecture → testability → other. The 50-79 confidence band renders in its own suggestion section; a banded candidate is never silently dropped or downgraded to a vague question. Put optional comments in their own section so a confidence-95 nit never appears as Critical.

```
### Critical
- [confidence 95] **Bug** · `issue (blocking)` · `path/to/file.ts:42` - description...

### High
- [confidence 85] **Security** · `issue (blocking)` · `path/to/api.ts:18` - description...

### Medium / Low
- [confidence 87] **Architecture** · `issue (non-blocking)` · `path/to/service.ts:100` - description...

### Needs answer
- [confidence 72] **Question** · `question (needs-answer)` · `path/to/handler.ts:55` - description...

### Suggestions and nits (non-blocking)
- [confidence 94] **Nit** · `nit (non-blocking)` · `path/to/model.ts:12` - description...
```

For each candidate include:
- Confidence score as evidence certainty: `[confidence 87]`
- Severity, kind, and disposition from the private outgoing-comment record
- Category tag in bold: `**Bug**`, `**Security**`, `**Architecture**`, `**Testability**`
- File and approximate line (English, paste-ready)
- One-sentence description with consequence if unfixed
- Evidence source (e.g. "confirmed via code trace through DashboardService.cs:332", "confirmed via Confluence AS tracker", "introduced in {pr_ref}")
- For deep-dived findings: a brief summary of what was traced and what was found (1-2 sentences - enough to show the work, not a full report)
- For `nit (non-blocking)`: safe, concise summaries of PR introduction, project authority or concrete benefit, and the formatter/linter check.
- For `issue (blocking)`: safe, concise `Concrete failure:` and `Why merge must wait:` summaries. Keep the rest of the private record private.

---

## Step 6.5 - Stage 2: automatic additional deep dives

Deep diving is automatic - do not ask the user whether to trace. Step 5 already auto-traced the findings whose confidence depends on behavior outside the diff; this step sweeps up the remaining trace-worthy items and resolves them before drafting so the review lands with evidence, not open guesses.

Collect remaining trace-worthy items:
- Confidence 50-79 candidates where more context could confirm or drop them
- `needs-answer` questions that code, tests, config, history, or available docs may still answer
- Open questions that COULD be answered by code but weren't critical enough to auto-trace
- Cross-file consistency checks worth validating

If none, say "No additional deep-dive candidates - auto-dive covered everything." and proceed to Step 7.

Otherwise auto-run the traces - no `AskUserQuestion`. Rank the candidates by how much a trace could move the verdict and spawn Explore agents (role `worker` per `.claude/roles.yaml` - the trace-role receipt covers Step 5b only, so 6.5 stays `worker`; `.claude/docs/model-routing.md` → Precedence says which model an unrouted spawn runs on) for the top items in parallel (cap at 4 to bound cost; if more remain, note the ones you deferred and why). Use the same pattern as Step 5b: each spawn prompt carries `.claude/docs/pr-review-verification.md` §13 copied verbatim. Update findings with the evidence returned, reprint `## Unconfirmed` if the traces changed it, then proceed to Step 7.

## Step 7 - Stage 3: draft automatically

There is no pre-draft question. Drafting inline comments is local and private - it writes nothing to GitHub - so asking permission to draft costs a round trip and buys no safety. Produce the drafts (format below) for every finding that survives the outgoing gate, render them in the report, and continue into Step 8 in the same turn.

- If nothing survives, say "No inline drafts." and still continue into Step 8 with `comments: []`. A review with no inline comment still has a verdict (approve, or one concrete reason it cannot yet), so the zero-draft path reuses the recommended-state table and the one gate. Step 3 batched reactions/replies the user agreed to still go through their own gates.
- Chat-only delivery is a Step 8 answer ("Keep in chat"), not a Step 7 mode.
- Do not ask the terminology question here. Step 8's `AskUserQuestion` carries it when `.claude/docs/terminology-discovery.md` produced candidates, so the run still asks once.

**Before drafting, run the trace-shape self-check** (`.claude/docs/pr-review-verification.md` §12) on your own main-thread investigation (Steps 4–5d): did it narrow before reading, batch discovery, stay diff-anchored, and recover from failed searches without path-guessing? Downgrade any finding that survived only a widen-first / path-guessing trace to WEAK and re-verify it before including it in the draft.

Then enforce the outgoing-comment research gate from Step 4c. Every draft must have a complete private record, a current diff coordinate, and a `Publish decision: draft`. Drop candidates with missing evidence, unresolved coordinates, duplicate root causes, sensitive evidence that cannot be safely summarized, or a kind-specific gate failure.

Only for the returned `draft_ids`, add `public` entries keyed by ID containing `inline` and a safe, one-sentence `summary` of that finding. Rerun the script. Show only its ordered `drafts`. It checks the actual diff coordinates and runs `citation-validator.py` on the text separately. Fix or drop unsafe and unresolved citations, then recompute. A valid file length alone cannot establish a hunk or a behavior. See `.claude/docs/citation-validator.md` for exit semantics.

Continue straight to Step 8 with the surviving drafts. **Draft format** (used by both the posted review and the chat-only path):

- **Voice profile**: before drafting, follow `.claude/docs/voice-profile-routing.md` with `surface=github-review-comment`; read `workspace/communication-style.md` for high-stakes or ambiguous comments. Keep no-blame phrasing, soft prefix when disagreeing with senior reviewers (`"Thanks for the suggestions. I agree with them. 😊 However, ..."`), and no AI-flavor fillers. Also honor `CLAUDE.md → Code Review` - don't over-escalate severity, prefer measured assessments.
- **No intent-label prefix.** The chat report already carries `kind` and `disposition`; opening the posted comment with `nit (non-blocking):` or `question (needs-answer):` spends the first line restating a classification the author cannot act on. Severity lives in the review state and in how the comment reads, not in a tag. Start on the claim itself. (The `github-review-comment` capsule points here for this rule; everything else about length, anchoring, and tone is the capsule's and is not restated below.)
- **Ship the claim, not your homework.** Post the minimum an author needs to verify the finding and fix it: what is wrong, the one or two references that make it checkable, and the fix direction. Corroborating evidence you gathered while convincing *yourself* - a second confirming source, an upstream cross-check, a correction to the PR description - belongs in the chat report. It reads as thoroughness while writing and as a wall of text on arrival, and it buries the sentence the author actually needs. Hold it in reserve for a reply if they push back.
- **Two sentences, roughly 60 words.** Sentence count alone is a weak guard - two 55-word sentences are still a wall. If the draft runs long, the fix is almost always cutting a supporting citation, not compressing grammar.
- Cluster repeated instances into one representative comment and mention sibling occurrences briefly. A nit is always non-blocking regardless of confidence.
- Keep the private record private. Include only the minimum safe evidence needed for the author; never include secrets, credentials, unredacted scanner matches, private document excerpts, or unnecessary internal URLs.
- For findings that went through `pr-review-verification.md` §7 (citation/triage verification of a bot claim): append one short line with the verification command + result (e.g. `shellcheck exited 0 on this file`) so the author can audit instead of re-litigating
- **Language:** `output:` value from `workspace/config.md` (drafts are paste-ready for GitHub)

**Worked example** - the same finding, over-packed and then shipped:

Too long (117 words; three citations, a PR-body correction, and an upstream cross-check the author does not need in order to act):

> issue (non-blocking): `fieldType: "percentage"` here pairs with a `100.0 *` scale, but the repo's only other percentage measures (`JOBS.SUCCESS_RATE`, `JOBS.FAULTED_RATE`) and the canonical example in `docs/data-model-spec.md` all emit a `1.0 *` fraction, and the FE has one formatter per `fieldType` - so one of the two families renders 100x off. LookerML splits them the same way (`views/jobs.view.lkml:506` is `percent_2` on a fraction, `views/queue_queueevent1_queueevent2.view.lkml:12` is `decimal_2` on a pre-multiplied value); note its sql at line 13 is `100.0 * n / NULLIF(d, 0)`, identical to ours rather than the `n / d * 100` the PR body describes, so `1.0 * ...` keeps the convention without giving up integer-division safety.

Shipped (62 words; same claim, same fix, one citation that settles it):

> `fieldType: "percentage"` with a `100.0 *` scale renders 100x off - `JOBS.SUCCESS_RATE`, `JOBS.FAULTED_RATE` and the example at `docs/data-model-spec.md:133` all pair `percentage` with a `1.0 *` fraction, and the FE has one formatter per `fieldType`. Suggest `1.0 * ${QUEUEITEMS.FIRST_PASS_COUNT} / NULLIF(${QUEUEITEMS.TRANSACTION_COUNT}, 0)` - the leading float is what avoids integer division, not the `100`.

The LookerML cross-check and the PR-body correction are still worth having; they go in the chat report, and into a thread reply if the author disagrees.

```
**File:** `path/to/file.ts` line <N>
<comment text>
```

## Step 8 - Stage 4: choose the state and submit (one gate)

Always enter, including when Step 7 left zero drafts (`comments: []`). There is exactly one gate: it shows the review payload, the state, and the ownership consequence at once, so the run never asks a question whose answer is already implied by the payload it is about to show.

**Ownership check:** compare `viewerLogin` from the Step 2 `review-context` JSON against the PR `user.login`. Do not make a fresh `gh api user` call - it rode along in that batch precisely so the write boundary does not add a serial round trip.

- If the PR is not the user's, the submission notifies the author. Do not ask a separate confirmation: the gate question names `@author` and its recommended option says the write notifies them.
- If the PR is self-authored, GitHub does not allow the author to approve it. Never recommend or submit `APPROVE`; `COMMENT` is the only posting state. State the hypothetical merge verdict in chat instead of trying to encode it as an approval. With zero inline drafts there is nothing to post at all: state the verdict in chat only and write nothing to GitHub. Source: [GitHub required-review documentation](https://docs.github.com/en/pull-requests/how-tos/review-pull-requests/approving-a-pull-request-with-required-reviews).

**Determine the recommended state** for a non-owned PR mechanically:

| Condition | Recommended state |
|---|---|
| No blocking issue and no `needs-answer`; non-blocking issues, suggestions, or nits may remain | `APPROVE` |
| A material `question (needs-answer)` prevents an approval verdict, but no must-not-merge issue is confirmed | `COMMENT` |
| At least one confirmed `issue (blocking)` has a `must_not_merge_reason` and no safe defer | `REQUEST_CHANGES` |

`APPROVE` remains the default when the PR is mergeable, including LGTM-with-nits. Required-check failures alone do not create an inline comment or change the review state; branch protection owns that gate unless the failure exposes a separate validated code defect. The status is still reported: show `ci.required`, `ci.nonRequired`, `mergeStateStatus`, and `isDraft` from the Step 2 JSON in the gate display, and cite them in the body sentence when they are the decisive evidence. An `unknown` status is shown as unknown.

**Cannot-approve conditions (any number of drafts):** the table above applies unchanged, with one extra rule for `APPROVE`. Recommend `COMMENT` instead when any of these holds, and name that one reason in the body: the PR is a draft, `refsResolved` or `headMatchesPr` is false, coverage is partial (`changedFilesOmitted` > 0 not recovered), the size gate warned and the review was not split, an open prerequisite PR, or an external target the diff assumes that Step 2.5 found absent.

`REQUEST_CHANGES` is exceptional. It requires a PR-introduced issue with confidence ≥ 80, a concrete failure or binding-policy violation, no safe follow-up path, and an explicit must-not-merge reason. It is not limited to already-observed production incidents: confirmed acceptance-criteria failure, compile/build break, security/privacy/data-integrity violation, public-contract break, or unsafe deploy/migration/rollback may qualify. Missing tests alone do not.

Eligible states for a non-owned PR: `APPROVE` only when there is no blocking issue and no `needs-answer`; `COMMENT` only when there is no blocking issue; `REQUEST_CHANGES` only when a confirmed `issue (blocking)` has a `must_not_merge_reason` and no safe defer. For a self-authored PR, `COMMENT` is the only eligible state. With one of the cannot-approve reasons above, `APPROVE` is not eligible.

Use the returned `eligible` states. A pending material premise precludes approval and never supplies a blocking reason. When no publishable finding supports the verdict, record an independent `assessment` with the eligible `event`, a one-sentence safe `summary`, and nonempty `sources` naming verified observations behind that sentence. For COMMENT, describe only the verified coverage gap. Without a safe independent statement, keep the verdict in chat and do not prepare a write.

**Build the recommended payload, then ask once.** Build the options from eligible states only: prepare the manifest for the recommended state and show it - `jq . "$MANIFEST"`, the body, the inline-comment count (possibly 0), and the one-line check status from the gate display - immediately before the question. Then make one `AskUserQuestion` call with at most four options: the recommended state, the next eligible state when one exists, keep in chat, discard. A third eligible state is reachable under Other. Carry the terminology question from `.claude/docs/terminology-discovery.md` as a second `questions` entry in the same call when it produced candidates, so the run still asks once. A zero-draft Step 8 carries it the same way; on a self-authored zero-draft PR there is no submission gate, so ask it alone.

**KB question.** Run Step 8.5 Build before the question. When it kept at least one candidate, add one more `questions` entry to the same call: header `KB write`, `multiSelect: true`, one option per candidate (at most 4; with one candidate, add a `None` option so the entry has two), label `{fact|pattern}: {topic}`, description `{target KB file} - {content} - evidence {path:line or link}`. `{content}` is the exact one-line claim that will be written; the KB entry built from it may restate the candidate's fields but may not add a claim the user did not see. With no candidate there is no KB entry. On a self-authored zero-draft PR, ask the KB entry alone, together with the terminology entry when it exists. The KB answer is independent of the submission answer, except `Discard`: it ends the flow and skips Step 8.5 Apply.

```
Question: "Submit this review on {owner}/{repo}#{number} as {RECOMMENDED}? {N} inline comments plus the body shown above.{ PR is @author's - this notifies them.}"
Header: "Submit review"
Options (single-select):
- "{RECOMMENDED} (Recommended)" - submits the payload shown above, manifest {short hash}
- "{NEXT_ELIGIBLE}" - rebuilds the same body and comments under that state, shows the new payload, and asks you to confirm it once
- "Keep in chat" - no write; I render the drafts for you to paste manually
- "Discard" - no write; end the flow
```

Drop the `{NEXT_ELIGIBLE}` option when there is no second eligible state. For a non-owned PR with a confirmed blocking issue, `REQUEST_CHANGES` is the only submission state; keep-in-chat and discard are not submissions, so they stay available. For a self-authored PR, offer `COMMENT`, keep in chat, and discard.

**Submit sequence** once the user answers - one payload-bound `external-write-action.py` manifest for the whole review (a GitHub review with inline comments and a state is a single POST). Never run a raw `gh api` mutation.

- Picking the recommended state approves the manifest already shown: authorize and execute it without another question.
- Picking a different state changes the payload, so it needs its own approval: rebuild the payload with that `event`, show the new manifest and body, and ask one confirmation naming the new state. Do not execute the manifest the user did not see.
- Keep in chat / discard: render the drafts (or not) and end; no manifest is authorized, and the manifest prepared for the shown payload is abandoned unspent.
- Recompute state eligibility from the confirmed findings immediately before building the payload shown above. If the recommended state is no longer eligible, do not build or authorize a manifest; present the changed evidence and ask again.
- Body: exactly one sentence in every state. No What section, axes table, scorecard, Checked, Out of scope, or tl;dr; the scorecard stays chat-only. The sentence carries concrete evidence and a SHA or `path:line` when one exists.
  - Zero inline, `COMMENT`: exactly one concrete reason the PR cannot be approved yet, for example: "Not approving yet because the PR can merge today but the new command is not in the CLI catalog snapshot, so every command in the skill fails."
  - Zero inline, `APPROVE`: the decisive evidence, for example: "Every command and flag matches the SDK source at the head SHA, and Required checks are green."
  - With inline comments: one sentence that summarizes the review without repeating the inline content. For `REQUEST_CHANGES`, it names the confirmed must-not-merge concern. For `COMMENT`, it names the unresolved question or missing evidence without calling it blocking.
- Inline comments: post the drafts verbatim - the Step 7 **Draft format** rules (no label prefix, ~60 words, supporting evidence held back for chat) plus the `github-review-comment` capsule are the posting contract, not a drafting-only style. Use `output:` language and the voice profile per `.claude/docs/voice-profile-routing.md` with `surface=github-review-comment`. Each needs `path` and `line` (or `start_line`+`line` for a range); use `side: "RIGHT"` for the PR head.
- The private payload snippet, the before/after-gate marker, and the reactions/replies/resolve mechanics live in `.claude/docs/discuss-pr-submit.md`; read it before building the manifest. The gate itself stays in this file.

## Step 8.5 - KB capture

Two classes of knowledge reach the KB on two paths. A **fact** (a repo invariant or contract, a decision the author, Jira, Confluence, or Slack explained, a "tried X, failed because Y" record) goes through a per-review kb-intake queue file in this run. A **pattern** (a confirmed finding whose root cause is a repeatable rule for this repo, class `finding`, or a declined-ledger reason that states a repo convention, class `convention`) is counted in `workspace/stats/review-patterns.jsonl` and is offered only on a second, distinct PR of the same repo. A PR never writes the rules that judge it: every KB write happens after the Step 8 answer, and a pattern first seen here can only enter the KB on a later PR.

**Build** runs before the Step 8 question, in the Steps 6-8 turn:

1. Fact candidates. Look only at state the run already holds: dossier `constraint` rows used by a finding or the review frame, observations behind confirmed findings that state a repo invariant or contract, author or thread answers and Jira/Confluence/Slack decisions in the dossier, and a validate verdict or real-run failure. Keep a candidate only when it fills Non-obvious, Trigger, and Evidence (`.claude/docs/kb-intake.md -> Candidate format`) and passes the recovery-cost gate (`.claude/docs/kb-write-routing.md -> Shared admission contract`). Apply the `[CONFIDENTIAL]` guard (`.claude/docs/confidential-marker.md`). Never copy a secret, a token, or a private Confluence excerpt; Evidence cites the link or `path:line`, not the text.
2. Pattern candidates. Write a one-line `rule` for each confirmed finding with a repeatable root cause and each declined-ledger reason that states a convention. Write it as plain prose with no backtick, `$`, or single quote, because the rule comes from PR text and goes into a shell command. Run `python3 .claude/scripts/review-pattern-ledger.py list --repo {owner}/{repo}` first and reuse an existing `key` whose `rule` states the same convention; create a new key only when none matches. Then run `python3 .claude/scripts/review-pattern-ledger.py check --repo {owner}/{repo} --pr {number} --key ...` for every pattern key. A key with `would_promote: true` becomes a KB candidate of class `pattern`; its Evidence lists every PR in `prs_before` plus this one.
3. Cap. Keep at most 4 candidates for the question, in this order: facts that state a constraint or contract a later change could break, explained decisions, failure records, promotable patterns. Ties keep the order they were found. Report the rest in the KB line as `skipped: cap`. A promotable key cut here was never shown, so Apply records it with a plain `seen`.

Carry the result in `kb_candidates` and `pattern_keys` (entrypoint State contract), so Apply works from the list the user saw.

**Apply** runs after the Step 8 submit sequence has finished, including any extra confirmation for a non-recommended state, and before Step 9 in the same turn. A failed GitHub write does not block it, because KB capture does not depend on the post.

1. Append the approved candidates (facts and promoted patterns) to `workspace/tmp/kb-intake-{YYYY-MM-DD}-pr-{owner}-{repo}-{number}.md` in the kb-intake Candidate format, creating the file if it is missing, with `Source: discuss-pr - {owner}/{repo}#{number}, {YYYY-MM-DD}, {PR URL}`. Lowercase the name and keep only `[a-z0-9-]` in `{owner}` and `{repo}`. The `kb-intake-` prefix keeps the file safe from `tmp-prune.py` and visible to any later drain.
2. Call the Skill tool for `nase:kb-update` with `--approved-intake {that path}` (`.claude/docs/kb-intake.md -> Pre-approved drain`).
3. Unless the answer was `Discard`, run `python3 .claude/scripts/review-pattern-ledger.py record --repo {owner}/{repo} --pr {number} --key {key} --class {class} --rule '{rule}'` for every pattern from Build step 2. Keep the rule in single quotes, never double quotes, because `$(...)` and backticks expand there and run as the user. Add `--promoted` only for a key whose candidate kb-update reports as applied, and `--declined` for a promotable key the user left unticked. A promotable key that was approved but not applied (dropped by a gate, left in the queue for a question, or kb-update failed) gets a plain `seen`, so it stays open. Recording is ledger bookkeeping, not a KB write.
4. Unapproved candidates are not queued, because the user said no.

A nonzero exit from `review-pattern-ledger.py` or a `nase:kb-update` failure never blocks the review, the submission, or Step 9. Skip the failed part, report it in the KB line (for example `patterns: ledger error (exit 1)`), and leave any queue file in place for the next drain.

## Step 9 - Stage 5: completion message

Reached after Step 8 - submitted, kept in chat, or discarded. Emit a single chat block:

```
✅ Submitted.

- Review: <full review URL, e.g. https://github.com/owner/repo/pull/N#pullrequestreview-XXXXXX>
- State: <APPROVE | COMMENT | REQUEST_CHANGES>
- Inline comments: <N>
- Reactions: <N>  (omit line if 0)
- Replies: <N>    (omit line if 0)
- KB: {n} written ({file}: {topic}; ...); {m} skipped ({topic}: {gate or reason}; ...); patterns {k} recorded, {p} promoted
- Daily log: <appended | skipped>
```

When nothing was written, the block is the same minus the `Review`, `State`, `Reactions`, and `Replies` lines, and the headline states the outcome instead - "💬 Kept in chat - the verdict and {N} inline drafts above." (a self-authored PR with no drafts gets the verdict in chat the same way) or "🚫 Discarded - nothing was posted."

The `KB:` line is printed on every run that reaches Step 9. With nothing to report it reads `KB: none ({reason})`, where the reason is `no candidate`, `discarded`, or `declined at Step 8`.

Get the review URL from the execute response (`html_url`, or build `https://github.com/<owner>/<repo>/pull/<N>#pullrequestreview-<id>` from the returned `id`). If a write partially failed (review submitted but a reaction failed), use ⚠️ instead of ✅ and list the failures explicitly.

## Error Handling

- **Auth failure** (`gh` not authenticated or 403): report the error and stop - do not retry or guess credentials.
- **Private repo / 404**: verify the repo exists and the user has access. Suggest `gh auth status` if unclear.
- **Rate limit (HTTP 429)**: wait and retry once. If still limited, report and stop.

## KB capture after the run

Knowledge confirmed later in the conversation, for example an author reply after Step 9, is appended as a candidate to the shared daily queue `workspace/tmp/kb-intake-{YYYY-MM-DD}.md` with `Source: discuss-pr - {owner}/{repo}#{number}, {YYYY-MM-DD}, {PR URL}`. It is never written to the KB directly. The next `/nase:kb-update` or `/nase:wrap-up` drains it under the normal approval gate.

## Notes

- Always confirm feature flag scope issues against product docs (Confluence) before flagging - what looks like a missing path may be intentionally out of scope
- Git history agent is often the most valuable - prior PR comments on the same files frequently repeat
- Skip your own findings for anything already raised in existing comments
- Next-step hint at end of flow: if the PR is the user's own, suggest `/nase:address-comments <PR-URL>`. If the PR is someone else's, drop that suggestion entirely or suggest `/nase:request-review` if drafts went out. Never blanket-suggest `/nase:address-comments` on PRs the user does not own.

## Final - Daily Log

Append to daily log following `.claude/docs/daily-log-format.md` (tag: `review`). Runs at the end of every invocation regardless of whether a review was submitted, so a "Keep in chat" or "Discard" exit still gets a one-line entry. When Step 8 submitted a review, its `Daily log:` field reports the actual outcome (`appended` / `skipped`) and the log line names the state.

Log: `{repo}#{number} - {N} files, {N} issues ({categories})[, review: {STATE}]; kb: {n} written, {m} skipped, {p} promoted; key: {1-line summary}`
