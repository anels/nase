#!/usr/bin/env bash
# Regression tests for high-risk workspace skill boundaries.
set -euo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT"
fail=0

# shellcheck source=../lib/workspace-skip.sh
source "$ROOT/tests/lib/workspace-skip.sh"

check_file_available() {
  local name="$1" file="$2" status=0

  if [[ -f "$file" ]]; then
    return 0
  fi

  case "$file" in
    workspace/skills/*)
      ws_file_status "$file" || status=$?
      if [[ "$status" -eq 2 ]]; then
        printf 'FAIL  %s (workspace/skills exists but the file is missing: %s)\n' "$name" "$file" >&2
        fail=$((fail + 1))
      else
        ws_count_skip
        printf 'SKIP  %s (local workspace skill missing: %s)\n' "$name" "$file"
      fi
      ;;
    *)
      printf 'FAIL  %s (tracked file missing: %s)\n' "$name" "$file" >&2
      fail=$((fail + 1))
      ;;
  esac
  return 1
}

check_contains() {
  local name="$1" file="$2" pattern="$3"
  if ! check_file_available "$name" "$file"; then
    return
  fi
  if rg -q --fixed-strings -- "$pattern" "$file"; then
    printf 'PASS  %s\n' "$name"
  else
    printf 'FAIL  %s\n' "$name" >&2
    fail=$((fail + 1))
  fi
}

check_absent() {
  local name="$1" file="$2" pattern="$3"
  local rc
  if ! check_file_available "$name" "$file"; then
    return
  fi
  if rg -q --fixed-strings -- "$pattern" "$file"; then
    printf 'FAIL  %s\n' "$name" >&2
    fail=$((fail + 1))
  else
    rc=$?
    if [[ "$rc" -eq 1 ]]; then
      printf 'PASS  %s\n' "$name"
    else
      printf 'FAIL  %s (search exited %s)\n' "$name" "$rc" >&2
      fail=$((fail + 1))
    fi
  fi
}

deploy="workspace/skills/deploy-alpha.md"
check_contains "deploy is user-invoked only" "$deploy" "disable-model-invocation: true"
check_contains "deploy payload pins immutable version" "$deploy" '"version": "<SHA>"'
check_contains "deploy uses external action helper" "$deploy" "external-write-action.py"
check_contains "deploy previews before the real trigger" "$deploy" 'previewRun:true'
check_contains "deploy reads back the created run version" "$deploy" 'resources.repositories.self.version'
check_contains "deploy stops on a pinned-version mismatch" "$deploy" 'does not match approved SHA'
check_contains "deploy cancellation has its own action token" "$deploy" 'CANCEL_MANIFEST'
check_absent "deploy does not default CI skips to true" "$deploy" 'CI skips** (all `true`)'

for mutation_skill in \
  .claude/docs/address-comments-delivery.md \
  .claude/docs/discuss-pr-output.md \
  .claude/commands/nase/prep-merge.md \
  .claude/docs/github-queries.md
do
  check_contains "${mutation_skill} uses payload-bound GitHub actions" "$mutation_skill" "external-write-action.py"
done
check_contains "runtime config defines owner-mapped GitHub mutation accounts" .claude/docs/workspace-runtime-config.md '`github_org` maps that organization owner'
check_contains "init collects the GitHub owner mapping" .claude/commands/nase/init.md 'collect the exact top-level owner mapping'
check_contains "GitHub mutation binds the target-mapped account" .claude/scripts/external_write/manifest.py 'action["github_account"] = configured_github_account(root, owner)'
check_contains "GitHub mutation selects the manifest-bound token" .claude/scripts/external_write/account.py 'token = github_account_token(executable, host, approved)'
check_contains "GitHub mutation verifies the token actor" .claude/scripts/external_write/account.py 'github_token_actor(executable, root, host, token)'
check_contains "opaque GitHub mutations require an explicit owner" .claude/docs/github-queries.md '--github-owner "{owner}"'
check_contains "read-back stores the posted body with a plain gh call" .claude/docs/github-queries.md '--jq .body > "{reply_dir}/posted.md"'
check_contains "read-back compares with python, not diff" .claude/docs/github-queries.md 'python3 -I -c '
check_contains "stacked PR rebase checks git cherry first" .claude/docs/address-comments-delivery.md 'cherry -v origin/{baseRefName} HEAD'
check_contains "FSD uses candidate review gate guard" .claude/commands/nase/fsd.md "fsd-candidate-review.md"
check_contains "FSD delivery gates use payload-bound GitHub actions" .claude/docs/fsd-pr-delivery.md "external-write-action.py"
# An EXIT trap deletes the payload before `execute` re-hashes it, so cleanup is an explicit delete after execute returns.
check_contains "FSD delivery gates clean private PR body files after execute" .claude/docs/fsd-pr-delivery.md "rm -rf \"\$PR_BODY_DIR\"   # after execute returns"
check_absent "FSD delivery gates do not trap-delete the PR body before execute" .claude/docs/fsd-pr-delivery.md "trap 'rm -rf \"\$PR_BODY_DIR\"' EXIT"
check_contains "address-comments cleans private PR body files after execute" .claude/docs/address-comments-delivery.md "Remove the file after \`execute\` returns"
check_absent "address-comments does not trap-delete the PR body before execute" .claude/docs/address-comments-delivery.md "trap 'rm -f \"\$PR_BODY_FILE\"' EXIT"
# prep-merge's body file must outlive the Bash call that writes it: Gate 9 waits for the
# user, Gate 10 binds it into the manifest as --body-file, Gate 11 reads it back. So its
# cleanup is Gate 12's explicit delete, not a trap, and the file sits in a 0700 folder.
check_contains "prep-merge keeps the PR body file in a private folder" .claude/commands/nase/prep-merge.md "chmod 700 workspace/tmp/prep-merge"
check_absent "prep-merge does not pass the PR body through a shell string" .claude/commands/nase/prep-merge.md "printf '%s\\n' \"{the Gate 7 PR body"
check_contains "prep-merge cleans private PR body files" .claude/commands/nase/prep-merge.md "delete \`workspace/tmp/prep-merge/pr-{number}-body.md\`"
check_absent "prep-merge does not trap-delete a body a later gate still needs" .claude/commands/nase/prep-merge.md "trap 'rm -f \"\$PR_BODY_FILE\"' EXIT"

discuss=".claude/commands/nase/discuss-pr.md"
discuss_out=".claude/docs/discuss-pr-output.md"
discuss_submit=".claude/docs/discuss-pr-submit.md"
check_contains "discuss PR routes writes through the manifest gate" "$discuss" "external-write-action.py"
check_contains "discuss PR keeps analysis investigation-only" "$discuss" "investigation-only"
check_contains "discuss PR output offers the gated submit flow" "$discuss_out" "Submit review"
check_contains "discuss PR submit doc submits the review via manifest" "$discuss_submit" "pulls/{number}/reviews"
check_contains "discuss PR zero-draft path still reaches the gated submit step" "$discuss_out" "still continue into Step 8 with \`comments: []\`"
check_contains "discuss PR zero-draft submit goes through the same manifest payload" "$discuss_submit" "comments: []"
check_contains "review manifest rechecks evidence" "$discuss_submit" '--review-evidence "$REVIEW_DIR/record.json"'
check_contains "discuss PR self-authored zero-draft never posts" "$discuss_out" "state the verdict in chat only and write nothing to GitHub"
check_absent "discuss PR no longer skips Step 8 when no draft survives" "$discuss_out" "skip to the completion message"
check_absent "discuss PR body is no longer a bare LGTM" "$discuss_out" "\"LGTM\" or \"LGTM with nits\""
check_contains "discuss PR submit doc cleans the private review file after execute" "$discuss_submit" "rm -rf \"\$REVIEW_DIR\"   # after execute returns"
check_absent "discuss PR submit doc does not trap-delete the review file before execute" "$discuss_submit" "trap 'rm -rf \"\$REVIEW_DIR\"' EXIT"

sre="workspace/skills/docs/sre-alert-flow.md"
sre_signals="workspace/skills/docs/sre-alert-flow-signals.md"
check_absent "SRE flow does not start web apps" "$sre" "az webapp start"
check_absent "SRE flow does not swap slots" "$sre" "az webapp deployment slot swap"
check_absent "SRE signal routing does not start web apps" "$sre_signals" "az webapp start"
check_absent "SRE signal routing does not swap slots" "$sre_signals" "az webapp deployment slot swap"

repro="workspace/skills/agentic-repro-bug.md"
check_contains "browser repro requires a non-production test workspace" "$repro" "non-production test workspace"

ws_skip_summary
printf '\n--- safety boundary failures: %d ---\n' "$fail"
[ "$fail" -eq 0 ]
