# Skill Authoring Contract - Shared Reference

## Contents

- Scope
- 1. Language (chat output)
- 2. External mutation = explicit gate
- 2.5. Durable workspace writes = staged + drift-checked
- 3. ADO CLI doctrine
- 4. Git safety
- 5. AskUserQuestion discipline
- 6. Bash hygiene
- 7. Subagent context isolation
- 8. Anti-overlap rule ("Saying yes = saying no")
- 9. Output discipline (delegated)
- 10. Skill-invocation error handling
- 11. Authoring self-review: failure modes & invocation cost (advisory)
- 12. Context budgets and progressive disclosure
- Review-enforced doctrine rules
- CI
- Editing this doc

Hard rules every `/nase:*` (and `/nase:workspace:*`) skill MUST follow. Companion to `.claude/docs/skill-contract.md` (output discipline). This doc covers **behavior**.

Skim once before authoring; treat as binding when editing skill files.

## Scope

This contract applies to nase **slash-commands** (`.claude/commands/nase/*.md`, `.claude/commands/nase/workspace/*.md` synced from `workspace/skills/*.md`). It does **not** govern Anthropic Agent Skills (`~/.claude/skills/{name}/SKILL.md`) - those follow the Agent Skills open standard at agentskills.io. If you author both kinds in the same PR, treat them as separate contracts.

---

## 1. Language (chat output)

`session-start.sh` puts the configured `conversation:` and `output:` values into the session context; `.claude/docs/language-config.md` owns how to apply them. A skill carries no preflight step and does not restate those rules. It states only its own language rule, such as which artifact follows `output:` or which labels stay English.

Skills that also write to external systems (PR / Slack / Jira / Confluence) use **both** `conversation:` AND `output:` and route per channel.

CI check: `tests/py/test_doctrine_security.py` (the hook emits the configured values, hard fail) and `tests/hooks/test-session-start-language.sh`.

---

## 2. External mutation = explicit gate

Every Slack / Jira / Confluence / GitHub / ADO / cloud-resource mutation MUST go through one of:
- Draft-first (`slack_send_message_draft`, `workspace/tmp/{name}.md` for Confluence, draft PR)
- `AskUserQuestion` immediately before the mutation call, showing the concrete payload

No "I'll just transition this ticket without asking" exemptions - Jira-In-Progress is a notification + watcher event too. Slack is absolute: NEVER call `slack_send_message`, always `_draft`.

Reference `.claude/docs/external-mutation-policy.md` from any mutation-capable skill (one-line pointer near the top).

