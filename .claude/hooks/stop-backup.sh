#!/usr/bin/env bash
# SessionEnd hook entry point - the backup logic lives in stop-backup.py.
#
# This shim keeps the contract hook-dispatch.sh, settings.json and the test
# suites rely on (the .sh path), handles --detach, then execs the Python body.
set -uo pipefail

HOOK_DIR=${BASH_SOURCE[0]%/*}
[ "$HOOK_DIR" != "${BASH_SOURCE[0]}" ] || HOOK_DIR=.

# Resolve the workspace root in bash: on Windows a PATH wrapper for git may be a
# shell script that bash can run and a Python subprocess cannot. Python reads
# NASE_ROOT first and only falls back to `git` when it is unset.
{ [ -r "$HOOK_DIR/../lib/hook-common.sh" ] && . "$HOOK_DIR/../lib/hook-common.sh"; } 2>/dev/null || true
if [ -z "${NASE_ROOT:-}" ] && command -v nase_root >/dev/null 2>&1; then
  NASE_ROOT=$(nase_root) || NASE_ROOT=""
  export NASE_ROOT
fi

# SessionEnd cancels its hooks after at most 60s, whatever their `timeout` says,
# and a large workspace takes longer. Without Python the detach is skipped and
# the run continues in the foreground.
if [ "${1:-}" = "--detach" ]; then
  detach_python=$(command -v python3 2>/dev/null || command -v python 2>/dev/null || true)
  if [ -n "$detach_python" ] \
    && "$detach_python" "$HOOK_DIR/../scripts/detach-run.py" "$BASH" "${BASH_SOURCE[0]}"; then
    exit 0
  fi
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "[stop-backup] ERROR: python3 is required; backup skipped" >&2
  # The Python body owns .backup-status; without it the skip would be invisible.
  if [ -n "${NASE_ROOT:-}" ] && [ ! -e "$NASE_ROOT/.nase-restore/transaction.json" ] \
    && mkdir -p "$NASE_ROOT/workspace/logs" 2>/dev/null; then
    printf '%s [ERROR] python3 is required; backup skipped\n' "$(date +%Y-%m-%dT%H:%M:%S)" \
      >>"$NASE_ROOT/workspace/logs/.backup-status" 2>/dev/null || true
  fi
  exit 0
fi
if [ ! -r "$HOOK_DIR/stop-backup.py" ]; then
  echo "[stop-backup] ERROR: stop-backup.py is missing; backup skipped" >&2
  exit 0
fi
# The Python body spawns helper scripts through bash. On Windows, CreateProcess
# finds System32\bash.exe (the WSL launcher) before Git Bash, so hand it the
# interpreter this shim is already running under.
if command -v cygpath >/dev/null 2>&1; then
  NASE_BASH=$(cygpath -w "$BASH" 2>/dev/null || printf '%s' "$BASH")
else
  NASE_BASH=$BASH
fi
export NASE_BASH
exec python3 "$HOOK_DIR/stop-backup.py"
