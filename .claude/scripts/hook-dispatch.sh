#!/usr/bin/env bash
# Resolve and run one hook registered in .claude/settings.json.
#
# Centralising the root lookup here keeps the 25 hook registrations to one line
# each. Before this, each entry repeated `WORKSPACE=$(git rev-parse ...)`, which
# made a root-resolution change a 25-site edit.
#
# Usage: hook-dispatch.sh <hook-file> [args...]
#   hook-file is a basename under .claude/hooks/, e.g. stop-backup.sh.
#
# Root precedence: NASE_ROOT, then CLAUDE_PROJECT_DIR (set by Claude Code),
# then `git rev-parse --show-toplevel`. With none of them the hook is skipped
# rather than run against the wrong tree.
#
# Claude Code treats only exit code 2 as blocking. Guard hooks (see is_guard_hook)
# therefore fail closed with exit 2 when the root or the hook file is missing;
# non-guard hooks (tracking, session) keep the fail-open behaviour.
#
# Observe mode: a non-guard hook named in NASE_HOOK_OBSERVE (comma-separated)
# still runs, but its exit 2 is logged to workspace/stats/hook-observe.jsonl and
# turned into exit 0.

set -euo pipefail

if [ "$#" -lt 1 ]; then
  echo "usage: hook-dispatch.sh <hook-file> [args...]" >&2
  exit 2
fi

HOOK_NAME=$1
shift

case "$HOOK_NAME" in
  *.sh) ;;
  *) echo "hook-dispatch: expected a .sh hook name: $HOOK_NAME" >&2; exit 2 ;;
esac
case "$HOOK_NAME" in
  */*|*..*) echo "hook-dispatch: hook name may not contain a path: $HOOK_NAME" >&2; exit 2 ;;
esac

is_guard_hook() {
  case "$1" in
    block-dangerous-git.sh|jira-write-guard.sh|atlassian-generic-write-guard.sh|\
    external-cli-write-guard.sh|confluence-size-guard.sh|slack-send-guard.sh)
      return 0
      ;;
  esac
  return 1
}

ROOT=${NASE_ROOT:-${CLAUDE_PROJECT_DIR:-$(git rev-parse --show-toplevel 2>/dev/null || true)}}
if [ -z "$ROOT" ]; then
  if is_guard_hook "$HOOK_NAME"; then
    echo "hook-dispatch: cannot resolve the project root; guard $HOOK_NAME failed closed" >&2
    exit 2
  fi
  echo "hook-dispatch: cannot resolve the project root; hook skipped" >&2
  exit 0
fi

if is_guard_hook "$HOOK_NAME" && [ ! -f "$ROOT/.claude/hooks/$HOOK_NAME" ]; then
  echo "hook-dispatch: guard hook not found: $ROOT/.claude/hooks/$HOOK_NAME; failed closed" >&2
  exit 2
fi

is_observe_hook() {
  if is_guard_hook "$HOOK_NAME"; then
    return 1
  fi
  local list=${NASE_HOOK_OBSERVE:-}
  case ",${list//[[:space:]]/}," in
    *",$HOOK_NAME,"*) return 0 ;;
  esac
  return 1
}

json_escape() {
  printf '%s' "$1" | LC_ALL=C tr -c ' -~' ' ' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

# The tool input is never logged, because it can hold a secret.
log_would_block() {
  local payload=$1 reason=$2 ts tool_name="" line=""
  local log="$ROOT/workspace/stats/hook-observe.jsonl"
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  if command -v jq >/dev/null 2>&1; then
    tool_name=$(printf '%s' "$payload" | jq -r '.tool_name // empty' 2>/dev/null | tr -d '\r') || tool_name=""
    line=$(jq -cn --arg ts "$ts" --arg hook "$HOOK_NAME" --arg tool_name "$tool_name" \
      --arg reason "${reason:0:2000}" \
      '{ts: $ts, hook: $hook, tool_name: $tool_name, reason: $reason[0:300]}' | tr -d '\r') || line=""
  fi
  if [ -z "$line" ]; then
    line=$(printf '{"ts":"%s","hook":"%s","tool_name":"","reason":"%s"}' \
      "$ts" "$(json_escape "$HOOK_NAME")" "$(json_escape "${reason:0:300}")")
  fi
  mkdir -p "${log%/*}" && printf '%s\n' "$line" >>"$log"
}

export NASE_ROOT="$ROOT"
if is_observe_hook; then
  payload=$(cat; printf x)
  payload=${payload%x}
  exec 3>&1
  status=0
  reason=$(bash "$ROOT/.claude/hooks/$HOOK_NAME" "$@" 2>&1 1>&3 < <(printf '%s' "$payload")) || status=$?
  exec 3>&-
  if [ "$status" -ne 2 ]; then
    if [ -n "$reason" ]; then
      printf '%s\n' "$reason" >&2
    fi
    exit "$status"
  fi
  log_would_block "$payload" "$reason" ||
    echo "hook-dispatch: could not write the observe log for $HOOK_NAME" >&2
  exit 0
fi
exec bash "$ROOT/.claude/hooks/$HOOK_NAME" "$@"
