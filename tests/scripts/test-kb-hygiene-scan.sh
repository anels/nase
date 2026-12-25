#!/usr/bin/env bash
# Regression tests for .claude/scripts/kb-hygiene-scan.py.

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
SCRIPT="$ROOT/.claude/scripts/kb-hygiene-scan.py"
FIXTURE=$(mktemp -d)
trap 'rm -rf "$FIXTURE"' EXIT

pass=0
fail=0

assert_contains() {
  local desc="$1" actual="$2" needle="$3"
  if grep -qF -- "$needle" <<< "$actual"; then
    pass=$((pass + 1))
    printf 'PASS  %s\n' "$desc"
  else
    fail=$((fail + 1))
    printf 'FAIL  %s\n  expected to contain: %s\n  actual: %s\n' "$desc" "$needle" "$actual" >&2
  fi
}

assert_not_contains() {
  local desc="$1" actual="$2" needle="$3"
  if grep -qF -- "$needle" <<< "$actual"; then
    fail=$((fail + 1))
    printf 'FAIL  %s\n  expected NOT to contain: %s\n  actual: %s\n' "$desc" "$needle" "$actual" >&2
  else
    pass=$((pass + 1))
    printf 'PASS  %s\n' "$desc"
  fi
}

mkdir -p "$FIXTURE/repo/.github/workflows" "$FIXTURE/repo/.pipelines" "$FIXTURE/repo/src/alpha" "$FIXTURE/repo/src/beta" "$FIXTURE/repo/api" "$FIXTURE/repo/db" "$FIXTURE/workspace/kb/projects" "$FIXTURE/workspace/kb/general"

cat > "$FIXTURE/repo/src/Service.cs" <<'EOF'
namespace Fixture;
public sealed class Service {}
EOF
cat > "$FIXTURE/repo/src/Moved.cs" <<'EOF'
namespace Fixture;
public sealed class Moved {}
EOF
cat > "$FIXTURE/repo/src/alpha/Startup.cs" <<'EOF'
namespace Fixture.Alpha;
public sealed class Startup {}
EOF
cat > "$FIXTURE/repo/src/beta/Startup.cs" <<'EOF'
namespace Fixture.Beta;
public sealed class Startup {}
EOF
cat > "$FIXTURE/repo/api/AuthController.cs" <<'EOF'
namespace Fixture;
public sealed class AuthController {}
EOF
cat > "$FIXTURE/repo/db/schema.sql" <<'EOF'
create table example(id int);
EOF
cat > "$FIXTURE/repo/.github/workflows/validate.yml" <<'EOF'
name: validate
EOF
cat > "$FIXTURE/repo/.pipelines/build.yml" <<'EOF'
trigger: none
EOF

(
  cd "$FIXTURE/repo" || exit 1
  git init -q
  git config user.email test@example.com
  git config user.name Test
  git add .
  git commit -q -m "fixture"
)

cat > "$FIXTURE/workspace/kb/projects/fixture.md" <<'EOF'
# Knowledge Base - Fixture

## Overview
<!-- Last updated: 2026-04-01 -->
- Valid source ref: `src/Service.cs:1`
- Valid dotdir refs: `.github/workflows/validate.yml`, `.pipelines/build.yml`, and `./src/Service.cs:1`.
- Out-of-range source ref: `src/Service.cs:99`
- Moved source ref: `src/old/Moved.cs:1`
- Missing source ref: `src/Missing.cs:10`
- Ambiguous source ref: `Startup.cs`
- Workspace note: `workspace/tasks/lessons.md`
- Placeholder: `FILL_IN`
- Multi-word placeholder: <fill in the owner name>.

## Architecture
- Auth claim is stale and may be outdated. Check `api/AuthController.cs:1`.

## Critical Constraints
- Schema semantics are stale after the migration. Check `db/schema.sql:1`.

## Ownership Map
- Owner claim is stale after team move.

