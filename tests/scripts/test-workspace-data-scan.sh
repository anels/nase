#!/usr/bin/env bash
# Regression tests for .claude/scripts/workspace-data-scan.py.

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
SCRIPT="$ROOT/.claude/scripts/workspace-data-scan.py"

pass=0
fail=0

assert_cmd() {
  local desc="$1"
  shift
  if "$@"; then
    printf 'PASS  %s\n' "$desc"
    pass=$((pass + 1))
  else
    printf 'FAIL  %s\n' "$desc" >&2
    fail=$((fail + 1))
  fi
}

fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT

mkdir -p "$fixture/workspace/tasks" "$fixture/workspace/kb" "$fixture/workspace/journals" "$fixture/workspace/logs"

cat > "$fixture/workspace/context.md" <<'MD'
# Context
RepoA=/tmp/repo-a
MD

cat > "$fixture/workspace/tasks/todo.md" <<'MD'
# Todos
- [ ] Follow up on PR
MD

cat > "$fixture/workspace/kb/.domain-map.md" <<'MD'
RepoA=workspace/kb/projects/repo-a.md
MD

cat > "$fixture/workspace/tasks/lessons.md" <<'MD'
# Lessons

## workflow -- 2026-06-04 -- Out of range
Do not include this lesson.

## debugging -- 2026-06-05 -- In range
Include this lesson.

## typo -- 2026-13-45 -- Impossible date
An impossible calendar date must be skipped, not abort the payload.
MD

cat > "$fixture/workspace/journals/2026-06-05.md" <<'MD'
# Journal

## Sessions
Journal wins over log for this day.
MD

cat > "$fixture/workspace/logs/2026-06-05.md" <<'MD'
# Log

## Sessions
This fallback log should not be selected when the journal exists.
MD

{
  printf '# Log\n\n## Sessions\n'
  printf 'noise line %.0s\n' {1..80}
  printf 'decision: keep the exact source path for fallback\n'
  printf 'https://github.com/acme/widgets/pull/42\n'
  printf 'noise line %.0s\n' {1..80}
} > "$fixture/workspace/logs/2026-06-06.md"

out="$fixture/out.json"
python3 "$SCRIPT" 2026-06-05 2026-06-06 --root "$fixture" --scope range --max-day-chars 260 > "$out"

assert_cmd "filters lessons to date range" python3 - "$out" <<'PY'
import json
import sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
sections = data["workspace_state"]["lessons_md"]["matching_sections"]
assert len(sections) == 1
assert "In range" in sections[0]["header"]
assert "Out of range" not in sections[0]["content"]
PY

assert_cmd "prefers journal over same-day log" python3 - "$out" <<'PY'
import json
import sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
day = data["days"][0]
assert day["date"] == "2026-06-05"
assert day["source"] == "journal"
assert "Journal wins" in day["content"]
assert "fallback log" not in day["content"]
PY

assert_cmd "truncates long logs but keeps fallback signals" python3 - "$out" <<'PY'
import json
import sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
day = data["days"][1]
assert day["date"] == "2026-06-06"
assert day["source"] == "log"
assert day["truncated"] is True
assert day["path"] == "workspace/logs/2026-06-06.md"
assert "decision: keep the exact source path" in day["content"]
assert "https://github.com/acme/widgets/pull/42" in day["content"]
PY

day_out="$fixture/day.json"
python3 "$SCRIPT" 2026-06-05 2026-06-05 --root "$fixture" --scope day > "$day_out"

assert_cmd "day scope skips broad workspace context" python3 - "$day_out" <<'PY'
import json
import sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
assert data["scope"] == "day"
assert data["workspace_state"]["context_md"]["skipped"] is True
assert data["workspace_state"]["domain_map_md"]["skipped"] is True
assert data["workspace_state"]["context_md"]["exists"] is True
assert data["workspace_state"]["domain_map_md"]["exists"] is True
assert data["workspace_state"]["todo_md"]["exists"] is True
assert data["workspace_state"]["lessons_md"]["matching_sections"]
PY

# --- domain map sheds in order and names what it drops ----------------------
#
# The map is a routing table: a dropped row is indistinguishable from a key that
# was never mapped, so a caller reads the gap as "no KB for that repo". Prose
# sampling produced exactly that once - 1 of 89 rows returned under a boolean
# `truncated` flag. Shed the header, then the notes, and only then rows, naming
# each dropped key.

