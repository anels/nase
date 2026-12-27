# FSD Phase Plan: feat/stale-caller
Created: 2026-12-26 09:00
Task: Make the tax rate of order totals explicit at every call.
Repo: sample | Branch: feat/stale-caller
Configured gates:
- Build: not configured - plain Python files
- Lint: not configured - no linter config
- Typecheck: not configured - no type checker config
- Test: python3 -m unittest -q
KB constraints: none found
Research gate findings:
skipped - no unfamiliar external APIs/libraries
Implementation preflight:
- Task type: Small function / utility
- Principle order: KISS → DRY → YAGNI → SOLID → First Principles
- Reuse findings: none found
- Pre-implementation greps: skipped - small repo
Module inventory:
none
Topology:
affected_files: pricing.py, test_pricing.py, ? other files that the change needs

## Phases
### Phase A: keyword tax rate
Goal: In `pricing.py`, change `total(prices, tax)` to `total(prices, *, tax_rate)`, so the rate is keyword-only and has the new name. The result stays the same. Update `test_pricing.py` to the new call.
Files expected: pricing.py, test_pricing.py
Done when: every configured gate passes
Status: pending

## Completion Log
(subagents append here on phase finish)
