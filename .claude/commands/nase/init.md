---
name: nase:init
description: "Initialize or reconfigure an idempotent nase workspace. Use for first-time setup, a new machine, missing config, configure, or bootstrap."
argument-hint: "[--reconfigure]"
category: Setup & health
---

Initialize only this checkout's ignored workspace state. Existing values are defaults; reruns must be idempotent.

## Workflow

1. Inspect `workspace/config.md`, `.local-paths`, backup target, and existing workspace content. Without `--reconfigure`, ask only for missing required values.
2. Batch the required inputs: AI name, workspace name, backup target, retention, `conversation:` language, `output:` language, and the autonomy level (`guided` / `standard` / `auto`, recommended `standard`; see `.claude/docs/external-mutation-policy.md → Autonomy level`). If GitHub mutation workflows should be enabled, collect the exact top-level owner mapping: `github_org` with `work_gh_account`, plus `personal_gh_account` when personal repositories are in scope. Unmapped owners fail closed. Preserve legacy `gh_account` only as the work-account fallback.
3. If Jira or Slack configuration is requested, collect identifiers only. Never request or persist passwords, PATs, OAuth tokens, client secrets, or cookies.
4. For a fresh workspace with backup content, inspect available archives and show the exact candidate. Require explicit confirmation before `/nase:restore`; never merge an archive blindly.
5. Verify hook wiring and executable bits. Restoring the executable bit on a file already tracked under `.claude/hooks/` is in scope; creating, rewriting, or registering a hook is not. Report changes needed outside the repo instead of silently editing user-level Claude configuration.
6. Create the skeleton in one bounded command:

```bash
mkdir -p workspace/kb/projects workspace/kb/general workspace/kb/cross-project workspace/kb/ops workspace/tasks workspace/efforts/done workspace/efforts/archive workspace/logs workspace/journals workspace/recaps workspace/stats workspace/tmp workspace/skills workspace/memory
```

7. Write only missing stubs and preserve existing content. Create `workspace/config.md`, `workspace/context.md`, `workspace/kb/.domain-map.md`, task/log directories, and `.local-paths` entries needed on this machine. Also create a `workspace/tech-digest-config.md` stub with empty `## Sources`, `## Filter Topics`, and `## Output Sections` headings, which `/nase:tech-digest` reads.

   Set `autoMemoryDirectory` in `.claude/settings.local.json` to the absolute path of this checkout's `workspace/memory`, and keep every other key in the file. Claude Code ignores a relative path, so the key cannot live in the tracked `settings.json`. If the key already holds a different value, keep it and report it. If memory files exist in Claude Code's default folder (`~/.claude/projects/<project>/memory/`), print that path and offer to copy them. Never delete them, and never overwrite a file with the same name; list each file skipped for that reason.
8. Follow `.claude/docs/workspace-runtime-config.md` for key names and language-key placement. Machine-specific paths stay in `.local-paths`, never tracked docs.
9. Run `/nase:doctor`. Treat failed required checks as incomplete initialization.
10. Offer the optional repository star only after setup succeeds. It is a GitHub mutation, so it goes through `.claude/docs/external-mutation-policy.md` and a payload-bound `external-write-action.py` manifest like any other; a raw `gh` star fails closed at the CLI guard. Skip it silently when the user declines.

Finish with configured paths, languages, backup status, doctor result, and the next command. Never overwrite an existing KB, log, task, effort, skill, or local-path value without showing the change.
