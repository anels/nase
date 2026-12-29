---
name: nase:request-review
description: "Find PR reviewers, stage Slack drafts. Use with PR URLs to request review, approval, or ping owners."
argument-hint: "<pr-url>... [--mode re-review-ping]"
category: Git workflow
---
# PR Review Requester
Find the right reviewers for one or more PRs and stage Slack DM drafts.

Fan-out threshold: stay main-thread unless the request spans multiple repos, more than 20 files, more than 1000 diff lines, or the user explicitly asks for deep/batch work. Prefer compact script output before spawning agents.

Follows `.claude/docs/external-mutation-policy.md → The rule` - all Slack messages go through `slack_send_message_draft` (never `_send`). This skill only stages Slack drafts; it does not assign reviewers on GitHub. The Slack DM is the request; the reviewer accepts (or declines) by reading the PR.

## Language

Use `conversation:` for chat and AskUserQuestion prompts; use `output:` for Slack drafts and any GitHub-facing text.

## Mode: re-review-ping

Read `.claude/docs/request-review-reping-mode.md` and follow it. It names which steps run, what the skipped steps carried, and the opener and report shape.

## Step 1 - Parse inputs

Parse each reference with `python3 .claude/scripts/pr-github-helper.py parse "$PR_URL"` and group by repo from its normalized `owner`/`repo`/`number`. If any input is not a single GitHub PR, ask for a corrected URL before fetching metadata.

## Step 2 - Fetch PR metadata (parallel per PR)

Fetch PR metadata using the helper's **light** variant, which centralizes the field set from `.claude/docs/github-queries.md → Light variant`:

```bash
python3 .claude/scripts/pr-github-helper.py metadata "$PR_URL" --variant light
```

Save: title, url, base branch, changed file paths, additions/deletions count, body.

For multiple PRs, cherry-pick batches, or large diffs, run the helper above once per PR first, then dispatch `nase-pr-metadata-reader` once per PR in the same turn with that PR's helper output pasted into the prompt. The agent has no Bash and cannot call `gh` or the helper itself; give it the metadata or it returns `blocked`.
It returns title/body/base/head/changed-file/signals only. The main thread merges those rows before owner resolution.

## Step 3 - Resolve code owners

Use this priority order to generate candidates. Always reach the KB before going to GitHub, but validate current ownership before drafting a request.
Resolve each repo and its KB path via `.claude/docs/repo-resolution.md` before reading ownership signals; do not assume `workspace/kb/projects/<repo-name>.md` exists until resolution succeeds.

When the changed-file list spans multiple areas, dispatch `nase-reviewer-owner-scanner` per repo or per PR after Step 2.
It has no Bash, so run 3-0 in the main thread first and paste the report into its prompt. It reads KB ownership and local files directly, and it must not resolve Slack users or stage drafts.
The main thread owns Slack lookup, recipient confirmation, and draft staging.

**3-0. Collect merge-gate and review-history evidence (run first)**

Run `python3 .claude/scripts/reviewer-evidence.py "$PR_URL" --local-repo {repo_path}` per PR (`{repo_path}` from `.local-paths`). It reports the merge gate, CODEOWNERS with teams expanded to people, and who approved recent PRs on the same files. Read and rank per `.claude/docs/request-review-reviewer-evidence.md`. On a non-zero exit, run 3a-3c and say the evidence step failed.

When the report has CODEOWNERS data, it replaces 3b. Keep 3a (KB owners) and 3c (alumni).

**3a. Read project KB**

Read the KB path returned by repo resolution once. Extract ownership signals in a single pass:
1. Look for the `## Ownership Map` table - match each changed file path to a row (directory prefix or module name); collect Primary Owner and Secondary Owner GitHub handles.
2. Also scan for ownership notes, team sections, or "who to ping for X" annotations anywhere else in the file.

If the KB has no Ownership Map (repo not yet onboarded), skip to 3c.

If the KB yields confident owners for all changed areas, keep them as primary candidates and check them against the 3-0 report. If CODEOWNERS is unavailable, corroborate with the review history and label the remaining uncertainty; an old KB row is not current authority.

**3b. Validate with CODEOWNERS (fallback)**

Run this only when 3-0 failed or had no CODEOWNERS data. Read `.github/CODEOWNERS`, `CODEOWNERS`, or `docs/CODEOWNERS` (the first that exists wins) from the local clone, or fetch it with `gh api repos/{owner}/{repo}/contents/{path}` and `base64 --decode`. For each changed file, the **last** matching rule wins. An empty owner line leaves the file unowned, and GitHub ignores lines with unsupported syntax, so report those files as unresolved instead of inventing owners. Skip `@org/team` entries here, because without the script they cannot be expanded. Label the result `fallback CODEOWNERS match`.

**3c. Exclude the PR author and alumni** - skip the PR author's handle. Also check the KB for an "Alumni" or "no longer on team" section and skip anyone listed there.

**S10 Consumer coverage.** When a public contract changes and candidates only cover producers, check the eligible pool for downstream changes or reviews. Identify one evidenced consumer reviewer and a compatibility question, or note the gap. Preserve mandatory owners, explicit recipient limits and draft approval. Skip re-pings.

## Step 4 - Resolve Slack users

