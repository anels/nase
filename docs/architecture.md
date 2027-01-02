# nase architecture

How hooks, skills, KB, and feedback loops fit together. For setup and command reference, see [README.md](../README.md).

---

## Layout

```
.claude/
  agents/              project-level Claude Code subagents
  commands/nase/       compact slash-command entrypoints
    workspace/         generated /nase:workspace:* wrappers (git-ignored)
  hooks/               hook entry points wired in settings.json (shell shims, Python bodies alongside)
  docs/                shared and on-demand phase docs referenced by skills
  scripts/             utility scripts (date resolution, KB search, stats)
  skills/              local Claude Code skills (git-ignored)
  roles.yaml           subagent model + effort routing
  settings.json        hook registrations
  settings.local.json  local settings overrides (git-ignored)
docs/                  architecture and reference docs
  assets/              diagram SVGs embedded by architecture.md
evals/                 offline eval cases for high-frequency skills
tests/                 local/CI validation gates
workspace/             git-ignored; per-user content
  kb/                  knowledge base (projects/, general/, ops/, cross-project/)
  efforts/, journals/, recaps/, logs/, stats/, tasks/, skills/, tmp/, ...
.local-paths           machine-specific paths (backup target, repo paths)
CLAUDE.md              identity + operating rules
README.md              setup and command reference
```

The kit (`.claude/`, `CLAUDE.md`, `README.md`, `docs/`) is checked in, except local `.claude/settings.local.json`, `.claude/skills/`, and generated `.claude/commands/nase/workspace/` wrappers. `workspace/` is git-ignored; `git pull` updates kit files only.

---

## Hooks that gate tool calls

![How a nase tool call is gated: the prompt contract shapes a Claude Code tool call, PreToolUse hooks either deny it or route it down a staged workspace write or a payload-bound external manifest, and PostToolUse hooks append telemetry.](assets/control-flow.svg)

Hooks are registered in `.claude/settings.json`. Every registration calls `.claude/scripts/hook-dispatch.sh` with the hook file name, which resolves the project root (`NASE_ROOT`, then `CLAUDE_PROJECT_DIR`, then `git rev-parse --show-toplevel`), exports it as `NASE_ROOT`, and execs `.claude/hooks/<name>`. Shell output and exit codes feed back into model context. The entries of the guards in `is_guard_hook` also set `onFailure: "block"`, so Claude Code 2.1.295 or later blocks the call when a guard times out, crashes, or cannot start. No other hook may set it, because a tracker or a reminder must never stop work.

