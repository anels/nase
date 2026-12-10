#!/usr/bin/env bash
# PreToolUse guard: hard-block direct Slack API sends.
# Slack drafts are allowed; direct sends are irreversible from the model side.
# slack_schedule_message is the same send with a delay, so it is blocked too -
# the draft path substitutes for it exactly. Reactions, conversations, list records,
# list comments and file-upload completion with a channel_id also publish to Slack
# with no draft path. Canvases and channel-less uploads are allowed by the owner's
# decision: a canvas is private until someone shares it, and an upload without a
# channel_id is never shared.
set -euo pipefail

block() {
  local reason="$1"
  {
    echo "BLOCKED by slack-send-guard: $reason."
    echo ""
    echo "Use slack_send_message_draft instead. The user reviews the draft"
    echo "and sends it from Slack."
    echo ""
    echo "If slack_send_message_draft fails, show the message in chat for"
    echo "manual sending. Never fall back to slack_send_message."
    echo ""
    echo "Policy source: .claude/docs/external-mutation-policy.md"
  } >&2
  exit 2
}

# A file share has no draft path: slack_send_message_draft cannot attach an already
# finalized file, so the guidance differs from a message send.
block_file_share() {
  {
    echo "BLOCKED by slack-send-guard: slack_complete_file_upload with channel_id"
    echo "shares a file to Slack with no draft path."
    echo ""
    echo "Ask the user to share the file from Slack, or drop channel_id to keep the"
    echo "upload private."
    echo ""
    echo "Policy source: .claude/docs/external-mutation-policy.md"
  } >&2
  exit 2
}

HOOK_DIR=${BASH_SOURCE[0]%/*}
[ "$HOOK_DIR" != "${BASH_SOURCE[0]}" ] || HOOK_DIR=.
# shellcheck source=../lib/hook-common.sh
{ [ -r "$HOOK_DIR/../lib/hook-common.sh" ] && . "$HOOK_DIR/../lib/hook-common.sh"; } 2>/dev/null \
  || block "hook-common.sh is missing or unreadable; failing closed"

nase_install_fail_closed_trap slack-send-guard

nase_require jq || block "jq is required to parse tool input"

INPUT=$(cat)
# `tr` drops the CR a Windows jq prints: left on, no tool-name pattern matches and the guard allows.
if ! TOOL=$(printf '%s' "$INPUT" | jq -r '.tool_name // ""' 2>/dev/null | tr -d '\r'); then
  block "could not parse tool input JSON"
fi
# Empty stdin parses as nothing at all, and an empty name matches none of the patterns
# below. The guard only runs on a matched Slack write tool, so reaching here without a
# name means the invocation cannot be classified.
if [[ -z "$TOOL" ]]; then
  block "no tool_name in the hook payload"
fi

if [[ "$TOOL" == *__slack_send_message ]]; then
  block "slack_send_message is forbidden"
fi

if [[ "$TOOL" == *__slack_schedule_message ]]; then
  block "slack_schedule_message is forbidden; a scheduled send is still a send"
fi

case "$TOOL" in
  # The draft path and canvases are policy-allowed and carry content, so they
  # must be matched before the unknown-tool backstop below.
  *__slack_send_message_draft | *__slack_create_canvas | *__slack_update_canvas)
    exit 0
    ;;
  *__slack_add_reaction | *__slack_create_conversation | \
    *__slack_add_list_record | *__slack_update_list_record | \
    *__slack_add_list_comment | *__slack_update_list_comment | \
    *__slack_create_list | *__slack_update_list)
    block "${TOOL##*__} writes to Slack with no draft path"
    ;;
  *__slack_complete_file_upload)
    # An upload with no channel_id stays private to the user, like a new canvas. A
    # channel_id shares it to other people, which is a send with no draft path.
    if ! CHANNEL=$(printf '%s' "$INPUT" | jq -r '.tool_input.channel_id // ""' 2>/dev/null | tr -d '\r'); then
      block "could not read channel_id from tool input"
    fi
    if [[ -n "$CHANNEL" ]]; then
      block_file_share
    fi
    exit 0
    ;;
esac

# A renamed or new write tool falls through every branch above, so fall closed on
# any Slack-named tool whose input carries message content. Reads carry ids and
# queries, never prose, so they still pass; a legitimately new tool gets this
# guard taught its name.
if ! WRITE_KEYS=$(printf '%s' "$INPUT" | jq -r '(.tool_input // {}) | keys_unsorted | join(" ")' 2>/dev/null | tr -d '\r'); then
  block "could not parse tool input keys"
fi
case " $WRITE_KEYS " in
  *" text "*|*" message "*|*" blocks "*|*" attachments "*|*" comment "*|*" content "*|*" contents "*|*" markdown "*|*" reaction "*|*" document_content "*)
    block "${TOOL##*__} is not a Slack tool this guard recognizes, but its input carries message content; update slack-send-guard.sh"
    ;;
esac

exit 0
