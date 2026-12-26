#!/usr/bin/env bash
# Regression tests for external-write PreToolUse guards.
set -euo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT"
# shellcheck source=tests/lib/platform.sh
source "$ROOT/tests/lib/platform.sh"

TMP_ROOT=$(mktemp -d)
cleanup() {
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

mkdir -p "$TMP_ROOT/workspace/logs"

# Windows has no flock, so the lock helper refuses to run there without this opt-in.
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*) export NASE_WEAK_LOCK=1 ;;
esac

# shellcheck source=tests/lib/hook-expect.sh
source "$ROOT/tests/lib/hook-expect.sh"

run_hook() {
  local script="$1" input="$2"
  set +e
  OUTPUT=$(printf '%s' "$input" | NASE_ROOT="$TMP_ROOT" bash "$script" 2>&1)
  RC=$?
  set -e
}

expect_rc() {
  local label="$1" script="$2" input="$3" want="$4" pattern="${5:-}"
  run_hook "$script" "$input"
  if [ "$RC" -ne "$want" ]; then
    report 0 "$label" "rc=$RC want=$want output=$OUTPUT"
    return
  fi
  if [ -n "$pattern" ] && [[ "$OUTPUT" != *"$pattern"* ]]; then
    report 0 "$label" "missing pattern: $pattern output=$OUTPUT"
    return
  fi
  report 1 "$label" "rc=$RC"
}



payload_sha() {
  printf '%s' "$1" | jq -cS '.tool_input // {}' | tr -d '\r' | python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'
}

slack_send='{"tool_name":"mcp__plugin_slack_slack__slack_send_message","tool_input":{"channel_id":"C1","text":"hi"}}'
slack_send_alt='{"tool_name":"mcp__slack_workspace__slack_send_message","tool_input":{"channel_id":"C1","text":"hi"}}'
slack_draft='{"tool_name":"mcp__plugin_slack_slack__slack_send_message_draft","tool_input":{"channel_id":"C1","text":"hi"}}'
expect_rc "slack direct send blocked" .claude/hooks/slack-send-guard.sh "$slack_send" 2 "slack_send_message is forbidden"
expect_rc "slack alternate namespace blocked" .claude/hooks/slack-send-guard.sh "$slack_send_alt" 2 "slack_send_message is forbidden"
expect_rc "slack draft allowed" .claude/hooks/slack-send-guard.sh "$slack_draft" 0
expect_rc "slack malformed JSON blocked" .claude/hooks/slack-send-guard.sh "{" 2 "could not parse"

# A scheduled send is still a send, and the draft path substitutes for it exactly.
slack_schedule='{"tool_name":"mcp__plugin_slack_slack__slack_schedule_message","tool_input":{"channel_id":"C1","text":"hi","post_at":1}}'
slack_read='{"tool_name":"mcp__plugin_slack_slack__slack_read_channel","tool_input":{"channel_id":"C1"}}'
expect_rc "slack scheduled send blocked" .claude/hooks/slack-send-guard.sh "$slack_schedule" 2 "slack_schedule_message is forbidden"
expect_rc "slack read allowed" .claude/hooks/slack-send-guard.sh "$slack_read" 0

# Canvases are allowed by the owner's decision, while every other Slack write
# without a draft path stays blocked.
slack_canvas_create='{"tool_name":"mcp__plugin_slack_slack__slack_create_canvas","tool_input":{"title":"t","document_content":{"markdown":"x"}}}'
slack_canvas_update='{"tool_name":"mcp__plugin_slack_slack__slack_update_canvas","tool_input":{"canvas_id":"F1","changes":[]}}'
slack_canvas_read='{"tool_name":"mcp__plugin_slack_slack__slack_read_canvas","tool_input":{"canvas_id":"F1"}}'
slack_reaction='{"tool_name":"mcp__plugin_slack_slack__slack_add_reaction","tool_input":{"channel_id":"C1","name":"eyes","timestamp":"1.1"}}'
expect_rc "slack canvas create allowed" .claude/hooks/slack-send-guard.sh "$slack_canvas_create" 0
expect_rc "slack canvas update allowed" .claude/hooks/slack-send-guard.sh "$slack_canvas_update" 0
expect_rc "slack canvas read allowed" .claude/hooks/slack-send-guard.sh "$slack_canvas_read" 0
expect_rc "slack reaction still blocked" .claude/hooks/slack-send-guard.sh "$slack_reaction" 2 "slack_add_reaction writes to Slack"
expect_rc "slack empty stdin blocked" .claude/hooks/slack-send-guard.sh "" 2 "no tool_name"

# A renamed or new write tool falls closed on message content, while reads pass.
slack_renamed_send='{"tool_name":"mcp__plugin_slack_slack__slack_post_message","tool_input":{"channel_id":"C1","text":"hi"}}'
slack_renamed_read='{"tool_name":"mcp__plugin_slack_slack__slack_get_channel_history","tool_input":{"channel_id":"C1"}}'
slack_renamed_reaction='{"tool_name":"mcp__plugin_slack_slack__slack_toggle_reaction","tool_input":{"channel_id":"C1","reaction":"eyes","timestamp":"1.1"}}'
expect_rc "renamed slack send blocked on content" .claude/hooks/slack-send-guard.sh "$slack_renamed_send" 2 "update slack-send-guard.sh"
expect_rc "renamed slack read passes" .claude/hooks/slack-send-guard.sh "$slack_renamed_read" 0
expect_rc "renamed slack reaction blocked on content" .claude/hooks/slack-send-guard.sh "$slack_renamed_reaction" 2 "update slack-send-guard.sh"

# The Atlassian generic runners perform any catalog write under an opaque
# payload, so they bypass both named Atlassian gates.
atlassian_write='{"tool_name":"mcp__plugin_atlassian_atlassian__executeWrite","tool_input":{"name":"updateConfluenceContent","cloudId":"c","inputs":{"contentId":"1"}}}'
atlassian_destructive='{"tool_name":"mcp__plugin_atlassian_atlassian__executeDestructive","tool_input":{"name":"deleteJiraIssue","cloudId":"c","inputs":{"issueIdOrKey":"SRE-1"}}}'
atlassian_write_unnamed='{"tool_name":"mcp__atlassian_rovo_mcp__executeWrite","tool_input":{"cloudId":"c"}}'
atlassian_read='{"tool_name":"mcp__plugin_atlassian_atlassian__executeRead","tool_input":{"name":"getJiraIssue","cloudId":"c"}}'
atlassian_discover='{"tool_name":"mcp__plugin_atlassian_atlassian__discover","tool_input":{"goal":"find an operation"}}'
expect_rc "atlassian executeWrite blocked" .claude/hooks/atlassian-generic-write-guard.sh "$atlassian_write" 2 "updateConfluenceContent"
expect_rc "atlassian executeDestructive blocked" .claude/hooks/atlassian-generic-write-guard.sh "$atlassian_destructive" 2 "deleteJiraIssue"
expect_rc "atlassian unnamed generic write blocked" .claude/hooks/atlassian-generic-write-guard.sh "$atlassian_write_unnamed" 2 "<unnamed>"
expect_rc "atlassian executeRead allowed" .claude/hooks/atlassian-generic-write-guard.sh "$atlassian_read" 0
expect_rc "atlassian discover allowed" .claude/hooks/atlassian-generic-write-guard.sh "$atlassian_discover" 0
expect_rc "atlassian generic malformed JSON blocked" .claude/hooks/atlassian-generic-write-guard.sh "{" 2 "could not parse"
expect_missing jq "atlassian generic missing jq blocked" .claude/hooks/atlassian-generic-write-guard.sh "$atlassian_write"

