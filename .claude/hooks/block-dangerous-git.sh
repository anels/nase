#!/usr/bin/env bash
# PreToolUse Bash hook - block dangerous git operations.
#
# The policy lives in block-dangerous-git.py (ported from the bash version that
# used to live here). This shim keeps the entry point and the fail-closed
# contract: hook-dispatch.sh, the guard list and the test suites all call this
# .sh path. The guard runs python as a child, and the fail-closed trap below
# maps every unexpected non-zero exit (a missing .py, a python crash) to 2, so
# a broken guard can never fail open.
set -euo pipefail

HOOK_DIR=${BASH_SOURCE[0]%/*}
[ "$HOOK_DIR" != "${BASH_SOURCE[0]}" ] || HOOK_DIR=.
# shellcheck source=../lib/hook-common.sh
{ [ -r "$HOOK_DIR/../lib/hook-common.sh" ] && . "$HOOK_DIR/../lib/hook-common.sh"; } 2>/dev/null \
  || { echo "BLOCKED by block-dangerous-git: hook-common.sh is missing or unreadable; failing closed." >&2; exit 2; }

nase_install_fail_closed_trap block-dangerous-git

command -v python3 >/dev/null 2>&1 || {
  echo "BLOCKED by block-dangerous-git: python3 is required; failing closed." >&2
  exit 2
}

python3 "$HOOK_DIR/block-dangerous-git.py"
