# Verification Bundle

This document owns the local artifact passed to the FSD reviewer that covers both code quality and spec conformance. Review invocation and action reduction live in `.claude/docs/fsd-candidate-review.md` and `.claude/scripts/fsd-review-gate.py`.

## Contents

- Build
- Candidate Tree
- Verification Evidence
- Bound Context
- Closure Binding

## Build

```bash
python3 .claude/scripts/verify-bundle.py \
  --repo "{worktree_or_repo}" \
  --base "$BASE" \
  --task "$canonical_task_spec" \
  --inventory-file "{canonical_inventory_json}" \
  --evidence-file "{command_evidence_json}" \
  --reviewer-identity-output "{nase_workspace}/workspace/tmp/fsd-qa-{branch_slug}-r{qa_round}-identity.json" \
  --output "{nase_workspace}/workspace/tmp/fsd-qa-{branch_slug}-r{qa_round}.md"
```

Pass exactly one of `--base` and `--base-tree OID`. The fsd repair review uses `--base-tree` with the reviewed tree (`.claude/docs/fsd-repair-review.md`), so the diff holds only the changes made after that tree:

- `--base-tree` must name a tree, else the helper exits with `--base-tree must name a tree in the repository`. `--base` refuses a tree.
- `base_oid` and `current_base_oid` in the metadata hold that tree.
- When the candidate tree equals the base tree, the helper exits with `the repair changed nothing`.
- With `--context-request-file`, the bound base must be a tree under `--base-tree` and a commit under `--base`.

Keep inventory, evidence, result, state, and bundle files outside the target repository. Otherwise those artifacts become untracked candidate content.

- `--task` takes the **literal** task text. Passing a path binds a bundle whose task description is the string `workspace/efforts/….md`, and the reviewer correctly returns `UNVERIFIABLE` on nearly every axis - a whole QA round spent on operator input.
- `--max-files` defaults to **5**. For large diffs, use the candidate metadata's `changed_path_count` as a safe upper bound so every text path is sampled. A whole-file diff (for example, a CRLF-renormalized file under `* text=auto`) can otherwise consume the default budget. The helper refuses to build a bundle when the limit would silently omit review evidence.

The first bundle line is machine-readable `fsd-artifact` JSON. It records:

- resolved `base_oid`
- `head_oid`
- `candidate_tree_oid`
- `contract_inventory_sha256`
- changed-path count and hash
- deterministic evidence metadata and its tested `candidate_tree_oid`
- requested bound-context metadata
- symlink, gitlink, missing-blob, special-file, credential-like path, or omitted-diff evidence gaps, including a changed non-UTF-8 file that is not an image, font, or media type (`non_utf8_diff_omitted`) and a per-file diff cut at 64 KiB (`diff_truncated`)
- bounded binary-path object metadata; binary patches are never embedded

`--reviewer-identity-output` writes trusted JSON containing the resolved `base_oid`, `candidate_tree_oid`, `contract_inventory_sha256`, and SHA-256 of the exact finished bundle bytes. Keep it outside the target repository, pass it outside the untrusted bundle section of the reviewer prompt, and require the reviewer to copy it exactly into `result.artifact`. Pass the same captured bundle value to every reducer invocation as `--expected-bundle-sha256` together with the independently resolved `--expected-base-oid`. This rejects body tampering or an incorrect diff base even when a reviewer echoes the bundle's self-description.

## Candidate Tree

The helper creates a temporary `GIT_INDEX_FILE`, runs `read-tree HEAD`, `git add -A -- .` only against that temporary index, then `git write-tree`. It never changes the real index. The resulting tree captures tracked, unstaged, untracked, deleted, renamed, and mode-changed paths while respecting ignored files. A path that `.gitignore` matches and that is staged only with `git add -f` is therefore not in the candidate tree. Confirm each such path with `git ls-tree -r <candidate_tree_oid> -- <path>`, using the `candidate_tree_oid` value from the bundle identity, before the review round.

All stat, name-status, changed-line, sample, and full-diff sections compare `base_oid` directly with `candidate_tree_oid`. Rename samples use the actual source and destination paths unless a path itself resembles a credential assignment, in which case the rendered path is replaced by a stable redaction marker and recorded as an evidence gap. Binary patches are represented only by redacted-safe path, mode, Git object OID, and byte size. Text diff projections are capped at 64 KiB, full diffs at 128 KiB of changed blob content, and the entire bundle at 512 KiB. Staging or committing the same content therefore preserves the reviewed identity.