## Change History
### 2026-04-01
- Old local claim was stale but kept for learning.
- **Correction** (recorded 2026-04-02, true since 2026-04-02): first correction.
- **Superseded by** second correction (recorded 2026-04-02, true since 2026-04-02).
- **Correction** (recorded 2026-04-03, true since 2026-04-03): third correction.

## Build Commands

```bash
# 2026-01-02 fenced comment that is not a heading
dotnet build
```

## ToolGuardrail query optimization (PR #2526, 2026-01-08)
- `src/Service.cs`: filters moved into the base query.

## Widget cache rollout (PR #2101, 2026-01-05)
- First half of the widget cache story.

## Widget cache follow-up (PR #2115, 2026-01-06)
- Second half of the widget cache story.

## Known Incidents
### INC-1 outage 2026-01-09
- Historical record that curation must never touch.

## Widget cache incident 2026-01-07
- Dated, but an incident record: it shares a topic with the two PR sections above
  and must still never be nominated as one half of a merge.

## Widget Cache Operations
- Undated topical section, one of a deliberately separate pair.

## Widget Cache Invalidation
- Undated topical section, the other half of that pair.
EOF

cat > "$FIXTURE/workspace/kb/.domain-map.md" <<'EOF'
# Domain Map

<!--
Entry format: - <key> → <relative path> [last-updated:YYYY-MM-DD]
- commented-example → workspace/kb/general/commented-example.md
-->

## General
- duplicate-a → workspace/kb/general/duplicate-a.md [last-updated:2026-05-01] <!-- inline note -->
- duplicate-b → workspace/kb/general/duplicate-b.md [last-updated:2026-05-01]
- sparse → workspace/kb/general/sparse.md [last-updated:2026-05-01]
- missing → workspace/kb/general/missing.md [last-updated:2026-05-01]
EOF

cat > "$FIXTURE/workspace/kb/general/duplicate-a.md" <<'EOF'
# Duplicate A

### 2026-05-01 — Same Thing
- first note
EOF

cat > "$FIXTURE/workspace/kb/general/duplicate-b.md" <<'EOF'
# Duplicate B

### 2026-05-01 — Same Thing
- second note
EOF

cat > "$FIXTURE/workspace/kb/general/orphan.md" <<'EOF'
# Orphan

- not mapped
EOF

mkdir -p "$FIXTURE/workspace/kb/terminology"
printf '# Terminology Index\n\n| Term | Slug |\n|---|---|\n| Widget | widget |\n' > "$FIXTURE/workspace/kb/terminology/_index.md"
printf '# Widget\n\n## Scope: demo\n- a thing\n- another line\n' > "$FIXTURE/workspace/kb/terminology/widget.md"

cat > "$FIXTURE/workspace/kb/general/sparse.md" <<'EOF'
# Sparse
EOF

out=$(python3 "$SCRIPT" \
  --repo-root "$FIXTURE/repo" \
  --kb-file "$FIXTURE/workspace/kb/projects/fixture.md" \
  --today 2026-05-29 \
  --max-corrections 2 2>&1)
rc=$?

if [ "$rc" = 0 ]; then
  pass=$((pass + 1))
  printf 'PASS  scanner exits 0\n'
else
  fail=$((fail + 1))
  printf 'FAIL  scanner exits 0 (got %s)\n%s\n' "$rc" "$out" >&2
fi

