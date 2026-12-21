#!/usr/bin/env bash
# The repo-guidance notice: which tool calls announce a target repo's guidance files.

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT" || exit 1

SCRATCH=$(mktemp -d)
trap 'rm -rf "$SCRATCH"' EXIT

failures=0
source "$ROOT/tests/lib/assert.sh"
source "$ROOT/tests/lib/repo-guidance-fixture.sh"
HOOK="$WS/.claude/hooks/repo-guidance-notice.sh"

# notice PAYLOAD - run the wrapper; the notice text lands in $SCRATCH/text.
notice() {
  printf '%s' "$1" | bash "$HOOK" >"$SCRATCH/out" 2>"$SCRATCH/err"
  status=${PIPESTATUS[1]}
  jq -r '.hookSpecificOutput.additionalContext // empty' "$SCRATCH/out" 2>/dev/null | tr -d '\r' >"$SCRATCH/text"
}

# says NAME PATTERN... - exit 0 and every pattern present.
says() {
  local name="$1" want
  shift
  for want in "$@"; do
    if [[ $status != 0 ]] || ! grep -Fq -- "$want" "$SCRATCH/text"; then
      fail "$name: wanted [$want], exit $status, got [$(cat "$SCRATCH/text" "$SCRATCH/err")]"
      return
    fi
  done
  pass "$name"
}

quiet() {
  if [[ $status == 0 && ! -s "$SCRATCH/out" && ! -s "$SCRATCH/err" ]]; then
    pass "$1"
  else
    fail "$1: exit $status, got [$(cat "$SCRATCH/out" "$SCRATCH/err")]"
  fi
}

repo alpha
printf 'See @docs/style.md\n' >"$SCRATCH/alpha/AGENTS.md"
mkdir -p "$SCRATCH/alpha/docs" "$SCRATCH/alpha/pkg/deep"
printf 'x\n' | tee "$SCRATCH/alpha/docs/style.md" "$SCRATCH/alpha/pkg/AGENTS.md" \
  "$SCRATCH/alpha/REVIEW.md" "$SCRATCH/alpha/CONTRIBUTING.md" "$SCRATCH/alpha/a.py" \
  "$SCRATCH/alpha/pkg/deep/b.py" >/dev/null
ALPHA=$(native "$SCRATCH/alpha")

# --- Announce once, again for new files, per agent, and after compaction ---
notice "$(payload s1 Read file_path "$ALPHA/a.py")"
says "the first touch lists the guidance files" "alpha" "AGENTS.md" "style.md" "Optional: CONTRIBUTING.md" "--ref origin/"
if grep -q 'REVIEW.md' "$SCRATCH/text"; then fail "REVIEW.md is left out"; else pass "REVIEW.md is left out"; fi
if [[ $(jq -r .hookSpecificOutput.hookEventName "$SCRATCH/out" | tr -d '\r') == PostToolUse ]]; then
  pass "the output names its event"
else
  fail "the output names its event"
fi
notice "$(payload s1 Read file_path "$ALPHA/a.py")"
quiet "a second touch says nothing"
notice "$(payload s1 Read file_path "$ALPHA/pkg/deep/b.py")"
says "a nested file is announced when it starts to apply" "pkg"
if grep -q 'style.md' "$SCRATCH/text"; then fail "files already announced are not repeated"; else pass "files already announced are not repeated"; fi
notice "$(payload s1 Read file_path "$ALPHA/a.py" agent-7)"
says "a subagent gets its own notice" "AGENTS.md"
notice "$(jq -nc --arg cwd "$WS_NATIVE" '{session_id: "s1", cwd: $cwd, hook_event_name: "PreCompact", trigger: "auto"}')"
quiet "PreCompact prints nothing"
notice "$(payload s1 Read file_path "$ALPHA/a.py")"
says "the notice returns after compaction" "AGENTS.md"
failed() { jq -c '.hook_event_name = "PostToolUseFailure" | del(.tool_response) | .error = "Exit code 1"'; }
notice "$(payload e1 Bash command "make -C $ALPHA test" | failed)"
says "a failed call announces" "AGENTS.md"
if [[ $(jq -r .hookSpecificOutput.hookEventName "$SCRATCH/out" | tr -d '\r') == PostToolUseFailure ]]; then
  pass "a failed call names its own event"
