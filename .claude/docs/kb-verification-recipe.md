# KB Verification Recipe

> How `/nase:onboard` records a repo's scripted way to drive the real app and prove behavior. Ported from the rasc skill `rasc-create-verification-skill`. The output is a KB file, not a repo-local skill. Edit here, not in the command.

## Contents

- Output
- When onboard runs it
- Consumers
- 1. Interview the repo
- 2. Write the recipe
- 3. Seed the feature map
- 4. Prove it
- Admission and refresh

## Output

One file per repo at `workspace/kb/projects/verification/{repo-slug}.md`, where `{repo-slug}` is the file name, without `.md`, of the repo's project KB resolved by `kb-domain-resolve.sh`. The file is for the next agent, read cold and mid-task by an agent that has never seen the app. It holds the exact working sequence to launch, drive, observe, and clean up. It never ships scripts: a helper is an inline command or a path that already exists in the repo.

This file is the one exception to the "no build, run, or config sections" rule in `kb-template.md -> Project KB Structure`. That rule bans copies of what the repo documents. This file records the sequence that was found by trial, plus the readiness signal, isolation limits, and gotchas that no README holds. Where the repo's own README already gives a command, cite the file and do not restate the command. It is not a project KB, so the project KB template checks do not apply to it.

## When onboard runs it

Every onboard run does this for every repo it onboards, single or batch.

- No verification file: run steps 1-4 and write the file.
- Existing file: re-check the claims `kb-hygiene.md` can test against `HEAD` (commands, ports, selectors, routes) and fix drift in place. Never regenerate a whole file that still holds. Then run step 4 again, so `Proof` always names the `repo@sha` of this run.
- A repo that onboard skips (dirty, off its default branch, missing, retired) gets no recipe work. Onboarding never changes a dirty or non-default checkout.
- Every run of step 4, here and in the consumers, uses a throwaway worktree made and removed per `worktree-pattern.md` (suffix `verify`, `git worktree add --detach <path> HEAD`), never the user's checkout.
- When the app cannot be started or driven (it needs credentials, a deployment, or an unbuilt dependency), record why under `Gotchas`, set `Proof: unproven - {reason}`, and report the repo as unproven in the onboard output, apart from KB refresh failures. The KB refresh itself still completes.
- Bound the run with a 10-minute timeout, and run only local or read-only commands. A launch that needs a shared or production resource, a credential, or a port that is already in use stops as `unproven` with that reason. In a batch, repos are proved one at a time, so two launches never compete for a port.

## Consumers

Only three commands read the recipe: `/nase:fsd` (real run), `/nase:discuss-pr` (verification matrix), and `/nase:address-comments` (Phase 7). The folder is reserved. `nase_domain_map.RESERVED_KB_SUBTREES` lists it, and `kb-search.sh`, `kb-hygiene-scan.py`, and `kb-size-snapshot.py` skip it, so it needs no domain-map row and no other command sees it. Locate the file as `workspace/kb/projects/verification/{repo-slug}.md`, with `{repo-slug}` defined in Output.

- `/nase:fsd` and `/nase:address-comments` run the recipe's Drive commands.
- `/nase:discuss-pr` reviews code it does not own, so it never runs the app and never writes the KB. It cites the recipe's Drive and Evidence commands in the Verification block.

**Missing recipe.** When the file is missing, or its `Proof` is `unproven`, no consumer builds it inline. Ask once under `design-human-input.md -> AskUserQuestion rules`, with two options: skip verification this run, or run `/nase:onboard` for that repo once and then continue.

- Skip: record `verification recipe skipped by user` in the run's report. `/nase:fsd` and `/nase:address-comments` fall back to their next real-run option. `/nase:discuss-pr` emits a medium-severity, non-blocking `Verification gap (no recipe)` finding.
- Onboard: re-read the file and continue. If the recipe is still `unproven`, report it and do not ask again in the same run.
- A recipe whose `Proof` names an older `repo@sha` than the repo's `HEAD` is still used, and its age goes in the report.