assert_contains "unambiguous broken refs are auto-fix candidates" "$out" "[AUTO-FIX]"
assert_contains "unambiguous replacement is suggested" "$out" "suggestions: src/Moved.cs"
assert_contains "missing broken ref path is reported" "$out" "src/Missing.cs"
assert_contains "missing broken refs need humans" "$out" "no replacement path was found"
assert_contains "ambiguous broken refs need humans" "$out" "multiple possible replacements"
assert_not_contains "workspace-local refs are ignored" "$out" "workspace/tasks/lessons.md"
assert_contains "unresolved placeholders are reported" "$out" "unresolved_placeholder"
assert_contains "stale timestamps are reported" "$out" "stale_timestamp"
assert_contains "risky API/schema/ownership claims need humans" "$out" "stale_risky_claim"
assert_contains "historical stale notes are marked, not deleted" "$out" "mark-not-delete"
assert_contains "sections with many corrections are compact candidates" "$out" "compact_section"
assert_contains "line ranges beyond file length are reported" "$out" "line_out_of_range"
assert_contains "line ranges beyond file length need humans" "$out" "[NEEDS_HUMAN]"
assert_not_contains "valid source ref is not flagged" "$out" "src/Service.cs:1"
assert_not_contains "leading-dot refs are not stripped" "$out" "github/workflows/validate.yml"
assert_not_contains "dot pipeline refs are not stripped" "$out" "pipelines/build.yml"

assert_contains "aged dated PR sections are curation candidates" "$out" "curation_candidate"
assert_contains "curation candidates are actionable" "$out" "[CURATE]"
assert_contains "same-topic sections are merge candidates" "$out" "merge_candidate"
assert_not_contains "fenced shell comments are not headings" "$out" "fenced comment that is not a heading"

curation_json=$(python3 "$SCRIPT" \
  --repo-root "$FIXTURE/repo" \
  --kb-file "$FIXTURE/workspace/kb/projects/fixture.md" \
  --today 2026-05-29 \
  --json 2>&1)

if printf '%s' "$curation_json" | python3 -c '
import json, sys
data = json.load(sys.stdin)
issues = data["issues"]
curate = [i for i in issues if i["action"] == "curate"]
assert curate, "no curation findings"
titles = " ".join(i["section"] for i in curate)
assert "ToolGuardrail" in titles, titles
assert "Known Incidents" not in titles, titles
assert "Change History" not in titles, titles
assert "Widget cache incident" not in titles, titles
merges = [i for i in issues if i["category"] == "merge_candidate"]
assert len(merges) == 1, merges
assert len(merges[0]["duplicate_lines"]) == 2, merges
assert "Widget cache rollout" in merges[0]["section"], merges
merged_text = " ".join(m["section"] + m["message"] for m in merges)
assert "Widget Cache Operations" not in merged_text, merged_text
curation = data["curation"]
assert curation["budget_ratio"] == 0.3
assert curation["candidate_lines"] > 0
assert curation["over_budget"] is False, curation
assert curation["dated_top_sections"] >= 3, curation
'; then
  pass=$((pass + 1))
  printf 'PASS  curation protects incidents and undated topics, groups duplicates, reports a budget\n'
else
  fail=$((fail + 1))
  printf 'FAIL  curation protects incidents and undated topics, groups duplicates, reports a budget\n%s\n' "$curation_json" >&2
fi

no_curate_out=$(python3 "$SCRIPT" \
  --repo-root "$FIXTURE/repo" \
  --kb-file "$FIXTURE/workspace/kb/projects/fixture.md" \
  --today 2026-05-29 \
  --no-curate --json 2>&1)

if printf '%s' "$no_curate_out" | python3 -c '
import json, sys
data = json.load(sys.stdin)
assert not any(i["action"] == "curate" for i in data["issues"])
assert "curation" not in data
assert data["summary"]["curate"] == 0
'; then
  pass=$((pass + 1))
  printf 'PASS  --no-curate suppresses the curation pass\n'
else
  fail=$((fail + 1))
  printf 'FAIL  --no-curate suppresses the curation pass\n%s\n' "$no_curate_out" >&2
fi

json_out=$(python3 "$SCRIPT" \
  --repo-root "$FIXTURE/repo" \
  --kb-file "$FIXTURE/workspace/kb/projects/fixture.md" \
  --today 2026-05-29 \
  --max-corrections 2 \
  --json 2>&1)
json_rc=$?

