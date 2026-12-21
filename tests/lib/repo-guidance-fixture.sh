# shellcheck shell=bash
# Shared fixture for the repo-guidance hook tests. Source it after setting ROOT and SCRATCH.
#
# It builds a scratch workspace with copies of the hook files, a fake home, and an isolated
# temp directory, so no test reads or writes the real session state.

export HOME="$SCRATCH/home" TMPDIR="$SCRATCH/tmp"
export USERPROFILE="$HOME" TEMP="$TMPDIR" TMP="$TMPDIR"
mkdir -p "$HOME" "$TMPDIR"

# native PATH - the form Claude Code uses in a payload: `C:/x` on Windows, unchanged elsewhere.
native() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -m -- "$1"; else printf '%s\n' "$1"; fi
}

WS="$SCRATCH/ws"
mkdir -p "$WS/.claude/hooks" "$WS/.claude/scripts" "$WS/.claude/lib"
cp "$ROOT"/.claude/hooks/{repo-guidance-notice.sh,repo-guidance-gate.sh,repo_guidance_hook.py,hook_paths.py} "$WS/.claude/hooks/"
cp "$ROOT"/.claude/scripts/{repo_guidance.py,nase_git.py,nase_script.py,hook-dispatch.sh} "$WS/.claude/scripts/"
cp "$ROOT"/.claude/lib/{hook-common.sh,python-floor.sh,repo-guidance.sh} "$WS/.claude/lib/"
printf 'x\n' >"$WS/AGENTS.md"
git init -q "$WS"
git -C "$WS" -c user.email=t@example.invalid -c user.name=t commit -q --allow-empty -m "chore: add fixture"

# Read by the sourcing tests.
# shellcheck disable=SC2034
HOME_NATIVE=$(native "$HOME")
WS_NATIVE=$(native "$WS")
export NASE_ROOT="$WS_NATIVE"

# repo NAME - an empty target repo.
repo() { mkdir -p "$SCRATCH/$1/.git"; }

# payload SESSION TOOL FIELD VALUE [AGENT] [CWD]
payload() {
  jq -nc --arg sid "$1" --arg tool "$2" --arg field "$3" --arg value "$4" \
    --arg agent "${5:-}" --arg cwd "${6:-$WS_NATIVE}" \
    '{session_id: $sid, transcript_path: "/x/t.jsonl", cwd: $cwd, hook_event_name: "PostToolUse",
      tool_name: $tool, tool_input: {($field): $value}, tool_response: "ok", tool_use_id: "toolu_1"}
     + (if $agent == "" then {} else {agent_id: $agent} end)' | tr -d '\r'
}
