#!/usr/bin/env bats
# Bats suite for block-dangerous-git.sh on calls to shell functions the same command
# defines. The scanner reads a call to such a function as possibly git, because the body
# may forward `"$@"` to it. That blocked a helper that writes files from a heredoc
# (`w $n <<'EOF'`) as "git subcommand '$n' uses a variable". One test per helper shape
# that now passes, and one per shape that can still reach git and must stay denied.
# Each case sends the hook payload to the real hook.

HOOK=$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)/.claude/hooks/block-dangerous-git.sh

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

# --- helpers that cannot reach git ---------------------------------------------------

@test "allowed: file-writing helper called with a loop variable and a heredoc" {
  allowed $'w() { cat > "$1"; }\nfor n in a b; do w $n.md <<\'EOF\'\nhello\nEOF\ndone'
}

@test "allowed: file-writing helper called with a bare variable" {
  allowed $'w() { cat > "$1"; }\nw $n <<\'EOF\'\nhello\nEOF'
}

@test "allowed: helper called with a quoted variable path" {
  allowed $'w() { cat > "$1"; }\nw "$DIR/a.md" <<\'EOF\'\nhello\nEOF'
}

@test "allowed: helper called with a command substitution" {
  allowed $'w() { cat > "$1"; }\nw $(date +%s).md <<\'EOF\'\nhello\nEOF'
}

@test "allowed: helper that makes and enters a directory" {
  allowed $'mk() { mkdir -p "$1" && cd "$1"; }\nmk $n'
}

@test "allowed: helper next to a literal git read" {
  allowed $'w() { cat > "$1"; }\ngit status\nw $n <<\'EOF\'\nhello\nEOF'
}

@test "allowed: heredoc body that mentions git is data" {
  allowed $'w() { cat > "$1"; }\nw $n <<\'EOF\'\nrun git push to publish\nEOF'
}

# --- functions that can still reach git ----------------------------------------------

@test "denied: function forwarding to git with a dynamic subcommand" {
  denied $'g() { git "$1" "$2"; }\ng $sub x'
}

@test "denied: function forwarding a destructive call to git" {
  denied $'g() { git "$@"; }\ng reset --hard'
}

@test "denied: function that forwards through command git" {
  denied $'g() { command git "$@"; }\ng $sub x'
}

@test "denied: function that evals its arguments" {
  denied $'g() { eval "$@"; }\ng $sub x'
}

@test "denied: function that runs its first argument" {
  denied $'g() { "$@"; }\ng $sub x'
}

@test "denied: function with an unquoted positional git subcommand" {
  denied $'g() { git $1 x; }\ng $sub x'
}

@test "denied: function with a variable program name" {
  denied $'g() { $GIT $1 x; }\ng $sub x'
}

@test "denied: function that copies a positional into a variable first" {
  denied $'g() { local c=$1; git $c; }\ng $sub'
}

@test "denied: function chained to a forwarding function" {
  denied $'g() { h "$@"; }\nh() { git "$@"; }\ng $sub x'
}

@test "denied: inert helper beside a function that forwards to git" {
  denied $'g() { git "$@"; }\nw() { cat > "$1"; }\nw $n'
}

@test "denied: call that hands a git word to a non-forwarding body" {
  denied $'r() { find . -exec "$@" \\;; }\nr git reset --hard'
}