if [ "$json_rc" = 0 ] && printf '%s' "$json_out" | python3 -c 'import json,sys; data=json.load(sys.stdin); assert data["summary"]["total"] >= 6; assert any(i["action"] == "auto-fix" for i in data["issues"]); assert any(i["action"] == "needs_human" for i in data["issues"]); assert any(i["category"] == "line_out_of_range" and i["action"] == "needs_human" for i in data["issues"]); assert sum(1 for i in data["issues"] if i["category"] == "unresolved_placeholder") >= 2, "expected both the bare FILL_IN and the multi-word bracket placeholder to be caught"'; then
  pass=$((pass + 1))
  printf 'PASS  json output is parseable and classified\n'
else
  fail=$((fail + 1))
  printf 'FAIL  json output is parseable and classified\n%s\n' "$json_out" >&2
fi

mkdir -p "$FIXTURE/workspace/kb/projects/verification"
printf '# Recipe\n\n## Launch\nrun it\n' > "$FIXTURE/workspace/kb/projects/verification/app.md"
workspace_json=$(python3 "$SCRIPT" --workspace-scan --root "$FIXTURE" --json 2>&1)
workspace_rc=$?

if [ "$workspace_rc" = 0 ] && printf '%s' "$workspace_json" | python3 -c 'import json,sys; data=json.load(sys.stdin); cats={i["category"] for i in data["issues"]}; assert "duplicate_dated_heading" in cats; assert "domain_map_missing_target" in cats; assert "domain_map_orphan" in cats; assert "sparse_file" in cats; assert data["summary"]["total"] >= 4'; then
  pass=$((pass + 1))
  printf 'PASS  workspace scan detects duplicate/missing/orphan/sparse issues\n'
else
  fail=$((fail + 1))
  printf 'FAIL  workspace scan detects duplicate/missing/orphan/sparse issues\n%s\n' "$workspace_json" >&2
fi

if printf '%s' "$workspace_json" | python3 -c 'import json,sys; data=json.load(sys.stdin); assert not any(i["category"] == "domain_map_orphan" and i.get("path", "").startswith("workspace/kb/terminology/") for i in data["issues"])'; then
  pass=$((pass + 1))
  printf 'PASS  workspace scan leaves the terminology store to its own _index.md\n'
else
  fail=$((fail + 1))
  printf 'FAIL  workspace scan leaves the terminology store to its own _index.md\n%s\n' "$workspace_json" >&2
fi

if printf '%s' "$workspace_json" | python3 -c 'import json,sys; data=json.load(sys.stdin); assert not any(i.get("path", "").startswith("workspace/kb/projects/verification/") for i in data["issues"])'; then
  pass=$((pass + 1))
  printf 'PASS  workspace scan skips the reserved verification folder\n'
else
  fail=$((fail + 1))
  printf 'FAIL  workspace scan skips the reserved verification folder\n%s\n' "$workspace_json" >&2
fi

if printf '%s' "$workspace_json" | python3 -c 'import json,sys; data=json.load(sys.stdin); assert not any(i["category"] == "domain_map_orphan" and i.get("path") == "workspace/kb/general/duplicate-b.md" for i in data["issues"])'; then
  pass=$((pass + 1))
  printf 'PASS  workspace scan keeps the row after an inline domain-map comment\n'
else
  fail=$((fail + 1))
  printf 'FAIL  workspace scan keeps the row after an inline domain-map comment\n%s\n' "$workspace_json" >&2
fi

if printf '%s' "$workspace_json" | python3 -c 'import json,sys; data=json.load(sys.stdin); assert not any(i.get("path") in {"<relative", "workspace/kb/general/commented-example.md"} for i in data["issues"])'; then
  pass=$((pass + 1))
  printf 'PASS  workspace scan ignores commented domain-map examples\n'
else
  fail=$((fail + 1))
  printf 'FAIL  workspace scan ignores commented domain-map examples\n%s\n' "$workspace_json" >&2
fi

