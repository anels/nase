# External Mutation Policy - Shared Reference

## Contents

- The rule
- Autonomy level
- Gate contract
- Private payload directory
- `execute` exit codes
- Outcome ledger and `audit`
- What this policy is NOT
- Guard limits
- Application checklist for new skills
- GitHub auth account guard
- Deeper recipes

Canonical rule for skills that change state in systems outside the local workspace (Slack, Jira, Confluence, GitHub, ADO, cloud resources).

---

## The rule

**No external mutation without an explicit, draft-first, autonomy-pre-authorized, or `AskUserQuestion`-gated user confirmation in the same turn.** "External mutation" = anything other people can see, anything that pages someone, anything that costs money, or anything hard to undo.

| System | Hard rule |
|--------|-----------|
| **Slack** | NEVER call `slack_send_message` or `slack_schedule_message` directly. ALWAYS use `slack_send_message_draft` so the user reviews + sends. No exceptions. Canvases (`slack_create_canvas`, `slack_update_canvas`) are allowed by the owner's decision on 2026-11-25, and `slack-send-guard.sh` no longer blocks them. A canvas you create stays private to you until someone shares it, so creating one publishes nothing by itself. Updating a canvas that is already shared edits it in place for everyone who can see it, so treat that update as a publish. Sharing to a channel still goes through `slack_send_message_draft`. Draft canvas content meant for others under `workspace/tmp/{name}.md` and show it to the user before creating or updating the canvas. `slack_complete_file_upload` with a `channel_id` shares the file with everyone in the destination, so the guard blocks it. Without a `channel_id` the file is finalized but never shared, so the guard allows it; a finalized unshared file cannot be shared by a later call, so settle the destination before the upload. |
| **Jira** | Comments, issue creation, and status transitions are mutations - they notify watchers and may auto-assign. Gate each one, except a transition whose class the autonomy level pre-authorizes (below). |
| **Confluence** | Page create / update: draft to `workspace/tmp/{name}.md` first, get explicit approval, only then call the tool. Never publish silently. Tool names differ by MCP generation; the current and older names are listed in `.claude/docs/mutation-reference.md → Confluence tool names`. Attachment upload has no MCP tool: `confluence-publish.py attach` posts PNG bytes to any page with the stored Atlassian token, so it runs only through `external-write-action.py --system confluence` (see Gate contract). |
| **Atlassian generic runner** | NEVER call `executeWrite` or `executeDestructive`. They run any `discover` operation under an opaque `{name, cloudId, inputs}` payload, so no payload-bound gate can read them; `atlassian-generic-write-guard.sh` blocks both. One exception: `executeWrite` with `name: "createConfluenceComment"`, gated by that hook on its own payload, `prose-lint.py --surface confluence-doc`, and a single-shot `jira-write-token` bound to the exact payload (the hook pipes the call into `jira-write-guard.sh`). The draft-first rule still applies: write the comment under `workspace/tmp/` and get the user's go-ahead. `discover` and `executeRead` are read-only and fine. |
| **GitHub PR** | Opening a PR, merging, editing a description, adding labels, requesting reviewers, posting review comments - gate each, unless the autonomy level pre-authorizes the class or the user gave per-run consent (below). Default to **draft PR** when creating. Inline review comments stay AI-clean (no `Co-Authored-By` lines). |
| **ADO pipeline** | Triggering a build is action-taking: gate it with the computed `templateParameters` shown. Use `az` CLI (`az pipelines`, `az rest` - never `curl` with `$ADO_PAT`). |
| **Cloud resources** | `az`, `kubectl`, `terraform apply`, `snow` - any infrastructure mutation requires explicit confirmation at every autonomy level. Read-only queries (`get`, `list`, `show`, `describe`) are fine. |
| **git push** | Push to a feature branch is OK after the standard commit sequence. Push to `main` / `master` / `develop` / `release/*` is BLOCKED by `block-dangerous-git.sh` - do not bypass. The one exception is a GitHub repo the user lists in `NASE_DIRECT_PUSH_REPOS` (comma-separated `owner/name`, set in the git-ignored `.claude/settings.local.json` env): a plain push of an explicit refspec to its `main` / `master` / `develop` from a literal remote is allowed. Force, deletion, `release/*`, `--mirror`, `--all` and implicit pushes stay blocked. Force-push only with `--force-with-lease` after warning the user. |

## Autonomy level

`workspace/config.md → ## Autonomy` carries `level: guided | standard | auto`. Missing section or key means `guided`, so an unconfigured workspace behaves exactly as before. Ask the policy script, never re-implement the table:

```bash
python3 .claude/scripts/autonomy-policy.py --class jira-transition-progress
# {"level": "standard", "class": "...", "decision": "auto", "reason": "..."}
```