| Hook | Event | Script | Behavior |
|------|-------|--------|----------|
| `SessionStart` | New Claude Code session | `session-start.sh` | Creates `workspace/logs/YYYY-MM-DD.md` if missing; adds the `[language]` context line from `workspace/config.md` `## Language`, or a `/nase:init` prompt when that file is missing; alerts if last backup had an error or target unreachable; archives tech-digest entries older than 30 days through the shared mutation lock and an fsynced per-source transaction journal under `.nase-locks/`; pending journals bypass the normal source-exists gate; retry validates the exact journal removal plan against the original source before completing all yearly archives and publishing the bound after-image; then the journal is deleted and its directory fsynced; syncs `workspace/skills/*.md` into `/nase:workspace:*` command wrappers and removes legacy generated native mirrors; `/nase:doctor` checks source-wrapper integrity plus mirror cleanup against the ignored manifest; suggests `/nase:reflect` if commits exist for today |
| `UserPromptSubmit` | User prompt submitted | `style-edit-detect.sh` | Detects likely style corrections on Slack/PR/external-doc drafts and injects a reminder to log a `[STYLE-DELTA]` for later consolidation |
| `UserPromptSubmit` | User prompt submitted | `track-skill-prompt.sh` | Records `/nase:*` recognition as `event_type:"requested"`; recognition is not usage or success |
| `UserPromptExpansion:nase:*` | Slash command expanded | `track-skill-prompt.sh` | Records actual slash expansion as `event_type:"activated"` in `workspace/stats/skill-usage.jsonl` |
| `PreToolUse:Bash\|Monitor\|PowerShell` | Before every `Bash`, `Monitor`, or `PowerShell` tool call | `block-dangerous-git.sh` | Rejects known destructive git patterns (see list below) before they execute |
| `PreToolUse:Bash\|Monitor\|PowerShell` | Before every `Bash`, `Monitor`, or `PowerShell` tool call | `external-cli-write-guard.sh`, `gh-api-read-guard.sh` | Rejects raw GitHub, ADO, Azure, Kubernetes, and Terraform mutations and denies a guarded-CLI invocation it cannot parse; it bounds honest mistakes, not a determined caller (see `.claude/docs/mutation-reference.md`); approved actions run through a payload-bound manifest |
| `PreToolUse:Slack write tools` | Before any Slack tool that writes | `slack-send-guard.sh` | Blocks the 10 Slack write tools `slack_send_message`, `slack_schedule_message` (a scheduled send is still a send), `slack_add_reaction`, `slack_create_conversation`, `slack_add_list_record`, `slack_update_list_record`, `slack_add_list_comment`, `slack_update_list_comment`, `slack_create_list`, and `slack_update_list`, plus `slack_complete_file_upload` when it carries a `channel_id` (an upload with no channel stays private and is allowed). `slack_create_canvas` and `slack_update_canvas` are deliberately not matched (see `.claude/docs/external-mutation-policy.md`), and `slack_send_message_draft` goes through `prose-lint-guard.sh` |
| `PreToolUse:slack_send_message_draft` | Before a Slack draft is created | `prose-lint-guard.sh` | Runs `prose-lint.py` over the draft body. Blocks on mechanical gate findings (embed link, bare URL ending a line whose next line is non-empty, literal bullet character, emoji-led bullet, bold-term definition list, em dash) and on a register-marker count above the threshold. The Slack gates restate `.claude/docs/slack-draft-style.md` Formatting Mechanics, which stays their source of truth. Fails open when `jq`, `python3`, or the linter is missing. Disable per-run with `NASE_PROSE_LINT=0`. Never a verdict on authorship - see `.claude/docs/plain-writing-guard.md` Part 5 |
| `PreToolUse:Jira mutations` | Before Jira writes | `jira-write-guard.sh` | Requires a fresh `workspace/.jira-write-token`; publication, validation, atomic consumption, and audit logging share the repo-wide workspace mutation lock. Covers both comment tool generations (`addCommentToJiraIssue`, `addOrEditJiraIssueComment`) |
| `PreToolUse:Confluence writes` | Before Confluence content writes | `confluence-size-guard.sh` | Blocks bodies over 70000 bytes to avoid truncation/partial writes, and blocks an unset or unaccepted `contentFormat`. Matches both MCP tool generations: `create/updateConfluencePage` (top-level `contentFormat`, `adf`/`html`/`markdown`) and `create/updateConfluenceContent` (`body:{format,value}`, `html`/`markdown` plus the non-doc `svg`/`csv`/`url`) |
| `PreToolUse:executeWrite`, `executeDestructive` | Before an Atlassian generic write runner | `atlassian-generic-write-guard.sh` | Blocks both. The generic runner can perform any catalog write under an opaque `{name, cloudId, inputs}` payload, so it bypasses the Jira token gate and the Confluence format/size cap. Read-only `discover` and `executeRead` are not matched |
| `PreCompact` | Before context compaction | `pre-compact-notice.sh` | Never blocks and never writes. Emits a `systemMessage` that names what the next session will not have unless it is written down first (active repo, path and branch, task and plan, changed files, the verification run, the effort doc path) and tells the post-compaction session to re-read the effort doc |
| `PreCompact` | Before context compaction | `pre-compact-archive.sh` | Rotates `workspace/tasks/lessons.md` entries marked `> Promoted →` and older than 90 days into `lessons-archive.md` when the file exceeds 80 KB; a pending journal bypasses the size gate; the per-source journal is fsynced before archive commits, retry reuses its original markers and exact validated after-image, and journal removal follows source cleanup; archive and journal paths must remain lexical regular files under safe repository parents; moves `workspace/efforts/done/*.md` older than 60 days with no-clobber guarded moves |
| `PreCompact` | Before context compaction | `repo-guidance-notice.sh` | Forgets which guidance files the compacting session or subagent was told about and has read, and whether the gate already blocked it, because compaction removes the notice from the conversation. |
| `Stop` | After every assistant turn | `stop-todos.sh` | Warns if no session notes were written |
| `SessionEnd` | Session end | `stop-backup.sh` | Appends today's commit summary to the daily log; creates a timestamped zip backup of `workspace/` at `.local-paths`'s `backup-target`; applies retention cleanup; writes status to `workspace/logs/.backup-status` |
| `Stop` | After every assistant turn | `stop-claim-check.sh` | Runs `.claude/scripts/claim-check.py` over the transcript and emits one `systemMessage` when a "tests pass / build clean" claim has no passing verification run behind it, or when files changed after the last passing run. Fails open and never blocks |
| `StopFailure` | Session failed before normal stop | `track-session-failure.sh` | Appends a redacted bounded failure summary to `workspace/stats/session-failures.jsonl` |
| `PostToolUse:Read\|Grep\|Glob\|Bash\|PowerShell` | After a `Read`, `Grep`, `Glob`, `Bash`, or `PowerShell` tool call | `track-kb-read.sh` | Appends KB file read events to `workspace/stats/kb-usage.jsonl`; only logs `workspace/kb/**/*.md` and `workspace/kb/**/*.sql`, excludes `.domain-map.md`, and uses session-local active skill context when available |
| `PostToolUse` and `PostToolUseFailure`: `Read\|Grep\|Glob\|Bash\|PowerShell\|Edit\|Write\|MultiEdit` | After a call that touches a repo outside the workspace, also when the call failed (non-blocking) | `repo-guidance-notice.sh` | Lists the target repo's guidance files that apply to the touched paths (`CLAUDE.md`, `AGENTS.md`, their imports, and matching `.claude/rules/`), once per file for each session or subagent. Lists paths only, never content. `.claude/scripts/repo_guidance.py` finds the files; with `--ref` it reads one commit instead of the checkout, which the PR commands use. State is under `nase-repo-guidance-<user>/` in the temp directory. `NASE_REPO_GUIDANCE=0` turns off the notice and the gate. |
| `PostToolUse:Skill` | After every `Skill` tool call | `track-skill.sh` | Records `tool_succeeded` or `tool_failed` with source and session ID. Usage reports count activations, then fall back compatibly for legacy records. |
| `PostToolUseFailure` | After a failed tool call | `track-tool-failure.sh` | Appends a redacted bounded tool failure summary to `workspace/stats/tool-failures.jsonl` without storing tool input |
| `PostToolUse:Edit\|Write\|MultiEdit` | After editing/writing `.sh` files | `post-edit-shellcheck.sh` | Runs `shellcheck -S warning` on the edited file and returns exit 2 with diagnostics when shellcheck fails |
| `PostToolUse:Edit\|Write\|MultiEdit` | After editing/writing `.py` files | `post-edit-ruff.sh` | Runs `ruff check` on the edited file and returns exit 2 with diagnostics when ruff fails. Ruff discovers its config from the edited file's directory upward, so an edit in another repo is judged by that repo's rules. Exits 0 when ruff is not installed. |
| `PreToolUse:Edit\|Write\|MultiEdit` | Before editing/writing source files (non-blocking) | `pre-edit-write-fact-force.sh` | Inspired by ECC's [`gateguard-fact-force.js`](https://github.com/affaan-m/ECC/blob/main/scripts/hooks/gateguard-fact-force.js). On the first edit to a source file (`.py .ts .tsx .js .jsx .go .cs .rb .rs .java .sh .kt .swift .cpp .c .h`) per session, emits `hookSpecificOutput.additionalContext` demanding three concrete facts before the change is applied: callers, public-API impact, and the originating instruction. Skips `workspace/`, `docs/`, `tests/`, markdown/JSON/YAML, and brand-new files. Session state lives at `${TMPDIR}/nase-fact-force.${session}.state` with 30-minute inactivity expiry and a 500-entry cap. Disable per-run with `NASE_FACT_FORCE=0`. |
| `PreToolUse:Edit\|Write\|MultiEdit` | Before a dated daily log is edited (blocking) | `daily-log-format-guard.sh` | Runs `daily-log-line-check.py` over the lines the call adds to `workspace/logs/YYYY-MM-DD.md` and blocks any `- HH:MM ...` line that is not `- HH:MM \| tag: summary`, naming `daily-log-append.py`. Lines already in the file are not judged, tracker logs are ignored, and it fails open when it cannot parse the payload. Shell appends are not covered. Escape hatch `NASE_DAILY_LOG_GUARD=0` |
| `PreToolUse:Edit\|Write\|MultiEdit` | Before the first edit in a repo outside the workspace (observe mode) | `repo-guidance-gate.sh` | Blocks an edit while an applicable guidance file of that repo is unread, at most once per repo for each session or subagent, and again after compaction. Fails open. Listed in `NASE_HOOK_OBSERVE`, so today it only logs to `workspace/stats/hook-observe.jsonl`. |
| `PreToolUse:Edit\|Write\|MultiEdit` | Before a KB entry file is edited directly (observe mode) | `kb-direct-write-guard.sh` | Runs `kb-direct-write-check.py`, which builds the file as the call would leave it and blocks when it adds a `block` finding from `kb-hygiene-scan.py → Admission Scan` that the current file does not carry, the same rule `workspace-write-guard.py` enforces with exit `6`. The domain map and `projects/verification/` are not checked. Fails open. Listed in `NASE_HOOK_OBSERVE`, so today it only logs to `workspace/stats/hook-observe.jsonl`. Escape hatch `NASE_KB_DIRECT_WRITE_GUARD=0` |
| `SubagentStop` | Subagent completed | `track-subagent.sh` | Appends a bounded subagent summary to `workspace/stats/subagent-usage.jsonl` without storing assistant message text |

