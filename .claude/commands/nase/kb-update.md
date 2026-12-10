---
name: nase:kb-update
description: "Persist durable knowledge tied to one repo. Use for update KB, add a repo constraint, or document an API contract."
argument-hint: "<repo/topic/fact>"
category: Knowledge base
model: sonnet
effort: medium
---

The KB is the workspace's long-term memory - it outlives individual sessions.

**Decision rule:** follow `.claude/docs/kb-write-routing.md`, including its Shared admission contract. Repo-internal facts (API contract, migration constraint, naming convention, architectural decision) belong here; general patterns / web-sourced articles belong in `/nase:learn`; cross-service contracts go in `workspace/kb/cross-project/`; ops/runbooks go in `workspace/kb/ops/`.
Follows `.claude/docs/workspace-write-guard.md` for target KB files, `.domain-map.md`, cross-reference edits, and split/move operations. Use `python3 .claude/scripts/workspace-write-guard.py stage` for every full-file durable write. Format entries per `.claude/docs/kb-template.md → Writing Conventions`.

**Input:** $ARGUMENTS
(If empty and the queue is empty, reflect on recent work for what is worth capturing.)

## Steps

0. **Language:** KB structural headings stay English; freeform KB prose follows `conversation:` unless the target file already has a stronger local convention.

0a. **Confidential marker guard:** Follow `.claude/docs/confidential-marker.md`. Check only user-provided arguments and the session content being persisted, not this command file or policy docs. If that content contains `[CONFIDENTIAL]`, refuse to persist it and ask the user for a sanitized restatement.

