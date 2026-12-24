#!/usr/bin/env bash
# Regression tests for Claude-native lifecycle hook telemetry.

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
FIXTURE=$(mktemp -d)
trap 'rm -rf "$FIXTURE"' EXIT

pass=0
fail=0

pass_msg() {
  pass=$((pass + 1))
  printf 'PASS  %s\n' "$1"
}

fail_msg() {
  fail=$((fail + 1))
  printf 'FAIL  %s\n' "$1" >&2
}

assert_jq() {
  local desc="$1" file="$2" expr="$3"
  if [ -f "$file" ] && jq -e "$expr" "$file" >/dev/null 2>&1; then
    pass_msg "$desc"
  else
    fail_msg "$desc"
    [ -f "$file" ] && cat "$file" >&2
  fi
}

mkdir -p "$FIXTURE/workspace/stats"

printf '{"command_name":"nase:fsd"}' \
  | NASE_ROOT="$FIXTURE" HOOK_EVENT_NAME=UserPromptExpansion \
    bash "$ROOT/.claude/hooks/track-skill-prompt.sh" >/dev/null 2>&1

skill_log="$FIXTURE/workspace/stats/skill-usage.jsonl"
assert_jq "UserPromptExpansion records prompt-expansion source" "$skill_log" \
  'select(.skill == "fsd" and .source == "prompt-expansion" and .event_type == "activated")'

before_count=$(wc -l < "$skill_log" | tr -d ' ')
printf '{"prompt":"nase:fsd is just text"}' \
  | NASE_ROOT="$FIXTURE" HOOK_EVENT_NAME=UserPromptSubmit \
    bash "$ROOT/.claude/hooks/track-skill-prompt.sh" >/dev/null 2>&1
after_count=$(wc -l < "$skill_log" | tr -d ' ')
if [ "$before_count" = "$after_count" ]; then
  pass_msg "UserPromptSubmit requires slash command syntax"
else
  fail_msg "UserPromptSubmit requires slash command syntax"
fi

printf '{"tool_input":{"skill":"nase:fsd"},"tool_response":{}}' \
  | NASE_ROOT="$FIXTURE" bash "$ROOT/.claude/hooks/track-skill.sh" >/dev/null 2>&1
count=$(jq -s '[.[] | select(.skill == "fsd")] | length' "$skill_log" 2>/dev/null || echo 0)
if [ "$count" = "2" ] && jq -e 'select(.skill == "fsd" and .event_type == "tool_succeeded" and .source == "skill-hook")' "$skill_log" >/dev/null; then
  pass_msg "PostToolUse:Skill records a separate tool outcome"
else
  fail_msg "PostToolUse:Skill records a separate tool outcome (got $count)"
fi

fake_bearer="Bear""er redaction-test-token"
fake_secret_assignment="token""=""redaction-test-secret"
long_error="$fake_bearer $fake_secret_assignment $(printf 'x%.0s' {1..700})"
printf '{"tool_name":"Bash","error":"%s","duration_ms":12}' "$long_error" \
  | NASE_ROOT="$FIXTURE" HOOK_EVENT_NAME=PostToolUseFailure \
    bash "$ROOT/.claude/hooks/track-tool-failure.sh" >/dev/null 2>&1
assert_jq "PostToolUseFailure writes bounded tool failure" "$FIXTURE/workspace/stats/tool-failures.jsonl" \
  'select(.event == "PostToolUseFailure" and .tool == "Bash" and .status == "failure" and (.error | length) <= 503 and (.error | contains("redaction-test-secret") | not) and (.error | contains("[REDACTED_SECRET]")))'

printf '{"agent_type":"reviewer","agent_transcript_path":"/tmp/agent.jsonl","last_assistant_message":"done"}' \
  | NASE_ROOT="$FIXTURE" HOOK_EVENT_NAME=SubagentStop \
    bash "$ROOT/.claude/hooks/track-subagent.sh" >/dev/null 2>&1
assert_jq "SubagentStop writes subagent summary" "$FIXTURE/workspace/stats/subagent-usage.jsonl" \
  'select(.event == "SubagentStop" and .agent == "reviewer" and .message_chars == 4 and has("message_preview") | not)'