`decision` is `auto`, `ask`, or `never`. `never` means the class cannot be pre-authorized at any level and must stop for a human.

| Class | guided | standard | auto |
|---|---|---|---|
| `workspace-append` (daily log, journal, JSONL) | ask | auto | auto |
| `slack-draft` (create/update a draft, never send) | ask | auto | auto |
| `jira-transition-progress` (to In Progress only) | ask | auto | auto |
| `jira-comment-approved` (body already approved once this run) | ask | auto | auto |
| `pr-mark-ready` | ask | auto | auto |
| `worktree-cleanup` | ask | auto | auto |
| `workspace-durable-write` (KB, tasks, efforts, journals) | ask | ask | auto |
| `pr-create-draft`, `pr-label`, `pr-request-review` | ask | ask | auto |
| `jira-transition-other` (any status except Done / Canceled) | ask | ask | auto |
| `slack-send`, `merge`, `force-push`, `confluence-publish`, `review-other-pr`, `cloud-resource`, `ado-trigger` | never | never | never |

Rules that apply at every level:

- `auto` removes the human stop, never the payload binding. The manifest, one-shot token, drift checks, hooks, and prose gates all still run, and the caller appends an audit entry to the daily log in the canonical shape `- {HH:MM} | autonomy: {class} {target} {manifest}`. Write it through `python3 .claude/scripts/daily-log-append.py autonomy "{class} {target} {manifest}"` - a hand-written line under `## Sessions` in any other shape fails the daily-log format check.
- **Per-run consent.** `/nase:fsd` asks about the PR once, at intake. The answer "create without asking" pre-authorizes, for that run only, creating one draft PR from the run's own branch and the one `gh pr edit --body-file` that appends its Verification section. It removes the human stop the same way `auto` does and never the manifest binding, the account guard, the prose gates or the audit entry. It never covers a label, a reviewer, another repo or `gh pr ready`. `/nase:fsd` marks its PR ready only in Phase 8.6, through the `pr-mark-ready` class above, when every ready condition holds.
- A class the table does not name, or a `--class` the script rejects, is `ask`. Unknown never means auto.
- The level is a floor for *asking*, not a grant of permission: a repo rule, a protected branch, an external mutation policy row, or an explicit user instruction that is stricter still wins.
- When a mutation fails, the failure path is unchanged - report it, do not retry blind.

## Gate contract

GitHub CLI, ADO, Azure, Kubernetes, Terraform, and Confluence attachment-upload (`confluence-publish.py attach`, `--system confluence`) mutations use `.claude/scripts/external-write-action.py`, never a raw mutating shell command. Prepare the exact argv and payload files, show the emitted manifest plus payload content, then authorize and execute:

```bash
MANIFEST=$(python3 .claude/scripts/external-write-action.py prepare \
  --system github --summary "create draft PR" -- \
  gh pr create -R "{owner}/{repo}" --head "{branch}" --draft \
    --title "{title}" --body-file "{body_file}" \
  | jq -r .manifest)

# `prepare` refuses a GitHub write that names no repository (`-R owner/repo`, or a
# `repos/{owner}/...` API path): the helper runs in the nase checkout, so an
# unqualified `gh pr merge 12` would act on the workspace repo.
# Show the manifest and exact payload content before asking.
cat "$body_file"
jq . "$MANIFEST"
python3 .claude/scripts/external-write-action.py authorize --manifest "$MANIFEST"
python3 .claude/scripts/external-write-action.py execute --manifest "$MANIFEST"
```

Show the exact argv, target, side effects, payload content (or its structured fields), and each payload SHA - a path and hash alone are not an adequate payload review.

`prepare` hashes every file the CLI will read, not only the files behind a known flag: the flag tables (`--body-file`, `-F`, `--in-file`, `--patch-file`, `-fFILE`, `key=@file`, ...) name the ones that must exist, and any other argv word that names an existing regular file is bound too, so a file-valued flag added later cannot slip past unhashed. The prose gate reads every bound file. A payload path may not be a symlink or sit under a user-owned symlinked directory, and `execute` re-resolves each path as written and refuses a file that now resolves elsewhere. For `confluence attach`, the plan's body file and every pending PNG are bound as well. Do not put credentials in argv or payload files. For an `auto` class, show nothing and execute immediately, then write the audit line.

### Private payload directory

A mutation whose payload is a file writes it to a fresh 0700 directory, never to a
shared path. The 0700 directory is what makes the payload private; `chmod` on a file
in a shared `/tmp` is not. Callers differ only in the prefix and the file name:

```bash
# The X's must come LAST. BSD/macOS does not expand a template with a suffix after
# them, so "foo.XXXXXXXX.md" yields that literal - and shared - name.
PAYLOAD_DIR=$(mktemp -d "${TMPDIR:-/tmp}/{prefix}-XXXXXXXX")
# Do not `trap ... EXIT`. Prepare, execute, and read-back run in separate shells, so an
# EXIT trap deletes the payload before `execute` re-hashes it. Clean up the payload file
# after execute returns.
```

