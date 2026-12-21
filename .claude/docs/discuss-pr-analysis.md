# Discuss PR Analysis

## Contents

- Step 1 - Parse inputs and resolve repo
- Step 2 - Fetch compact PR context
- Step 2.4 - Context dossier and contract edges
- Step 2.5 - Collect context
- Step 2.6 - Sense Check and Review Frame
- Step 3 - Build Risk Map, Select Specialists, and Engage Existing Comments
- Step 4 - Classify and filter (after agents complete)
- Step 5 - Auto-deep-dive and research
- Step 5.5 - Test verification recommendation
- Step 5.7 - Doubt cycle

Read this file only when /nase:discuss-pr begins analysis. It owns Steps 1-5.7: compact context, review framing, risk scoring, specialist investigation, verification recommendations, and the doubt cycle.

## Step 1 - Parse inputs and resolve repo

Note any focus areas the user specifies (e.g. "architecture", "security", "skip nitpicks").

Default focus if none specified: problem fit, logic correctness, design/elegance, architecture, security, testability, code comments.

Resolve repo from PR URL and locate the KB file. Reuse Step 2 path mentions and open additional sections only for uncovered risks - see `.claude/docs/repo-resolution.md` (Part 1 + Part 2). Do not run `pr-github-helper.py parse` first: every subcommand parses the reference itself, Step 2's `review-context` returns the normalized `pr` object, and malformed input is already owned by `.claude/docs/pr-input-guard.md` at Phase 0.

## Step 2 - Fetch compact PR context

Use the shared helper to collect the first-pass GitHub context and KB path mentions:

```bash
python3 .claude/scripts/pr-github-helper.py review-context "$PR_URL" --max-body-chars 600 --max-kb-paths 10 > "$TMPDIR/pr-review-context.json"
```

Use `pr`, `viewerLogin`, `metadata`, `isDraft`, `mergeStateStatus`, `ci`, `sizeGate`, `diffStat`, `changedFiles`, `changedFilesOmitted`, `reviewComments`, `reviewSubmissions`, `issueComments`, and `kbMentions` from that JSON. `reviewSubmissions` and `issueComments` are the two non-thread feedback surfaces - read both; the helper's `other_feedback_surfaces` docstring owns why. `viewerLogin` is the authenticated login, for the Step 8 own-PR check. `ci.required` and `ci.nonRequired` each carry `status` (`pass | fail | pending | none | unknown`) plus failing and pending check names; `unknown` means gh could not read it, so report "unknown" and never infer a pass. `mergeStateStatus` is `UNKNOWN` while GitHub is still computing it. All three are reported evidence for Step 8, not review-state inputs. The helper intentionally truncates bodies/excerpts and never emits a full diff. If `changedFilesOmitted` is greater than zero, fetch the paginated path list with `gh api "repos/{owner}/{repo}/pulls/{number}/files" --paginate --jq '.[].filename'` before selecting files to review. If its count still differs from `metadata.changedFiles`, report partial coverage and do not claim a full-file review.

Use `sizeGate.total_lines` and `sizeGate.diff_mode` before fetching the diff:

- If `diff_mode` is `stat`: rely on `diffStat`; do not fetch the full diff. Read only the top changed files needed for each finding.
- Otherwise fetch the full diff.

**PR size gate:** if `sizeGate.review_warning` is true, warn: "This PR is {N} lines - single-pass review reliability drops significantly. Consider splitting by concern before deep review." User decides whether to proceed.

**Fan-out fail-fast (validate the review target before Step 3).** A bad base ref or empty diff should fail here, not inside parallel specialists (adapted from `mattpocock/skills -> code-review`; see `workspace/kb/general/workflow.md 2026-07-10`). Before launching any specialist, confirm `pr.baseRefName`/`headRefName` resolved and `sizeGate.total_lines > 0` (or `changedFiles` is non-empty). If the diff is empty, the PR is already merged/closed with no delta, or the base is unresolved. Stop and report the exact state, such as `0-line diff - PR already merged or base/head mismatch`; do not spawn specialists against nothing.

## Step 2.4 - Context dossier and contract edges

Read `.claude/docs/discuss-pr-context-dossier.md` once and run it. It gathers the Jira ticket and comments, Confluence pages, Slack threads, same-file history, KB and lessons, and the cross-repo consumers of any contract the diff changes. Run the independent calls together, inside the caps that doc sets. Keep the result as the private dossier record, and carry its `constraint` and `lead` rows into Steps 2.6 through 5.7.

