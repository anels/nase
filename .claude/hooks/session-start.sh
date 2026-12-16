#!/usr/bin/env bash
# Sourced before `set -e`: on bash 3.2 a syntax error in a sourced file would otherwise
# end the shell with status 2 instead of reaching the `||` fallback below.
HOOK_DIR=${BASH_SOURCE[0]%/*}
[ "$HOOK_DIR" != "${BASH_SOURCE[0]}" ] || HOOK_DIR=.
# shellcheck source=../lib/hook-common.sh
{ [ -r "$HOOK_DIR/../lib/hook-common.sh" ] && . "$HOOK_DIR/../lib/hook-common.sh"; } 2>/dev/null \
  || {
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"[session-start] ERROR: hook-common.sh unavailable - cannot determine workspace"}}'
  exit 0
}

set -euo pipefail

NASE_ROOT=$(nase_root) || NASE_ROOT=""
if [ -z "$NASE_ROOT" ]; then
  # Static payload: this path runs before PYTHON is resolved, so it must not
  # depend on jq either.
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"[session-start] ERROR: not in a git repo — cannot determine workspace"}}'
  exit 0
fi

# Read the SessionStart payload (best-effort) so we can tell a compaction resume
# apart from a fresh start. Never block on a missing/empty stdin.
INPUT=""
if [ ! -t 0 ]; then
  INPUT=$(cat 2>/dev/null || true)
fi
SESSION_SOURCE=""
if [ -n "$INPUT" ] && command -v jq >/dev/null 2>&1; then
  SESSION_SOURCE=$(printf '%s' "$INPUT" | jq -r '.source // empty' 2>/dev/null || true)
fi

DATE=$(date +%Y-%m-%d)
LOG="$NASE_ROOT/workspace/logs/$DATE.md"
mkdir -p "$NASE_ROOT/workspace/logs"
if [ ! -f "$LOG" ]; then
  printf "# Work Log — %s\n\n## Sessions\n\n" "$DATE" > "$LOG"
fi

# Detect Python interpreter — used for archival, skill sync, and date fallback
PYTHON=$(command -v python3 2>/dev/null || command -v python 2>/dev/null || command -v py 2>/dev/null || true)

# Print the configured languages as one context line. Config values are untrusted
# text on their way into the model context: control characters, Unicode line breaks,
# and `;` become spaces so a value cannot start a second line or forge a second field,
# and an over-long value is dropped whole rather than cut inside a multi-byte
# character. LC_ALL=C makes the byte-level patterns behave the same in every awk.
language_line() {
  local script="$HOOK_DIR/../scripts/nase_config.py"
  local key rc value conversation="" output="" warnings=""
  for key in conversation output; do
    rc=0
    value=$("$PYTHON" "$script" get --root "$NASE_ROOT" --section Language "$key" 2>/dev/null) || rc=$?
    case "$rc" in
      0) ;;
      3) value="" ;;
      4)
        value=""
        warnings+="[session-start] WARNING: workspace/config.md is ambiguous for Language/$key (conflicting values, a repeated heading, or an unclosed comment or code fence) - using English for it"$'\n'
        ;;
      5) return 1 ;;
      6)
        value=""
        warnings+="[session-start] WARNING: $key is set outside ## Language in workspace/config.md and was ignored - using English for it"$'\n'
        ;;
      *)
        value=""
        warnings+="[session-start] WARNING: nase_config.py failed (exit $rc) while reading Language/$key - using English for it"$'\n'
        ;;
    esac
    case "$key" in
      conversation) conversation=$value ;;
      output) output=$value ;;
    esac
  done
  printf '%s' "$warnings"
  LC_ALL=C LANG_CONVERSATION=$conversation LANG_OUTPUT=$output awk '
    function usable(v) {
      gsub(/\302\205|\342\200\250|\342\200\251/, " ", v)
      gsub(/[\001-\037\177;]/, " ", v)
      gsub(/^ +| +$/, "", v)
      if (v == "" || length(v) > 80)
        return "English (fallback: no usable value under ## Language in workspace/config.md)"
      return v
    }
    BEGIN {
      printf "[language] conversation: %s; output: %s; code identifiers: English.\n",
        usable(ENVIRON["LANG_CONVERSATION"]), usable(ENVIRON["LANG_OUTPUT"])
    }
  '
}

# Buffer all diagnostic stdout so we can emit a single SessionStart JSON envelope
# at the end. The envelope carries additionalContext (the diagnostic lines) plus
# reloadSkills:true when the skill-sync block actually mutated stub files —
# Claude Code 2.1.152+ then picks up the new/removed /nase:workspace:* commands
# without a session restart.
BUFFER=$(mktemp)
trap 'rm -f "$BUFFER"' EXIT

SKILL_SYNC_CHANGED=0

{
  # Commands carry no language preflight of their own; this line is how the
  # configured values reach them, again after every resume, clear, and compaction.
  CONFIG="$NASE_ROOT/workspace/config.md"
  if [ ! -f "$CONFIG" ]; then
    echo "[session-start] workspace/config.md not found - run /nase:init to set up this workspace (using English until then)."
  else
    language_line "$CONFIG" 2>/dev/null \
      || echo "[session-start] WARNING: workspace/config.md could not be read - using English"
  fi

  # Guard dependencies. The blocking guards refuse to inspect a payload without
  # their parser, so a missing dependency blocks tool calls instead of quietly
  # dropping protection; the telemetry hooks fail open and go silent. Either way
  # session start has to say so, because both outcomes change what the session
  # can safely do.
  if ! command -v jq >/dev/null 2>&1; then
    echo "[session-start] WARNING: jq not found — Bash and Atlassian guards block tool calls and telemetry is dropped; install it (brew install jq)"
  fi
  if [ -z "$PYTHON" ]; then
    echo "[session-start] WARNING: python3/python not found — archive and skill sync are skipped, telemetry is dropped, and the Bash/Jira guards block"
  fi

  # Check last backup status: surface errors AND last successful run timestamp.
  STATUS_FILE="$NASE_ROOT/workspace/logs/.backup-status"
  if [ -f "$STATUS_FILE" ]; then
    # A successful run logs its warnings before its closing `[OK] created` line, so the
    # last line alone hides them. Report the warnings of the last archive-producing run
    # plus every warning and error logged since the last successful run.
    BACKUP_ISSUES=$(awk '
      /\[WARNING\]/ { cur[++n] = $0; next }
      /\[ERROR\]/ { for (i = 1; i <= n; i++) out[++m] = cur[i]; out[++m] = $0; n = 0; next }
      /\[OK\] (created |synced |workspace unchanged since last archive)/ {
        m = 0
        if ($0 ~ /\[OK\] created /) for (i = 1; i <= n; i++) out[++m] = cur[i]
        n = 0
      }
      END {
        for (i = 1; i <= n; i++) out[++m] = cur[i]
        for (i = (m > 5 ? m - 4 : 1); i <= m; i++) print out[i]
      }' "$STATUS_FILE")
    if [ -n "$BACKUP_ISSUES" ]; then
      while IFS= read -r LAST; do
        echo "[session-start] WARNING: last backup had an issue — $LAST"
      done <<< "$BACKUP_ISSUES"
      echo "[session-start] Check .local-paths config or run /restore to verify data"
    fi
    # Only these stop-backup.sh lines mean an archive covers the workspace; the
    # throttle and retention-cleanup lines are [OK] too but prove nothing.
    # `synced` is the legacy wording still present in older status files.
    LAST_OK=$(awk '/\[OK\] (created |synced |workspace unchanged since last archive)/{last=$1} END{print last}' "$STATUS_FILE")
    if [ -n "$LAST_OK" ]; then
      echo "[session-start] last good backup: $LAST_OK"
      STALE_BEFORE=$(date -d '3 days ago' +%Y-%m-%dT%H:%M:%S 2>/dev/null \
        || date -v-3d +%Y-%m-%dT%H:%M:%S 2>/dev/null || true)
      if [ -n "$STALE_BEFORE" ] && [[ "$LAST_OK" < "$STALE_BEFORE" ]]; then
        echo "[session-start] WARNING: no successful backup in the last 3 days - check workspace/logs/.backup-status"
      fi
    else
      echo "[session-start] NOTE: no successful backup recorded yet in workspace/logs/.backup-status"
    fi
  fi

  RUNNING_MARK="$NASE_ROOT/.nase-locks/backup-running"
  if [ -f "$RUNNING_MARK" ] && [ -n "$(find "$RUNNING_MARK" -mmin +15 2>/dev/null)" ]; then
    echo "[session-start] WARNING: a backup started at $(head -n 1 "$RUNNING_MARK" 2>/dev/null) never finished; no archive was written by that run"
  fi

  # Item 4 — backup target reachability check
  LOCAL_PATHS="$NASE_ROOT/.local-paths"
  if [ -f "$LOCAL_PATHS" ]; then
    TARGET=$(grep -E '^backup-target=' "$LOCAL_PATHS" 2>/dev/null | head -1 | cut -d= -f2- || true)
    if [ -n "$TARGET" ] && ! ls "$TARGET" >/dev/null 2>&1; then
      echo "[session-start] WARNING: backup target not reachable: $TARGET"
      echo "[session-start] Check that drive/network share is mounted, or update .local-paths"
    fi
  fi


  TRENDS="$NASE_ROOT/workspace/kb/general/tech-trends.md"
  TRENDS_JOURNAL="$NASE_ROOT/.nase-locks/workspace-archive-tech-trends.json"
  if { [ -f "$TRENDS" ] && [ ! -L "$TRENDS" ]; } \
    || [ -e "$TRENDS_JOURNAL" ] || [ -L "$TRENDS_JOURNAL" ]; then
    if [ -z "$PYTHON" ]; then
      echo "[session-start] WARNING: python3/python not found — tech digest archival skipped (tech-trends.md may grow unbounded)"
    else
    if ! "$PYTHON" "$NASE_ROOT/.claude/scripts/workspace-archive.py" tech-trends --root "$NASE_ROOT"; then
      echo "[session-start] WARNING: tech digest archival failed; source was preserved"
    fi
    fi
  fi

  # Item 6 - sync workspace/skills/ → .claude/commands/nase/workspace/.
  # Do not create hidden native mirrors: they duplicate command discovery and
  # allow the same operational workflow to be model-invoked twice.
  # Exit code 10 means a stub changed, so Claude Code reloads the commands.
  SKILLS_DIR="$NASE_ROOT/workspace/skills"
  if [ -d "$SKILLS_DIR" ]; then
    if [ -z "$PYTHON" ]; then
      echo "[session-start] WARNING: python3/python not found — workspace skill sync skipped"
    else
      SYNC_RC=0
      # The sync report contains non-ASCII; a Windows Python otherwise encodes a pipe as cp1252.
      SYNC_OUTPUT=$(PYTHONIOENCODING=utf-8 "$PYTHON" "$NASE_ROOT/.claude/scripts/sync-workspace-skills.py" \
        --root "$NASE_ROOT" 2>&1) || SYNC_RC=$?
      if [ -n "$SYNC_OUTPUT" ]; then
        printf '%s\n' "$SYNC_OUTPUT"
      fi
      if [ "$SYNC_RC" -eq 10 ]; then
        SKILL_SYNC_CHANGED=1
      elif [ "$SYNC_RC" -ne 0 ]; then
        echo "[session-start] WARNING: workspace skill sync failed (exit $SYNC_RC)"
      fi
    fi
  fi


  if [ -f "$LOCAL_PATHS" ]; then
    REPOS=$(nase_local_repo_paths "$LOCAL_PATHS")
    HAS_COMMITS=0
    while IFS= read -r repo; do
      [ -z "$repo" ] && continue
      if [ ! -d "$repo" ]; then
        echo "[session-start] WARNING: .local-paths repo path not found: $repo"
        continue
      fi
      REPO_LOG=$(git -C "$repo" log --since="midnight" --oneline --branches 2>/dev/null || true)
      if [ -n "$REPO_LOG" ]; then
        HAS_COMMITS=1
        break
      fi
    done <<< "$REPOS"
    if [ "$HAS_COMMITS" -eq 1 ]; then
      echo "[session-start] You have commits today — consider running /nase:reflect to capture learnings"
    fi
  fi
  if [ "$SESSION_SOURCE" = "compact" ]; then
    echo "[session-start] Resuming after compaction. Re-read the effort doc named in the last session note before acting; treat the compaction summary as a claim, not evidence."
  fi
} > "$BUFFER"

# Emit consolidated SessionStart JSON envelope. reloadSkills:true is set when
# the skill-sync block mutated stub files (see top-of-file comment).
RELOAD="false"
if [ "$SKILL_SYNC_CHANGED" -eq 1 ]; then
  RELOAD="true"
fi

CONTEXT=$(cat "$BUFFER")

if command -v jq >/dev/null 2>&1; then
  jq -cn --arg ctx "$CONTEXT" --argjson reload "$RELOAD" '{
    hookSpecificOutput: {
      hookEventName: "SessionStart",
      additionalContext: $ctx,
      reloadSkills: $reload
    }
  }'
elif [ -n "$PYTHON" ]; then
  # jq is the usual carrier, but losing every diagnostic because one CLI is
  # absent is the failure mode this fallback exists to avoid.
  "$PYTHON" -c '
import json
import sys

print(json.dumps({
    "hookSpecificOutput": {
        "hookEventName": "SessionStart",
        "additionalContext": sys.argv[1],
        "reloadSkills": sys.argv[2] == "true",
    }
}))
' "$CONTEXT" "$RELOAD"
else
  printf '[session-start] WARNING: jq and python3 are missing; diagnostics not emitted\n' >&2
fi
