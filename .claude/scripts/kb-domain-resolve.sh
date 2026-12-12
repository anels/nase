#!/usr/bin/env bash
# kb-domain-resolve.sh — Resolve a repo name or domain key to its KB file path
#
# Usage: bash .claude/scripts/kb-domain-resolve.sh <repo-name-or-domain-key>
# Output (stdout): relative path to KB file, e.g. workspace/kb/projects/platform-monitoring.md
# Exit 0: found; Exit 1: not found (error on stderr)
#
# Examples:
#   bash .claude/scripts/kb-domain-resolve.sh "Platform-Monitoring"
#   bash .claude/scripts/kb-domain-resolve.sh "platform-monitoring"
#   bash .claude/scripts/kb-domain-resolve.sh "SRE"

set -euo pipefail

INPUT="${1:?Usage: kb-domain-resolve.sh <repo-name-or-domain-key>}"
DOMAIN_MAP="workspace/kb/.domain-map.md"
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

log_kb_resolve() {
  local file_path="$1"
  command -v python3 >/dev/null 2>&1 || return 0
  local args=(record --file "$file_path" --access resolve --source kb-domain-resolve)
  # No --session: kb-usage-log.py reads the session id from the environment
  # itself (CLAUDE_CODE_SESSION_ID first), so the chain lives in one place.
  python3 "$SCRIPT_DIR/kb-usage-log.py" "${args[@]}" >/dev/null 2>&1 || true
}

if [ ! -f "$DOMAIN_MAP" ]; then
  echo "ERROR: $DOMAIN_MAP not found — is this running from the nase workspace root?" >&2
  exit 1
fi


# Row matching lives in nase_domain_map.py (resolve): it owns the row shape and
# reads the index plus shards, so this script cannot drift from the other readers.
if ! KB_PATH=$(python3 "$SCRIPT_DIR/nase_domain_map.py" resolve "$INPUT" --map "$DOMAIN_MAP"); then
  echo "Hint: run /nase:onboard to register this repo, or check the domain map at ${DOMAIN_MAP}" >&2
  exit 1
fi


if [[ "$KB_PATH" != workspace/* ]]; then
  KB_PATH="workspace/${KB_PATH}"
fi

if [ ! -f "$KB_PATH" ]; then
  echo "ERROR: Domain '${INPUT}' maps to '${KB_PATH}' but file does not exist" >&2
  echo "Hint: run /nase:onboard to regenerate the KB file" >&2
  exit 1
fi

log_kb_resolve "$KB_PATH"
echo "$KB_PATH"