Enforced in review (formerly the doctrine script's W1 warning).

---

## 2.5. Durable workspace writes = staged + drift-checked

Any skill that writes durable local workspace state MUST reference `.claude/docs/workspace-write-guard.md` near the top and use `.claude/scripts/workspace-write-guard.py` for full-file durable writes unless it is using a documented append-only exception. Follow this flow:
- Read existing target mtime/hash before drafting
- Stage the proposed output under `workspace/tmp/`. With `--receipt`, first check that the target still has that mtime/hash, because a receipt catches only later edits
- Run the helper with `--receipt`, or record the staged SHA-256 it returns
- Show a diff or planned-path preview before applying
- Pass that receipt, or the target mtime/hash and staged SHA-256, to the apply command
- Apply only the documented target

This applies to `workspace/kb/**`, `workspace/tasks/**`, `workspace/skills/**`, `workspace/efforts/**`, `workspace/journals/**`, `workspace/logs/**`, `workspace/context.md`, and `workspace/communication-style.md`. Append-only daily logs, journals, and JSONL stats may use the documented append-only exception, but must still keep writes narrow.

Enforced in review (formerly doctrine D10); the guard script's own contract is tested by its suites.

Auto-write modes (`--auto`, `--auto-accept`, or command-owned automatic writes)
may skip human confirmation only. They must never skip final drift checks.

---

## 3. ADO CLI doctrine

Per `feedback_ado-az-cli-only.md`: all Azure DevOps interactions use `az` CLI. Never `curl -u ":$ADO_PAT"` or similar PAT-bearing curl invocations.

- Read queries: `az pipelines runs list/show`, `az pipelines build show`, `az pipelines variable list`
- Non-CLI verbs (cancel, post with nested JSON, timeline): `az rest --method <verb> --uri ...` - still reuses `az login`, no PAT env vars
- Auth failures: tell the user to `az login`, do not fall back to curl

Enforced in review (formerly doctrine D1): a PAT-bearing `curl` in a skill is a blocking review comment.

---

## 4. Git safety

- Never push directly to `main`/`master`/`develop`/`release/*` (`block-dangerous-git.sh` enforces; do not bypass with `--no-verify`)
- New work goes on a feature branch in a worktree (`workspace/tmp/worktrees/{repo}-{suffix}/`)
- Default branch must be clean before worktree creation; otherwise ask first
- Force-push only with `--force-with-lease`, and only after warning the user
- Per `feedback_detached-head-worktree-push.md`: if the branch is checked out elsewhere, work on detached HEAD and push `HEAD:branch`

---

## 5. AskUserQuestion discipline

- Batch related questions into a single `AskUserQuestion` call (`questions` array). Multi-screen prompt sequences for the same decision are a token-burn anti-pattern.
- Show the **concrete payload** in the question prompt - Jira transition target, Confluence diff, ADO `templateParameters`, PR title+body. Generic "should we proceed?" is not a gate.
- After the gate fires, ACT immediately on the answer - do not wait for an additional confirmation turn.
- **Recommendation first.** The first option is the default the skill already applied, with ` (Recommended)` appended and a `description` that gives the evidence or principle behind that choice. Remaining options state their trade-off. Never ask without an opinion: a question with no recommendation hands the user work the skill was supposed to do. The harness adds "Other" as the free-form escape. The one partial exception is the `/nase:brainstorm` Pick checkpoint: when the declared exit is 2 or 3, the options keep a blind neutral order and the recommendation arrives as a block after the table (the command's `## Notes` gives the reason); at a declared Exit 1 Recommendation first applies.
- **Record what the answer changed.** A skill whose answers alter a durable artifact appends a `### Resolved Decisions` block to it - columns `#`, `Question`, `Decision`, `Applied to` - and keeps the table cumulative across runs. Without it a later reader cannot tell an auto-selected default from a human call.
- Order a large batch by load-bearingness: security, data-loss, irreversibility, and cross-team coordination first.

---

## 6. Bash hygiene

- Quote `$VAR` expansions when they may contain paths or whitespace: `"$LOG_FILES"` not `$LOG_FILES`
- For lists of paths, prefer arrays over space-separated strings; if you must use a string, pipe through `xargs -0` or `read -r -a arr`
- Use `set -euo pipefail` in long scripts; `set -uo pipefail` if a non-zero exit code is part of the contract somewhere
- Guard `$()` substitution failures with `|| { echo "ERROR: ..." >&2; return 1; }` when downstream depends on the value being non-empty
- `gh api --paginate -q 'length'` emits per-page lengths - sum via `awk '{s+=$1} END {print s}'` or use `jq -s 'add | length'`
- Verify `command -v` before invoking optional binaries (`gh`, `az`, `7z`)
- Follow `.claude/docs/cli-tooling.md` before adding a new optional CLI dependency to a skill; prefer `.claude/scripts/tool-availability.py` for machine-local probes and keep missing optional tools warning-only unless the current workflow cannot produce reliable evidence without them

---

## 7. Subagent context isolation

Subagents spawned via `/team` or `Agent` do NOT inherit the calling session's context. If the subagent needs:
- Research findings → derive a path-safe slug for branch/repo identifiers, write to `workspace/tmp/{skill}-{slug}.md`, and pass the path in the prompt
- Repo build/test commands → include verbatim in the prompt (do not assume KB pre-loading)
- Conversation state → cannot inherit it; either send what's needed or restructure to keep the work in the caller

**Fresh context is the default.** Every dispatch site must say so explicitly ("start with a fresh context window"). Never reuse an agent across phases, tickets, or review-fix rounds - a reused agent carries its previous brief and silently turns the subagent into a fork of the parent. The merger subagent is the only documented exception.

After completion: read the artifact file back, then delete it (`workspace/tmp/` is not auto-cleaned).

---

## 8. Anti-overlap rule ("Saying yes = saying no")

`.claude/rules/workspace-maintenance.md` ("New skill proposals must answer...") applies at skill-creation time. Before authoring a new skill:

1. Grep existing trigger keywords across `.claude/commands/nase/*.md` + `workspace/skills/*.md` for overlap
2. Answer in your PR description: "what existing skill does this make redundant, and if none, why isn't this a flag on an existing one?"
3. Refuse to ship if two skills share >50% of their trigger surface - fold into a `--flag` instead

Counter-example: `/nase:learn` + `/nase:workspace:learn-with-exa` shipped with overlapping triggers ("learn", topic keywords) for 6 weeks before being folded into `/nase:learn --exa`. Don't repeat.

Rule 3 has no CI enforcement. `tests/check-skill-overlap.sh` prints a lexical
trigger-phrasing score and warns at >=12%, but it always exits 0 and its own output
says the signal does not replace semantic review, so treat it as a place to look,
never as a gate that would have stopped you.

A `pattern:` / `sub-patterns:` frontmatter key used to be required here to tag each
skill's team-architecture shape. It was retired: it changed no runtime behavior, no
renderer read it, and its stated value (being scannable across many skills) was
never realized, so it cost a required field plus a hard CI gate and bought nothing.
Describe the shape in the skill's own prose where a reader needs it.

---

## 9. Output discipline

The runtime rules - artifact/chat/verbose handling and `AskUserQuestion` batching - are canonical in `.claude/docs/skill-contract.md`; a running skill loads that, not this. What follows is the author-side half: the checklist to run against a skill body before shipping it, and the catalog examples to copy the shape from.

---

### Conformance checklist

- [ ] Final step writes to an explicit, documented file path.
- [ ] Final step echoes `Saved → {path}` + a bounded summary (≤ 5 lines, ≤ 80 chars each).
- [ ] No full-table / full-document echo in the default code path.
- [ ] `--verbose` branch (if present) is the only place an inline dump appears.
- [ ] Any user-facing decision points use a batched `AskUserQuestion`.
- [ ] Checkpoints are pushed right - evidence/codebase/KB lookups exhausted before the user is asked; nothing the codebase can answer becomes a checkpoint.
- [ ] Checkpoints present a decision-ready brief (what + why + link down), never the raw draft.
- [ ] Every shown command, pasted output, and quoted artifact is redacted before it reaches chat or a draft; loops run against environment variables rather than literal credentials.
- [ ] Cross-doc pointers into `workspace/...` use code-spans (`` `workspace/kb/general/workflow.md → Section` ``), not markdown links. Lychee CI runs with `--exclude-path workspace`, so md-links from `.claude/`, `CLAUDE.md`, or `README.md` into `workspace/` fail as "Cannot find file". Code-spans are inert for lychee. Pattern surfaced in a prior PR.

### Examples in the catalog

- `/nase:wrap-up` - full journal to `workspace/journals/{YYYY-MM-DD}.md`, chat gets 4-bullet highlights + closing block.
- `/nase:stats` - heatmap and counts to `workspace/stats/report-{YYYY-MM-DD}.md`, chat gets the top-line numbers.
- `/nase:stats skill-usage` - table to `workspace/stats/skill-usage-{YYYY-MM-DD}.md`, chat gets tier counts + top N.
- `/nase:recap` - recap to `workspace/recaps/{period}.md`, chat gets a one-paragraph wrap.

## 10. Skill-invocation error handling

When a skill chains other skills (`/nase:reflect`, `/nase:learn`, `/team`, etc.):
- Don't assume success - catch failure ("skill X not available", "tool returned error", "user cancelled")
- Set the per-step status to `failed` not `done`, continue to next step where safe
- Surface the failure once at the end (do not bury silently)

---

## 11. Authoring self-review - failure modes & invocation cost (advisory)

Judgment-based self-review checklist for new/edited skill bodies. **Advisory, not CI-gated** (these are inherently non-mechanical - detecting a no-op line or a backfiring prohibition needs a reader, not a grep). Source: `mattpocock/skills → writing-great-skills`; full KB context in `workspace/kb/general/workflow.md 2026-07-10`.

Root virtue: **predictability = the skill drives the same *process*, not the same output.** Cost/maintainability are symptoms of losing that, not competing goals.

Six failure modes to scan a draft for:
1. **Premature completion** - a step lets the agent stop early. Fix order: sharpen the step's completion criterion *first*; only then split to hide post-completion steps (hiding works only across a real context boundary, not an inline model-invoked call).
2. **Duplication** - the same meaning stated in two places. Single source of truth per meaning.
3. **Sediment** - stale layers left by edits. The default fate without active pruning.
4. **Sprawl** - too long even when every line is live. Cure is the information hierarchy / a split, not word-trimming.
5. **No-op** - a line the model already obeys by default. Test: *does it change behavior vs default?* "Be thorough" is a no-op; replace with a stronger leading word ("relentless"). Prune with the no-op test **per sentence in isolation - delete the whole sentence when it fails**, not trim words. Be aggressive.
6. **Negation** - a bare prohibition backfires ("don't think of an elephant"). Prompt the *positive* target instead; keep a ban only when the target is unphraseable positively, and still pair it with what-to-do.

### Read-tax discipline

A skill's resident cost is driven by which reference files it re-reads every run, not only by its body length. Three rules:

- **Inline the always-read core.** The minimal shapes/recipes nearly every run reads belong in the entrypoint body (or one `core-recipes.md` loaded once up front), not in per-topic files opened separately each run.
- **Lazy-gate heavyweights behind explicit triggers.** Large templates and phase-specific docs load only when a named condition holds (e.g. "target file absent"), never by default.
- **Read each reference at most once per run.** Do not re-open a recipe already applied.

When a skill or its shared docs grow expensive, measure Read% (reads / total tool calls) before trimming prose. The fix is usually inlining the hot core plus gating the cold tail, not word-trimming (cross-check the sprawl failure mode above).

Completion criteria have two axes: **clarity** (resists premature completion) + **demand** (sets legwork depth - an exhaustive "every modified model accounted for" beats "produce a change list"). Strongest criteria are both checkable and exhaustive.

**Invocation-by-cost** (reinforces §8 pattern + the two-tier taxonomy in `workflow.md`): model-invoked keeps a `description` and pays permanent **context load** (it sits in the window every turn) - pick it only when the agent or another skill must reach the skill on its own. User-invoked (`disable-model-invocation: true`) is zero context load but spends human **cognitive load** (someone must remember it exists). When user-invoked skills outgrow memory, add one router skill that names the others.

---

## 12. Context budgets and progressive disclosure

Treat the command body as a dispatcher: public interface, routing, mandatory safety/quality gates, and completion contract. Put deterministic parsing in scripts and branch-specific procedures, long examples, query recipes, and templates in direct references.

Hard budgets:

- every top-level core or workspace entrypoint: at most 250 lines and 12,000 bytes
- each description: at most 240 characters; the combined native + workspace catalog: at most 9,000 characters
- shared references: at most 500 lines; references over 100 lines include `## Contents`
- each core command's load: its entrypoint plus the `.claude/docs` files it names, where a doc named only as `` `{doc path} → Heading` `` counts only that section, stays under its ceiling in `.claude/skill-load-budget.json`. Name the section when a step needs only part of a doc. After an intended growth, run `python3 .claude/scripts/skill-load-budget.py write-baseline` and review the diff

Descriptions state capability plus concrete trigger/exclusion language. Do not summarize the workflow there; workflow summaries can override the more precise body and permanently consume routing context. Omit `when_to_use` when it only repeats `description`.

Keep execution-critical references one level from the entrypoint where practical. Avoid self-references and missing paths. Preserve safety, completion, and behavior gates when moving detail; context reduction is not permission to weaken results.

CI checks: `tests/scripts/test-command-skill-size-budget.sh`, `tests/scripts/test-skill-load-budget.sh` and `tests/check-shared-doc-refs.sh`.

## Review-enforced doctrine rules

The 1,197-line `tests/check-skill-doctrine.sh` was retired: only its
security-substantive rules kept CI enforcement, now in
`tests/py/test_doctrine_security.py`. The wording rules below live in their
governing documents; reviewers hold edits to them, and a change to one updates
its governing doc in the same PR.

- W1 (§2): mutation-capable skills reference `.claude/docs/external-mutation-policy.md`.
- D5: `pr-review-fix-verification.md`, `address-comments-delivery.md`, and
  `fsd-candidate-review.md` declare the verification gate unconditional; no
  Codex-provider wording residue anywhere.
- D10/D11 (§2.5): durable workspace writes carry the
  `workspace-write-guard.md` reference; auto-write modes skip confirmation,
  never final drift checks.
- D12: `/nase:today` keeps tech-digest optional and out of the action menu.
- D13: `workspace/tmp/` artifact paths derived from branch names use slugs.
- D15: critical KB-consuming workflows keep an explicit KB lookup marker
  (`repo-resolution.md`, `kb-domain-resolve.sh`, `nase-context-kb-researcher`,
  `workspace/kb/.domain-map.md`, ...).
- D20: `discuss-pr` and `address-comments` wire the diff-first directive and
  trace-shape self-check at their Explore spawn sites (§11-§13 of
  `pr-review-verification.md`), not just cite the doc.
- D21: `discuss-pr` keeps researched outgoing comments, explicit nits, and the
  exceptional `REQUEST_CHANGES` behavior (`discuss-pr-analysis.md`,
  `discuss-pr-output.md`).
- D22: KB writers reconcile current state in place; no placeholders, no dated
  refresh blocks, no heartbeat metadata (`kb-write-routing.md`, `kb-update.md`,
  `kb-template.md`, ...).
- D23: fsd, address-comments, and simplify write against
  `.claude/docs/code-comment-policy.md` (default to none, `comment_quality`
  gate, mandated-doc carve-out).
- D24/D25: pipeline phase numbers and `Step N` cross-references stay
  resolvable across entrypoint, Contents lists, and references.
- D26: feedback from an `untrusted`/`unknown` author is classified `ask-user`,
  never auto-accepted (`address-comments-analysis.md`).

## CI

`tests/py/test_doctrine_security.py` enforces the security-substantive rules mechanically: session-start language delivery (§1), `init.md` mkdir coverage for its stub writes, restore-workspace hardening, `kb-teamshare.md` import hardening (the import flow is agent-executed, so the assertion is on the procedure document), and command frontmatter schema (ASCII descriptions, allowed keys, argument-hint and when_to_use bounds). The context-budget checks enforce section 12. Run via `bash tests/check-all.sh` before pushing any skill change. Section 11 is advisory.

## Editing this doc

This is THE source of truth for skill authoring rules. When adding a new rule:
1. For a mechanically enforceable rule, implement the CI check first (in `tests/py/` or a `tests/scripts/` suite) and add the rule here with a CI-check pointer
2. For a wording rule, state it in its governing doc and list it under Review-enforced doctrine rules
3. Update affected skills in the same PR - do not ship a new enforceable rule before the skills comply