To resolve only the candidate identity. No `--inventory-file`: this call runs in Phase 6.1 Step 2, before the inventory is frozen in Step 6, so there is nothing to pass.

```bash
python3 .claude/scripts/verify-bundle.py \
  --repo "{worktree_or_repo}" \
  --base "$BASE" \
  --candidate-tree-only
```

The printed metadata carries `candidate_tree_oid`, `changed_path_count`, and `total_lines_changed`; the diff-size guard reads the last of these.

## Verification Evidence

Resolve `tested_candidate_tree_oid` immediately before the final verification commands. Run them, resolve the candidate again, and require exact equality before writing evidence with this schema:

```json
{
  "candidate_tree_oid": "exact tree tested by every command below",
  "commands": [
    {"command": "exact command", "exit_code": 0, "summary": "bounded normalized result"}
  ]
}
```

`commands` must be non-empty when `--evidence-file` is supplied and every `exit_code` must be zero. The helper rejects unknown keys, failed or invalid command records, or evidence whose tree differs from the bundled candidate.

An evidence payload is capped at 64 KiB. Larger JSON keeps SHA-256, original byte count, and head/tail projection. Invalid UTF-8 is rejected.

Before writing any reviewer artifact, the helper runs a redacted, high-confidence secret preflight over the canonical task, inventory, structured command evidence, every changed candidate blob, diff projections, paths, and requested context. Blob and diff scans use bounded chunks. A possible credential in candidate-controlled content stops bundle creation and reports only kind plus redacted-safe location, never the matched value. Credential-like bytes found in a diff force that diff out of the bundle and are recorded as an evidence gap on the side whose blob carries them, which prevents the reducer from returning `PROCEED`. A diff whose credential-shaped lines are all [acknowledged](#acknowledged-lines) is embedded with those lines redacted, and an [acknowledged deletion](#acknowledged-deletion) is listed without a diff. Neither declares a gap. Credential-like path text is replaced by a stable hash marker and likewise becomes an evidence gap. A final scan of the assembled bundle fails closed if any credential-like bytes remain. Existing repository secret tooling may add broader checks, but must run against the same candidate tree before external review.

A changed file may carry a credential-shaped constant the repository has already reviewed. Pass `--secret-scan-allowlist {path}` with `<sha256>  <path>  # reason` lines. The digest covers the whole line with its trailing `\r\n` or `\n` stripped. The path is the repository-relative candidate path (the base path for a deleted file), not the redaction marker the bundle renders when the path itself looks like a credential. FSD writes this file under `{nase_workspace}/workspace/tmp/`, never inside the target repository and never at the workspace allowlist path `tests/check-local-sensitive-artifacts.sh` reads, because that gate spells paths differently.

An acknowledgement suppresses only the line it hashes, so a real secret on any other line still stops the bundle. A single-line or minified file has one line, so one acknowledgement there covers the whole file. A missing or malformed allowlist is fatal rather than ignored, and more than 64 acknowledged lines in one file stops the bundle too. For a path the candidate still carries, the diff is embedded with each acknowledged line shown only as a `<redacted-line:hash>` marker, under the rules in [Acknowledged lines](#acknowledged-lines). When those rules do not hold, the diff stays out and the bundle declares a `credential_like_diff_omitted` gap, which keeps the reducer off `PROCEED`. Hand-editing a flagged file to get past the gate is not the alternative to this flag.

The same acknowledgements apply to a context file the reducer asked for with `--context-request-file`. The embedded content carries a `<redacted-line:hash>` marker in place of each acknowledged line, and any other credential-shaped line still stops the bundle. Without this, the context that the omitted diff makes the reviewer request could never be built.

### Acknowledged lines

A per-path diff that holds credential-like bytes is embedded, with each acknowledged line replaced by a `<redacted-line:hash>` marker and no gap, only when all of these hold:

- `--secret-scan-allowlist` was passed, and neither the source nor the destination path is credential-shaped.
- Each side that exists is a regular UTF-8 file of at most 64 KiB, and the diff itself was not cut at 64 KiB.
- Every credential-shaped line on each side is acknowledged under that side's path, at most 64 per side, and the two sides hold at least one such line.
- Every such line is self-contained. A private-key header, a line ending in `\`, and a quoted value left open at the line end are not, because part of the value sits on the following lines.
- Each side, with those lines blanked, scans clean. So does the rewritten diff. A hit in a file or hunk header is never redacted, so it keeps the diff out.

The blob checks run even when the diff text itself scans clean: a hit split across lines is invisible to the diff scan, so a clean diff alone never proves the path safe.

In the full-diff layout, a credential-like hit switches the bundle to per-path diffs when an allowlist was passed and the text paths fit within `--max-files`. Without an allowlist, or with more text paths than that, the whole diff is omitted as before.

### Acknowledged deletion

A deleted file has no candidate blob, so the candidate preflight does not stop on it. When its removal diff is omitted for credential-like bytes, that is a `BASE` gap. An acknowledged deletion gets no gap, and only when all of these hold:

- `--secret-scan-allowlist` was passed, git with rename detection reports the path as deleted, and the candidate tree has nothing at that path. A rename source, a type change, and a file replaced by a directory do not qualify.
- The base entry is a regular UTF-8 file of at most 64 KiB, and the path itself is not credential-shaped.
- It holds between 1 and 64 credential-shaped lines, each acknowledged by digest under that path and each self-contained as [Acknowledged lines](#acknowledged-lines) defines it.
- The whole file, with those lines blanked, scans clean. A hit that shows across the remaining lines disqualifies it.

No line of a qualifying file's removal diff is embedded: redacting only the flagged lines would keep the continuation lines of a multi-line value. The `## Acknowledged Removals` section declares each such path with its base mode, blob OID, byte count, and acknowledged line count. A reviewer that needs the content requests the path as `BASE` context. That context redacts line by line, so before acknowledging a line, check that the lines under it carry no part of the value.

In the large-diff layout, every other path keeps its own per-path handling. In the full-diff layout, the diff of the other files is embedded only when it scans clean and neither blob of any other changed path has a credential-like hit, acknowledged or not. Otherwise the bundle switches to per-path diffs and keeps the removal section, as long as the text paths fit within `--max-files`. Past that limit the whole diff is omitted, no removal section is written, and the deleted path keeps its `BASE` gap.

## Bound Context

When the reducer returns `CONTEXT`, pass its output to the next bundle:

```bash
python3 .claude/scripts/verify-bundle.py \
  --repo "{worktree_or_repo}" \
  --base "$BASE" \
  --task "$canonical_task_spec" \
  --inventory-file "{canonical_inventory_json}" \
  --evidence-file "{command_evidence_json}" \
  --context-request-file "{reducer_output_json}" \
  --max-files "$changed_path_count" \
  --reviewer-identity-output "{next_identity_json}" \
  --output "{next_bundle}"
```

The context file must be the reducer result containing `base_oid`, `candidate_tree_oid`, `contract_inventory_sha256`, and `context_requests`. The reducer rejects more than 64 requests before any Git lookup; accepted requests are deduplicated by tree selector and normalized path. The helper resolves the path entry from only the bound `base_oid` or `candidate_tree_oid` with `git ls-tree`, then reads that exact blob OID with `git cat-file`; it never reads the live worktree.

A reducer result carries both bound OIDs and the inventory hash. When supplied, the helper preserves those OIDs even if the live worktree or CLI base ref moved, while recording the current candidate/base separately. The next reducer then rejects live candidate drift as `STALE`.

Each context payload is capped at 64 KiB and total embedded context at 256 KiB. Hash and original byte count survive truncation. Symlinks, gitlinks, special files, missing blobs, non-UTF-8 blobs, and paths absent from the selected tree are explicit evidence gaps. The reducer consumes both bundle-declared and reviewer-requested gaps, so no declared gap can silently pass.

## Closure Binding

Reviewers must echo `base_oid`, `candidate_tree_oid`, `contract_inventory_sha256`, and the exact bundle SHA-256. The reducer rejects a mismatch with the independently captured pre-review bundle SHA-256, candidate tree, changed-path hash/count, inventory hash, or reviewer echo as `STALE`.

Before commit, the real staged `git write-tree` must equal `approved_candidate_tree_oid`. After commit and commit-message amend, `HEAD^{tree}` must equal it. A mismatch restarts Phase 6 and a fresh review. No similar diff, staged descendant, or later commit inherits approval. A `review_outcome = not-run` run stops at Phase 6.4 and never reaches these assertions.
