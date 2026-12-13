# Address Comments Check Fix

Loaded from `.claude/docs/address-comments-delivery.md` Phase 6.5, only when `required_failures` is not empty.

## Phase 6.5: Fix Failing Required Checks

Run it after Phase 6 so one Phase 7 loop covers both the thread fixes and the check fixes.

Before the first fix, snapshot the working tree and record the printed tree OID as `pre_check_fix_tree`. `HEAD` alone is not enough, because Phase 6 thread edits can still be uncommitted. The temporary index leaves the real index and the files untouched:

```bash
snapshot_index="$(mktemp -d)/index" &&
  GIT_INDEX_FILE="$snapshot_index" git -C {worktree_path} read-tree HEAD &&
  GIT_INDEX_FILE="$snapshot_index" git -C {worktree_path} add -A &&
  GIT_INDEX_FILE="$snapshot_index" git -C {worktree_path} write-tree
```

For each failing check, in this order:

1. **Read the failure.** For GitHub Actions the `link` has the shape `.../actions/runs/{run_id}/job/{job_id}`; pass the number after `/runs/` to `gh run view {run_id} --repo {owner}/{repo} --log-failed`, not the job id. For another provider (Azure Pipelines, SonarCloud), open the details the check exposes through its own CLI or API. Quote the shortest decisive error line. If the log is unreadable with the tools at hand, say so and ask; do not guess a cause.
2. **Check the base first.** Resolve the base commit and read the same check on it (`gh pr checks` does not cover the base). Run the two commands as separate calls and write the printed SHA literally as `{base_sha}`, because the external CLI guard denies a `$(...)` capture in a command that names `gh`:

   ```bash
   git -C {repo_path} rev-parse origin/{baseRefName}
   ```

   ```bash
   gh api "repos/{owner}/{repo}/commits/{base_sha}/check-runs" \
     --jq '.check_runs[] | select(.name == "{check_name}") | {name, conclusion, html_url}'
   ```

   If `conclusion` is anything other than `success`, `neutral`, `skipped`, or `null` (still running) there too, the base is already red for this check. Report that and ask whether to fix it here; do not change this PR's code to hide a base failure. An empty result means the base did not run that check: say so instead of calling it green. A check that is a commit status has no check run. Read it before calling the base unknown:

   ```bash
   gh api "repos/{owner}/{repo}/commits/{base_sha}/status" \
     --jq '.statuses[] | select(.context == "{check_name}") | {context, state}'
   ```

   When the check checks out another repository's default branch at run time, a failure can come from that repository. Compare the failed run's start time with that repository's latest merge before changing this PR.
3. **Reproduce locally.** Run the same command the check runs, as taken from the workflow file or the log. Fix only after you see the failure in your own terminal. A fix you cannot reproduce is a guess.
4. **Fix the cause.** Fix the production code. Do not weaken, skip, or delete a test, loosen a threshold, or add a lint ignore to turn the check green. If the test itself is wrong because the intended behavior changed, update it and say why. If the check is flaky (it passes on re-run with no code change), report it as flaky and do not edit code for it. A fix MUST NOT edit a file that defines the check or the review rules: `.github/workflows/**`, `.github/actions/**`, `CODEOWNERS`, `REVIEW.md`, `CLAUDE.md`, `AGENTS.md`, or the config file of the failing linter or test runner. When the cause is in one of those files, report it and ask.
5. **Re-run the same command** and keep the passing output as evidence.
6. **Stop at three.** One attempt is one fix plus one re-run of the reproducing command. After 3 failed attempts on the same check, stop fixing that check. Report the check name and, for each attempt, the hypothesis, the files changed, and the last 20 lines of output. Leave the check as `blocked - 3 attempts` and ask the user how to proceed. This cap is for the fix loop only. It does not apply to any review gate.

After the last check fix and before Phase 7, run the snapshot commands again, record that OID as `post_check_fix_tree`, and run this path check once for the whole phase:

```bash
git -C {worktree_path} diff --name-only {pre_check_fix_tree} {post_check_fix_tree} -- \
  '.github/workflows' '.github/actions' 'CODEOWNERS' 'REVIEW.md' 'CLAUDE.md' 'AGENTS.md' \
  '.github/CODEOWNERS' 'docs/CODEOWNERS'
```

The output lists the definition files that changed during Phase 6.5, whether committed, uncommitted, or new. Linter and test-runner config files differ per repo, so only the step 4 rule covers them. Any output stops the phase with a question that lists the files and has two options: revert those edits, or keep them because the user confirms the check definition itself was wrong. To revert, return each listed file to its content in `pre_check_fix_tree`, and delete a file that tree lacks. Never revert to `HEAD`, which can discard a thread fix. It is a question and not a block, because a path match cannot tell a legitimate workflow fix from one that hides a failure. Phase 6 thread fixes are out of scope: when a reviewer asks for a workflow change, the edit was requested.

A Required failure that was caused by the base drift or conflict is already fixed by Phase 5.5; confirm it by running its command, then move on. A failure needing a secret, a deploy, or a service that is not available locally cannot be reproduced: report it as blocked with the evidence and leave it.

Phase 7 then runs the repo's configured gates on the whole diff. Then run the repo's verification recipe once (`kb-verification-recipe.md -> Consumers`) and report the evidence path. A missing or unproven recipe follows its Missing recipe rule, and the final report says if it was skipped. Do not wait for the new CI run after the push (see the entrypoint invariants), and say in the final report that these fixes are verified locally only.