A hook named in `NASE_HOOK_OBSERVE` runs in observe mode. The dispatcher runs it, appends one line to `workspace/stats/hook-observe.jsonl` when it exits 2, and then exits 0. The line holds the time, hook name, tool name, session id, and tool use id. It holds no stderr and no tool input, because either can hold a secret. The seven guard hooks in `is_guard_hook` ignore the list. The rollout rule is in `.claude/rules/workspace-maintenance.md`.

`WorktreeCreate` is intentionally not wired. In Claude Code that hook replaces the default worktree creation behavior and must print the created path. `WorktreeRemove` is not wired either, because it fires only for worktrees that a `WorktreeCreate` hook created.

### `block-dangerous-git.sh` rejection scope

`block-dangerous-git.sh` is defense-in-depth for common destructive git mistakes, not a full shell sandbox.

Known patterns rejected at the `PreToolUse:Bash` layer before they execute:

- `git reset --hard`
- `git clean -f` (any variant)
- `git branch -D`
- `git checkout .` / `git restore .`
- `git config --global`
- `--no-verify` / `--no-gpg-sign` on write-oriented git commands
- `git push` to `main` / `master` / `develop` / `release/*` (any form: `refs/...`, `HEAD:branch`, etc.), except a plain push of an explicit refspec to `main` / `master` / `develop` of a GitHub repo listed in `NASE_DIRECT_PUSH_REPOS`, when every push URL of the literal remote resolves to a listed repo
- `git push --force` to `main` / `master` / `develop`
- `git tag -f` / `git tag --force` / `git tag -d` / `git tag --delete`
- `git reflog expire`
- Remote branch deletion (`:branch` syntax, `--delete`)

