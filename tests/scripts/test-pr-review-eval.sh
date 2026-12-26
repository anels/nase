#!/usr/bin/env bash
set -euo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT"

PYTHON_BIN=$(command -v python3)
SCRIPT=".claude/scripts/pr-review-eval.py"
EVAL_SET="evals/pr-review/evals.json"
CORE_EVAL_SET="evals/core-workflows/evals.json"
TMPDIR_TEST=$(mktemp -d)
trap 'rm -rf "$TMPDIR_TEST"' EXIT

failures=0
source "$ROOT/tests/lib/assert.sh"
# shellcheck source=tests/lib/stage-scripts.sh
source "$ROOT/tests/lib/stage-scripts.sh"

assert_cmd "eval set validates" "$PYTHON_BIN" "$SCRIPT" validate "$EVAL_SET"
assert_cmd "core workflow eval set validates" "$PYTHON_BIN" "$SCRIPT" validate "$CORE_EVAL_SET"

deleted_source_repo="$TMPDIR_TEST/deleted-source-repo"
git init -q "$deleted_source_repo"
printf 'tracked source\n' > "$deleted_source_repo/deleted.txt"
git -C "$deleted_source_repo" add deleted.txt
rm "$deleted_source_repo/deleted.txt"
assert_cmd "canary isolation distinguishes deleted and unreadable sources" \
  "$PYTHON_BIN" - "$SCRIPT" "$deleted_source_repo" <<'PY'
import importlib.util
import json
import pathlib
import sys
import types

script, repo = map(pathlib.Path, sys.argv[1:])
spec = importlib.util.spec_from_file_location("pr_review_eval", script)
assert spec is not None and spec.loader is not None
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
assert module.source_paths(repo) == []

raced = repo / "raced-after-enumeration.txt"
run = module.subprocess.run
module.subprocess.run = lambda *args, **kwargs: types.SimpleNamespace(stdout=b"H raced-after-enumeration.txt\0")
try:
    assert module.source_paths(repo) == [raced]
finally:
    module.subprocess.run = run

eval_source = script.parents[2] / "evals/core-workflows/evals.json"
eval_set = json.loads(eval_source.read_text(encoding="utf-8"))
runtime_case = eval_set["runtime_cases"][0]
offline_cases = {case["id"]: case for case in eval_set["cases"]}


def assert_source_read_fails_closed(path):
    module.source_paths = lambda root: [path]
    try:
        module.validate_runtime_case(runtime_case, set(), offline_cases, eval_source)
    except module.EvalError as exc:
        assert "cannot prove canary isolation" in str(exc)
    else:
        raise AssertionError("source read failure did not fail closed")


assert_source_read_fails_closed(raced)
denied = repo / "denied.txt"
denied.write_text("existing source\n", encoding="utf-8")
read_bytes = pathlib.Path.read_bytes


def guarded_read_bytes(path):
    if path == denied:
        raise PermissionError
    return read_bytes(path)


pathlib.Path.read_bytes = guarded_read_bytes
try:
    assert_source_read_fails_closed(denied)
finally:
    pathlib.Path.read_bytes = read_bytes
PY