For each GitHub handle:
1. Try to find the real name - check KB file first (often has `@githubhandle` → real name mappings), then infer from the handle itself.
2. Search Slack: `mcp__plugin_slack_slack__slack_search_users`. Pick the query shape based on the given name's commonness (sanitized pattern: org-affixed names returned no matches; bare uncommon given names and full common names resolved cleanly):
   - **Uncommon given name** (`UncommonName`, `RareGiven`, etc.): search the bare given name first - Slack ranks profile-name fuzziness above org-affixed phrases.
   - **Common given name** (`CommonGiven`, etc.): search `"{Given} {Surname}"` without org suffix.
   - **Never** include the corporate suffix (`CorpSuffix`, etc.) - profiles don't store it; it kills the match.
   - If the first form returns 0, fall back to the other form.
3. If unresolvable, note it - don't block the whole flow.

## Step 5 - Classify PR complexity

**Simple PR** (ask for *approval*): ≤ 3 files, total diff ≤ 50 lines, OR changes are clearly mechanical (CODEOWNERS, config values, version bumps, dependency pins).

**Complex PR** (ask for *review*): multiple source files with logic changes, large diffs, architectural impact, or unclear scope.

When in doubt, lean towards "review."

## Step 6 - Detect cherry-pick groups

Cherry-picks share the same intent across different base branches. Group PRs as cherry-picks when:
- Titles are identical or differ only by branch suffix/prefix (e.g. "fix X -> release/v1", "fix X -> release/v2")
- Or commits share the same `Cherry-picked from commit {sha}` trailer in the commit body (more reliable than title matching)
- Or the user explicitly called them cherry-picks

Cherry-pick group → **one combined DM** per person listing all PR links.
Unrelated PRs → **separate DMs** per PR per person.

Follow `.claude/docs/slack-draft-style.md → Formatting Mechanics`, `.claude/docs/slack-draft-style.md → Quick Checklist`, `.claude/docs/voice-profile-routing.md → Algorithm` and `.claude/docs/voice-profile-routing.md → Surface Capsules` with `surface=slack-dm` - apply when drafting Slack messages in Steps 7–9.

## Step 6b - Find an earlier Slack thread

Follow `.claude/docs/request-review-slack-threading.md`. A follow-up, nudge, or re-request goes under the earlier ask or the thread that discussed the PR, not in a new DM. The search also returns the last message sent to each person, which Step 7 needs to vary the wording.

## Step 7 - Draft messages

Write the ask the way the operator would type it to a colleague. Follow `.claude/docs/request-review-wording.md`: the default is just the ask and the link. Add a clause only when it changes what the reviewer does (urgent, risky, partial scope, a decision needed). Vary the shape from the last message to that person. There is no fixed template. Take any context from the PR title and body; don't invent details. No "Hey [name]," opener.

**Follow `.claude/docs/slack-draft-style.md → Formatting Mechanics`.** Slack's auto-linker swallows a newline that follows a URL, so keep the URL and its text on the same line, joined by ` - `.

**Cherry-pick group** keeps this shape, with `- ` bullets and the branch after the URL on the same line. The opening line can vary:
```
Could you help approve these cherry-picks? [context only if needed]
- [url 1] → release/vX
- [url 2] → release/vY
```

If a reused review question describes behavior changed since the draft was written, revise that question using the current diff and keep still-open questions. Show the revised wording in the existing confirmation.

## Step 8 - Confirm recipient list and draft

Use one `AskUserQuestion` call with both entries; the harness renders them in order:

**Question 1 - select recipients** (`multiSelect: true`):

Open the question text with the merge gate when known (approvals, code-owner review). Present the top 4 resolved people (ranked per the evidence doc) as selectable options, pre-selected, with name+reason (`Alice Smith` - "6 approvals on these files, counts as code owner"). Harness caps one `AskUserQuestion` at 4 options, so list anyone beyond top 4 (handle + evidence) in question text; "Other" lets adding by handle. List unresolved handles in question text, never as options.

**Question 2 - message preview** (single-select; include it whenever there is a handle to write to - the candidate list by default, the caller's handles in `--mode re-review-ping`, where question 1 is skipped and this is the only entry):

Show the drafted message and each person's target (thread permalink with its first line, or "new DM") above the call, then ask "Stage the drafts shown for the selected people?":
- `Stage drafts` - proceed, each draft to the target shown
- `Stage as new DMs` - ignore found threads (include only when a thread was found)
- `Cancel` - abort

Both entries share one round trip; the preview renders before either is answered. A changed list needs no re-preview - the wording has no per-person fields. If question 1 ends with nobody selected, question 2 stages nothing.

**Handling "Other"**: search Slack for the typed name (`mcp__plugin_slack_slack__slack_search_users`) and add them to the draft list. If the search is ambiguous, surface the candidates and ask the user to clarify before staging drafts.

Stage drafts only for the people confirmed in question 1 - or, in re-review-ping mode, for the caller's handles.

## Step 9 - Stage drafts (parallel)

Use `slack_send_message_draft` (never `slack_send_message`). A new DM takes the Slack user ID as `channel_id`. A thread reply takes the found conversation ID and the root `thread_ts`, per the threading doc. Report which drafts were created, in a thread or a new DM, and which failed. Then stop - do not also assign the same people on GitHub. Slack ping is the request; the GitHub review queue updates when the reviewer actually leaves a review.
