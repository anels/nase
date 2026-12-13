# KB File Template

## Contents

- Writing Conventions (apply to every KB write)
- Project KB Structure
- Overview
- Architecture (non-obvious only)
- Ownership Map
- Critical Constraints
- Brittle Boundaries
- Change Playbook
- Required PR Checks
- Related Repos

## Writing Conventions (apply to every KB write)

Applies to project KBs and general KB entries written by `/nase:learn`, `/nase:kb-update`, `/nase:onboard`. Borrowed from `codealmanac` `.almanac/README.md` notability discipline.

**Prose rules**
- Every sentence contains a specific fact. If it doesn't, cut it.
- "is", not "serves as". No vague attribution, no hedging.
- Prose first. Bullets for genuine lists. Tables only for structured comparison.
- No formulaic conclusions. End with the last substantive fact.
- Reference env vars and config paths exactly: `ANTHROPIC_API_KEY`, not "the API key"; `~/.claude/settings.json`, not "the settings file".
- No speculative content ("chosen for scalability" when reason is unknown).
- A claim about current state carries the commit SHA or date it was verified. Write "As of `repo@abc1234`, X", not "X is currently".

**Notability bar - write an entry when:**
- A decision that took discussion, research, or trial-and-error
- A gotcha discovered through failure
- A cross-cutting flow that spans multiple files
- A constraint or invariant not visible from the code
- A subsystem or third-party integration referenced by multiple places

**Do not** restate what code already says. **Silence is acceptable** - if nothing meets the bar, write nothing.

