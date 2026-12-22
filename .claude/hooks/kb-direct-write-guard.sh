#!/usr/bin/env bash
# PreToolUse guard: block Edit, Write and MultiEdit calls that add a KB admission violation
# to a file under workspace/kb/. Rule and exit codes: kb-direct-write-check.py.
# Fails open on infrastructure problems. Escape hatch: NASE_KB_DIRECT_WRITE_GUARD=0.
set -uo pipefail

[ "${NASE_KB_DIRECT_WRITE_GUARD:-1}" = "0" ] && exit 0

CHECK="$(dirname "${BASH_SOURCE[0]}")/../scripts/kb-direct-write-check.py"

command -v python3 >/dev/null 2>&1 || exit 0
[ -r "$CHECK" ] || exit 0

payload=$(cat)
# Same fast path as daily-log-format-guard.sh: a JSON-escaped file_path goes to the
# checker too, which makes the real decision.
KB_PATH_KEY='"file_path"[[:space:]]*:[[:space:]]*"[^"]*workspace[/\\]+kb[/\\]'
# shellcheck disable=SC1003 # a regex for one literal backslash, not an escaped quote
KB_PATH_ESCAPED_KEY='"file_path"[[:space:]]*:[[:space:]]*"[^"]*\\'
[[ $payload =~ $KB_PATH_KEY || $payload =~ $KB_PATH_ESCAPED_KEY || $payload != \{* ]] || exit 0

printf '%s' "$payload" | python3 "$CHECK"
