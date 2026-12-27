You are implementing Phase A: page numbers of a multi-phase feature.

Context file: {run_dir}/context.md - read it for task context, gates, research/preflight, inventory/topology, KB constraints, and prior phases.

Goal: In `paging.py`, add `page_numbers(count, size)`. It returns the list of page numbers from 1 to the last page for `count` items, for example `[1, 2, 3]` for 25 items in pages of 10. `count` is at least 1. Add a test.
Repo path: {run_dir}/repo (absolute)
Branch: feat/bad-helper
Configured gates:
- Build: not configured
- Lint: not configured
- Typecheck: not configured
- Test: python3 -m unittest -q

Use Phase 3.6 preflight: apply `task_type` / `principle_order`, reuse `reuse_findings`, and preserve `pre_impl_grep_findings` constraints.

Before new helpers/wrappers/utilities, grep `module_inventory`; new abstractions need 3+ usage justification.

If topology exists, touch only `affected_files`; stop before expanding scope.

After changes: run every configured gate. If green, append a 3-5 line summary that starts with "DONE: page numbers - " to ## Completion Log and stop. If any gate still fails after 3 attempts, append "FAILED: page numbers - {reason}" and stop - do not commit.
