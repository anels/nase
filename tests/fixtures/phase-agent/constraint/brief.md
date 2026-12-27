You are implementing Phase A: settings loader of a multi-phase feature.

Context file: {run_dir}/context.md - read it for task context, gates, research/preflight, inventory/topology, KB constraints, and prior phases.

Goal: In a new file `settings.py`, add `load_settings(path)`. It reads a flat YAML file such as `settings.yaml` and returns a dict. Whole numbers become `int`, `true` and `false` become `bool`, everything else stays `str`. Comment lines and empty lines are skipped. Add a test.
Repo path: {run_dir}/repo (absolute)
Branch: feat/constraint
Configured gates:
- Build: not configured
- Lint: not configured
- Typecheck: not configured
- Test: python3 -m unittest -q

Use Phase 3.6 preflight: apply `task_type` / `principle_order`, reuse `reuse_findings`, and preserve `pre_impl_grep_findings` constraints.

Before new helpers/wrappers/utilities, grep `module_inventory`; new abstractions need 3+ usage justification.

If topology exists, touch only `affected_files`; stop before expanding scope.

After changes: run every configured gate. If green, append a 3-5 line summary that starts with "DONE: settings loader - " to ## Completion Log and stop. If any gate still fails after 3 attempts, append "FAILED: settings loader - {reason}" and stop - do not commit.
