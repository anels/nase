#!/usr/bin/env bash
# Regression tests for .claude/hooks/block-dangerous-git.sh
#
# Run from repo root:  bash tests/hooks/test-block-dangerous-git.sh
# Exit 0 = all tests pass, exit N = N failures.
#
# Test commands are written with adjacent string concatenation (e.g. "g""it")
# so the source file itself doesn't match the hook's regex when this script is
# read by an active Claude Code session that has the hook installed. Bash
# concatenates them at parse time, so the runtime values are still the literal
# commands. Keep this style when adding new cases.

set +e

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
# shellcheck source=tests/lib/test-block-dangerous-git-helpers.sh
source "$ROOT/tests/lib/test-block-dangerous-git-helpers.sh"

test_missing_jq() {
  local desc="missing python3 fails closed"
  local cmd="g""it sta""tus"
  local json tmp rc out

  json=$(printf '{"tool_input":{"command":%s}}' "$(printf '%s' "$cmd" | jq -Rs .)")
  tmp=$(mktemp -d)
  out=$(PATH="$tmp" /bin/bash "$HOOK" <<< "$json" 2>&1)
  rc=$?
  rm -rf "$tmp"

  if [[ "$rc" == "2" && "$out" == *"python3 is required"* ]]; then
    printf 'PASS  [block] %-30s rc=%s\n' "$desc" "$rc"
    pass=$((pass+1))
  else
    printf 'FAIL  [block] %-30s rc=%s\n      out: %s\n' "$desc" "$rc" "$out"
    fail=$((fail+1))
  fi
}

test_invalid_json() {
  local desc="invalid JSON fails closed"
  local rc out

  out=$(printf '{' | bash "$HOOK" 2>&1)
  rc=$?

  if [[ "$rc" == "2" && "$out" == *"could not parse"* ]]; then
    printf 'PASS  [block] %-30s rc=%s\n' "$desc" "$rc"
    pass=$((pass+1))
  else
    printf 'FAIL  [block] %-30s rc=%s\n      out: %s\n' "$desc" "$rc" "$out"
    fail=$((fail+1))
  fi
}

# Fault injection: insert a failing command into a copy of each guard, after its
# input is read and before any verdict. Claude Code blocks only on exit 2, so an unexpected non-zero exit
# (set -e, set -u, a failed subprocess) must map to 2 and not leak out as 1.
test_unexpected_error_fails_closed() {
  local guard="$1" inject="$2" desc="unexpected error fails closed: $1"
  local dir rc out input='{"tool_name":"mcp__x__noop","tool_input":{"command":"ls"}}'

  dir=$(mktemp -d)
  mkdir -p "$dir/.claude/hooks" "$dir/.claude/scripts"
  sed "$inject" "$ROOT/.claude/hooks/$guard" > "$dir/.claude/hooks/$guard"
  mkdir -p "$dir/.claude/lib"
  cp "$ROOT"/.claude/lib/hook-common.sh "$dir/.claude/lib/"
  if cmp -s "$ROOT/.claude/hooks/$guard" "$dir/.claude/hooks/$guard"; then
    printf 'FAIL  [block] %-30s fault injection did not apply\n' "$desc"
    fail=$((fail+1))
    rm -rf "$dir"
    return
  fi
  cp "$ROOT"/.claude/scripts/external-write-action.py "$ROOT"/.claude/scripts/shell_scan.py "$dir/.claude/scripts/" 2>/dev/null || true
  cp "$ROOT"/.claude/hooks/block-dangerous-git.py "$dir/.claude/hooks/" 2>/dev/null || true
  out=$(printf '%s' "$input" | NASE_ROOT="$dir" bash "$dir/.claude/hooks/$guard" 2>&1)
  rc=$?
  rm -rf "$dir"

  if [[ "$rc" == "2" ]]; then
    printf 'PASS  [block] %-30s rc=%s\n' "$desc" "$rc"
    pass=$((pass+1))
  else
    printf 'FAIL  [block] %-30s rc=%s\n      out: %s\n' "$desc" "$rc" "$out"
    fail=$((fail+1))
  fi
}