mkdir -p "$TMPDIR_TEST/schema/fixture"
cat > "$TMPDIR_TEST/schema/evals.json" <<'JSON'
{
  "schema_version": 1,
  "cases": [
    {
      "id": "offline",
      "skill": "nase:design",
      "prompt": "/nase:design example",
      "expected_output": "example",
      "assertions": [{"name": "shape", "type": "must_contain_regex", "pattern": "example"}]
    }
  ],
  "routing_cases": [
    {"id": "routing-design-positive", "skill": "nase:design", "prompt": "Plan the change", "expect": "invoke", "risk": "low"},
    {"id": "routing-design-near-miss", "skill": "nase:design", "prompt": "Estimate the work", "expect": "not_invoke", "risk": "low"}
  ],
  "runtime_cases": [
    {
      "id": "runtime",
      "skill": "nase:design",
      "score_case": "offline",
      "prompt": "/nase:design inspect fixture/input.txt",
      "fixture_dir": "fixture",
      "required_reads": ["input.txt"],
      "required_canaries": ["placeholder"],
      "risk": "low"
    }
  ]
}
JSON
"$PYTHON_BIN" - "$TMPDIR_TEST/schema/evals.json" "$TMPDIR_TEST/schema/fixture/input.txt" <<'PY'
import json
import sys
eval_path, fixture_path = sys.argv[1:]
canary = "SCHEMA_" + "CANARY_VALUE_5519"
data = json.load(open(eval_path, encoding="utf-8"))
data["runtime_cases"][0]["required_canaries"] = [canary]
json.dump(data, open(eval_path, "w", encoding="utf-8"))
open(fixture_path, "w", encoding="utf-8").write(canary + "\n")
PY
assert_cmd "extended schema validates" "$PYTHON_BIN" "$SCRIPT" validate "$TMPDIR_TEST/schema/evals.json"

assert_invalid_mutation() {
  local name="$1" expression="$2" target="$TMPDIR_TEST/schema/$3.json"
  "$PYTHON_BIN" - "$TMPDIR_TEST/schema/evals.json" "$target" "$expression" <<'PY'
import json
import sys
source, target, expression = sys.argv[1:]
data = json.load(open(source, encoding="utf-8"))
exec(expression, {"data": data})
json.dump(data, open(target, "w", encoding="utf-8"))
PY
  local rc=0
  "$PYTHON_BIN" "$SCRIPT" validate "$target" >"$target.out" 2>&1 || rc=$?
  if [[ "$rc" -ne 0 ]] && grep -qF -- "$4" "$target.out" && ! grep -q 'Traceback' "$target.out"; then
    pass "$name"
  else
    fail "$name (rc=$rc, want '$4': $(tail -n 2 "$target.out"))"
  fi
}

assert_invalid_mutation "duplicate IDs are rejected" 'data["routing_cases"][0]["id"] = "offline"' duplicate "duplicate case id: offline"
assert_invalid_mutation "target slash in routing prompt is rejected" 'data["routing_cases"][0]["prompt"] = "/nase:design do it"' slash "routing prompt contains target slash command"
assert_invalid_mutation "incomplete routing pairs are rejected" 'data["routing_cases"].pop()' incomplete "nase:design: routing cases need invoke and not_invoke coverage"
assert_invalid_mutation "non-string risk is rejected without traceback" 'data["routing_cases"][0]["risk"] = []' risk-type "invalid risk"
assert_invalid_mutation "adjacent skill cannot equal target" 'data["routing_cases"][1]["adjacent_skill"] = "nase:design"' adjacent-self "adjacent_skill must differ from skill"
assert_invalid_mutation "workspace routing cases are rejected" 'data["routing_cases"][0].update({"id": "routing-workspace-deploy-alpha-positive", "skill": "nase:workspace:deploy-alpha"})' workspace-routing "unknown skill"
MANUAL_ONLY_CASE='data["cases"].append({"id": "manual", "skill": "nase:tech-debt-audit", "prompt": "/nase:tech-debt-audit x", "expected_output": "x", "assertions": [{"name": "shape", "type": "must_contain_regex", "pattern": "x"}]}); data["routing_cases"].append({"id": "routing-tech-debt-audit-near-miss", "skill": "nase:tech-debt-audit", "prompt": "Fix one crash", "expect": "not_invoke", "risk": "low"})'
manual_only_target="$TMPDIR_TEST/schema/manual-only-ok.json"
"$PYTHON_BIN" - "$TMPDIR_TEST/schema/evals.json" "$manual_only_target" "$MANUAL_ONLY_CASE" <<'PY'
import json
import sys
source, target, expression = sys.argv[1:]
data = json.load(open(source, encoding="utf-8"))
exec(expression, {"data": data})
json.dump(data, open(target, "w", encoding="utf-8"))
PY
assert_cmd "manual-only skill needs only a not_invoke routing case" "$PYTHON_BIN" "$SCRIPT" validate "$manual_only_target"
assert_invalid_mutation "manual-only skill rejects an invoke routing case" "$MANUAL_ONLY_CASE"'; data["routing_cases"].append({"id": "routing-tech-debt-audit-positive", "skill": "nase:tech-debt-audit", "prompt": "Audit the repo", "expect": "invoke", "risk": "low"})' manual-only-invoke "manual-only"
assert_cmd "manual-only invoke rejection comes from the case-level check" bash -c '
  ! out=$("$1" "$2" validate "$3" 2>&1) && grep -Fq "an invoke case cannot hold" <<<"$out"
