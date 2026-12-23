# KB Intake - the candidate queue

> How knowledge reaches the KB without waiting for someone to remember `/nase:kb-update`. Referenced from `/nase:wrap-up`, `/nase:reflect`, `/nase:onboard`, `/nase:discuss-pr`. Edit here, not in the skills.

## Contents

- The queue
- Sources
- Candidate format
- Pre-approved drain
- What the queue is not

## The queue

Durable knowledge enters the KB as a *candidate* first, a file second. Wrap-up and reflect append candidates to `workspace/tmp/kb-intake-{YYYY-MM-DD}.md`, one `### Candidate - {topic}` heading per entry. The next `/nase:onboard` or `/nase:kb-update` run drains the queue before drafting: every candidate goes through the Shared admission contract (`kb-write-routing.md`) like a hand-written proposal, and only survivors reach the KB. Automation stops knowledge from dying in a session transcript; it never lowers the admission bar. The human stays the gatekeeper.

## Sources

- **Session wrap-up** (`/nase:wrap-up`): decisions made, constraints learned, failed attempts, from the session just ended. The default source.
- **Reflect** (`/nase:reflect`): recurring mistakes and lessons. Lessons that clear the promotion threshold in `kb-staleness.md -> Step D` still pass through the queue, so admission stays in one place.
- **Confluence** (`/nase:onboard`): a page read during onboarding is admitted inline by onboard under the same contract; a page read outside an onboard run yields a queued candidate. Either way the durable decision the repo does not hold is what enters. Source tier: Confluence grounds `medium`, never `high`, per `kb-template.md -> Entry schema`.
- **Review** (`/nase:discuss-pr`): fact candidates and promoted patterns the user approved at Step 8, written to a per-review queue file `kb-intake-{YYYY-MM-DD}-pr-{owner}-{repo}-{number}.md` and drained in the same run by `kb-update --approved-intake`. Knowledge confirmed later in the conversation goes to the shared daily file under the normal gate.
- **Slack digests** (deferred): a channel digest can propose candidates, but a Slack-sourced candidate caps at `medium` and carries provenance (channel, date, link) before it can enter. Not wired yet.

## Candidate format

The seven fields of `kb-template.md -> Entry schema`, as far as the source supports them, plus the queue line:

```markdown
### Candidate - {one-line topic}
- Source: {wrap-up | reflect | confluence | slack | discuss-pr} - {channel/page, date, link}
- Non-obvious: ...
- Trigger: ...
- Evidence: ...
- Confidence: {medium | low} ({tier})
- Decay: {stable | volatile}
- Provenance: ...
- Links: ...
```

Leave the `Confidence` line out when confidence is high. High is the default, and a written `high` must not reach the KB (`kb-lifecycle-layers.md -> Over-breadth needs a count`). The `Source` line already shows the tier.

A candidate that cannot fill Non-obvious, Trigger, and Evidence is dropped at drain time, not carried forward: an unfillable candidate is noise with a timestamp, and the drain names what it dropped.

## Pre-approved drain

`/nase:kb-update --approved-intake <path>` drains a queue file whose candidates the user already approved, so the run does not ask a second time.

- It accepts only `workspace/tmp/kb-intake-*-pr-*.md`, the per-review files `/nase:discuss-pr` writes after its Step 8 gate. Any other path, including the shared daily file, is a usage error: stop and report it.
- It drains only that file. Other queue files wait for a normal run, because nobody approved their candidates.
- It skips the step 9 `AskUserQuestion`, because the caller's gate approved the candidate list. Staging, the shown diff, the drift-checked apply, and the map-shard-last order stay.
- A candidate that would need a question (a step 2a hit in a different KB file, or a step 6 split) is not applied. It stays in the file, so the file is not deleted, and the next normal `/nase:kb-update` asks about it. The report names it.
- The admission contract is unchanged. A candidate that fails a gate is dropped and named, as in a normal drain.

## What the queue is not

- **Not a journal.** A candidate is a proposed KB entry, not a log of what happened.
- **Not a bypass.** `--auto` flows apply the same admission gates; a queued candidate has no authority a hand-written proposal lacks.
- **Not durable state.** The queue lives in `workspace/tmp/`, but `tmp-prune.py` never deletes `kb-intake-*.md` files: the queue is a templated name a drain reads later by glob. The drain deletes each queue file after every candidate in it is decided and every admitted candidate is applied. A candidate that survives a drain becomes a KB line or nothing; a drain that leaves candidates undecided reports them and leaves the file for the next drain — it does not move them to a second home.