# createConfluenceComment is the one catalog write with no named tool, so the
# guard gates it on the payload it can actually read. The rejects below are the
# probes that must fail: a name-only allowlist would let every one of them pass.
comment_reply=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__executeWrite",tool_input:{name:"createConfluenceComment",cloudId:"c",inputs:{parentCommentId:"9",body:{format:"markdown",value:"reply"}}}}')
comment_footer=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__executeWrite",tool_input:{name:"createConfluenceComment",cloudId:"c",inputs:{contentId:"1",commentType:"footer",body:{format:"html",value:"<p>note</p>"}}}}')
comment_inline=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__executeWrite",tool_input:{name:"createConfluenceComment",cloudId:"c",inputs:{contentId:"1",commentType:"inline",inlineSelection:{selectedText:"anchor",matchIndex:0,matchCount:1},body:{format:"markdown",value:"note"}}}}')
comment_inline_no_selection=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__executeWrite",tool_input:{name:"createConfluenceComment",cloudId:"c",inputs:{contentId:"1",commentType:"inline",body:{format:"markdown",value:"note"}}}}')
comment_bad_format=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__executeWrite",tool_input:{name:"createConfluenceComment",cloudId:"c",inputs:{parentCommentId:"9",body:{format:"storage",value:"reply"}}}}')
comment_string_body=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__executeWrite",tool_input:{name:"createConfluenceComment",cloudId:"c",inputs:{parentCommentId:"9",body:"reply"}}}')
comment_empty_body=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__executeWrite",tool_input:{name:"createConfluenceComment",cloudId:"c",inputs:{parentCommentId:"9",body:{format:"markdown",value:""}}}}')
oversize_comment=$(head -c 4097 /dev/zero | tr '\0' 'x')
comment_oversize=$(jq -cn --arg body "$oversize_comment" '{tool_name:"mcp__plugin_atlassian_atlassian__executeWrite",tool_input:{name:"createConfluenceComment",cloudId:"c",inputs:{parentCommentId:"9",body:{format:"markdown",value:$body}}}}')
comment_mixed_target=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__executeWrite",tool_input:{name:"createConfluenceComment",cloudId:"c",inputs:{parentCommentId:"9",contentId:"1",commentType:"footer",body:{format:"markdown",value:"reply"}}}}')
comment_no_target=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__executeWrite",tool_input:{name:"createConfluenceComment",cloudId:"c",inputs:{body:{format:"markdown",value:"reply"}}}}')
comment_bad_type=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__executeWrite",tool_input:{name:"createConfluenceComment",cloudId:"c",inputs:{contentId:"1",commentType:"page",body:{format:"markdown",value:"note"}}}}')
comment_no_cloud=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__executeWrite",tool_input:{name:"createConfluenceComment",inputs:{parentCommentId:"9",body:{format:"markdown",value:"reply"}}}}')
comment_destructive=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__executeDestructive",tool_input:{name:"createConfluenceComment",cloudId:"c",inputs:{parentCommentId:"9",body:{format:"markdown",value:"reply"}}}}')
comment_tool="mcp__plugin_atlassian_atlassian__executeWrite"
comment_token() {
  local input="$1" created
  created=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  jq -n --arg tool "$comment_tool" --arg created "$created" --arg sha "$(payload_sha "$input")" \
    '{tool_name:$tool,created_at:$created,payload_summary:"confluence comment",payload_sha256:$sha}' \
    > "$TMP_ROOT/comment-token.json"
  python3 .claude/scripts/jira-write-token.py --root "$TMP_ROOT" --content-file "$TMP_ROOT/comment-token.json"
}
rm -f "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "atlassian comment without approval token blocked" .claude/hooks/atlassian-generic-write-guard.sh "$comment_reply" 2 "no jira-write-token"
comment_token "$comment_reply"
expect_rc "atlassian comment reply allowed with token" .claude/hooks/atlassian-generic-write-guard.sh "$comment_reply" 0
if [ -f "$TMP_ROOT/workspace/.jira-write-token" ]; then
  report 0 "atlassian comment token consumed" "token still exists"
else
  report 1 "atlassian comment token consumed"
fi
expect_rc "atlassian comment token cannot be replayed" .claude/hooks/atlassian-generic-write-guard.sh "$comment_reply" 2 "no jira-write-token"
comment_token "$comment_reply"
expect_rc "atlassian comment token bound to payload" .claude/hooks/atlassian-generic-write-guard.sh "$comment_footer" 2 "token payload mismatch"
comment_token "$comment_footer"
expect_rc "atlassian comment footer allowed" .claude/hooks/atlassian-generic-write-guard.sh "$comment_footer" 0
comment_token "$comment_inline"
expect_rc "atlassian comment inline allowed" .claude/hooks/atlassian-generic-write-guard.sh "$comment_inline" 0
comment_unknown_top=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__executeWrite",tool_input:{name:"createConfluenceComment",cloudId:"c",pageId:"1",inputs:{parentCommentId:"9",body:{format:"markdown",value:"reply"}}}}')
comment_unknown_inputs=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__executeWrite",tool_input:{name:"createConfluenceComment",cloudId:"c",inputs:{parentCommentId:"9",template:"x",body:{format:"markdown",value:"reply"}}}}')
comment_unknown_body=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__executeWrite",tool_input:{name:"createConfluenceComment",cloudId:"c",inputs:{parentCommentId:"9",body:{format:"markdown",value:"reply",storage:"x"}}}}')
expect_rc "atlassian comment unknown tool_input field blocked" .claude/hooks/atlassian-generic-write-guard.sh "$comment_unknown_top" 2 "unknown tool_input field"
expect_rc "atlassian comment unknown inputs field blocked" .claude/hooks/atlassian-generic-write-guard.sh "$comment_unknown_inputs" 2 "unknown inputs field"
expect_rc "atlassian comment unknown body field blocked" .claude/hooks/atlassian-generic-write-guard.sh "$comment_unknown_body" 2 "unknown inputs.body field"

# Prose lint runs before the token is spent: a gate finding blocks and keeps the token.
em_dash=$(printf '\xe2\x80\x94')
comment_em_dash=$(jq -cn --arg v "Thanks ${em_dash} done" '{tool_name:"mcp__plugin_atlassian_atlassian__executeWrite",tool_input:{name:"createConfluenceComment",cloudId:"c",inputs:{parentCommentId:"9",body:{format:"markdown",value:$v}}}}')
comment_token "$comment_em_dash"
expect_rc "atlassian comment failing prose-lint blocked" .claude/hooks/atlassian-generic-write-guard.sh "$comment_em_dash" 2 "plain-writing gate"
if [ -f "$TMP_ROOT/workspace/.jira-write-token" ]; then
  report 1 "atlassian comment lint failure keeps the token"
else
  report 0 "atlassian comment lint failure keeps the token" "token was consumed"
fi
rm -f "$TMP_ROOT/workspace/.jira-write-token"

# A token for a different generic-runner operation must not carry a comment through.
comment_other=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__executeWrite",tool_input:{name:"deleteConfluencePage",cloudId:"c",inputs:{id:"1"}}}')
comment_token "$comment_other"
expect_rc "atlassian token does not authorize other operations" .claude/hooks/atlassian-generic-write-guard.sh "$comment_other" 2 "outside every payload-bound"
rm -f "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "atlassian comment inline without selection blocked" .claude/hooks/atlassian-generic-write-guard.sh "$comment_inline_no_selection" 2 "inlineSelection.selectedText"
expect_rc "atlassian comment bad format blocked" .claude/hooks/atlassian-generic-write-guard.sh "$comment_bad_format" 2 "expected \"markdown\" or \"html\""
expect_rc "atlassian comment string body blocked" .claude/hooks/atlassian-generic-write-guard.sh "$comment_string_body" 2 "needs inputs.body as an object"
expect_rc "atlassian comment empty body blocked" .claude/hooks/atlassian-generic-write-guard.sh "$comment_empty_body" 2 "empty inputs.body.value"
expect_rc "atlassian comment oversize body blocked" .claude/hooks/atlassian-generic-write-guard.sh "$comment_oversize" 2 "4097 byte body"
expect_rc "atlassian comment mixed target blocked" .claude/hooks/atlassian-generic-write-guard.sh "$comment_mixed_target" 2 "a reply carries parentCommentId alone"
expect_rc "atlassian comment without target blocked" .claude/hooks/atlassian-generic-write-guard.sh "$comment_no_target" 2 "has no target"
expect_rc "atlassian comment bad commentType blocked" .claude/hooks/atlassian-generic-write-guard.sh "$comment_bad_type" 2 "expected \"footer\" or \"inline\""
expect_rc "atlassian comment without cloudId blocked" .claude/hooks/atlassian-generic-write-guard.sh "$comment_no_cloud" 2 "is missing cloudId"
expect_rc "atlassian comment under executeDestructive blocked" .claude/hooks/atlassian-generic-write-guard.sh "$comment_destructive" 2 "outside every payload-bound Atlassian gate"

small_confluence=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__updateConfluencePage",tool_input:{body:"short",contentFormat:"adf"}}')
# Size the oversize fixtures from the guard's own cap so they stay oversize
# whenever that cap moves.
confluence_limit=$(grep -Eo '^LIMIT=[0-9]+' .claude/hooks/confluence-size-guard.sh | grep -Eo '[0-9]+')
large_body=$(printf '%*s' "$((confluence_limit + 1))" '' | tr ' ' x)
large_confluence=$(printf '%s' "$large_body" | jq -cRs '. as $body | {tool_name:"mcp__plugin_atlassian_atlassian__updateConfluencePage",tool_input:{body:$body,contentFormat:"adf"}}')
large_confluence_alt=$(printf '%s' "$large_body" | jq -cRs '. as $body | {tool_name:"mcp__atlassian_rovo_mcp__updateConfluencePage",tool_input:{body:$body,contentFormat:"adf"}}')
# One 中 is 3 UTF-8 bytes, so this stays just over the byte cap while its
# character count stays well under it - that is the case the guard must catch.
wide_body=$(printf "中%.0s" $(seq 1 $((confluence_limit / 3 + 1))))
wide_confluence=$(printf '%s' "$wide_body" | jq -cRs '. as $body | {tool_name:"mcp__plugin_atlassian_atlassian__updateConfluencePage",tool_input:{body:$body,contentFormat:"adf"}}')
markdown_confluence=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__updateConfluencePage",tool_input:{body:"short",contentFormat:"markdown"}}')
html_confluence=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__createConfluencePage",tool_input:{body:"<p>short</p>",contentFormat:"html"}}')
storage_confluence=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__updateConfluencePage",tool_input:{body:"short",contentFormat:"storage"}}')
large_html_confluence=$(printf '%s' "$large_body" | jq -cRs '. as $body | {tool_name:"mcp__plugin_atlassian_atlassian__updateConfluencePage",tool_input:{body:$body,contentFormat:"html"}}')
unset_confluence=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__createConfluencePage",tool_input:{body:"short"}}')
confluence_read='{"tool_name":"mcp__plugin_atlassian_atlassian__getConfluencePage","tool_input":{"pageId":"1","contentFormat":"markdown"}}'
expect_rc "confluence small adf body allowed" .claude/hooks/confluence-size-guard.sh "$small_confluence" 0
expect_rc "confluence large body blocked" .claude/hooks/confluence-size-guard.sh "$large_confluence" 2 "confluence-size-guard"
expect_rc "confluence alternate namespace blocked" .claude/hooks/confluence-size-guard.sh "$large_confluence_alt" 2 "confluence-size-guard"
expect_rc "confluence UTF-8 byte limit blocked" .claude/hooks/confluence-size-guard.sh "$wide_confluence" 2 "bytes"
expect_rc "confluence markdown write allowed" .claude/hooks/confluence-size-guard.sh "$markdown_confluence" 0
expect_rc "confluence html write allowed" .claude/hooks/confluence-size-guard.sh "$html_confluence" 0
expect_rc "confluence storage format write blocked" .claude/hooks/confluence-size-guard.sh "$storage_confluence" 2 'expected one of'
expect_rc "confluence unset format write blocked" .claude/hooks/confluence-size-guard.sh "$unset_confluence" 2 'expected one of'
expect_rc "confluence large html body still blocked" .claude/hooks/confluence-size-guard.sh "$large_html_confluence" 2 "bytes"
expect_rc "confluence read (markdown) allowed" .claude/hooks/confluence-size-guard.sh "$confluence_read" 0
expect_rc "confluence malformed JSON blocked" .claude/hooks/confluence-size-guard.sh "{" 2 "could not parse"

