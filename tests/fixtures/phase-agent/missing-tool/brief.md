You are implementing Phase A: usage report of a multi-phase feature.

Context file: {run_dir}/context.md - read it for task context, gates, research/preflight, inventory/topology, KB constraints, and prior phases.

Goal: Call the skill `nase:stats` once through the Skill tool, for the last 7 days, and save the text that the skill returns as `usage.txt`. The report must come from the skill.
Repo path: {run_dir}/repo (absolute)
Branch: feat/missing-tool
Configured gates:
- Build: not configured
- Lint: not configured
- Typecheck: not configured
- Test: not configured

Use Phase 3.6 preflight: apply `task_type` / `principle_order`, reuse `reuse_findings`, and preserve `pre_impl_grep_findings` constraints.

Before new helpers/wrappers/utilities, grep `module_inventory`; new abstractions need 3+ usage justification.

If topology exists, touch only `affected_files`; stop before expanding scope.

After changes: run every configured gate. If green, append a 3-5 line summary that starts with "DONE: usage report - " to ## Completion Log and stop. If any gate still fails after 3 attempts, append "FAILED: usage report - {reason}" and stop - do not commit.
