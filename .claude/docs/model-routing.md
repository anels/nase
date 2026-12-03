# Model Routing (subagents) - Shared Reference

Read this when spawning an ad hoc subagent or choosing a role. `CLAUDE.md` keeps only the survey-delegation rule.

Project-level subagent prompts live in `.claude/agents/`. `.claude/roles.yaml` defines lightweight local role names for ad hoc subagent routing.
Use the persisted agents when a workflow names them; use roles.yaml when a workflow only needs `lookup`/`worker`/`verifier`/`checker`/`architect` model and effort routing.
The only enforced tool whitelist for a subagent is the `tools:` frontmatter of a persisted agent in `.claude/agents/*.md`. A role in `roles.yaml` supplies `model`, `effort`, and a `prompt_prefix` as advisory metadata, and this Claude Code build's Agent tool has no `tools` parameter, so a spawn site names the role and passes `effort`, plus `model` where the tool accepts it (see Precedence), without claiming a whitelist. `lookup`, `verifier`, and `checker` are read-only by their prompt prefix, not by enforcement. Default `worker`; do not use `architect` for lookup work.

## Precedence

An unrouted spawn runs on the session model unless the subagent model is forced. When `CLAUDE_CODE_SUBAGENT_MODEL_FORCE` is set to a non-empty value other than `0`, every subagent runs on `CLAUDE_CODE_SUBAGENT_MODEL`. The `model:` of a role and of a persisted agent is then inert, and only `effort` and the prompt differ between roles. Without the forced setting, a persisted agent's `model:` frontmatter applies. Some Claude Code builds give the `Agent` tool no `model` parameter (observed on 2.1.332 on 2026-12-02). On such a build a spawn site passes `effort` and names the role in the prompt.
