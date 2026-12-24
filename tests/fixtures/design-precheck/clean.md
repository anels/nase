---
repo: acme/widget
status: designed
---

# Cache the widget lookup

## TL;DR

- Now: design is ready for scoring.
- Blocker: none.
- Next: build PR1.

## Lifecycle

| Phase | Status |
|---|---|
| Design | done |

## Intent and Success Criteria

### Intent

- Why: the lookup is slow.
- Done looks like: a repeated lookup reads the cache.
- Not wanted: a new storage service.

### Success Criteria

| # | Given / When / Then | Check | Baseline |
|---|---|---|---|
| 1 | A repeated lookup reads the cache. | `bash tests/cache.sh a|b` | The test does not exist. |
| 2 | After deploy the latency drops. | manual: read the latency panel | 900 ms. |

### PR Plan

Target PR count: 1

| PR | Scope | Depends on | External blockers | Touches | fsd-ready |
|---|---|---|---|---|---|
| PR1 | add the cache | none | none | `src/cache.py`, `tests/cache.sh` | yes |

Evidence: no open PR touches the cache.

- Overlap with `other-effort`: `src/cache.py` - safe: its PR1 is merged.