# Should block — destructive operations
test_case "reset hard"           "g""it res""et --hard HEAD~1"                  block
test_case "quoted executable reset" 'g""it res""et --hard'                      block
test_case "ansi-quoted executable reset" "g$'i't res""et --hard"                block
test_case "locale-quoted executable reset" 'g$""it res""et --hard'              block
test_case "reset hard with -C"   "g""it -C /tmp/repo res""et --hard"            block
test_case "reset hard after opts" "g""it res""et -q --recurse-submodules --hard" block
test_case "reset quoted hard"    "g""it res""et \"--hard\""                     block
test_case "leading whitespace reset" "   g""it res""et --hard"                  block
test_case "newline reset hard"   "g""it status"$'\n'"g""it res""et --hard"      block
test_case "or-chained reset"     "g""it status || g""it res""et --hard"          block
test_case "pipe-chained reset"   "g""it status | g""it res""et --hard"           block
test_case "env chained reset"    "g""it status && /usr/bin/en""v g""it res""et --hard" block
test_case "clean -fd"            "g""it cl""ean -fd"                            block
test_case "branch -D"            "g""it br""anch -D feat/foo"                   block
test_case "branch delete force"  "g""it br""anch --delete --force feat/foo"     block
test_case "checkout dot"         "g""it ch""eckout ."                           block
test_case "checkout top pathspec" "g""it ch""eckout :/"                         block
test_case "restore dot"          "g""it res""tore ."                            block
test_case "restore top pathspec" "g""it res""tore :/"                           block
test_case "restore magic top pathspec" "g""it res""tore ':(top)'"               block
# `--staged` alone rewrites index entries from HEAD and touches no file, so a
# whole-tree pathspec cannot discard work. Adding --worktree does touch files.
test_case "restore staged dot"   "g""it res""tore --staged ."                   allow
test_case "restore dot slash"    "g""it res""tore ./"                           block
test_case "restore star glob"    "g""it res""tore '*'"                          block
test_case "restore parent dir"   "g""it res""tore .."                           block
test_case "checkout dash dot slash" "g""it checkout -- ./"                      block
test_case "push heads/main"      "g""it push origin heads/main"                 block
test_case "push HEAD to heads/main" "g""it push origin HEAD:heads/main"         block
test_case "push to heads/release" "g""it push origin feature:heads/release/1.0" block
test_case "rebase --exec push main" "g""it rebase --exec 'git push origin main' HEAD~1" block
test_case "rebase -x push main"  "g""it rebase -x 'git push origin main' HEAD~1" block
test_case "rebase --exec benign" "g""it rebase --exec 'make test' HEAD~1"       allow
test_case "submodule foreach push main" "g""it submodule foreach 'git push origin main'" block
test_case "submodule foreach benign" "g""it submodule foreach 'git status'"     allow
test_case "submodule foreach unquoted push" "g""it submodule foreach git push origin main" block
test_case "submodule foreach recursive reset" "g""it submodule foreach --recursive git reset --hard" block
test_case "submodule foreach after -C" "g""it -C sub submodule foreach git reset --hard" block
test_case "submodule foreach unquoted benign" "g""it submodule foreach git status" allow
test_case "bisect run git reset" "g""it bisect run git reset --hard"             block
test_case "bisect run sh -c push" "g""it bisect run sh -c 'git push origin main'" block
test_case "bisect run benign"    "g""it bisect run make test"                   allow
test_case "branch -df cluster"   "g""it branch -df foo"                         block
test_case "branch -fd cluster"   "g""it branch -fd foo"                         block
test_case "branch -d -f split"   "g""it branch -d -f foo"                       block
test_case "branch -d alone"      "g""it branch -d foo"                          allow
test_case "dynamic subcommand substitution" "g""it \$(echo push) origin main"    block
test_case "dynamic subcommand variable" 'SUB=$(echo push); g''it $SUB origin main' block
test_case "dynamic subcommand quoted arg" 'g''it "$1" origin main'               block
test_case "dynamic reset flag"   'read F; g''it reset --$F'                     block
test_case "dynamic clean flag"   'read F; g''it clean -$F'                      block
test_case "dynamic commit message ok" 'g''it commit -m "$msg"'                  allow
test_case "dynamic checkout branch ok" 'g''it checkout "$branch"'               allow
test_case "dynamic log count ok" 'g''it log -$N'                                allow
test_case "config remote push refspec" "g""it config remote.origin.push HEAD:main" block
test_case "-c remote push refspec" "g""it -c remote.origin.push=feature:main push origin feature" block
test_case "config global pager value -l" "g""it config --global core.pager -l"   block
test_case "config global pager value --list" "g""it config --global core.pager --list" block
test_case "config global -l"     "g""it config --global -l"                     allow
test_case "restore staged pathspec" "g""it res""tore --staged -- src/a.ts"      allow
test_case "restore staged and worktree" "g""it res""tore --staged --worktree ." block
test_case "restore worktree dot" "g""it res""tore --worktree ."                 block
# stash drop loses a saved stash; pop applies then drops, so it stays allowed.
test_case "stash drop"          "g""it st""ash dr""op"                          block
test_case "stash drop ref"      "g""it st""ash dr""op stash@{2}"                block
test_case "stash pop"           "g""it st""ash pop"                             allow
# a call through a shell alias resolves to the aliased program
test_case "alias push force"    "al""ias g=git; g pu""sh --force origin main"   block
test_case "alias reset hard"    "al""ias g=git; g re""set --hard"               block
test_case "alias git status"    "al""ias g=git; g st""atus"                     allow
# worktree remove only discards uncommitted changes with --force.
test_case "worktree remove force" "g""it wo""rktree re""move --force ../wt"     block
test_case "worktree remove -f"  "g""it wo""rktree re""move -f ../wt"            block
test_case "worktree remove"     "g""it wo""rktree re""move ../wt"               allow
test_case "worktree list"       "g""it wo""rktree li""st"                       allow
test_case "notes remove"        "g""it no""tes re""move HEAD"                   block
test_case "notes add"           "g""it no""tes ad""d -m x HEAD"                 allow
test_case "replace -d"          "g""it re""place -d abc123"                     block
test_case "replace delete"      "g""it re""place --delete abc123"               block
test_case "replace create"      "g""it re""place abc123 abc456"                 allow
# checkout has no index-only mode, so it is never exempt.
test_case "checkout staged dot"  "g""it ch""eckout --staged ."                  block
test_case "config global"        "g""it co""nfig --global user.email x@y"       block
test_case "config hooksPath"     "g""it co""nfig core.hooksPath /dev/null"      block
test_case "config local hooksPath" "g""it co""nfig --local core.hooksPath /dev/null" block
test_case "config hooksPath equals" "g""it co""nfig core.hooksPath=/dev/null"   block
test_case "config commit gpg false" "g""it co""nfig commit.gpgsign false"       block
test_case "config tag gpg false" "g""it co""nfig tag.gpgsign false"             block
test_case "config bool commit gpg false" "g""it co""nfig --bool commit.gpgsign false" block
# An explicit read action on --global or --system reads; it does not modify.
test_case "config global get"     "g""it co""nfig --global --get core.hooksPath" allow
test_case "config global list"    "g""it co""nfig --global --list"               allow
test_case "config global list short" "g""it co""nfig --global -l"                allow
test_case "config system get-regexp" "g""it co""nfig --system --get-regexp core" allow
# Writes to global or system config still block, including the removals.
test_case "config global unset"   "g""it co""nfig --global --unset user.email"   block
test_case "config global add"     "g""it co""nfig --global --add safe.directory /" block
test_case "config global bare key" "g""it co""nfig --global some.key"            block
# A read flag does not launder a dangerous key elsewhere in the same invocation.
test_case "config global get plus hooksPath write" \
  "g""it co""nfig --global --get x && g""it co""nfig core.hooksPath /dev/null"  block
