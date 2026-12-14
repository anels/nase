# Effort Lifecycle

The contract for `workspace/efforts/{slug}.md` and the related
`workspace/tasks/todo.md` entries: the frontmatter vocabularies, the lifecycle block
each skill writes at its own point, and where a finished effort goes. One doc owns
all of it; callers own inferring the slug.

State is the file: frontmatter `status:` and the checked `## Lifecycle` rows are the
record, and `validate_effort.py` is the offline gate that checks them. There is no
live sync loop - a PR merge is recorded by the person or skill that watched it land,
and git history is the evidence chain behind any question about what shipped.

Offline validation of a whole efforts tree is `.claude/scripts/validate_effort.py`:
field presence, closed-set values, stage/status agreement, terminal delivery
evidence, and active/terminal placement. Run it before treating any effort doc as
well-formed.

All full-file writes use `.claude/docs/workspace-write-guard.md` and
`workspace-write-guard.py`. Auto-write modes only skip human confirmation; they
never skip validation.

## Contents

- [Status Vocabulary](#status-vocabulary)
- [Scope Vocabulary](#scope-vocabulary)
- [Stage](#stage)
- [Lifecycle Block](#lifecycle-block)
- [Per-Skill Edits](#per-skill-edits)
- [Terminal Destination](#terminal-destination)
- [PR References](#pr-references)
- [Dependency & Discovery Fields](#dependency--discovery-fields)
- [Single-File Invariant](#single-file-invariant)
- [Validation](#validation)

## Status Vocabulary

Frontmatter `status:`. This is the authoritative list; `/nase:kb-review` validates it
under *Deep review -> Authoritative state*.

**Active** (file lives directly in `workspace/efforts/`):

| status | meaning |
|---|---|
| `planned` | design approved, implementation not started |
| `in-progress` | implementation underway (set by `/nase:fsd`) |
| `needs-revision` | PR open but review/CI sent it back for changes |
| `blocked` | progress halted on an external dependency |
| `merge-ready` | review passed, awaiting human merge (set by `/nase:prep-merge`) |
| `awaiting-deploy` | PR merged; awaiting deploy + post-deploy validation before close |
| `tracked` | tracking-only effort someone else implements |
| `ready` | reserved alias for `merge-ready`/`planned`-complete states |

**Done** (file moved out of `workspace/efforts/` - see *Terminal Destination* below):

| status | meaning |
|---|---|
| `completed` | shipped and verified |
| `wontfix` | closed without shipping |

`awaiting-deploy` is set by hand when a delivery PR merges, paired with a checked
`Merged` row in the same edit - a frontmatter that says merged while a row says not
merged splits the doc against itself, and the split misleads the next reader. The
effort leaves `workspace/efforts/` as `completed` only after deploy validation passes.
Status describes the effort, not its code: one that shipped PRs but dropped its
verdict is `wontfix` plus `partial_delivery: true`.

## Scope Vocabulary

Frontmatter `scope:` for `workspace/efforts/{slug}.md`. This is the authoritative
list; `/nase:kb-review` validates it alongside `status:`.

`scope` answers **how big is this**, not **what kind of change is it**. A bug fix is
`quick-fix` or `feature` depending on its size; `bug`, `fix`, `bugfix`, `audit`,
`investigation`, `roadmap`, and `security-hardening` are all category errors against
this axis.

| scope | meaning |
|---|---|
| `quick-fix` | one PR, bounded blast radius, no design surface to speak of |
| `feature` | a deliverable with its own design and success criteria; usually 1-2 PRs |
| `initiative` | multi-PR programme, often with child efforts and phases |
| `exploration` | investigation or spike whose deliverable is an answer, not shipped code |

## Stage

`stage:` is derived from `status:`, never independent. `validate_effort.py` accepts a
stated `stage:` only when it agrees with this mapping:

| statuses | stage |
|---|---|
| `proposed` (legacy), `planned`, `tracked` | `planning` |
| `in-progress`, `needs-revision`, `blocked` | `implementing` |
| `in-review` (legacy), `merge-ready`, `ready` | `in_review` |
| `merged` (legacy), `awaiting-deploy` | `awaiting_deploy` |

A doc with no stated stage and a PR reference reads as `in_review`; without one,
`planning`.

## Lifecycle Block

Every non-umbrella effort doc carries one `## Lifecycle` section; its checked rows
are the effort's own delivery record. `/nase:design` writes it directly under a
`## TL;DR` section, and both come first, right after the effort title, so the state
reads without scrolling. `## TL;DR` has three bullets, each one short sentence:
`Now:`, `Blocker:` (or `none`), and `Next:`. A guarded write that changes `status:`,
ticks a Lifecycle row, or adds or clears a blocker adds or refreshes those bullets in
the same write, because a stale TL;DR misleads faster than no TL;DR. A doc written
before this rule gains the block on its next guarded write, not by a bulk retrofit.
`/nase:design` writes the initial block:

```markdown
## TL;DR
- Now: Design approved, no code written yet.
- Blocker: none.
- Next: Run `/nase:fsd {slug}` to build PR 1.

## Lifecycle
- [x] Design approved - {YYYY-MM-DD}
- [ ] Implementation started
- [ ] PR opened
- [ ] Review passed
- [ ] Merged
- [ ] Deployed (if applicable)
```

When the design plans more than one deliverable - any `Target PR count` above 1, or a
phased/SE-numbered plan - add one unchecked row per planned PR (and per no-PR
investigation) right after `PR opened`, naming what each covers. That row is the only
thing standing between a half-delivered plan and `done/`. Tick each row as its PR
lands; a remaining unchecked row is an owed deliverable, and an effort never moves to
a terminal directory while one stands. When ticking `Deployed`, add an unchecked
`- [ ] Post-deploy validation` row in the same edit: closing rests on checked `Deployed` evidence plus a passing post-deploy row.

Checkboxes outside every `## Lifecycle` section are implementation-plan steps that
authors routinely leave unticked after the work lands; they are not delivery
evidence. Before calling any effort complete, read the full text of its unchecked
rows - a long row can carry the real blocker in prose past the reassuring label.

## Per-Skill Edits

- **`/nase:design` (creation)**: write the frontmatter (`status: planned`, `created:`,
  `scope:`, `repo:`) and the initial `## TL;DR` and `## Lifecycle` blocks above, then
  append the matching pending task to `workspace/tasks/todo.md`:
  `- [ ] **{Title}** - {one-line summary} -> workspace/efforts/{slug}.md`.
- **`/nase:fsd` (Phase 8b)**, when `$ARGUMENTS` contains a slug matching
  `workspace/efforts/{slug}.md`: tick `Implementation started` with the date, tick
  `PR opened` with the PR URL or branch name when one exists, set
  `status: in-progress`, and add or refresh `## TL;DR` in the same edit. Skip silently
  when no slug can be inferred.
- **Parallel PR waves** (`.claude/docs/fsd-parallel-prs.md`): the main thread makes
  one edit after the join and adds or refreshes `## TL;DR` in it. Each planned PR row flips to
  `- [x] PR{n} - {scope} - {PR URL or branch}`; the generic `PR opened` row is filled
  by the first PR to open and only while it is unchecked. A deferred PR, or an agent
  that returned neither a `pr_url` nor a pushed branch, keeps its row unchecked.
- **`/nase:prep-merge`**: tick `Review passed` with the date, set
  `status: merge-ready`, and add or refresh `## TL;DR`. Do not mark `Merged`; the merge
  is a human action on GitHub.
- **`/nase:wrap-up`**: may summarize active efforts but never invents lifecycle state.

## Terminal Destination

On closure refresh Now, Blocker and Next. Remove the delivery title and active pointer from Effort-backed. Keep independent follow-ups with acceptance criteria under Independent.
A merge alone proves neither deployment nor post-deploy verification.

A terminal transition files the effort into one of two directories:

| `tracking_only:` | destination | why |
|---|---|---|
| absent / false | `workspace/efforts/done/` | this workspace delivered the work |
| `true` | `workspace/efforts/archive/{current year}/` | someone else delivered it |

`done/` is the record of what this workspace shipped, so a tracked-only effort skips
it and lands directly in the year archive that time-expired `done/` efforts
eventually reach anyway (`pre-compact-archive.sh` moves `done/` docs older than 60
days). `tracking_only: true` is deliberately separate from `status: tracked`:
status is overwritten by transitions; ownership is not. Set it alongside `owner:`
when a different engineer owns code delivery and this workspace only tracks,
reviews, and unblocks.

Moves use the write guard's `apply-move` with `{destination}/{slug}.md`, never
`apply` followed by `mv`: it creates the destination parent, so a first-of-year
archive folder needs no separate `mkdir`, and it refuses to overwrite an existing
archive file.

## PR References

Delivery PRs are cited in structured locations only: `pr`, `prs`, and `phase_*_pr` frontmatter plus checked canonical `PR opened` lifecycle rows. A full URL
(`https://github.com/{owner}/{repo}/pull/{n}`) or qualified shorthand
(`{owner}/{repo}#{n}`) is accepted there. A bare `#{n}` is a PR only in those
structured frontmatter fields or a checked canonical row under `## Lifecycle`; its
repo comes from the nearest qualified reference or the `repo: {owner}/{repo}`
frontmatter (quote a bare frontmatter value - YAML reads an unquoted `#` as a
comment). Other body PR references are context, never delivery evidence:
cherry-picks, withdrawn PRs, sibling-effort dependencies, spikes and `Follow-up:`
rows all name PRs that are not this effort's delivery. Keep one PR per singular key,
give `prs:` a block list of `- ` items, and `validate_effort.py` checks the
`repo:` token shape.

Completed explorations can use `delivery: research` with a checked `Investigation delivered - <result>` in Lifecycle.
Only completed year archives can use `delivery: historical-direct` with a dated, checked merge row identifying the direct commit target.
Keep supporting notes under history and link them from the effort.

## Dependency & Discovery Fields

Two optional frontmatter keys make dependencies first-class instead of prose buried
in the body:

| field | value | meaning |
|---|---|---|
| `blocked-by` | effort slug, PR reference, Jira key, or short free text | this effort cannot proceed until the referent clears |
| `discovered-from` | effort slug, PR reference, or incident/ticket ref | this effort was spun off while working the referent |

`blocked-by` may be a single value or a YAML list; clear it by removing the key or
moving `status:` off `blocked`. A blocker counts resolved when the effort slug is no
longer active (`workspace/efforts/done/{slug}.md` or any
`workspace/efforts/archive/*/{slug}.md` exists), the PR is merged, or the Jira issue
is Done; short free text has no resolver and stays unresolved until removed. Any unresolved `blocked-by` referent blocks a lifecycle change. A value that reads as
"nothing" (`none`, `n/a`) still has no resolver - delete the key instead of writing
a placeholder into it.

## Single-File Invariant

One effort = one live file, `workspace/efforts/{slug}.md`, plus at most one archive,
`workspace/efforts/history/{slug}.md`. Do **not** spawn per-phase
sidecar files (`{slug}-phase-2.md`, `{slug}-plan-v3.md`) - that is the failure mode
that decays into hundreds of orphan plan files. All phase progress appends to the
single doc: tick the `## Lifecycle` boxes, add `phase_*_pr:` frontmatter pointers
for per-phase PRs, and append notes in place. A restarting agent re-reads the one
doc rather than reconstructing intent from a pile of stale siblings.

Every run re-reads the live file, so keep it under 60,000 bytes. When a guarded write
finds it larger, move superseded content to the archive: amendments already folded into
the design, closed grill sessions, old status updates, and dated state reads. Keep
frontmatter, `## TL;DR`, `## Lifecycle`, the current design and plan, open questions,
and constraints still in force. Add one line to the live file naming the archive. Append
to the archive and never rewrite it. It is not an effort doc, so read it only when a
question needs the history.

## Validation

`python3 .claude/scripts/validate_effort.py [PATH ...]` (default `workspace/efforts`,
recursive) is the only offline checker. Errors: `missing-frontmatter`,
`missing-status`, `unknown-status`, `unknown-scope`, `stage-mismatch`,
`invalid-tracking-only`, `invalid-partial-delivery`, `missing-lifecycle-section`,
`terminal-without-pr`, `invalid-repo-token`, `misplaced-status`. `legacy-status` is
a warning (`proposed` predates the published list), and so is `oversized-effort`. A
directory walk skips `history/`. Exit 0 when no errors were
found; warnings do not fail the run.