# Non-UTF-8 sources and non-ASCII names must not break the scan or fake a broken_ref.
ENC="$FIXTURE/enc"
mkdir -p "$ENC/repo/src" "$ENC/kb"
printf 'line one\n// \251 2024 line two\n' > "$ENC/repo/src/Latin.cs"
printf 'namespace Fixture;\n' > "$ENC/repo/src/Café.cs"
(
  cd "$ENC/repo" || exit 1
  git init -q
  git config user.email test@example.com
  git config user.name Test
  git add .
  git commit -q -m "fixture"
)
cat > "$ENC/kb/enc.md" <<'EOF'
# Knowledge Base - Encoding

## Overview
<!-- Last updated: 2026-05-01 -->
- Latin-1 source: `src/Latin.cs:2`
- Non-ASCII name: `src/Café.cs`
EOF
enc_json=$(python3 "$SCRIPT" --repo-root "$ENC/repo" --kb-file "$ENC/kb/enc.md" --today 2026-05-29 --json 2>&1)
enc_rc=$?
if [ "$enc_rc" = 0 ] && printf '%s' "$enc_json" | python3 -c 'import json,sys; data=json.load(sys.stdin); bad=[i for i in data["issues"] if i["category"] in {"broken_ref","line_out_of_range"}]; assert not bad, bad'; then
  pass=$((pass + 1))
  printf 'PASS  Latin-1 source and non-ASCII path resolve without false findings\n'
else
  fail=$((fail + 1))
  printf 'FAIL  Latin-1 source and non-ASCII path resolve without false findings\n%s\n' "$enc_json" >&2
fi

cat > "$FIXTURE/workspace/kb/projects/weak.md" <<'EOF'
# Weak

## Overview
- Current state.

## 2026-01-05 - Cache gotcha (PR #3001)
- PR narrative: touched A and B.

## 2026-01-04 - Queue gotcha (PR #3002)
- Rejected alternative: polling. Root cause: lost wakeups.
EOF

weak_json=$(python3 "$SCRIPT" \
  --repo-root "$FIXTURE/repo" \
  --kb-file "$FIXTURE/workspace/kb/projects/weak.md" \
  --today 2026-05-29 \
  --json 2>&1)
if printf '%s' "$weak_json" | python3 -c '
import json, sys
titles = " ".join(i["section"] for i in json.load(sys.stdin)["issues"] if i["action"] == "curate")
assert "Cache gotcha" in titles, titles
assert "Queue gotcha" not in titles, titles
'; then
  pass=$((pass + 1))
  printf 'PASS  a gotcha-titled PR narrative is a curation candidate, a decision-shaped one is protected\n'
else
  fail=$((fail + 1))
  printf 'FAIL  weak protected keyword needs decision shape\n%s\n' "$weak_json" >&2
fi

cat > "$FIXTURE/workspace/kb/projects/weakmerge.md" <<'EOF'
# Weak merge

## Overview
- Current state.

## 2026-01-05 - Cache invalidation gotcha (PR #4001)
- PR narrative: touched A and B.

## 2026-01-04 - Cache invalidation gotcha (PR #4002)
- Rejected alternative: polling. Root cause: lost wakeups.
EOF

weakmerge_json=$(python3 "$SCRIPT" \
  --repo-root "$FIXTURE/repo" \
  --kb-file "$FIXTURE/workspace/kb/projects/weakmerge.md" \
  --today 2026-05-29 \
  --json 2>&1)
if printf '%s' "$weakmerge_json" | python3 -c '
import json, sys
merges = [i for i in json.load(sys.stdin)["issues"] if i["category"] == "merge_candidate"]
assert len(merges) == 0, merges
'; then
  pass=$((pass + 1))
  printf 'PASS  a decision-shaped gotcha is not merged into a narrative gotcha\n'
else
  fail=$((fail + 1))
  printf 'FAIL  weak merge protection\n%s\n' "$weakmerge_json" >&2
fi

cat > "$FIXTURE/workspace/kb/projects/weakmerge2.md" <<'EOF'
# Weak merge two