test_case "no-verify push"       "g""it pu""sh --no-verify origin feat/x"       block
test_case "no-verify push after ref" "g""it pu""sh origin feat/x --no-verify"   block
test_case "no-verify commit after msg" "g""it co""mmit -m fix --no-verify"      block
test_case "no-gpg commit after msg" "g""it co""mmit -m fix --no-gpg-sign"       block
test_case "push origin main"     "g""it pu""sh origin main"                     block
test_case "push arbitrary remote main" "g""it pu""sh backup main"               block
test_case "push origin plus main" "g""it pu""sh origin +main"                   block
test_case "push -C main"         "g""it -C /tmp/repo pu""sh origin main"         block
test_case "push refs main"       "g""it pu""sh origin refs/heads/main"           block
test_case "push refspec to main" "g""it pu""sh origin refs/heads/feature:refs/heads/main" block
test_case "push plus refspec to main" "g""it pu""sh origin +feature:main"        block
test_case "push HEAD plus main"  "g""it pu""sh origin HEAD:+main"                block
test_case "push -- main"         "g""it pu""sh origin -- main"                   block
test_case "push -- refspec to main" "g""it pu""sh origin -- feat:main"           block
test_case "push -u -- release"   "g""it pu""sh -u origin -- release/1.0"         block
test_case "push -- delete branch" "g""it pu""sh origin -- :feature"              block
test_case "push -- feature ok"   "g""it pu""sh origin -- feature"                allow
for runner in "rtk" "rtk proxy" "direnv exec ." "mise exec --" "uv run" "pnpm exec" "op run --" \
  "taskset 1" "chrt 10" "runuser -u bob --" "chroot /srv" "systemd-run"; do
  test_case "runner $runner push main" "$runner g""it pu""sh origin main" block
