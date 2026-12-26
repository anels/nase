#!/usr/bin/env bash
set -euo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT"

failures=0
source "$ROOT/tests/lib/assert.sh"

assert_file() {
  local name="$1"
  local file="$2"
  if [[ -f "$file" ]]; then
    pass "$name"
  else
    fail "$name"
  fi
}

assert_not_contains() {
  local name="$1"
  local file="$2"
  local pattern="$3"
  if grep -Fq -- "$pattern" "$file"; then
    fail "$name"
  else
    pass "$name"
  fi
}

assert_agent_contract() {
  local agent="$1"
  local path=".claude/agents/${agent}.md"

  assert_file "${agent} exists" "$path"
  if [[ -f "$path" ]]; then
    assert_contains "${agent} has matching name" "$path" "name: ${agent}"
    if [[ "$(grep '^tools:' "$path" | tr -d '\r')" == "tools: Read, Grep, Glob" ]]; then
      pass "${agent} has exactly the read-only tools"
    else
      fail "${agent} has exactly the read-only tools"
    fi
    assert_contains "${agent} uses plan permissions" "$path" "permissionMode: plan"
    assert_contains "${agent} runs in background" "$path" "background: true"
    assert_contains "${agent} references output contract" "$path" ".claude/docs/subagent-output-contract.md"
    assert_contains "${agent} returns Verdict" "$path" "Verdict:"
    assert_contains "${agent} returns Facts" "$path" "Facts:"
    assert_contains "${agent} returns Risks" "$path" "Risks:"
    assert_contains "${agent} returns Recommended action" "$path" "Recommended action:"
    assert_contains "${agent} returns Files checked" "$path" "Files checked:"
    assert_contains "${agent} returns Blocked" "$path" "Blocked:"
  fi
}

assert_file "subagent output contract doc exists" ".claude/docs/subagent-output-contract.md"

for agent in \
  nase-context-kb-researcher \
  nase-repo-state-scanner \
  nase-workspace-state-scanner \
  nase-pr-metadata-reader \
  nase-reviewer-owner-scanner
do
  assert_agent_contract "$agent"
done

assert_contains "KB researcher includes lessons source" ".claude/agents/nase-context-kb-researcher.md" "workspace/tasks/lessons.md"
assert_contains "contract defines fan-out slices" ".claude/docs/subagent-output-contract.md" "## Fan-out slices"
assert_contains "contract briefs slices for facts only" ".claude/docs/subagent-output-contract.md" "facts only"
assert_contains "onboard points to fan-out slice rules" ".claude/commands/nase/onboard.md" "Fan-out slices"
assert_contains "kb-review deep scan points to fan-out slice rules" ".claude/docs/kb-review-deep-scan.md" "Fan-out slices"

assert_contains "design uses KB researcher" ".claude/commands/nase/design.md" "nase-context-kb-researcher"
assert_contains "design uses repo scanner" ".claude/commands/nase/design.md" "nase-repo-state-scanner"
assert_contains "design uses workspace scanner" ".claude/commands/nase/design.md" "nase-workspace-state-scanner"
assert_contains "design main thread owns writes" ".claude/commands/nase/design.md" "main thread owns design synthesis and workspace writes"

assert_contains "request-review uses PR metadata reader" ".claude/commands/nase/request-review.md" "nase-pr-metadata-reader"
assert_contains "request-review uses owner scanner" ".claude/commands/nase/request-review.md" "nase-reviewer-owner-scanner"
assert_contains "request-review main thread owns Slack" ".claude/commands/nase/request-review.md" "main thread owns Slack lookup, recipient confirmation, and draft staging"

assert_contains "today uses workspace scanner" ".claude/commands/nase/today.md" "nase-workspace-state-scanner"
assert_contains "today reads open delivery PRs in the main thread" ".claude/commands/nase/today.md" "gh pr view"
assert_contains "today keeps MCP in main thread" ".claude/commands/nase/today.md" "Slack/Jira MCP queries stay in the main thread"

assert_contains "recap uses workspace scanner" ".claude/commands/nase/recap.md" "nase-workspace-state-scanner"
assert_contains "recap main thread owns writes" ".claude/commands/nase/recap.md" "main thread owns recap synthesis and file writes"

