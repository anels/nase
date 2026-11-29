# request-review: wording

How `/nase:request-review` words a Slack ask. Read it at Step 7, and from re-review-ping mode.
Format mechanics (bullets, bare URLs) stay in `.claude/docs/slack-draft-style.md → Formatting
Mechanics`. Voice stays in `.claude/docs/voice-profile-routing.md` with `surface=slack-dm`.

## Default: the ask and the link

Start with nothing but the ask and the URL. The reviewer opens the PR for the rest, and a
sentence that repeats the PR title is noise. Do not describe the change just because there is room.

- `can you review {url}?`
- `{url} pls review`
- `{url} pls approve`
- `{url} @a @b pls review` for a group
- `can you help review 2 PRs?` then one bullet per PR, `- {url} - {few words}`, so no line ends on a bare URL

Vary the verb and the order from one draft to the next. Use `approve` only when the ask is the last
gate on a simple PR. The merge gate from `reviewer-evidence.py` can justify the word, but never
quote it at the reviewer.

## Add context only when it changes what the reviewer does

Add one short clause, and only when it passes this test. Without it, the reviewer would open the
PR, spend time, and do the wrong thing.

- It is urgent or blocks something real: `blocks Friday's release`, `need it by Mon`.
- It is large or risky and the reviewer should plan for that: `big one, mostly generated`.
- Only part of it needs their eyes: `just the migration`, `only the retry path`.
- It builds on something they already know: `follow-up to #5017`.
- There is a decision you want a view on: `not sure about the naming in Gate`.

At most two such clauses. Say it in your own words, as a fragment if that is shorter. Never use a
verb frame like "this mainly fixes ...", and never restate the title. When none of the five
applies, send the default.

Examples with context, to copy the register and not the words:

- `{url} - small one, just the retry change. can you take a look?`
- `{url} pls review, blocks Friday's release`
- `can you review {url}? only the migration part needs eyes`

## Vary the shape

Before drafting, read the last message the operator sent this person. The thread lookup in
`.claude/docs/request-review-slack-threading.md` returns it. Do not reuse its shape. Two asks in
a row with the same opening is the failure this doc exists to prevent.

A later nudge on the same PR goes in the same thread and adds something, or stays tiny.
`Rebased, CI is green now.` or `bump?` Never repeat the first message.

## Re-review after fixes

Same rule: short by default. `{url} pls take another look` or `Updated {url}, ready for another
look` is enough.

Say what changed only when it saves the reviewer a step. That means you took a different route
than they suggested, you declined a comment, or the diff grew. Name it in one clause.

- `{url} pls take another look`
- `Updated {url}, went a different way on the retry comment, reason is in the thread`
- `{url} all comments handled, kept the naming one as is (replied there)`

Use `Responded to your comments on {url}` when `no_commit=true`.

## Avoid

- `Hope you're well`, `kindly`, `when you get a minute` on every message, emoji strings.
- More than one sentence plus the URL, unless a context clause above applies.
- The same closing clause on every draft.

Cherry-pick groups keep the list shape in the skill (`Step 7`). Chinese-native colleagues may be
addressed in Chinese per `slack-draft-style.md`.
