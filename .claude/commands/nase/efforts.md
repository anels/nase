---
name: nase:efforts
description: "Inventory active efforts and validate them offline. Use for effort status, effort audit, stalled work, or what am I working on."
argument-hint: "[--by-scope|--by-repo] [--verbose]"
category: Reporting
---

## Purpose

`/nase:today` shows a capped morning snapshot. This skill answers a different
question: *across all my efforts right now, where does everything stand?* - full
inventory plus an offline audit. State is the file: frontmatter `status:` and the
checked `## Lifecycle` rows are the record, `.claude/docs/effort-lifecycle.md` owns
the contract, and `validate_effort.py` is the checker. This skill edits effort docs
and its own report and log entry, never PR, Jira, or KB state. Keep delivery, report-only, and dependency PR sets separate when reading a doc's citations; only the delivery set is lifecycle evidence.

## Language

Read `workspace/config.md`; chat-facing prose uses `conversation:` language. The report file content uses `output:` language.

<workflow>

### Step 1: Inventory

- Active: every `workspace/efforts/*.md` excluding `done/` and `archive/`. Read each
  file's YAML frontmatter (`status`, `scope`, `repo`, `created`, and, if present,
  `blocked-by`, `discovered-from`, `tracking_only`, `stage`) and its `## Lifecycle`
  section. Capture last-updated date via `stat` mtime.
- Done: count files in `workspace/efforts/done/` (count only - don't read each).
- Archived: count files under `workspace/efforts/archive/*/` (count only).
If `workspace/efforts/` has no active files, say so and stop.

### Step 2: Validate

```bash
python3 .claude/scripts/validate_effort.py workspace/efforts
```

Errors are structural and repaired on the spot when the fix is mechanical and
unambiguous: a legacy `proposed` status becomes `planned`, a malformed `repo:` token
is repaired to `owner/name` when the doc's own PR references name the repo, a
missing `stage:` line is added only when the mapping makes it obvious. A
`stage-mismatch` repair is the frontmatter `stage:` line only; never change
`status:` to satisfy the mapping. Everything else is reported: file, line, finding,
and the edit to make.

A doc whose `## Lifecycle` rows contradict its `status:` (say, an unchecked `Merged`
row under `status: awaiting-deploy`) is doc drift: report it with the exact line and
edit. Do not tick rows from inference - a row is evidence only when the work
actually happened, and `pending_followups: 0` is not evidence. Read the full text of
every unchecked row before judging a doc healthy; a long row can carry the real
blocker in prose past the reassuring label.

### Step 3: Count

- By stage (frontmatter `stage:`, falling back to the mapping in
  `.claude/docs/effort-lifecycle.md -> Stage`).
- By raw frontmatter `status:` value.
- Unblocked vs blocked: unblocked = `status:` not `blocked` and no unresolved
  `blocked-by`, computed per `.claude/docs/effort-lifecycle.md -> Dependency &
  Discovery Fields`. Compute it; never store it. Name the blocker for every blocked
  effort.
- Totals: active, `done/`, `archive/*/`. With `--by-scope` or `--by-repo`, add a
  count grouped by that frontmatter field.
- Stalled: an effort with no PR reference and no mtime change in 14+ days. May need
  attention or a `/nase:design --review {slug}` pass.

Keep the document counts above. If a linked rollup cites the same PR for several efforts, count shared acceptance evidence once as a delivery and count independent outcomes separately. Count the PR once only in PR totals.

### Step 4: Write report + chat summary

Write the full report to `workspace/stats/effort-status-{YYYY-MM-DD}.md` (re-run overwrites). Structure:

```markdown
# Effort Status - {YYYY-MM-DD}

## Counts
| Stage | Count |  + by-status table, active/done/archive totals, unblocked/blocked

## Validation findings   <- omit section if none
- {file}:{line} - {code}: {message} -> {repair applied, or the edit for a human}

## Doc drift - needs a human edit   <- omit section if none
- {effort} - L{line}: {what is wrong} -> {the edit to make}

## Needs your decision   <- omit section if none
- {effort} - {why}: {context} -> {suggested action}

## Attention
- {effort} - {stalled or unresolved reason} -> {recommended action}

## Blocked            <- omit section if none
- {effort} - blocked-by {referent} ({why unresolved})

## Active efforts          <- full per-effort table ALWAYS in the file
| Effort | Stage | Status | Blocked-by | Last updated | Repo | PR |
```

Per `.claude/docs/skill-contract.md`, the chat reply is pointer + bounded summary only:
```
Effort status -> workspace/stats/effort-status-{YYYY-MM-DD}.md
Active: {N} ({P} planning, {I} implementing, {R} in review, {D} awaiting deploy) - done/: {M} - archive/: {A}
Unblocked: {U} - Blocked: {B} - Findings: {X} (repaired {F}) - Stalled: {S}
Needs your decision: {Q}
```
With `--verbose`, also echo the per-effort table inline.

### Step 5: Log

Use `python3 .claude/scripts/daily-log-append.py efforts '<summary>'` to record one line in `workspace/logs/{YYYY-MM-DD}.md` per `.claude/docs/daily-log-format.md`. The summary contains no single quote:
```
- {HH:MM} | efforts: {N} active, {X} validation findings ({F} repaired), {H} blocked, {S} stalled
```

</workflow>

## Notes

No Jira transition or PR write here, and no live read of either: the file's own
frontmatter and rows are the state, and this skill reports drift rather than
reconciling it. Closing an effort (ticking rows, setting `status: awaiting-deploy`
or `completed`, moving to `done/` or `archive/`) is a human decision, applied
through the workspace write guard's `apply-move` when the underlying work is
verifiably done - typically right after a merge or deploy you just watched land.

Effort docs get edited by other sessions while this runs. Use exact-string edits for
row repairs rather than staging a whole file, re-`stat` before any guarded write,
and if the active count moved mid-run, say so in the report.