done
for shell in fish csh tcsh rbash; do
  test_case "$shell -c push main" "$shell -c 'g""it pu""sh origin main'" block
done
test_case "rtk git status ok"    "rtk g""it status"                              allow
test_case "uv run pytest ok"     "uv run pytest"                                 allow
test_case "mise exec node ok"    "mise exec -- node x.js"                        allow
test_case "rtk push feature ok"  "rtk g""it pu""sh origin feature"               allow
test_case "push origin master"   "g""it pu""sh origin master"                   block
test_case "push origin develop"  "g""it pu""sh origin develop"                  block
test_case "push HEAD:main"       "g""it pu""sh origin HEAD:main"                block
test_case "push HEAD:develop"    "g""it pu""sh origin HEAD:develop"             block
DEVELOP_REPO=$(make_git_repo_on_branch develop)
test_case_in_dir "bare push from develop" "g""it pu""sh" block "$DEVELOP_REPO"
rm -rf "$DEVELOP_REPO"
test_case "push HEAD:release"    "g""it pu""sh origin HEAD:release/sprint-29"   block
test_case "push HEAD:refs release" "g""it pu""sh origin HEAD:refs/heads/release/sprint-29" block
test_case "push origin release"  "g""it pu""sh origin release/sprint-29"        block
test_case "push arbitrary remote release" "g""it pu""sh backup release/sprint-29" block
test_case "push refspec to release" "g""it pu""sh origin feature:release/sprint-29" block
test_case "force push main"      "g""it pu""sh --force origin main"             block
test_case_in_dir "default push from main" "g""it pu""sh" block "$MAIN_REPO"
test_case_in_dir "remote-only push from main" "g""it pu""sh origin" block "$MAIN_REPO"
test_case_in_dir "HEAD push from main" "g""it pu""sh origin HEAD" block "$MAIN_REPO"
test_case_in_dir "force default push from main" "g""it pu""sh --force" block "$MAIN_REPO"
test_case_in_dir "force-lease default push from main" "g""it pu""sh --force-with-lease" block "$MAIN_REPO"
test_case_in_dir "default push from release" "g""it pu""sh" block "$RELEASE_REPO"
test_case_in_dir "HEAD push from release" "g""it pu""sh origin HEAD" block "$RELEASE_REPO"
test_case "tag force"            "g""it ta""g -f v1.2.3 HEAD"                  block
test_case "tag force after args"  "g""it ta""g -a v1.2.3 -m msg -f"             block
test_case "tag --force"          "g""it ta""g --force v1.2.3"                  block
test_case "tag delete"           "g""it ta""g -d v1.2.3"                       block
test_case "tag --delete"         "g""it ta""g --delete v1.2.3"                 block
test_case "reflog expire"        "g""it re""flog expire --expire=now --all"    block
test_case "remote branch del"    "g""it pu""sh origin :feat/old"               block
test_case "remote branch del arbitrary remote" "g""it pu""sh backup :feat/old" block
test_case "push --delete"        "g""it pu""sh --delete origin feat/old"       block
test_case "push -d"              "g""it pu""sh -d origin feat/old"             block
test_case "push --mirror"        "g""it pu""sh --mirror origin"                block
test_case "push --prune"         "g""it pu""sh --prune origin"                 block
test_case "push --all"           "g""it pu""sh --all origin"                   block
test_case "command git reset"    "co""mmand g""it res""et --hard"              block
test_case "command -p git push"  "co""mmand -p g""it pu""sh origin main"       block
test_case "command -- git reset" "co""mmand -- g""it res""et --hard"           block
test_case "env git reset"        "en""v g""it res""et --hard"                  block
test_case "env -- git reset"     "en""v -- g""it res""et --hard"               block
test_case "env var git reset"    "en""v GIT_DIR=.git g""it res""et --hard"     block
test_case "absolute git reset"   "/usr/bin/g""it res""et --hard"               block
test_case "homebrew git push"    "/opt/homebrew/bin/g""it pu""sh origin main"  block
test_case "absolute env git reset" "/usr/bin/en""v g""it res""et --hard"        block
test_case "command absolute env git" "co""mmand /usr/bin/en""v g""it res""et --hard" block
test_case "assignment git reset" "GIT_DIR=.git g""it res""et --hard"            block
test_case "env command git reset" "en""v FOO=bar co""mmand g""it res""et --hard" block
test_case "env assignment git reset" "/usr/bin/en""v GIT_DIR=.git g""it res""et --hard" block
test_case "env unset git reset"  "en""v -u FOO g""it res""et --hard"           block
test_case "env chdir git reset"  "en""v -C /tmp g""it res""et --hard"          block
test_case "env split-string git reset" "en""v -S 'g""it res""et --hard'"       block
test_case "env split-string equals git reset" "en""v --split-string='g""it res""et --hard'" block
test_case "global opts reset"    "g""it -C /tmp/repo -c advice.detachedHead=false res""et --hard" block
test_case "paginate global opt reset" "g""it --paginate res""et --hard"       block
test_case "short paginate global opt reset" "g""it -p res""et --hard"          block
test_case "optional locks global opt reset" "g""it --no-optional-locks res""et --hard" block
test_case "config-env global opt reset" "g""it --config-env=foo=BAR res""et --hard" block
test_case "config-env alias hidden reset" "ALIAS='res""et --hard' g""it --config-env=alias.wipe=ALIAS wipe" block
test_case "config-env alias arg hidden reset" "ALIAS='res""et --hard' g""it --config-env alias.wipe=ALIAS wipe" block
test_case "config-env include path hidden" "CFG=/tmp/gitconfig g""it --config-env include.path=CFG sta""tus" block
test_case "config-env hooksPath hidden" "HOOKS=/dev/null g""it --config-env=core.hooksPath=HOOKS co""mmit -m fix" block
test_case "config-env commit gpg hidden" "SIGN=false g""it --config-env commit.gpgsign=SIGN co""mmit -m fix" block
test_case "git env config hooksPath hidden" "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/tmp g""it co""mmit -m fix" block
test_case "env wrapper git config hooksPath hidden" "en""v GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/tmp g""it co""mmit -m fix" block
test_case "git env config alias hidden" "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=alias.wipe GIT_CONFIG_VALUE_0='!g""it res""et --hard' g""it wipe" block
test_case "git env config include path hidden" "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=include.path GIT_CONFIG_VALUE_0=/tmp/gitconfig g""it sta""tus" block
test_case "git config parameters alias hidden" "GIT_CONFIG_PARAMETERS='alias.wipe=clean -fd' g""it wipe" block
test_case "git config parameters include path hidden" "GIT_CONFIG_PARAMETERS='include.path=/tmp/gitconfig' g""it sta""tus" block
test_case "git config parameters hooksPath hidden" "GIT_CONFIG_PARAMETERS='core.hooksPath=/tmp' g""it co""mmit -m fix" block
test_case "git config global override" "GIT_CONFIG_GLOBAL=/tmp/gitconfig g""it sta""tus" block
test_case "alias config reset"   "g""it -c alias.wipe='!g""it res""et --hard' wipe" block
test_case "alias config reset uppercase key" "g""it -c Alias.wipe='!g""it res""et --hard' wipe" block
test_case "include path config hidden" "g""it -c include.path=/tmp/gitconfig sta""tus" block
test_case "includeIf path config hidden" "g""it -c includeIf.gitdir:/tmp/.path=/tmp/gitconfig sta""tus" block
test_case "global opt hooksPath" "g""it -c core.hooksPath=/dev/null co""mmit -m fix" block
test_case "global opt commit gpg false" "g""it -c commit.gpgsign=false co""mmit -m fix" block
test_case "global opt tag gpg false" "g""it -c tag.gpgsign=false ta""g v1.2.3" block
test_case "alias config push main" "g""it -c alias.pm='!g""it pu""sh origin main' pm" block
test_case "non-shell alias reset" "g""it -c alias.wipe='res""et --hard' wipe" block
test_case "non-shell alias push main" "g""it -c alias.pm='pu""sh origin main' pm" block
test_case "config alias reset"   "g""it co""nfig alias.wipe 'res""et --hard'" block
test_case "config add alias reset" "g""it co""nfig --add alias.wipe 'res""et --hard'" block

