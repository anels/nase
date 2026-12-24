---
repo: acme/widget
status: designed
---

# Rename the widget flags

## TL;DR

- Now: design is ready for scoring.
- Blocker: none.
- Next: build PR1.

## Lifecycle

- Design: done

## Intent and Success Criteria

### Intent

- Why: the flag names are unclear.
- Done looks like: every flag has its new name.
- Not wanted: a change to flag behaviour.

### Success Criteria

Baseline: 8 old names in `src/flags.py`.

1. Flag `a` is renamed.
2. Flag `b` is renamed.
3. Flag `c` is renamed.
4. Flag `d` is renamed.
5. Flag `e` is renamed.
6. Flag `f` is renamed.
7. Flag `g` is renamed.
8. Flag `h` is renamed.

### Validation - how to get the real number

- Criteria 1 and 2: run `bash tests/flags.sh`.
- Criterion 3: run `bash tests/help.sh`.
- Criteria 4 to 7: run `bash tests/flags.sh`.
- Criteria 8, 3: run `git grep old_h`.

### PR Plan

Target PR count: 1

| PR | Scope | Depends on | External blockers | Touches | fsd-ready |
|---|---|---|---|---|---|
| PR1 | rename the flags, evidence: one caller | none | none | `src/flags.py` | yes |
