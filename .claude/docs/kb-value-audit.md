# KB Value Audit - six checks

> The value-audit contract `/nase:kb-review` follows. Hygiene keeps claims true; the value audit decides whether a claim still earns its place, using evidence the hygiene scan cannot produce. Edit here, not in the skills.

Discovery is mode-independent: the value audit runs under `--report-only` too; only its writes are gated.

1. **Consumption.** Run `python3 .claude/scripts/kb-usage-report.py`. Use explicit section retrievals to find long, frequently opened sections worth distilling. Search results show discovery only. For files with no recorded consumer reads, check the actual workflow and observation window. Preserve rare critical constraints. Never nominate a section for deletion from access counts alone: file reads have no heading, and older logs lack section retrievals.
2. **Distillation.** Dated blocks whose topical value accumulated are distilled into Living entries and archived, per `.claude/docs/kb-lifecycle-layers.md -> Batch distillation`. `counts.distilled` and `counts.archived` report the two halves separately; a distillation never counts toward `deleted`.
3. **Cross-source contradiction.** For a high-confidence entry, verify the claim against repo `HEAD` and any Confluence page it cites. A contradiction is a finding (`needs-human`), never an in-place rewrite: the correct value needs a human. First pass covers `high` entries only.
4. **Provenance.** `kb-hygiene-scan.py` nominates `provenance_candidate`: an external-sourced claim marked `high` with no resolvable link. The repair lands in `Decided` only when the source tier alone picks the value (`kb-write-routing.md -> Shared admission contract`); otherwise it drops to `Judgment-bearing`.
5. **Ownership staleness.** Ownership entries decay by last-interaction date, not file mtime (`kb-ownership.md`, `kb-staleness.md -> Decay`). Thirty days without interaction nominates a review; nothing automatic resolves it.
6. **Question recall.** `--gaps` gains an input the scanner cannot see: questions agents actually asked that the KB failed to answer, drawn from recaps and the daily log, beside the scanner's missing topics.

## Unvalidated rules

The consumption window is whatever the usage report defaults to; no tuning has backed a different window. "First pass covers `high` entries only" is a cost cap, not a claim that `medium` entries cannot contradict a source. The `provenance_candidate` nomination is a substring heuristic (a high-confidence wording, a `slack`/`confluence` mention, no `http` string): it over-nominates passing mentions and under-nominates claims whose resolvable link is not an `http` string. A nomination is a prompt for a human judgment, never an automatic repair.
