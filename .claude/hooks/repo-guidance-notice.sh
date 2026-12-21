#!/usr/bin/env bash
# PostToolUse, PostToolUseFailure, and PreCompact hook - tell the model which guidance files (CLAUDE.md,
# AGENTS.md, .claude/rules) apply when a call first touches a repository outside the
# workspace, because Claude Code loads those only for the directory it was started in.
#
# Never blocks. On PreCompact it forgets what was announced, because compaction removes the
# notice from the conversation. NASE_REPO_GUIDANCE=0 turns it off.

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
printf '%s' "$INPUT" | python3 "$HOOK_DIR/repo_guidance_hook.py" notice
exit 0
