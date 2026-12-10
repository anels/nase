#!/usr/bin/env bash
# PreToolUse Bash guard: a `gh api` call that carries a write flag must say so.
#
# The read rule in CLAUDE.md is enforced here instead of prose: `gh api` with
# -f/-F/--field/--raw-field/--input defaults to POST, so an undeclared write
# rides in as a "read". Deny a write flag that has no explicit --method, and a
# GET that carries one. Declared mutations still go through the external-write
# manifest gate; this guard only stops the disguised ones.
set -euo pipefail

HOOK_DIR=${BASH_SOURCE[0]%/*}
[ "$HOOK_DIR" != "${BASH_SOURCE[0]}" ] || HOOK_DIR=.
# shellcheck source=../lib/hook-common.sh
{ [ -r "$HOOK_DIR/../lib/hook-common.sh" ] && . "$HOOK_DIR/../lib/hook-common.sh"; } 2>/dev/null \
  || { echo "BLOCKED by gh-api-read-guard: hook-common.sh is missing or unreadable; failing closed." >&2; exit 2; }

nase_install_fail_closed_trap gh-api-read-guard

nase_require python3 \
  || { echo "BLOCKED by gh-api-read-guard: python3 is required to inspect gh api calls; failing closed." >&2; exit 2; }

# `python3 -` would eat the hook payload as the script text; capture stdin first
# and hand the JSON over as an argument.
payload=$(cat)
python3 - "$payload" <<'PY'
import json, re, sys

try:
    payload = json.loads(sys.argv[1])
except Exception:
    print("BLOCKED by gh-api-read-guard: unreadable hook payload; failing closed.", file=sys.stderr)
    sys.exit(2)
if payload.get("tool_name") not in {"Bash", "Monitor", "PowerShell"}:
    sys.exit(0)
command = str((payload.get("tool_input") or {}).get("command", "") or "")
if not re.search(r"(?:^|[\s;&|(])(?:\S*/)?gh\s+api\b", command):
    sys.exit(0)
write_flag = (
    # `-fkey=value` and `-Fkey=value` are the attached shorthand forms.
    # A combined short group may hide the field flag: -sfbody=x is a write.
    re.search(r"(?:^|\s)-[a-z]*[fF](?:$|\s|[^\s-])", command)
    or re.search(r"(?:^|\s)--(?:raw-)?field(?:=|\s)", command)
    or re.search(r"(?:^|\s)--input(?:=|\s)", command)
)
if not write_flag:
    sys.exit(0)
method = (
    re.search(r"(?:^|\s)-X\s*(\S+)", command, re.I)
    or re.search(r"(?:^|\s)--method(?:=|\s+)(\S+)", command, re.I)
)
if method is None:
    print(
        "BLOCKED by gh-api-read-guard: `gh api` with a write flag must declare "
        "--method; reads use -X GET, and writes go through the external-write manifest.",
        file=sys.stderr,
    )
    sys.exit(2)
if (method.group(1) or "").upper() == "GET":
    print(
        "BLOCKED by gh-api-read-guard: a GET that carries a write flag contradicts itself.",
        file=sys.stderr,
    )
    sys.exit(2)
sys.exit(0)
PY