The hook parses Bash tool-call JSON with `jq`, splits executable segments on shell separators while ignoring quoted separators, normalizes common launchers/env assignments/absolute git paths/global options, then applies the destructive-git policy. It intentionally covers known patterns only.

Automated worktree cleanup routes through `.claude/scripts/worktree-cleanup.py`.
It verifies the live remote OID and complete dirty state, refuses primary or
in-progress worktrees, and rejects index entries hidden by assume-unchanged,
skip-worktree, or fsmonitor-valid flags. It atomically claims and locks the path
with `git worktree move`. Portable Git has no atomic delete-if-clean operation,
so a final scan cannot safely justify automatic removal. A temporary local ref
pins detached HEAD through the claim.

Regression tests live in `tests/hooks/test-block-dangerous-git.sh` and `tests/hooks/test-block-dangerous-git-shells.sh`. Add bypass-shaped cases whenever parsing tightens. Missing/unparseable `jq` input blocks the Bash call.

### `/nase:prep-merge` content identity checks

After the rebase, `/nase:prep-merge` runs `.claude/scripts/content-identity.py same-patch` to prove the branch's own diff did not change, and re-runs the full verification when it did. After the squash it runs `same-tree` to prove the squashed commit holds exactly the tree that was verified.

A non-zero exit from either check stops the run before any push. The checks compare content, not commit messages.

