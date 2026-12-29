---
name: nase:validate
description: "Run a code change to prove it does what it claims and breaks nothing. Use for validate or verify a PR, reproduce a bug, blast radius, or when /nase:discuss-pr or /nase:fsd needs runtime proof; not for reading-only review or writing code."
argument-hint: "[pr-url | owner/repo#N | repo-path] [--verbose]"
category: Git workflow
---

Prove by execution what a change does. Run the code before and after, test each claim the author makes, then look for what else it can break. The output is a verdict per claim with the command that produced it.

**Input:** a PR URL or `owner/repo#N`, or a repo path or nothing to validate local work (current branch plus uncommitted changes against the default branch). `--verbose` prints the report inline.

Boundaries: `/nase:discuss-pr` reviews a diff by reading it, `/nase:fsd` writes changes, `/nase:workspace:test-quality-audit` judges tests. This command runs code and changes none of it. Either of the first two may delegate its runtime-proof step here through `.claude/docs/validate-integration.md`: the caller owns the decision ask, this command's own gates still apply to the run.

## Invariants

- **No verdict without a run from this session.** Quote the command, exit code and the decisive output line. Reading code, a green CI badge, the PR's pasted output and a subagent's "passed" are leads, not evidence.
- **Leave the code under test alone.** Temporary probes and reverts happen only in worktrees this run created. A defect is reported, not fixed.
- **`not verified` is a good answer.** A missing tool, credential or environment ends that check with the reason. When a hook or permission blocks a step, follow what its message asks or record the check as not verified.
- **A silent check proves nothing until it has failed once.** Before trusting a probe, test or search that found nothing, show it catching a known-bad input (the base commit, or a planted one).
- **A setup failure is not a result.** Missing dependencies, an unbuilt package or an auth error say nothing about the change.
- **Stay local.** No deploys, no writes to shared or production systems, no destructive requests. Keep the machine's package-registry and auth configuration as it is.

## 1. Pin the target

`.claude/...`, `.local-paths` and `workspace/...` below are relative to the nase workspace root, not the repo under test. `{repo}` is the repository name from its `origin` URL.

PR input: parse it per `.claude/docs/pr-input-guard.md` (a path or empty input is local mode here), then `.claude/docs/repo-resolution.md` Part 1. Fetch the head (`git fetch origin pull/{n}/head`) and record head SHA and base SHA (merge base; for a merged PR, the base it merged into, and also check whether the change is released). Read the description, linked issue, review threads and CI state. Write your claim table (step 2) before reading anyone else's validation results, so they do not steer yours.

Local input: base is the merge base with `origin/{default}`. Head is `git stash create` (it snapshots tracked changes and leaves the checkout untouched; empty output means use `HEAD`). A caller may pass a checkout path instead of the repo root, as `/nase:fsd` does with its `work_root`: validate against that checkout and treat its working tree as the head snapshot, since the caller has already pinned and reviewed that tree. Copy the files from `git ls-files --others --exclude-standard` into the head worktree and keep that list. Record the snapshot's tree (`git rev-parse {snapshot}^{tree}`) and a checksum of each untracked file.

## 2. Understand the change

Read the diff and enough surrounding code to explain the mechanism in plain words. Then write a claim table: **claim**, **what observation would disprove it**, **how you will observe it**. Claims come from the description, issue, commit messages and added tests. Take expected behavior from those and from specs, types and docs, not from the new code.

Done when every changed production file maps to a claim. A change no claim explains goes in the report as `unclaimed change`.

Classify each claim as `bugfix`, `feature`, `perf`, `refactor`, `dependency`, `config`, `migration` or `build`. One PR often has several. Read only the matching sections of `.claude/docs/validate-playbooks.md`.

## 3. Trust gate, before running anything

Local input is the user's own work, so run it. The exception is a checkout that holds someone else's commits: when `git log {base}..HEAD --format=%ae` shows an author other than `git config user.email`, find the branch's PR and gate it as a PR, or ask.

For a PR, create a temp directory (run `mktemp -d` on its own, then use the literal path, because the shell guard rejects `$(...)` beside `gh`), write the facts there and ask the script:

```bash
gh api "repos/$OWNER/$REPO/pulls/$NUMBER" >"$D/pr.json"
gh api --paginate "repos/$OWNER/$REPO/pulls/$NUMBER/files" \
  --jq '.[] | [.filename, .previous_filename] | @json' >"$D/files"
python3 .claude/scripts/validate-trust.py --pr-json "$D/pr.json" --files "$D/files" --local-paths .local-paths
```

`head.sha` in `pr.json` must equal the head SHA you recorded. The script knows only common ways a file runs code, so also skim the diff for others.

`run`: continue. `ask`, or any error: one `AskUserQuestion` showing the reasons, the changed files they name (read them first and say what would execute) and the commands you plan to run. Options: run, run static checks only, stop. Static-only ends with every runtime claim `not verified`.

If the missing reason is `validate-trusted-owners`, offer to add that line to `.local-paths` (comma-separated GitHub owners).

## 4. Set up both sides

Create two detached worktrees under the root in `.claude/docs/worktree-pattern.md`, suffixes `validate-base` and `validate-head`. Record their paths.

