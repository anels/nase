#!/usr/bin/env bash
# Validate nase template wiring, command metadata, and hook backstops.
# Usage: bash .claude/scripts/validate-workspace.sh
set -euo pipefail

NASE_ROOT="${NASE_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || true)}"
if [ -z "$NASE_ROOT" ]; then
  echo "ERROR: cannot resolve workspace root" >&2
  exit 1
fi

cd "$NASE_ROOT"

ok() {
  echo "[validate] OK: $1"
}

python3 -m json.tool .claude/settings.json >/dev/null
ok "settings.json parses"

bash -n .claude/hooks/*.sh
bash -n .claude/scripts/*.sh
ok "hook and script bash syntax"

python3 -m py_compile .claude/scripts/*.py .claude/scripts/external_write/*.py
[ -f .claude/scripts/external-write-action.py ]
ok "python helpers compile"

python3 .claude/scripts/validate_workspace.py --root .
ok "command frontmatter and /nase command references"

runtime_tmp=""

cleanup() {
  if [ -n "$runtime_tmp" ]; then
    rm -rf "$runtime_tmp"
  fi
}
trap cleanup EXIT

python3 .claude/scripts/command_catalog.py --root . --check-readme
ok "README command catalog matches command frontmatter"

python3 .claude/scripts/hook_catalog.py --check
ok "hook lifecycle and guard wiring"

runtime_tmp=$(mktemp -d)
mkdir -p "$runtime_tmp/workspace/stats"
printf '{"prompt":"/nase:today"}' \
  | NASE_ROOT="$runtime_tmp" bash .claude/hooks/track-skill-prompt.sh
grep -q '"skill":"today".*"event_type":"requested"' "$runtime_tmp/workspace/stats/skill-usage.jsonl"
before_lines=$(wc -l < "$runtime_tmp/workspace/stats/skill-usage.jsonl" | tr -d ' ')
printf '{"prompt":"what does /nase:today do?"}' \
  | NASE_ROOT="$runtime_tmp" bash .claude/hooks/track-skill-prompt.sh
after_lines=$(wc -l < "$runtime_tmp/workspace/stats/skill-usage.jsonl" | tr -d ' ')
[ "$before_lines" = "$after_lines" ]
printf '{"command_name":"nase:stats"}' \
  | NASE_ROOT="$runtime_tmp" HOOK_EVENT_NAME=UserPromptExpansion bash .claude/hooks/track-skill-prompt.sh
grep -q '"skill":"stats".*"source":"prompt-expansion".*"event_type":"activated"' "$runtime_tmp/workspace/stats/skill-usage.jsonl"
ok "slash command prompt tracking smoke check"

mkdir -p "$runtime_tmp/workspace/kb/general"
printf '# telemetry fixture\n' > "$runtime_tmp/workspace/kb/general/telemetry.md"
printf '{"prompt":"/nase:today"}' \
  | NASE_ROOT="$runtime_tmp" CLAUDE_CODE_SESSION_ID="validate-kb-usage" bash .claude/hooks/track-skill-prompt.sh
printf '{"tool_input":{"file_path":"workspace/kb/general/telemetry.md"}}' \
  | NASE_ROOT="$runtime_tmp" CLAUDE_CODE_SESSION_ID="validate-kb-usage" bash .claude/hooks/track-kb-read.sh
grep -q '"skill":"today"' "$runtime_tmp/workspace/stats/kb-usage.jsonl"
grep -q '"file":"workspace/kb/general/telemetry.md"' "$runtime_tmp/workspace/stats/kb-usage.jsonl"
ok "KB read telemetry smoke check"

python3 .claude/scripts/workspace-quality-scan.py --root . --days 30
ok "workspace quality scan completed (warn-only)"

echo "[validate] all checks passed"