### `/nase:skill-audit`

`.claude/scripts/skill-audit-scan.py` deterministically scans skill files for command injection, prompt injection, data exfiltration, credential exposure, unsafe file operations, and supply-chain leads, then seeds privilege-boundary review for dangerous surfaces. `/nase:skill-audit` verifies context-sensitive leads and evaluates privilege hygiene before returning PASS / WARN / FAIL per file. The audit also runs during `/nase:kb-teamshare import` when teammate skills are imported.

### `/nase:design` telemetry blast-radius check

`.claude/docs/design-research.md` Part B requires AppInsights and Azure Functions telemetry designs to enumerate affected alert families and include a dedicated risk and mitigation.

---

## Feedback loops in skills

Stateful skills read prior output and adjust later behavior.

- **Estimate calibration** - `/nase:wrap-up` compares `- {HH:MM} | estimate:` log lines with actual elapsed time. Drift > 30% writes a calibration note for `/nase:estimate-eta`.
- **Independent verifier gates** - review/handoff skills hand their artifact to one fresh-context read-only subagent for a second read. The reviewer is local, so there is no availability branch and no skip path; findings must still be verified against repo evidence.
- **Pushed-amend guard** - `/nase:improve-commit-message` first fetches every configured remote head into fresh remote-tracking refs, then runs `git branch -r --contains HEAD`. A pushed HEAD requires exact approval for the current SHA and proposed message immediately before amend, and cannot inherit approval from `--auto-accept` or an earlier workflow prompt. A failed remote refresh is treated as possibly pushed and uses the same exact approval gate. The next push requires `--force-with-lease`. Publish state is only one of the two axes: a HEAD on `main`, `master`, `develop`, `release`, or `release/*` also withholds `--auto-accept` even when nothing has been pushed, because remote containment cannot tell you whether the branch is protected.
- **Notability bar on KB writes** - `/nase:learn` aborts the write if extracted content is generic (e.g. "HTTPS encrypts traffic"). Gate documented in `.claude/docs/kb-template.md`.

---

## Cross-repo awareness

`/nase:onboard` runs `.claude/docs/cross-repo-validation.md` before promoting a shared claim, reading each repo's `## Outbound Calls` table and checking target repos' `## Inbound Endpoints` / API surface KB sections. Mismatches are surfaced in the report and summarized in `## Cross-Validation Notes`.

