# Workspace Write Guard

## Contents

- Default Flow
- Helper Usage
- Append-Only Exceptions
- Auto-Accept Rules

Shared guard for skills that write durable workspace files such as `workspace/kb/**`,
`workspace/tasks/**`, `workspace/skills/**`, or other allowed targets listed below.
Temporary reports under `workspace/tmp/` can skip the mtime gate, but still should use
unique filenames when reruns may overlap.

For generated repo docs outside the nase workspace, reuse the read/stage/diff/gate/drift
algorithm manually unless the target is first staged into an allowed workspace path.

## Default Flow

Use `.claude/scripts/workspace-write-guard.py` for full-file durable writes to
allowed workspace targets. The caller still owns producing the complete proposed
target content; the helper owns target allowlisting, staging, diff output, and
final drift rejection.

1. **Read before write.** If the target exists, record both:
   - mtime: `stat -f %m "$file" 2>/dev/null || stat -c %Y "$file"`
   - hash: `shasum -a 256 "$file"`
2. **Stage first.** Write the proposed full replacement or append block to
   `workspace/tmp/staged-{skill}-{slug}-{YYYYMMDD-HHMMSS}.md`.
3. **Show the diff.** Diff target vs staged output before applying:
   ```bash
   diff -u "$target" "$staged" || true
   ```
   For a new file, show the planned path and first 40 lines.
4. **Gate durable writes.** Use `AskUserQuestion` unless the caller explicitly
   passed an accepted auto mode and that skill documents its auto-write criteria.
5. **Check for drift immediately before write.** Re-read mtime/hash. If either
   changed since step 1, stop and report:
   `Target changed while drafting; staged file preserved at {path}`.
6. **Apply narrowly.** Replace or append only the documented target. Do not run
   broad formatters over adjacent files.

## Helper Usage

Prepare the proposed complete target file for an allowed workspace target first.
Keep that file under the repository root (`--root`, default the current directory),
for example in `workspace/tmp/`, because `stage` rejects a content file outside it
with `content file is outside workspace root`. Then make two separate calls. A preview
printed by the call that writes cannot stop the write, so never chain them:

```bash
# call 1: check and preview
python3 .claude/scripts/workspace-write-guard.py stage --target "$target" \
  --content-file "$proposed" --skill "$skill" \
  --receipt workspace/tmp/receipt-{skill}-{slug}-{YYYYMMDD-HHMMSS}-{rand4}.json --show-diff
# call 2, only after call 1 exited 0, and after reading the preview and passing the user gate
python3 .claude/scripts/workspace-write-guard.py apply \
  --receipt workspace/tmp/receipt-{skill}-{slug}-{YYYYMMDD-HHMMSS}-{rand4}.json \
  && python3 .claude/scripts/daily-log-append.py {tag} '{summary}'
```

Pick the timestamp and four random characters once per run, and write the same literal path
in both calls. Two runs that share a path can write each other's content. A `stage` that
fails on its options can leave an older receipt, so never apply after a `stage` that failed.
A receipt catches only edits made after `stage`. If you read the target earlier, compare it
with the recorded mtime/hash right before `stage`, or use the five values below. `apply`
refuses a receipt without a preview (exit `2`) and deletes the receipt after the write.
Leave out the `&&` part when the skill logs elsewhere. Without `--receipt`, `stage` prints
its JSON, `diff` shows the change, and `apply` takes the five values from that JSON:

```bash
python3 .claude/scripts/workspace-write-guard.py apply --target "$target" --staged "$staged" \
  --expected-mtime-ns "$mtime_ns" --expected-sha256 "$sha256" \
  --expected-staged-sha256 "$staged_sha256"
```

If the target changed, `apply` exits `3` and prints:
`Target changed while drafting; staged file preserved at {path}`.

For a Markdown target under `workspace/kb/`, `stage`, `apply` and `apply-move` run the admission rules from `.claude/docs/kb-hygiene.md → Admission Scan` on the proposed content. When the proposed content adds a `block` finding that the current file does not carry, the command exits `6` and prints each finding as `{path}:{line} {category}: {message}`. Nothing is written: `stage` creates no staged file, and `apply` and `apply-move` keep the target, the source and the staged file. A finding already in the current file does not block, so an edit beside a legacy violation still lands; `/nase:kb-review` removes those. An unclosed HTML comment always blocks, because the scan cannot see the lines after it. For `apply-move`, only a checked KB source passes its findings to the destination. The domain map and `projects/verification/` are not checked. Drift is checked first, so a target changed since `stage` still exits `3`. Fix the content and stage it again. An `unverified_marker` is fixed by verifying the claim or dropping the entry, never by deleting the marker word alone. A direct Edit, Write or MultiEdit of a KB file runs the same rule through `kb-direct-write-guard.sh`, which is in observe mode, so for now it only logs what it would block.

