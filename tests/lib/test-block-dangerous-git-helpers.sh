#!/usr/bin/env bash
# Setup shared by test-block-dangerous-git.sh and test-block-dangerous-git-shells.sh.
# Source it after ROOT is set.

HOOK="$ROOT/.claude/hooks/block-dangerous-git.sh"

if [[ ! -x "$HOOK" ]]; then
  printf 'FATAL: hook not found or not executable: %s\n' "$HOOK" >&2
  exit 1
fi

fail=0
pass=0

test_case() {
  local desc="$1" cmd="$2" expect="$3"
  local rc out
  out=$(printf '{"tool_input":{"command":%s}}' "$(printf '%s' "$cmd" | jq -Rs .)" | bash "$HOOK" 2>&1)
  rc=$?
  if [[ "$expect" == "block" && "$rc" == "2" ]] || [[ "$expect" == "allow" && "$rc" == "0" ]]; then
    printf 'PASS  [%s] %-30s rc=%s\n' "$expect" "$desc" "$rc"
    pass=$((pass+1))
  else
    printf 'FAIL  [%s] %-30s rc=%s\n      out: %s\n' "$expect" "$desc" "$rc" "$out"
    fail=$((fail+1))
  fi
}

test_case_in_dir() {
  local desc="$1" cmd="$2" expect="$3" workdir="$4"
  local rc out
  out=$(printf '{"tool_input":{"command":%s}}' "$(printf '%s' "$cmd" | jq -Rs .)" | (cd "$workdir" && bash "$HOOK") 2>&1)
  rc=$?
  if [[ "$expect" == "block" && "$rc" == "2" ]] || [[ "$expect" == "allow" && "$rc" == "0" ]]; then
    printf 'PASS  [%s] %-30s rc=%s\n' "$expect" "$desc" "$rc"
    pass=$((pass+1))
  else
    printf 'FAIL  [%s] %-30s rc=%s\n      out: %s\n' "$expect" "$desc" "$rc" "$out"
    fail=$((fail+1))
  fi
}

# Same as test_case, with the tool name a PowerShell call carries.
test_case_tool() {
  local tool="$1" desc="$2" cmd="$3" expect="$4" workdir="${5:-.}"
  local rc out
  out=$(jq -cn --arg tool "$tool" --arg cmd "$cmd" '{tool_name:$tool,tool_input:{command:$cmd}}' \
    | (cd "$workdir" && bash "$HOOK") 2>&1)
  rc=$?
  if [[ "$expect" == "block" && "$rc" == "2" ]] || [[ "$expect" == "allow" && "$rc" == "0" ]]; then
    printf 'PASS  [%s] %-30s rc=%s\n' "$expect" "$desc" "$rc"
    pass=$((pass+1))
  else
    printf 'FAIL  [%s] %-30s rc=%s\n      out: %s\n' "$expect" "$desc" "$rc" "$out"
    fail=$((fail+1))
  fi
}

make_git_repo_on_branch() {
  local branch="$1" dir
  dir=$(mktemp -d)
  git init -q "$dir"
  git -C "$dir" checkout -q -b "$branch"
  printf '%s\n' "$dir"
}

MAIN_REPO=$(make_git_repo_on_branch main)
RELEASE_REPO=$(make_git_repo_on_branch release/sprint-29)
FEATURE_REPO=$(make_git_repo_on_branch feat/user-avatar)
trap 'rm -rf "$MAIN_REPO" "$RELEASE_REPO" "$FEATURE_REPO"' EXIT