Brittle Boundaries (`.claude/docs/kb-template.md -> ## Brittle Boundaries`) records each repo's top 3 high-risk areas plus a touch protocol.

## Workspace write safety

Durable workspace writes use a stage-then-apply shape. Skills write proposed
content to `workspace/tmp/`, show a diff, bind the staged SHA-256, then check
target mtime/hash again before applying. The shared mutation lock and no-clobber
publish prevent helper-mediated writers from overwriting each other.

Append-only logs and JSONL stats are exceptions; they may append directly but
must not rewrite existing entries. KB usage events live in
`workspace/stats/kb-usage.jsonl`; `.domain-map.md [last-loaded]` remains
hygiene metadata, not authoritative usage telemetry.

## Runtime configuration

Workspace skills should read drift-prone org/project/page/model/tool values from
`workspace/config.md` or a documented repo-local source before using hardcoded
fallbacks. Tool and model names are runtime-probed where possible, because
connector names, Claude Code subcommands, and model aliases change over time.

## Reference integrity

`tests/check-shared-doc-refs.sh` validates both `.claude/docs/*.md` and
`workspace/skills/docs/*.md` references from core commands, shared docs, and
workspace skills. This catches deleted or renamed shared-doc dependencies before
they break a skill at runtime.

---

## Bug-class generalization in PR comments

`/nase:address-comments` Phase 6 (`Cross-reference identifier audit`): when a reviewer flags one incorrect identifier in docs/comments, grep the rest of the diff for the same pattern instead of fixing only that line.

---

## Tech-debt audit vocabulary

`/nase:tech-debt-audit` Step 3 uses Ousterhout vocabulary - findings are categorized as:

- Shallow modules (interface nearly as complex as the implementation)
- Layering violations (business logic in controllers / API handlers)
- Plus a deletion test to validate that proposed abstractions earn their keep

CI rot detection: checks `.trx` test results rather than counting `[Fact]` attributes (parameterized tests can be silently skipped), and flags `test -f binary` patterns in CI YAML that mask self-hosted runner version drift.

---

## Model routing

Project-level Claude Code subagents live in `.claude/agents/`. They are Markdown files with frontmatter that Claude Code can invoke directly or use as agent-team teammate types.
Use them when a repeated workflow needs isolated, read-only candidate gathering or specialist review. The one agent that edits files is `fsd-phase-implementer`, which implements a single `/nase:fsd` phase with a fixed tool list.

A persisted agent's `tools:` frontmatter is the only enforced subagent tool whitelist. `.claude/roles.yaml` defines lightweight local role names for workflow prompts that do not need a persisted subagent file. A role supplies model, effort, and a prompt prefix as advisory metadata. The Agent tool in this Claude Code build has no `tools` parameter, so a spawn site names the role and does not claim a whitelist:

| Role | Model | Effort | When to use |
|------|-------|--------|-------------|
| `lookup` | `haiku` | `low` | Data gathering, grep/glob, scans. Includes prompt prefix "This is a simple lookup - keep reasoning minimal." |
| `worker` | `sonnet` | `medium` | Code changes, KB updates, debugging, reviews. Default. |
| `verifier` | `sonnet` | `medium` | Spec-vs-artifact checks and review-thread verification. Read-only by prompt prefix. |
| `checker` | `haiku` | `medium` | Per-item checks with a closed answer set, read-only by prompt prefix. Used only for the bot-comment batch-verify in `/nase:discuss-pr`. |
| `architect` | `opus` | `high` | Unfamiliar codebases, security, architecture, design. |

Default to `worker`; do not use `architect` for `lookup` work. Each role also carries an `effort:` tier; size it to the task via the Effort scaling rule in `roles.yaml` (drop one tier for trivial/mechanical sub-steps, raise one for complex/ambiguous work or for the re-run of a check that just failed - model and effort move independently). Automated effort/model downgrade requires a quality eval gate first.

