# Daily Log Format - Shared Reference

Standardized format for appending entries to `workspace/logs/{YYYY-MM-DD}.md`.

---

## Path

```
workspace/logs/{YYYY-MM-DD}.md
```

Use today's date, meaning the local calendar day (`.claude/scripts/nase_time.py: local_today()`), never UTC. Create the file with a `# Work Log — {YYYY-MM-DD}` header and `## Sessions` section if it doesn't exist.

Append with the helper rather than by hand, because it owns the date, header, section placement, and entry shape:

```bash
python3 .claude/scripts/daily-log-append.py {skill-tag} '{one-line summary}'
```

Keep the single quotes, and write a summary that contains no single quote. Inside double quotes the shell runs a `$(...)` or a backtick from the summary.

## Entry Format

Append under `## Sessions`:

```
- {HH:MM} | {skill-tag}: {one-line summary}
```

Only the `## Sessions` section is parsed as the canonical daily-log stream.
Use the helper even after a commit snapshot has been appended. The quality scan flags misplaced entries. When no journal exists, the recap reader also recovers timestamped entries from legacy sections and collapses repeated commit snapshots without changing the original log.

`.claude/hooks/daily-log-format-guard.sh` blocks Edit, Write and MultiEdit calls that add a `- HH:MM ...` line in any other shape to a dated log. A shell append such as `echo >>` is not checked, so use the helper for every real-time entry.

### Skill Tags (canonical)

Renames only - i.e. tags where the form differs from the command name. Every other `/nase:*` skill uses the command name with the `/nase:` prefix stripped (e.g. `wrap-up`, `today`, `tech-digest`, `reflect`, `kb-update`, `kb-review`).

| Skill | Tag | Notes |
|-------|-----|-------|
| `/nase:discuss-pr` | `review` | Renamed for log brevity |
| `/nase:estimate-eta` | `estimate` | Renamed for log brevity |
| `/nase:design --auto` | `auto-design` | Sub-mode of design |
| `/nase:design --grill` | `grill` | Sub-mode of design |
| `/nase:kb-review --gaps` | `kb-gap-detect` | Sub-mode of kb-review; keeps the retired command's tag so earlier log lines still match |

## Rules

- One line per entry. No multi-line blocks.
- Include repo name or PR number when relevant: `fsd: {repo-name} — add watchdog function ({pr_number})`
- Append immediately when the action completes - do not batch entries.
- Script-written entries use the same shape, e.g. `- 10:42 | worktree: removed \`/tmp/foo\``.
- Files such as `workspace/logs/{YYYY-MM-DD}-sre-tracker.md` use a separate tracker schema and are excluded from daily-log quality checks.

## Self-logging rule (mandatory for tracked skills)

Skills that need to show up in completion history MUST append their own bullet on completion. Telemetry records slash-command activation and tool outcomes, but the daily-log bullet is the durable completion audit record.

Format: the standard entry shape above (`- {HH:MM} | {skill-tag}: {summary}`), using the skill's canonical tag from *Skill Tags* above. Skip the bullet and the completed work is absent from the daily audit trail.
