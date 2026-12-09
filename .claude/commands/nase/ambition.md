---
name: nase:ambition
description: "Rewrite a small task into a 100x-ambition brief: aim at the final outcome, break default premises, set a near-delusional bar with the strongest method, and close with adversarial proof. Use for think bigger, 100x, ambitious rewrite, or raise the ceiling."
argument-hint: "<task-or-prompt> [--verbose]"
category: Design & implementation
model: sonnet
effort: high
---

Focus the work on the goal, not the process. Every process and means may change, including tearing the current approach down entirely; only the outcome is what we actually want. Lock only what is genuinely untouchable, then push the goal deep enough that small fixes could never reach it, and prove how far it got.

Follow `.claude/docs/skill-contract.md` for artifact output.

## Arguments

`$ARGUMENTS` is the task, prompt, or plan to rewrite. Write the rewritten brief and the step-5 closing report to `workspace/tmp/ambition-{YYYY-MM-DD}-{short-slug}.md`, overwriting on re-run (skill-contract rule 1). `--verbose` dumps the full brief inline in addition to writing the artifact (skill-contract rule 3).

## Workflow

1. **Lock only external constraints.** Look at the current state and pick out only the limits outside this task's control (public interfaces, data, compliance, budget/time, a style floor that must not move). Do not admit old processes or habits as constraints. When the task modifies existing content, or missing premises would send the work sideways, stop and ask the user one `AskUserQuestion`: "In this task, what absolutely must not change?" For an open-ended task with nothing to modify, state the default premises you are breaking past and proceed. Once confirmed, every intermediate process and means defaults to rebuildable.
2. **Aim the 100x at the final outcome, premises first.** Establish the current baseline or the industry-default approach. If the stated target sits on a local means, lift it one level to the real outcome for the user or the business (for example, "cleaner code" becomes "the cost of a change drops 100x"), and make every dimension serve that outcome instead of optimizing separately. Name 1-2 default premises that keep the status quo stuck and break them explicitly before writing anything; an unbroken premise means the work is not 100x.
3. **Set a near-delusional bar, then pick the strongest method.** From the 100x height, set one standard that sounds almost unreasonable, that incremental work provably cannot reach, and whose pass/fail is decidable (quantify to an order of magnitude or to zero; for experience or aesthetic goals write the concrete user behavior or memory shift instead of inventing a fake metric). Then call the strongest method in or across the field directly; do not pre-write trivial micro-steps. If reaching the bar requires breaking a locked constraint, stop, lay out the tradeoff, and wait for approval.
4. **Strip out the inflation with adversarial checks, push to the deepest reachable point.** Where the work is hands-on, start from an isolated branch or copy as the escape hatch, build the complete result, and after the first improvement keep attacking the newly exposed bottlenecks until the bar is met or a real limit is hit, using counterexample stress tests and comparison re-checks to remove inflation. Where the work stops at design, deliver a design concrete enough to prototype directly, state the conventional approaches being abandoned and their cost, delete every "correct platitude" that would fit any mediocre work unchanged, and attach a low-cost validation experiment with explicit failure criteria.
5. **Close honestly.** Never cross a locked constraint. Report the real achieved effect and magnitude with direct before/after evidence (physical or practical limits may cap it at 60x; it may overshoot to 1000x; experience goals are judged against the bar as written), plus the verification evidence, the most fragile premise of the approach, and the true ceiling.

## Boundaries

- External mutation (Slack, Jira, Confluence, GitHub writes, cloud resources) is out of scope for this command.
- Implementation work inside a repo follows the git-safety rules in `.claude/docs/skill-authoring-contract.md`; the isolated branch or copy from step 4 is the escape hatch, not a license for destructive git.
- Not for single-point fixes, simple questions, or routine work that needs no change from the status quo.
