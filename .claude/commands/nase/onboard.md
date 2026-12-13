---
name: nase:onboard
description: "Onboard or refresh repo context in the workspace KB. Use for onboard, refresh KB, add repo, or a repo path or URL."
argument-hint: "[repo|url] [--group N] [--all-groups] [--force] [--no-curate]"
category: Knowledge base
---

Build or refresh compact repo knowledge without dumping the repository into context. Follow `.claude/docs/workspace-write-guard.md`, `.claude/docs/kb-write-routing.md -> Shared admission contract`, and `.claude/docs/kb-template.md`.

## Mode

- No repo argument: batch-refresh the valid repos in `workspace/context.md` **that the group prompt below selects** - never
  the whole map by default. **Valid** excludes any repo whose domain-map
  entry carries `retired:` per `.claude/docs/repo-resolution.md -> Retired entries`; report those under a separate retired
  count rather than as skips, so a permanent exclusion never reads as a transient failure.
- `--group <name>`: scope the batch to one project group from `.claude/docs/repo-resolution.md -> Project groups`. Accepts a
  repeated flag or a comma-separated list. Match group names case-insensitively; an unknown name is an error that lists the
  available groups, never a silent full run.
- No repo argument and no `--group`: before enumerating, offer the groups through `AskUserQuestion` (multi-select, plus an
  all-groups option) so a routine refresh does not default to the whole map. Skip the prompt only when the caller passed
  `--group` or `--all-groups`; `--all-groups` is the explicit way to say "every group" without being asked. There is no
  implicit non-interactive detection - absent one of those two flags, ask.
- Path or GitHub URL: resolve one repo through `.claude/docs/repo-resolution.md`.
- `--no-curate`: skip the curation pass in `.claude/docs/kb-hygiene.md -> Curation`. Hygiene, drift, and admission gates
  still run. Use it when a refresh must touch nothing but the facts it verified.
- `--force`: bypass the content-hash skip, never safety or drift gates. It does not authorize a no-op KB write. It does not
  un-retire an entry either: retiring is a durable statement about the upstream, not a stale cache.

A group scope narrows **which repos are refreshed**. It never narrows the gates applied to a repo that is in scope, and it
never suppresses a finding about an out-of-scope repo that the in-scope work surfaced.

## Shared gates

1. Validate the repo path, git state, default branch, upstream, and access. Never change a dirty or non-default checkout during onboarding.
2. Read the repo's `CLAUDE.md`, README, build manifests, and docs before broad code scans. Durable decisions that exist only in linked Confluence pages are admitted inline here, under the same contract: cite the page, and admit at Confluence tier (`medium` cap) per the Shared admission contract. The intake queue carries Confluence-sourced candidates only when the page is read outside an onboard run.
3. Probe tools once with:

```bash
python3 .claude/scripts/tool-availability.py --group baseline --group repo --group ci --format json
```

Use available tools per `.claude/docs/cli-tooling.md`, and never write this machine-local availability into the repo KB.
4. Before updating an existing entry, run the hygiene scanner - it is mode `644`, so it needs the `python3` prefix and an explicit target:

```bash
python3 .claude/scripts/kb-hygiene-scan.py --kb-file "{target-kb}" --repo-root "{repo}" --json
```

   Then classify each finding with `.claude/docs/kb-hygiene.md`. That doc owns which facts this command may auto-fix from repo `HEAD`, which must be reported instead of rewritten, and which stale, duplicated, or low-value sections to refresh, merge, or remove; a scanner finding is not by itself permission to edit.
5. Compute the content hash per `.claude/docs/content-hash-cache.md → What is hashed` (key `repo:<owner>/<repo>` from the `origin` remote; digest of the `HEAD` OID plus `CLAUDE.md`); skip unchanged repos unless forced. When the repository yields no durable knowledge change, keep every KB target file byte-identical even under `--force`. Curation is driven by the state of the KB file, not by repo movement, so a repo that skips the knowledge refresh still gets its curation pass; with no candidates that pass is byte-identical too.

## Single repo