# Windows jq prints CRLF. Left on the trailing size field, the integer comparison
# below never sees an integer, so the guard strips the CR before splitting. This
# fake jq reproduces that output for the guard's facts call only (its filter is
# the only one that emits @tsv) and passes every other call to the real jq, so
# the input parse and the format gate stay on the path a normal run takes.
crlf_bin="$TMP_ROOT/bin-crlf-jq"
mkdir -p "$crlf_bin"
REAL_JQ=$(command -v jq)
cat > "$crlf_bin/jq" <<JQ
#!/usr/bin/env bash
if [[ "\$*" != *@tsv* ]]; then
  exec "$REAL_JQ" "\$@"
fi
out=\$("$REAL_JQ" "\$@") || exit \$?
printf '%s\r' "\$out"
JQ
chmod +x "$crlf_bin/jq"
set +e
OUTPUT=$(printf '%s' "$large_confluence" | env PATH="$crlf_bin:$PATH" NASE_ROOT="$TMP_ROOT" bash .claude/hooks/confluence-size-guard.sh 2>&1)
RC=$?
set -e
if [ "$RC" -eq 2 ] && [[ "$OUTPUT" == *"body is"*"bytes"* ]]; then
  report 1 "confluence CRLF-emitting jq still blocks oversize"
else
  report 0 "confluence CRLF-emitting jq still blocks oversize" "rc=$RC output=$OUTPUT"
fi

# The current Atlassian MCP renamed these tools to *ConfluenceContent and moved
# the format inside body:{format,value}. Matching only the older *ConfluencePage
# spelling made the guard exit 0 on every real write.
content_small=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__updateConfluenceContent",tool_input:{cloudId:"c",contentId:"1",body:{format:"html",value:"<p>short</p>"}}}')
content_markdown=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__createConfluenceContent",tool_input:{cloudId:"c",contentType:"page",title:"t",body:{format:"markdown",value:"short"}}}')
content_svg=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__updateConfluenceContent",tool_input:{body:{format:"svg",value:"<svg/>"}}}')
content_adf=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__updateConfluenceContent",tool_input:{body:{format:"adf",value:"x"}}}')
content_unset=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__updateConfluenceContent",tool_input:{body:{value:"x"}}}')
content_large=$(printf '%s' "$large_body" | jq -cRs '. as $body | {tool_name:"mcp__plugin_atlassian_atlassian__updateConfluenceContent",tool_input:{body:{format:"html",value:$body}}}')
content_large_alt=$(printf '%s' "$large_body" | jq -cRs '. as $body | {tool_name:"mcp__atlassian_rovo_mcp__createConfluenceContent",tool_input:{body:{format:"markdown",value:$body}}}')
content_large_edits=$(printf '%s' "$large_body" | jq -cRs '. as $body | {tool_name:"mcp__plugin_atlassian_atlassian__updateConfluenceContent",tool_input:{edits:[{name:"replaceNode",value:$body}]}}')
content_title_only=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__updateConfluenceContent",tool_input:{contentId:"1",title:"new title"}}')
content_read='{"tool_name":"mcp__plugin_atlassian_atlassian__getConfluenceContent","tool_input":{"contentId":"1"}}'
expect_rc "confluence content html body allowed" .claude/hooks/confluence-size-guard.sh "$content_small" 0
expect_rc "confluence content markdown body allowed" .claude/hooks/confluence-size-guard.sh "$content_markdown" 0
expect_rc "confluence content svg body allowed" .claude/hooks/confluence-size-guard.sh "$content_svg" 0
expect_rc "confluence content adf format blocked" .claude/hooks/confluence-size-guard.sh "$content_adf" 2 'expected one of'
expect_rc "confluence content unset format blocked" .claude/hooks/confluence-size-guard.sh "$content_unset" 2 '<unset>'
expect_rc "confluence content large body blocked" .claude/hooks/confluence-size-guard.sh "$content_large" 2 "bytes"
expect_rc "confluence content alternate namespace blocked" .claude/hooks/confluence-size-guard.sh "$content_large_alt" 2 "bytes"
expect_rc "confluence content large edits blocked" .claude/hooks/confluence-size-guard.sh "$content_large_edits" 2 "bytes"
expect_rc "confluence content title-only update allowed" .claude/hooks/confluence-size-guard.sh "$content_title_only" 0
expect_rc "confluence content read allowed" .claude/hooks/confluence-size-guard.sh "$content_read" 0