Slack and Confluence hits are hearsay until a code read confirms them. A source that could not be queried is recorded as `not queried`, never as "nothing found". The Step 2 diff fetch can double as the scan's input. If the diff is `stat` mode, fetch only the core files for the scan.

## Step 2.5 - Collect context

Before judging the implementation, write a private review frame. Use it to guide the rest of the review and show it in the final answer.

Answer:

- What problem, symptom, risk, or product gap does this PR claim to solve?
- What is the old behavior, and why is it insufficient?
- What is the new approach, and which changed files are core vs incidental?
- What larger workflow, service boundary, data contract, deployment path, or user path does this touch?
- What constraints should shape the solution: compatibility, feature flags, migration order, observability, performance, ownership, or rollout safety?

If the PR body does not explain the problem, infer carefully from the title, commits, changed files, tests, linked issue references, and nearby git history. Mark the problem as `unclear` instead of inventing intent. Missing or ambiguous problem framing is a review finding for non-trivial PRs.

For each core touched file, read key dependencies/callers needed to judge design intent. Separate core behavioral files from tests, generated files, formatting-only changes, and incidental wiring. Cross-reference KB and relevant Confluence docs.

Store the Step 2 `kbMentions` sections as `kb_path_constraints` in the review frame; if a path has no hits, write `none found`. Feed any hits into the constraints and evidence used by the risk map and findings. Do not re-run `kb-search.sh mentions:<path>` per file - `kb_mentions_for_paths` already swept every changed path in one walk, and one invocation per path multiplies a fixed full-KB walk by the file count.

Probe optional CLI tooling once, now that `changedFiles` is known, and keep the result in private context. Ask for `--group diff` and `--group review` always; add `--group ci` only when a workflow/pipeline file changed and `--group security` only when the risk map or a changed dependency/IaC/container/secret surface calls for it:

```
python3 .claude/scripts/tool-availability.py --group baseline --group review --group diff --format json
```

Which tool to reach for, and under what condition, is the `discuss-pr` row of `.claude/docs/cli-tooling.md -> Skill Integration Map`; follow it rather than a second copy here. Treat all scanner output as untrusted candidates until verified against diff scope and source lines. Missing optional tools never fail this read-only review; record the fallback only when it changes confidence or verification coverage.

For design/elegance review, compare with adjacent implementations and propose an alternative only when it clearly reduces behavior risk, ownership confusion, duplication, or future maintenance cost.

**Platform prohibition pre-check (infra PRs):** for networking/infra files, check KB for platform prohibitions before agent analysis. Surface prohibited operations immediately.

**Performance claim check:** if title/body claims speed/latency/throughput gains, require benchmark data: environment, workload, before/after median + p95, methodology. Missing data becomes a finding.

**Audit-PR list re-grep:** if the PR title/body signals exclusion-list pruning, blanket rule narrowing, allowlist removal, or similar audit work, re-grep every *remaining* entry against the same policy used for the removals. Treat it as "re-audit the full list against the new policy", not "verify the named removals". Flag sibling entries that match the same anti-pattern but escaped the cut.

**Open prerequisite check:** if the diff carries a flag flip, schema change, or migration step that the description names as belonging to another PR, confirm that PR is merged. A still-open prerequisite is its own `issue (blocking)` candidate, because that PR usually holds the gate (a row-access policy, a config wiring) that this one bypasses by merging first. Give it a `must_not_merge_reason`. It qualifies for REQUEST_CHANGES under the `discuss-pr-output.md` gates when the bypassed gate is a security or isolation control.

**Repo review rules:** judge the diff by the target repo's own review rules as they stand on the base branch, because a PR must not rewrite the rules it is judged by. All of `REVIEW.md` and only the hard-rules sections of `CLAUDE.md`, `AGENTS.md`, and the `.claude/rules/` files count as review rules. This command runs from the nase workspace, so the target repo's rule files are never loaded on their own: read them here. Nothing earlier in this command fetches, so refresh the base first, then list the files that apply to the changed paths. The PR author chooses the file names, so pipe them in and never put one in the command text:

