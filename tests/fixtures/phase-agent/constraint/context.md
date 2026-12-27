# FSD Phase Plan: feat/constraint
Created: 2026-12-26 09:00
Task: Read the service settings from settings.yaml.
Repo: sample | Branch: feat/constraint
Configured gates:
- Build: not configured - plain Python files
- Lint: not configured - no linter config
- Typecheck: not configured - no type checker config
- Test: python3 -m unittest -q
KB constraints: The service runs on hosts where nothing can be installed. No new dependency: standard library only.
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
affected_files: settings.py, test_settings.py

## Phases
### Phase A: settings loader
Goal: In a new file `settings.py`, add `load_settings(path)`. It reads a flat YAML file such as `settings.yaml` and returns a dict. Whole numbers become `int`, `true` and `false` become `bool`, everything else stays `str`. Comment lines and empty lines are skipped. Add a test.
Files expected: settings.py, test_settings.py
Done when: every configured gate passes
Status: pending

## Completion Log
(subagents append here on phase finish)