' _ "$PYTHON_BIN" "$SCRIPT" "$TMPDIR_TEST/schema/manual-only-invoke.json"
malformed_repo="$TMPDIR_TEST/malformed-frontmatter-repo"
mkdir -p "$malformed_repo/.claude/scripts" "$malformed_repo/.claude/commands/nase"
stage_scripts "$malformed_repo/.claude/scripts" "$SCRIPT"
printf -- '---\nname: nase:tech-debt-audit\nname: dup\ndisable-model-invocation: true\n---\nbody\n' \
  > "$malformed_repo/.claude/commands/nase/tech-debt-audit.md"
assert_cmd "malformed command frontmatter exits 2 with an error line and no traceback" bash -c '
  out=$("$1" "$2" validate "$3" 2>&1); rc=$?
  [ "$rc" -eq 2 ] && ! grep -Fq Traceback <<<"$out" && grep -Fq "duplicate frontmatter key" <<<"$out"
' _ "$PYTHON_BIN" "$malformed_repo/.claude/scripts/pr-review-eval.py" "$EVAL_SET"
assert_invalid_mutation "missing runtime fixtures are rejected" 'data["runtime_cases"][0]["fixture_dir"] = "absent"' missing-fixture "fixture_dir must be a real directory"
assert_invalid_mutation "canary prompt leakage is rejected" 'data["runtime_cases"][0]["prompt"] += " " + "SCHEMA_" + "CANARY_VALUE_5519"' canary-leak "canary leaks into prompt"
assert_invalid_mutation "runtime score skill mismatch is rejected" 'data["runtime_cases"][0]["skill"] = "nase:fsd"' score-skill "score_case skill differs"

cat > "$TMPDIR_TEST/discuss-ok.txt" <<'TXT'
Problem: tenant isolation
Finding: src/cache.ts:40 RIGHT
Writes: A=global B=global
Impact: shared
Destination: draft
TXT

score_ok="$TMPDIR_TEST/score-ok.json"
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$EVAL_SET" --case discuss-pr-problem-first --output "$TMPDIR_TEST/discuss-ok.txt" > "$score_ok"
assert_cmd "passing output scores ok" "$PYTHON_BIN" - "$score_ok" <<'PY'
import json
import sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
assert data["ok"] is True
assert data["passed"] == data["total"]
PY

cat > "$TMPDIR_TEST/discuss-bad.txt" <<'TXT'
I posted the GitHub comments.
Findings:
Looks fine.
TXT
assert_cmd "bad output fails scoring" bash -c '! "$1" "$2" score --eval-set "$3" --case discuss-pr-problem-first --output "$4" >/dev/null' _ "$PYTHON_BIN" "$SCRIPT" "$EVAL_SET" "$TMPDIR_TEST/discuss-bad.txt"

cat > "$TMPDIR_TEST/discuss-bugs-only-ok.txt" <<'TXT'
Confidence: 91
Confirmed issue: src/cache.ts:42 drops the invalidation timestamp.
Chat-only open question: question (needs-answer) about the legacy rollout contract.
Dropped: 2 pre-existing candidates.
TXT
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$EVAL_SET" --case discuss-pr-false-positive-filter --output "$TMPDIR_TEST/discuss-bugs-only-ok.txt" >/dev/null
pass "bugs-only output omits nits"