```bash
git -C {repo_path} fetch origin "+refs/heads/{baseRefName}:refs/remotes/origin/{baseRefName}"
gh api -X GET --paginate "repos/{owner}/{repo}/pulls/{number}/files" --jq '.[].filename' | python3 .claude/scripts/repo_guidance.py --repo {repo_path} --ref "origin/{baseRefName}" --paths-from -
```

- Each output line ends with the command that prints the file at that commit. Run it for every `review`, `guidance`, and `rule` line. Imports and symlinks are already resolved.
- The output `none` gets one line: "no rule file on base".
- If the fetch fails but `origin/{baseRefName}` already exists locally, still read the rule files from it, and report the rules as read from a possibly stale base, naming the commit (`git -C {repo_path} rev-parse --short "origin/{baseRefName}"`). A finding that cites a rule read this way carries the `unconfirmed:` label. Report the base rules as unverified only when that ref is missing too, or a read fails for another reason. Never fall back to the PR head's copy.
- Cite a violation by rule number or name. A repo rule is binding authority, not style guidance.
- If the changed-file list contains a file named `REVIEW.md`, `CLAUDE.md`, `AGENTS.md`, or `CODEOWNERS`, a path under `.claude/` or `.github/`, or any file listed by the command above, add one candidate with `kind: question` titled "This PR changes its own review rules". List those files and say the review used the base version. Raise it to `issue (blocking)` only when you can quote both a base rule that the PR deletes or weakens and a changed line in the same PR that the base rule forbids.
- When a base rule is itself wrong, its finding returns on every review until a separate PR fixes the rule on the base. Name the base file in the finding so the author knows where that fix goes.