0b. **Drain the intake queue first.** Read every `workspace/tmp/kb-intake-*.md`, Each candidate passes the Shared admission contract (`.claude/docs/kb-write-routing.md`) exactly like a hand-written proposal: recovery-cost gate, Verification triad (V2 and V3 are gates), source tier. Survivors join steps 1–9 alongside $ARGUMENTS (resolve each survivor's domain in step 1, group by target file); a candidate that cannot fill Non-obvious, Trigger, and Evidence, or that fails any gate, is dropped and named in the step 9 report with the gate it failed. Delete a queue file only after every candidate in it is decided and every admitted candidate is applied (step 9); if the run stops at the gate, leave the files — the next drain re-runs admission; duplicates surface in step 2a. Empty queue: proceed as before.

1. Identify the domain from $ARGUMENTS or recent context:

   Follow `.claude/docs/repo-resolution.md` Part 2 (KB File Loading): derive the domain key from the repo or topic name, resolve with `kb-domain-resolve.sh`, locate the target KB file. Read the map only when resolving manually: index shard list, then the owning shard under `workspace/kb/.domain-map.d/`.

   **Fallback (if Part 2 finds no match):** Infer the best category:
   - Deployment/ops runbooks → `workspace/kb/ops/{deployment-type}.md`
   - General stack patterns → `workspace/kb/general/{domain}.md`
   - Project-specific → `workspace/kb/projects/{repo}.md`
   - Cross-project (spans multiple repos) → `workspace/kb/cross-project/{topic}.md`

   Pick it yourself from the four rules above. Create the file with a minimal header, add to `.domain-map.md`, then proceed.

2. Read the target KB file's outline (`python3 .claude/scripts/kb-section.py outline {target} --depth 2`) to understand current state; step 4 pulls only the sections you change.

2a. **Conflict check** - run the shared coverage check in `.claude/docs/kb-write-routing.md -> Shared admission contract` step 2, which owns the command, the term-derivation rule, and the score threshold. Keep its hit set; step 7 reuses it instead of re-searching the same terms.
   - **Hits in other KB files:** record the file, the matched entry, and your read of whether it is a duplicate, an update to that entry, or a distinct pattern. Do **not** stop to ask here - carry the finding into the single step 9 gate, where the staged diff makes the question answerable in one pass.
   - **Hits only in the target file:** update the existing current-state section instead of appending a duplicate, and show that entry in the step 9 diff
   - **No hits:** proceed silently

3. Determine what to add (drain survivors from step 0b first, then $ARGUMENTS):
   - New patterns or gotchas discovered
   - Architectural decisions made
   - Constraints clarified
   - Tools or techniques found useful

   Classify the knowledge before writing:
   - **Current-state fact:** reconcile the existing section in place and remove superseded wording.
   - **Durable dated event:** append only an ADR, incident, or migration (`.claude/docs/kb-lifecycle-layers.md → Four layers`). A gotcha goes into its topical section as a present-tense line, with date and PR inline as evidence, never as a new dated heading.
   - **No-op/status fact:** for unchanged HEAD, commit counts, scan status, or routine hygiene, write nothing.
   - **Unknown or follow-up:** omit it from the KB or route actionable work to `workspace/tasks/` or `workspace/efforts/`. Never write placeholders such as `FILL_IN`, `TBD`, or `TO_BE_FILLED`.
   - Classify it yourself against the four labels above. KB content about a repo stays local.
   - Apply `.claude/docs/kb-template.md -> Verification triad`. V2 and V3 are admission gates. If either fails, keep the evidence in the originating log, recap, report, or effort instead of the active KB.

4. Read only the sections you change: `kb-section.py get {target} "<heading>"`. Write the new section text under `workspace/tmp/`, then build the proposed file with `kb-section.py replace|append-under {target} "<heading>" --content-file {section} --out {proposed}`. Neither touches `{target}`; step 9 still stages and diffs the full file. A file under 300 lines may be read whole.

   Apply the budget gate in `.claude/docs/kb-hygiene.md → Write budget and size review` before building.

   Edit current-state facts in place. A PR number or date in a heading is for an ADR, incident, or migration only, in this format:
```
### YYYY-MM-DD — {topic}
**What:** {one-line summary}
**Why it matters:** {context and impact}
**Details:** {specifics, examples, code snippets if relevant}
**Links:** {PR, Jira, Confluence, pipeline, or official doc URLs}
**Tags:** {comma-separated from: gotcha | architecture | api-contract | deployment | performance | security | workflow | debugging}
**Applies-to:** {comma-separated repo names}
**Confidence:** medium | low
```

**Field rules - omit fields that add no value:**
- `**Links:**` - omit if no relevant URLs; include because future sessions can't search conversation history
- `**Tags:**` - include when ≥1 tag applies; skip for entries with no filtering value. Tag vocabulary:
  - `gotcha` - non-obvious pitfall or surprise
  - `architecture` - structural decision or constraint
  - `api-contract` - external API behavior, method signatures, parameters
  - `deployment` - CI/CD, infra, release process
  - `performance` - latency, throughput, resource usage patterns
  - `security` - auth, secrets, vulnerability patterns
  - `workflow` - dev process, tool usage, habits
  - `debugging` - diagnostic technique, root-cause pattern
- `**Applies-to:**` - only when the insight is narrower than the KB file's scope (e.g., a `general/` file entry that only applies to `platform` and its CLI); omit if obvious from the file's context
- `**Confidence:**` - `medium` for web-sourced or single-observation patterns; `low` for unverified hypotheses; omit entirely for well-tested, directly observed patterns (high confidence is the default)

5. If the learning is cross-cutting (affects multiple KB files), update all relevant files.

6. **Size check - split if needed:**

   The line budget is owned by `.claude/scripts/kb-hygiene-scan.py`, not by this file, so that `/nase:onboard` and `/nase:kb-review` cannot disagree with it about the same target. Read it rather than restating a number:

   ```bash
   python3 .claude/scripts/kb-hygiene-scan.py --help | grep -A2 -- '--max-kb-lines'
   ```

   Run the scanner over the proposed file; split only when it reports the
   budget exceeded. File mode requires both flags; either one alone exits:

   ```bash
   python3 .claude/scripts/kb-hygiene-scan.py --kb-file {proposed_file} --repo-root {repo_root} --json
   ```

   - Identify top-level `##` sections and their line counts
   - A split is worthwhile when: 2+ sections each >150 lines represent distinct sub-domains consulted independently (e.g., "alert patterns" vs "runbook procedures")
   - **Default is no split.** Skip it when no clean semantic boundary exists, only one section is oversized, or the call is close; a split is only worth it when both conditions plainly hold.

   **How to split:**
   - Prefer a **subfolder** when the domain will likely grow (e.g., `ops/oncall/` with `alerts.md`, `procedures.md`, `escalation.md`)
   - Prefer a **flat sibling file** for a one-off split (e.g., `oncall.md` + `oncall-runbooks.md`)
   - Name files after the content, not the structure: `alerts.md` not `part1.md`

   **Split procedure:**
   1. Create the new file(s) with a header referencing the parent
   2. Move the relevant sections; keep a short index with `See also:` links in each file
   3. If using a subfolder: rename the original to `{name}/index.md` or keep it as a routing stub
   4. Update the owning shard under `workspace/kb/.domain-map.d/` with `- {domain-key} -> {relative-path}` entries matching the existing format, under the same category section; touch `.domain-map.md` only when a shard is added
   5. Update existing `See also:` references in other KB files to the original

7. **Internal links - wire up cross-references:**

   After building the proposal, check whether the new content references concepts covered in *other* KB files:
   - Reuse the Step 2a hit set; it already searched these terms across `workspace/kb/`. Run a fresh `kb-search.sh` only when the Step 6 split introduced a term 2a did not cover.
   - If a hit exists in another file and the connection is genuinely useful, add a `> See also: [{description}]({relative-path})` line near the relevant section, in both files
   - Only add links that help a reader navigate - don't link everything to everything

   Common link-worthy connections:
   - An alert in `oncall.md` referencing a runbook procedure now in `oncall-runbooks.md`
   - A project KB noting a Spark streaming pattern detailed in `general/spark-scala.md`

8. **Domain-map sync** - prepare a separate guarded proposal for the owning shard under `workspace/kb/.domain-map.d/` (plus `.domain-map.md` only when the shard list changes), the file-level metadata authority:

   - Update `last-updated` only when durable content in the target file changes.
   - Add or change the mapping only when a file is created, split, or moved.
   - Do not add frontmatter solely for KB metadata. Preserve existing frontmatter unless the target file already defines its own local metadata contract.
   - Do not write read/access timestamps into `.domain-map.md`; usage telemetry owns access history.

9. Stage each changed file separately with `python3 .claude/scripts/workspace-write-guard.py stage --target {target} --content-file {proposed} --skill kb-update`. Show each helper diff, then gate the run with **one** `AskUserQuestion` carrying every decision at once: any Step 2a conflict (duplicate / update that entry / distinct pattern), the proposed split if Step 6 produced one, and approval to apply. Apply only after that gate or the documented auto path, KB content files first and the map shard last, so metadata never claims a change that did not land. Then confirm what was added, where, whether the file was split, what links were added, and which intake candidates were dropped.

## Error Handling

If the target KB file doesn't exist, create it with a basic header and the new content. No matching domain in `.domain-map.md`: ask the user which KB file.