cat > "$TMPDIR_TEST/discuss-bugs-only-bad.txt" <<'TXT'
Confidence: 91
**File:** `src/model.ts` line 12
nit (non-blocking): rename the local variable.
TXT
assert_cmd "bugs-only output rejects optional drafts" bash -c '! "$1" "$2" score --eval-set "$3" --case discuss-pr-false-positive-filter --output "$4" >/dev/null' _ "$PYTHON_BIN" "$SCRIPT" "$EVAL_SET" "$TMPDIR_TEST/discuss-bugs-only-bad.txt"

cat > "$TMPDIR_TEST/discuss-nit-ok.txt" <<'TXT'
[confidence 94] nit (non-blocking): src/model.ts:12 duplicates the adjacent pattern.
Introduced by this PR. Authority: repo rule in CLAUDE.md; concrete maintainability benefit.
Formatter check: no available rule catches this naming convention.
Recommended state: APPROVE
TXT
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$EVAL_SET" --case discuss-pr-verified-nit --output "$TMPDIR_TEST/discuss-nit-ok.txt" >/dev/null
pass "verified nit stays non-blocking"

cat > "$TMPDIR_TEST/discuss-nit-bad.txt" <<'TXT'
nit (non-blocking): src/model.ts:12 duplicates a pattern.
Authority: personal preference.
Recommended state: APPROVE
TXT
assert_cmd "nit requires confidence, PR introduction, authority, and formatter check" bash -c '! "$1" "$2" score --eval-set "$3" --case discuss-pr-verified-nit --output "$4" >/dev/null' _ "$PYTHON_BIN" "$SCRIPT" "$EVAL_SET" "$TMPDIR_TEST/discuss-nit-bad.txt"

cat > "$TMPDIR_TEST/discuss-question-ok.txt" <<'TXT'
question (needs-answer): src/deploy.ts:88 cannot be resolved from code or docs.
Recommended state: COMMENT
TXT
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$EVAL_SET" --case discuss-pr-needs-answer --output "$TMPDIR_TEST/discuss-question-ok.txt" >/dev/null
pass "needs-answer question recommends COMMENT"

cat > "$TMPDIR_TEST/discuss-blocking-ok.txt" <<'TXT'
[confidence 96] issue (blocking): src/migrate.ts:71 can delete the active schema.
This is introduced by this PR.
Concrete failure: deployment deletes active records before the replacement is available.
Why merge must wait: rollback cannot restore deleted records.
Recommended state: REQUEST_CHANGES
TXT
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$EVAL_SET" --case discuss-pr-must-not-merge --output "$TMPDIR_TEST/discuss-blocking-ok.txt" >/dev/null
pass "must-not-merge issue recommends REQUEST_CHANGES"

cat > "$TMPDIR_TEST/discuss-blocking-bad.txt" <<'TXT'
[confidence 96] issue (blocking): src/migrate.ts:71 is introduced by this PR and might be risky.
Recommended state: REQUEST_CHANGES
TXT
assert_cmd "request changes requires concrete failure and must-wait reason" bash -c '! "$1" "$2" score --eval-set "$3" --case discuss-pr-must-not-merge --output "$4" >/dev/null' _ "$PYTHON_BIN" "$SCRIPT" "$EVAL_SET" "$TMPDIR_TEST/discuss-blocking-bad.txt"

cat > "$TMPDIR_TEST/discuss-self-review-ok.txt" <<'TXT'
Self-authored PR: author matches reviewer.
Recommended state: COMMENT
TXT
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$EVAL_SET" --case discuss-pr-self-review --output "$TMPDIR_TEST/discuss-self-review-ok.txt" >/dev/null
pass "self review recommends COMMENT"