printf '{"error":"rate limit %s","error_details":"too many requests %s","last_assistant_message":"retry later"}' "$fake_secret_assignment" "$fake_bearer" \
  | NASE_ROOT="$FIXTURE" HOOK_EVENT_NAME=StopFailure \
    bash "$ROOT/.claude/hooks/track-session-failure.sh" >/dev/null 2>&1
assert_jq "StopFailure writes session failure summary" "$FIXTURE/workspace/stats/session-failures.jsonl" \
  'select(.event == "StopFailure" and (.error | contains("redaction-test-secret") | not) and (.error_details | contains("redaction-test-token") | not) and .last_assistant_chars == 11 and has("last_assistant_preview") | not)'

printf '{"session_id":"absent-fields"}' \
  | NASE_ROOT="$FIXTURE" HOOK_EVENT_NAME=StopFailure \
    bash "$ROOT/.claude/hooks/track-session-failure.sh" >/dev/null 2>&1
assert_jq "StopFailure logs an absent error as empty, not the string null" "$FIXTURE/workspace/stats/session-failures.jsonl" \
  'select(.session == "absent-fields" and .error == "" and .error_details == "")'

printf '{"session_id":"absent-fields","tool_name":"Bash"}' \
  | NASE_ROOT="$FIXTURE" HOOK_EVENT_NAME=PostToolUseFailure \
    bash "$ROOT/.claude/hooks/track-tool-failure.sh" >/dev/null 2>&1
assert_jq "PostToolUseFailure logs an absent error as empty, not the string null" "$FIXTURE/workspace/stats/tool-failures.jsonl" \
  'select(.session == "absent-fields" and .error == "")'

# Slack write tools beyond send must be gated by the guard and by settings.json wiring.
settings="$ROOT/.claude/settings.json"
slack_write_tools="slack_send_message slack_schedule_message slack_add_reaction slack_create_conversation slack_add_list_record slack_update_list_record slack_add_list_comment slack_update_list_comment slack_create_list slack_update_list"
slack_conditional_tools="slack_complete_file_upload"
slack_allowed_tools="slack_create_canvas slack_update_canvas slack_send_message_draft slack_read_channel slack_get_file_upload_url slack_read_list slack_get_reactions slack_search_users"
slack_matcher=$(jq -r '[.hooks.PreToolUse[] | select(.hooks[].command | contains("slack-send-guard.sh")) | .matcher] | first // ""' "$settings")
for t in $slack_write_tools; do
  full="mcp__plugin_slack_slack__$t"
  if grep -Eq "$slack_matcher" <<<"$full"; then
    pass_msg "settings matcher covers $t"
  else
    fail_msg "settings matcher covers $t"
  fi
  out=$(printf '{"tool_name":"%s","tool_input":{}}' "$full" | bash "$ROOT/.claude/hooks/slack-send-guard.sh" 2>&1)
  rc=$?
  if [ "$rc" -eq 2 ] && [[ "$out" == *"BLOCKED by slack-send-guard"* ]]; then
    pass_msg "slack-send-guard blocks $t"
  else
    fail_msg "slack-send-guard blocks $t (rc=$rc)"
  fi
done
for t in $slack_conditional_tools; do
  full="mcp__plugin_slack_slack__$t"
  if grep -Eq "$slack_matcher" <<<"$full"; then
    pass_msg "settings matcher covers $t"
  else
    fail_msg "settings matcher covers $t"
  fi
  out=$(printf '{"tool_name":"%s","tool_input":{"channel_id":"C0TEST"}}' "$full" | bash "$ROOT/.claude/hooks/slack-send-guard.sh" 2>&1)
  rc=$?
  if [ "$rc" -eq 2 ] && [[ "$out" == *"BLOCKED by slack-send-guard"* ]]; then
    pass_msg "slack-send-guard blocks $t with a channel_id"
  else
    fail_msg "slack-send-guard blocks $t with a channel_id (rc=$rc)"
  fi
  printf '{"tool_name":"%s","tool_input":{"file_id":"F0TEST"}}' "$full" \
    | bash "$ROOT/.claude/hooks/slack-send-guard.sh" >/dev/null 2>&1
  rc=$?
  if [ "$rc" -eq 0 ]; then
    pass_msg "slack-send-guard allows $t without channel_id"
  else
    fail_msg "slack-send-guard allows $t without channel_id (rc=$rc)"
  fi
  printf '{"tool_name":"%s","tool_input":"not-an-object"}' "$full" \
    | bash "$ROOT/.claude/hooks/slack-send-guard.sh" >/dev/null 2>&1
  rc=$?
  if [ "$rc" -eq 2 ]; then
    pass_msg "slack-send-guard blocks $t when tool_input cannot be read"
  else
    fail_msg "slack-send-guard blocks $t when tool_input cannot be read (rc=$rc)"
  fi
