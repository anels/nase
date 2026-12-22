#!/usr/bin/env bash
# The repo-guidance gate: the first edit in a target repo before its guidance was read.

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT" || exit 1

SCRATCH=$(mktemp -d)
trap 'rm -rf "$SCRATCH"' EXIT

failures=0
source "$ROOT/tests/lib/assert.sh"
source "$ROOT/tests/lib/repo-guidance-fixture.sh"
HOOKS="$WS/.claude/hooks"

# expect WANT_STATUS NAME SESSION FILE [AGENT]
expect() {
  payload "$3" Edit file_path "$4" "${5:-}" | bash "$HOOKS/repo-guidance-gate.sh" >"$SCRATCH/out" 2>"$SCRATCH/err"
  local got=${PIPESTATUS[1]} # a wrapper that is turned off exits before it reads stdin
  if [[ $got == "$1" ]]; then pass "$2"; else fail "$2: exit $got, $(cat "$SCRATCH/err")"; fi
}
read_file() { payload "$1" Read file_path "$2" | bash "$HOOKS/repo-guidance-notice.sh" >/dev/null 2>&1; }

repo alpha
mkdir -p "$SCRATCH/alpha/.claude/rules" "$SCRATCH/alpha/pkg"
printf 'x\n' | tee "$SCRATCH/alpha/AGENTS.md" "$SCRATCH/alpha/CONTRIBUTING.md" \
  "$SCRATCH/alpha/REVIEW.md" >/dev/null
printf -- '---\npaths: "*.sql"\n---\n' >"$SCRATCH/alpha/.claude/rules/sql.md"
ALPHA=$(native "$SCRATCH/alpha")

expect 2 "a first edit before reading is blocked" s1 "$ALPHA/a.py"
assert_contains "the message names the unread file" "$SCRATCH/err" "AGENTS.md"
if grep -Eq 'CONTRIBUTING|REVIEW|sql.md' "$SCRATCH/err"; then
  fail "optional, review, and unrelated rule files are not required"
else
  pass "optional, review, and unrelated rule files are not required"
fi
expect 0 "the second try passes" s1 "$ALPHA/a.py"
expect 2 "a subagent is judged on its own" s1 "$ALPHA/a.py" agent-1

read_file s2 "$ALPHA/AGENTS.md"
expect 0 "an edit after the read passes" s2 "$ALPHA/a.py"
expect 2 "a path-scoped rule is required once it applies" s2 "$ALPHA/q.sql"

# A rule file does not match its own `paths`, so its read must count without that filter.
read_file s6 "$ALPHA/AGENTS.md"
read_file s6 "$ALPHA/.claude/rules/sql.md"
expect 0 "an edit after reading its path-scoped rule passes" s6 "$ALPHA/q.sql"
read_file s7 "$ALPHA/AGENTS.md"
payload s7 Bash command "cat $ALPHA/.claude/rules/sql.md" |
  bash "$HOOKS/repo-guidance-notice.sh" >/dev/null 2>&1
expect 0 "a path-scoped rule read through the shell counts" s7 "$ALPHA/q.sql"

printf -- '---\npaths: "*.go"\n---\n@../../go-style.md\n' >"$SCRATCH/alpha/.claude/rules/go.md"
printf 'x\n' >"$SCRATCH/alpha/go-style.md"
read_file s8 "$ALPHA/AGENTS.md"
read_file s8 "$ALPHA/.claude/rules/go.md"
expect 2 "an unread import of a path-scoped rule is required" s8 "$ALPHA/a.go"
read_file s9 "$ALPHA/AGENTS.md"
read_file s9 "$ALPHA/.claude/rules/go.md"
read_file s9 "$ALPHA/go-style.md"
expect 0 "a read import of a path-scoped rule counts" s9 "$ALPHA/a.go"

mkdir -p "$SCRATCH/alpha/lib" "$SCRATCH/alpha/docs"
printf '@../docs/lib.md\n' >"$SCRATCH/alpha/lib/CLAUDE.md"
printf 'x\n' >"$SCRATCH/alpha/docs/lib.md"
for file in AGENTS.md lib/CLAUDE.md docs/lib.md; do read_file s10 "$ALPHA/$file"; done
expect 0 "a read import stored outside the nested folder counts" s10 "$ALPHA/lib/a.py"
repo gamma
printf '@style.md\n' >"$SCRATCH/gamma/AGENTS.md"
printf 'x\n' >"$SCRATCH/gamma/style.md"
expect 0 "editing a needed import passes" s11 "$(native "$SCRATCH/gamma")/style.md"

expect 0 "editing a guidance file passes" s3 "$ALPHA/AGENTS.md"
expect 0 "creating a guidance file passes" s3 "$ALPHA/pkg/CLAUDE.md"
expect 0 "a workspace edit passes" s3 "$WS_NATIVE/a.py"
repo bare
expect 0 "a repo without guidance passes" s3 "$(native "$SCRATCH/bare")/a.py"

NASE_REPO_GUIDANCE=0 expect 0 "NASE_REPO_GUIDANCE=0 turns it off" s4 "$ALPHA/a.py"
mv "$HOOKS/repo_guidance_hook.py" "$SCRATCH/away.py"
expect 0 "a missing Python file fails open" s4 "$ALPHA/a.py"
printf 'raise SystemError("boom")\n' >"$HOOKS/repo_guidance_hook.py"
expect 0 "a crash fails open" s4 "$ALPHA/a.py"
mv "$SCRATCH/away.py" "$HOOKS/repo_guidance_hook.py"

LOG="$WS/workspace/stats/hook-observe.jsonl"
payload s5 Edit file_path "$ALPHA/a.py" |
  NASE_HOOK_OBSERVE=repo-guidance-gate.sh bash "$WS/.claude/scripts/hook-dispatch.sh" repo-guidance-gate.sh \
    >"$SCRATCH/out" 2>"$SCRATCH/err"
status=$?
if [[ $status == 0 && $(wc -l <"$LOG" | tr -d ' ') == 1 ]] && jq -e '.hook == "repo-guidance-gate.sh" and .session_id == "s5"' "$LOG" >/dev/null; then
  pass "observe mode logs one line and lets the edit through"
else
  fail "observe mode logs one line and lets the edit through: exit $status, $(cat "$SCRATCH/err")"
fi
rm -rf "$WS/workspace"
mkdir -p "$WS/.nase-restore"
printf '{}\n' >"$WS/.nase-restore/transaction.json"
payload s12 Edit file_path "$ALPHA/a.py" |
  NASE_HOOK_OBSERVE=repo-guidance-gate.sh bash "$WS/.claude/scripts/hook-dispatch.sh" repo-guidance-gate.sh \
    >"$SCRATCH/out" 2>"$SCRATCH/err"
status=$?
if [[ $status == 0 && ! -e "$WS/workspace" ]]; then
  pass "observe mode writes nothing while a restore is pending"
else
  fail "observe mode writes nothing while a restore is pending: exit $status"
fi
if jq -e '.env.NASE_HOOK_OBSERVE | split(",") | index("repo-guidance-gate.sh")' "$ROOT/.claude/settings.json" >/dev/null; then
  pass "settings.json starts the gate in observe mode"
else
  fail "settings.json starts the gate in observe mode"
fi

exit "$((failures > 0))"