else
  fail "a failed call names its own event"
fi
notice "$(payload e2 Read file_path "$ALPHA/AGENTS.md" | failed)"
says "a failed Read does not count as read" "AGENTS.md"
notice "$(payload s1 Read file_path "$ALPHA/a.py" agent-7)"
quiet "compaction of the main session leaves a subagent's state"

# --- Reads count, so an already read file is not announced ---
notice "$(payload s2 Read file_path "$ALPHA/AGENTS.md")"
says "reading one file announces the rest" "style.md"
if grep -q -- '- .*AGENTS.md' "$SCRATCH/text"; then fail "a file just read is not listed"; else pass "a file just read is not listed"; fi
notice "$(payload s3 Bash command "git -C $ALPHA show origin/main:AGENTS.md; cat $ALPHA/docs/style.md")"
quiet "shell reads count"
notice "$(payload s5 Bash command "cd $ALPHA && cat AGENTS.md docs/style.md")"
quiet "shell reads after a cd count"
printf 'x\n' >"$SCRATCH/alpha/a b.md"
notice "$(payload s6 Bash command "git -C '$ALPHA' show 'HEAD:a b.md' HEAD:AGENTS.md 'HEAD:docs/style.md'")"
quiet "git show finds the repo before a quoted file name"
notice "$(payload s7 Bash command "cd $ALPHA/pkg && git show HEAD:AGENTS.md")"
if grep -q "pkg.AGENTS.md" "$SCRATCH/text" && ! grep -q "alpha.AGENTS.md" "$SCRATCH/text"; then
  pass "git show REF:PATH starts at the repo root"
else
  fail "git show REF:PATH starts at the repo root: $(cat "$SCRATCH/text")"
fi
repo beta
printf 'x\n' >"$SCRATCH/beta/AGENTS.md"
notice "$(payload s8 Bash command "cd $ALPHA; git --no-pager -C $(native "$SCRATCH/beta") show HEAD:AGENTS.md")"
if grep -q "alpha.AGENTS.md" "$SCRATCH/text"; then pass "git options before -C are understood"; else fail "git options before -C are understood: $(cat "$SCRATCH/text")"; fi
notice "$(payload s9 Bash command "cd $ALPHA; git -C \"\$OTHER\" show HEAD:AGENTS.md")"
if grep -q "alpha.AGENTS.md" "$SCRATCH/text"; then pass "an unknown git -C folder counts as no read"; else fail "an unknown git -C folder counts as no read: $(cat "$SCRATCH/text")"; fi
BETA=$(native "$SCRATCH/beta")
printf 'x\n' >"$WS/AGENTS.md"
n=0
for command in "ls -la $BETA/AGENTS.md" "find $BETA -name AGENTS.md" "cat $ALPHA/AGENTS.md; ls $BETA" \
  "cat AGENTS.md; git -C $BETA status" "cd $ALPHA && cat pkg/AGENTS.md; ls $BETA" "cat $BETA/CLAUDE.md; ls $BETA" \
  "git -C $BETA diff HEAD -- AGENTS.md" "git -C $BETA show --stat HEAD -- AGENTS.md" "(cd $BETA && ls); cat AGENTS.md" \
  "R=\$(cd $BETA && pwd); cat AGENTS.md" "(cd $BETA && ls) 2>&1; cat AGENTS.md" \
  "grep -n 'foo(' x.py; (cd $BETA && ls); cat AGENTS.md"; do
  n=$((n + 1))
  notice "$(payload "u$n" Bash command "$command")"
  says "naming a guidance file is not reading it: ${command%% *} $n" "beta"
done
notice "$(payload s4 Bash command "cat $ALPHA/pkg/AGENTS.md")"
if grep -q "alpha.AGENTS.md" "$SCRATCH/text"; then
  pass "reading a nested file does not count for the root file"