Take the install command from the CI workflow or lock file, and build, lint, typecheck and test commands per `.claude/docs/build-test-loop.md` Step 1. Skip that doc's fix loop and its `CLAUDE.md` edit. Install through the configured registry; ask before pointing a command at another one. Run them on **both** sides and keep logs. Compare:

| base | head | meaning |
|---|---|---|
| pass | pass | no regression seen by this gate |
| pass | fail | candidate regression. Rerun both to rule out flake and report the rate |
| fail | fail | pre-existing or environment. Not evidence either way |
| fail | pass | check it is the change, not the setup |

Check the executed test count, since zero tests also exits green. Note skipped tests and suites only CI can run.

## 5. Prove each claim

Follow its type. For no-effect claims, use the playbook’s Runtime identity and side effects section. Every type shares these:

1. Observe on base first, then on head, with the same command and input.
2. Drive the **real entry point** a user or consumer hits: the CLI, the HTTP route, the UI, the built or published package installed in a clean project. A unit test is a supporting signal.
3. Use real dependencies where you can. List every mock, stub or fake in the path.
4. Tests the PR adds must fail on base for the stated reason. One that passes on both sides is no evidence.
5. A claim about a guard or filter also needs a check that allowed input still produces its effect. A set of refusals alone does not verify it, because code that does nothing passes them.

**S11 Loaded build.** If multiple builds can be loaded, use the playbooks’ runtime identity check before accepting a pass.

**S03 Upgrade path.** When persisted state or installation changes and upgrades are supported, compare the clean result with the same task on disposable copies of an old-version fixture. Keep clean and upgrade verdicts separate. Missing fixtures leave the upgrade unverified.

**S04 Order dependence.** If failure depends on the suite, repeated runs or ordering, start each replay from the same disposable fixture in this run’s worktrees. Compare the isolated case, a shortened failing sequence and its reverse. Identify the smallest reproducer and any surviving shared state. Skip replays with external effects or no isolated reset, and failures reproducible in isolation.

Mark each claim `verified`, `refuted` or `not verified`.

## 6. Ask what else needs proof

Go through these and run the ones that apply:

- Inputs the author did not try: empty, boundary, large, repeated, concurrent, malformed, and the error path.
- Sibling instances of the same defect or pattern elsewhere in the repo.
- Review comments that claim a gap or a risk. Reproduce or refute each.
- Factual statements in the PR description (versions, "export unchanged", "only caller").
- Supported runtimes and platforms the repo declares but you did not run.
- Live workspace data, when the change touches its contracts: `bash tests/check-workspace-data.sh`. The repo gate validates tracked content only.

## 7. Blast radius

List what the change can reach, with how you looked:

- **Callers:** find references and a text search together. Name what dynamic dispatch, reflection or config strings could hide.
- **Contracts:** diff the public surface between base and head (exports, signatures, routes, flags, schema, events, error codes, defaults, log and metric names).
- **Consumers:** search the owner's other repos for the package or endpoint. Run a consumer's own check against the head build when one exists.
- **Already shipped:** which released versions or branches carry the problem or will need the change, and whether a release is close.

Each reachable area ends as `checked: ok`, `checked: broken` or `not checked`, with why.

## 8. Report and close

Re-read the head SHA (PR), or recompute the snapshot tree and untracked checksums (local). If anything moved, validate the new delta before reporting.

Verdict: `PASS` (every claim verified, no regression found), `FAIL` (a claim refuted or a regression shown), `PARTIAL` (a claim about behavior not verified). An unchecked side statement goes under Unconfirmed and does not block `PASS`.

Write `workspace/recaps/validate-{repo}-{pr-number-or-branch-slug}.md` with:

1. `Verdict: {PASS|PARTIAL|FAIL} | base: {40-hex merge-base SHA} | head: {40-hex head SHA}` on a line of its own, with no list marker, because `/nase:ship` parses it
2. What changed, in a few plain sentences
3. Claims: claim, before, after, status, command
4. Gates on both sides
5. Extra checks and blast radius
6. `## Unconfirmed` and what was not verified, or `None`

If the file write is refused (as inside a subagent), return the report as the answer. Redact per `.claude/docs/skill-contract.md`. Chat gets `Validation saved → {path}`, the verdict and at most four lines of highlights.

Clean up only the worktrees this run created (`worktree-cleanup.py` is for pushed branches, and nothing here is pushed). Restore your probes and delete the untracked files you copied in, then run `git worktree remove {path}` without a force flag. If Git refuses, leave the worktree and name its path in the report.

For a PR, then offer once to post the result as a comment. Show the exact body, which carries the head SHA, what ran and what did not, with no local paths. Post only on approval, through the manifest gate in `.claude/docs/external-mutation-policy.md`. Approving or requesting changes is the user's call, not this command's.

Log one line per `.claude/docs/daily-log-format.md`, tag `validate`.

## Errors

| Situation | Action |
|---|---|
| GitHub returns 404 or "could not resolve" | Check `gh auth status`; the active account may have changed. Ask the user to switch |
| Base cannot reproduce the bug | Say so, list what differed from the report, mark the fix `not verified` |
| No runnable entry point (infra, docs-only) | Run the nearest validator (plan, lint, render, link check) and say what it cannot show |
| Diff too large for one pass | Order claims by risk, validate from the top, list what was left |