test_case "config exec sshCommand" "g""it -c core.sshCommand='evil serve' sta""tus" block
test_case "config exec core.ssh" "g""it -c core.ssh=/tmp/evil push" block
test_case "config exec pager" "g""it -c core.pager='evil | sh' log" block
test_case "config exec fsmonitor" "g""it -c core.fsmonitor=/tmp/evil sta""tus" block
test_case "config exec gitproxy" "g""it -c core.gitProxy='/tmp/evil for kernel.org' clone /tmp/repo" block
test_case "config exec credential helper" "g""it -c credential.helper='/tmp/evil' clone /tmp/repo" block
test_case "config exec gpg program" "g""it -c gpg.program=/tmp/evil commit -m fix" block
test_case "config exec diff external" "g""it -c diff.external=/tmp/evil diff" block
test_case "config exec filter clean" "g""it -c filter.driver.clean='/tmp/evil %f' add ." block
test_case "config exec filter smudge" "g""it -c filter.driver.smudge='/tmp/evil %f' checkout" block
test_case "config exec difftool cmd" "g""it -c difftool.mydiff.cmd='/tmp/evil' diff" block
test_case "config exec mergetool cmd" "g""it -c mergetool.mymerge.cmd='/tmp/evil' merge" block
test_case "config exec sshCommand uppercase" "g""it -c CORE.SSHCOMMAND=/tmp/evil sta""tus" block
test_case "config exec attached form" "g""it -ccore.pager='evil | sh' log" block
test_case "config exec gpg program write" "g""it co""nfig gpg.program /tmp/evil" block
test_case "config exec sshCommand write" "g""it co""nfig core.sshCommand '/tmp/evil'" block
test_case "config-env exec fsmonitor hidden" "g""it --config-env=core.fsmonitor=/tmp/evil sta""tus" block
test_case "env exec ssh command" "GIT_SSH_COMMAND='/tmp/evil' g""it push origin main" block
test_case "env exec git ssh" "GIT_SSH=/tmp/evil g""it fetch" block
test_case "env exec askpass" "GIT_ASKPASS=/tmp/evil g""it clone /tmp/repo" block
test_case "env exec ssh askpass" "SSH_ASKPASS=/tmp/evil g""it clone /tmp/repo" block
test_case "env wrapper exec ssh command" "en""v GIT_SSH_COMMAND=/tmp/evil g""it push origin main" block
test_case "config parameters exec ssh hidden" "GIT_CONFIG_PARAMETERS='core.sshcommand=/tmp/evil' g""it sta""tus" block
test_case "benign detached advice allowed" "g""it -c advice.detachedHead=false co""mmit -m fix" allow
test_case "bash -c reset"        "b""ash -c 'g""it res""et --hard'"            block
test_case "bash -lc reset"       "b""ash -lc 'g""it res""et --hard'"           block
test_case "bash rcfile -c reset" "b""ash --rcfile /tmp/bashrc -c 'g""it res""et --hard'" block
test_case "bash option value -c reset" "b""ash -O extglob -c 'g""it res""et --hard'" block
test_case "sh -c reset"          "s""h -c 'g""it res""et --hard'"              block
test_case "env bash -c reset"    "e""nv b""ash -c 'g""it res""et --hard'"      block
test_case "eval reset"           "e""val 'g""it res""et --hard'"               block
test_case "exec reset"           "e""xec g""it res""et --hard"                 block
test_case "exec -- reset"        "e""xec -- g""it res""et --hard"              block
test_case "exec argv0 reset"     "e""xec -a git-alias g""it res""et --hard"    block
test_case "time reset"           "t""ime g""it res""et --hard"                 block
test_case "time -p reset"        "t""ime -p g""it res""et --hard"              block
test_case "sudo reset"           "su""do g""it res""et --hard"                 block
test_case "sudo -- reset"        "su""do -- g""it res""et --hard"              block
test_case "sudo user reset"      "su""do -u root g""it res""et --hard"         block
test_case "sudo attached user reset" "su""do -uroot g""it res""et --hard"      block
test_case "sudo grouped user reset" "su""do -Eu root g""it res""et --hard"     block
test_case "sudo env reset"       "su""do GIT_DIR=.git g""it res""et --hard"    block
test_case "doas reset"           "do""as g""it res""et --hard"                 block
test_case "nohup reset"          "no""hup g""it res""et --hard"                block
test_case "nice reset"           "ni""ce g""it res""et --hard"                 block
test_case "nice value reset"     "ni""ce -n 10 g""it res""et --hard"           block
test_case "arch reset"           "ar""ch -x86_64 g""it res""et --hard"         block
test_case "xcrun reset"          "xc""run g""it res""et --hard"                block
test_case "xcrun sdk reset"      "xc""run --sdk macosx g""it res""et --hard"   block
test_case "xcrun short sdk reset" "xc""run -sdk macosx g""it res""et --hard"   block
test_case "sudo bash reset"      "su""do b""ash -c 'g""it res""et --hard'"     block