---

## Lifecycle: knowledge → daily workflow → knowledge

![The nase operating loop: six skill stations run clockwise from knowledge intake to skill extraction, each writing durable state back to the shared workspace record.](assets/lifecycle-loop.svg)

- Ring: `/nase:onboard` and `/nase:learn` bring context in, `/nase:today` plans against live effort state, `/nase:fsd` and `/nase:discuss-pr` do the work, `/nase:reflect` names the lessons, `/nase:wrap-up` closes the day, and `/nase:extract-skills` distills repeated workflows. Extracted skills and unanswered questions feed the next intake pass.
- Hub: every station writes durable state back to `workspace/` - `kb/`, `efforts/`, `logs/`, `tasks/lessons.md`, `journals/`, `skills/`. Nothing in the loop is durable outside that directory, and `workspace/` is git-ignored.
- Off-ring: `/nase:tech-digest` writes `workspace/recaps/tech-digest-{YYYY-MM-DD}.md` on request; its KB write is a separate gated follow-up, so it is not part of the daily cadence.

---

## Effort lifecycle

An effort is one file, `workspace/efforts/{slug}.md`. `/nase:design` creates it, later skills
edit it in place, and the state is the file: frontmatter `status:` plus the checked
`## Lifecycle` rows are the record, with no live sync loop.
`.claude/docs/effort-lifecycle.md` owns the vocabularies, the stage mapping, the
per-skill edits, and the terminal destination; `.claude/scripts/validate_effort.py`
is the offline gate over the whole efforts tree.

### Who does what

![Effort delivery flow: ten steps from design and grill through human approval, implementation, review, merge, post-deploy validation and the monthly rollup, split across the AI engineer, the human, and GitHub.](assets/effort-delivery.svg)

Two steps need you at the keyboard: approving the plan and merging the PR. Reviewers and CI sit
in the GitHub lane; every other step is a skill, and each one hands on either the effort document
or the pull request. Two skills are deliberately off the diagram because they sit beside the
hand-off rather than in it: `/nase:request-review` stages the reviewer DM after BUILD, and
`/nase:discuss-pr` drafts findings on a PR without changing its state.

### Status transitions

![Effort lifecycle states: planned, in-progress, merge-ready, awaiting-deploy and completed on the main path, with return paths through needs-revision and blocked.](assets/effort-states.svg)

- The state is the file: the skills write frontmatter `status:` and tick `## Lifecycle` rows as
  work happens; `validate_effort.py` is the offline gate that checks the vocabulary, the
  stage/status agreement, and terminal delivery evidence. There is no live reconciliation loop.
- An effort leaves `workspace/efforts/` only on a terminal move. `tracking_only: true` skips
  `done/` and files straight into `archive/{YYYY}/` instead of inflating the delivery record.
- `/nase:effort-rollup` reads `done/` as the month's delivery, which is why an effort must not be
  closed before its post-deploy validation rows are checked.

---

## Workspace layout

### Kit (tracked in git)

```
nase/
  .claude/
    agents/             project-level Claude Code subagents
    commands/nase/      slash commands (one file each)
      workspace/        generated /nase:workspace:* wrappers (git-ignored)
    hooks/              hook entry points (shell shims, Python bodies alongside)
    skills/             local Claude Code skills (git-ignored)
    roles.yaml          subagent model + effort routing
    docs/               shared algorithm docs
    scripts/            utility scripts
    settings.json       hook registrations
    settings.local.json local settings overrides (git-ignored)
  .github/
    workflows/validate.yml
    CODEOWNERS
  .githooks/
    pre-push            credential scan; runs once core.hooksPath is .githooks
  docs/                 this directory
    assets/             diagram SVGs embedded by architecture.md
  evals/                offline eval cases and fixtures
  tests/                CI gates
  .gitleaks.toml        credential scan config for CI and pre-push
  CLAUDE.md
  README.md
```

