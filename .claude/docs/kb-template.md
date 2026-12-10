# KB File Template

## Contents

- Writing Conventions (apply to every KB write)
- Project KB Structure
- Overview
- Architecture Map
- Data Flow / Architecture
- Ownership Map
- Key Files
- Build & Run Commands
- Code Standards
- Critical Constraints
- Brittle Boundaries
- Change Playbook
- Deployment
- CI/CD Pipelines
- PR Gates
- Azure Pipelines
- Related Repos

## Writing Conventions (apply to every KB write)

Applies to project KBs and general KB entries written by `/nase:learn`, `/nase:kb-update`, `/nase:onboard`. Borrowed from `codealmanac` `.almanac/README.md` notability discipline.

**Prose rules**
- Every sentence contains a specific fact. If it doesn't, cut it.
- "is", not "serves as". No vague attribution, no hedging.
- Prose first. Bullets for genuine lists. Tables only for structured comparison.
- No formulaic conclusions. End with the last substantive fact.
- Reference env vars and config paths exactly: `ANTHROPIC_API_KEY`, not "the API key"; `~/.claude/settings.json`, not "the settings file".
- No speculative content ("chosen for scalability" when reason is unknown).
- A claim about current state carries the commit SHA or date it was verified. Write "As of `repo@abc1234`, X", not "X is currently".

**Notability bar - write an entry when:**
- A decision that took discussion, research, or trial-and-error
- A gotcha discovered through failure
- A cross-cutting flow that spans multiple files
- A constraint or invariant not visible from the code
- A subsystem or third-party integration referenced by multiple places

**Do not** restate what code already says. **Silence is acceptable** - if nothing meets the bar, write nothing.

