# Task Progress File

Long multi-step runs keep their progress in `workspace/tasks/TASKS.md` so a
session compacted mid-run resumes from the file, not from memory. One shared
file; runs append, nothing deletes.

## When it applies

Any run that spans three or more discrete steps, or that the compaction rule
already flags: `/nase:fsd` phases, multi-repo waves, and any workflow the user
asks to run unattended. A run with an effort doc keeps its `## Lifecycle` rows
as before; the progress file is the fine-grained step record the Lifecycle row
does not carry.

## Format

```markdown
## 2026-12-07 fsd {branch-or-task-slug}

- [x] Phase 2 upfront config - answered Q1-Q3, execution_mode Direct with Phase isolation
- [x] Phase 6.4 candidate review - reducer approved (tree 3f9a1c2)
- [ ] Phase 7 commit - blocked on lint
```

One line per step: checkbox, phase or step name, the fact a resumed session
needs (decision, artifact, blocker). Append a line when a step completes and
one more whenever the state changes materially mid-step. Never rewrite past
lines; a correction is a new line that says what changed.

## Write path

Appends go through the workspace write guard (`workspace/tasks/**` is an
allowed target). The compaction rule in `CLAUDE.md -> Session Lifecycle`
points here: before a compaction, the active state lands in the effort doc,
this file, or the daily log - whichever the run uses - before the summary
replaces the conversation.
