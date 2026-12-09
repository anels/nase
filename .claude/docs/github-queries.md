# GitHub Queries - Shared Reference

## Contents

- PR Metadata
- Unresolved Review Threads
- Reply To A Review Thread
- Resolve Review Threads

Shared query definitions referenced by nase skills.

Prefer `.claude/scripts/pr-github-helper.py` for standard PR parsing, metadata
field sets, review-thread retrieval, and diff-size gates. Keep raw query shapes
here so humans can audit or update the helper without hunting through every
skill.

```bash
python3 .claude/scripts/pr-github-helper.py commands "https://github.com/owner/repo/pull/123" --variant light
```

---

## PR Metadata

Standard field sets for `gh pr view`. Skills reference these instead of inlining their own field lists.

### Full variant (fsd, prep-merge)

Use when you need commit history, review state, and branch info - typically for skills that modify the PR or create new ones.

```bash
gh pr view {pr_number} --repo {owner}/{repo} \
  --json number,title,url,body,headRefOid,headRefName,baseRefName,commits,additions,deletions,changedFiles,files,state,reviewDecision,isDraft
```

### Light variant (discuss-pr, request-review)

Use for read-only analysis - reviewing, ownership lookup, or discussion.

```bash
gh pr view {pr_number} --repo {owner}/{repo} \
  --json number,title,url,body,state,isDraft,headRefOid,additions,deletions,changedFiles,files,baseRefName
```

---

## Unresolved Review Threads

Two variants exist depending on how much detail is needed.

### Full variant (address-comments)

Use when you need to act on each thread: read file context, reply, resolve. Captures all fields needed to locate the code, understand the comment chain, and call the resolve mutation.

```bash
python3 .claude/scripts/pr-github-helper.py review-threads "$PR_URL" > "$TMPDIR/pr-review-threads.json"
```

The helper paginates `reviewThreads(first: 100, after: ...)` and each thread's
`comments(first: 100, after: ...)`, so workflows do not silently miss later
review threads or the true last comment in a long thread.

Filter to threads where `isResolved == false`. Also capture `headRefName` (the PR branch) and `headRepository` (same-repo guard for mutation workflows).

### Minimal variant (prep-merge)

Use when you only need to check whether unresolved threads exist and list them for the user. No mutation follows.

```bash
python3 .claude/scripts/pr-github-helper.py review-threads "$PR_URL" --unresolved-only > "$TMPDIR/pr-review-threads.json"
```

Filter threads where `isResolved == false`.

---

## Reply To A Review Thread

Replying to an existing review comment is a REST write against the integer `databaseId` of the thread's first comment. Use this exact shape - the flag choice is not a style question, it decides whether the reviewer sees your text or a local file path.

```bash
# Private 0700 payload dir - see external-mutation-policy.md -> Private payload directory.
# One dir per reply matters here: address-comments posts replies in a loop, so a shared
# predictable name would let iteration N+1 clobber the payload manifest N was bound to.
REPLY_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pr-reply-XXXXXXXX")
REPLY_FILE="$REPLY_DIR/reply.md"
PAYLOAD_FILE="$REPLY_DIR/payload.json"
# write the drafted reply text into "$REPLY_FILE" first, then:
jq -n --rawfile body "$REPLY_FILE" '{body:$body}' > "$PAYLOAD_FILE"
MANIFEST=$(python3 .claude/scripts/external-write-action.py prepare \
  --system github --github-owner "{owner}" \
  --summary "reply to review comment {databaseId}" -- \
  gh api --method POST "/repos/{owner}/{repo}/pulls/{pr_number}/comments/{databaseId}/replies" \
    --input "$PAYLOAD_FILE" | jq -r .manifest)
jq . "$MANIFEST"
# AskUserQuestion approved this exact manifest. Then:
python3 .claude/scripts/external-write-action.py authorize --manifest "$MANIFEST"
python3 .claude/scripts/external-write-action.py execute --manifest "$MANIFEST" | jq -r .id
# The printed id is {new_id} in the read-back call below, and "$REPLY_DIR" is its {reply_dir}.
# No EXIT trap: execute re-hashes the payload. Remove the reply dir after the read-back below passes.
```