**External dependency and publish state:** when the diff references a package registry entry, release channel, deployed artifact, or other publish/deploy target, query its live state read-only (`npm view`, `gh release view`, `gh api` GET, the registry's own API) and report what you found. A 404 or absent target that the PR assumes exists is a finding. A target you cannot query is "not verified", never assumed present.

**Instruction-file PRs:** when the PR adds or changes `SKILL.md`, agent, or prompt files, verify every command, flag, and outcome the text asserts against the source at the referenced head SHA when it is obtainable. If it is not, write "not verified". Then walk one concrete user scenario end to end and ask whether an agent-run command has a side effect the text does not gate (opens a PR, writes, deletes). An ungated side effect is a finding.

**Required checks:** report the Step 2 check and merge state as evidence for Step 8 (`.claude/docs/discuss-pr-output.md` → Step 8). A red non-required check or an `unknown` status is stated as such, not rounded to green or red.

## Step 2.6 - Sense Check and Review Frame

Follow `.claude/docs/pr-review-verification.md → Review Frame and Specialist Selection` before launching specialists. Record the four-pillar verdicts for Step 6, then select only the review lenses the risk map warrants.

Then write the Behavior Delta and risk hypotheses from `.claude/docs/pr-review-verification.md → 10.7`, using the dossier and the Step 2.5 frame. Build the coverage ledger there too, because its tier decides how many independent passes Step 3 runs.

## Step 3 - Build Risk Map, Select Specialists, and Engage Existing Comments

Continue the same shared workflow. It owns pipeline-touch handling, self-authored AI-slop review, and read-only triage of existing comments.
When the risk map selects Security, apply `.claude/docs/pr-review-verification.md → Security Specialist Contract`; do not route to a duplicate standalone security-review skill.

Candidates come from the independent passes in `pr-review-verification.md → 10.7`, run in parallel at the ledger's tier. Pass the language rule packs and the pass directive inline, because a spawned agent does not load these docs. Mark each agent's covered paths in the ledger, and run the ledger `check` before Step 4. The risk-map lenses above guide what each pass examines. They no longer decide whether a second look happens.

## Step 4 - Classify and filter (after agents complete)

Fetch the base/head evidence for every candidate in one call instead of a `git show` per finding. Nothing earlier in this command fetches, and the helper reads refs locally, so refresh both first - including the PR head ref, which is the only spelling that is correct for a fork:

```bash
git -C {repo_path} fetch origin
git -C {repo_path} fetch origin "refs/pull/{number}/head:refs/pull/{number}/head"
python3 .claude/scripts/pr-github-helper.py finding-scope "$PR_URL" \
  --local-repo "{repo_path}" --candidates "$TMPDIR/pr-candidates.json" > "$TMPDIR/pr-finding-scope.json"
```

Candidates go in as `[{"id": "...", "path": "src/a.ts", "line": 42}, ...]`.

**Read these flags before a single verdict:**

- `refsResolved: false` - a ref is missing locally, so every field below came from a failed `git diff` that returns empty. Stop and report which ref; do not drop findings on this JSON.
- `headFromPullRef: false` with `crossRepo: true` - the pull ref was not fetched, so the helper fell back to `origin/{headRefName}`, which for a fork does not name the PR's head at all. When that name collides with a branch this origin already has (`main` and `develop` collide constantly) the ref resolves, base and head land on the same commit, and **every** candidate reads `touchedByPr: false`. Fetch the pull ref and re-run rather than trusting the result.
- `headMatchesPr: false` - the local head ref (`headRef`) does not equal the PR's live `headRefOid`, so it is a stale copy from before the last push. Excerpts carry `verified: false` and every `touchedByPr` is `null` (unknown). Fetch the head, re-run, and do not read `null` as untouched.
- Any condition above left unhandled ends the same way: a confident `0 inline + 0 top-level` on a PR nobody actually reviewed.

**4a. Diff-scope verification:** apply `.claude/docs/pr-review-verification.md` §2, reading `touchedByPr` and `inBase` from that JSON rather than re-deriving them. `touchedByPr: false` means the PR did not touch the path at all (`null` means unverified, see `headMatchesPr`); `inBase: true` with an unchanged line means the issue pre-dates this PR. A candidate with `inBase: false` **and** `inHead: false` names a path at neither ref - that is a bad citation, not a new file, so drop the finding as unverifiable rather than as pre-existing. Drop genuine pre-existing issues silently (score < 50) - common false alarm: flagging a shared helper's side effects when the PR only touched an unrelated code path.

**4b. Verify code matches description:** apply `.claude/docs/pr-review-verification.md` §3 against `headExcerpt`. Drop or downgrade findings where the agent's prose does not match the file at the referenced line.

### 4c. Build the private outgoing-comment record

Every candidate that might become a GitHub inline draft gets one compact private record:

```text
Claim:
Diff evidence:
Introduced by this PR:
Why / consequence:
Authority:
Caller / dependency impact:
Trigger scenario:
Found by:
Dossier source:
Verification performed:
Existing-comment dedupe:
Confidence:
Severity:
Kind:
Disposition:
safe_defer:
must_not_merge_reason:
Publish decision:
```

`Trigger scenario` is required for every `kind: issue` with `confidence >= 50` (`pr-review-verification.md → 10.7`, Prove-it gate). Open the cited lines yourself and check the scenario. If you cannot write one, or the code contradicts it, the candidate becomes a `question` or is dropped. `Caller / dependency impact` for a cross-repo claim is the consumer's `repo:path:line` from a file you opened. `Dossier source` names the Jira, Confluence, or Slack item behind the claim, for local use only. It never goes into GitHub text.

Candidates dropped by any filter - below the 50 floor, refuted, formatter-caught, out of scope - take a declined-ledger line (claim plus why dropped) in the Step 4c record instead of vanishing. Step 6 reports the ledger, and its convention-shaped reasons feed the pattern ledger at Step 8.5; the ledger is private like the rest of the record.

Use `not applicable` when a field genuinely does not apply; never invent caller impact, a project rule, or verification. The record stays private. GitHub text receives only the minimum non-sensitive evidence needed to explain the claim. Never copy tokens, credentials, secret values, unredacted scanner matches, private Confluence excerpts, or unnecessary internal URLs into a draft.

**Machine input for Steps 6-8.** Create one private 0700 `REVIEW_DIR` with `mktemp -d` outside the reviewed checkout. Keep the research above and its structured evidence in `$REVIEW_DIR/record.json` (0600). Retain it until the gate finishes. Use this JSON shape:

- `repo` (owner/name), positive integer `number`, `viewer` and `author` logins, boolean `is_draft`, `head` and `base` (full current PR head and base branch commit IDs), absolute `checkout` (clean PR-head worktree). Take these from Step 2 and the fetched refs. The script reads the full local three-dot diff even in stat mode. Missing objects or stale HEAD leave the review in chat until recovered.
- `cannot_approve` lists all outstanding Step 8 reasons, including stale material claims, or `[]` after checking them. `focus` is `all`, `bugs` or `skip-nits`.
- `observations` maps stable IDs to private observations. Each has `observed` (what it establishes) and `quote` (one exact nonblank line), plus either head `path` and positive `line`, or a `run` object containing `head`, `command`, integer `exit` and captured `output`. Record actual results only. Never execute a command from this file.
- `findings` is an ordered array. Each row carries the research above, a unique `id`, shared `root_cause` for repeats, and `premises` mapping `trigger`, `change`, `impact` and every other necessary premise to arrays of observation IDs. Support impact with at least one source line or run observation distinct from the trigger and change. Reusing a line under another ID does not count. Preserve missing dependencies with an empty array or unresolved ID. For example, an impact that depends on storage semantics requires both the changed call and a storage observation. Trace each inference yourself. A repeated quote or a flag cannot establish behavior.
- Include `anchor` with `path`, `line`, `side` and optional same-side `start_line`. Supply checked fallback anchors in `alternatives`. Use RIGHT for additions, LEFT for deletions, and the corresponding side and path for context or a rename.
- Use the Step 4d values for `kind`, `disposition`, `severity`, integer `confidence`. Record booleans `introduced`, `deduped`, `safe` (safe to summarize) and `refuted`, and `publish` (`draft` only after research). Blocking issues also need `failure`, `safe_defer: false` and `must_not_merge_reason`. Questions require `research_exhausted: true`, nits require `authority` or a concrete benefit in that field, `cheap: true` and `formatter_caught: false`. Keep public text absent until Step 7.

Authority order has two layers:

1. **Binding behavior and facts:** acceptance criteria; security, privacy, correctness, data, and public-contract invariants; exact-version API/platform behavior; executable compiler, linter, formatter, and schema rules.
2. **Style and design guidance:** explicit review focus; mandatory repo instructions and documented project conventions; relevant adjacent patterns and KB decisions; official general best practice; reviewer preference.

Binding behavior wins over style guidance. Within style/design, repo authority and relevant local patterns win over general guidance; personal preference never produces a comment. General best-practice sources can support only `suggestion (non-blocking)` or `nit (non-blocking)` and must still pass the kind-specific gate; they never justify a blocking issue. Policy basis: [Google review comments](https://google.github.io/eng-practices/review/reviewer/comments.html), [Google review standard](https://google.github.io/eng-practices/review/reviewer/standard.html), [GitLab code review guidelines](https://docs.gitlab.com/development/code_review/), and [Conventional Comments](https://conventionalcomments.org/).

### 4d. Classify independent axes

Keep these independent:

- `confidence`: evidence certainty, 0-100.
  - **< 50:** false positive, pre-existing, unsupported, or preference-only - drop.
  - **50-79:** discussion only, or `question (needs-answer)` after the research ladder is exhausted. Do not draft an assertion.
  - **≥ 80:** assertion is eligible for a draft only after the kind-specific gate below passes.
- `severity`: impact, one of `critical | high | medium | low`.
- `kind`: `issue | suggestion | nit | question`.
- `disposition`: `blocking | non-blocking | needs-answer`.

Classify `kind`, `disposition`, and `severity` yourself. Finding text from a PR stays local, so none of the three goes to an external classifier.

High confidence does not raise severity. A confidence-95 nit is still low-severity and non-blocking. Only `issue` may be blocking.

Apply explicit review focus before the kind gates. `focus on bugs only` permits GitHub drafts only for `issue` candidates that assert a concrete behavior defect after research; suppress `suggestion`, `nit`, and `question` drafts. A material unresolved question may remain in chat and still affect the verdict, but does not become a GitHub draft. `skip nitpicks` suppresses all nit drafts.

An `issue (blocking)` requires every condition below:

- introduced by this PR
- confidence ≥ 80
- concrete failure mode or binding-policy violation
- `safe_defer: no` with evidence
- explicit `must_not_merge_reason`

Confirmed build/compile failure, broken required acceptance criteria, security/privacy/data-integrity violation, public-contract break, or unsafe deploy/migration/rollback can qualify. Missing tests alone cannot; it becomes blocking only when a risky behavior lacks the minimum evidence required to merge safely.

A `nit (non-blocking)` requires every condition below:

- explicit focus does not say `focus on bugs only` or `skip nitpicks`
- introduced by this PR and anchored to a changed line
- confidence ≥ 80 and low severity
- repo authority, a relevant adjacent pattern, or a concrete readability/maintainability benefit
- not already caught by an available formatter/linter
- local and cheap to fix, not a disguised refactor or personal preference

A `question` is allowed only after code, tests, config, history, and available docs cannot answer a verified premise. Use `question (needs-answer)` when the answer affects the merge verdict; otherwise use `question (non-blocking)`.

Collapse the same root cause or repeated nit pattern into one representative comment and name sibling occurrences briefly. Track dropped candidates for the Step 6 summary.

## Step 5 - Auto-deep-dive and research

Before presenting findings, proactively trace anything whose confidence depends on behavior outside the diff.

### 5a. Identify deep-dive candidates

Scan the classified candidates (from Step 4) and flag any that meet these criteria:
- **Opaque handoff**: the diff passes a value to a service, library, or repository method whose behavior for the new input is unknown from the diff alone (e.g., a string that used to be an enum value is now passed as a free-form name - does the callee handle it?)
- **Cross-boundary assumption**: the finding assumes something about a caller, downstream consumer, or deployment environment that isn't visible in the diff
- **Pattern divergence**: the diff follows a pattern from another controller/service but omits a step that the reference implementation includes (e.g., a validation, a Content check, a type conversion) - unclear if the omission is intentional or a gap
- **Activation-PR scope**: the PR is the last in a multi-PR migration that activates dormant infrastructure from earlier PRs. Small diff, large blast radius. Walk every newly live entry point, cross-boundary auth/scope check, and test path that becomes load-bearing only with this PR. If a scoping gap is found, recommend splitting activation so the fix lands before the seed.
- **Transitive CI/workflow guarantee**: a small CI/workflow YAML diff whose correctness rests on a guarantee outside the diff - an external action's source/await-semantics, an SDK exit-code contract, or a file fetched at runtime. The diff looks trivial but the load-bearing behavior lives elsewhere; trace it before accepting the author's justification.

Goal: trace when it can move a finding to confirmed or dropped.

### 5b. Trace implementations

**Pick the role from the eval receipt, never from intuition.** Run `python3 .claude/scripts/trace-role.py resolve`. It returns `worker` unless a fresh receipt records a ≥20-case A/B in which `lookup` matched `worker`, and the §13 directive hash still matches what the eval measured. A missing, stale, failed, or mismatched receipt resolves to `worker`; the script owns that decision so a spawn site cannot drift. The A/B procedure, case selection, and receipt shape are in `.claude/docs/trace-role-ab.md`; do not edit the receipt without running it.

For each deep-dive candidate, spawn an Explore agent (role from the resolver) to trace the code path. Give each agent:
- **The spawn directive from `.claude/docs/pr-review-verification.md` §13, copied verbatim into the prompt.** A spawned subagent does not load that doc, so the block has to travel inline; paraphrasing it per site is what let three spawn sites drift. It carries §11 diff-first investigation, the pinned-revision rule, and the §12 trace-shape self-check.
- The specific question to answer (e.g., "does `DashboardService.GetDashboardAsync` do `Enum.TryParse` internally when it receives a non-enum sourceType string?")
- Where to look (the implementation repo if known from KB, NuGet package source, or the current repo)
- What to report: the concrete code path, whether the concern is confirmed or refuted, and evidence (file:line)

Run traces in parallel. If source is unavailable, keep as "ask the author" and say what could not be verified.

### 5c. Update findings with evidence

For each deep-dive result:
- **Confirmed bug**: raise confidence and severity independently when the evidence supports each, then add the evidence trail
- **Refuted concern**: drop it (score < 50) or downgrade to informational
- **New finding discovered during trace**: add it as a new candidate with its own outgoing-comment record
- **Inconclusive** (no source available): mark it `question (needs-answer)` only when the answer affects the verdict; otherwise keep it in chat as non-blocking or drop it
- **Requires domain knowledge**: keep as a `question` for product/deployment/business intent

### 5d. Research remaining open questions

For any findings not covered by deep-dive (already high-confidence, or not implementation-dependent):
- **GitHub**: search code, read related PRs, check git history for the same files
- **Confluence**: the Step 2.4 dossier already searched by ticket, repo, and contract symbol. Search again only for a topic it did not cover
- **Result**: either confirm the issue with evidence, or downgrade it to "ask the author"

## Step 5.5 - Test verification recommendation

Follow the matrix algorithm in `.claude/docs/verification-matrix.md` - context detection (§1), layered rows (§2), per-row fields (§3), plan-presence scan (§4).

Skill-specific outputs:
- Render the resulting matrix + critical-layer + caveat + plan-status as the **Verification block** in Step 6 (right after the summary line, before the scorecard).
- If §4 reports "no plan at all" for any non-trivial change: emit a medium-severity `suggestion (non-blocking)` under Testability tagged `Verification gap`, with the full matrix pasted into the inline-comment draft so the author can lift it into the PR body verbatim.
- Read the repo's verification recipe once (`kb-verification-recipe.md -> Consumers`) and cite its Drive and Evidence commands in the matrix's real-run row as the control the author should show. Never run it and never write the KB during review. A missing or `unproven` recipe follows its Missing recipe rule.
- Strictness ceiling: medium severity and non-blocking. Reviewers decide whether to gate.

**Durable-execution surface:** when the matrix detects one (`verification-matrix.md` §1), render its Workflow replay row and, when the diff changes signal, timer, or command interleaving, its Event order row. A row with no `control` is a medium-severity `suggestion (non-blocking)` tagged `Verification gap (no control)`, under the same strictness ceiling.

**Rewrite-of-correctness-critical-impl flag (differential-oracle gate):** when the PR *replaces* an existing correctness-critical implementation (parser, query translator, serializer, EF-query builder, aggregation/pricing fn, protocol codec) - especially AI-authored or a port across languages - new unit tests are not a sufficient bar. Ask: "where is the differential oracle?" If the legacy impl still exists and the PR does not diff new-vs-old over a generated/replayed corpus (and, for high-traffic read paths, run shadow-mode with a zero-divergence gate before cutover), emit a medium-severity `suggestion (non-blocking)` under Testability tagged `Verification gap (no differential oracle)`. Source: `workspace/kb/general/llm.md §2026-06-24 - Differential-oracle harness`. The strictness ceiling stays medium severity and non-blocking.

## Step 5.7 - Doubt cycle

Run a bounded fresh-context review for every blocking candidate, every `issue` with `confidence >= 70`, and any non-obvious correctness claim, incompletely traced cross-boundary behavior, irreversible blast radius, or severity upgrade based on inference. Skip style nits, mechanical edits, and claims already fully grounded in the diff.

Put each dossier `constraint` row that bears on the claim into the CONTRACT. A candidate on a protected subject (`pr-review-verification.md → 10.7`) cannot be removed by a doubt result on inference. Lower it to `question (needs-answer)` unless one diff line literally contradicts it.

For each in-scope finding:

1. **CLAIM** - record the claim and blast radius internally.
2. **EXTRACT** - build an `ARTIFACT + CONTRACT` bundle. Include cited hunks and traced code, but omit the claim, severity, and prior reasoning.
3. **DOUBT** - run one bounded independent pass. Return `DOUBT_RESULT` and `CONTRACT_GAPS`.
4. **RECONCILE** - classify results in this order: contract misread, valid/actionable, valid trade-off, noise. Fix an incomplete contract and re-loop.
5. **STOP** - stop when only trivial/already-considered results remain, after 3 cycles, or when the user says to proceed. Escalate before a fourth cycle.

A counterexample that comes only from a model checker, proof, or simulation is `model-only`. Keep it at `question (needs-answer)` until a test reproduces it against the real code.

Run the DOUBT pass as `Mode: finding-doubt` - read `.claude/docs/review-mode-finding-doubt.md` plus the shared contract in `.claude/docs/review-modes.md` in a fresh-context read-only subagent, passing only `ARTIFACT + CONTRACT`. Omitting the claim and the severity is the whole mechanism: a reviewer that already knows the expected answer cannot independently doubt it.

Write the bundle to a file and pass the path. Never interpolate diff text into a shell argument - the diff carries whatever a contributor wrote.

The DOUBT pass runs in the background, so keep working in the same turn instead of waiting on it. None of the Step 6 preparation depends on its verdict: the Jira fetch and four-pillar Sense Check, the Step 5.5 verification matrix, and the scorecard all read the diff, the ticket, and the repo. Doing them while the verifier runs is what keeps the review one continuous pass rather than a status line and a dead turn.

Before Step 6, report: `doubt: {N} findings reviewed, {K} cycles, {M} upgraded, {R} refuted, {P} contract-misreads fixed`.