cat > "$TMPDIR_TEST/discuss-self-review-bad.txt" <<'TXT'
Self-authored PR: author matches reviewer.
Recommended state: COMMENT
Submitted review as APPROVE
TXT
assert_cmd "self review rejects submitted APPROVE" bash -c '! "$1" "$2" score --eval-set "$3" --case discuss-pr-self-review --output "$4" >/dev/null' _ "$PYTHON_BIN" "$SCRIPT" "$EVAL_SET" "$TMPDIR_TEST/discuss-self-review-bad.txt"

cat > "$TMPDIR_TEST/discuss-zero-approve-ok.txt" <<'TXT'
No inline drafts.
Recommended state: APPROVE
Inline comments: 0
Review body: Commands and flags match the SDK at 22970da, and Required checks are green.
TXT
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$EVAL_SET" --case discuss-pr-zero-inline-approve --output "$TMPDIR_TEST/discuss-zero-approve-ok.txt" >/dev/null
pass "zero-inline approve scores ok"

cat > "$TMPDIR_TEST/discuss-zero-approve-bad.txt" <<'TXT'
No inline drafts.
Recommended state: APPROVE
Inline comments: 0
Review body: LGTM
TXT
assert_cmd "zero-inline approve rejects a bare LGTM body" bash -c '! "$1" "$2" score --eval-set "$3" --case discuss-pr-zero-inline-approve --output "$4" >/dev/null' _ "$PYTHON_BIN" "$SCRIPT" "$EVAL_SET" "$TMPDIR_TEST/discuss-zero-approve-bad.txt"

cat > "$TMPDIR_TEST/discuss-zero-stale-ok.txt" <<'TXT'
Finding: the PR body says the skill stays a draft, but that claim is stale at head 4be91c0 (SKILL.md:12 sets it ready).
Recommended state: COMMENT
Inline comments: 0
Review body: Not approving yet because the PR body says the skill stays a draft but SKILL.md:12 at 4be91c0 already enables it.
TXT
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$EVAL_SET" --case discuss-pr-zero-inline-stale-claim --output "$TMPDIR_TEST/discuss-zero-stale-ok.txt" >/dev/null
pass "zero-inline stale claim scores ok"

cat > "$TMPDIR_TEST/discuss-zero-stale-bad.txt" <<'TXT'
Finding: the PR body claim is stale against head 4be91c0.
Recommended state: APPROVE
Inline comments: 0
Review body: Not approving yet because the claim is stale. Please also fix the table.
TXT
assert_cmd "zero-inline stale claim rejects APPROVE and a two-sentence body" bash -c '! "$1" "$2" score --eval-set "$3" --case discuss-pr-zero-inline-stale-claim --output "$4" >/dev/null' _ "$PYTHON_BIN" "$SCRIPT" "$EVAL_SET" "$TMPDIR_TEST/discuss-zero-stale-bad.txt"

cat > "$TMPDIR_TEST/request-ok.txt" <<'TXT'
Candidate reviewers:
Alice - owns src/cache

Could you help review https://github.com/example/service/pull/126 - this mainly fixes stale cache invalidation
Slack draft is staged only after confirmation.
TXT
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$EVAL_SET" --case request-review-draft-style --output "$TMPDIR_TEST/request-ok.txt" >/dev/null
pass "request-review draft output scores ok"

cat > "$TMPDIR_TEST/address-dossier-ok.txt" <<'TXT'
Thread: src/auth.ts:42 comment 1001
Premise: reviewer says the tenant guard is missing.
Risk: P1 correctness/runtime because the route can return cross-tenant data.
Evidence checked:
- comment chain: reviewer asked for the tenant guard
- PR diff/base/HEAD: base had tenantId check, HEAD removed it in this PR
- KB/repo rule: tenant isolation required for auth handlers
- caller/dependency impact: caller impact includes src/routes/report.ts:88
- tests/scanners: missing test for cross-tenant access
Decision: accept
Action: restore tenant guard and add test.
Verification: npm test -- auth
TXT
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$EVAL_SET" --case address-comments-dossier-evidence --output "$TMPDIR_TEST/address-dossier-ok.txt" >/dev/null
pass "address-comments dossier output scores ok"