**Verification triad: apply before writing, re-check in `/nase:kb-review`.** Adapt the three questions from [kangarooking/cangjie-skill's RIA-TV++ triple verification](https://github.com/kangarooking/cangjie-skill/blob/55e4b7059c423534f94cfbdeb0a4ee34f3ba6182/README.en.md) to nase's existing confidence model: V2 and V3 are admission gates; V1 sets confidence.
- **V1 Corroboration:** Two independent sources, or one authoritative primary source plus your own verification (a diff, a repro, or a run), supports the default high confidence. A single sourced claim gets `**Confidence:** medium`; an unverified hypothesis gets `**Confidence:** low` or is dropped. Never state weak evidence as fact.
- **V2 Predictive power:** The entry lets you answer a question you could not answer before. If it only restates what is obvious once named, do not write it.
- **V3 Non-obviousness:** The entry is not a common-sense platitude. If a competent engineer would already do this without the note, do not write it.

**State the boundary for actionable guidance.** Say when the guidance does *not* apply and name any blind spot in the source, not only when to apply it. A trigger without a boundary is incomplete; `/nase:kb-review` flags it. This adapts the same source's RIA++ **B (Boundary)** field: the counter-example is often the load-bearing half.

**Entry schema - the seven fields a durable entry carries.** Recovery-cost admission (useful: it will be needed again; costly to re-derive: losing it costs real rediscovery; not in the codebase: reading code or running a generator cannot produce it) decides *whether* an entry exists; these fields decide how it is written. A field the entry cannot fill is the admission gate saying no.

- **Non-obvious** - one line on why code cannot re-derive this. If it cannot be written, the entry is descriptive and does not go in.
- **Trigger** - the situation that needs this entry, so retrieval hits by scenario rather than by title keyword.
- **Evidence** - at least one resolvable link (PR, doc, thread, file). A claim without evidence is a hypothesis, and hypotheses do not enter the active KB.
- **Confidence + tier** - the Verification triad, plus a source tier: GitHub (code/PR) above Confluence (a written decision) above Slack (a discussion). A Slack-only claim caps at `**Confidence:** medium` no matter how confident the writer is, and V2/V3 still gate admission.
- **Decay** - `stable` (judged by the staleness tiers) or `volatile` (people and process facts, judged by interaction recency per `kb-staleness.md -> Decay`). Ownership entries are always volatile.
- **Provenance** - source, date, and link. Mandatory for anything not derived from repo `HEAD`; an externally sourced entry without provenance is malformed.
- **Links** - `> See also:` cross-references, per `kb-write-routing.md -> Reciprocal cross-link`.

Failed attempts are entries too: "tried X, failed because Y" enters the same files under the same bar as a success pattern, because the negative result is the part code cannot re-derive.

**Where a dated entry goes.** File a durable dated event as a `### YYYY-MM-DD - title` entry under the file's topical `##` section, or under a `## Dated Findings` section when none fits. Never append it below a `##` whose title is itself one dated event. `kb-search` treats a `##` section as everything up to the next `##`, so a match in that title's own text returns the whole run of later entries as one result and hides each of them. One file reached 44 entries under a single incident title this way.

**Page shapes** - use as section types within KB files:
- **Entity** - a stable named thing (a library, subsystem, third-party service)
- **Decision** - "why we chose X" - include rejected alternatives and their cost
- **Flow** - a multi-step process spanning files
- **Gotcha** - a specific surprise, constraint, or invariant to preserve

See `workspace/kb/general/workflow.md → KB Writing Conventions (2026-05-13)` and `memory/feedback_kb-writing-conventions.md` for the full rationale.

---

## Project KB Structure

Use this structure for `workspace/kb/projects/{domain}.md`:

```markdown
# Knowledge Base — {RepoName} (Project-Specific)

## Overview
<!-- Last updated: {YYYY-MM-DD} -->
- Repo path: `{full path}`
- Purpose: {one-line description}
- Stack: {languages, frameworks, runtimes, build tools}
- Target branch: `{main branch}`

## Architecture Map

### Entrypoints
| Type | Entrypoint | Runtime / Host | Notes |
|------|------------|----------------|-------|
| {HTTP/worker/CLI/job/function/UI} | `{file or command}` | {runtime} | {auth, schedule, queue, port, or caller} |

### Runtime Topology
{Short current-state topology: process boundaries, deployment units, dependency direction, and primary request/event paths.}

### Data Ownership
| Data / Resource | Owner in this repo | Source of truth | Consumers |
|-----------------|--------------------|-----------------|-----------|
| {table/topic/package/config} | `{module}` | {DB/EventHub/blob/package registry/etc.} | {repos/services/jobs} |

### Async / Background Work
| Trigger | Handler | State touched | Failure / retry behavior |
|---------|---------|---------------|--------------------------|
| {timer/queue/event/schedule} | `{file:line}` | {tables/topics/files} | {retry/DLQ/idempotency} |

### Observability / Debug Hooks
| Signal | Where to look | Notes |
|--------|---------------|-------|
| {log/metric/event/dashboard/query} | `{path or dashboard}` | {dimensions, alert names, common filters} |

## Data Flow / Architecture
{High-level description: modules/layers, dependency graph, API boundaries, data flow}

### Module/Project Graph
{How internal projects/packages reference each other}

### API Surface

The two tables below feed cross-repo contract validation - every inbound endpoint and every outbound call site goes in one row each.

#### Inbound Endpoints
<!-- Used by cross-repo contract validation (.claude/docs/cross-repo-validation.md §6c) -->
| Method/Type | Route / Topic / Queue | Auth | Caller(s) | Notes |
|-------------|----------------------|------|-----------|-------|
| {GET/POST/gRPC/EventHub/Queue} | `{/api/v1/foo}` or `{topic-name}` | {JWT/MSI/Anonymous/SAS} | {known callers, "—" if unknown} | {idempotency, rate-limit, breaking-change history} |

#### Outbound Calls
<!-- Used by cross-repo contract validation (.claude/docs/cross-repo-validation.md §6c). One row per distinct call site. -->
| Target Repo | Method/Type | Route / Topic | Auth | Source File:Line | Retry/Timeout |
|-------------|-------------|--------------|------|------------------|---------------|
| `{repo-name}` | {GET/POST/Queue} | `{/api/v1/bar}` | {JWT/MSI} | `{src/path/Client.cs:42}` | {N retries, Tms timeout} |

### Contract Index
| Relationship | Kind | Source | Target / Consumer | Validation |
|--------------|------|--------|-------------------|------------|
| {API/event/package/pipeline/shared-infra} | {HTTP/gRPC/EventHub/NuGet/npm/template/base image/generated client} | `{file or pipeline}` | {repo/service/team} | {contract test, version bump, cross-repo onboard, manual check} |

### Data Layer

#### Storage Inventory
| Store | Tech | Tables / Containers / Keys | Partition / Index | Migration Tool |
|-------|------|---------------------------|------------------|----------------|
| {primary db} | {SQL/Cosmos/Postgres/warehouse} | {comma-separated names, link to schema file} | {partition key, key indexes} | {Flyway/EF/schemachange} |

#### Schema Hot Spots
{Tables touched by 3+ services, recent migrations (last 90d), columns with non-obvious semantics - same convention used in `workspace/kb/ops/oncall-alert-patterns.md → readDB-dbCount` entry}

#### Caching & Sync
{Redis/in-mem cache layers, cache-aside vs write-through, invalidation triggers, eventual-consistency windows}

### Design Patterns
{Prominent patterns - only if clearly used}

### Config Schema
| Key | Type | Default | Where consumed | Secret? |
|-----|------|---------|----------------|---------|
| `{Setting:Path}` | {bool/int/string} | {value or "—"} | `{Service.cs:120}` | {yes/no} |

Group secrets at the top. For feature flags, link to the flag-management UI (LaunchDarkly, ConfigCat) or config file.

## Ownership Map
<!-- Updated by /nase:onboard - based on git log analysis (last 6 months) -->
| Area / Module | Primary Owner | Secondary Owner | Notes |
|---------------|--------------|-----------------|-------|
| `{dir/module}` | {name} (@{github_handle}) | {name or —} | {active/dormant/onboarding} |

### Coverage Gaps
- {directories with no clear owner or no recent commits}

### Discrepancies
- {git ownership vs declared focus conflicts}

## Key Files
- `{path}` — {purpose}

## Build & Run Commands
```{shell}
# {command}
```

## Code Standards
### Linting & Formatting
{Active linters/formatters, config files, key non-default rules}

### Code Analysis & Quality Gates
{SonarQube, codecov thresholds, TreatWarningsAsErrors, Nullable, etc.}

### Git Hooks & Pre-commit
{Husky, pre-commit-config, lefthook}

### Naming Conventions
{File naming, test naming patterns, PascalCase vs camelCase}

### Dependency Management
{Central package management, lockfile strategy, renovate/dependabot}

## Critical Constraints
1. {constraint}

## Brittle Boundaries
<!-- Top-3 high-risk integration / contract / data boundaries an AI agent should know about BEFORE touching code. Refreshed by /nase:onboard -> Single repo. Rationale: change-absorption capacity comes from explicit contracts at brittle boundaries (CATS framework - see workspace/kb/general/llm.md → AI Code Quality & Velocity). -->
| Boundary | Why brittle | Last incident / drift | Touch protocol |
|----------|------------|----------------------|----------------|
| `{path or interface}` | {auth shape change risk / cross-repo contract / schema lock-in / etc} | {date + ref} | {what to verify before editing - e.g. "run contract tests against platform-monitoring", "check the BI layer's partition before COALESCE", "validate Avro schema vs LogExport target"} |

## Change Playbook
| Change type | Inspect first | Minimum verification | Cross-repo checks | Release concerns |
|-------------|---------------|----------------------|-------------------|------------------|
| {API route/auth} | `{controller/client/spec}` | {focused tests + contract check} | {consumer KB / generated clients} | {versioning, rollout, docs} |
| {schema/data model} | `{migration/model/job}` | {migration + read/write tests} | {downstream jobs/dashboards} | {backfill, partition, retention} |
| {pipeline/deploy} | `{yaml/terraform/helm}` | {pipeline dry-run/lint} | {template/base image consumers} | {rings, approvals, freeze} |

## Deployment
### Container & Orchestration
{Dockerfile, Helm charts, K8s manifests, docker-compose}

### Environments & Rollout
{Dev/staging/prod, ring-based/blue-green/canary rollout, regions}

### Cloud Resources
{Terraform, ARM, Bicep - provisioned infra}

### Local Dev Setup
{How developers run the project locally}

## CI/CD Pipelines
- **{pipeline name}** (`{file path}`)
  - Trigger: {push/PR/tag to which branches}
  - Stages → Jobs: {stage A → [jobs], stage B → [jobs]}
  - Deploy targets: {env names → regions; link to deployment matrix table below}
  - Service connections: {ARM connections, GitHub PATs, ACR connections referenced}
  - Required secrets / variable groups: {variable group names; flag rotation owners if known}
  - External template refs: {`extends: template@resource` with pinned version + repo}
  - Approval gates: {which environments require approver groups; list groups}
  - Release strategy: {ring-based / blue-green / canary / direct + cadence}
  - Median run time: {minutes; capture from last 10 builds when available}

### Pipeline → Environment Matrix
<!-- One row per (pipeline, environment) pair so cross-repo validation can answer "what pipeline ships RTM to NE prod?" -->
| Pipeline | Environment | Region(s) | Cluster / RG / Function App | Approvers | Notes |
|----------|-------------|-----------|----------------------------|-----------|-------|
| {name} | {alpha/staging/prod} | {ne, eus, jp} | `{RG or cluster name}` | {group} | {gates, freeze windows} |

## PR Gates
<!-- Refreshed by /nase:onboard -> Single repo. Captures every check a PR must clear so commit/fsd/prep-merge sessions don't push work that CI rejects. -->

### Branch-protection required checks
<!-- Authoritative blocker list - derived from `required_status_checks.contexts[]` and `required_status_checks.checks[].context`. These exact context names block merge. -->
| Protected branch | Required check (context name) | Source workflow / system |
|------------------|------------------------------|--------------------------|
| `{develop}` | `{exact context string}` | `{.github/workflows/foo.yml or external system}` |

### Pull-request workflows
<!-- Every `.github/workflows/*` with `on: pull_request`. "Required?" = `yes` if name matches a branch-protection context; `advisory` if `continue-on-error: true`; `visible` otherwise. -->
| Gate | Workflow file | Trigger | What it checks | Fail mode | Fix recipe | Skip mechanism | Required? |
|------|---------------|---------|----------------|-----------|------------|----------------|-----------|
| {Commit Lint} | `.github/workflows/commitlint.yml` | PR → `{develop}` | {conventional-commit format; blocks `fixup!` commits} | {`Lint commits` step exits non-zero on non-conventional subject} | {use `<type>(<scope>): <subject>`; run `/nase:improve-commit-message`} | {none} | {visible} |
| {PR Description Check} | `.github/workflows/pr-description-check.yml` | PR → `{develop}` | {`## What` ≥ 20 chars, `## Testing` ≥ 15 chars, no lazy-only content} | {`::error::"What" is too short`, etc.} | {fill PR template `## What` + `## Testing` sections} | {`skip-description-check` label; exempt `renovate[bot]` / `dependabot[bot]`} | {visible} |
| {PR Size Check} | `.github/workflows/pr-size-check.yml` | PR → `{develop}` | {production lines changed; large >400, xl >800; xl requires `## How to Review`} | {`PR has N production lines but "How to Review" is empty`} | {fill `## How to Review` for large PRs; split into smaller PRs} | {`skip-size-check` label} | {visible} |

### Third-party action pins
<!-- Pinned refs for debugging version-drift incidents. -->
- `{action@version}` — used by `{workflow file}` for `{purpose}`

### Companion config files
<!-- Sidecar config the gates read. Paths only - do not inline. -->
- `{path/to/.commitlintrc.json}` — commitlint rules
- `{.github/labels.json}` — super-labeler rules
- `{.github/linters/}` — super-linter rule overrides

## Azure Pipelines
<!-- definitionId: ADO UI → Pipelines → select pipeline → URL parameter ?definitionId=NNNN -->
<!-- Add ADO org/project metadata only after both values are verified. -->

| Pipeline | File | Trigger | Stages |
|----------|------|---------|--------|
| {name} | `{yaml_relative_path}` | {trigger summary} | {stage names} |

Add a `definitionId` column only for verified values.

### Pipeline Parameters
#### {name} (`{yaml_path}`)
| Param | Type | Default | Options | Description |
|-------|------|---------|---------|-------------|
| {param.name} | {param.type} | {param.default or —} | {param.values or —} | {param.displayName} |

## Related Repos
<!-- Outbound integration claims; cross-validated against target repo's `## API Surface → Inbound Endpoints` -->
- **{repo name}** — {relationship + specific integration point + link to source file or pipeline}
```

Cross-validation and hygiene results are run receipts, not durable knowledge.
Keep them in the command output or its report artifact. Persist only a verified
contract, ownership, or content delta discovered by the check.
