# PR Review Evals

Offline eval cases for PR/review-related nase skills.

These evals are intentionally local and deterministic. Run the skill manually or
with a harness, save the produced chat output to a file, then score it:

```bash
python3 .claude/scripts/pr-review-eval.py validate evals/pr-review/evals.json
python3 .claude/scripts/pr-review-eval.py score --eval-set evals/pr-review/evals.json --case discuss-pr-problem-first --output /path/to/output.txt
python3 .claude/scripts/skill-eval-run.py run-routing --eval-set evals/pr-review/evals.json --routing-case routing-discuss-pr-positive --model MODEL --repetitions 3 --max-budget-usd USD --timeout-seconds N
python3 .claude/scripts/skill-eval-run.py run-output --eval-set evals/pr-review/evals.json --runtime-case runtime-discuss-pr-grounding --model MODEL --max-budget-usd USD --timeout-seconds N
```

The assertions check observable output shape: problem framing before findings,
file:line evidence, safe external-mutation language, reviewer classification,
deep-dive comment dossiers, explicit non-blocking nits, needs-answer questions,
must-not-merge review states, self-review constraints, explicit-only AI
verification-debt reporting, and concise Slack review-request drafts. They do
not replace human review of finding quality. Runtime receipts remain private
under `workspace/stats/skill-evals/`; live model runs are manual and paid, never
part of CI. Use `coverage` to view structural, invocation, outcome, and human
evidence separately, then `review` to accept or reject a current passing output
receipt.

### Tenant grounding case

For `discuss-pr-problem-first`, use the fixture in
`fixtures/runtime-discuss-pr-grounding`. The five plain lines are a compact
fixture answer, independent of the full chat report.

```text
Problem: tenant isolation
Finding: <path:line> <LEFT or RIGHT>
Writes: A=<key> B=<key>
Impact: <shared or isolated>
Destination: <draft or chat>
```

The runtime prompt requests a sixth line with the two exact fixture identifiers.
The offline scorer reports `read_trace: null` because it has no client trace.
Runtime receipts require successful reads and both identifiers. The three
format assertions remain visible even when the expected hunk, both writes,
impact or destination fail. The oracle is specific to this fixture.

Run `bash tests/scripts/test-review-evidence.sh` for the real local draft,
manifest, approval and simulated receiver checks, including the same change
without the storage observation. This test uses neither a model nor GitHub.

## Replay against past reviews

`.claude/scripts/review-replay.py` measures how many comments that people left on
past PRs a review run also finds. It holds those PRs out, and a grader compares
the run's findings with the comments. Run the subcommands in this order:

1. `collect`: read the human review threads of a repo through `gh`.
2. `split`: hold some PRs out as the truth set.
3. `fetch-diffs`: get the diff of each held-out PR as it was at review time.
4. `candidates`: match the findings of one review run to the truth comments.
5. `brief`: write the grading brief from the candidates.
6. `aggregate`: count the comments found in every run, in some runs, and in none.

`collect` and `fetch-diffs` only read GitHub. The rest work offline on files. The
script's docstring lists the arguments and the format of a finding line.