## 1. Interview the repo

Answer from the codebase. Ask the user only what the code cannot show.

- **Surface**: what a user touches (web UI, CLI/TUI, desktop app, API, mobile, library). Pick the primary one and note the rest.
- **Run**: how the app starts locally. Prefer the repo's documented dev command. Note ports, env vars, seed data, and auth.
- **Drive**: how an agent interacts programmatically. Existing harnesses first (Playwright or Cypress specs, expect scripts, PTY helpers, curl-able endpoints, a debug port). Only then a generic recipe: browser/CDP for web and Electron, tmux/PTY for CLI/TUI, plain HTTP for services.
- **Observe**: what evidence can be captured (screenshots, terminal transcripts, response bodies, logs, exit codes, DB state).
- **Isolate**: whether two instances can run side by side (ports, data dirs, profiles). If not, say so. Refusing to double-drive a shared instance beats corrupting the user's session.

If the checkout does not build or start as-is, report that precisely and stop. A recipe written against a broken base teaches wrong steps.

## 2. Write the recipe

Sections, each grounded in what the interview found, with no placeholders:

- **Launch**: the exact command and how to tell it is ready (a log line, a prompt). Launch reaches a usable state from an empty data dir, including migrations and seed data. Ready means usable, not that a process answers. Include teardown. For a short-lived CLI or TUI, launch means build once, then start each drive in its own PTY or tmux session.
- **Doctor**: one read-only check for "is this instance worth driving?" (process up, right version, port owned by us, auth valid). Run it first whenever anything looks off.
- **Drive**: the harness recipe with real selectors or commands from this repo. Prefer stable handles: ARIA labels, data attributes, prompt strings, route paths.
- **Evidence**: what to capture and where it goes. Exercise the real user path, never internal setters or test-only endpoints. Capture the action and the resulting state. Verify side effects (files, rows, messages) alongside what is visible. When the safe path is a dry-run or test mode, verify what it skips by observing, not by trusting its name. Evidence goes under `workspace/tmp/verify-{repo-slug}/`.
- **Cleanup**: how to tear down what the run created. Never kill by process name; kill what you started. Cleanup removes instances and scratch state, never the evidence.

## 3. Seed the feature map

Add one `## Feature - {name}` section per user-facing feature, the top 3-5 to start, drawn from routes, commands, menus, or docs. Each has four H3s: `Sub-features`, `How to get to it (user POV)`, `Driving it with {harness}`, `Gotchas`. They state what the feature is, how to reach it, how to drive it, and what observable end state proves it works.

If seed data lacks a precondition a journey needs, the journey reports a failure and the reason goes in `Gotchas`. Never weaken a journey to make it pass.

## 4. Prove it

Follow the file's own instructions end to end once: launch, doctor, drive one mapped feature, capture evidence, clean up. After cleanup, confirm the evidence still exists at the named location. Fix what fails, and run the cleanup after every failed iteration.

A recipe that was never executed is a draft. If it was proved on a stand-in for the real target, list every setup step the stand-in did that the target will not. Those stay unverified until a run on the real target covers them.

## Admission and refresh

- Writes follow `kb-write-routing.md -> Shared admission contract` and the Writing Conventions in `kb-template.md`. Every claim about current state carries `repo@sha` or a date.
- Record environment variable names, never values. Never write a token, password, or connection string into the file. The workspace secret scan (`tests/check-local-sensitive-artifacts.sh --workspace`, run by the backup hook) still covers this folder, but it only warns.
- Label each claim `confirmed` (observed in a run), `inferred` (read from code), or `unknown`. Only step 4 produces `confirmed` for runtime behavior.
- Every onboard re-runs step 4 (see `When onboard runs it`), so `Proof` names the `repo@sha` of the latest run.
