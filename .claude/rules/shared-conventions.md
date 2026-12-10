<!-- GENERATED-SECTION: shared-conventions v1 -- source: nase templates/shared-conventions.md; regenerate, never hand-edit -->
# Shared Workspace Conventions

Generated from nase `templates/shared-conventions.md`; regenerate with nase `scripts/gen-shared-conventions.py`. Persona-specific rules stay in each repo's own manual and are never generated here.

## Session Start

Resolve identity and language before work. Use the session-start hook's output when it prints, otherwise read `workspace/config.md` (plus `workspace/context.md` for what it holds). Keep the `conversation:` / `output:` language split: user-facing chat follows the conversation language, durable artifacts follow `output:`, code identifiers stay English. Never default to English silently; when config is missing, stop and point at the repo's init command. Hook lines prefixed with their own tag (`[session-start]`, `[prose-lint-guard]`) are for the user: surface them. Load operational data on demand only; do not preload.

## Compact

Before compacting, preserve what the next session cannot recover: the active task and plan, changed files, pending writes and confirmations, unresolved evidence gaps, and the latest verification results. Append the active state to the durable surface first: the effort doc, task list, or daily log the repo names. Drop raw logs, full diffs, and anything recoverable from a file path or a retained summary.

## KB Loading

Read knowledge on demand and bounded. Query the active topic's KB slice instead of loading whole files; window large or append-only files by date, heading, or entry with the repo's extraction tooling; never preload the KB at session start. Keep durable knowledge in Markdown under `workspace/`, and cite only what a reader can open.
<!-- /GENERATED-SECTION: shared-conventions -->