else
  fail "reading a nested file does not count for the root file: $(cat "$SCRATCH/text")"
fi

# --- Path forms ---
notice "$(payload f1 Grep path "$ALPHA/docs")"
says "Grep path" "AGENTS.md"
notice "$(payload f7 Glob pattern "$ALPHA/**/*.py")"
says "an absolute Glob pattern" "AGENTS.md"
notice "$(payload f2 Bash command "ls ../alpha")"
says "a path relative to cwd" "AGENTS.md"
repo "with space"
printf 'x\n' >"$SCRATCH/with space/CLAUDE.md"
notice "$(payload f3 Bash command "cat \"$SCRATCH/with space/x.py\"")"
says "a quoted path with a space" "CLAUDE.md"
mkdir -p "$HOME/src/homerepo/.git"
printf 'x\n' >"$HOME/src/homerepo/AGENTS.md"
notice "$(payload f4 Bash command "ls ~/src/homerepo")"
says "a home path" "homerepo"
n=0
# shellcheck disable=SC2016 # the payload holds the variable as text
for command in 'ls $HOME/src/homerepo' 'cd "${HOME}/src/homerepo" && ls' 'ls $env:USERPROFILE/src/homerepo'; do
  n=$((n + 1))
  notice "$(payload "h$n" Bash command "$command")"
  says "a home variable $n" "homerepo"
done
notice "$(payload f5 Bash command "make test" "" "$ALPHA")"
says "a session whose cwd is the target repo" "AGENTS.md"
notice "$(payload f6 PowerShell command "Get-Content -Path '$ALPHA/a.py'")"
says "PowerShell" "AGENTS.md"

repo bare
notice "$(payload s1 Read file_path "$(native "$SCRATCH/bare")/x")"
says "a repo without guidance says so" "no agent guidance file applies"
notice "$(payload s1 Read file_path "$(native "$SCRATCH/bare")/x")"
quiet "and says it once"

repo many
mkdir -p "$SCRATCH/many/.claude/rules"
long=$(printf 'n%.0s' {1..60})
for n in {10..30}; do printf 'x\n' >"$SCRATCH/many/.claude/rules/$long$n.md"; done
notice "$(payload s1 Read file_path "$(native "$SCRATCH/many")/x")"
says "a long list is cut with the command that prints the rest" "more" "repo_guidance.py"
if (($(wc -c <"$SCRATCH/text") < 2000 && $(grep -c '^- .*\.md$' "$SCRATCH/text") <= 10)); then
  pass "the notice stays under 2,000 characters and 10 files"
else
  fail "the notice stays under 2,000 characters and 10 files: $(wc -c <"$SCRATCH/text")"
fi

repo wide
mkdir -p "$SCRATCH/wide/.claude/rules"
for n in {10..24}; do printf -- '---\npaths: "z/**"\n---\n' >"$SCRATCH/wide/.claude/rules/$n.md"; done
WIDE=$(native "$SCRATCH/wide")
notice "$(payload s1 Bash command "cat $WIDE/a/x $WIDE/z/y")"
more=$(sed -n 's/^- and [0-9]* more: //p' "$SCRATCH/text")
if [[ $(bash -c "$more" | grep -c '^rule') == 15 ]]; then
  pass "the printed command covers every touched path"
else
  fail "the printed command covers every touched path: $more"
fi
deep=$(printf 'd%.0s' {1..150})
paths=""
for n in 1 2 3 4 5; do paths+=" $WIDE/$deep$n/x"; done
notice "$(payload s2 Bash command "cat$paths $WIDE/z/y")"
notice "$(payload s2 Read file_path "$WIDE/z/y")"
says "rules the command could not cover are announced on the next touch" ".md"