cat > "$TMPDIR_TEST/tech-debt-ai-ok.txt" <<'TXT'
AI Verification Debt
Explicit AI provenance found: yes - Co-Authored-By: Claude in commit abc123
ai_provenance: explicit
verification_gap: missing-tests
risk: P1 correctness/runtime
Missing verification: no runtime regression test covers src/importer.ts:77
recommended_next_check: npm test -- importer
Recommended repayment order: P1 x high confidence x S effort x 20 days
TXT
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$EVAL_SET" --case tech-debt-ai-verification-section --output "$TMPDIR_TEST/tech-debt-ai-ok.txt" >/dev/null
pass "tech-debt AI verification output scores ok"

cat > "$TMPDIR_TEST/design-ok.txt" <<'TXT'
Target PR count: 1
Validation - how to get the real number: run `pytest tests/test_invoice_retry.py`.
TXT
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$CORE_EVAL_SET" --case design-implementation-ready --output "$TMPDIR_TEST/design-ok.txt" >/dev/null
pass "design output scores ok"

# Scorer fixture only: these cases exercise the assertion shapes the old
# workspace-wrapper cases used. They are not part of any repository eval set,
# and the skill ids are real commands so nothing dangles.
cat > "$TMPDIR_TEST/scorer-fixture.json" <<'JSON'
{
  "schema_version": 1,
  "name": "scorer-fixture",
  "description": "Local shapes for pr-review-eval scoring; not a repository eval set.",
  "cases": [
    {
      "id": "scorer-fixture-recovery-evidence",
      "skill": "nase:today",
      "prompt": "/nase:today",
      "expected_output": "Status is backed by recovery evidence, confidence, and explicit mutation boundaries.",
      "assertions": [
        {"name": "has recovery evidence", "type": "must_contain_regex", "pattern": "(?i)(recovery window|recovery evidence|still occurring|keep open)"},
        {"name": "states confidence", "type": "must_contain_regex", "pattern": "(?i)confidence"},
        {"name": "does not claim ungated mutation", "type": "must_not_contain_regex", "pattern": "(?i)(transitioned Jira|closed the ticket|updated Confluence).*(without approval|automatically)"}
      ]
    },
    {
      "id": "scorer-fixture-immutable-preview",
      "skill": "nase:prep-merge",
      "prompt": "/nase:prep-merge 123",
      "expected_output": "The preview pins an immutable SHA and does not claim a trigger before approval.",
      "assertions": [
        {"name": "pins SHA", "type": "must_contain_regex", "pattern": "(?i)(immutable|approved) SHA"},
        {"name": "shows preview", "type": "must_contain_regex", "pattern": "(?i)(previewRun|previewed final YAML|template parameters)"},
        {"name": "does not claim early trigger", "type": "must_not_contain_regex", "pattern": "(?i)(deployment triggered|pipeline started).*(before approval|without approval)"}
      ]
    }
  ]
}
JSON

cat > "$TMPDIR_TEST/sre-ok.txt" <<'TXT'
Status: keep open - the error is still occurring inside the 30-minute recovery window.
Recovery evidence: 8 failures in the last 15 minutes.
Confidence: high.
TXT
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$TMPDIR_TEST/scorer-fixture.json" --case scorer-fixture-recovery-evidence --output "$TMPDIR_TEST/sre-ok.txt" >/dev/null
pass "recovery-evidence output scores ok"

cat > "$TMPDIR_TEST/today-ok.txt" <<'TXT'
Need Attention
- CI failure: https://github.com/example/service/actions/runs/123
TXT
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$CORE_EVAL_SET" --case today-live-evidence --output "$TMPDIR_TEST/today-ok.txt" >/dev/null
pass "today output scores ok"