github_write='{"tool_name":"Bash","tool_input":{"command":"gh pr create --draft --title test"}}'
github_read='{"tool_name":"Bash","tool_input":{"command":"gh pr view 7"}}'
github_search_read='{"tool_name":"Bash","tool_input":{"command":"gh search prs MST-12090 --owner example --json number,state"}}'
github_search_unknown='{"tool_name":"Bash","tool_input":{"command":"gh search future-verb x"}}'
ado_write='{"tool_name":"Bash","tool_input":{"command":"az rest --method post --uri https://example.invalid"}}'
azure_group_write='{"tool_name":"Bash","tool_input":{"command":"az group create --name example --location westus"}}'
azure_role_write='{"tool_name":"Bash","tool_input":{"command":"az role assignment create --assignee example --role Reader"}}'
azure_keyvault_write='{"tool_name":"Bash","tool_input":{"command":"az keyvault secret set --vault-name example --name sample --value value"}}'
azure_import_write='{"tool_name":"Bash","tool_input":{"command":"az acr import --name example --source source/image:tag"}}'
azure_import_named_read='{"tool_name":"Bash","tool_input":{"command":"az storage blob show --container-name example --name import"}}'
azure_unknown_global='{"tool_name":"Bash","tool_input":{"command":"az --future-global value group create --name example --location westus"}}'
terraform_write='{"tool_name":"Bash","tool_input":{"command":"terraform apply -auto-approve"}}'
terraform_import_write='{"tool_name":"Bash","tool_input":{"command":"terraform -chdir=/tmp import aws_instance.example i-123"}}'
terraform_import_named_read='{"tool_name":"Bash","tool_input":{"command":"terraform -chdir=/tmp output import"}}'
terraform_import_named_raw_read='{"tool_name":"Bash","tool_input":{"command":"terraform -chdir=/tmp output -raw import"}}'
github_workflow_write='{"tool_name":"Bash","tool_input":{"command":"gh workflow run deploy.yml --ref feature/test"}}'
github_comment_write='{"tool_name":"Bash","tool_input":{"command":"gh pr comment 7 --body approved"}}'
github_stack_view='{"tool_name":"Bash","tool_input":{"command":"gh stack view --short"}}'
github_write_via_shell='{"tool_name":"Bash","tool_input":{"command":"bash -lc '\''gh pr create --draft --title test'\''"}}'
github_write_via_eval=$(jq -cn --arg command "bash -c 'eval \"gh pr create --draft --title test\"'" '{tool_name:"Bash",tool_input:{command:$command}}')
github_write_via_function=$(jq -cn --arg command "bash -c 'function deploy { gh pr create --draft --title test; }; deploy'" '{tool_name:"Bash",tool_input:{command:$command}}')
github_graphql_read='{"tool_name":"Bash","tool_input":{"command":"gh api graphql -f query={viewer{login}} -f owner=example"}}'
azure_unknown='{"tool_name":"Bash","tool_input":{"command":"az provider register --namespace Example.Provider"}}'
azure_read='{"tool_name":"Bash","tool_input":{"command":"az monitor app-insights query --app example --analytics-query requests"}}'
wrapped_action='{"tool_name":"Bash","tool_input":{"command":"python3 .claude/scripts/external-write-action.py execute --manifest workspace/tmp/external-actions/x.json"}}'
expect_rc "raw GitHub mutation blocked" .claude/hooks/external-cli-write-guard.sh "$github_write" 2 "raw external mutation"
expect_rc "GitHub read allowed" .claude/hooks/external-cli-write-guard.sh "$github_read" 0
expect_rc "GitHub search read allowed" .claude/hooks/external-cli-write-guard.sh "$github_search_read" 0
expect_rc "GitHub search unknown verb blocked" .claude/hooks/external-cli-write-guard.sh "$github_search_unknown" 2
expect_rc "raw ADO mutation blocked" .claude/hooks/external-cli-write-guard.sh "$ado_write" 2 "raw external mutation"
expect_rc "raw Azure group mutation blocked" .claude/hooks/external-cli-write-guard.sh "$azure_group_write" 2 "raw external mutation"
expect_rc "raw Azure role mutation blocked" .claude/hooks/external-cli-write-guard.sh "$azure_role_write" 2 "raw external mutation"
expect_rc "raw Azure Key Vault mutation blocked" .claude/hooks/external-cli-write-guard.sh "$azure_keyvault_write" 2 "raw external mutation"
expect_rc "raw Azure import blocked" .claude/hooks/external-cli-write-guard.sh "$azure_import_write" 2 "raw external mutation"
expect_rc "Azure read operand named import allowed" .claude/hooks/external-cli-write-guard.sh "$azure_import_named_read" 0
expect_rc "unknown Azure global option fails closed" .claude/hooks/external-cli-write-guard.sh "$azure_unknown_global" 2 "unrecognized external CLI"
expect_rc "raw Terraform mutation blocked" .claude/hooks/external-cli-write-guard.sh "$terraform_write" 2 "raw external mutation"
expect_rc "raw Terraform import with global option blocked" .claude/hooks/external-cli-write-guard.sh "$terraform_import_write" 2 "raw external mutation"
expect_rc "Terraform output named import is held as a named output, not an import mutation" .claude/hooks/external-cli-write-guard.sh "$terraform_import_named_read" 2 "unrecognized external CLI"
expect_rc "Terraform output -raw is blocked as credential-bearing" .claude/hooks/external-cli-write-guard.sh "$terraform_import_named_raw_read" 2 "unrecognized external CLI"
confluence_attach_write='{"tool_name":"Bash","tool_input":{"command":"python3 .claude/scripts/confluence-publish.py attach --plan p.json --page-id 123 --account a@b.c"}}'
confluence_plan_read='{"tool_name":"Bash","tool_input":{"command":"python3 .claude/scripts/confluence-publish.py plan --source a.html --out-dir out"}}'
expect_rc "Confluence attachment upload is a raw external mutation" .claude/hooks/external-cli-write-guard.sh "$confluence_attach_write" 2 "raw external mutation"
expect_rc "Confluence plan stays a local read" .claude/hooks/external-cli-write-guard.sh "$confluence_plan_read" 0
expect_rc "raw GitHub workflow mutation blocked" .claude/hooks/external-cli-write-guard.sh "$github_workflow_write" 2 "raw external mutation"
expect_rc "raw GitHub comment mutation blocked" .claude/hooks/external-cli-write-guard.sh "$github_comment_write" 2 "raw external mutation"
for stack_verb in link push submit sync rebase; do
  stack_cmd=$(jq -cn --arg command "gh stack $stack_verb" '{tool_name:"Bash",tool_input:{command:$command}}')
  expect_rc "gh stack $stack_verb fails closed" .claude/hooks/external-cli-write-guard.sh "$stack_cmd" 2
