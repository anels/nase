#!/usr/bin/env bash
# PreToolUse Edit|Write|MultiEdit hook - block the first edit in a repository outside the
# workspace while its applicable guidance files are unread. It blocks at most once per
# repository for each session or subagent, and again after compaction, so it cannot trap a
# session.
#
# It protects quality, not security, so every internal failure lets the edit through.
# NASE_REPO_GUIDANCE=0 turns it off.

set -uo pipefail

[ "${NASE_REPO_GUIDANCE:-1}" = "0" ] && exit 0

HOOK_DIR=${BASH_SOURCE[0]%/*}
[ "$HOOK_DIR" != "${BASH_SOURCE[0]}" ] || HOOK_DIR=.
# shellcheck source=../lib/hook-common.sh
{ [ -r "$HOOK_DIR/../lib/hook-common.sh" ] && . "$HOOK_DIR/../lib/hook-common.sh"; } 2>/dev/null \
  || exit 0
# shellcheck source=../lib/repo-guidance.sh
{ [ -r "$HOOK_DIR/../lib/repo-guidance.sh" ] && . "$HOOK_DIR/../lib/repo-guidance.sh"; } 2>/dev/null \
  || exit 0

NASE_ROOT=$(nase_root) || exit 0
export NASE_ROOT

INPUT=$(cat)
repo_guidance_may_leave_workspace "$INPUT" "$NASE_ROOT" || exit 0
printf '%s' "$INPUT" | python3 "$HOOK_DIR/repo_guidance_hook.py" gate
# Python itself exits 2 when it cannot open the script, so a block has its own code.
[ "$?" -eq 10 ] && exit 2
exit 0
