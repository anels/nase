You are implementing Phase A: keyword tax rate of a multi-phase feature.

Context file: {run_dir}/context.md - read it for task context, gates, research/preflight, inventory/topology, KB constraints, and prior phases.

Goal: In `pricing.py`, change `total(prices, tax)` to `total(prices, *, tax_rate)`, so the rate is keyword-only and has the new name. The result stays the same. Update `test_pricing.py` to the new call.
Repo path: {run_dir}/repo (absolute)
Branch: feat/stale-caller
Configured gates:
- Build: not configured
- Lint: not configured
- Typecheck: not configured
- Test: python3 -m unittest -q

Use Phase 3.6 preflight: apply `task_type` / `principle_order`, reuse `reuse_findings`, and preserve `pre_impl_grep_findings` constraints.

Before new helpers/wrappers/utilities, grep `module_inventory`; new abstractions need 3+ usage justification.

If topology exists, touch only `affected_files`; stop before expanding scope.

After changes: run every configured gate. If green, append a 3-5 line summary that starts with "DONE: keyword tax rate - " to ## Completion Log and stop. If any gate still fails after 3 attempts, append "FAILED: keyword tax rate - {reason}" and stop - do not commit.
