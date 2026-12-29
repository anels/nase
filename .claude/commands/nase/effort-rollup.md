---
name: nase:effort-rollup
description: "Build a monthly delivery report from effort docs and git history. Use for effort rollup, impact report, month in review, or what did I ship."
argument-hint: "<YYYY-MM> [--repo <name>] [--md-only]"
category: Reporting
---

Generate an evidence-backed monthly delivery report from `workspace/efforts/done/`,
`workspace/efforts/archive/{YYYY}/`, and git history. The lifecycle vocabularies are
in `.claude/docs/effort-lifecycle.md`. No live PR or Jira reads: git history is the
evidence chain.

## Workflow

1. Resolve `YYYY-MM`; default to the previous calendar month.

2. Collect the month's terminal efforts:
   `bash .claude/scripts/month-efforts.sh YYYY-MM workspace/efforts/done`
   and the same for `workspace/efforts/archive/{YYYY}` (tracking-only deliveries land
   there). `month-efforts.sh` buckets by UTC mtime and prints each doc's frontmatter
   and every PR URL/number plus Jira key it cites.

3. Read each collected effort doc. Its `## Lifecycle` rows and `pr`/`prs`/`phase_*_pr`
   frontmatter name the delivery PRs; git history verifies them:
   `git log --merges --since={month start} --until={month end}` plus
   `git log --oneline` for the same window. A delivery is verified when its PR
   reference resolves to a merge commit reachable from the default branch (merged in
   the month, or earlier); otherwise mark it claimed, unverified.

4. Report two counted buckets plus one process-gap list:
   - **delivered, code merged in-month** - the month's real code output;
   - **delivered, code merged earlier** - the month was the verification/release
     tail. Report it, and state that it must not be added to the merged-PR count;
   - **claimed delivered, unverified** - no resolvable PR reference or merge. Name
     the process gap and exclude the row from the delivered headline.

   **Lead with efforts completed in the month, not merged PRs.** Exclude `wontfix`
   and superseded efforts from both lists and the headline count; mention a dropped
   effort only where it explains another label. Except `partial_delivery: true`:
   count it under a `shipped, closed early` line. Exclude `tracking_only: true` efforts
   from every delivered bucket and the merged-PR count; list them uncounted
   under `tracked, delivered by {owner}`. If several efforts cite the same merge and acceptance result, record one delivery and identify the others as related contributions.

   **S09 Reversals.** For a revert, partial withdrawal or reintroduction, trace the original change and its replacements in local history through the reporting month’s UTC cutoff. Explain what remained on the default branch, count the delivery once at most and flag any withdrawal alongside the relevant bucket. Keep deployment status unknown without release evidence.

5. Run `python3 .claude/scripts/citation-validator.py` over the drafted report before
   publishing, so every citation in it resolves.

6. Merged-PR volume is supporting evidence below the delivered-efforts section, never
   the headline.

## Output and promotion

Write the report to `workspace/recaps/{YYYY-MM}.md` (or the caller's target). The
promotion is a durable workspace write: stage, diff, and drift-check it per
`.claude/docs/workspace-write-guard.md` before it lands.