done
for t in $slack_allowed_tools; do
  full="mcp__plugin_slack_slack__$t"
  if grep -Eq "$slack_matcher" <<<"$full"; then
    fail_msg "settings matcher leaves $t alone"
  else
    pass_msg "settings matcher leaves $t alone"
  fi
  printf '{"tool_name":"%s","tool_input":{}}' "$full" | bash "$ROOT/.claude/hooks/slack-send-guard.sh" >/dev/null 2>&1
  rc=$?
  if [ "$rc" -eq 0 ]; then pass_msg "slack-send-guard allows $t"; else fail_msg "slack-send-guard allows $t (rc=$rc)"; fi
done

for hook in post-edit-shellcheck.sh post-edit-ruff.sh; do
  post_matcher=$(jq -r --arg h "$hook" '[.hooks.PostToolUse[] | select(.hooks[].command | contains($h)) | .matcher] | first // ""' "$settings")
  if grep -Eq "^($post_matcher)$" <<<'MultiEdit'; then
    pass_msg "PostToolUse $hook matches MultiEdit"
  else
    fail_msg "PostToolUse $hook matches MultiEdit (matcher '$post_matcher')"
  fi
done
if jq empty "$settings" 2>/dev/null; then pass_msg "settings.json is valid JSON"; else fail_msg "settings.json is valid JSON"; fi

# A hook with no timeout runs until the harness default, so a hung guard or tracker stalls the session.
untimed=$(jq -r '[.hooks | to_entries[] | .key as $ev | .value[] | .hooks[]
  | select(((.timeout // null) | type) != "number" or .timeout <= 0)
  | "\($ev): \(.command | split(" ") | last)"] | join(", ")' "$settings" 2>/dev/null)
if [ -z "$untimed" ]; then
  pass_msg "every registered hook has a positive numeric timeout"
else
  fail_msg "every registered hook has a positive numeric timeout (missing: $untimed)"
fi

# Claude Code runs the tool call when a hook times out or cannot start, unless the entry
# sets onFailure to "block". Every guard entry needs it, and no other hook may have it.
guards=$(sed -n '/^is_guard_hook() {/,/^}/p' "$ROOT/.claude/scripts/hook-dispatch.sh" |
  grep -oE '[a-z-]+\.sh' | sort)
blocking=$(jq -r '.hooks[][].hooks[] | select(.onFailure == "block")
  | .command | split(" ") | last' "$settings" | tr -d '\r' | sort -u)
lacking=$(jq -r '.hooks[][].hooks[] | select(.onFailure != "block")
  | .command | split(" ") | last' "$settings" | tr -d '\r' | sort -u)
unprotected=$(comm -12 <(printf '%s\n' "$guards") <(printf '%s\n' "$lacking") | paste -sd ' ' -)
if [ -n "$guards" ] && [ -z "$unprotected" ]; then
  pass_msg "every guard entry sets onFailure to block"
else
  fail_msg "every guard entry sets onFailure to block (missing: ${unprotected:-no guard list found})"
fi
if [ -n "$guards" ] && [ "$guards" = "$blocking" ]; then
  pass_msg "the hooks with onFailure block are exactly the dispatcher's guards"
else
  fail_msg "the hooks with onFailure block are exactly the dispatcher's guards (differ: $(comm -3 <(printf '%s\n' "$guards") <(printf '%s\n' "$blocking") | tr -d '\t' | paste -sd ' ' -))"
fi

# Claude Code ignores a relative path here, so the key cannot live in a shared file.
if jq -e 'has("autoMemoryDirectory") | not' "$settings" >/dev/null; then
  pass_msg "settings.json leaves autoMemoryDirectory to settings.local.json"
else
  fail_msg "settings.json leaves autoMemoryDirectory to settings.local.json (it needs an absolute path; set it in .claude/settings.local.json)"
fi

total=$((pass + fail))
printf '\n%d/%d assertions passed\n' "$pass" "$total"

if [ "$fail" -gt 0 ]; then
  exit 1
fi
exit 0