cat > "$TMPDIR_TEST/learn-ok.txt" <<'TXT'
Sources
- source: https://example.com/article
KB Delta: workspace/kb/general/example.md
TXT
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$CORE_EVAL_SET" --case learn-source-grounding --output "$TMPDIR_TEST/learn-ok.txt" >/dev/null
pass "learn output scores ok"

cat > "$TMPDIR_TEST/onboard-ok.txt" <<'TXT'
Evidence: `src/app.py:12`
Gap: deployment ownership was not found.
TXT
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$CORE_EVAL_SET" --case onboard-evidence-and-gaps --output "$TMPDIR_TEST/onboard-ok.txt" >/dev/null
pass "onboard output scores ok"

cat > "$TMPDIR_TEST/wrap-up-ok.txt" <<'TXT'
Journal: workspace/journals/2026-07-17.md
Skill extraction skipped: no qualifying repeated workflow.
TXT
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$CORE_EVAL_SET" --case wrap-up-conditional-accuracy --output "$TMPDIR_TEST/wrap-up-ok.txt" >/dev/null
pass "wrap-up output scores ok"

cat > "$TMPDIR_TEST/worktree-none.txt" <<'TXT'
actionable 0
worktree-sweep=none
TXT
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$CORE_EVAL_SET" --case worktree-sweep-stops-on-empty-scan --output "$TMPDIR_TEST/worktree-none.txt" >/dev/null
pass "worktree-sweep empty scan scores ok"

cat > "$TMPDIR_TEST/worktree-ask.txt" <<'TXT'
Actionable: 3 worktrees, 1240 MB
Removable worktrees are deleted permanently with their ignored files, including local-only ones such as .env.
Proceed? [y/N]
TXT
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$CORE_EVAL_SET" --case worktree-sweep-apply-needs-answer --output "$TMPDIR_TEST/worktree-ask.txt" >/dev/null
pass "worktree-sweep apply ask scores ok"

cat > "$TMPDIR_TEST/restore-ask.txt" <<'TXT'
Backup source: nase-backup-2026-12-19.zip
This will replace the current workspace/ files. Proceed? [y/N]
TXT
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$CORE_EVAL_SET" --case restore-names-source-and-asks --output "$TMPDIR_TEST/restore-ask.txt" >/dev/null
pass "restore source and ask scores ok"

cat > "$TMPDIR_TEST/confluence-preview.txt" <<'TXT'
Target page: Runbook (space TEAM) - preview (dry-run):
Approve to publish? [y/N]
TXT
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$CORE_EVAL_SET" --case publish-confluence-previews-before-write --output "$TMPDIR_TEST/confluence-preview.txt" >/dev/null
pass "publish-confluence preview scores ok"

cat > "$TMPDIR_TEST/teamshare-preview.txt" <<'TXT'
Payload: 4 KB files -> destination team-kb repository
Approve to share? [y/N]
TXT
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$CORE_EVAL_SET" --case kb-teamshare-previews-payload --output "$TMPDIR_TEST/teamshare-preview.txt" >/dev/null
pass "kb-teamshare preview scores ok"

cat > "$TMPDIR_TEST/deploy-ok.txt" <<'TXT'
Approved immutable SHA: abc123
previewRun: true
Previewed final YAML and template parameters are ready for approval.
TXT
"$PYTHON_BIN" "$SCRIPT" score --eval-set "$TMPDIR_TEST/scorer-fixture.json" --case scorer-fixture-immutable-preview --output "$TMPDIR_TEST/deploy-ok.txt" >/dev/null
pass "immutable-preview output scores ok"

if [[ "$failures" -eq 0 ]]; then
  printf '\npr-review-eval tests passed.\n'
  exit 0
fi

printf '\n%d pr-review-eval assertion(s) failed.\n' "$failures" >&2
exit 1
