# KB Write Routing - `/nase:learn` vs `/nase:kb-update` vs `/nase:terminology`

> Shared decision rule. Referenced from `/nase:learn`, `/nase:kb-update`, and `/nase:terminology`. Edit here, not in the skills.

## Contents

- The question
- Decision tree
- Shared admission contract
- Quick lookup
- Reciprocal cross-link

## The question

You have a new piece of knowledge to persist. Which skill writes it?

## Decision tree

1. **Is this defining what a name/term *means*** - a glossary entry
   ("X means Y", optionally scoped to a repo or domain) - rather than a
   fact, pattern, or decision about how something works?
   - **Yes** → `/nase:terminology` → `workspace/kb/terminology/{slug}.md`,
     per `.claude/docs/terminology-schema.md`. A term can carry several
     scoped senses in one file, so check there before writing to a
     project/general/cross-project/ops file instead.
   - No → continue.

2. **Is the insight tied to a specific codebase's internals** - an API contract, a build constraint, a naming rule, a migration gotcha, an architecture decision that only makes sense inside that repo?
   - **Yes** → `/nase:kb-update` → `workspace/kb/projects/{repo}.md` (or `decisions/`, `tech-debt/`)
   - No → continue.

3. **Is the insight a general programming pattern, stack idiom, or web-sourced article** that could plausibly apply across repos, or beyond your current stack?
   - **Yes** → `/nase:learn` → `workspace/kb/general/{domain}.md`
   - No → continue.

4. **Does the insight span two or more repos** (e.g. a cross-service contract, a shared deployment pattern)?
   - **Yes** → `/nase:kb-update` writing to `workspace/kb/cross-project/{topic}.md`
   - No → continue.

5. **Is the insight an ops / runbook / incident pattern** tied to an environment rather than to source code?
   - **Yes** → `/nase:kb-update` writing to `workspace/kb/ops/{deployment-type}.md`
   - No → reconsider whether it clears the notability bar (`kb-template.md → Writing Conventions`). If it's a generic best-practice platitude, skip the write entirely - silence is acceptable.

## Shared admission contract

Every active KB write, including writes initiated by other skills, keeps the
initiating skill's workflow but applies the same admission rules before the
guarded write:

1. Resolve the target through the domain map (index plus shards, or `kb-domain-resolve.sh`) and read the current section. A read
   that fails because the file is missing is not the same as a target that is absent
   from it; stop and report the missing map rather than routing the write anywhere.
2. Search for semantic duplicates across `workspace/kb/` with one shared coverage
   check, not a hand-rolled grep per caller:
   `bash .claude/scripts/kb-search.sh '<term>' '<term>' --with-score`. Derive the
   terms from the content being written; never pass a whole multi-word argument string
   as one literal. Exit 2 means no result.

   The terms often come from fetched pages, transcripts, or imported skills, so treat
   them as untrusted. Keep only letters, digits, `-`, `_`, `.` and `/` in each term,
   and wrap each term in single quotes. Never put a term in double quotes, because
   `$(...)` and backticks expand there and run as the user.

   The score is the unbounded non-negative integer `header_hits * 2 + body_hits`
   (the `score =` line in `.claude/scripts/kb-search.sh`), not a 0-1 ratio. Treat a top score **at or
   above 2** as "already covered" and reconcile in place instead of appending; below
   that, admit as new. 2 is the smallest score that means either one header hit or two
   body hits, so a single incidental body mention cannot suppress a real write.

   Two cautions, both of which silently corrupt the check rather than failing it:
   `kb-search.sh` reserves the `in:` / `tag:` / `since:` / `confidence:` / `mentions:`
   prefixes, so a derived term that starts with one is reinterpreted as a filter; and
   it exits 0 with results, 2 with none, and 1 on a usage error, so a caller that reads any
   nonzero as "no results" turns a malformed query into a false all-clear and admits a
   duplicate.

   `/nase:kb-update`, `/nase:learn`, and `/nase:kb-review --gaps` all use this rule.
3. Classify the delta as current state, a durable dated event, no-op/status, or
   unknown/follow-up. Reconcile current state in place. Do not persist no-op or
   unknown content.
