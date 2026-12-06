#!/usr/bin/env bats
# Bats suite for external-cli-write-guard.sh on read-only shapes that used to be blocked as
# "could not safely parse": a guarded read inside a command substitution, and a shell
# wrapper (`bash -c "$line"`) whose script is a named variable. Each case sends the hook
# payload to the real hook. One test per shape that now passes, and one per shape that
# must stay denied, so a later narrowing or widening fails here by name. Assertions are
# bare commands: a non-zero return fails the test.

HOOK=$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)/.claude/hooks/external-cli-write-guard.sh

guard() {
  jq -nc --arg c "$1" --arg d "$BATS_TEST_TMPDIR" \
    '{tool_name:"Bash",tool_input:{command:$c},cwd:$d}' | bash "$HOOK"
}

allowed() {
  run guard "$1"
  [ "$status" -eq 0 ]
}

denied() {
  run guard "$1"
  [ "$status" -eq 2 ]
  [[ "$output" == *"BLOCKED"* ]]
}

# --- a guarded read inside a command substitution -------------------------------------

@test "allowed: gh pr view with a loop variable inside echo and a substitution" {
  allowed 'for n in 365 366; do echo "== $n $(gh pr view $n -R UiPath/uipath-extensions --json title --jq .title)"; done'
}

@test "allowed: gh pr list inside a double-quoted substitution" {
  allowed 'echo "n: $(gh pr list)"'
}

@test "allowed: gh pr view captured into a variable" {
  allowed 'x=$(gh pr view 1 --json title); echo "$x"'
}

@test "allowed: gh pr view inside a backtick substitution" {
  allowed 'echo `gh pr view 1`'
}

@test "allowed: gh api GET read inside a substitution" {
  allowed 'echo "$(gh api repos/o/r/pulls/1)"'
}

@test "denied: gh pr merge inside a substitution is still a mutation" {
  denied 'echo "$(gh pr merge 1)"'
}

@test "denied: gh pr merge captured into a variable" {
  denied 'x=$(gh pr merge 1); echo "$x"'
}

@test "denied: gh api -X POST inside a substitution" {
  denied 'echo "$(gh api -X POST repos/o/r/issues)"'
}

@test "denied: substituted verb inside a substitution" {
  denied 'echo "$(gh pr $(echo merge) 1)"'
}

@test "denied: variable noun inside a substitution" {
  denied 'echo $(gh $v pr 1)'
}

@test "denied: variable program inside a substitution" {
  denied 'echo "$($X pr merge 1)"'
}

@test "denied: substituted GH_HOST before a gh read" {
  denied 'GH_HOST=$(echo evil.example) gh pr view 5'
}

@test "denied: gh mutation fed by a substituted gh read" {
  denied 'gh pr merge $(gh pr list --json number --jq .[0].number)'
}

# --- bash -c with a named variable as the script -------------------------------------

@test "allowed: bash -c over a literal list with no guarded CLI" {
  allowed 'for line in "uip a" "uip b"; do bash -c "$line"; done'
}

@test "allowed: bash -c over lines read from a file" {
  allowed 'while IFS= read -r line; do bash -c "$line"; done < cmds.txt'
}

@test "allowed: sh -c with redirected stderr after an echo" {
  allowed 'for line in "uip a" "uip b"; do echo "== $line"; sh -c "$line" 2>&1; done'
}

@test "allowed: zsh -c with a braced variable" {
  allowed 'for line in "uip a"; do zsh -c "${line}"; done'
}

@test "denied: bash -c over a list that names gh" {
  denied 'for line in "gh pr merge 1"; do bash -c "$line"; done'
}

@test "denied: bash -c over a list that names kubectl" {
  denied 'for line in "kubectl delete pod x"; do bash -c "$line"; done'
}

@test "denied: bash -c loop with a guarded CLI named only in a comment" {
  denied 'for line in "uip a"; do bash -c "$line"; done # terraform apply'
}

@test "denied: bash -c loop followed by a gh mutation" {
  denied 'for line in "uip a"; do bash -c "$line"; done; gh pr merge 1'
}

@test "denied: bash -c script built by a substitution" {
  denied 'bash -c "$(printf g)h pr merge 1"'
}

@test "denied: bash -c over a variable assigned from a substitution" {
  denied 'l=$(printf "g""h")" pr merge 1"; bash -c "$l"'
}

@test "denied: bash -c script that mixes text with a variable" {
  denied 'for line in "uip a"; do bash -c "$line pr merge"; done; echo "$(date)"; $X pr merge 1'
}

@test "denied: bash -c with a positional parameter script" {
  denied 'for line in "uip a"; do bash -c "$@"; done'
}

@test "denied: bash -c over lines from a process substitution naming gh" {
  denied 'while read -r line; do bash -c "$line"; done < <(gh pr list)'
}

@test "denied: variable piped into a shell" {
  denied 'echo "$line" | bash'
}

@test "denied: eval of a variable" {
  denied 'for line in "uip a"; do eval "$line"; done'
}