1. Drain the intake queue first (`kb-intake.md`): each candidate in `workspace/tmp/kb-intake-*.md` goes through the Shared admission contract like a hand-written proposal, and the drain reports what it dropped. Delete a queue file only after every candidate in it is decided and every admitted candidate is applied (step 6); survivors about a repo other than the one being onboarded stay queued for their own run and are reported as deferred, not drafted here. If the run stops before applying, leave the files — the next drain re-runs admission. Then map purpose, non-obvious architecture facts, ownership gaps and discrepancies, operational boundaries, and brittle edges, following `kb-template.md -> Project KB Structure`: entry points, data flow, tests, CI/CD, deployment, and workbench commands are code-readable and are not mapped. Map the ownership layer as declared vs effective (`kb-ownership.md`): CODEOWNERS stays in the repo; the KB holds only the effective DRI, review preferences, and last-interaction dates.
2. Cite exact files and commands. Separate confirmed facts, inferred relationships, and unknowns. Apply `.claude/docs/kb-template.md -> Verification triad` and the recovery-cost gate (`kb-write-routing.md -> Shared admission contract`: useful, costly to re-derive, not in the codebase) to every new durable claim; V2 and V3 are admission gates, and a proposed entry that cannot answer the recovery-cost questions is dropped by name in the report.
3. For Microsoft technologies, apply `.claude/docs/ms-learn-grounding.md`.
4. Curate the existing file before drafting anything new (`kb-hygiene.md -> Curation`): refresh what drifted from `HEAD`, merge sections that cover one topic, fold the durable half of an aged dated block into its topical section and delete the rest, and regroup the file under `.claude/docs/kb-template.md -> Project KB Structure` when dated entries dominate it - inside the per-run line budget, protected sections untouched. A new entry never lands in a section the curation pass is about to merge or regroup. Then reconcile current-state sections in place, then draft only the focused project KB, domain-map, or context changes supported by new durable evidence. A domain-map edit rewrites the entry's scope note in place under `.claude/docs/repo-resolution.md -> Scope notes`; never append a fragment to it. The edit goes in the owning shard under `workspace/kb/.domain-map.d/`; the `.domain-map.md` index changes only when a shard is added. Do not add dated refresh blocks, HEAD/count/status heartbeats, hygiene summaries, or placeholders, and do not key a new section on a PR number or a date unless it records a decision, an incident, or a constraint. The durable fact goes in the topical section with the PR link inline as evidence.
5. Re-run the scanner against the staged file and reject a draft that raises `curation.dated_top_sections` (the curation pass itself already ran in step 4, before drafting).
6. Stage each changed full file, show diffs, and apply only after mtime/hash/staged-hash checks. After the apply, list unknown-term candidates per `.claude/docs/terminology-discovery.md` in the command output without asking.
7. Run `.claude/docs/cross-repo-validation.md` against any shared claim before promoting it to general KB. Keep the validation receipt in the command output or report; do not add a status-only footer to the KB file.
8. Run `.claude/docs/kb-verification-recipe.md -> When onboard runs it` for the repo, including its live proof step. Stage, diff, and apply the file like any other KB file. Report its path and `Proof` state (verified at `repo@sha`, or unproven with the reason).

## Batch refresh

Resolve all configured repos first, apply the group scope when one is set, then process independent clean repos in parallel slices of **at most four at a time**. Each slice is a survey whose answer is a set of per-repo facts, so dispatch `nase-repo-state-scanner` per repo. That agent is `tools: Read, Grep, Glob` with no Bash, so split the work: the main thread runs the git-state read per repo (branch, upstream, `HEAD`, dirtiness) and passes the result into the scanner's prompt, and the scanner reads the structure, docs, manifests, and CI config it can reach with Read and Grep. Never ask it to run `git`, `gh`, or any shell command. KB drafting, staging, and apply stay on the main thread. Follow `.claude/docs/subagent-output-contract.md → Fan-out slices`, and classify hygiene findings from the returned facts on the main thread. Skip missing, inaccessible, or dirty repos with explicit reasons. A repo whose content hash is unchanged skips the knowledge refresh but still gets its curation pass, so report it as curated-only rather than as a skip. After a repo's KB refresh, the main thread runs its verification recipe (`kb-verification-recipe.md -> When onboard runs it`), one repo at a time; the scanner agents stay read-only. Each repo keeps an independent staged diff and drift check; one failure does not invalidate successful siblings.

Write the full batch report to `workspace/tmp/onboard-{YYYY-MM-DD}.md`: refreshed/skipped/retired/failed counts, changed KB paths, evidence gaps, the next scheduled refresh, curation as its own four counts - refreshed, merged, removed, regrouped sections - plus any candidates deferred by the line budget, so a cleanup is never read as a knowledge change, and the group scope alongside the groups left untouched, so a partial refresh is never mistaken for a full one, and a verification line giving how many repos are verified and which are unproven with the reason. List unknown-term candidates per `.claude/docs/terminology-discovery.md` in the same report without asking.

After a batch refresh with no group scope, run `python3 .claude/scripts/maintenance-schedule.py done onboard` so the todo's maintenance line moves to the next due day. A group-scoped refresh is partial, so it does not count.

Per `.claude/docs/skill-contract.md`, chat gets the report path plus at most five lines: the four headline counts, the group scope, and any failure. Append the daily-log entry per `.claude/docs/daily-log-format.md`.
