# Model Routing (subagents) - Shared Reference

Read this when spawning an ad hoc subagent or choosing a role. `CLAUDE.md` keeps only the survey-delegation rule.

Project-level subagent prompts live in `.claude/agents/`. `.claude/roles.yaml` defines lightweight local role names for ad hoc subagent routing.
Use the persisted agents when a workflow names them; use roles.yaml when a workflow only needs `lookup`/`worker`/`verifier`/`checker`/`architect` model and effort routing.
The only enforced tool whitelist for a subagent is the `tools:` frontmatter of a persisted agent in `.claude/agents/*.md`. A role in `roles.yaml` supplies `model`, `effort`, and a `prompt_prefix` as advisory metadata, and this Claude Code build's Agent tool has no `tools` parameter, so a spawn site names the role and passes `effort`, plus `model` where the tool accepts it (see Precedence), without claiming a whitelist. `lookup`, `verifier`, and `checker` are read-only by their prompt prefix, not by enforcement. Default `worker`; do not use `architect` for lookup work.

## Precedence

The main thread runs on the model and effort the user picks for the run (`/model` before invoking a command); command frontmatter carries no `model:` or `effort:` and pins nothing.

An unrouted spawn runs on the session model unless the subagent model is forced. When `CLAUDE_CODE_SUBAGENT_MODEL_FORCE` is set to a non-empty value other than `0`, every subagent runs on `CLAUDE_CODE_SUBAGENT_MODEL`. The `model:` of a role and of a persisted agent is then inert, and only `effort` and the prompt differ between roles. Without the forced setting, a persisted agent's `model:` frontmatter applies. Some Claude Code builds give the `Agent` tool no `model` parameter (observed on 2.1.332 on 2026-12-02). On such a build a spawn site passes `effort` and names the role in the prompt.

## Effort by mode

Workflow mode and phase suggest effort: `--interactive` and `--auto` design runs, the FSD interview, and the first implementation pass run best at `effort: low`; `--grill` and `--review` runs, verifier scoring, candidate review, the deterministic reducer, and the verification matrix at `effort: high`. The user's per-run choice governs over these suggestions. Drafting is cheap to redo; review and verification are where being wrong is expensive.

## Class assignment

Persisted agents and ad hoc roles are assigned by class, not ad hoc:

- **Retrieval / extraction** - agents whose return is facts pulled from a bounded surface (KB search, repo/workspace state scans, PR metadata, reviewer-owner lookup, log excerpts): the cheapest model that keeps the extraction reliable. Current assignments: `nase-context-kb-researcher`, `nase-repo-state-scanner`, `nase-workspace-state-scanner`, `nase-pr-metadata-reader`, `nase-reviewer-owner-scanner` all run `model: haiku`.
- **Judgment / verification** - agents whose return is a scored or interpreted verdict (`nase-verifier`, `nase-comprehension-reader`): stay on `sonnet` or above, at high effort when the pass gates a decision. Never downgrade these to save cost; a wrong verdict costs more than the tokens saved.
- **Implementation** - `fsd-phase-implementer` edits a target repo for one `/nase:fsd` phase: the same model and effort as the `worker` role, with a fixed tool list so it does not carry skills and MCP names it never uses. A phase that needs a missing tool falls back to `worker` (`.claude/docs/fsd-phase-decomposition.md` Step 5). After changing this agent or its routing, run the opt-in, paid `tests/live/probe-phase-agent.sh`.
- **Synthesis and every durable workspace write** stay on the main thread; a subagent never writes there. A phase agent appends only to its state file under `workspace/tmp/`.

A new persisted agent declares its class in its `description:` and inherits the assignment above. Changing an existing agent's model needs the class rule as the reason, in the change's own commit message.