Skills reference this block; they do not restate the `mktemp` rule.

### `execute` exit codes

Read the exit code before reporting an outcome. Only `0` means the write landed.

| Code | Meaning | What to do |
|---|---|---|
| `0` | The CLI succeeded. | Report the write as done. |
| non-zero from the CLI | The CLI ran and failed; its own exit code passes through. | Report the failure with the CLI's stderr. Nothing landed unless the CLI says otherwise. |
| `2` | The helper refused: stale or missing token, manifest drift, payload drift, changed owner/account mapping, or a preflight `gh` call that timed out. Nothing was executed. | Fix what it names, then prepare and approve again. |
| `11` | The CLI exceeded `--timeout-seconds` (default 900) and was killed. **The outcome is unknown** - it may have applied the mutation first. | Read the target state before deciding anything. Never report this as either success or failure, and never retry blind: the one-shot token is spent, so a retry needs a fresh preview and approval. |

`11` is not a reserved range, so a CLI that natively exits `11` is indistinguishable by
code alone. The helper prints a `TIMEOUT:` line to stderr when it is the one that gave
up - read that, not the number, when it matters.

### Outcome ledger and `audit`

When the CLI has run, `execute` appends one JSON line to `workspace/logs/.external-writes.jsonl` (mode `0600`). The keys are `ts`, `manifest` (file name), `action_sha256`, `system`, `summary`, `exit` and `outcome`. `outcome` is `ok`, `failed`, or `unknown` for a timeout (`exit` is then `null`). The row never holds the argv, payload files or CLI output.

A refusal before the CLI runs (exit `2`) writes no row. The write is fail-open. If the ledger cannot be written, `execute` prints one `WARNING` and keeps the CLI exit code, because the mutation already happened.

`python3 .claude/scripts/external-write-action.py --root DIR audit` prints JSON counts and always exits `0`. It joins manifests in `workspace/tmp/external-actions` to ledger rows by manifest file name.

- `prepared` - manifests.
- `executed` - rows with `ok` or `failed`.
- `unknown_outcome` - rows with `unknown`.
- `prepared_not_executed` - manifests with no row (abandoned, or refused before the CLI ran).
- `ledger_without_manifest` - rows whose manifest file is gone.
- `malformed_ledger_lines` - lines that are not a valid row. They are skipped.

The ledger sees only runs routed through a manifest. A raw write that the hook missed leaves no row, so the known gaps under Guard limits are not closed by this.

## What this policy is NOT

- Not a license to ask permission for every read (`gh pr view`, `az pipelines runs show`, MCP `getJiraIssue` - all fine, run them directly).
- Not a substitute for verifying side effects. After a mutation, confirm the change landed (e.g., re-fetch the Jira issue, re-check the Slack draft was created, parse `gh pr create` for the URL).
- Not a substitute for the `slack_send_message_draft` rule - that is stricter and absolute. Slack never gets a direct send.
- Not a reason to re-document the rules per skill. Update this doc when the policy evolves.

## Guard limits