**Verification triad: apply before writing, re-check in `/nase:kb-review`.** Adapt the three questions from [kangarooking/cangjie-skill's RIA-TV++ triple verification](https://github.com/kangarooking/cangjie-skill/blob/55e4b7059c423534f94cfbdeb0a4ee34f3ba6182/README.en.md) to nase's existing confidence model: V2 and V3 are admission gates; V1 sets confidence.
- **V1 Corroboration:** Two independent sources, or one authoritative primary source plus your own verification (a diff, a repro, or a run), supports the default high confidence. A single sourced claim gets `**Confidence:** medium`; an unverified hypothesis gets `**Confidence:** low` or is dropped. Never state weak evidence as fact.
- **V2 Predictive power:** The entry lets you answer a question you could not answer before. If it only restates what is obvious once named, do not write it.
- **V3 Non-obviousness:** The entry is not a common-sense platitude. If a competent engineer would already do this without the note, do not write it.

**State the boundary for actionable guidance.** Say when the guidance does *not* apply and name any blind spot in the source, not only when to apply it. A trigger without a boundary is incomplete; `/nase:kb-review` flags it. This adapts the same source's RIA++ **B (Boundary)** field: the counter-example is often the load-bearing half.

**Entry schema - the seven fields a durable entry carries.** Recovery-cost admission (useful: it will be needed again; costly to re-derive: losing it costs real rediscovery; not in the codebase: reading code or running a generator cannot produce it) decides *whether* an entry exists; these fields decide how it is written. A field the entry cannot fill is the admission gate saying no.

- **Non-obvious** - one line on why code cannot re-derive this. If it cannot be written, the entry is descriptive and does not go in.
- **Trigger** - the situation that needs this entry, so retrieval hits by scenario rather than by title keyword.
- **Evidence** - at least one resolvable link (PR, doc, thread, file). A claim without evidence is a hypothesis, and hypotheses do not enter the active KB.
- **Confidence + tier** - the Verification triad, plus a source tier: GitHub (code/PR) above Confluence (a written decision) above Slack (a discussion). A Slack-only claim caps at `**Confidence:** medium` no matter how confident the writer is, and V2/V3 still gate admission.
- **Decay** - `stable` (judged by the staleness tiers) or `volatile` (people and process facts, judged by interaction recency per `kb-staleness.md -> Decay`). Ownership entries are always volatile.
- **Provenance** - source, date, and link. Mandatory for anything not derived from repo `HEAD`; an externally sourced entry without provenance is malformed.
- **Links** - `> See also:` cross-references, per `kb-write-routing.md -> Reciprocal cross-link`.

Failed attempts are entries too: "tried X, failed because Y" enters the same files under the same bar as a success pattern, because the negative result is the part code cannot re-derive.

**Where a dated entry goes.** File a durable dated event as a `### YYYY-MM-DD - title` entry under the file's topical `##` section, or under a `## Dated Findings` section when none fits. Never append it below a `##` whose title is itself one dated event. `kb-search` treats a `##` section as everything up to the next `##`, so a match in that title's own text returns the whole run of later entries as one result and hides each of them. One file reached 44 entries under a single incident title this way.

**Page shapes** - use as section types within KB files:
- **Entity** - a stable named thing (a library, subsystem, third-party service)
- **Decision** - "why we chose X" - include rejected alternatives and their cost
- **Flow** - a multi-step process spanning files
- **Gotcha** - a specific surprise, constraint, or invariant to preserve

See `workspace/kb/general/workflow.md → KB Writing Conventions (2026-05-13)` and `memory/feedback_kb-writing-conventions.md` for the full rationale.

---

## Project KB Structure

Use this structure for `workspace/kb/projects/{domain}.md`. Every section below must pass the recovery-cost gate (`kb-write-routing.md -> Shared admission contract`). The template deliberately has no API surface, storage, config, CI/CD, deployment, code-standards, build-command, or key-file sections: those are code-readable, a scanner regenerates them on demand, and a stale copy misleads. The one companion file is `workspace/kb/projects/verification/{repo}.md`, owned by `kb-verification-recipe.md`.

```markdown
# Knowledge Base — {RepoName} (Project-Specific)

## Overview
<!-- Last updated: {YYYY-MM-DD} -->
- Repo path: `{full path}`
- Purpose: {one-line description}

## Architecture (non-obvious only)
<!-- Facts you cannot read off the file layout: a boundary the layout hides, a
     surprising dependency direction, a component that looks local but is remote
     (or the reverse). One bullet each, with its evidence (`path:line`, PR link).
     Code-readable inventories - entrypoints, API surface, storage, config
     schema, CI/CD YAML, deployment, build commands, code standards, key files -
     never go in this KB: they live in the repo, and a scanner regenerates them
     on demand. A stale copy here misleads; a missing copy costs one grep. -->
- {non-obvious fact} — {evidence}

## Ownership Map
<!-- Only the tension no single source shows. Per-directory owner tables are
     derivable from git log and CODEOWNERS and do not go in. -->
### Coverage Gaps
- {directories with no clear owner or no recent commits}

### Discrepancies
- {git ownership vs declared focus conflicts}

## Critical Constraints
1. {constraint}

## Brittle Boundaries
<!-- Top-3 high-risk integration / contract / data boundaries an AI agent should know about BEFORE touching code. Refreshed by /nase:onboard - Single repo. Rationale: change-absorption capacity comes from explicit contracts at brittle boundaries (CATS framework - see workspace/kb/general/llm.md -> AI Code Quality & Velocity). -->
| Boundary | Why brittle | Last incident / drift | Touch protocol |
|----------|------------|----------------------|----------------|
| `{path or interface}` | {auth shape change risk / cross-repo contract / schema lock-in / etc} | {date + ref} | {what to verify before editing} |

## Change Playbook
<!-- Team judgment about how change happens here: what to inspect first, the
     minimum verification a change type needs, which consumers to check. Not in
     code; if CI could enforce it, it belongs in CI, not here. -->
| Change type | Inspect first | Minimum verification | Cross-repo checks | Release concerns |
|-------------|---------------|----------------------|-------------------|------------------|
| {API route/auth} | `{controller/client/spec}` | {focused tests + contract check} | {consumer KB / generated clients} | {versioning, rollout, docs} |
| {schema/data model} | `{migration/model/job}` | {migration + read/write tests} | {downstream jobs/dashboards} | {backfill, partition, retention} |
| {pipeline/deploy} | `{yaml/terraform/helm}` | {pipeline dry-run/lint} | {template/base image consumers} | {rings, approvals, freeze} |

## Required PR Checks
<!-- The branch-protection required-check context names, read from the GitHub
     API: they live in repo settings, not in any file. Advisory workflows, PR
     lint rules, action pins, and sidecar configs are in .github/ and are not
     copied here. -->
- `{protected branch}`: `{exact context string}` ({source workflow or external system})

## Related Repos
<!-- Contract surprises only: a claim that failed cross-repo validation, or a
     contract that changed without either side knowing. Ordinary integration
     points are derivable from code and are not knowledge. -->
- **{repo name}** — {what surprised validation, with evidence}
```

```

Cross-validation and hygiene results are run receipts, not durable knowledge.
Keep them in the command output or its report artifact. Persist only a verified
contract, ownership, or content delta discovered by the check.