map_fixture=$(mktemp -d)
mkdir -p "$map_fixture/workspace/kb"
{
  printf '# Domain Map\n<!--\n'
  # Header comment padded past any row budget, so shedding it must come first.
  for i in $(seq 1 120); do printf 'explanatory prose line %d, not routing data\n' "$i"; done
  printf -- '-->\n\n## Projects\n\n### Group\n'
  for i in $(seq 1 40); do
    printf -- '- key-%02d \xe2\x86\x92 workspace/kb/projects/key-%02d.md [last-updated:2026-06-05] (a scope note that costs real characters)\n' "$i" "$i"
  done
} > "$map_fixture/workspace/kb/.domain-map.md"

assert_cmd "domain map sheds header and notes before rows, and names dropped keys" python3 - "$SCRIPT" "$map_fixture" <<'PYMAP'
import importlib.util
import pathlib
import sys

spec = importlib.util.spec_from_file_location("scan", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

root = pathlib.Path(sys.argv[2])
path = root / "workspace/kb/.domain-map.md"

full = mod.domain_map_payload(path, root, 10_000_000)
assert full["truncated"] is False, full
assert full["rows_total"] == 40, full["rows_total"]
assert full["rows_included"] == 40, full

# A cap that only the header overflows must cost no row and no note.
rows_only = len("\n".join(
    line for line in path.read_text().splitlines() if line.startswith("- ")
))
header_shed = mod.domain_map_payload(path, root, rows_only + 400)
assert header_shed["truncated"] is True, header_shed
assert header_shed["shed"] == ["header comment"], header_shed["shed"]
assert header_shed["rows_included"] == 40, header_shed
assert header_shed["rows_dropped"] == [], header_shed
assert "a scope note" in header_shed["content"], "notes shed too early"

# Tighter: notes go before any row does.
notes_shed = mod.domain_map_payload(path, root, 3200)
assert notes_shed["shed"] == ["header comment", "scope notes"], notes_shed["shed"]
assert notes_shed["rows_included"] == 40, notes_shed
assert notes_shed["rows_dropped"] == [], notes_shed
assert "a scope note" not in notes_shed["content"], notes_shed["content"][:200]

# Tighter still: rows go last, and each dropped key is named.
rows_shed = mod.domain_map_payload(path, root, 1200)
assert "rows" in rows_shed["shed"], rows_shed["shed"]
assert rows_shed["rows_dropped"], rows_shed
assert rows_shed["rows_included"] == 40 - len(rows_shed["rows_dropped"]), rows_shed
for key in rows_shed["rows_dropped"]:
    assert key not in rows_shed["content"], key
assert "not unmapped" in rows_shed["warning"], rows_shed["warning"]

# Sharded layout: the index lists shards, rows live in them, payload assembles both.
shard_root = root / "sharded"
kb = shard_root / "workspace/kb"
(kb / ".domain-map.d").mkdir(parents=True)
(kb / ".domain-map.md").write_text("# Domain Map\nShard: .domain-map.d/ops.md\n", encoding="utf-8")
(kb / ".domain-map.d/ops.md").write_text(
    "## Ops\n"
    "- a \u2192 workspace/kb/ops/a.md [last-updated:2026-06-05]\n"
    "- b \u2192 workspace/kb/ops/b.md [last-updated:2026-06-05]\n",
    encoding="utf-8",
)
sharded = mod.domain_map_payload(kb / ".domain-map.md", shard_root, 10_000_000)
assert sharded["rows_total"] == 2, sharded
assert sharded["rows_included"] == 2, sharded
assert "workspace/kb/ops/b.md" in sharded["content"], sharded["content"]
PYMAP

rm -rf "$map_fixture"

# The live map must fit whole at the shipped default, or every caller of the
# scan silently reads a partial KB.
if [ -f "$ROOT/workspace/kb/.domain-map.md" ]; then
  assert_cmd "live domain map fits the shipped default cap without shedding" python3 -c '
import json, sys
payload = json.load(sys.stdin)["workspace_state"]["domain_map_md"]
assert payload["truncated"] is False, (payload["chars"], payload.get("shed"), payload.get("rows_dropped"))
assert payload["rows_included"] == payload["rows_total"], payload
' < <(python3 "$SCRIPT" --root "$ROOT" 2026-01-01 2026-01-01)
else
  printf 'SKIP  live domain map not present\n'
fi

total=$((pass + fail))
printf '\n%d/%d assertions passed\n' "$pass" "$total"

if [ "$fail" -gt 0 ]; then
  exit 1
fi
exit 0