repo wild
mkdir -p "$SCRATCH/wild/.claude/rules"
printf 'x\n' >"$SCRATCH/wild/.claude/rules/a.md"
name=$(WILD=$(native "$SCRATCH/wild") python3 -c 'import json, os
print(json.dumps({"session_id": "../../e\n", "cwd": os.environ["NASE_ROOT"], "hook_event_name": "PostToolUse", "tool_name": "Read", "tool_input": {"file_path": os.environ["WILD"] + "/x"}}))')
notice "$name"
says "an odd session id still announces" "wild"
if [[ -z $(find "$TMPDIR" "$SCRATCH" -maxdepth 1 -name 'e*' -newer "$SCRATCH/wild" ! -name err -print -quit) ]]; then
  pass "a session id cannot leave the state directory"
else
  fail "a session id cannot leave the state directory"
fi

# --- Repos that are not targets ---
notice "$(payload n1 Read file_path "$WS_NATIVE/../ws/README.md")"
quiet "no notice for the workspace"
git -C "$WS" worktree add -q "$SCRATCH/ws-tree" HEAD
notice "$(payload n1 Read file_path "$(native "$SCRATCH/ws-tree")/AGENTS.md")"
quiet "no notice for a worktree of the workspace"
mkdir -p "$HOME/.claude/plugins/p/.git"
printf 'x\n' >"$HOME/.claude/plugins/p/AGENTS.md"
notice "$(payload n1 Read file_path "$HOME_NATIVE/.claude/plugins/p/x.py")"
quiet "no notice under ~/.claude"
mkdir -p "$HOME/.git" "$HOME/loose"
notice "$(payload n1 Read file_path "$HOME_NATIVE/loose/x")"
quiet "a home directory under git is not a repo"
rm -rf "$HOME/.git"

# --- WSL paths, with the distro prefix pointed at the fixture ---
wsl_case() {
  python3 - "$WS_NATIVE" "$1" "${2:-}" <<'PY'
import sys
sys.path.insert(0, sys.argv[1] + "/.claude/hooks")
import repo_guidance_hook as hook
entries = ["//wsl.localhost/Ubuntu/home/me/a", "\\\\wsl$\\Debian\\home\\me\\b", "D:/repos/x"]
if sys.argv[2].startswith("one:"):
    entries = entries[:1]
print(hook.wsl_path(sys.argv[2].removeprefix("one:"), sys.argv[3] or "/home/me/a/x.py", hook.wsl_prefixes(entries)))
PY
}
wsl_expect() {
  local got
  got=$(wsl_case "$2" | tr -d '\r')
  if [[ "$got" == "$3" ]]; then pass "$1"; else fail "$1: got [$got]"; fi
}
wsl_expect "the only distro is used" 'one:wsl -e cat /home/me/a/x.py' '//wsl.localhost/Ubuntu/home/me/a/x.py'
wsl_expect "-d selects the distro" 'wsl.exe -d debian cat /home/me/a/x.py' '//wsl$/Debian/home/me/a/x.py'
wsl_expect "several distros without -d are skipped" 'wsl cat /home/me/a/x.py' 'None'
wsl_expect "an unknown distro is skipped" 'one:wsl -d Other cat /home/me/a/x.py' 'None'
wsl_expect "a command without wsl is not mapped" 'one:ls /home/me/a/x.py' 'None'
mkdir -p "$SCRATCH/distro/home/me/a/.git"
printf 'x\n' >"$SCRATCH/distro/home/me/a/AGENTS.md"
got=$(payload w1 Bash command 'wsl -e cat /home/me/a/x.py' | python3 -c '
import sys
sys.path.insert(0, sys.argv[1] + "/.claude/hooks")
import repo_guidance_hook as hook
hook.wsl_prefixes = lambda entries: {"ubuntu": (sys.argv[2], "")}
sys.exit(hook.main(["notice"]))' "$WS_NATIVE" "$(native "$SCRATCH/distro")")
if [[ "$got" == *AGENTS.md* ]]; then pass "a wsl command with a /home path is announced"; else fail "a wsl command with a /home path is announced: $got"; fi

want=//wsl.localhost/Ubuntu/home/me/a/x.py
for command in "one:wsl -e grep -d skip x" "one:wsl bash -lc 'date -d now; cat'" "wsl -u me -d Ubuntu -e cat" \
  "ls D:/tools/wsl; wsl -d Ubuntu -e cat" "one:timeout 60 wsl -e cat" "one:\$out = wsl -e cat" "one:if wsl -e test -f" "one:for i in 1; do wsl ls" \
  'one:bash -c "wsl -e cat' '& "C:/Windows/System32/wsl.exe" -d Ubuntu -e cat'; do
  got=$(wsl_case "$command" | tr -d '\r')
  if [[ $got == "$want" ]]; then pass "distro: $command"; else fail "distro: $command: $got"; fi
done
got=$(wsl_case "one:wsl -e cat" \~/a/x.py | tr -d '\r')
if [[ $got == "$want" ]]; then pass "~ in a wsl command is the distro home"; else fail "~ in a wsl command is the distro home: $got"; fi

got=$(wsl_case "timeout 60 wsl -d Ubuntu -- bash -lc" \~/a/x.py | tr -d '\r')
if [[ $got == "$want" ]]; then pass "~ after a wrapped wsl call"; else fail "~ after a wrapped wsl call: $got"; fi
for command in "grep -rn wsl.exe" "grep -rn wsl --include=*.sh" "timeout 60 wsl bash -lc"; do
  got=$(python3 - "$WS_NATIVE" "$command ~/a/x.py" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1] + "/.claude/hooks")
import repo_guidance_hook as hook
hook.local_paths = lambda workspace: ["//wsl.localhost/Ubuntu/home/me/a"]
found = [path.replace(os.sep, "/") for path in hook.Shell(sys.argv[2], ".").paths(".")]
home = os.path.expanduser("~").replace(os.sep, "/")
print(any(p.endswith("/wsl.localhost/Ubuntu/home/me/a/x.py") for p in found), f"{home}/a/x.py" in found)
PY
  )
  if [[ ${got//$'
'/} == "True True" ]]; then pass "~ next to wsl means either home: $command"; else fail "~ next to wsl means either home: $command: $got"; fi
done
got=$(wsl_case "one:cd /x && A=1 wsl.exe -e cat" | tr -d '\r')
if [[ $got == "$want" ]]; then pass "a wsl call after another command"; else fail "a wsl call after another command: $got"; fi

# Resolving a UNC name contacts that host, so only hosts the user configured may get through.
got=$(python3 - "$WS_NATIVE" <<'PY' | tr -d '\r'
import os
import sys
sys.path.insert(0, sys.argv[1] + "/.claude/hooks")
import repo_guidance_hook as hook
hook.local_paths = lambda workspace: ["//known/share/r"]
os.name = "nt"
shell = hook.Shell("", sys.argv[1])
names = ["//cdn.invalid/x.js", r"\\\\cdn.invalid\\x", "//known/share/r/x", "//wsl.localhost/U/home/me/x"]
print(*[shell.locate(name, sys.argv[1]) is not None for name in names])
PY
)
if [[ $got == "False False True True" ]]; then
  pass "a command cannot make the hook contact an unknown host"
else
  fail "a command cannot make the hook contact an unknown host: $got"
fi

# --- The wrapper starts Python only when the call can touch another repo ---
STUB="$SCRATCH/stub"
mkdir -p "$STUB"
printf '#!/usr/bin/env bash\necho started >"%s/started"\n' "$SCRATCH" >"$STUB/python3"
chmod +x "$STUB/python3"
# starts WANT NAME PAYLOAD
starts() {
  local got=no
  rm -f "$SCRATCH/started"
  printf '%s' "$3" | PATH="$STUB:$PATH" bash "$HOOK" >/dev/null 2>&1
  [[ -e "$SCRATCH/started" ]] && got=yes
  if [[ $got == "$1" ]]; then pass "Python start=$1: $2"; else fail "Python start=$1: $2"; fi
}
starts no "Read inside the workspace" "$(payload p Read file_path "$WS_NATIVE/README.md")"
starts no "relative command" "$(payload p Bash command 'git diff main...HEAD -- a/b.md 2>/dev/null | head -5')"
starts no "absolute command inside the workspace" "$(payload p Bash command "cat \"$WS_NATIVE/a b\" $WS_NATIVE/README.md https://example.com/x")"
starts no "Write whose content names other paths" "$(payload p Write file_path "$WS_NATIVE/n.md" | jq -c '.tool_input.content = "see /etc/x and ../y"')"
starts no "a response that names other paths" "$(payload p Bash command ls | jq -c '.tool_response = "/etc/x ~/y ../z"')"
# A cut over the whole payload grew with the square of the content and ran past the hook timeout.
python3 -c 'import json, os, sys
text = "x = compute(a, b)  # line\n" * 16000
root = os.environ["NASE_ROOT"]
call = {"cwd": root, "tool_name": "Write", "tool_input": {"file_path": root + "/n.py", "content": text}, "tool_response": {"content": text}}
open(sys.argv[1], "w").write(json.dumps(call))
call.update(tool_name="Bash", tool_input={"command": text})
open(sys.argv[2], "w").write(json.dumps(call))' "$(native "$SCRATCH/write.json")" "$(native "$SCRATCH/bash.json")"
SECONDS=0
starts no "a 400 KB Write inside the workspace" "$(cat "$SCRATCH/write.json")"
starts yes "a command too long to scan" "$(cat "$SCRATCH/bash.json")"
if ((SECONDS < 8)); then pass "large payloads stay fast"; else fail "large payloads stay fast: $SECONDS s"; fi
# shellcheck disable=SC2016 # the payload holds the variable as text
starts yes "a home variable" "$(payload p Bash command 'ls "$HOME/x"')"
starts yes "PreCompact" '{"session_id":"p","hook_event_name":"PreCompact"}'
starts yes "sibling directory with the same prefix" "$(payload p Bash command "ls $WS_NATIVE-other/x")"
starts yes "a home path" "$(payload p Bash command 'ls ~/x')"
starts yes "../x" "$(payload p Bash command 'ls ../x')"
starts yes "a climb out of an absolute workspace path" "$(payload p Bash command "ls $WS_NATIVE/../x")"
starts yes "an absolute path on a new line" "$(payload p Bash command $'ls\n/opt/x')"
starts yes "a wsl command" "$(payload p Bash command 'wsl -e ls')"
starts yes "cwd outside the workspace" "$(payload p Bash command ls "" "$ALPHA")"
starts yes "a payload without cwd" '{"tool_name":"Bash","tool_input":{"command":"ls"},"tool_response":""}'
starts no "a glob" "$(payload p Glob pattern '**/*.md')"
starts yes "a drive path with backslashes" "$(payload p Bash command 'type E:\other\x')"
export NASE_REPO_GUIDANCE=0
starts no "NASE_REPO_GUIDANCE=0" "$(payload p Bash command 'ls ../x')"
unset NASE_REPO_GUIDANCE

notice 'not json /x'
if [[ $status == 0 && ! -s "$SCRATCH/out" && $(wc -l <"$SCRATCH/err" | tr -d ' ') == 1 ]]; then
  pass "an unreadable payload fails open with one line"
else
  fail "an unreadable payload fails open with one line: exit $status, $(cat "$SCRATCH/err")"
fi

if jq -e '[.hooks.PreCompact[].hooks[].command | select(endswith("repo-guidance-notice.sh"))] | length == 1' \
  "$ROOT/.claude/settings.json" >/dev/null; then
  pass "the notice is registered on PreCompact"
else
  fail "the notice is registered on PreCompact"
fi
if jq -e '[.hooks.PostToolUseFailure[] | select(.matcher != null) | {matcher, command: .hooks[].command}
    | select(.command | endswith("repo-guidance-notice.sh"))] as $failure
  | [.hooks.PostToolUse[] | select(.hooks[].command | endswith("repo-guidance-notice.sh")) | .matcher]
  == ($failure | map(.matcher)) and ($failure | length == 1)' "$ROOT/.claude/settings.json" >/dev/null; then
  pass "the notice covers the same tools when a call fails"
else
  fail "the notice covers the same tools when a call fails"
fi

exit "$((failures > 0))"
