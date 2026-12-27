---
paths:
  - ".claude/hooks/**"
  - ".claude/lib/**"
  - ".claude/agents/**"
  - ".claude/scripts/**"
  - ".claude/commands/**"
  - ".claude/docs/**"
  - ".claude/settings.json"
  - "tests/**"
  - ".github/workflows/**"
  - "docs/architecture.md"
  - ".ruff.toml"
  - ".claude/roles.yaml"
  - ".githooks/**"
  - "evals/**"
  - "CLAUDE.md"
  - "README.md"
  - ".gitleaks.toml"
---

# Workspace Maintenance

Rules for changing this repo's own commands, hooks, agents, docs, scripts, and tests. They load when a file matching `paths:` above is read or edited.

## CI Pipeline

- Local gate: `bash tests/check-all.sh` (local `ruff`, `vermin` and `shellcheck` skip if missing; CI still runs all three). Run `bash tests/check-all.sh --links` separately for the optional local `lychee` check. Run the gate without a pipe, or redirect it to a file and read `$?`. `| tail` and `| tee` report the pipe's exit code, so a failing gate reads as green and the failing assertion can be cut off.
- `tests/live/probe-isolation.sh` is an opt-in, paid probe that a spawned review agent cannot see the parent's context. It is not part of `check-all.sh` or CI. Run it after changing a persisted `nase-*` review agent or the way a gate spawns one. Usage is in the script header.
- `tests/live/probe-guard-timeout.sh` is an opt-in, paid probe that a guard which times out blocks the tool call. It is not part of `check-all.sh` or CI. Run it after changing `onFailure` or a guard entry in `.claude/settings.json`, and after a Claude Code upgrade that changes hooks. Usage is in the script header.
- `tests/live/probe-phase-agent.sh` is an opt-in, paid comparison (27 runs, at most 10 USD) of `fsd-phase-implementer` with the `worker` role on seeded defects. It is not part of `check-all.sh` or CI. Run it after changing that agent or Step 5 of `.claude/docs/fsd-phase-decomposition.md`, and after a Claude Code upgrade that changes how tool lists load. Usage is in the script header.
- Python lint config is `.ruff.toml` at the repo root. Every ignore there carries the reason it is ignored; add a rule to that list only with one, and prefer a scoped `# noqa: RULE - why` at the single site that needs it. C901 is on at `max-complexity = 30`: a function above it carries `# noqa: C901 - why` only when it already existed, and a new function above 30 is split, not silenced. Lower the number only after the noqa list shrinks.
- A fix to `block-dangerous-git`, `external-cli-write-guard` or `gh-api-read-guard` adds the command to `tests/fixtures/guard-corpus.tsv` with `pr<number>` as its origin, and a `bypass` row also adds its mutant to `tests/fixtures/guard-mutations.tsv`. `tests/hooks/test-guard-mutations*.sh` fails on a `bypass` row that has neither a mutant nor a `# unproven` line. Each of those files runs one part; `python3 tests/lib/guard_corpus.py replay` and `mutate` run every row.
- `tests/check-boundary-terms.sh` enforces `workspace/context.md → Workspace Boundary Policy` over tracked files from the git-ignored `workspace/boundary-terms.txt`. It skips with a notice when that list is absent. `NASE_BOUNDARY_TERMS_FILE` points it at another list, and a set but missing path exits 2. CI writes that list from the `NASE_BOUNDARY_TERMS` secret in `.github/workflows/validate.yml`, and prints a `::warning::` when the secret is absent (fork PR or unset), because the gate then checks nothing. It reports `path:line` with the term redacted. Replace a finding with a generic placeholder; never suppress the gate.
- `tests/check-local-sensitive-artifacts.sh` run by hand still fails on a credential-like hit. If it fails, treat the named ignored artifact as sensitive and inspect only through locally redacted output. Prepare the exact local removal or credential rotation, but require separate named approval before either action, then rerun the gate. Never render the matched value or stage the artifact.
- `stop-backup.sh` runs the same scan with `--advisory`. `workspace/` is git-ignored, so a credential-like hit there is a warning in `workspace/logs/.backup-status` and does not block the backup. Unsafe links, unreadable files, incomplete coverage, and manifest drift still fail closed. Tracked files are scanned by gitleaks with `.gitleaks.toml`, in the `validate` CI job and in `.githooks/pre-push`. Git runs that hook only after the user sets `core.hooksPath` to `.githooks` (`/nase:doctor` prints the command), and without a local `gitleaks` binary the hook only warns. No pre-commit hook ships and history is not scanned, so review a diff for secrets before staging it.

## Runtime Dependencies

- Required: `git`, `gh`, `jq`, and `python3` 3.14+. Backups require `7z` or `zip`; restoring legacy `.7z` archives requires `7z` or `7zz`.
- The external-CLI guard needs `pwsh` or `powershell` to judge PowerShell commands that name a guarded CLI.
- Optional agent tools are warning-only. Use `/nase:doctor` for the baseline set, `/nase:doctor --deep` for the full probe, and `.claude/docs/cli-tooling.md` before adding new tool-dependent skill behavior.
- `.local-paths` lives at repo root, is not backed up, and stores `backup-target=` plus `RepoName=/absolute/path` entries managed by `/nase:init` and `/nase:onboard`.

## Hooks, Skills, And Scope

- Hook registrations live in `.claude/settings.json`; `docs/architecture.md` owns the hook documentation (the hook table must name every registered script, and the layout), while `.claude/docs/reference.md` holds per-hook implementation notes only. Read those only when debugging or changing hooks, and update the architecture table when you add, remove, or rematch a hook.
- A new blocking hook starts in `NASE_HOOK_OBSERVE`, a comma-separated list of hook file names in the `env` block of `.claude/settings.json`. Add that block with the first name. Promote the hook by removing its name from the list, and for a security guard also adding it to `is_guard_hook` in `.claude/scripts/hook-dispatch.sh` and setting `onFailure: "block"` on its entry in `.claude/settings.json`, in a PR whose description gives the count of would-block lines and how many the user judged wrong. The default bar is 14 days and at least 10 would-block lines with none judged wrong. A hook that guards an irreversible external write may skip observe mode when its PR says why. Read the log with `jq -c 'select(.hook == "{name}")' workspace/stats/hook-observe.jsonl`. Each line holds `ts`, `hook`, `tool_name`, `session_id`, and `tool_use_id`, and no stderr or tool input. For each line, the user finds the call by `tool_use_id` in the local transcript of `session_id`, decides whether a block would have been right, and writes the two counts in the PR description. A line whose transcript is gone is not counted. There is no labelling tool. Observe mode converts exit 2 only, so a hook that denies through JSON on stdout is not covered.
- `session-start.sh` syncs `workspace/skills/*.md` to `.claude/commands/nase/workspace/`; each becomes `/nase:workspace:<name>`. It removes legacy generated native mirrors to avoid duplicate model invocation. Add a skill by creating `workspace/skills/<name>.md` and restarting.
- Create hooks, commands, and skills under `.claude/`. Writing to `~/.claude/` requires explicit user approval.
- New skill proposals must answer: "what existing skill does this make redundant, and if none, why isn't this a flag on an existing one?" Refuse overlapping trigger clones.

## References

- `CLAUDE.md` holds no runtime values; use `workspace/logs/`, `workspace/tasks/`, or KB.
- Skills reference shared docs instead of duplicating algorithms.
- When changing a shared helper, command field set, or workflow phase, update the helper, consuming command, shared reference doc, and focused regression test together; `tests/check-shared-doc-refs.sh` catches missing paths, not semantic drift.
