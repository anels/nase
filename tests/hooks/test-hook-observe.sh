#!/usr/bin/env bash
# Observe mode in .claude/scripts/hook-dispatch.sh.
#
# Every case dispatches fixture hooks under a scratch NASE_ROOT, so no real guard
# runs and no real workspace/stats file is written.

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT" || exit 1

DISPATCH="$ROOT/.claude/scripts/hook-dispatch.sh"
SCRATCH=$(mktemp -d)
trap 'rm -rf "$SCRATCH"' EXIT

failures=0
source "$ROOT/tests/lib/assert.sh"

FIX="$SCRATCH/root"
LOG="$FIX/workspace/stats/hook-observe.jsonl"
mkdir -p "$FIX/.claude/hooks"

# A hook that records its stdin and arguments, writes both streams, and exits $FIXTURE_EXIT.
write_hook() {
  cat >"$FIX/.claude/hooks/$1" <<'SH'
#!/usr/bin/env bash
cat >"$NASE_ROOT/seen-stdin"
printf '%s\n' "$*" >"$NASE_ROOT/seen-args"
echo "fixture-stdout"
printf '%s\n' "${FIXTURE_REASON:-fixture-reason}" >&2
exit "${FIXTURE_EXIT:-2}"
SH
}

GUARDS="block-dangerous-git.sh jira-write-guard.sh atlassian-generic-write-guard.sh
external-cli-write-guard.sh confluence-size-guard.sh slack-send-guard.sh gh-api-read-guard.sh"
for name in probe.sh $GUARDS; do
  write_hook "$name"
done

PAYLOAD='{"tool_name":"Bash","session_id":"sess-1","tool_use_id":"toolu_1","tool_input":{"command":"echo sentinel-secret"}}'

# jq_true FILTER FILE, with the absolute jq so a fake on PATH cannot answer the check.
REAL_JQ=$(command -v jq)
jq_true() {
  "$REAL_JQ" -e "$1" "$2" >/dev/null
}

# dispatch OBSERVE_LIST HOOK [args...]  -> sets status; streams land in $SCRATCH/out and err
dispatch() {
  local list=$1
  shift
  rm -rf "$FIX/workspace" "$FIX/seen-stdin" "$FIX/seen-args"
  printf '%s\n' "$PAYLOAD" |
    NASE_ROOT="$FIX" NASE_HOOK_OBSERVE="$list" bash "$DISPATCH" "$@" \
      >"$SCRATCH/out" 2>"$SCRATCH/err"
  status=$?
}

log_lines() {
  if [ -f "$LOG" ]; then
    wc -l <"$LOG" | tr -d ' '
  else
    echo 0
  fi
}

# The default must still block, or every "exit 0" case below would prove nothing.
dispatch "" probe.sh
assert_cmd "unlisted hook that exits 2 still blocks" test "$status" -eq 2
assert_cmd "unlisted hook writes no observe line" test "$(log_lines)" -eq 0

FIXTURE_REASON=stderr-marker dispatch "other.sh, probe.sh" probe.sh first second
assert_cmd "observed hook that exits 2 gives exit 0" test "$status" -eq 0
assert_cmd "observed hook that exits 2 appends one line" test "$(log_lines)" -eq 1
assert_cmd "observe line has exactly ts, hook, tool_name, session_id, tool_use_id" jq_true '
  (.ts | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))
  and .hook == "probe.sh" and .tool_name == "Bash"
  and .session_id == "sess-1" and .tool_use_id == "toolu_1"
  and (keys == ["hook", "session_id", "tool_name", "tool_use_id", "ts"])' "$LOG"
assert_cmd "observe line leaves out stderr" bash -c '! grep -q stderr-marker "$1"' _ "$LOG"
assert_cmd "observe line leaves out the tool input" bash -c '! grep -q sentinel-secret "$1"' _ "$LOG"
assert_cmd "observed hook receives stdin unchanged" cmp -s "$FIX/seen-stdin" <(printf '%s\n' "$PAYLOAD")
assert_contains "observed hook receives its arguments" "$FIX/seen-args" "first second"
assert_contains "observed hook stdout passes through" "$SCRATCH/out" "fixture-stdout"
assert_cmd "would-block stderr is not re-emitted" bash -c '! grep -q stderr-marker "$1"' _ "$SCRATCH/err"