assert_contains "kb-review uses KB researcher" ".claude/commands/nase/kb-review.md" "nase-context-kb-researcher"
assert_contains "kb-review main thread owns KB edits" ".claude/commands/nase/kb-review.md" "main thread owns KB edits and report writes"
assert_contains "kb-review scans the complete ignored workspace without showing values" ".claude/commands/nase/kb-review.md" "check-local-sensitive-artifacts.sh --workspace"
assert_contains "kb-review audits authoritative state sources" ".claude/commands/nase/kb-review.md" "Status Vocabulary"
assert_contains "kb-review verifies documented commands in fixtures" ".claude/commands/nase/kb-review.md" "fixture or dry-run"
assert_contains "kb-review requires replayable non-mutation proof" ".claude/commands/nase/kb-review.md" "machine-readable before and after SHA-256 manifests"
assert_contains "kb-review tests collision-safe backup writers" ".claude/commands/nase/kb-review.md" "archive names must be collision-safe"
assert_contains "kb-review executes exact code proposals" ".claude/commands/nase/kb-review.md" "not repair-ready until that test executes successfully"
assert_contains "kb-review reruns full preflight for exact proposals" ".claude/commands/nase/kb-review.md" "every deterministic preflight command"
assert_contains "kb-review keeps a green rerun from closing open findings" ".claude/commands/nase/kb-review.md" "green re-run does not close a finding that is still open"
assert_contains "kb-review separates local repairs from destructive and external actions" ".claude/commands/nase/kb-review.md" "MUST NOT ride along in the local batch"
assert_contains "kb-review names writes outside the workspace" ".claude/commands/nase/kb-review.md" 'any write outside `workspace/`'
assert_contains "kb-review discloses every automatic deletion by path" ".claude/commands/nase/kb-review.md" "Every deleted path MUST be listed individually"
assert_contains "kb-review reports the backup it relied on" ".claude/commands/nase/kb-review.md" "backup_relied_on"
assert_contains "kb-review downgrades a deletion whose backup predates the target" ".claude/commands/nase/kb-review.md" "older than a deletion target's mtime does not cover that target"
assert_contains "kb-review references the lifecycle layers doc" ".claude/commands/nase/kb-review.md" ".claude/docs/kb-lifecycle-layers.md"
assert_contains "lifecycle layers refuse to guess a status" ".claude/docs/kb-lifecycle-layers.md" "MUST NOT pick a status when verification fails"
assert_contains "lifecycle layers state a MUST NOT be written rule" ".claude/docs/kb-lifecycle-layers.md" "MUST NOT be written"
assert_contains "lifecycle layers keep the unknown valid-time fallback" ".claude/docs/kb-lifecycle-layers.md" "true since unknown"
assert_contains "distillation preserves lookup terms" ".claude/docs/kb-lifecycle-layers.md" "exact identifiers"
assert_contains "promotion checks the destination before retiring the source" ".claude/docs/kb-lifecycle-layers.md" "answer the original question"
assert_contains "corrections check dependent claims" ".claude/docs/kb-write-routing.md" "Fix claims that depend on the old premise"
assert_contains "reverse lookup searches by file name" ".claude/docs/kb-write-routing.md" "'mentions:{target file name}'"
assert_contains "reverse lookup runs one search per term" ".claude/docs/kb-write-routing.md" "kb-search.sh '<term>'\` once per term"
assert_contains "current-state dependents are rewritten in place" ".claude/docs/kb-write-routing.md" "claim in place. Give a historical one"
assert_contains "dependent markers use the owned syntax" ".claude/docs/kb-write-routing.md" 'kb-lifecycle-layers.md → Two times, always'
assert_not_contains "dependent markers avoid the form the hygiene scan flags" ".claude/docs/kb-write-routing.md" '**Superseded by:**'
assert_contains "dependents are never changed without approval" ".claude/docs/kb-write-routing.md" "never changed without the user's approval"
assert_contains "learn asks which dependents to change" ".claude/commands/nase/learn.md" "the user approves which ones change"
assert_contains "kb-update asks which dependents to change" ".claude/commands/nase/kb-update.md" "which dependents of a correction change"
assert_contains "effort lifecycle points to stable kb-review section" ".claude/docs/effort-lifecycle.md" 'Deep review -> Authoritative state'
assert_contains "kb relationship graph points to stable kb-review section" ".claude/docs/kb-relationship-graph.md" 'Deep review -> Content and relationships'
assert_contains "kb staleness points to stable kb-review section" ".claude/docs/kb-staleness.md" 'Deep review -> Content and relationships'
assert_contains "kb write routing points to stable kb-review section" ".claude/docs/kb-write-routing.md" 'Deep review -> Content and relationships'
assert_contains "lesson promotion points to stable kb-review section" ".claude/docs/lessons-format.md" 'Deep review -> Content and relationships'
assert_not_contains "effort lifecycle has no removed kb-review step" ".claude/docs/effort-lifecycle.md" '/nase:kb-review` Step'
assert_not_contains "kb relationship graph has no removed kb-review step" ".claude/docs/kb-relationship-graph.md" '/nase:kb-review` Step'
assert_not_contains "kb staleness has no removed kb-review steps" ".claude/docs/kb-staleness.md" '/nase:kb-review` (Steps'
assert_not_contains "kb write routing has no removed kb-review step" ".claude/docs/kb-write-routing.md" '/nase:kb-review` Step'
assert_not_contains "lesson format has no removed kb-review step" ".claude/docs/lessons-format.md" '/nase:kb-review` Step'

assert_contains "fsd searches KB mentions for touched paths" ".claude/commands/nase/fsd.md" "mentions:<path>"
assert_contains "discuss-pr searches KB mentions for core changed files" ".claude/commands/nase/discuss-pr.md" "mentions:<path>"
assert_contains "address-comments searches KB mentions for review-thread files" ".claude/commands/nase/address-comments.md" "mentions:<path>"

if [[ "$failures" -eq 0 ]]; then
  printf '\nlocal parallel subagent tests passed.\n'
  exit 0
fi

printf '\n%d local parallel subagent assertion(s) failed.\n' "$failures" >&2
exit "$failures"