### Read-back verification (mandatory)

The reply body only exists correctly if GitHub stored what you wrote, so confirm at the consumer boundary before reporting the thread as answered or resolving it.

Run it as two separate calls and write the comment id and the reply paths (`{reply_dir}`, `{reply_file}`) as literals. The CLI guard denies a `gh` command that takes an argument from a variable captured out of `execute`, and shell variables from the reply call do not survive into this one anyway. It also cannot parse a block that mixes `$(mktemp ...)`, a pipe and `$(cat ...)` with a `gh` call ("could not safely parse"), so keep the `gh` call plain. Do not loop over thread ids with a word-split variable in zsh. Run one thread per call.

Call 1 stores the posted body in the private reply dir (see external-mutation-policy.md -> Private payload directory):

```bash
gh api "repos/{owner}/{repo}/pulls/comments/{new_id}" -X GET --jq .body > "{reply_dir}/posted.md"
```

Call 2 compares the two files. It does not use `diff`, because `--jq .body` and the reply file differ by a trailing newline and `diff` reports that as a mismatch:

```bash
python3 -I -c 'import sys; a, b = (open(p, encoding="utf-8").read().replace("\r", "").rstrip() for p in sys.argv[1:3]); print("verified" if a == b else "POSTED BODY MISMATCH"); sys.exit(a != b)' "{reply_file}" "{reply_dir}/posted.md"
```

On `verified`, remove `{reply_dir}`. On a mismatch, keep it, report the comment ID and the `diff` of the two files (ignore a lone trailing-newline difference), do not resolve the thread, and fix the body with a gated `--method PATCH` on `repos/{owner}/{repo}/pulls/comments/{new_id}` using the same `--input` payload shape.

### Never use `-f body=@FILE`

`gh api -f/--raw-field` adds a **literal string** parameter and performs no `@` expansion (`gh api --help`: only `-F/--field` documents `use "@<path>" or "@-" to read value from file or stdin`). `-f body=@/tmp/reply.md` therefore posts the path itself as the comment body, publishes a local scratchpad path to the PR, and loses the drafted reply.

`external-write-action.py` does not save you here: it recognizes `body=@path` as a payload file and records its sha256, so the manifest looks correct while the argv still sends the literal text. Treat the manifest's `payload_files` entry as proof the file exists, never as proof the file's contents are what gets sent. The `prepare` step now hard-blocks this specific mistake, but the read-back check above is what catches the general class.

Notes:
- `databaseId` is the integer from `reviewThreads.nodes[].comments.nodes[0].databaseId` - **not** the GraphQL opaque `id`, which is only for `resolveReviewThread`.
- The same `--input` payload shape applies to any `gh api` write whose body is prose: PR review submissions, issue comments, comment edits.
- Do not `trap ... EXIT` on these files. Prepare, execute, and read-back run in separate shells, so an EXIT trap deletes the payload before `execute` re-hashes it and the action fails on payload drift. Clean up the payload files after `execute` and the read-back return, with `rm -rf "{reply_dir}"`.

---

## Resolve Review Threads

Two mutation shapes share one throttle rule. Pick the shape by call pattern; both go through the same `resolveReviewThread` GraphQL mutation. Both are GitHub writes: create a payload file, prepare the exact action manifest, show it with the thread IDs, obtain the immediate `AskUserQuestion` approval, then authorize and execute. Do not run raw `gh api graphql` mutations. Both shapes spell out `--method POST` because `gh api` reads `--input` as a write, and the `gh-api-read-guard` hook denies a write flag with no declared method.

### Shape A - Single-thread (address-comments Phase 9)

