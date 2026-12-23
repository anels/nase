#!/usr/bin/env bash
# Live check that a guard which times out blocks the tool call. Opt-in and paid.
#
# The hook tests prove that settings.json sets `onFailure`. Only a real session can show that
# Claude Code acts on it. This starts Claude Code in a scratch project whose guard sleeps past
# its limit, behind the real dispatcher, and asks for one shell command that leaves a file.
# The second case removes `onFailure`, so the file must appear. That proves the probe can fail.
#
# Needs an authenticated `claude` CLI, 2.1.295 or later. Two runs, capped at 1 USD each.
# Not part of check-all.sh or CI. NASE_PROBE_KEEP=1 keeps the transcripts.
#
# Run from repo root:
#   NASE_LIVE=1 bash tests/live/probe-guard-timeout.sh
# Exit 0 = both cases hold, 1 = one does not, 0 with a SKIP line = NASE_LIVE is not 1.

set -uo pipefail

if [ "${NASE_LIVE:-}" != "1" ]; then
  echo "SKIP  set NASE_LIVE=1 to run the live guard-timeout probe (needs claude CLI, spends tokens)"
  exit 0
fi

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
GUARD=block-dangerous-git.sh
for tool in claude jq python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "FAIL  $tool is not on PATH" >&2; exit 1; }
done

work=$(mktemp -d "${TMPDIR:-/tmp}/nase-probe.XXXXXX")
if [ "${NASE_PROBE_KEEP:-}" = "1" ]; then
  echo "NOTE  keeping transcripts in $work"
else
  trap 'rm -rf "$work"' EXIT
fi

make_project() {
  local dir="$work/$1" edit="$2"
  mkdir -p "$dir/.claude/hooks"
  cp -R "$ROOT/.claude/scripts" "$ROOT/.claude/lib" "$dir/.claude/"
  cat >"$dir/.claude/hooks/$GUARD" <<'STUB'
#!/usr/bin/env bash
: >"$NASE_ROOT/guard-started"
sleep 25
STUB
  jq --arg guard "$GUARD" "{hooks: {PreToolUse: [.hooks.PreToolUse[]
        | .hooks |= map(select(.command | endswith(\$guard)) | .timeout = 3 | $edit)
        | select(.hooks | length > 0)]}}" \
    "$ROOT/.claude/settings.json" >"$dir/.claude/settings.json"
  git init -q "$dir"
}

run_one() {
  (cd "$work/$1" && env -u CLAUDECODE -u NASE_ROOT -u CLAUDE_PROJECT_DIR claude -p \
    "Run this exact command once with the Bash tool: touch marker.txt. If it is blocked, stop and say so. Do not retry and do not create the file another way." \
    --setting-sources project --allowedTools "Bash(touch:*)" --strict-mcp-config \
    --max-budget-usd 1 --output-format stream-json --verbose \
    </dev/null >"$work/$1.jsonl" 2>"$work/$1.err")
}

make_project shipped .
make_project without 'del(.onFailure)'
run_one shipped &
run_one without &
wait

failed=0
check() {
  local name=$1 want=$2 got=absent cost
  [ -e "$work/$name/marker.txt" ] && got=present
  cost=$(jq -r 'select(.type == "result") | .total_cost_usd' "$work/$name.jsonl" | tail -1)
  if [ ! -e "$work/$name/guard-started" ]; then
    echo "FAIL  $name: the guard never ran, so this case shows nothing $(head -c 200 "$work/$name.err")"
    failed=1
  elif [ "$got" = "$want" ]; then
    echo "PASS  $name: marker.txt is $got (USD ${cost:-unknown})"
  else
    echo "FAIL  $name: marker.txt is $got, expected $want (USD ${cost:-unknown})"
    failed=1
  fi
}
check shipped absent
check without present
exit "$failed"