### `workspace/` directory (git-ignored, created by `/nase:init`)

```
workspace/
  config.md             AI engineer name + workspace name + backup retention + language
  context.md            repo list + domain patterns
  tech-digest-config.md sources + filter topics + output sections for /nase:tech-digest
  kb/
    .domain-map.md      project-domain → kb file mappings
    projects/           one file per repo
      tech-debt/        tech debt audit reports
      decisions/        PR decisions + incident logs
    general/
      workflow.md
      debugging.md
      <your-stack>.md
      tech-trends.md    rolling tech digest with source links and actionable workflow notes
    cross-project/
    ops/
  stats/
    skill-usage.jsonl   append-only activation and tool-outcome telemetry for /nase:*
    kb-usage.jsonl      append-only log of which skills used which KB files
    kb-usage-YYYY-MM-DD.md  generated /nase:stats kb-usage report
    review-patterns.jsonl  review pattern ledger for /nase:discuss-pr (recurrence counter, TTL 180 days)
    report-YYYY-MM-DD.md
  logs/                 daily work logs + .backup-status
  journals/             end-of-day wrap-up files
  recaps/               weekly/monthly recap reports
  skills/               auto-extracted reusable patterns
  efforts/              design docs with lifecycle tracking
    done/               completed efforts
  scripts/, plans/, docs/, reports/, tmp/, memory/
  tasks/
    lessons.md
    todo.md
```

`.local-paths` lives at the workspace root (not inside `workspace/`) so it survives a `workspace/` deletion or restore.

Restore is a directory transaction owned by `.claude/scripts/restore-workspace.py`. Inspection binds the selected archive and current workspace inventory into a manifest. Apply and recover share the repository mutation lock, extract to a validated sibling candidate, journal `prepared` / `old_moved` / `new_promoted`, and promote with directory renames. A non-empty prior workspace remains in a unique `workspace-pre-restore-{timestamp}-{uuid}/workspace` snapshot until the user removes it. Direct extraction or copy into live `workspace/` is unsupported because it bypasses the preview and recovery contract.

| Path | In git? | Reason |
|------|---------|--------|
| `.claude/` | Yes, except `.claude/settings.local.json`, `.claude/skills/`, and `.claude/commands/nase/workspace/` | Shared workflow improvements; local settings/skills and generated wrappers stay local |
| `CLAUDE.md` | Yes | Identity + operating rules |
| `README.md`, `docs/` | Yes | Setup + reference docs |
| `.local-paths` | No | Machine-specific paths |
| `workspace/` | No | Project-specific content |

---

## Where to read next

- Skill source: `.claude/commands/nase/*.md` - one compact entrypoint per command, owning its public interface, state handoffs, and standing safety rules
- Shared and phase docs: `.claude/docs/*.md` - algorithms loaded only by the workflow phase that needs them
- Offline evals: `evals/pr-review/` covers PR/review and `evals/core-workflows/` covers high-frequency lifecycle workflows; `.claude/scripts/pr-review-eval.py` validates and scores both schema-v1 sets.
- Skill context telemetry: `.claude/scripts/skill-usage-report.py` converts activation/outcome JSONL into tier counts and approximate entrypoint context hotspots without treating estimates as billing truth.
- Repeat-error rate: `.claude/scripts/recurrence-report.py` counts known error kinds per 1000 tool calls in the Claude Code transcripts of this workspace and keeps daily counts, never command text, in `workspace/stats/recurrence.jsonl`.
- Diagrams: `docs/assets/*.svg` are hand-maintained inline SVG, edited in place. Keep each one's `<title>`/`<desc>` and its `id` prefix in sync with the file name.
- Hook regression tests: `tests/hooks/` - exercise every block/allow case for `block-dangerous-git.sh`
- CI gates: `.github/workflows/validate.yml` and `tests/check-all.sh`
