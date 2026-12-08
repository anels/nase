---
name: nase:worktree-sweep
description: "Sweep spent worktrees under the shared root so it stops growing. Use for worktree cleanup, reclaiming disk, or freeing worktrees; wrap-up Step 13 calls this."
argument-hint: "[--max-age-days N]"
category: Git workflow
model: haiku
effort: low
---

Sweep spent worktrees in one bounded pass. `.claude/docs/worktree-pattern.md → Sweep` owns the rules and `.claude/scripts/worktree-sweep.py` owns the decisions; this skill exists because deletion is permanent, so the script never prompts and this skill gates it once. Follow `.claude/docs/skill-contract.md`.

## Workflow

1. Run the read-only scan, passing `--max-age-days N` only when `$ARGUMENTS` carries it (default 14):

```bash
python3 .claude/scripts/worktree-sweep.py scan \
  --out workspace/tmp/worktree-sweep-{today}.json
```

A scan failure or `actionable 0` in the summary line means nothing to do: reply `worktree-sweep=none` and stop. A non-zero exit is a usage error, not an empty root, so fix the invocation instead of reading it as "nothing to sweep".

2. Otherwise ask once with AskUserQuestion, stating the actionable count (removable plus salvageable), the MB it frees, and the kept counts. Name the permanence plainly: removable worktrees are deleted with their ignored files, including local-only ones such as `.env`; salvageable worktrees lose their directory, but apply first pins their HEAD commit with a local `nase-salvage/<name>` branch so no commit is lost. Never list paths in chat (`.claude/docs/skill-contract.md` redaction rules).

3. On a yes, apply the report:

```bash
python3 .claude/scripts/worktree-sweep.py apply --report workspace/tmp/worktree-sweep-{today}.json
```

Never edit the report, and never apply without that answer. Report the removed count, the MB freed, and the skipped names with their reasons; the full report stays at the path above.

4. On a no, record `worktree-sweep=skipped-by-user` and stop.
