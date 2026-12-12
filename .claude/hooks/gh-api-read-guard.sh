#!/usr/bin/env bash
# PreToolUse Bash guard: a `gh api` call that carries a write flag must say so.
#
# The read rule in CLAUDE.md is enforced here instead of prose: `gh api` with
# -f/-F/--field/--raw-field/--input defaults to POST, so an undeclared write
# rides in as a "read". Deny a write flag that has no explicit --method, and a
# GET that carries one. Declared mutations still go through the external-write
# manifest gate; this guard only stops the disguised ones.
#
# The verdict lives in `gh_api_declaration_problem` (external_write/classification.py),
# which reads the command with the same parser as external-cli-write-guard.
set -euo pipefail

HOOK_DIR=${BASH_SOURCE[0]%/*}
[ "$HOOK_DIR" != "${BASH_SOURCE[0]}" ] || HOOK_DIR=.
# shellcheck source=../lib/hook-common.sh
{ [ -r "$HOOK_DIR/../lib/hook-common.sh" ] && . "$HOOK_DIR/../lib/hook-common.sh"; } 2>/dev/null \
  || { echo "BLOCKED by gh-api-read-guard: hook-common.sh is missing or unreadable; failing closed." >&2; exit 2; }

nase_install_fail_closed_trap gh-api-read-guard

nase_require python3 \
  || { echo "BLOCKED by gh-api-read-guard: python3 is required to inspect gh api calls; failing closed." >&2; exit 2; }

GUARD_RC=0
python3 "$HOOK_DIR/../scripts/external-write-action.py" guard --hook-payload --gh-api-declaration || GUARD_RC=$?
case "$GUARD_RC" in
  0) ;;
  10) exit 2 ;;
  *) echo "BLOCKED by gh-api-read-guard: could not inspect this command (exit $GUARD_RC); failing closed." >&2; exit 2 ;;
esac
