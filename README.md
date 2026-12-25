# nase - A personal AI engineering workspace for Claude Code
```

 ████████    ██████    █████   ██████
▒▒███▒▒███  ▒▒▒▒▒███  ███▒▒   ███▒▒███
 ▒███ ▒███   ███████ ▒▒█████ ▒███████
 ▒███ ▒███  ███▒▒███  ▒▒▒▒███▒███▒▒▒
 ████ █████▒▒████████ ██████ ▒▒██████
▒▒▒▒ ▒▒▒▒▒  ▒▒▒▒▒▒▒▒ ▒▒▒▒▒▒   ▒▒▒▒▒▒

```

A [Claude Code](https://claude.ai/code) workspace for AI-assisted engineering across multiple repos: repo memory, workflow commands, lifecycle hooks, daily logs, and backups.

> **Name origin**:
> **nase** can mean ***N***ot ***A*** ***S***oftware ***E***ngineer, ***N***ot ***A***I ***S***oftware ***E***ngineer, or the recursive ***N***ase is an ***A***ssistant for ***S***oftware ***E***ngineer. It also sounds like 那谁 (*nà shuí*) in Chinese - "hey, whatsyourname".

---

## Quick start

### Prerequisites

- **[Claude Code CLI](https://code.claude.com/docs/en/overview)** - required
- **Git** - required for hooks and report commands
- **[GitHub CLI (`gh`)](https://cli.github.com/)** - required for PR metadata, diffs, reviews, and PR creation workflows
- **7z or zip** - required for backups; 7z/7zz is also required to inspect and restore legacy `.7z` backups
- **jq** - required by hooks that parse Claude Code lifecycle JSON (`block-dangerous-git.sh`, external-write guards, `track-skill.sh`, telemetry hooks)
- **python3 (3.14+)** - required by date-range helpers, transactional workspace restore, and tech-digest archival

macOS:

```bash
brew install git gh jq sevenzip python3
```

Windows (PowerShell; Git for Windows also provides the Bash that the hooks run in):

```powershell
winget install --id Git.Git -e
winget install --id GitHub.cli -e
winget install --id jqlang.jq -e
winget install --id 7zip.7zip -e
winget install --id astral-sh.uv -e
```

Then open a new terminal and install Python through uv, because the hooks call `python3`
and the python.org installer may provide only `python`:

```powershell
uv python install 3.14 --default
uv python update-shell
```

Add `C:\Program Files\7-Zip` to your `PATH`, because its installer does not.

Open one more new terminal before you go on. Check that `python3 --version` prints 3.14 or
later and that `git`, `gh`, `jq`, and `7z` (`7zz` on macOS) all run.

### Install and first run

```bash
git clone https://github.com/anels/nase.git my-workspace
cd my-workspace
claude                        # open Claude Code in this directory
```

Then inside Claude Code:

```
/nase:init                    # set AI name, configure backup & language, create workspace/
/nase:onboard /path/to/repo   # onboard a repo (local path or GitHub URL)
/nase:onboard                 # refresh ALL already-onboarded repos from workspace/context.md
/nase:today                   # morning kickoff - what to focus on today
```

Run `/nase:help` anytime for the full command overview.

Optionally, add a shell alias to launch nase from anywhere:

<details>
<summary>bash / zsh (~/.bashrc or ~/.zshrc)</summary>

```bash
# Claude Code - nase workspace (adjust path to your clone location)
nase() { cd ~/my-workspace && claude "$@"; }
```

</details>

<details>
<summary>PowerShell ($PROFILE)</summary>

```powershell
# Claude Code - nase workspace (adjust path to your clone location)
function Invoke-NaseClaude { Set-Location "$HOME\my-workspace"; claude @args }
Set-Alias -Name nase -Value Invoke-NaseClaude
```

</details>

Then run `nase` from any terminal to open Claude Code in the workspace.

> **Tip**: `--dangerously-skip-permissions` auto-approves tool calls but removes Claude Code's confirmation layer. Keep it off unless you trust the local hooks and tests.

### Recommended agent CLI tools

These are optional. nase still runs without them; `/nase:doctor` reports missing
tools as warnings so skills can fall back cleanly.

Baseline macOS install:

```bash
brew install ripgrep fd yq shellcheck shfmt ruff
```

Useful daily add-ons:

```bash
brew install ast-grep gitleaks difftastic duckdb ccusage
```

Generate task-specific availability and Homebrew install commands:

```bash
python3 .claude/scripts/tool-availability.py --all --format table
python3 .claude/scripts/tool-availability.py --all --missing --install brew
```

Narrow tools such as `actionlint`, `semgrep`, `trivy`, `lychee`, `hadolint`,
`rga`, `qsv`, `http`, `grpcurl`, `markitdown`, `pandoc`, `poppler`, `qpdf`,
`magick`, and `hyperfine` are detectable by `/nase:doctor --deep`; install them
only when a workflow needs that evidence. Python-package tools such as
`markitdown` may show a non-Homebrew install hint in the availability table;
`--install brew` only prints Homebrew-installable formulas. Selection rules live
in `.claude/docs/cli-tooling.md`.

### MCP servers

| MCP | Used for | Setup |
|-----|----------|-------|
| **Atlassian** (Confluence + Jira) | `/nase:onboard` reads Confluence docs; Jira ticket lookup in reports | [Atlassian Rovo MCP Server](https://support.atlassian.com/atlassian-ai-gateway/docs/use-atlassian-rovo-mcp-server/) |
| **Slack** | `/nase:request-review` - resolves GitHub handles to Slack users and stages DM drafts; direct sends are blocked by a hook | [Slack MCP Server](https://docs.slack.dev/ai/slack-mcp-server/) |
| **ms-learn** | Microsoft Learn grounding for Microsoft surfaces (`.claude/docs/ms-learn-grounding.md`); the only server declared in the project's `.mcp.json` | Declared in `.mcp.json` (`https://learn.microsoft.com/api/mcp`); no setup needed |

[Configure MCP servers](https://code.claude.com/docs/en/mcp) with `claude mcp add`; Claude Code stores project-scoped servers in `.mcp.json` and user- or local-scoped servers in `~/.claude.json`. GitHub workflows use `gh` CLI by default.

---

## What nase is

A personal AI engineering workbench for Claude Code. It is organized like a
small kernel around Claude Code: Markdown commands define workflows, lifecycle
hooks gate risky tool calls, scripts provide deterministic checks, and
`workspace/` holds human-readable state.

- **Human-readable memory** - `workspace/kb/projects/<repo>.md` plus shared `workspace/kb/general/`; `/nase:onboard` populates them and curates what aged out (`--no-curate` skips that pass), so tasks load only relevant files instead of dumping the whole repo into context.
- **35 Markdown commands** - daily kickoff, onboarding, design, implementation, PR review, KB hygiene, wrap-up. See [Available commands](#available-commands).
- **Lifecycle hooks** - block destructive git and guard high-risk external writes, back up `workspace/`, log `/nase:*` usage, and run validation helpers. See [Hooks at a glance](#hooks-at-a-glance).
- **Evidence loops** - PR/review/audit commands require repo evidence, focused tests, explicit AI-provenance checks where relevant, and an independent read-only verifier pass before outward-facing writes.
- **Offline skill evals** - `evals/pr-review/` covers PR/review flows; `evals/core-workflows/` covers design, daily, learning, onboarding, incident, and deployment flows.

`workspace/` content persists locally and is auto-backed-up. The kit (`.claude/`, `CLAUDE.md`, `README.md`, `docs/`) lives in git; your content stays local.

Architecture details live in [`docs/architecture.md`](docs/architecture.md).

Run the offline eval schema checks locally:

```bash
python3 .claude/scripts/pr-review-eval.py validate evals/pr-review/evals.json
python3 .claude/scripts/pr-review-eval.py validate evals/core-workflows/evals.json
```

### Design principles

- **Deterministic guardrails beat prompt promises.** Prompt rules describe intent; hooks and tests enforce the dangerous edges: protected-branch pushes, destructive git, direct Slack sends, Jira mutations, oversized Confluence writes, shell-script regressions, and warn-only workspace quality drift.
- **Context is sliced, not dumped.** Commands read repo KB, domain maps, GitHub metadata, focused diffs, and script-filtered logs before pulling more files into context.
- **Knowledge stays reviewable.** Durable memory is plain Markdown under `workspace/kb/`, `workspace/tasks/`, `workspace/skills/`, and `workspace/journals/`; humans can inspect, edit, delete, and share it.
- **Review claims need evidence.** PR and audit workflows should back findings with source paths, diffs, tests, logs, or `gh`/`rg`/`ast-grep` output, then drop candidates that cannot be verified.
- **External writes stay human-triggered.** Slack uses drafts, Jira writes require a short-lived token after approval, Confluence writes are ADF/size-guarded, and GitHub/Azure/Kubernetes/Terraform CLI mutations require an approved payload-bound action manifest.
- **Skills are files.** New workflow behavior should live as a command, shared doc, script, hook, or eval case, not as hidden state in one conversation.

---

## Use cases

### Your daily workflow

- `/nase:today` syncs PR/Jira status and plans focus; `/nase:wrap-up` captures learnings.
- `/nase:reflect` extracts fresh task lessons; wrap-up rolls them into KB updates.
- Hooks create daily logs and append commit summaries; `/nase:recap` turns them into reports.

```
/nase:today                    # morning: sync statuses, surface priorities, plan focus
/nase:onboard                  # refresh repo context for the day
  focused work                  # implement, review PRs, debug - whatever's on the list
/nase:reflect                  # after completing a task: extract learnings while fresh
  ... more work ...
/nase:wrap-up                  # evening: reflect and learn when warranted → kb-update → journal
```

### Implement a feature or fix

- `/nase:design` handles complex tasks: KB + external-doc research, 2–3 approaches, tradeoffs, a tracked junior-implementable effort doc. By default it runs an end-to-end auto pass (research → multi-persona grill → review) and asks any genuine human-input questions in one batch at the end; use `--interactive` to steer it turn by turn. Skip it for simple fixes.
- `/nase:fsd` handles code → test → fix → commit → push → draft PR, then marks it ready when every gate is green. For large features use **Direct with Phase isolation**; for hard TDD use **Yes** at the TDD prompt.
- `/nase:fsd` and `/nase:address-comments` each run one fresh-context read-only verifier subagent before pushing or replying. The reviewer is local, so the gate always runs. When `/nase:fsd` fixes what that review found, a second fresh verifier checks the fix.
- Reviewer discovery uses KB → git history → CODEOWNERS, then stages Slack DM drafts.
- Review feedback is handled interactively: obvious fixes applied, ambiguous comments discussed one by one.

```
/nase:onboard <repo>          # load repo context into KB
/nase:design <task>            # (complex tasks) default auto pass → junior-implementable effort doc
  answer end-of-run questions     # auto asks only what evidence couldn't resolve, batched at the end
  /nase:design --interactive <task>  # (optional) steer the design turn by turn instead
  /nase:design --grill <slug>    # (optional) multi-persona stress-test of the plan
/nase:fsd <task>               # implement → test → commit → push → PR (ready when all gates pass)
/nase:request-review <PR-URL>  # find right reviewers, stage Slack DM drafts
  ⏳ wait for feedback
/nase:address-comments <PR-URL> # deep-dive each unresolved comment → fix/reply → push → resolve threads
  ⏳ iterate until approved
/nase:prep-merge <PR-URL>      # rebase, squash, clean up; mark-ready is a separate approval
  merge ✓
```

### Review someone else's PR

- Loads repo KB, Confluence context, and git history before drafting comments.
- Runs architecture, bugs, security, testability, and DRY/KISS passes, then synthesizes findings.
- Research-gates every inline comment, allows explicit non-blocking nits when project evidence supports them, and reserves request-changes for must-not-merge issues.
- Confirmed findings can be captured into KB. Inline comments stay private until the draft and review state are confirmed.

```
/nase:onboard <repo>           # ensure KB is fresh for this repo
/nase:discuss-pr <PR-URL>      # deep analysis: architecture, bugs, security, patterns
                               #   drafts researched issues and non-blocking nits
  review and edit drafts         # discuss findings, adjust comments
  post to GitHub when ready      # submit only after draft/state confirmation
```

### Build and share knowledge

- Capture verified, non-obvious lessons, articles, and patterns into durable KB files; no-op refreshes stay out.
- `/nase:extract-skills` turns repeated workflows into workspace-local commands.
- `/nase:kb-review` audits KB and workspace trust, applies the repairs whose correct value is already decided, and gates judgment, credential, and out-of-workspace changes.
- `/nase:kb-teamshare` exports sanitized KB + skills; teammates import with `/nase:kb-teamshare import`.

```
/nase:learn <url-or-tip>       # capture an article, technique, or lesson
/nase:kb-update                # persist session learnings into KB
/nase:extract-skills           # analyze session → extract reusable patterns as workspace skills
/nase:kb-review                # periodically: audit KB, references, credentials, state, backup/restore
/nase:kb-review --gaps         # find missing KB topics from logs and lessons (manual only)
/nase:kb-teamshare             # export sanitized KB + skills for teammates
/nase:kb-teamshare import <path>  # import a teammate's shared KB into your workspace
```

### Track progress and report

- `/nase:recap` generates weekly/monthly summaries from logs, commits, and task completions.
- `/nase:estimate-eta` gives calibrated estimates from KB + history.
- `/nase:stats` shows skill/workspace activity from hook-collected data.

---

## Available commands

<!-- This section is generated from `.claude/commands/nase/*.md` frontmatter. -->
<!-- Run: `python3 .claude/scripts/command_catalog.py --root . --format readme` -->

### Setup & health

| Command | Purpose |
|---------|---------|
| `/nase:doctor` | Diagnose nase workspace config, hooks, backups, tools, and skill sync. Use for doctor, health check, hooks not firing, or after migration. |
| `/nase:help` | Show the nase command and hook guide. Use for help, show commands, what can you do, what skills are available, or how does nase work. |
| `/nase:init` | Initialize or reconfigure an idempotent nase workspace. Use for first-time setup, a new machine, missing config, configure, or bootstrap. |

### Knowledge base

| Command | Purpose |
|---------|---------|
| `/nase:kb-review` | Audit KB and workspace hygiene, apply repairs. Use for review KB, curate KB, stale data, or clean up KB. Missing topics: the user runs --gaps. |
| `/nase:kb-teamshare` | Export sanitized KB files or skills for teammates, or import a teammate's export with safe merge previews. Use for share my KB, export KB, share skills, import KB, or merge KB. |
| `/nase:kb-update` | Persist durable knowledge tied to one repo. Use for update KB, add a repo constraint, or document an API contract. |
| `/nase:onboard` | Onboard or refresh repo context in the workspace KB. Use for onboard, refresh KB, add repo, or a repo path or URL. |
| `/nase:tech-digest` | Fetch a sourced tech-news digest filtered to workspace topics. Use for tech news, what's new, or morning digest. |
| `/nase:terminology` | Define, update, or look up scope-aware, cross-linked terminology. Use for what does X mean, add a term, or glossary. |

### Learning & reflection

| Command | Purpose |
|---------|---------|
| `/nase:extract-skills` | Extract reusable patterns from this session into nase skills. Use for extract pattern, save technique, capture workflow, or after non-trivial work. |
| `/nase:learn` | Research and save a tip, URL, YouTube video, repo, or cross-project pattern to KB. Use for remember this, learn from this, a URL, or a YouTube link. |
| `/nase:reflect` | Reflect on completed work and extract lessons. Use after a feature, fix, or debugging session, or for post-mortem. |
| `/nase:today` | Build a daily plan from workspace, PR, Jira, Slack, and Confluence context, then re-check open todos. Use for today, standup, or what should I work on. |
| `/nase:wrap-up` | Capture end-of-day reflection, lessons, KB updates, and a journal entry. Use for wrap up, end of day, or closing out. |

### Design & implementation

| Command | Purpose |
|---------|---------|
| `/nase:ambition` | Rewrite a small task into a 100x brief: aim at the final outcome, break default premises, set a near-delusional bar, use the strongest method, prove it adversarially. Use for think bigger, 100x, ambitious rewrite, or raise the ceiling. |
| `/nase:brainstorm` | Gated ideation pass that turns a fuzzy goal into verified candidate directions and leaves the final pick to the user. Use for brainstorm, ideate, which direction, or what to build next; hand off to /nase:design once a direction is chosen. |
| `/nase:design` | Research and write an implementation design without coding. Use for design, plan feature, kickoff, grill a plan, or review a design. |
| `/nase:fsd` | Implement and verify a feature or fix through a PR, marked ready once every gate passes. Use for fsd, just do it, run autonomously, or fire and forget. |

### Git workflow

| Command | Purpose |
|---------|---------|
| `/nase:address-comments` | Resolve existing PR review feedback with fixes or replies. Use for address comments, handle PR feedback, or resolve threads. |
| `/nase:discuss-pr` | Review a PR and draft evidence-backed inline findings. Use for review PR, analyze PR, self-review, or a PR URL; not for existing feedback. |
| `/nase:improve-commit-message` | Rewrite the latest commit message to repo conventions. Use for improve commit, fix commit message, amend, clean up commit, or before push. |
| `/nase:prep-merge` | Prepare a PR for merge: threads, history, verification, metadata. Use with a PR URL only for explicit prep merge, ready-to-merge, or squash and push. |
| `/nase:request-review` | Find PR reviewers, stage Slack drafts. Use with PR URLs to request review, approval, or ping owners. |
| `/nase:ship` | Prove a stack of dependent PRs bottom-up and report how far up it can merge; --advance moves the rest onto a merged PR. Use for ship a stack, stacked PRs, merge order, or restack after a merge; not for a single PR or merging. |
| `/nase:simplify` | Simplify recently modified code. Use for simplify, clean up, or deslop. |
| `/nase:validate` | Run a code change to prove it does what it claims and breaks nothing. Use for validate or verify a PR, reproduce a bug, blast radius, or when /nase:discuss-pr or /nase:fsd needs runtime proof; not for reading-only review or writing code. |
| `/nase:worktree-sweep` | Sweep spent worktrees under the shared root so it stops growing. Use for worktree cleanup, reclaiming disk, or freeing worktrees; wrap-up Step 13 calls this. |

### Reporting

| Command | Purpose |
|---------|---------|
| `/nase:effort-rollup` | Build a monthly delivery report from effort docs and git history. Use for effort rollup, impact report, month in review, or what did I ship. |
| `/nase:efforts` | Inventory active efforts and validate them offline. Use for effort status, effort audit, stalled work, or what am I working on. |
| `/nase:estimate-eta` | Estimate effort and ETA for a task or feature. Use for how long will this take, when can we ship, or estimate this. |
| `/nase:publish-confluence` | Publish a local Markdown or HTML artifact to Confluence with tables, code, charts. Use for publish to Confluence. |
| `/nase:recap` | Generate a weekly or monthly work recap with improvement suggestions. Use for recap, review my work, or summarize a period. |
| `/nase:stats` | Display workspace activity counts and charts, KB usage, or skill usage. Use for show stats, how active am I, 7/30/all-time activity, KB usage, skill stats, skill token cost, or deprecate skills. |

### Security & maintenance

| Command | Purpose |
|---------|---------|
| `/nase:skill-audit` | Scan skills for injection, exfiltration, unsafe operations, and credential risks. Use for audit skills or skill security. |
| `/nase:tech-debt-audit` | Audit a repo for tech debt, architecture gaps and shallow modules, modernization, and AI verification debt. Use for a tech debt audit or deepening opportunities. |

### Backup & restore

| Command | Purpose |
|---------|---------|
| `/nase:restore` | Restore workspace/ from a backup. Use after migration or deletion, or for sync workspace, recover, or pull backup. |

---
## Hooks at a glance

Hooks run on Claude Code lifecycle events.

| Hook | What it does |
|------|--------------|
| `PreToolUse` on Bash/Monitor/PowerShell | Rejects known destructive git patterns before execution: direct or wrapped `git reset --hard`, `clean -f`, `branch -D`, unsafe alias injection, hook/signing bypass flags, protected-branch pushes to any remote, and remote branch deletion. Defense-in-depth, not a full shell sandbox |
| External-write guards | Block every Slack write tool except drafts and canvases; require a fresh prompted Jira write token plus explicit body format; stop oversized Confluence page writes and writes with an unset body format; reject raw GitHub/Azure/Kubernetes/Terraform CLI mutations. When a guard fires, use Slack drafts, explicit Jira confirmation, a `workspace/tmp/` Confluence patch, or an approved `external-write-action.py` manifest |
| `SessionStart` | Creates today's log, adds the configured `## Language` values to the session context, reports backup status, and syncs local `workspace/skills` into generated `/nase:workspace:*` command wrappers |
| Usage tracking (`UserPromptSubmit`, `UserPromptExpansion`, `PostToolUse:Skill`) | Records slash-command recognition, activation, and tool outcome |
| `Stop` | Backs up `workspace/` only after credential, coverage, and symlink checks pass; verifies the private snapshot and final archive against the same content manifest before publication; runs a claim check that warns when a "tests pass / build clean" claim lacks a passing verification run or follows an unverified edit |
| `StopFailure`, `PostToolUseFailure`, `SubagentStop` | Write redacted bounded failure/subagent summaries |
| `PostToolUse:Read\|Grep\|Glob\|Bash\|PowerShell` | Logs KB reads to `workspace/stats/kb-usage.jsonl` |
| `PreToolUse:Edit\|Write\|MultiEdit` | Fact-forces the first source-file edit per session |
| `PostToolUse:Edit\|Write` | Lints edited files and blocks on a finding: `shellcheck` for `.sh`, `ruff` for `.py` |
| `PreCompact` | Rotates old lessons/efforts and emits a checkpoint reminder before compression |
| `WorktreeCreate` | Intentionally unwired: Claude Code expects that hook to create and print the worktree path |

Full table with behavior details: [`docs/architecture.md` - Hooks that gate tool calls](docs/architecture.md#hooks-that-gate-tool-calls).

The `Stop` hook reads `backup-target` from `.local-paths` (set by `/nase:init`). If the file doesn't exist, the hook silently skips.

---

## Workspace structure

```
nase/
  .claude/             kit - subagents, slash commands, hooks, scripts, settings (tracked; local settings/skills and generated wrappers ignored)
  docs/                deeper docs (architecture, internals); assets/ holds diagram sources and rendered SVGs
  evals/               offline eval cases for high-frequency skills
  tests/               CI gates
  CLAUDE.md            AI identity + operating rules (tracked)
  README.md            this file
  .local-paths         machine-specific paths - backup target, repo paths (not tracked)
  workspace/           your content - KB, logs, journals, skills, tasks (not tracked)
```

| Path | In git? | Reason |
|------|---------|--------|
| `.claude/`, `docs/`, `evals/`, `tests/`, `CLAUDE.md`, `README.md` | Yes, except `.claude/settings.local.json`, `.claude/skills/`, and `.claude/commands/nase/workspace/` | Shared kit + docs; local settings/skills and generated wrappers stay local |
| `.local-paths` | No | Machine-specific paths |
| `workspace/` | No | Per-user content |

Full layout (kit + `workspace/`): [`docs/architecture.md` - Workspace layout](docs/architecture.md#workspace-layout).

---

## Configuration

The kit is tracked by git; `workspace/` is ignored and stays local. `git pull` updates only kit files.

**Customizing for your stack:**

- Pick model and effort per run: commands carry no `model:` or `effort:` frontmatter, so choose both with `/model` before you run one, and your choice governs. Each workflow still suggests an effort per mode (see `.claude/docs/model-routing.md`), and subagent routing stays pinned in `.claude/roles.yaml`.
- Add KB domains: create `workspace/kb/general/<domain>.md` and edit `workspace/kb/.domain-map.md`
- Add a repo: `/nase:onboard <path-or-url>`; refresh all with `/nase:onboard`
- Change tech news sources, topics, or output sections: edit `workspace/tech-digest-config.md`
- Change identity/language: edit `workspace/config.md` or rerun `/nase:init`
- Change backup retention: edit `backup_retention:` in `workspace/config.md`, above the first `## ` heading (e.g. `count:100` or `days:7`). An unusable value skips cleanup and logs a warning.
- Change how often backups run: edit `backup_min_interval_minutes:` in `workspace/config.md`, above the first `## ` heading (default `30`, `0` disables the throttle)
- Change backup target: edit `backup-target=` in root `.local-paths`

> **Input formats**: `/nase:onboard` accepts Unix/macOS/Windows/Git Bash paths and GitHub URLs. GitHub URLs resolve via `.local-paths`; no clone/network required.

**Contributing:**

Found a bug or have a suggestion? [Open an issue](https://github.com/anels/nase/issues).

---

## Further reading

- [`docs/architecture.md`](docs/architecture.md) - how nase is wired: how a tool call is gated, hooks, the effort lifecycle, feedback loops in skills, cross-repo awareness, model routing, full workspace layout
- [`CLAUDE.md`](CLAUDE.md) - operating rules loaded into every Claude Code session
- `.claude/commands/nase/*.md` - source for each slash command
- `.claude/docs/*.md` - shared algorithm docs referenced by skills (`kb-template`, `daily-log-format`, `repo-resolution`, `skill-contract`, etc.)