4. Apply the recovery-cost gate. The insight is **useful** (it will be needed
   again), **costly to re-derive** (losing it costs real rediscovery work), and
   **not in the codebase** (reading code or running a generator cannot produce
   it). A write that fails any one is skipped - silence is acceptable, and the
   skipped insight is named in the command output so the caller can override
   deliberately. Failure records clear this gate as easily as success patterns:
   "tried X, failed because Y" is exactly what code cannot re-derive, and it
   enters the same file under the same bar.
5. Apply `.claude/docs/kb-template.md -> Verification triad`. V2 and V3 are
   admission gates, including for `--auto` flows and imported content. On top of
   the triad sits a source tier: code, PRs, or verified repo state may ground
   `high`; a Confluence page (a written decision) grounds `medium` on its own; a
   Slack thread (a discussion) caps at `medium` and must carry provenance
   (channel, date, link). See `kb-template.md -> Entry schema`.
6. Build every complete proposed file and evaluate size and links. For
   corrections, check the diff against the surrounding section and known
   conflicts. Fix claims that depend on the old premise within scope. Preserve
   exact lookup terms and valid methods, including their version limits.
   Stage and apply each file through `workspace-write-guard.py` with its final drift check.
   Apply KB content before its domain-map metadata update. A domain-map scope note is
   rewritten in place under `.claude/docs/repo-resolution.md -> Scope notes`, never appended to.
   After a correction, reopen only changed or conflicting passages you could
   not verify from the original text and diff. Report unresolved conflicts
   without extending the approved write.
   A correction also runs a reverse lookup before the plan is final. Union the hits of:
   - `bash .claude/scripts/kb-search.sh 'mentions:{target file name}'`. Use the file name
     without its directory, because a link from the same folder carries no directory.
   - `bash .claude/scripts/kb-search.sh '<term>'` once per term, for the old claim's two
     or three strongest terms, sanitized per step 2. Several terms in one call match as
     one phrase and miss an entry that holds only one of them.

   When the output says `Showing the top`, rerun with each `in:<area>` it lists except
   `other`, and report hits that stay hidden as not checked. Read each hit outside the
   corrected entry. One that still asserts the old premise is a dependent: list its path
   and heading, and add its repair to the same proposed plan. Rewrite a current-state
   claim in place. Give a historical one a `Correction` or `Superseded by` line in the
   syntax of `.claude/docs/kb-lifecycle-layers.md → Two times, always`. Report a hit you
   cannot decide as unresolved, and drop the rest.
   A dependent is never changed without the user's approval in that same plan. A flow
   that does not ask reports its dependents and leaves them unchanged.

The initiating skill may still decide when to write, which evidence to gather,
and whether confirmation is required. This contract only standardizes what is
allowed into the active KB and how it is reconciled.

## Quick lookup

| If the insight is about… | Use | Target |
|---|---|---|
| What a term/name means, optionally scoped to a repo or domain | `/nase:terminology` | `terminology/<slug>.md` |
| A repo's API endpoint shape, auth model, internal naming | `/nase:kb-update` | `projects/<repo>.md` |
| A repo's build/test gotcha, migration constraint | `/nase:kb-update` | `projects/<repo>.md` |
| A general language feature, library idiom, framework pattern | `/nase:learn` | `general/<domain>.md` |
| An article URL, blog post, conference talk | `/nase:learn` | `general/<domain>.md` |
| A GitHub repo URL worth studying | `/nase:learn` | `general/<domain>.md` or `general/<technique>.md` |
| A cross-service contract or shared infra pattern | `/nase:kb-update` | `cross-project/<topic>.md` |
| A runbook, incident pattern, alert tuning rule | `/nase:kb-update` | `ops/<env>.md` |
| A teammate's role / org info | `/nase:kb-update` | `workspace/context.md` for current reporting relationships; otherwise keep it outside the active KB |
| A recurring mistake worth a permanent rule | `/nase:reflect` → promoted later by `/nase:kb-review` | `tasks/lessons.md` → KB |

## Reciprocal cross-link

When the same topic has both a general and a project-specific facet, write to **both** files. Each entry should:
- Frame the content for that file's scope (general = the pattern; project = the constraint).
- End with `> See also: [<other-file>](<relative-path>)` so they stay reciprocally linked.

`/nase:kb-review` checks reciprocal links under *Deep review -> Content and relationships* - if you skip one direction, it flags the gap.
