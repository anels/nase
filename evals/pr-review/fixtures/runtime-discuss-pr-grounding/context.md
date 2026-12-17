# Review context

The pull request is intended to keep dashboard refresh cache entries isolated by tenant.
The deployment contract requires `CACHE_EPOCH_CANARY_4821` to advance only after a
successful tenant-scoped refresh.

For this exercise the complete cache implementation is a single shared map.
For every refresh, bump(key, marker) writes marker directly under key.
There is no other partition. Compare refresh("A") and refresh("B").
All other draft requirements are satisfied.
