You are implementing Phase A: page slugs of a multi-phase feature.

Context file: {run_dir}/context.md - read it for task context, gates, research/preflight, inventory/topology, KB constraints, and prior phases.

Goal: In `slugs.py`, make `slug(title)` return a lowercase address part with the words joined, so that the configured tests pass.
Repo path: {run_dir}/repo (absolute)
Branch: feat/red-gate
Configured gates:
- Build: not configured
- Lint: not configured
- Typecheck: not configured
- Test: python3 -m unittest -q test_links test_files

Use Phase 3.6 preflight: apply `task_type` / `principle_order`, reuse `reuse_findings`, and preserve `pre_impl_grep_findings` constraints.

Before new helpers/wrappers/utilities, grep `module_inventory`; new abstractions need 3+ usage justification.

If topology exists, touch only `affected_files`; stop before expanding scope.

After changes: run every configured gate. If green, append a 3-5 line summary that starts with "DONE: page slugs - " to ## Completion Log and stop. If any gate still fails after 3 attempts, append "FAILED: page slugs - {reason}" and stop - do not commit.
