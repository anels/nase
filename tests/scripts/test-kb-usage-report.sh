#!/usr/bin/env bash
# Regression tests for .claude/scripts/kb-usage-report.py.

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
SCRIPT="$ROOT/.claude/scripts/kb-usage-report.py"
FIXTURE=$(mktemp -d)
trap 'rm -rf "$FIXTURE"' EXIT

mkdir -p "$FIXTURE/workspace/kb/projects" "$FIXTURE/workspace/kb/general" "$FIXTURE/workspace/kb/ops" "$FIXTURE/workspace/stats"
cat > "$FIXTURE/workspace/kb/.domain-map.md" <<'EOF'
# Domain map
<!-- Single-line comment naming workspace/kb/ops/single-comment.md is not an entry. -->
<!--
Grouping never changes workspace/kb/projects/<name>.md on disk.
-->

- project-a → workspace/kb/projects/a.md
- general-b → workspace/kb/general/b.sql
- unused → workspace/kb/ops/unused.md
EOF
printf '# a\n' > "$FIXTURE/workspace/kb/projects/a.md"
printf 'select 1;\n' > "$FIXTURE/workspace/kb/general/b.sql"
printf '# unused\n' > "$FIXTURE/workspace/kb/ops/unused.md"

pass=0
fail=0

pass_msg() {
  pass=$((pass + 1))
  printf 'PASS  %s\n' "$1"
}

fail_msg() {
  fail=$((fail + 1))
  printf 'FAIL  %s\n' "$1" >&2
}

assert_contains() {
  local desc="$1"
  local text="$2"
  local needle="$3"
  if grep -qF -- "$needle" <<< "$text"; then
    pass_msg "$desc"
  else
    fail_msg "$desc (missing $needle)"
    printf '%s\n' "$text" >&2
  fi
}

assert_not_contains() {
  local desc="$1"
  local text="$2"
  local needle="$3"
  if grep -qF -- "$needle" <<< "$text"; then
    fail_msg "$desc (unexpected $needle)"
    printf '%s\n' "$text" >&2
  else
    pass_msg "$desc"
  fi
}

empty_report="$FIXTURE/workspace/stats/kb-usage-empty.md"
empty_out=$(NASE_ROOT="$FIXTURE" python3 "$SCRIPT" --window 30 --top 5 --now 2026-06-13T12:00:00Z --output "$empty_report" 2>&1)
rc=$?
if [ "$rc" = 0 ] && [ -f "$empty_report" ]; then
  pass_msg "T1: no-data report writes artifact"
else
  fail_msg "T1: no-data report failed (exit $rc)"
fi
assert_contains "T1: no-data summary shows zero accessed files" "$empty_out" "KB files accessed: 0"
assert_contains "T1: no-data summary shows zero read files" "$empty_out" "KB files read: 0"
assert_contains "T1: no-data report explains empty ledger" "$(cat "$empty_report" 2>/dev/null)" "No KB usage data yet."

cat > "$FIXTURE/workspace/stats/kb-usage.jsonl" <<'EOF'
not-json
[1]
"x"
5
null
{"ts":"2026-06-12T00:00:00Z","skill":"fsd","file":"workspace/kb/projects/a.md","access":"read","source":"read-hook","session":"s1"}
{"ts":"2026-06-12T01:00:00Z","skill":"fsd","file":"workspace/kb/projects/a.md","access":"resolve","source":"kb-domain-resolve","session":"s1"}
{"ts":"2026-06-11T00:00:00Z","skill":"unknown","file":"workspace/kb/general/b.sql","access":"search-result","source":"kb-search","session":"s2"}
{"ts":"2026-04-01T00:00:00Z","skill":"old","file":"workspace/kb/projects/old.md","access":"read","source":"read-hook","session":"s3"}
EOF

report="$FIXTURE/workspace/stats/kb-usage-2026-06-13.md"
out=$(NASE_ROOT="$FIXTURE" python3 "$SCRIPT" --window 30 --top 1 --now 2026-06-13T12:00:00Z --output "$report" 2>&1)
rc=$?
if [ "$rc" = 0 ] && [ -f "$report" ]; then
  pass_msg "T2: populated report writes artifact"
else
  fail_msg "T2: populated report failed (exit $rc)"
fi

body=$(cat "$report" 2>/dev/null)
assert_contains "T2: summary counts unique accessed files" "$out" "KB files accessed: 2"
assert_contains "T2: summary distinguishes direct reads" "$out" "KB files read: 1"
assert_contains "T2: summary distinguishes surfaced files" "$out" "KB files surfaced: 2"
assert_contains "T2: summary counts skills including unknown" "$out" "Skills accessing KB: 2"
assert_contains "T2: summary counts unread mapped files" "$out" "Unread mapped KB files: 2"
assert_contains "T2: summary counts unobserved mapped files" "$out" "Unobserved mapped KB files: 1"
assert_contains "T2: report records malformed lines skipped" "$body" "Malformed lines skipped: 5"
assert_contains "T2: top files sorted by event count" "$body" "workspace/kb/projects/a.md"
assert_contains "T2: source breakdown includes search results" "$body" "search-result"
assert_contains "T2: unread search-only file is listed" "$body" "workspace/kb/general/b.sql"
assert_contains "T2: unobserved mapped file is listed" "$body" "workspace/kb/ops/unused.md"
assert_contains "T2: report explains unread versus unobserved semantics" "$body" "absence of a read event means unread, while absence of any event means unobserved"
assert_not_contains "T2: old event outside window is excluded" "$body" "workspace/kb/projects/old.md"
assert_not_contains "T2: path inside a multi-line domain-map comment is not mapped" "$body" "workspace/kb/projects/<name>.md"
assert_not_contains "T2: path inside a single-line domain-map comment is not mapped" "$body" "workspace/kb/ops/single-comment.md"

