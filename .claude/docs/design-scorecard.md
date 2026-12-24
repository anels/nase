# Design Scorecard Contract

One scoring round is one or more verifier calls plus `record`. `.claude/docs/design-auto-mode.md → 4a` says when to call what. This file holds the formats and the commands.

## Brief to the verifier

End the brief with the text from here to `## Round files`, and say that it replaces the agent's default return shape.

Start your answer with one table of exactly 14 rows, in this order: Specificity, Testability, Grounding, Scope, Root cause, Intent, System-level fix, Risk, Elegance, Reviewability, PR readiness, Readiness, ETA, TL;DR.

```markdown
| Criterion | Score | Blocking | Rule | Gap |
|---|---|---|---|---|
| Specificity | PASS | - | - | - |
| Testability | WEAK | yes | direction | Criterion 4 cannot run as worded (Success Criteria). Say "a sibling column". |
```

| Column | Values |
|---|---|
| `Score` | `PASS`, `WEAK`, `FAIL`, `N/A`, `NS`. `N/A` is allowed only on Root cause (the work is not a bug), Risk (the design has none of the listed surfaces) and ETA (the draft says `Not requested.`). `NS` means not scored. Only a follow-up verifier may use it, for a criterion it cannot judge from the parts it was given. |
| `Blocking` | `yes` or `no` on a `WEAK` row, `-` on every other row. |
| `Rule` | On a blocking row, one of `intent`, `decision`, `direction`. These are the three rules of the Approval bar in their order. `-` on every other row. |
| `Gap` | One line. On a `WEAK` or `FAIL` row: the gap, the draft section and the smallest fix. On an `N/A` row: why the criterion does not apply. `-` on a `PASS` or `NS` row. No `\|` character. |

After the table write one line: `Unread: none`, or `Unread:` followed by a comma-separated list of the section headings or item ids you did not read. Free text may follow.

Read the draft in at most 8 reads of up to 150 lines each. Then open at most 8 cited references. Then write the table. List every part of the draft you did not reach under `Unread:`.

## Round files

Save each verifier answer unchanged to `workspace/tmp/scorecard-{slug}-{YYYYMMDD-HHMMSS}-r{N}-{k}.md`. The time is the start of the run, `{N}` is the round and `{k}` counts the verifier calls of the round from 1, retries included. The main thread never writes or edits a scorecard row.

A follow-up verifier is a fresh verifier in the same round that scores only the parts an earlier one listed as unread. Its `Unread:` line lists the parts of its own assignment that it did not read. `NS` is not a pass. It means the earlier row stands.

## Commands

```bash
python3 .claude/scripts/design-score-ledger.py record --slug {slug} --mode auto|interactive|review \
  --round {N} --scorecard-file {file} [--scorecard-file {file} ...] \
  [--blocker '{text}' ...] [--accept-unread] [--check] --precheck-findings {K}
python3 .claude/scripts/design-score-ledger.py tally [--days N] [--slug {slug}]
```

- Pass the files in the order the verifiers ran. `record` keeps the worst row of each criterion, so a later file can add a gap and cannot clear one.
- Keep the single quotes around `--blocker` text, and write it with no single quote. Inside double quotes the shell runs a `$(...)` or a backtick from the text.
- Every `record` call of one round carries the same `--slug`, `--round` and `--precheck-findings` values. The file list, `--accept-unread` and `--check` change. A `--check` call may leave out `--blocker`.
- `--round` is the scoring iteration within the current run, starting at 1.
- It prints JSON with `verdict` (`approved`, `needs-revision`, `incomplete`), `fail`, `blocking_weak`, `non_blocking_weak`, `unread` and `recorded`. `incomplete` and `--check` record nothing.
- The JSON holds no gap text. Read the gaps from every scorecard file of the round.
- Exit 2 means invalid input, such as a malformed scorecard. Exit 1 means the ledger write is not confirmed. Then use the printed verdict, do not run `record` again for that round, and report the unconfirmed write in the final message.