## Overview
- Current state.

## 2026-01-05 - Cache invalidation gotcha (PR #4003)
- PR narrative: touched A and B.

## 2026-01-04 - Cache invalidation gotcha (PR #4004)
- PR narrative: touched C and D.
EOF

weakmerge2_json=$(python3 "$SCRIPT" \
  --repo-root "$FIXTURE/repo" \
  --kb-file "$FIXTURE/workspace/kb/projects/weakmerge2.md" \
  --today 2026-05-29 \
  --json 2>&1)
if printf '%s' "$weakmerge2_json" | python3 -c '
import json, sys
merges = [i for i in json.load(sys.stdin)["issues"] if i["category"] == "merge_candidate"]
assert len(merges) == 1, merges
'; then
  pass=$((pass + 1))
  printf 'PASS  two narrative gotchas with no decision shape are merge candidates\n'
else
  fail=$((fail + 1))
  printf 'FAIL  weak merge candidate\n%s\n' "$weakmerge2_json" >&2
fi

printf '# Bad date\n\n## Overview\n<!-- Last updated: 2026-13-45 -->\n- note\n' > "$FIXTURE/workspace/kb/general/baddate.md"
baddate_out=$(python3 "$SCRIPT" \
  --repo-root "$FIXTURE/repo" \
  --kb-file "$FIXTURE/workspace/kb/general/baddate.md" \
  --today 2026-05-29 2>&1)
baddate_rc=$?
if [ "$baddate_rc" = 0 ]; then
  pass=$((pass + 1))
  printf 'PASS  impossible Last updated date does not crash the scan\n'
else
  fail=$((fail + 1))
  printf 'FAIL  impossible Last updated date crashed (rc=%s)\n%s\n' "$baddate_rc" "$baddate_out" >&2
fi
assert_contains "impossible Last updated date is reported" "$baddate_out" "not a calendar date"

# Admission rules: report-only, own fixture root so the workspace-scan counts above stay put.
ADM="$FIXTURE/adm"
mkdir -p "$ADM/workspace/kb/projects"
cat > "$ADM/workspace/kb/.domain-map.md" <<'EOF'
# Domain Map
- adm → workspace/kb/projects/adm.md [last-updated:2026-12-01] (fixture)
- old → workspace/kb/projects/old.md [last-updated:2026-11-01] [retired:2026-12-01] (gone)
EOF
printf '# Old\n\n## Key Files\n- A retired project keeps its record.\n- Second line.\n' > "$ADM/workspace/kb/projects/old.md"
cat > "$ADM/workspace/kb/projects/adm.md" <<'EOF'
# Knowledge Base — adm

## Overview
<!-- Last updated: 2026-12-01 -->
- Purpose: fixture.

## Key Files
- `src/main.py` is the entry point.

## Critical Constraints
- Never run the migration twice. The call is `gh api repos/{owner}/{repo}/pulls`.

## Known Gotchas
- The cache must be cleared first, or the build fails silently.

## Brittle Boundaries
| Boundary | Why brittle | Last incident / drift | Touch protocol |
|---|---|---|---|
| `api/` | shared contract | 2026-11-02 #12 | check consumers |

## Architecture (non-obvious only)
- The queue looks local but is remote. unconfirmed: the retry count is 3.
- Since `58b1715` the job runs nightly, and runs 45486544297 failed.
- Each entry is not checked against the docs.
- Owner still TBD.

```text
unconfirmed: inside a fence is ignored
## Key Files
```

<!-- unconfirmed: inside a comment is ignored -->

## Change Playbook
- Add a format through the registry.

### 2026-11-20 — Incident
- Run 46071953706 broke on 2026-11-20 at `a1b2c3d`.

## Build & Run Commands
- `make test`

## Architecture Map
### Entrypoints
- `main.py`
EOF

admission_rows() {
  python3 -c '
import json, sys
data = json.load(sys.stdin)
for item in data["issues"]:
    name = item["path"].rsplit("/", 1)[-1]
    print(":".join([name, str(item["line"]), item["category"], item["action"]]))
' | tr -d '\r'
}