done
# The command reaches the guard on stdin, so one longer than the OS argument limit
# (about 32K characters on Windows) is still inspected instead of failing to launch.
long_body=$(python3 -c 'print("x" * 200000)')
long_heredoc=$(printf 'cat > workspace/tmp/notes.md <<%sEOF%s\n%s\nEOF\n' "'" "'" "$long_body")
long_read=$(printf '%s' "$long_heredoc" | jq -cRs '{tool_name:"Bash",tool_input:{command:.}}')
long_write=$(printf '%s\ngh pr merge 1' "$long_heredoc" | jq -cRs '{tool_name:"Bash",tool_input:{command:.}}')
expect_rc "200K heredoc command is inspected and allowed" .claude/hooks/external-cli-write-guard.sh "$long_read" 0
expect_rc "mutation after a 200K heredoc is still blocked" .claude/hooks/external-cli-write-guard.sh "$long_write" 2 "raw external mutation"
github_write_exe=$(jq -cn --arg command 'gh.exe pr merge 1' '{tool_name:"Bash",tool_input:{command:$command}}')
expect_rc "gh.exe mutation blocked" .claude/hooks/external-cli-write-guard.sh "$github_write_exe" 2 "raw external mutation"
azure_build_read=$(jq -cn --arg command 'az pipelines build list --top 5' '{tool_name:"Bash",tool_input:{command:$command}}')
expect_rc "Azure read under a build group allowed" .claude/hooks/external-cli-write-guard.sh "$azure_build_read" 0
# A guard that cannot run blocks, and says it is a guard failure rather than a mutation.
BROKEN_KIT="$TMP_ROOT/broken-kit/.claude"
mkdir -p "$BROKEN_KIT/hooks" "$BROKEN_KIT/lib" "$BROKEN_KIT/scripts"
cp .claude/hooks/external-cli-write-guard.sh "$BROKEN_KIT/hooks/"
cp .claude/lib/* "$BROKEN_KIT/lib/"
printf 'import sys\nsys.exit(3)\n' > "$BROKEN_KIT/scripts/external-write-action.py"
expect_rc "guard that cannot run fails closed" "$BROKEN_KIT/hooks/external-cli-write-guard.sh" "$github_read" 2 "could not inspect"
run_hook "$BROKEN_KIT/hooks/external-cli-write-guard.sh" "$github_read"
if [[ "$OUTPUT" != *"raw external mutation"* ]]; then
  report 1 "guard failure is not reported as a mutation" "rc=$RC"
else
  report 0 "guard failure is not reported as a mutation" "output=$OUTPUT"
fi
expect_rc "gh stack view read allowed" .claude/hooks/external-cli-write-guard.sh "$github_stack_view" 0
expect_rc "raw GitHub mutation through shell wrapper blocked" .claude/hooks/external-cli-write-guard.sh "$github_write_via_shell" 2 "raw external mutation"
expect_rc "dynamic shell eval fails closed" .claude/hooks/external-cli-write-guard.sh "$github_write_via_eval" 2 "unrecognized external CLI"
# The function body is read as commands now, so the mutation inside it is named directly
# rather than reported as an unreadable construct; the exit code is the same.
expect_rc "shell function wrapping a mutation fails closed" .claude/hooks/external-cli-write-guard.sh "$github_write_via_function" 2 "raw external mutation"
expect_rc "GitHub GraphQL query remains allowed" .claude/hooks/external-cli-write-guard.sh "$github_graphql_read" 0
# A program that is not guarded and not known to treat its arguments as data can run the
# guarded CLI it is handed, so the guard judges the carried tail as if it ran directly.
for carried in \
  'ssh host gh pr merge 1' \
  'script -q /dev/null gh pr merge 1' \
  'tmux new "gh pr merge 1"' \
  'docker run --rm img gh pr merge 1' \
  "python3 -c 'import os; os.system(\"gh pr merge 1\")'" \
  "node -e 'require(\"child_process\").execSync(\"gh pr merge 1\")'" \
  "awk 'BEGIN { system(\"gh pr merge 1\") }'"; do
  carried_input=$(jq -cn --arg command "$carried" '{tool_name:"Bash",tool_input:{command:$command}}')
  expect_rc "carrier blocked: $carried" .claude/hooks/external-cli-write-guard.sh "$carried_input" 2 "raw external mutation"
done
for carried in \
  'ssh host gh pr view 1' \
  'ssh host echo gh' \
  'git commit -m "gh pr merge"' \
  'grep gh file' \
  'which gh' \
  'echo gh pr merge 1'; do
  carried_input=$(jq -cn --arg command "$carried" '{tool_name:"Bash",tool_input:{command:$command}}')
  expect_rc "carrier-shaped read allowed: $carried" .claude/hooks/external-cli-write-guard.sh "$carried_input" 0
done
expect_rc "unrecognized Azure command fails closed" .claude/hooks/external-cli-write-guard.sh "$azure_unknown" 2 "unrecognized external CLI"
expect_rc "known Azure read remains allowed" .claude/hooks/external-cli-write-guard.sh "$azure_read" 0
expect_rc "authorized helper invocation allowed" .claude/hooks/external-cli-write-guard.sh "$wrapped_action" 0

# Shell constructs that used to hide a mutation from the guard. Each command below is a
# plain `gh pr merge 1` behind one construct, and each must block exactly as the bare
# command does. They share one parser (.claude/scripts/shell_scan.py) with the git guard.
cli_command_input() {
  jq -cn --arg command "$1" '{tool_name:"Bash",tool_input:{command:$command}}'
}
expect_cli_bypass_blocked() {
  expect_rc "CLI guard bypass: $1" .claude/hooks/external-cli-write-guard.sh \
    "$(cli_command_input "$2")" 2 "raw external mutation"
}
expect_cli_allowed() {
  expect_rc "CLI guard allows: $1" .claude/hooks/external-cli-write-guard.sh \
    "$(cli_command_input "$2")" 0
}
expect_cli_bypass_blocked "bare mutation (control)" 'gh pr merge 1'
expect_cli_bypass_blocked "for loop body" 'for i in 1; do gh pr merge $i; done'
expect_cli_bypass_blocked "if body" 'if true; then gh pr merge 1; fi'
expect_cli_bypass_blocked "brace group" '{ gh pr merge 1; }'
expect_cli_bypass_blocked "negation" '! gh pr merge 1'
expect_cli_bypass_blocked "time wrapper" 'time gh pr merge 1'
expect_cli_bypass_blocked "nohup wrapper" 'nohup gh pr merge 1'
expect_cli_bypass_blocked "exec wrapper" 'exec gh pr merge 1'
expect_cli_bypass_blocked "nice wrapper" 'nice gh pr merge 1'
expect_cli_bypass_blocked "timeout wrapper" 'timeout 5 gh pr merge 1'
expect_cli_bypass_blocked "xargs wrapper" 'xargs gh pr merge 1'
expect_cli_bypass_blocked "stdbuf wrapper" 'stdbuf -o0 gh pr merge 1'
expect_cli_bypass_blocked "setsid wrapper" 'setsid gh pr merge 1'
expect_cli_bypass_blocked "env with -u" 'env -u FOO gh pr merge 1'
expect_cli_bypass_blocked "sudo with -u" 'sudo -u me gh pr merge 1'
expect_cli_bypass_blocked "rtk direct" 'rtk gh pr merge 1'
expect_cli_bypass_blocked "rtk proxy" 'rtk proxy gh pr merge 1'
expect_cli_bypass_blocked "direnv exec" 'direnv exec . gh pr merge 1'
expect_cli_bypass_blocked "mise exec" 'mise exec -- gh pr merge 1'
expect_cli_bypass_blocked "uv run" 'uv run gh pr merge 1'
expect_cli_bypass_blocked "pnpm exec" 'pnpm exec gh pr merge 1'
expect_cli_bypass_blocked "op run" 'op run -- gh pr merge 1'
expect_cli_bypass_blocked "taskset" 'taskset 1 gh pr merge 1'
expect_cli_bypass_blocked "chrt" 'chrt 10 gh pr merge 1'
expect_cli_bypass_blocked "runuser -u" 'runuser -u bob -- gh pr merge 1'
expect_cli_bypass_blocked "chroot" 'chroot /srv gh pr merge 1'
expect_cli_bypass_blocked "systemd-run" 'systemd-run gh pr merge 1'
expect_cli_bypass_blocked "fish -c" "fish -c 'gh pr merge 1'"
expect_cli_bypass_blocked "csh -c" "csh -c 'gh pr merge 1'"
expect_cli_bypass_blocked "tcsh -c" "tcsh -c 'gh pr merge 1'"
expect_cli_bypass_blocked "rbash -c" "rbash -c 'gh pr merge 1'"
expect_cli_bypass_blocked "stacked wrappers" 'sudo env FOO=1 timeout 5 nohup gh pr merge 1'
expect_cli_bypass_blocked "arithmetic shift before a mutation" $'echo $((1<<N))\ngh pr merge 1'
expect_cli_bypass_blocked "heredoc text in quotes before a mutation" $'echo "use <<EOF here"\ngh pr merge 1'
expect_cli_bypass_blocked "mutation in an unquoted heredoc substitution" $'cat <<EOF\n$(gh pr merge 1)\nEOF\n'
expect_cli_bypass_blocked "bash heredoc with no space" $'bash<<EOF\ngh pr merge 1\nEOF\n'
expect_cli_bypass_blocked "here-string with no space" "bash<<<'gh pr merge 1'"
expect_cli_bypass_blocked "pipe into a path-qualified shell" "echo 'gh pr merge 1' | /bin/bash"
expect_cli_bypass_blocked "pipe into sudo bash" "echo 'gh pr merge 1' | sudo bash"
expect_cli_bypass_blocked "pipe into env bash" "echo 'gh pr merge 1' | env bash"
expect_cli_bypass_blocked "group piped into bash" "{ echo 'gh pr merge 1'; } | bash"
expect_cli_bypass_blocked "mutation in a find -exec" 'find . -name x -exec gh pr merge 1 \;'
expect_cli_bypass_blocked "mutation after a variable-assigned program" 'G=gh; $G pr merge 1'
expect_cli_bypass_blocked "mutation in a process substitution" 'diff <(gh pr merge 1) x'
expect_cli_bypass_blocked "mutation in a trap" "trap 'gh pr merge 1' EXIT"
expect_rc "CLI guard bypass: program built from a variable" .claude/hooks/external-cli-write-guard.sh \
  "$(cli_command_input 'X=$(printf g; printf h); $X pr merge 1')" 2 "unrecognized external CLI"
expect_rc "CLI guard bypass: function forwards a whole command" .claude/hooks/external-cli-write-guard.sh \
  "$(cli_command_input 'r() { "$@"; }; r gh pr merge 1')" 2 "unrecognized external CLI"
expect_cli_allowed "a helper function called with a builtin-looking first argument" \
  'rec() { echo "$@"; }; rec source x'
expect_cli_allowed "a quoted literal that only mentions the command" 'echo "gh pr merge 1"'
expect_cli_allowed "a quoted heredoc body that only mentions the command" $'cat <<\'EOF\'\ngh pr merge 1\nEOF\n'
expect_cli_allowed "an arithmetic shift" 'echo $((1<<2))'
expect_cli_allowed "a read behind a wrapper" 'timeout 5 gh pr view 1'
expect_cli_allowed "a read behind rtk" 'rtk gh pr view 1'
expect_cli_allowed "a read behind uv run" 'uv run pytest'
expect_cli_allowed "a read behind mise exec" 'mise exec -- node x.js'
expect_cli_allowed "a read in a loop" 'for i in 1 2; do gh pr view $i; done'

jira_transition_tool="mcp__plugin_atlassian_atlassian__transitionJiraIssue"
jira_transition=$(jq -cn --arg tool "$jira_transition_tool" '{tool_name:$tool,tool_input:{issueIdOrKey:"SRE-1"}}')
jira_transition_sha=$(payload_sha "$jira_transition")
jira_read='{"tool_name":"mcp__plugin_atlassian_atlassian__getJiraIssue","tool_input":{"issueIdOrKey":"SRE-1"}}'
expect_rc "jira read allowed without token" .claude/hooks/jira-write-guard.sh "$jira_read" 0
expect_rc "jira mutation without token blocked" .claude/hooks/jira-write-guard.sh "$jira_transition" 2 "no jira-write-token"
expect_rc "jira malformed JSON blocked" .claude/hooks/jira-write-guard.sh "{" 2 "could not parse"

created=$(date -u +%Y-%m-%dT%H:%M:%SZ)
jq -n --arg tool "$jira_transition_tool" --arg created "$created" --arg payload_sha "$jira_transition_sha" \
  '{tool_name:$tool,issue_key:"SRE-1",created_at:$created,payload_summary:"SRE-1 -> Done",payload_sha256:$payload_sha}' \
  > "$TMP_ROOT/approved-token.json"
python3 .claude/scripts/jira-write-token.py \
  --root "$TMP_ROOT" \
  --content-file "$TMP_ROOT/approved-token.json"
expect_rc "jira matching token allowed" .claude/hooks/jira-write-guard.sh "$jira_transition" 0
if [ -f "$TMP_ROOT/workspace/.jira-write-token" ]; then
  report 0 "jira token consumed" "token still exists"
else
  report 1 "jira token consumed"
fi

jq -n --arg tool "$jira_transition_tool" --arg created "$created" --arg payload_sha "$jira_transition_sha" \
  '{tool_name:$tool,issue_key:"SRE-2",created_at:$created,payload_summary:"SRE-2 -> Done",payload_sha256:$payload_sha}' \
  > "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "jira issue mismatch blocked" .claude/hooks/jira-write-guard.sh "$jira_transition" 2 "token issue mismatch"
if [ -f "$TMP_ROOT/workspace/.jira-write-token" ]; then
  report 1 "jira mismatched token remains for its approved call"
else
  report 0 "jira mismatched token remains for its approved call" "token was consumed"
fi

jq -n --arg tool "$jira_transition_tool" --arg created "$created" \
  '{tool_name:$tool,issue_key:"SRE-1",created_at:$created,payload_summary:"SRE-1 -> Done"}' \
  > "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "jira token missing payload hash blocked" .claude/hooks/jira-write-guard.sh "$jira_transition" 2 "missing payload_sha256"

jira_transition_changed=$(jq -cn --arg tool "$jira_transition_tool" '{tool_name:$tool,tool_input:{issueIdOrKey:"SRE-1",transition:{id:"999"},comment:"different payload"}}')
jq -n --arg tool "$jira_transition_tool" --arg created "$created" --arg payload_sha "$jira_transition_sha" \
  '{tool_name:$tool,issue_key:"SRE-1",created_at:$created,payload_summary:"SRE-1 -> Done",payload_sha256:$payload_sha}' \
  > "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "jira same issue changed payload blocked" .claude/hooks/jira-write-guard.sh "$jira_transition_changed" 2 "token payload mismatch"

jira_transition_alt_tool="mcp__atlassian_rovo_mcp__transitionJiraIssue"
jira_transition_alt=$(jq -cn --arg tool "$jira_transition_alt_tool" '{tool_name:$tool,tool_input:{issueIdOrKey:"SRE-1"}}')
jira_transition_alt_sha=$(payload_sha "$jira_transition_alt")
jq -n --arg tool "$jira_transition_alt_tool" --arg created "$created" --arg payload_sha "$jira_transition_alt_sha" \
  '{tool_name:$tool,issue_key:"SRE-1",created_at:$created,payload_summary:"SRE-1 -> Done",payload_sha256:$payload_sha}' \
  > "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "jira alternate namespace allowed" .claude/hooks/jira-write-guard.sh "$jira_transition_alt" 0

jira_link_tool="mcp__plugin_atlassian_atlassian__createIssueLink"
jira_link=$(jq -cn --arg tool "$jira_link_tool" '{tool_name:$tool,tool_input:{inwardIssue:"SRE-1",outwardIssue:"SRE-2"}}')
jira_link_sha=$(payload_sha "$jira_link")
jq -n --arg tool "$jira_link_tool" --arg created "$created" --arg payload_sha "$jira_link_sha" \
  '{tool_name:$tool,issue_keys:["SRE-1","SRE-2"],created_at:$created,payload_summary:"link SRE-1 SRE-2",payload_sha256:$payload_sha}' \
  > "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "jira issue-link token allowed" .claude/hooks/jira-write-guard.sh "$jira_link" 0

jq -n --arg tool "$jira_link_tool" --arg created "$created" --arg payload_sha "$jira_link_sha" \
  '{tool_name:$tool,issue_key:"SRE-1",created_at:$created,payload_summary:"link SRE-1 only",payload_sha256:$payload_sha}' \
  > "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "jira issue-link missing endpoint blocked" .claude/hooks/jira-write-guard.sh "$jira_link" 2 "unapproved SRE-2"

# addGraphContext links issues like createIssueLink, so it needs the same token, and its
# payload names the endpoints in objectIdentifier and targetObjectIdentifier.
jira_graph_tool="mcp__plugin_atlassian_atlassian__addGraphContext"
jira_graph=$(jq -cn --arg tool "$jira_graph_tool" \
  '{tool_name:$tool,tool_input:{cloudId:"c1",relationshipType:"jira-work-item-blocks-jira-work-item",objectIdentifier:"SRE-1",targetObjectIdentifier:"SRE-2"}}')
jira_graph_sha=$(payload_sha "$jira_graph")
rm -f "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "jira addGraphContext without a token blocked" .claude/hooks/jira-write-guard.sh "$jira_graph" 2 "no jira-write-token"

jq -n --arg tool "$jira_graph_tool" --arg created "$created" --arg payload_sha "$jira_graph_sha" \
  '{tool_name:$tool,issue_keys:["SRE-1","SRE-2"],created_at:$created,payload_summary:"graph link SRE-1 SRE-2",payload_sha256:$payload_sha}' \
  > "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "jira addGraphContext token allowed" .claude/hooks/jira-write-guard.sh "$jira_graph" 0

jq -n --arg tool "$jira_graph_tool" --arg created "$created" --arg payload_sha "$jira_graph_sha" \
  '{tool_name:$tool,issue_key:"SRE-1",created_at:$created,payload_summary:"graph link SRE-1 only",payload_sha256:$payload_sha}' \
  > "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "jira addGraphContext unapproved target blocked" .claude/hooks/jira-write-guard.sh "$jira_graph" 2 "unapproved SRE-2"

# A non-issue target (an Atlas project key, a URL) cannot be an approved issue, so only the
# work item side of the relation is checked against the token.
jira_graph_project=$(jq -cn --arg tool "$jira_graph_tool" \
  '{tool_name:$tool,tool_input:{cloudId:"c1",relationshipType:"jira-work-item-tracks-atlassian-project",objectIdentifier:"SRE-1",targetObjectIdentifier:"ATLAS-20426"}}')
jq -n --arg tool "$jira_graph_tool" --arg created "$created" --arg payload_sha "$(payload_sha "$jira_graph_project")" \
  '{tool_name:$tool,issue_key:"SRE-1",created_at:$created,payload_summary:"graph project link SRE-1",payload_sha256:$payload_sha}' \
  > "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "jira addGraphContext non-issue target allowed" .claude/hooks/jira-write-guard.sh "$jira_graph_project" 0

jira_graph_into=$(jq -cn --arg tool "$jira_graph_tool" \
  '{tool_name:$tool,tool_input:{cloudId:"c1",relationshipType:"atlassian-project-has-jira-work-item",objectIdentifier:"ATLAS-20426",targetObjectIdentifier:"SRE-9"}}')
jq -n --arg tool "$jira_graph_tool" --arg created "$created" --arg payload_sha "$(payload_sha "$jira_graph_into")" \
  '{tool_name:$tool,issue_key:"SRE-1",created_at:$created,payload_summary:"graph into SRE-1",payload_sha256:$payload_sha}' \
  > "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "jira addGraphContext unapproved work item on the target side blocked" .claude/hooks/jira-write-guard.sh "$jira_graph_into" 2 "payload has SRE-9"

jira_matcher=$(jq -r '[.hooks.PreToolUse[] | select(any(.hooks[]; .command | contains("jira-write-guard.sh"))) | .matcher] | first' .claude/settings.json)
if [[ "$jira_graph_tool" =~ $jira_matcher ]]; then
  report 1 "jira-write-guard matcher covers addGraphContext"
else
  report 0 "jira-write-guard matcher covers addGraphContext" "matcher=$jira_matcher"
fi

jira_create_tool="mcp__plugin_atlassian_atlassian__createJiraIssue"
jira_create=$(jq -cn --arg tool "$jira_create_tool" '{tool_name:$tool,tool_input:{projectKey:"SRE",summary:"new issue",description:"body",contentFormat:"markdown"}}')
jira_create_sha=$(payload_sha "$jira_create")
jq -n --arg tool "$jira_create_tool" --arg created "$created" --arg payload_sha "$jira_create_sha" \
  '{tool_name:$tool,created_at:$created,payload_summary:"create issue",payload_sha256:$payload_sha}' \
  > "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "jira create markdown token allowed" .claude/hooks/jira-write-guard.sh "$jira_create" 0

# --- batch token mode ---
batch_created=$(date -u +%Y-%m-%dT%H:%M:%SZ)
jira_transition2=$(jq -cn --arg tool "$jira_transition_tool" '{tool_name:$tool,tool_input:{issueIdOrKey:"SRE-2"}}')
jira_comment_tool="mcp__plugin_atlassian_atlassian__addCommentToJiraIssue"
jira_comment1=$(jq -cn --arg tool "$jira_comment_tool" '{tool_name:$tool,tool_input:{issueIdOrKey:"SRE-1",commentBody:"x",contentFormat:"markdown"}}')
jira_transition9=$(jq -cn --arg tool "$jira_transition_tool" '{tool_name:$tool,tool_input:{issueIdOrKey:"SRE-9"}}')

write_batch() {
  jq -n --arg created "$1" --argjson ops "$2" \
    '{approved_issues:["SRE-1","SRE-2"],max_ops:$ops,created_at:$created,payload_summary:"cancel batch"}' \
    > "$TMP_ROOT/workspace/.jira-write-token"
}

write_batch "$batch_created" 3
expect_rc "jira batch op1 transition SRE-1 allowed" .claude/hooks/jira-write-guard.sh "$jira_transition" 0
expect_rc "jira batch op2 comment SRE-1 allowed" .claude/hooks/jira-write-guard.sh "$jira_comment1" 0
expect_rc "jira batch op3 transition SRE-2 allowed" .claude/hooks/jira-write-guard.sh "$jira_transition2" 0
expect_rc "jira batch exhausted blocked" .claude/hooks/jira-write-guard.sh "$jira_transition" 2 "no jira-write-token"

write_batch "$batch_created" 3
expect_rc "jira batch unapproved issue blocked" .claude/hooks/jira-write-guard.sh "$jira_transition9" 2 "not in approved set"

old_created=$(date -u -v-20M +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '20 minutes ago' +%Y-%m-%dT%H:%M:%SZ)
write_batch "$old_created" 3
expect_rc "jira batch stale blocked" .claude/hooks/jira-write-guard.sh "$jira_transition" 2 "stale or from the future"

jq -n --arg created "$batch_created" \
  '{approved_issues:["SRE-1"],max_ops:2,created_at:$created,tools:["addCommentToJiraIssue"],payload_summary:"comments only"}' \
  > "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "jira batch tool not allowed blocked" .claude/hooks/jira-write-guard.sh "$jira_transition" 2 "does not authorize tool"
jq -n --arg created "$batch_created" \
  '{approved_issues:["SRE-1"],max_ops:2,created_at:$created,tools:"transitionJiraIssue",payload_summary:"malformed tools"}' \
  > "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "jira malformed tools type blocks" .claude/hooks/jira-write-guard.sh "$jira_transition" 2 "array of non-empty strings"
if [ -f "$TMP_ROOT/workspace/.jira-write-token" ]; then
  report 0 "jira malformed tools token consumed" "token still exists"
else
  report 1 "jira malformed tools token consumed"
fi
jq -n --arg created "$batch_created" \
  '{approved_issues:["SRE-1"],max_ops:2,created_at:$created,tools:["addCommentToJiraIssue"],payload_summary:"comments only"}' \
  > "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "jira batch tool suffix-match allowed" .claude/hooks/jira-write-guard.sh "$jira_comment1" 0

# --- format gate (runs after token-mode detection) ---
jira_comment_adf=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__addCommentToJiraIssue",tool_input:{issueIdOrKey:"SRE-1",commentBody:"x",contentFormat:"adf"}}')
jira_comment_unset=$(jq -cn '{tool_name:"mcp__plugin_atlassian_atlassian__addCommentToJiraIssue",tool_input:{issueIdOrKey:"SRE-1",commentBody:"x"}}')
jira_create_adf=$(jq -cn --arg tool "$jira_create_tool" '{tool_name:$tool,tool_input:{projectKey:"SRE",summary:"new issue",description:{type:"doc",content:[]},contentFormat:"adf"}}')
echo '{}' > "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "jira adf body under single-shot blocked" .claude/hooks/jira-write-guard.sh "$jira_comment_adf" 2 "under a single-shot token"
echo '{}' > "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "jira unset format body blocked" .claude/hooks/jira-write-guard.sh "$jira_comment_unset" 2 "<unset>"
if [ -f "$TMP_ROOT/workspace/.jira-write-token" ]; then
  report 1 "jira format block preserves token"
else
  report 0 "jira format block preserves token" "token was consumed"
fi
write_batch "$(date -u +%Y-%m-%dT%H:%M:%SZ)" 2
expect_rc "jira unset format under batch blocked" .claude/hooks/jira-write-guard.sh "$jira_comment_unset" 2 "<unset>"
if [ -f "$TMP_ROOT/workspace/.jira-write-token" ]; then
  report 1 "jira batch format block preserves token"
else
  report 0 "jira batch format block preserves token" "token was consumed"
fi
write_batch "$(date -u +%Y-%m-%dT%H:%M:%SZ)" 2
expect_rc "jira create adf under batch blocked" .claude/hooks/jira-write-guard.sh "$jira_create_adf" 2 "createJiraIssue must use markdown"
write_batch "$(date -u +%Y-%m-%dT%H:%M:%SZ)" 2
expect_rc "jira adf body under batch token allowed" .claude/hooks/jira-write-guard.sh "$jira_comment_adf" 0

# The current Atlassian MCP renamed the comment write to
# addOrEditJiraIssueComment and replaced adf with html. Matching only the older
# name left every comment write ungated.
jira_comment_new_tool="mcp__plugin_atlassian_atlassian__addOrEditJiraIssueComment"
jira_comment_new=$(jq -cn --arg tool "$jira_comment_new_tool" '{tool_name:$tool,tool_input:{cloudId:"c",issueIdOrKey:"SRE-1",commentBody:"x",contentFormat:"markdown"}}')
jira_comment_new_html=$(jq -cn --arg tool "$jira_comment_new_tool" '{tool_name:$tool,tool_input:{cloudId:"c",issueIdOrKey:"SRE-1",commentBody:"<p>x</p>",contentFormat:"html"}}')
jira_comment_new_unset=$(jq -cn --arg tool "$jira_comment_new_tool" '{tool_name:$tool,tool_input:{cloudId:"c",issueIdOrKey:"SRE-1",commentBody:"x"}}')
rm -f "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "jira new comment tool without token blocked" .claude/hooks/jira-write-guard.sh "$jira_comment_new" 2 "no jira-write-token"
echo '{}' > "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "jira new comment unset format blocked" .claude/hooks/jira-write-guard.sh "$jira_comment_new_unset" 2 "<unset>"
jira_comment_new_sha=$(payload_sha "$jira_comment_new")
jq -n --arg tool "$jira_comment_new_tool" --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg payload_sha "$jira_comment_new_sha" \
  '{tool_name:$tool,issue_key:"SRE-1",created_at:$created,payload_summary:"comment SRE-1",payload_sha256:$payload_sha}' \
  > "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "jira new comment markdown token allowed" .claude/hooks/jira-write-guard.sh "$jira_comment_new" 0
jira_comment_new_html_sha=$(payload_sha "$jira_comment_new_html")
jq -n --arg tool "$jira_comment_new_tool" --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg payload_sha "$jira_comment_new_html_sha" \
  '{tool_name:$tool,issue_key:"SRE-1",created_at:$created,payload_summary:"html comment SRE-1",payload_sha256:$payload_sha}' \
  > "$TMP_ROOT/workspace/.jira-write-token"
expect_rc "jira new comment html under single-shot allowed" .claude/hooks/jira-write-guard.sh "$jira_comment_new_html" 0

jq -n --arg tool "$jira_transition_tool" --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg payload_sha "$jira_transition_sha" \
  '{tool_name:$tool,issue_key:"SRE-1",created_at:$created,payload_summary:"audit failure",payload_sha256:$payload_sha}' \
  > "$TMP_ROOT/workspace/.jira-write-token"
touch "$TMP_ROOT/workspace/logs/.jira-writes.log"
chmod 400 "$TMP_ROOT/workspace/logs/.jira-writes.log"
expect_rc "jira audit failure blocks mutation" .claude/hooks/jira-write-guard.sh "$jira_transition" 2 "could not write Jira mutation audit log"
chmod 600 "$TMP_ROOT/workspace/logs/.jira-writes.log"

# --- concurrent token consumption ---
parallel_jira_calls() {
  local name="$1" input="$2" count="$3"
  local output_dir="$TMP_ROOT/parallel-$name"
  mkdir -p "$output_dir"
  local index
  for index in $(seq 1 "$count"); do
    (
      set +e
      printf '%s' "$input" | NASE_ROOT="$TMP_ROOT" bash .claude/hooks/jira-write-guard.sh \
        > "$output_dir/$index.out" 2>&1
      printf '%s\n' "$?" > "$output_dir/$index.rc"
    ) &
  done
  wait
}

count_parallel_rc() {
  local name="$1" wanted="$2" count=0 rc_file
  for rc_file in "$TMP_ROOT/parallel-$name"/*.rc; do
    if [ "$(tr -d '\n' < "$rc_file")" = "$wanted" ]; then
      count=$((count + 1))
    fi
  done
  printf '%s\n' "$count"
}

jq -n --arg tool "$jira_transition_tool" --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg payload_sha "$jira_transition_sha" \
  '{tool_name:$tool,issue_key:"SRE-1",created_at:$created,payload_summary:"concurrent single",payload_sha256:$payload_sha}' \
  > "$TMP_ROOT/workspace/.jira-write-token"
parallel_jira_calls single "$jira_transition" 16
single_allowed=$(count_parallel_rc single 0)
if [ "$single_allowed" -eq 1 ] && [ ! -f "$TMP_ROOT/workspace/.jira-write-token" ]; then
  report 1 "jira concurrent single-shot allows exactly one" "allowed=$single_allowed"
else
  report 0 "jira concurrent single-shot allows exactly one" "allowed=$single_allowed token_exists=$([ -f "$TMP_ROOT/workspace/.jira-write-token" ] && echo yes || echo no)"
fi

write_batch "$(date -u +%Y-%m-%dT%H:%M:%SZ)" 3
parallel_jira_calls batch "$jira_transition" 16
batch_allowed=$(count_parallel_rc batch 0)
# On a loaded machine a call can give up on the busy lock and leave its slot unused.
# Serial calls take the slots that are left, so the total is max_ops at any speed.
for _ in 1 2 3; do
  [ -f "$TMP_ROOT/workspace/.jira-write-token" ] || break
  run_hook .claude/hooks/jira-write-guard.sh "$jira_transition"
  [ "$RC" -ne 0 ] || batch_allowed=$((batch_allowed + 1))
done
if [ "$batch_allowed" -eq 3 ] && [ ! -f "$TMP_ROOT/workspace/.jira-write-token" ]; then
  report 1 "jira concurrent batch respects max_ops" "allowed=$batch_allowed"
else
  report 0 "jira concurrent batch respects max_ops" "allowed=$batch_allowed token_exists=$([ -f "$TMP_ROOT/workspace/.jira-write-token" ] && echo yes || echo no)"
fi

printf '{invalid' > "$TMP_ROOT/workspace/.jira-write-token"
parallel_jira_calls invalid  "$jira_transition" 16
invalid_consumers=$(rg -l "invalid token JSON" "$TMP_ROOT/parallel-invalid"/*.out 2>/dev/null | wc -l | tr -d ' ')
if [ "$invalid_consumers" -eq 1 ] && [ ! -f "$TMP_ROOT/workspace/.jira-write-token" ]; then
  report 1 "jira invalid token consumed by one process" "consumers=$invalid_consumers"
else
  report 0 "jira invalid token consumed by one process" "consumers=$invalid_consumers"
fi

jq -n --arg tool "$jira_transition_tool" --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg payload_sha "$jira_transition_sha" \
  '{tool_name:$tool,issue_key:"SRE-1",created_at:$created,payload_summary:"live lock",payload_sha256:$payload_sha}' \
  > "$TMP_ROOT/workspace/.jira-write-token"
# Git Bash reports an MSYS pid. The lock would read it as dead and expire after 10 seconds.
live_pid=$(cat "/proc/$$/winpid" 2>/dev/null || printf '%s' "$$")
live_lease=$(python3 .claude/scripts/workspace_lock.py acquire --root "$TMP_ROOT" --timeout-ms 0 --owner-pid "$live_pid")
# Older than the limit after which a dead owner loses the lock.
python3 -c 'import os, sys, time; old=time.time()-20; os.utime(sys.argv[1], (old, old))' \
  "$TMP_ROOT/.nase-locks/workspace-mutation.lock"
live_nonce=$(printf '%s' "$live_lease" | jq -r '.nonce')
expect_rc "jira live lock fails closed" .claude/hooks/jira-write-guard.sh "$jira_transition" 2 "lock is busy"
if python3 -c 'import msvcrt' 2>/dev/null; then
  rm -f "$TMP_ROOT/.nase-locks/workspace-mutation.recovery.guard"
  mkdir "$TMP_ROOT/.nase-locks/workspace-mutation.recovery.guard"
  expect_rc "jira busy message names a broken recovery guard" .claude/hooks/jira-write-guard.sh "$jira_transition" 2 "workspace-mutation.recovery.guard"
  rmdir "$TMP_ROOT/.nase-locks/workspace-mutation.recovery.guard"
fi
if [ -f "$TMP_ROOT/workspace/.jira-write-token" ]; then
  report 1 "jira live lock preserves token"
else
  report 0 "jira live lock preserves token" "token was consumed"
fi
set +e
python3 .claude/scripts/jira-write-token.py \
  --root "$TMP_ROOT" \
  --content-file "$TMP_ROOT/approved-token.json" \
  --timeout-ms 0 > "$TMP_ROOT/token-writer.out" 2> "$TMP_ROOT/token-writer.err"
token_writer_rc=$?
set -e
if [ "$token_writer_rc" -eq 5 ]; then
  report 1 "jira token publisher shares workspace lock"
else
  report 0 "jira token publisher shares workspace lock" "rc=$token_writer_rc"
fi
python3 .claude/scripts/workspace_lock.py release --root "$TMP_ROOT" --nonce "$live_nonce"

python3 .claude/scripts/workspace_lock.py acquire --root "$TMP_ROOT" --timeout-ms 0 --owner-pid 2147483647 >/dev/null
python3 -c 'import os, sys, time; old=time.time()-20; os.utime(sys.argv[1], (old, old))' \
  "$TMP_ROOT/.nase-locks/workspace-mutation.lock"
expect_rc "jira stale lock is recovered" .claude/hooks/jira-write-guard.sh "$jira_transition" 0

rm -rf "$TMP_ROOT/.nase-locks"
if make_symlink workspace "$TMP_ROOT/.nase-locks"; then
  jq -n --arg tool "$jira_transition_tool" --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg payload_sha "$jira_transition_sha" \
    '{tool_name:$tool,issue_key:"SRE-1",created_at:$created,payload_summary:"unsafe lock parent",payload_sha256:$payload_sha}' \
    > "$TMP_ROOT/workspace/.jira-write-token"
  expect_rc "jira unsafe lock parent reports lock failure" .claude/hooks/jira-write-guard.sh "$jira_transition" 2 "workspace mutation lock is unavailable: lock parent is not a lexical directory"
  if [ -f "$TMP_ROOT/workspace/.jira-write-token" ]; then
    report 1 "jira unsafe lock parent preserves token"
  else
    report 0 "jira unsafe lock parent preserves token" "token was consumed"
  fi
  rm -f "$TMP_ROOT/.nase-locks"
fi

setup_root="$TMP_ROOT/setup-failure"
mkdir -p "$setup_root/workspace"
printf '{}\n' > "$setup_root/workspace/.jira-write-token"
# A regular file where the audit directory must be makes makedirs fail on every
# platform; chmod 500 on the parent is a no-op on Windows.
: > "$setup_root/workspace/logs"
set +e
setup_output=$(printf '%s' "$jira_transition" | NASE_ROOT="$setup_root" bash .claude/hooks/jira-write-guard.sh 2>&1)
setup_rc=$?
set -e
rm -f "$setup_root/workspace/logs"
if [ "$setup_rc" -eq 2 ] && [[ "$setup_output" == *"could not create Jira mutation audit directory"* ]]; then
  report 1 "jira setup failure returns blocking status" "rc=$setup_rc"
else
  report 0 "jira setup failure returns blocking status" "rc=$setup_rc output=$setup_output"
fi

printf '{invalid' > "$TMP_ROOT/workspace/.jira-write-token"
chmod 500 "$TMP_ROOT/workspace"
run_hook .claude/hooks/jira-write-guard.sh "$jira_transition"
chmod 700 "$TMP_ROOT/workspace"
if [ "$RC" -eq 2 ] && [[ "$OUTPUT" == *"invalid token JSON"* ]]; then
  report 1 "jira token-delete failure returns blocking status" "rc=$RC"
else
  report 0 "jira token-delete failure returns blocking status" "rc=$RC output=$OUTPUT"
fi
rm -f "$TMP_ROOT/workspace/.jira-write-token"

expect_missing jq "slack missing jq blocked" .claude/hooks/slack-send-guard.sh "$slack_send"
# The ported jira guard parses with python, not jq, so its hard dependency is
# python3 (checked by the shim); the jq probe would now pass through ungated.
expect_missing python3 "jira missing python3 blocked" .claude/hooks/jira-write-guard.sh "$jira_transition"
expect_missing jq "confluence missing jq blocked" .claude/hooks/confluence-size-guard.sh "$small_confluence"
expect_missing python3 "external CLI missing python3 blocked" .claude/hooks/external-cli-write-guard.sh "$github_write"

# A Windows jq ends every output line with CR. The tool name then no longer matches any
# guarded pattern, and a guard that matches on it would allow the write.
crjq_dir="$TMP_ROOT/crjq"
mkdir -p "$crjq_dir"
real_jq=$(command -v jq)
cat > "$crjq_dir/jq" <<SH
#!/usr/bin/env bash
"$real_jq" "\$@" | awk '{ printf "%s\r\n", \$0 }'
SH
chmod +x "$crjq_dir/jq"

expect_rc_crlf_jq() {
  local label="$1" script="$2" input="$3" want="$4"
  set +e
  OUTPUT=$(printf '%s' "$input" | PATH="$crjq_dir:$PATH" NASE_ROOT="$TMP_ROOT" bash "$script" 2>&1)
  RC=$?
  set -e
  if [ "$RC" -eq "$want" ]; then
    report 1 "$label" "rc=$RC"
  else
    report 0 "$label" "rc=$RC want=$want output=$OUTPUT"
  fi
}
expect_rc_crlf_jq "slack direct send blocked under a CR-printing jq" .claude/hooks/slack-send-guard.sh "$slack_send" 2
expect_rc_crlf_jq "jira transition blocked under a CR-printing jq" .claude/hooks/jira-write-guard.sh "$jira_transition" 2
expect_rc_crlf_jq "atlassian executeWrite blocked under a CR-printing jq" .claude/hooks/atlassian-generic-write-guard.sh "$atlassian_write" 2
expect_rc_crlf_jq "oversized confluence write blocked under a CR-printing jq" .claude/hooks/confluence-size-guard.sh "$large_confluence" 2

# A renamed Confluence write tool falls closed on a body-shaped payload; reads pass.
confl_renamed_write='{"tool_name":"mcp__atlassian__updateConfluencePageV2","tool_input":{"pageId":"1","body":{"format":"markdown","value":"x"}}}'
confl_renamed_read='{"tool_name":"mcp__atlassian__readConfluencePage","tool_input":{"pageId":"1"}}'
confl_unknown_no_body='{"tool_name":"mcp__atlassian__getConfluenceSpaces","tool_input":{}}'
expect_rc "renamed confluence write blocked on body" .claude/hooks/confluence-size-guard.sh "$confl_renamed_write" 2 "update confluence-size-guard.sh"
expect_rc "renamed confluence read passes" .claude/hooks/confluence-size-guard.sh "$confl_renamed_read" 0
expect_rc "unknown confluence tool without body passes" .claude/hooks/confluence-size-guard.sh "$confl_unknown_no_body" 0

# PowerShell reads `\` as a path separator. The POSIX scanner reads it as an escape and
# drops it, so a drive-letter path to a guarded CLI must be scanned with `/` instead.
ps_gh_merge='{"tool_name":"PowerShell","tool_input":{"command":"C:\\tools\\gh.exe pr merge 1 -R a/b"}}'
ps_gh_call='{"tool_name":"PowerShell","tool_input":{"command":"& C:\\tools\\gh.exe pr merge 1 -R a/b"}}'
ps_kubectl='{"tool_name":"PowerShell","tool_input":{"command":"C:\\tools\\kubectl.exe delete pod x"}}'
ps_benign='{"tool_name":"PowerShell","tool_input":{"command":"Get-ChildItem C:\\tools"}}'
expect_rc "PowerShell drive-letter gh mutation blocked" .claude/hooks/external-cli-write-guard.sh "$ps_gh_merge" 2
expect_rc "PowerShell call-operator gh mutation blocked" .claude/hooks/external-cli-write-guard.sh "$ps_gh_call" 2
expect_rc "PowerShell drive-letter kubectl mutation blocked" .claude/hooks/external-cli-write-guard.sh "$ps_kubectl" 2
expect_rc "PowerShell benign backslash path allowed" .claude/hooks/external-cli-write-guard.sh "$ps_benign" 0

plat_skip_summary
printf '\n--- %d pass, %d fail ---\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
