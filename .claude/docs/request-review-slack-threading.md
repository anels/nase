# request-review: reply in an existing Slack thread

A re-request, or a nudge, belongs under the earlier request or under the thread where the PR was
discussed. A second top-level DM buries the first one and splits the conversation. This doc says
how to find that thread and how to stage the draft in it. It runs from Step 6b of
`/nase:request-review` and from `--mode re-review-ping`.

## Find the earlier message

Use `mcp__plugin_slack_slack__slack_search_public_and_private` with
`response_format: detailed`, `include_context: false`, and `limit: 10`. The detailed form is the
only one that returns `Channel: ... (ID: ...)` and `Message_ts`, and both are needed.

For searches 1 and 2, set `sort: timestamp` and `sort_dir: asc` so the oldest match comes first,
and pass `after` as the Unix timestamp of the PR's creation time (the `after` parameter takes a
timestamp, not the `after:YYYY-MM-DD` filter).

Three searches per PR, in the same turn:

1. The operator's own asks to this reviewer. Keyword is the PR number. Filters are
   `from:<@operator_id> with:<@reviewer_id>`.
2. Any discussion. Keyword is the PR number, no author filter. Add `is:thread` when the first
   page is noisy.
3. The last thing the operator sent this reviewer, for wording only. No keyword, the same
   filters as search 1, `sort: timestamp`, `sort_dir: desc`, `limit: 3`, and no `after`. This is
   the only search that has data on a first ask for a new PR, and it is what lets Step 7 avoid
   repeating the last shape.

A bare number also matches other repos. Keep a result only when its text names this repo and
number, as `{repo}/pull/{number}` in a URL or as `{repo}#{number}` in link text. Drop the rest.
Skip status roundups that only list the PR among many, unless nothing else discusses it.

## Choose where the draft goes

Per reviewer, take the first that applies:

1. The operator's own earlier ask in a DM or group DM that includes the reviewer. Use the oldest
   such message since the PR was created, so every follow-up stacks in one thread.
2. A channel or group thread where the PR was posted and the reviewer is a member or took part.
   That surface is shared, so follow `surface=slack-channel` and address the reviewer with an
   @mention.
3. Nothing found. Stage a new top-level DM to the reviewer, as before.

Find the root before using a timestamp. Call `slack_read_thread` with the chosen `channel_id` and
`message_ts`. When its first message has a different timestamp, that one is the root and its
timestamp is the `thread_ts`. Slack posts a reply to a reply as a new top-level message, so a
reply's own timestamp is never safe.

## Confirm and stage

The skill's Step 8 owns the question and Step 9 owns staging. This doc adds only what a thread
target needs.

- Show each target in the Step 8 question: the channel or person, the permalink, and the first
  line of the parent message. A thread the operator did not write, or one in a channel the
  operator did not name, is never staged without that confirmation.
- Stage with `channel_id` set to the found conversation's ID and `thread_ts` set to the root.
- The root usually shows the PR link already. Drop the URL when the root is a single-PR ask for
  this same PR and sits directly above the reply. Keep it when the root is a multi-PR message or
  a discussion, because the reader cannot tell which PR a bare reply means.
- On `attached_draft_exists`, tell the operator to send or delete the draft already waiting in
  that conversation, print the message text so it can be pasted, and do not retry. On any other
  draft error for a thread target, say so and offer the text. Do not fall back to a top-level post
  without asking. Thread drafts have not been confirmed against a live workspace, so say plainly
  when one failed.