PAYLOAD='{"tool_name":"Bash"}' dispatch "probe.sh" probe.sh
assert_cmd "an absent id is logged as empty" jq_true \
  '.tool_name == "Bash" and .session_id == "" and .tool_use_id == ""' "$LOG"

for code in 0 1; do
  FIXTURE_EXIT=$code FIXTURE_REASON=$'first line\n\nlast line\n' dispatch "probe.sh" probe.sh
  assert_cmd "observed hook exit $code passes through" test "$status" -eq "$code"
  assert_cmd "observed hook exit $code writes no line" test "$(log_lines)" -eq 0
  assert_cmd "observed hook exit $code keeps its stderr byte for byte" \
    cmp -s "$SCRATCH/err" <(printf '%s\n' $'first line\n\nlast line\n')
  assert_contains "observed hook exit $code keeps its stdout" "$SCRATCH/out" "fixture-stdout"
done

for guard in $GUARDS; do
  FIXTURE_REASON="marker-$guard" dispatch "probe.sh,$guard" "$guard"
  assert_cmd "guard $guard in the list still exits 2" test "$status" -eq 2
  assert_contains "guard $guard in the list keeps its stderr" "$SCRATCH/err" "marker-$guard"
  assert_cmd "guard $guard in the list writes no line" test "$(log_lines)" -eq 0
done

# The list above is a copy. A seventh guard must be added here too.
dispatcher_guards=$(sed -n '/^is_guard_hook() {/,/^}/p' "$DISPATCH" | grep -oE '[a-z-]+\.sh' | sort)
assert_cmd "every guard in is_guard_hook is probed" \
  test "$dispatcher_guards" = "$(printf '%s\n' $GUARDS | sort)"

dispatch "other-probe.sh,probe.sh.bak" probe.sh
assert_cmd "a partial name match does not observe" test "$status" -eq 2

# A regular file where the log directory belongs makes the write fail on every OS and user.
rm -rf "$FIX/workspace"
mkdir -p "$FIX/workspace"
: >"$FIX/workspace/stats"
printf '%s\n' "$PAYLOAD" |
  NASE_ROOT="$FIX" NASE_HOOK_OBSERVE=probe.sh bash "$DISPATCH" probe.sh >/dev/null 2>"$SCRATCH/err"
status=$?
rm -rf "$FIX/workspace"
assert_cmd "unwritable log directory still exits 0" test "$status" -eq 0
assert_cmd "unwritable log directory prints one notice and nothing else" \
  cmp -s "$SCRATCH/err" <(echo "hook-dispatch: could not write the observe log for probe.sh")

# A jq that fails stands in for a missing one: the line must still be valid JSON.
mkdir -p "$SCRATCH/bin"
printf '#!/usr/bin/env bash\nexit 127\n' >"$SCRATCH/bin/jq"
chmod +x "$SCRATCH/bin/jq"
FIXTURE_REASON=stderr-marker PATH="$SCRATCH/bin:$PATH" dispatch "probe.sh" probe.sh
assert_cmd "without jq the observed hook still exits 0" test "$status" -eq 0
assert_cmd "without jq the line keeps all five fields, with empty ids" jq_true '
  .hook == "probe.sh" and .tool_name == "" and .session_id == "" and .tool_use_id == ""
  and (keys == ["hook", "session_id", "tool_name", "tool_use_id", "ts"])' "$LOG"
assert_cmd "without jq the line leaves out stderr" bash -c '! grep -q stderr-marker "$1"' _ "$LOG"

if [ "$failures" -eq 0 ]; then
  printf '\nhook observe tests passed.\n'
  exit 0
fi
printf '\n%d hook observe assertion(s) failed.\n' "$failures" >&2
exit 1