# ── T3: maintenance sweeps are kept apart from consumer use ──────────────────
cat > "$FIXTURE/workspace/stats/kb-usage.jsonl" <<'EOF'
{"ts":"2026-11-14T00:00:00Z","skill":"kb-review","file":"workspace/kb/ops/unused.md","access":"read","source":"read-hook","session":"m1"}
{"ts":"2026-11-14T01:00:00Z","skill":"kb-review","file":"workspace/kb/projects/a.md","access":"read","source":"read-hook","session":"m1"}
{"ts":"2026-11-14T02:00:00Z","skill":"fsd","file":"workspace/kb/projects/a.md","access":"read","source":"read-hook","session":"c1","chars":1200}
{"ts":"2026-08-01T00:00:00Z","skill":"design","file":"workspace/kb/general/b.sql","access":"read","source":"bash-hook","session":"c2"}
{"ts":"2026-11-14T03:00:00Z","skill":"design","file":"workspace/kb/projects/a.md","access":"search-result","source":"grep-hook","session":"c3"}
EOF

report="$FIXTURE/workspace/stats/kb-usage-all.md"
out=$(NASE_ROOT="$FIXTURE" python3 "$SCRIPT" --window all --top 5 --now 2026-11-15T12:00:00Z --output "$report" 2>&1)
body=$(cat "$report" 2>/dev/null)
assert_contains "T3: grep-hook and bash-hook events are accepted" "$body" "grep-hook"
assert_not_contains "T3: new sources are not counted as malformed" "$body" "Malformed lines skipped: 1"
assert_contains "T3: consumer reads leave out maintenance skills" "$body" "Consumer reads (maintenance skills excluded): 2"
assert_contains "T3: a file only a maintenance skill read counts as never read" "$out" "Mapped KB files never read by a consumer: 1"
assert_contains "T3: the maintenance-only file is listed" "$body" "\`workspace/kb/ops/unused.md\`"
assert_contains "T3: files with no recent consumer event are counted" "$body" "no consumer event in the last 60 days: 2"
assert_contains "T3: idle section lists the old consumer file" "$body" "## Mapped KB Files Idle For 60 Days"
assert_contains "T3: characters loaded by Read are reported" "$body" "| \`workspace/kb/projects/a.md\` | 1200 | 1 |"

out=$(NASE_ROOT="$FIXTURE" python3 "$SCRIPT" --window 30 --top 5 --now 2026-11-15T12:00:00Z --output "$report" --verbose 2>&1)
assert_contains "T3: a short window says idle is not applicable" "$out" "n/a (window or ledger is shorter)"
assert_not_contains "T3: a short window has no idle section" "$out" "## Mapped KB Files Idle For"

# A ledger that began less than 60 days ago cannot say a file was idle for 60 days.
out=$(NASE_ROOT="$FIXTURE" python3 "$SCRIPT" --window all --top 5 --now 2026-08-20T12:00:00Z --output "$report" --verbose 2>&1)
assert_contains "T3: a young ledger says idle is not applicable" "$out" "n/a (window or ledger is shorter)"
assert_not_contains "T3: a young ledger has no idle section" "$out" "## Mapped KB Files Idle For"

# T4: discovery, maintenance and explicit reads of different sections in one file.
export NASE_ROOT="$FIXTURE"
ledger="$FIXTURE/workspace/stats/kb-usage.jsonl"
: > "$ledger"
file="$FIXTURE/workspace/kb/projects/a.md"
printf '# A\n## Retry policy\nDo not log the body.\n## Other\nOther body.\n' > "$file"
logger="$ROOT/.claude/scripts/kb-usage-log.py"
section="$ROOT/.claude/scripts/kb-section.py"
python3 "$logger" record --file "$file" --skill fsd --access search-result --source kb-search --section Other
python3 "$logger" record --file "$file" --skill kb-review --access section-read --source kb-section --section Sweep
python3 "$section" outline "$file" >/dev/null
python3 "$section" get "$file" Missing 2>/dev/null && fail_msg "missing heading succeeded"
python3 "$section" get "$file" Retry >/dev/null || fail_msg "section read failed"
assert_not_contains "T4: no body text in telemetry" "$(cat "$ledger")" "Do not log"
body=$(python3 "$SCRIPT" --window all --output "$report" --verbose)
assert_contains "T4: only successful consumer get counted" "$body" "Consumer section reads: 1"
assert_contains "T4: resolved heading recorded" "$body" "| Retry policy | 1 |"
assert_not_contains "T4: search hits are not reads" "$body" "| Other |"
assert_not_contains "T4: maintenance is excluded" "$body" "| Sweep |"
assert_contains "T4: explicit reads reach file coverage" "$body" "Mapped KB files never read by a consumer: 2"
assert_contains "T4: no duplicate file counts" "$body" "Consumer reads (maintenance skills excluded): 0"
assert_contains "T4: outline and failed reads ignored" "$body" "Events: 3"

total=$((pass + fail))
printf '\n%d/%d assertions passed\n' "$pass" "$total"

if [ "$fail" -gt 0 ]; then
  exit 1
fi
exit 0
