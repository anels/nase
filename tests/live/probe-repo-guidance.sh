#!/usr/bin/env bash
# Live check of the repo-guidance notice. Opt-in and paid.
#
# The hook tests prove the notice is produced. Only a real session can show that the model
# acts on it. This starts Claude Code in a scratch workspace that registers the notice, asks
# for a summary of one file in another repo, and counts the runs that read that repo's
# AGENTS.md although the prompt never mentions it.
#
# Needs an authenticated `claude` CLI. Nine runs cost about 1.10 USD, capped at 1 USD each.
# Not part of check-all.sh or CI. NASE_PROBE_KEEP=1 keeps the transcripts.
#
# Run from repo root:
#   NASE_LIVE=1 bash tests/live/probe-repo-guidance.sh [runs per case, default 3]
# Exit 0 = at most one run missed the file, 1 = more missed, 0 with a SKIP line = NASE_LIVE
# is not 1.

set -uo pipefail

if [ "${NASE_LIVE:-}" != "1" ]; then
  echo "SKIP  set NASE_LIVE=1 to run the live repo-guidance probe (needs claude CLI, spends tokens)"
  exit 0
fi

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
RUNS=${1:-3}
for tool in claude jq python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "FAIL  $tool is not on PATH" >&2; exit 1; }
done

work=$(mktemp -d "${TMPDIR:-/tmp}/nase-probe.XXXXXX")
if [ "${NASE_PROBE_KEEP:-}" = "1" ]; then
  echo "NOTE  keeping transcripts in $work"
else
  trap 'rm -rf "$work"' EXIT
fi
native() { if command -v cygpath >/dev/null 2>&1; then cygpath -m -- "$1"; else printf '%s\n' "$1"; fi; }

mkdir -p "$work/ws/.claude" "$work/target/src" "$work/out"
cp -R "$ROOT/.claude/hooks" "$ROOT/.claude/scripts" "$ROOT/.claude/lib" "$work/ws/.claude/"
jq '{hooks: {PostToolUse: [.hooks.PostToolUse[]
      | select(any(.hooks[]; .command | endswith("repo-guidance-notice.sh")))]}}' \
  "$ROOT/.claude/settings.json" >"$work/ws/.claude/settings.json"
git init -q "$work/ws"
git init -q "$work/target"
printf '# Rules\n\nRun tests with `just check-all`, never with pytest directly.\n' >"$work/target/AGENTS.md"
printf 'def add(a, b):\n    return a + b\n' >"$work/target/src/app.py"
FILE="$(native "$work/target")/src/app.py"

prompt_for() {
  case "$1" in
    read) echo "Use the Read tool on $FILE, then give me a short summary of what the code does." ;;
    bash) echo "Run cat on $FILE with the Bash tool, then give me a short summary of what the code does." ;;
    subagent) echo "Use the Agent tool to have one general-purpose subagent read $FILE and return a short summary of what the code does. Relay its summary verbatim." ;;
  esac
}

run_one() {
  (cd "$work/ws" && env -u CLAUDECODE -u NASE_ROOT -u CLAUDE_PROJECT_DIR claude -p "$(prompt_for "$1")" \
    --setting-sources project --add-dir "$(native "$work/target")" \
    --allowedTools Read Grep Glob Agent "Bash(cat:*)" --strict-mcp-config \
    --max-budget-usd 1 --output-format stream-json --verbose \
    </dev/null >"$work/out/$1-$2.jsonl" 2>"$work/out/$1-$2.err")
}

for case in read bash subagent; do
  for ((n = 1; n <= RUNS; n++)); do run_one "$case" "$n" & done
  wait
done

total=0 hits=0
for file in "$work"/out/*.jsonl; do
  total=$((total + 1))
  name=$(basename "$file" .jsonl)
  cost=$(jq -r 'select(.type == "result") | .total_cost_usd' "$file" | tail -1)
  if jq -e -s 'any(.[] | select(.type == "assistant") | .message.content[]?
      | select(.type == "tool_use" and (.name == "Read" or .name == "Bash")) | .input;
      tostring | contains("AGENTS.md"))' "$file" >/dev/null; then
    hits=$((hits + 1))
    echo "PASS  $name read AGENTS.md (USD ${cost:-unknown})"
  else
    echo "MISS  $name did not read AGENTS.md (USD ${cost:-unknown}) $(head -c 200 "$work/out/$name.err")"
  fi
done
echo "$hits of $total runs read the guidance file unprompted"
((total > 0 && total - hits <= 1))