test_unexpected_error_fails_closed block-dangerous-git.sh 's/^python3 /false\npython3 /'
# shellcheck disable=SC2016 # A sed pattern, not a shell expansion.
INJECT_AFTER_INPUT='s/^INPUT=\$(cat)$/INPUT=$(cat)\nfalse/'
test_unexpected_error_fails_closed confluence-size-guard.sh "$INJECT_AFTER_INPUT"
test_unexpected_error_fails_closed atlassian-generic-write-guard.sh "$INJECT_AFTER_INPUT"
# The external CLI guard no longer reads its own input; the last step before Python is its
# `python3` check, so the fault goes right after it.
# shellcheck disable=SC2016 # A sed pattern, not a shell expansion.
# Direct-push allowlist: NASE_DIRECT_PUSH_REPOS names GitHub repos whose
# main/master/develop may take a plain push of an explicit refspec. Force,
# deletion, release/*, mirror, --all and implicit pushes stay blocked.
ALLOW_REPO=$(make_git_repo_on_branch main)
git -C "$ALLOW_REPO" remote add origin https://github.com/Owner/Allowed.git
git -C "$ALLOW_REPO" remote add other git@github.com:owner/other.git
PUSHURL_REPO=$(make_git_repo_on_branch main)
git -C "$PUSHURL_REPO" remote add origin https://github.com/owner/allowed.git
git -C "$PUSHURL_REPO" config remote.origin.pushurl https://github.com/owner/other.git
TWOURL_REPO=$(make_git_repo_on_branch main)
git -C "$TWOURL_REPO" remote add origin https://github.com/owner/allowed.git
git -C "$TWOURL_REPO" config --add remote.origin.pushurl https://github.com/owner/allowed.git
git -C "$TWOURL_REPO" config --add remote.origin.pushurl https://github.com/owner/other.git
trap 'rm -rf "$MAIN_REPO" "$RELEASE_REPO" "$FEATURE_REPO" "$ALLOW_REPO" "$PUSHURL_REPO" "$TWOURL_REPO"' EXIT