Use when each `resolveReviewThread` follows a per-thread reply, so calls must be sequenced one at a time per thread.

```bash
# Private 0700 payload dir - see external-mutation-policy.md -> Private payload directory.
QUERY_DIR=$(mktemp -d "${TMPDIR:-/tmp}/resolve-review-thread-XXXXXXXX")
QUERY_FILE="$QUERY_DIR/query.json"
jq -n --arg thread "{thread_graphql_id}" '{query:"mutation($thread:ID!) { resolveReviewThread(input:{threadId:$thread}) { thread { isResolved } } }", variables:{thread:$thread}}' > "$QUERY_FILE"
MANIFEST=$(python3 .claude/scripts/external-write-action.py prepare \
  --system github --github-owner "{owner}" \
  --summary "resolve review thread {thread_graphql_id}" -- \
  gh api --method POST graphql --input "$QUERY_FILE" | jq -r .manifest)
jq . "$MANIFEST"
# AskUserQuestion approved this exact manifest. Then:
python3 .claude/scripts/external-write-action.py authorize --manifest "$MANIFEST"
python3 .claude/scripts/external-write-action.py execute --manifest "$MANIFEST"
rm -rf "$QUERY_DIR"   # after execute returns; never in an EXIT trap, which deletes the payload before execute re-hashes it
```

Notes:
- `threadId` is the GraphQL opaque string `id` from `reviewThreads.nodes[].id` - **not** the integer `databaseId`.
- For `decline` threads: reply only, **do NOT resolve** - the reviewer may want to respond.

### Shape B - Batched aliased (prep-merge Phase 2a)

Use when you have N threads to resolve with no per-thread reply (e.g. auto-resolving bot-declined threads). One round-trip resolves all of them via GraphQL aliases.

```bash
# Private 0700 payload dir - see external-mutation-policy.md -> Private payload directory.
BATCH_DIR=$(mktemp -d "${TMPDIR:-/tmp}/resolve-review-batch-XXXXXXXX")
BATCH_FILE="$BATCH_DIR/batch.json"
# Build the aliases and IDs from the reviewed batch, then write one JSON request.
printf '%s\n' '{"query":"mutation { r0: resolveReviewThread(input:{threadId:\"<id0>\"}){thread{id}} ... }"}' > "$BATCH_FILE"
MANIFEST=$(python3 .claude/scripts/external-write-action.py prepare \
  --system github --github-owner "{owner}" \
  --summary "resolve reviewed bot-declined threads" -- \
  gh api --method POST graphql --input "$BATCH_FILE" | jq -r .manifest)
jq . "$MANIFEST"
# AskUserQuestion approved this exact manifest. Then:
python3 .claude/scripts/external-write-action.py authorize --manifest "$MANIFEST"
python3 .claude/scripts/external-write-action.py execute --manifest "$MANIFEST"
rm -rf "$BATCH_DIR"   # after execute returns, not in an EXIT trap
```

### Shared throttle rule (applies to both shapes)

GitHub's abuse detector treats high-rate review-thread mutations as suspicious. Throttle whenever the total number of mutations in this run exceeds 30:

1. **Chunk by 30** - split the call list into batches of ≤30. Shape B can batch all 30 into one round-trip via aliases; Shape A must still call sequentially.
2. **Sleep 4 seconds between calls (Shape A) or between batches (Shape B).**
3. **On HTTP 422** with body `{"resource":"PullRequestReview","code":"abuse"}`: pause 60 seconds, retry the same call once, then treat as a hard failure.

Reference incident (do not re-anchor in skills): sanitized pattern with 50+ review-thread mutations where GitHub returned HTTP 422 around call 30 - this is what motivated the 30-call threshold.

For Shape B specifically: if the alias batch itself contains > 30 sub-mutations, chunk the batch - GitHub treats each aliased sub-mutation as a separate call against the abuse counter.