adm_file_json=$(python3 "$SCRIPT" --admission --root "$ADM" --kb-file "$ADM/workspace/kb/projects/adm.md" --json 2>&1)
adm_file_rc=$?
adm_file_rows=$(admission_rows <<< "$adm_file_json")
adm_expected='adm.md:7:banned_inventory_heading:block
adm.md:19:dated_token_in_living:advisory
adm.md:22:unverified_marker:block
adm.md:23:dated_token_in_living:advisory
adm.md:24:unverified_marker:block
adm.md:25:unresolved_placeholder:block
adm.md:40:banned_inventory_heading:block
adm.md:44:banned_inventory_heading:block'
if [ "$adm_file_rc" = 0 ] && [ "$adm_file_rows" = "$adm_expected" ]; then
  pass=$((pass + 1))
  printf 'PASS  admission --kb-file reports exactly the expected rows and exits 0\n'
else
  fail=$((fail + 1))
  printf 'FAIL  admission --kb-file rows (rc=%s)\n  expected:\n%s\n  actual:\n%s\n' "$adm_file_rc" "$adm_expected" "$adm_file_json" >&2
fi
assert_not_contains "admission does not flag a gotcha line" "$adm_file_rows" "adm.md:14:"
assert_not_contains "admission does not flag {owner}/{repo}" "$adm_file_rows" "adm.md:11:"
assert_not_contains "admission does not ban the template's Change Playbook" "$adm_file_rows" "adm.md:34:"
assert_not_contains "admission ignores fenced markers" "$adm_file_rows" "adm.md:28:"
assert_not_contains "admission ignores fenced headings" "$adm_file_rows" "adm.md:29:"
assert_not_contains "admission ignores commented markers" "$adm_file_rows" "adm.md:32:"
assert_not_contains "admission leaves dated sections alone" "$adm_file_rows" "adm.md:38:"
assert_not_contains "admission does not ban the Architecture Map parent" "$adm_file_rows" "adm.md:43:"
assert_not_contains "admission leaves the Last updated comment alone" "$adm_file_rows" "adm.md:4:"
assert_contains "admission summary counts block rows" "$adm_file_json" '"block": 6'
assert_contains "admission summary counts advisory rows" "$adm_file_json" '"advisory": 2'
assert_contains "admission summary counts every row" "$adm_file_json" '"total": 8'

adm_ws_json=$(python3 "$SCRIPT" --admission --workspace-scan --root "$ADM" --json 2>&1)
adm_ws_rows=$(admission_rows <<< "$adm_ws_json")
assert_contains "admission workspace scan covers every KB file" "$adm_ws_rows" "adm.md:7:banned_inventory_heading:block"
# repo-resolution.md -> Retired entries: a retired file stays mapped and readable.
assert_not_contains "admission workspace scan skips a retired file" "$adm_ws_rows" "old.md:"
adm_old_rows=$(python3 "$SCRIPT" --admission --root "$ADM" --kb-file "$ADM/workspace/kb/projects/old.md" --json 2>&1 | admission_rows)
assert_contains "admission --kb-file still scans a named retired file" "$adm_old_rows" "old.md:3:banned_inventory_heading:block"

adm_text=$(python3 "$SCRIPT" --admission --root "$ADM" --kb-file "$ADM/workspace/kb/projects/adm.md" 2>&1)
assert_contains "admission text output names the rule and line" "$adm_text" "[BLOCK] workspace/kb/projects/adm.md:7 banned_inventory_heading"

adm_err=$(python3 "$SCRIPT" --admission --root "$ADM" 2>&1)
adm_err_rc=$?
if [ "$adm_err_rc" != 0 ] && grep -qF -- "--admission needs --kb-file or --workspace-scan" <<< "$adm_err"; then
  pass=$((pass + 1))
  printf 'PASS  admission without a target is a usage error\n'