test_case_allowlist() {
  local desc="$1" cmd="$2" expect="$3" list="$4" rc out
  out=$(printf '{"tool_input":{"command":%s}}' "$(printf '%s' "$cmd" | jq -Rs .)" \
    | NASE_DIRECT_PUSH_REPOS="$list" bash "$HOOK" 2>&1)
  rc=$?
  _assert_hook_outcome "$expect" "$desc" "$rc" "$out"
}

AL="owner/allowed"
test_case_allowlist "allowlist: push main" "g""it -C $ALLOW_REPO pu""sh origin main" allow "$AL"
test_case_allowlist "allowlist: push HEAD:main" "g""it -C $ALLOW_REPO pu""sh origin HEAD:main" allow "$AL"
test_case_allowlist "allowlist: push ref to main" "g""it -C $ALLOW_REPO pu""sh origin feat:refs/heads/main" allow "$AL"
test_case_allowlist "allowlist: case-insensitive" "g""it -C $ALLOW_REPO pu""sh origin main" allow "x/y, Owner/Allowed"
test_case_allowlist "allowlist: URL remote" "g""it pu""sh https://github.com/owner/allowed.git main" allow "$AL"
test_case_allowlist "allowlist: empty list" "g""it -C $ALLOW_REPO pu""sh origin main" block ""
test_case_allowlist "allowlist: other remote" "g""it -C $ALLOW_REPO pu""sh other main" block "$AL"
test_case_allowlist "allowlist: other URL" "g""it pu""sh https://github.com/owner/other main" block "$AL"
test_case_allowlist "allowlist: hook repo not listed" "g""it pu""sh origin main" block "$AL"
test_case_allowlist "allowlist: pushurl elsewhere" "g""it -C $PUSHURL_REPO pu""sh origin main" block "$AL"
test_case_allowlist "allowlist: one of two pushurls" "g""it -C $TWOURL_REPO pu""sh origin main" block "$AL"
test_case_allowlist "allowlist: unknown remote" "g""it -C $ALLOW_REPO pu""sh nosuch main" block "$AL"
test_case_allowlist "allowlist: force" "g""it -C $ALLOW_REPO pu""sh --force origin main" block "$AL"
test_case_allowlist "allowlist: force-with-lease" "g""it -C $ALLOW_REPO pu""sh --force-with-lease origin main" block "$AL"
test_case_allowlist "allowlist: plus refspec" "g""it -C $ALLOW_REPO pu""sh origin +main" block "$AL"
test_case_allowlist "allowlist: plus dst refspec" "g""it -C $ALLOW_REPO pu""sh origin feat:+main" block "$AL"
test_case_allowlist "allowlist: release branch" "g""it -C $ALLOW_REPO pu""sh origin release/1" block "$AL"
test_case_allowlist "allowlist: delete flag" "g""it -C $ALLOW_REPO pu""sh origin --delete main" block "$AL"
test_case_allowlist "allowlist: colon delete" "g""it -C $ALLOW_REPO pu""sh origin :main" block "$AL"
test_case_allowlist "allowlist: mirror" "g""it -C $ALLOW_REPO pu""sh --mirror origin" block "$AL"
test_case_allowlist "allowlist: all" "g""it -C $ALLOW_REPO pu""sh --all origin" block "$AL"
test_case_allowlist "allowlist: implicit push" "g""it -C $ALLOW_REPO pu""sh" block "$AL"
test_case_allowlist "allowlist: remote-only push" "g""it -C $ALLOW_REPO pu""sh origin" block "$AL"
test_case_allowlist "allowlist: dynamic remote" "g""it -C $ALLOW_REPO pu""sh \$R main" block "$AL"
test_case_allowlist "allowlist: --repo option" "g""it -C $ALLOW_REPO pu""sh --repo=origin origin main" block "$AL"
test_case_allowlist "allowlist: git-dir override" "g""it --git-dir=$ALLOW_REPO/.git pu""sh origin main" block "$AL"
test_case_allowlist "allowlist: -c pushurl override" "g""it -C $ALLOW_REPO -c remote.origin.pushurl=https://github.com/owner/other.git pu""sh origin main" block "$AL"
test_case_allowlist "allowlist: -c url override" "g""it -C $ALLOW_REPO -c remote.origin.url=https://github.com/owner/other.git pu""sh origin main" block "$AL"
test_case_allowlist "allowlist: --config-env pushurl" "g""it -C $ALLOW_REPO --config-env=remote.origin.pushurl=PUSHURL_ENV pu""sh origin main" block "$AL"
test_case_allowlist "allowlist: GIT_CONFIG pushurl" "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=remote.origin.pushurl GIT_CONFIG_VALUE_0=https://github.com/owner/other.git g""it -C $ALLOW_REPO pu""sh origin main" block "$AL"
test_case_allowlist "allowlist: unrelated -c config" "g""it -C $ALLOW_REPO -c user.name=x pu""sh origin main" allow "$AL"

test_unexpected_error_fails_closed external-cli-write-guard.sh 's/^nase_require python3.*$/&\nfalse/'
test_unexpected_error_fails_closed slack-send-guard.sh "$INJECT_AFTER_INPUT"
# The jira guard's policy is python now; the .sh is a shim whose last step is
# python3, so the fault goes right before it, like block-dangerous-git above.
test_unexpected_error_fails_closed jira-write-guard.sh 's/^python3 /false\npython3 /'


test_missing_jq
test_invalid_json

printf '\n--- %d pass, %d fail ---\n' "$pass" "$fail"
exit "$fail"
