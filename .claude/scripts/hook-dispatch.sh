#!/usr/bin/env bash
# Resolve and run one hook registered in .claude/settings.json.
#
# Centralising the root lookup here keeps each hook registration to one line.
# Before this, each entry repeated `WORKSPACE=$(git rev-parse ...)`, which made
# a root-resolution change an edit at every registration.
#
# Usage: hook-dispatch.sh <hook-file> [args...]
#   hook-file is a basename under .claude/hooks/, e.g. stop-backup.sh.
#
# Root precedence: NASE_ROOT, then CLAUDE_PROJECT_DIR (set by Claude Code),
# then `git rev-parse --show-toplevel`. With none of them the hook is skipped
# rather than run against the wrong tree.
#
# Guard hooks (see is_guard_hook) fail closed with exit 2 when the root or the hook
# file is missing. Their settings.json entries also set `onFailure: "block"`, so a
# timeout, a crash, or a missing copy of this file blocks the call too. Non-guard
# hooks (tracking, session) fail open and must not set it.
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
    external-cli-write-guard.sh|confluence-size-guard.sh|slack-send-guard.sh|\
    gh-api-read-guard.sh)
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

# An interrupted restore has workspace/ moved aside, and `recover` refuses to replace a
# workspace/ that reappeared. These hooks write under it, so they wait.
if [ -e "$ROOT/.nase-restore/transaction.json" ]; then
  case "$HOOK_NAME" in
    session-start.sh)
      echo "[session-start] WARNING: an interrupted workspace restore is pending and workspace hooks are paused. Finish it first: python3 .claude/scripts/restore-workspace.py recover --root ."
      exit 0
      ;;
    stop-backup.sh|stop-todos.sh|track-*.sh|pre-compact-*.sh) exit 0 ;;
  esac
fi

HOOK_DIR=${BASH_SOURCE[0]%/*}
[ "$HOOK_DIR" != "${BASH_SOURCE[0]}" ] || HOOK_DIR=.

# The interpreter floor, checked here because every hook except a few pure-bash
# ones needs python3. A guard fails closed; anything else is skipped, matching
# the root-missing policy above.
# shellcheck source=../lib/python-floor.sh
{ [ -r "$HOOK_DIR/../lib/python-floor.sh" ] \
  && . "$HOOK_DIR/../lib/python-floor.sh"; } 2>/dev/null || true
if command -v nase_python_floor_check >/dev/null 2>&1; then
  if ! nase_python_floor_check "$HOOK_NAME"; then
    if is_guard_hook "$HOOK_NAME"; then
      exit 2
    fi
    exit 0
  fi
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

# Neither stderr nor the tool input is logged, because either can hold a secret.
# The two ids let the user find the call in the local transcript.
log_would_block() {
  local payload=$1 ts line=""
  local log="$ROOT/workspace/stats/hook-observe.jsonl"
  # A pending restore must not find a new workspace/, so this log waits like the hooks above.
  [ ! -e "$ROOT/.nase-restore/transaction.json" ] || return 0
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  if command -v jq >/dev/null 2>&1; then
    line=$(printf '%s' "$payload" | jq -c --arg ts "$ts" --arg hook "$HOOK_NAME" \
      '{ts: $ts, hook: $hook, tool_name: (.tool_name // ""),
        session_id: (.session_id // ""), tool_use_id: (.tool_use_id // "")}' \
      2>/dev/null | tr -d '\r') || line=""
  fi
  if [ -z "$line" ]; then
    line=$(printf '{"ts":"%s","hook":"%s","tool_name":"","session_id":"","tool_use_id":""}' \
      "$ts" "$(json_escape "$HOOK_NAME")")
  fi
  { mkdir -p "${log%/*}" && printf '%s\n' "$line" >>"$log"; } 2>/dev/null
}

export NASE_ROOT="$ROOT"
if is_observe_hook; then
  payload=$(cat; printf x)
  payload=${payload%x}
  exec 3>&1
  # The trailing x keeps the final newlines that $(...) would strip from stderr.
  set +e
  captured=$(
    bash "$ROOT/.claude/hooks/$HOOK_NAME" "$@" 2>&1 1>&3 < <(printf '%s' "$payload")
    code=$?
    printf x
    exit "$code"
  )
  status=$?
  set -e
  exec 3>&-
  if [ "$status" -ne 2 ]; then
    printf '%s' "${captured%x}" >&2
    exit "$status"
  fi
  log_would_block "$payload" ||
    echo "hook-dispatch: could not write the observe log for $HOOK_NAME" >&2
  exit 0
fi
exec bash "$ROOT/.claude/hooks/$HOOK_NAME" "$@"
