# Commit & Push Pattern

Shared sequence used by `fsd`, `address-comments`, and `prep-merge`.

## Contents

- [Base Sequence](#base-sequence)
- [Rules That Apply to All Skills](#rules-that-apply-to-all-skills)
- [Deviations by Skill](#deviations-by-skill)

---

## Base Sequence

### 1. Stage explicitly

```bash
git -C {repo_or_worktree} add {each_changed_file}
```

Never use `git add -A` or `git add .` - staging by name prevents accidentally committing secrets or unrelated files.

Verify the staged diff looks correct:

```bash
git -C {repo_or_worktree} diff --cached --stat
```

**Line-ending churn guard.** The Edit/Write tools can normalize a mixed CRLF/LF file to all-CRLF (or flip CRLF→LF), inflating a small change into a large whitespace-only diff. If any staged file may have CRLF/mixed endings, compare the plain stat against an ending-insensitive one:

```bash
git -C {repo_or_worktree} diff --cached --stat
git -C {repo_or_worktree} diff --cached --ignore-cr-at-eol --stat
```

If the two disagree, the save normalized line endings - the real change is buried in churn. Fix by preserving the original endings, not by rebuilding blindly: restore the file's original bytes (`git -C {repo_or_worktree} checkout {base} -- {file}`), then reapply only the intended logical edit matching that region's local `\n`/`\r\n` (byte-exact; assert the replacement hits exactly once). Re-verify that `--ignore-cr-at-eol --stat` now matches the plain `--stat`.

### 2. Secrets scan

Glance at the staged files for hardcoded tokens, passwords, `.env` content, or personal credentials. If anything looks suspicious, stop and ask the user before proceeding.

### 3. Commit

Create an initial commit with a conventional commit message.

When passing the message via a file in a worktree (`git -C {worktree} commit -F {file}`), `{file}` MUST be an absolute path - `-F` resolves it against the worktree cwd, not the caller's, so a nase-workspace-relative path silently fails to read.

### 4. Improve commit message

Skip this step unless the skill's deviation row below explicitly includes it.

```
/nase:improve-commit-message --auto-accept --repo {work_root}
```

This polishes the message without pausing for confirmation. `--repo` is not optional for a worktree-based flow: the skill defaults it to the current directory, `cwd` is not reliable between Bash calls, and an amend against the wrong checkout rewrites a commit nobody asked about.

`--auto-accept` is honored only when the target HEAD is both unpushed and off a protected branch; on `main`, `master`, `develop`, `release`, or `release/*` (case-insensitive) the skill falls back to its explicit approval step instead of amending.

### 5. Push

**Verify the commit landed before pushing** (load-bearing for the force-push deviations below). A force-push after an unverified commit can push a `0`-commits-ahead HEAD (e.g. a `commit -F` that silently failed to read its message file, leaving HEAD at the merge-base), which wipes the branch to base - and a `0`-commits-ahead force-push AUTO-CLOSES the PR:

```bash
git -C {repo_or_worktree} rev-list --count {base}..HEAD   # must be >= 1
```

Confirm the HEAD SHA changed from the pre-commit SHA. Never chain `commit && push --force-with-lease` in one unverified block.

**Read the PR immediately before every push**, plain or forced. PR state drifts within a session, so a value read earlier in the run does not count:

```bash
gh pr view {branch} --repo {owner}/{repo} --json state,headRefOid,autoMergeRequest \
  --jq '{state, headRefOid, autoMerge: (.autoMergeRequest != null), method: .autoMergeRequest.mergeMethod}'
```

Apply these in order:

- A non-zero exit that says "no pull requests found" means the branch has no PR yet. Push as before. Any other non-zero exit (auth, network) stops the push and is reported, because the PR state is unknown.
- Run `git -C {repo_or_worktree} merge-base --is-ancestor {headRefOid} {local_head}`. `{local_head}` is `HEAD`, or, when this run rebased or squashed the branch, the head SHA recorded before the first rewrite. A non-zero exit means the PR found belongs to another branch of the same name. Say so and treat the branch as having no PR.
- A `state` other than `OPEN` stops the push.
- `autoMerge: true` does not stop the push. You MUST state it before pushing, in these words: "Auto-merge ({method}) is on. This push can merge the PR as soon as required checks pass." A caller that already asks a confirmation before the push puts the sentence in that question. A caller with no confirmation prints it in chat before the push command and repeats it in the final report.

Push as soon as the read, and any confirmation that carries it, is done. Do not read a second time.

```bash
git -C {repo_or_worktree} push origin {branch}
```

**`Repository not found` on a repo you reached earlier in the same session is auth, not a missing repo.** `external-write-action.py` injects the manifest-bound account's token for `gh` API mutations only - the git credential helper follows whichever `gh` account is currently active, so a flipped account breaks the branch push while `gh pr view` still looks fine. Diagnose with `gh auth status` for the active account and `gh api repos/{owner}/{repo}`, which 404s for an account without access. The workspace guard allows `gh auth switch`, but it changes shared account state for every session on the machine, so report the active account and ask the user before switching - do not retry the push or rewrite the remote. A `push_state: unknown` from `.claude/scripts/git-commit-context.py` before the push is the same signal one step earlier.

---

## Rules That Apply to All Skills

- **AI attribution in commit messages**: per-repo config - see `.claude/docs/ai-attribution.md`. Before Step 3 (commit), resolve `{RepoName}-ai-attribution` from `.local-paths`; prompt once if missing; include or strip the `Co-Authored-By: Claude` trailer per the resolved value.
- **No AI attribution in inline review comments or Slack** - always strip, regardless of repo config.

---

## Deviations by Skill

| Skill | Step 4 (improve) | Push deviation |
|-------|-----------------|----------------|
| `fsd` | Run | Uses `-u origin` on first push (`git -C {worktree} push -u origin {branch}`) |
| `address-comments` | Skip | In "Confirm before push" mode: show staged diff and commit message, prompt user, stop if aborted. After its Phase 5.5 rebase it warns, then uses `--force-with-lease=refs/heads/{branch}:{pre_rebase_sha}`; stop if the lease fails |
| `prep-merge` | Run | Uses `--force-with-lease`; stop if force-push fails (someone else pushed). Apply the Step 5 "commit landed" assertion first - a `0`-ahead force-push silently closes the PR (prep-merge verifies PR state afterward as a safety net) |