- The CLI hook bounds honest mistakes, not a determined caller. Known gaps: a script written to a file and then run, `xargs sh -c`, and names built dynamically inside interpreter code.
- The git and CLI hooks scan a PowerShell command as a POSIX shell word list, after rewriting `\` to `/`. They do not read PowerShell's own wrappers. `iex`, `Invoke-Expression`, `Start-Process git -ArgumentList ...`, and `pwsh -Command "..."` carry the real command inside a string, so a guarded CLI named there is not seen. Treat a PowerShell write as unguarded until those wrappers are scanned.
- The CLI hook also judges a PowerShell command as PowerShell's own parser splits it (`.claude/scripts/shell_text.py`, `.claude/scripts/powershell_argv.ps1`; parsing only). In a command that names a guarded CLI it blocks when PowerShell is not found, cannot start, does not answer in time, exits with an error, or returns an answer the guard cannot read, on a parse error, on `--%`, on a leading `using` statement or `Import-DscResource`, and, for both shells, on a NUL or a carriage return without a line feed. A program named by a parenthesized expression that names a guarded CLI, such as `& (Get-Command gh) pr view 1`, is blocked, reads included. For such a command this step only adds blocks. A command that names no guarded CLI is parsed only when the first check cannot bind a program, and passes only when every program the parser finds is a known read-only cmdlet and the parser finds no method call, drive variable other than `env:` or `variable:`, assignment to a property, conversion to a type outside a short list, or redirect to a file. This clears only what the first check stopped: `iex $x` or `(Get-Process x).Kill()` with nothing else in the command never reaches it. Known limits: a value built at run time is judged as unknown (a word that joins text to one keeps the text before its first `$`), and a script block passed to a program is one such value; a CLI name built at run time is not seen, and after any other parenthesized expression that names the program, this step does not judge that command's arguments; PowerShell drops a `$null` or unset-variable native argument (Windows PowerShell 5.1 also drops an empty string), so the words judged can differ from the words passed; Windows PowerShell 5.1 can split an argument that holds `"`, or that holds a space and ends in `\`, so text inside it or inside a later argument arrives as a flag; `az` is a `.cmd` shim, and `cmd.exe` reads its arguments again: it acts on an unquoted `&`, `|`, `>`, or `^`, expands `%NAME%`, and under either edition can split an argument that holds `"`; the first check allows the split and `%NAME%` cases too; a word built at run time keeps its literal file extension, and the scanner's script-path and option rules then apply to it, so `python3 "$x.py" gh ...` is judged as a script run and a built shell option such as `"-$x.o"` can hide the word after it, both of which the first check allows too; the guard may find a different PowerShell edition than the tool runs; the git hook has no such step.
- Tokens bind a payload and a TTL. They do not prove that a human approved. `workspace/.jira-write-token` and `workspace/.external-write-token` are plain files the model can write, and `external-write-action.py authorize` has no human step, so the model can run `prepare`, `authorize` and `execute` back to back. The approval gate is the `AskUserQuestion` the skill must show before it writes the token, and nothing in code enforces that order.
- Every guard runs through `.claude/scripts/hook-dispatch.sh`. Each guard entry in `.claude/settings.json` sets `onFailure: "block"`, so a guard that times out, crashes, or cannot start blocks the call (Claude Code 2.1.295 or later). After a timeout, running the command again is safe. If the dispatcher file is missing, every shell call and every guarded MCP write is blocked. To recover, restore the file with the Edit or Write tool, or run `git restore .claude/scripts/hook-dispatch.sh` in a terminal outside Claude Code. Hooks that are not guards still fail open.
- `workspace/config.md → ## Autonomy → level:` may pre-authorize the low-risk classes in `Autonomy level` above (`python3 .claude/scripts/autonomy-policy.py --class {class}`). It removes the human stop, never the manifest binding, hook, drift check, or audit line.
- `prose-lint.py` also checks Slack draft bodies, `gh` payload prose, and `createConfluenceComment` bodies, and fails open when unavailable.

## Application checklist for new skills

When authoring or reviewing a skill that touches an external system, ask:

1. Does it mutate? (write, create, transition, trigger, publish, push)
2. If yes: is there a draft-first path? (Slack draft, Confluence draft page, draft PR, `workspace/tmp/{name}.md`)
3. If draft-first isn't available: is there an explicit `AskUserQuestion` gate immediately before the mutation call? (not a generic "should we proceed?" earlier in the flow - the gate must be the last step before the side-effect)
4. Does the gate show the user the *concrete payload* (Jira transition, Confluence page diff, ADO templateParameters, PR title+body)?
5. If the class is autonomy-pre-authorized, does the call still bind a manifest and append the audit line?

If any answer is no, the skill is non-compliant - fix before merging.

## GitHub auth account guard

Every GitHub mutation runs through `.claude/scripts/external-write-action.py`. `prepare` binds the owner-to-account mapping into the hashed action; `execute` re-reads the mapping, loads that account's `gh` token, verifies the token actor, and passes `GH_TOKEN` only to the mutation subprocess. It never changes shared `gh` account state. A missing, changed, unreadable, unmapped, unselectable, or actor-mismatched account blocks the write and consumes the one-shot token. Raw `gh auth token`, `login`, `logout`, and `refresh` are blocked; only `gh auth status` without `-t`/`--show-token` and `gh auth switch` may run outside the helper. `switch` is allowed because it only changes which local account is active, and a write never reads that state.

Skills reference the helper; they do not copy token-selection snippets. The full owner-derivation and credential handling rules are in `.claude/docs/mutation-reference.md → GitHub auth account guard`. Skills that should reference it: `address-comments`, `prep-merge`, `request-review`, `fsd`. Read-only `gh` calls (`gh pr view`, `gh pr diff`, `gh api .../comments` GET) do not need the guard - only mutations.

## Deeper recipes

Load `.claude/docs/mutation-reference.md` only when the current step needs one of: the manifest/token internals, the Jira single-shot or batch token contract, the hook backstop table, how the CLI guard parses an unrecognized command, the Confluence tool-name matrix, the full GitHub account rules, or the related memory list.

## Reference from skills

Add a one-line pointer near the top of any mutation-capable skill:
> Follows `.claude/docs/external-mutation-policy.md` - every external write goes through draft-first, autonomy pre-authorization, or `AskUserQuestion`.

Do not re-document the rules per skill.
