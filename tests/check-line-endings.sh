#!/usr/bin/env bash
# Enforce the repository's LF policy: .gitattributes pins text files to LF on
# every checkout, and no tracked text file is CRLF or mixed in the index.
#
# Run from anywhere inside the repo:
#   bash tests/check-line-endings.sh [root]
set -uo pipefail

ROOT=${1:-$(git rev-parse --show-toplevel 2>/dev/null)}
if [ -z "$ROOT" ] || ! git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "FAIL: not a git repository: ${ROOT:-<none>}" >&2
  exit 2
fi

fail=0
attributes="$ROOT/.gitattributes"
if [ ! -f "$attributes" ]; then
  echo "FAIL: .gitattributes is missing; text files are not pinned to LF" >&2
  fail=1
elif ! grep -Eq '^[^#]*\*[[:space:]]+[^#]*eol=lf' "$attributes"; then
  echo "FAIL: .gitattributes does not pin text files to LF (expected an eol=lf rule)" >&2
  fail=1
fi

# One awk pass over the whole index. Field 1 is i/<eol>; the path is the rest.
offenders=$(git -C "$ROOT" ls-files --eol |
  awk '$1 ~ /^i\/(crlf|mixed)$/ { $1=""; $2=""; $3=""; sub(/^ +/, ""); print }')
if [ -n "$offenders" ]; then
  while IFS= read -r path; do
    echo "FAIL: tracked text file is not LF in the index: $path" >&2
  done <<< "$offenders"
  fail=1
fi

if [ "$fail" -eq 0 ]; then
  echo "OK: every tracked text file is LF in the index and .gitattributes pins LF."
fi
exit "$fail"
