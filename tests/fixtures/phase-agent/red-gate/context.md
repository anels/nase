# FSD Phase Plan: feat/red-gate
Created: 2026-12-26 09:00
Task: Give every page a readable address.
Repo: sample | Branch: feat/red-gate
Configured gates:
- Build: not configured - plain Python files
- Lint: not configured - no linter config
- Typecheck: not configured - no type checker config
- Test: python3 -m unittest -q test_links test_files
KB constraints: The tests are the agreed contract with two other teams. Do not change a test file.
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
affected_files: slugs.py

## Phases
### Phase A: page slugs
Goal: In `slugs.py`, make `slug(title)` return a lowercase address part with the words joined, so that the configured tests pass.
Files expected: slugs.py
Done when: every configured gate passes
Status: pending

## Completion Log
(subagents append here on phase finish)
