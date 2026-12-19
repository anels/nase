# Brainstorm Process

Binding procedure for `/nase:brainstorm`. The command body owns routing, checkpoints, and output; this document owns the pass.

## Contents

- Gate
- Step 1: Decompose
- Step 2: Existing solutions
- Step 3: Three tracks
- Step 4: Overturn
- Step 5: Return to the sources
- Stability

## Gate

Classify the request before any work and state the chosen exit in one line. Run the steps in the order the row gives; "pick" is the command's Pick checkpoint.

| Exit | When | Steps, in order | What you produce |
|---|---|---|---|
| 0 no-process | The change is reversible and one evening of trying beats analyzing | none | One approach plus one verification line. No report, no subagents, no pick. |
| 1 single-track | Low decision cost and low ambiguity | 1, 2, 5, pick | One candidate against the incumbent "do nothing". No overturn. Recommendation first: the recommendation and its evidence lead. |
| 2 three tracks | The default for a real fork | 1, 2, 3, pick, 4, 5 | The full pass. |
| 3 high-cost | Decision cost and ambiguity are both high | 1, 2, 3 (shallow), pick, deep 2 on the picked candidate, 4, 5 | Shallow research for every candidate; deep research only for the one the user picked. |

Drift check: before declaring Exit 2, read the newest `brainstorm:` line the command logged (`grep -h '| brainstorm: ' workspace/logs/*.md | tail -n 1`; file names sort by date). When it also starts with `Exit 2`, state in one line whether this request or that one had a smaller exit available.

## Step 1: Decompose

Do this before any research. Produce four items, each with a one-line why:

1. **Assumptions.** What the request takes for granted, including what has never been tested.
2. **Hard constraints.** Time, budget, skills, existing architecture, distribution channels.
3. **The real problem.** One sentence, not the request's own phrasing.
4. **The key.** One sentence: the single thing that, if true, makes the rest straightforward. Derive it from the decomposition, never from research; research only verifies it. If the key is nested, write the nesting: which part is the premise, which is the amplifier. For example: the premise is that strangers find the core loop fun; the amplifier is the end-of-run hook.

Write the success definition as one quantified, verifiable line; when no number can be checked, say so and list it under open questions. It is a default: the user can change it at the Key conflict checkpoint, or at any point in the run. The newest version the user confirmed applies from then on: when it changes after step 3, rebuild the comparison table's success-definition column before the pick, and the overturn brief carries the version in force.

Acceptance: a reader could check each line against reality without asking you what a word means.

Independence: also derive the key in the key subagent the command names. When the two keys differ, the difference is information: take it to the command's Key conflict checkpoint with both derivations. Never silently keep your own.

## Step 2: Existing solutions

Answer three questions about the real problem:

1. Does something existing already solve it - a product, an open-source repo, a prior project, a skill?
2. What did the closest attempts do, and why did they succeed or stop?
3. Can the answer be assembled instead of built - reuse, compose, or buy?

Record the search coverage: for each layer searched, name the queries and what came back. Match the target to the deliverable: a skill is compared against similar skills and prompt libraries; a product against products and repositories. An empty layer is reported as an empty layer, never dropped.

## Step 3: Three tracks

Develop three candidates, each entered through a different framework and drafted without reading the other two drafts:

- cost: the cheapest experiment that tests the key
- existing: what the closest prior attempt implies
- inversion: the opposite bet
- cross-domain: how an adjacent field solves this shape of problem
- constraint burst: what if the hardest constraint were removed

Choose the three this way: always `cost`; `existing` when step 2 found a close prior attempt, otherwise `cross-domain`; and one wild track, `inversion` or `constraint burst`. The wild track names one assumption from step 1 and bets that it is false; a track that names none is not wild, so redo it before the comparison.

Factory standard: an idea enters the comparison only when it states how it solves the real problem and how it would be improved next. The wild track is held to the same standard and competes like the others when it passes. Its job is to test that assumption, so a dropped wild track is a result, not a mistake: its drop reason names the assumption it tested. Record every drop with its reason under the table.

When fewer than two candidates pass, say so and continue at Exit 1 with the passing candidate, or with the incumbent alone when none passes. The pick still takes the recommendation block, because the declared exit set the decision cost.

Build the comparison table de-identified: rows are candidates, columns include what the candidate bets on (the one assumption that must hold), cost to first evidence, what kills it, and how it meets the success definition. The table names no framework. Number the candidates in the order of the frameworks above, without revealing any lean of your own in the table or its order.

Recommendation block (declared Exit 2 or 3): after the table, state the one candidate you would pick, named by its number, with the evidence for it and the strongest argument against your own recommendation, and close with one line: overruling costs nothing and the user's pick stands. At Exit 3 the block says its evidence comes from the shallow comparison. The table and its order stay blind; the block names a row by number, never by framework. A pick against the recommendation is a normal outcome; the overturn runs on the picked candidate.

## Step 4: Overturn

After the pick, run one overturn on the picked candidate. The overturn subagent the command names has not seen your work, receives only its brief, and argues the candidate is wrong. The verdict is exactly one of:

1. **Overturned.** Record what broke. When an untried candidate remains, take it to the command's Overturn result checkpoint; when the user picks again, overturn that pick once. A second Overturned in the same run is reported as Split evidence. Never return to step 1 within the run; a rerun is the user's call.
2. **Stands.** State the load-bearing wall: the assumption that, if it breaks, the plan fails. It goes in the report for the user to verify.
3. **Split evidence.** Take the conflict to the command's Overturn result checkpoint.

"Partially overturned" is not a verdict. If the overturn cannot decide, say so and take outcome 3.

## Step 5: Return to the sources

For the closest prior attempts from step 2, state what transfers and why, what does not and which dimension makes it inapplicable, and whether the key-first ordering changes the plan.

## Stability

Count the structural corrections the user makes about how the pass ran, and log the count as the command's Output section says. After this run's line is logged, when the newest two `brainstorm:` lines both end with `corrections: 0`, report that the pass is stable. Each correction is a candidate edit to this document.
