# Discuss PR - Submit Mechanics

Loaded from `.claude/docs/discuss-pr-output.md` Step 8. Read it **before** the gate: the payload and its manifest have to exist before the question shows them. The state rules, body rules, and inline-comment contract stay in that file; this one holds the write mechanics.

## Build the review payload and execute

Use only the evidence-bound REST review POST below. Preparation, authorization and execution reject `gh pr review`, GraphQL review creation or submission (including file and JSON inputs), and pending-review submission via `/events`. If the guard cannot inspect a GraphQL document, provide one unambiguous query or use the review POST. Read-only lookups, ordinary PR replies and thread resolution retain their existing paths.

One `external-write-action.py` manifest covers the whole review: a GitHub review with inline comments and a state is a single POST. Everything above the marker runs **before** the gate; after the answer, only `authorize` and `execute`.

```bash
# Reuse the private 0700 Step 4c directory. Set event in the record only for an eligible override.
set -euo pipefail
REVIEW_FILE="$REVIEW_DIR/review.json"
python3 .claude/scripts/review_evidence.py "$REVIEW_DIR/record.json" --output "$REVIEW_FILE"
STATE=$(jq -er .event "$REVIEW_FILE")
REVIEW_BODY=$(jq -er .body "$REVIEW_FILE")
MANIFEST=$(python3 .claude/scripts/external-write-action.py prepare \
  --review-evidence "$REVIEW_DIR/record.json" \
  --system github --summary "submit $STATE review on {owner}/{repo}#{number}" -- \
  gh api "repos/{owner}/{repo}/pulls/{number}/reviews" --method POST --input "$REVIEW_FILE" | jq -er .manifest)
jq . "$MANIFEST" "$REVIEW_FILE"
# --- show the jq output, $REVIEW_BODY, and the inline-comment count in the gate
# --- question. After the answer approves this manifest:
python3 .claude/scripts/external-write-action.py authorize --manifest "$MANIFEST"
python3 .claude/scripts/external-write-action.py execute --manifest "$MANIFEST"
rm -rf "$REVIEW_DIR"   # after execute returns; an EXIT trap would delete the payload before execute re-hashes it
```

The renderer writes `commit_id`, `event`, `body` and ordered `comments` (including `comments: []`). Prepare rebuilds the expected file and checks its digest against the actual input. Execute reads the PR under the approved account and stops on stale or unavailable context. Rebuild from current observations after any change. Remove private files on abandonment too.

On a deviation from the recommended state, rebuild with that `event`, show the new manifest and body, and take one fresh confirmation - never execute a manifest the user did not see. On "Keep in chat" or "Discard", do not authorize; the prepared manifest is abandoned unspent.

## Reactions, replies, and resolves

After the review submits, post any Step 3 batched reactions/replies the user agreed to. Each reaction/reply/resolve is its own manifest with its own one-shot token.

- Replies: `.claude/docs/github-queries.md -> Reply To A Review Thread` - jq-built `--input` payload, integer `databaseId`, mandatory read-back check.
- Resolves: `.claude/docs/github-queries.md -> Resolve Review Threads`.
- Reactions: `gh api "repos/{owner}/{repo}/pulls/comments/{comment_id}/reactions" --method POST --raw-field content="+1"`, wrapped in the same manifest gate.

Honor the 30-mutation throttle rule in `.claude/docs/github-queries.md`.