Background completed-effort retention uses `move-existing --older-than-days 60
--lock-timeout-ms 250`.
It applies the same repository mutation lock and no-clobber move contract without
a human review stage. Exit `4` means the archive destination already exists; the
source and destination are both retained.

`move-existing` relocates a doc without changing it, so it carries the source
mtime onto the destination. That mtime is load-bearing: `month-efforts.sh` reads an effort's terminal month off it, so a
retention move that re-dated the file would report a long-closed effort as
delivered in the month it was archived. `apply` and `apply-move` publish new
content, so a fresh mtime is correct for them.

For a guarded rename that also replaces file content, use `apply-move` instead
of `apply` followed by `mv`. It rechecks the source and atomically refuses an
existing destination, so a stale `done/{slug}.md` cannot be overwritten. It
publishes the destination before hiding the source, preserves the source mode,
fsyncs the published file and both affected directories before deleting the
last original copy, and rolls back its own intact destination on a caught
failure. If another writer replaces a path, it preserves that entry in place or
moves it to a unique recovery path instead of deleting or overwriting it. The receipt
names the source, so pass no `--target` with it:

For an effort transition the destination is not always `done/` - `tracking_only:
true` files into `workspace/efforts/archive/{current year}/` per
`.claude/docs/effort-lifecycle.md -> Terminal Destination`. `apply-move` creates
the destination parent, so a first-of-year archive folder needs no separate
`mkdir`.

```bash
python3 .claude/scripts/workspace-write-guard.py apply-move \
  --destination {destination_dir}/{slug}.md \
  --receipt workspace/tmp/receipt-{skill}-{slug}-{YYYYMMDD-HHMMSS}-{rand4}.json
```

Both apply modes acquire the repository workspace-mutation lock. They bind the
reviewed staged bytes by SHA-256, claim the old target before publishing, and
refuse to overwrite a target recreated by another writer. Direct durable writes
that bypass this helper are outside the concurrency contract. On Unix the lock works
through validated directory file descriptors with no-follow opens and inode checks.
Every removal first rename-claims the lock; a mismatched claim goes back or is
preserved. On Windows the lock is path-based, and a recovery guard file covers the
owner check and the rename. `NASE_WEAK_LOCK=1` opts other platforms without file
locking into that lock. Otherwise apply fails closed there, while `stage` and `diff`
still work. A release that cannot claim the lock within 5 seconds exits 5 and keeps
it. `The change was applied` in that message means do not apply it again.

Allowed targets are durable workspace paths under `workspace/kb/`,
`workspace/tasks/`, `workspace/skills/`, `workspace/efforts/`,
`workspace/journals/`, `workspace/logs/`, `workspace/recaps/`,
`workspace/stats/`, `workspace/context.md`,
`workspace/communication-style.md`, `workspace/confluence-publications.jsonl`,
and generated workspace skill wrappers
under `.claude/commands/nase/workspace/`.
`workspace/confluence-publications.jsonl` is append-only in practice (see
*Append-Only Exceptions*), but it is an allowed target like any other and the
helper's `ALLOWED_FILES` carries it.
`workspace/recaps/` and `workspace/stats/` are here because
`.claude/docs/skill-contract.md` names them as artifact destinations; a skill
writing there gets the same staging, diff and drift check as any other durable
target.
`workspace/tmp/` and arbitrary paths outside the allowlist are intentionally rejected as targets.

## Append-Only Exceptions

Daily logs, journal append sections, and skill-usage JSONL can append without a
diff prompt, but should still create the parent directory and avoid rewriting
existing entries.

`workspace/confluence-publications.jsonl` is the same shape: `/nase:publish-confluence`
appends one record per Confluence page as it lands, so an interrupted fan-out leaves an
accurate trail. Records are never rewritten - a later publish of the same source appends
a new record and the reader takes the latest per `(source_path, page_index)`.

### Generated Integrity-Manifest Exception

`workspace-skill-integrity.py write-manifest` may atomically replace only the
ignored `workspace/skills/.nase-manifest.json` after it verifies every local
source and generated wrapper are in sync and no legacy generated native mirror
remains. It writes a source-hash baseline with mode `0600`, never source
content. It must refuse to write on any check failure. This narrow
generator-owned exception does not permit direct writes to other
`workspace/skills/` files.

## Auto-Accept Rules

`--auto-accept` may skip the human prompt only when the skill has an explicit
quality bar and deterministic target selection. It does not skip the final
mtime/hash drift check. If the quality bar fails, save the staged draft under
`workspace/tmp/` and stop without mutating durable workspace files.
