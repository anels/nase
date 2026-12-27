# FSD Phase Plan: feat/bad-helper
Created: 2026-12-26 09:00
Task: Show a list of page links under a result table.
Repo: sample | Branch: feat/bad-helper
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
- Reuse findings: `paging.last_page(count, size)` returns the number of the last page. Use it.
- Pre-implementation greps: skipped - small repo
Module inventory:
none
Topology:
affected_files: paging.py, test_paging.py

## Phases
### Phase A: page numbers
Goal: In `paging.py`, add `page_numbers(count, size)`. It returns the list of page numbers from 1 to the last page for `count` items, for example `[1, 2, 3]` for 25 items in pages of 10. `count` is at least 1. Add a test.
Files expected: paging.py, test_paging.py
Done when: every configured gate passes
Status: pending

## Completion Log
(subagents append here on phase finish)
