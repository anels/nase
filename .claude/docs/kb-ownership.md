# KB Ownership Map - declared vs effective

> What the ownership layer holds and when it goes stale. Referenced from `/nase:onboard`, `/nase:request-review`, `/nase:kb-review`. Edit here, not in the skills.

## Two layers

| Layer | What it is | Where it lives |
|---|---|---|
| Declared | CODEOWNERS and org-chart ownership | The repo. Never copied into the KB; code already holds it. |
| Effective | Who actually reviews and decides: the DRI a CODEOWNERS entry hides, review preferences per team, escalation paths | `workspace/kb/` ownership entries, written per `kb-template.md -> Entry schema` |

CODEOWNERS names a directory; it says nothing about Tom owning it on paper while Lisa has reviewed every change to it for a year. That gap is learnable only from review history and conversation, which makes it exactly the kind of fact the KB exists for: costly to re-derive, not in the codebase.

## What an ownership entry holds

- **Effective reviewer / DRI** per area, with the review history that evidences it (PR links).
- **Review preferences** per team or person: what they actually block on, the PR size they accept in practice, what they wave through.
- **Escalation path**: when a review is stuck, who decides.
- **Last interaction date** for the person, as a line in the entry: `Last interaction: YYYY-MM-DD`.

## Volatile decay

Ownership entries are `volatile` per `kb-staleness.md -> Decay`. The staleness signal is the entry's last-interaction date, not file mtime: 30 days without interaction makes the entry a review candidate. A person who changed teams, went on leave, or left is invisible to every code-derived signal, which is why this layer decays fastest and is never auto-repaired: only a fresh interaction record or a human answer settles it, so `/nase:kb-review` routes it to `Judgment-bearing`.

## Provenance

Review history (PR links) grounds `high`. A statement from conversation about who owns what is Slack-tier: `medium` cap, provenance required. CODEOWNERS itself is never evidence of effective ownership; it is the baseline the KB entry documents a deviation from.