else
  fail=$((fail + 1))
  printf 'FAIL  admission without a target (rc=%s): %s\n' "$adm_err_rc" "$adm_err" >&2
fi

cat > "$ADM/workspace/kb/projects/edge.md" <<'EOF'
# Edge

## Known Gotchas
- The token audience is not checked against the tenant, so any tenant token passes.
- Reports carry an `unconfirmed:` label.
- The sanitizer chokes on a bare `<!--` in input.
- Timeout is `3600000` ms.
- Fixed in `a1b2c3d4`.
- CI runs 45486544297 flaked.
<!-- a comment
that spans lines -->
- Owner is TBD.

## Key Files (core) ##
## **Build & Run Commands**
### unconfirmed: retry is 3
#### Deployment

### 2026-11-20 — Incident
#### Detail
- Seen on 2026-11-20.

```text
<!-- open in fence
```
## Code Standards
<!-- never closed
EOF
edge_rows=$(python3 "$SCRIPT" --admission --root "$ADM" --kb-file "$ADM/workspace/kb/projects/edge.md" --json 2>&1 | admission_rows)
edge_expected='edge.md:8:dated_token_in_living:advisory
edge.md:9:dated_token_in_living:advisory
edge.md:12:unresolved_placeholder:block
edge.md:14:banned_inventory_heading:block
edge.md:15:banned_inventory_heading:block
edge.md:16:unverified_marker:block
edge.md:26:banned_inventory_heading:block
edge.md:27:unclosed_comment:block'
if [ "$edge_rows" = "$edge_expected" ]; then
  pass=$((pass + 1))
  printf 'PASS  admission edge cases report exactly the expected rows\n'
else
  fail=$((fail + 1))
  printf 'FAIL  admission edge rows\n  expected:\n%s\n  actual:\n%s\n' "$edge_expected" "$edge_rows" >&2
fi

printf '# T\n\n```inline``` starts this line\n\n## Key Files\n- x\n' > "$ADM/workspace/kb/projects/span.md"
span_rows=$(python3 "$SCRIPT" --admission --root "$ADM" --kb-file "$ADM/workspace/kb/projects/span.md" --json 2>&1 | admission_rows)
assert_contains "admission sees a heading after an inline triple-backtick span" "$span_rows" "span.md:5:banned_inventory_heading:block"

printf '\xef\xbb\xbf## Key Files\n- x\n' > "$ADM/workspace/kb/projects/bom.md"
bom_rows=$(python3 "$SCRIPT" --admission --root "$ADM" --kb-file "$ADM/workspace/kb/projects/bom.md" --json 2>&1 | admission_rows)
assert_contains "admission sees a heading after a UTF-8 BOM" "$bom_rows" "bom.md:1:banned_inventory_heading:block"

printf '# Clean\n\n## Known Gotchas\n- The cache must be warm.\n' > "$ADM/clean.md"
clean_text=$(python3 "$SCRIPT" --admission --root "$ADM" --kb-file "$ADM/clean.md" 2>&1)
assert_contains "admission text output says when a file is clean" "$clean_text" "No admission issues found."

combo_err=$(python3 "$SCRIPT" --admission --workspace-scan --kb-file "$ADM/clean.md" --root "$ADM" 2>&1)
combo_rc=$?
if [ "$combo_rc" != 0 ] && grep -qF -- "--admission takes --kb-file or --workspace-scan, not both" <<< "$combo_err"; then
  pass=$((pass + 1))
  printf 'PASS  admission rejects --kb-file with --workspace-scan\n'
else
  fail=$((fail + 1))
  printf 'FAIL  admission --kb-file with --workspace-scan (rc=%s): %s\n' "$combo_rc" "$combo_err" >&2
fi

total=$((pass + fail))
printf '\n%d/%d assertions passed\n' "$pass" "$total"

if [ "$fail" -gt 0 ]; then
  exit 1
fi
exit 0
