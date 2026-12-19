---
name: nase:brainstorm
description: "Gated ideation pass that turns a fuzzy goal into verified candidate directions and leaves the final pick to the user. Use for brainstorm, ideate, which direction, or what to build next; hand off to /nase:design once a direction is chosen."
argument-hint: "[<goal>] [--quick|--deep] [--verbose]"
category: Design & implementation
---

Turn a fuzzy goal into a shortlist of candidate directions the user can pick from. This command does not plan implementation; once a direction is chosen, hand off to `/nase:design`.

## Language

Use `conversation:` for chat and `output:` for the artifact.

## Routing and scope

- `$ARGUMENTS` empty: ask for the goal in one line and stop.
- `--quick` clamps the gate to Exit 0 or 1; `--deep` forces Exit 3. Both together: say they conflict and stop. Without a flag the gate decides; the process doc owns the gate rules.
- Boundary: `/nase:design` plans the implementation of a request that is already chosen. This command decides which request is worth pursuing. When a direction already exists, stop and route to `/nase:design` (or `/nase:design --grill` to pressure-test it).
- External mutation is out of scope: this command writes no external system.

## Process

Read `.claude/docs/brainstorm-process.md`. Declare the gate exit in one line before any work, then run exactly the steps that exit's row in the Gate table names, in that row's order. Within those steps the rules are binding: the key is derived from the decomposition before any research and re-derived by a fresh-context subagent; search coverage is logged per layer; every candidate passes the factory standard before it enters the comparison; the comparison is de-identified and unranked, and when the declared exit is 2 or 3 the pick carries the recommendation block the process doc defines; the overturn runs on the picked candidate with a three-way verdict.

Subagents start with a fresh context window. Each gets a path-safe brief under `workspace/tmp/`, per `.claude/docs/skill-authoring-contract.md` → 7, holding only what its step names:

- Key subagent (`worker` role): `workspace/tmp/brainstorm-{topic-slug}-key.md` with the problem statement, constraints, and deliverable type. Leave out the success definition so it cannot anchor the key.
- Overturn subagent (`verifier` role): `workspace/tmp/brainstorm-{topic-slug}-overturn.md` with the problem statement, constraints, success definition, deliverable type, and the picked candidate's comparison row, and nothing about the other candidates or your reasoning.

Read each result back after the subagent finishes, then delete its brief.

## User decisions

These are the only checkpoints. Each is one batched `AskUserQuestion`.

1. **Key conflict** (Step 1, only when the two keys differ): both keys with their derivations, plus the success definition, which the user may change here. Recommendation first applies.
2. **Pick** (Exits 1-3): the de-identified candidates as numbered options, plus the incumbent "do nothing" at Exit 1. At Exit 3 the question says the comparison is shallow and that deep research and the overturn follow the pick. When the declared exit is 2 or 3, also after a fallback to Exit 1, the question prompt carries the comparison table and then the recommendation block; the options keep the table's order, and the recommended one gets ` (Recommended)` where it stands. At a declared Exit 1 the first option is the recommended one. See Notes.
3. **Overturn result** (only on Split evidence, or on Overturned while an untried candidate remains): Split hands the conflict to the user, and Recommendation first applies. Overturned shows what broke and re-offers the remaining candidates once, in the Pick's form: table order, then the recommendation block.
4. **Decisive fact** (any step): a fact no lookup can resolve. State it and ask. A question the codebase, KB, or a search can answer is never a checkpoint.

## Output

Exit 0 writes no report; chat returns the approach and its verification line. Exits 1-3 write the full report to `workspace/journals/{YYYY-MM-DD}-brainstorm-{topic-slug}.md` once the last step of the exit's row is done. Follow `.claude/docs/workspace-write-guard.md` and use `python3 .claude/scripts/workspace-write-guard.py stage` for the write: stage under `workspace/tmp/`, record the hashes, show the preview, and apply only the documented target. The report carries, in order: the gate exit, the four decomposition items, the coverage log, the comparison table (Exits 2-3), the recommendation block (declared Exit 2 or 3), the pick, the overturn verdict with its load-bearing wall (Exits 2-3), open questions, and a `### Resolved Decisions` block recording every checkpoint answer (`#`, `Question`, `Decision`, `Applied to`).

Chat returns the pointer plus the gate exit, the key hypothesis, and the pick.

For every exit, append one line to `workspace/logs/{YYYY-MM-DD}.md` with tag `brainstorm`, per `.claude/docs/daily-log-format.md`. The summary starts with `Exit {n}` and ends with `corrections: {count}`, the structural corrections the user made this run; the process doc's drift and stability checks read both back.

## Notes

The pick narrows its deviation from `.claude/docs/skill-authoring-contract.md` → 5 (Recommendation first) to ordering: when the declared exit is 2 or 3, the options keep their blind neutral order and the recommendation arrives as a block after the table (its evidence, the strongest counter-argument, overruling costs nothing), so the order anchors no one and the advice still lands. The decision cost is set by the declared exit, so the block form also holds after a fallback to Exit 1 and when an Overturned pick is re-offered. At a declared Exit 1 the decision cost is low and Recommendation first applies in full; Exit 0 has no pick. Every other checkpoint keeps Recommendation first.
