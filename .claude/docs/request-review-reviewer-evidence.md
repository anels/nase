# request-review: reviewer evidence

How `/nase:request-review` Step 3 turns `.claude/scripts/reviewer-evidence.py` output into a
ranked reviewer list. The script reads three facts and the skill ranks on them.

```bash
python3 .claude/scripts/reviewer-evidence.py "$PR_URL" --local-repo "$REPO_PATH"
```

Pass `--local-repo` from `.local-paths` when the repo is cloned. The script refreshes
`origin/{base}` in that clone first, because the history and the local CODEOWNERS copy both read
it. When the fetch fails it says so in `warnings` and the evidence may be stale. A clone whose
`origin` is another repo, such as a fork, is ignored with a warning. Read `warnings` before
trusting the ranking, since partial reads, a cut-short file list, and the history caps all show
up there. A CODEOWNERS miss
in the clone falls back to GitHub. Without `--local-repo`, CODEOWNERS comes from GitHub and the
review history is skipped, and `warnings` says so. A failed history read is also a warning, and
the gate and CODEOWNERS blocks still come back.
Exit 2 is a bad PR reference, exit 3 is a read the whole report needs that failed. On exit 3, fall
back to Step 3a-3c as written and tell the user the evidence step failed.

## What each block means

- `merge_gate` - what the base branch needs before the PR can merge. It merges rulesets
  (readable with plain read access) and classic branch protection (needs admin). A source
  listed in `unreadable` is unknown, not absent. Never tell the user "no approval needed"
  while `unreadable` is non-empty. `dismiss_stale_reviews_on_push` means pushed fixes erase
  earlier approvals, so a re-review ask is required, not a courtesy. `require_last_push_approval`
  means the person who pushed last cannot be the approver. `required_reviewers` lists teams
  whose approval is mandatory, as ids only. When it is non-empty, tell the user a named team must
  approve, and say the name is not resolved.
- `code_owners` - owners for the changed paths, from CODEOWNERS at the base branch. Team
  entries are expanded to member logins in `members`, but only when a code-owner review is
  required, and `members_status` is `not-needed` otherwise. Any other value besides `ok` means
  the list is unknown for that team. `not-found` cannot tell a hidden team from a renamed one.
  When the gate has an unreadable source, teams are still expanded and eligibility is still
  computed, because that source may hide a code-owner rule. `unowned_paths` have no owner, and `unsupported_patterns`
  are lines GitHub ignores. `owner_groups` lists each distinct set of owners among the changed
  paths. GitHub needs a code-owner approval for every owned path, so the PR needs one approver
  from each group.
- `history.reviewers` - people who reviewed recent PRs on the same files, already without bots,
  the PR author, and the requester. `approvals` counts PRs, not review events. `reviewed_prs`
  counts PRs where they approved or commented, so someone with `approvals: 0` only commented.
  `overlap_files` is how many of the PR's files those approved PRs touched.
  `covers_owner_groups` is how many owner groups the person belongs to.
  `satisfies_code_owner_review` is `true` only when they belong to every group, so one approval
  from them clears the rule. It is `false` when they cannot, and `null` when the rule is off,
  no path is owned, or a group has an owner the script could not list, such as an unreadable
  team or an email address.

## Ranking

Build the pool from KB owners, CODEOWNERS owners, and `history.reviewers`. Then rank:

1. When `merge_gate.require_code_owner_review` is true, a person who `satisfies_code_owner_review`
   comes first. The PR cannot merge without that approval, so an approval from anyone else is
   a courtesy review only.
2. More `approvals`, then more `overlap_files`, then a later `last_approved`.
3. KB primary owner before KB secondary owner, to break ties and to cover people with no history.

Apply the alumni exclusion from Step 3c after ranking, because the script cannot see the KB.

## What to show the user

In Step 8, state the gate in one line, for example "develop needs 1 approval and a code-owner
review". Give each option's evidence in plain words ("6 approvals on these files, counts as
code owner"). When the gate needs a code owner and none of the top four qualifies, replace the
weakest option with the best qualifying person. When someone strong on history does not
qualify, say so in the question text instead of dropping them, because they can still give a
useful review.

Required approvals greater than 1, or more than one owner group, mean one DM is not enough. Say
how many distinct people the PR still needs, and offer to stage that many. A person with
`covers_owner_groups` below the group count clears only part of the rule, so pair them with
someone who covers the rest.
