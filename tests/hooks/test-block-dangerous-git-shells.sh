#!/usr/bin/env bash
# Continues test-block-dangerous-git.sh: allowed commands, shell constructs, refspecs,
# working-directory tracking, and Windows and PowerShell forms.
#
# Run from repo root:  bash tests/hooks/test-block-dangerous-git-shells.sh
# Exit 0 = all tests pass, exit N = N failures.
#
# Commands are written as "g""it" for the reason test-block-dangerous-git.sh gives.

set +e

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
# shellcheck source=tests/lib/test-block-dangerous-git-helpers.sh
source "$ROOT/tests/lib/test-block-dangerous-git-helpers.sh"

# Should allow — legitimate operations
test_case "tag create"           "g""it ta""g v1.2.3"                          allow
test_case "tag annotated"        "g""it ta""g -a v1.2.3 -m 'msg'"              allow
test_case "tag list"             "g""it ta""g -l"                              allow
test_case "reflog show"          "g""it re""flog show"                         allow
test_case "push feature"         "g""it pu""sh -u origin feat/user-avatar"      allow
test_case "force-lease feature"  "g""it pu""sh --force-with-lease origin feat/x" allow
test_case_in_dir "default push from feature" "g""it pu""sh" allow "$FEATURE_REPO"
test_case_in_dir "remote-only push from feature" "g""it pu""sh origin" allow "$FEATURE_REPO"
test_case_in_dir "HEAD push from feature" "g""it pu""sh origin HEAD" allow "$FEATURE_REPO"
test_case_in_dir "force-lease default push from feature" "g""it pu""sh --force-with-lease" allow "$FEATURE_REPO"
test_case "fetch"                "g""it -C /tmp/repo fe""tch origin"            allow
test_case "log"                  "g""it l""og --oneline -5"                     allow
test_case "status"               "g""it sta""tus --short"                       allow
test_case "checkout branch"      "g""it ch""eckout feat/foo"                    allow
test_case "checkout -f"          "g""it ch""eckout -f main"                     block
test_case "checkout --force"     "g""it ch""eckout --force main"                block
test_case "checkout -b force-named" "g""it ch""eckout -b feat/force-x origin/main" allow
test_case "switch -f"            "g""it sw""itch -f main"                       block
test_case "switch --discard-changes" "g""it sw""itch --discard-changes main"    block
test_case "switch dynamic flag"  "g""it sw""itch -\$F main"                     block
test_case "switch -c"            "g""it sw""itch -c feat/x"                     allow
test_case "switch branch"        "g""it sw""itch main"                          allow
test_case "stash clear"          "g""it sta""sh clear"                          block
test_case "stash drop"           "g""it sta""sh drop stash@{0}"                 allow
test_case "stash pop"            "g""it sta""sh pop"                            allow
test_case "update-ref -d branch" "g""it upda""te-ref -d refs/heads/feat/x"      block
test_case "update-ref -d tag"    "g""it upda""te-ref -d refs/tags/v1"           block
test_case "update-ref --delete remote" "g""it upda""te-ref --delete refs/remotes/origin/x" block
test_case "update-ref -d nase ref" "g""it upda""te-ref -d refs/nase/worktree-cleanup/abc" allow
test_case "update-ref -d stash"  "g""it upda""te-ref -d refs/stash"             block
test_case "update-ref -d original" "g""it upda""te-ref -d refs/original/refs/heads/x" block
test_case "update-ref -d after -m" "g""it upda""te-ref -m why -d refs/heads/x"  block
test_case "update-ref --stdin"   "g""it upda""te-ref --stdin"                   block
test_case "update-ref -d heads in -m text" "g""it upda""te-ref -m \"cleanup heads/foo\" -d refs/nase/x" allow
test_case "update-ref -d nase ref plain" "g""it upda""te-ref -d refs/nase/x"    allow
test_case "update-ref set"       "g""it upda""te-ref refs/nase/x HEAD"          allow
test_case "worktree remove --force" "g""it wor""ktree remove --force /tmp/wt"   allow
test_case "branch delete merged" "g""it br""anch --delete feat/done"            allow
test_case "reset soft"           "g""it res""et HEAD~1"                         allow
test_case "reset path named hard" "g""it res""et -- --hard"                     allow
test_case "rebase main"          "g""it re""base main"                          allow
test_case "config-env safe status" "FOO=bar g""it --config-env=foo=FOO sta""tus" allow
test_case "git env config safe status" "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=advice.detachedHead GIT_CONFIG_VALUE_0=false g""it sta""tus" allow
test_case "config safe alias"     "g""it co""nfig alias.st 'sta""tus --short'"  allow
test_case "config read include path" "g""it co""nfig --get include.path"        allow
test_case "config read hooksPath" "g""it co""nfig --get core.hooksPath"         allow
test_case "config read commit gpg" "g""it co""nfig commit.gpgsign"              allow
test_case "config commit gpg true" "g""it co""nfig commit.gpgsign true"         allow
test_case "global opt commit gpg true" "g""it -c commit.gpgsign=true co""mmit -m fix" allow
test_case "empty"                ""                                             allow

# False-positive guards — git mentioned inside string literal must not block
test_case "echo dangerous str"   "ec""ho \"g""it res""et --hard\""              allow
test_case "commit msg w/ string" "g""it co""mmit -m \"fix g""it res""et --hard issue\"" allow
test_case "non-git command"      "p""ython script.py"                          allow
test_case "ls with git in name"  "l""s -la /tmp/git-stuff"                     allow
test_case "command echo dangerous" "co""mmand ec""ho \"g""it res""et --hard\""  allow
test_case "env echo dangerous"   "en""v ec""ho g""it res""et --hard"           allow
test_case "git env assignment echo" "GIT_CONFIG_KEY_0=core.hooksPath ec""ho ok" allow
test_case "env git config global echo" "en""v GIT_CONFIG_GLOBAL=/tmp/gitconfig ec""ho ok" allow
test_case "env unset echo dangerous" "en""v -u FOO ec""ho g""it res""et --hard" allow
test_case "sudo echo dangerous"  "su""do ec""ho g""it res""et --hard"          allow
test_case "nohup echo dangerous" "no""hup ec""ho g""it res""et --hard"         allow
test_case "nice echo dangerous"  "ni""ce ec""ho g""it res""et --hard"          allow
test_case "absolute git-like path" "/tmp/g""it-stuff res""et --hard"           allow
test_case "echo absolute git"    "ec""ho \"/usr/bin/g""it res""et --hard\""     allow
test_case "absolute env-like path" "/tmp/en""v-stuff g""it res""et --hard"      allow
test_case "commit msg no-verify" "g""it co""mmit -m \"--no-verify\""            allow
test_case "tag msg force string" "g""it ta""g -a v1.2.3 -m \"-f\""              allow
test_case "quoted or-chain"      "ec""ho \"g""it status || g""it res""et --hard\"" allow
test_case "quoted semicolon"     "p""rintf 'g""it res""et --hard; g""it cl""ean -fd'" allow

# Chained commands — second segment must still be checked
test_case "chained reset"        "c""d /tmp && g""it res""et --hard"           block
test_case "semicolon push main"  "g""it status; g""it pu""sh origin main"      block
test_case "subshell reset"       "(g""it res""et --hard)"                     block
test_case "brace group reset"    "{ g""it res""et --hard; }"                  block
test_case "if reset"             "if g""it res""et --hard; then ec""ho ok; fi" block
test_case "negated if reset"     "if ! g""it res""et --hard; then ec""ho ok; fi" block
test_case "command substitution reset" "ec""ho \$(g""it res""et --hard)"      block
test_case "quoted command substitution reset" "ec""ho \"\$(g""it res""et --hard)\"" block
test_case "backtick reset"       "ec""ho \`g""it res""et --hard\`"             block
test_case "process substitution reset" "c""at <(g""it res""et --hard)"        block
test_case "output process substitution reset" "ec""ho ok > >(g""it res""et --hard)" block
test_case "nested process substitution reset" "c""at <(ec""ho <(g""it res""et --hard))" block
test_case "single ampersand reset" "ec""ho ok & g""it res""et --hard"          block
test_case "quoted subshell text"  "ec""ho \"(g""it res""et --hard)\""          allow
test_case "quoted process substitution text" "ec""ho \"<(g""it res""et --hard)\"" allow
test_case "single-quoted command substitution text" "ec""ho '\$(g""it res""et --hard)'" allow
test_case "escaped backtick text" 'ec''ho \`g''it res''et --hard\`'             allow
test_case "bash script named -c"  "b""ash -- -c 'g""it res""et --hard'"         allow

# `git commit -n` is the short form of --no-verify; git also accepts unambiguous
# long-option abbreviations, so literal matching alone is a bypass.
test_case "commit -n"            "g""it co""mmit -n -m fix"                     block
test_case "commit -nm"           "g""it co""mmit -nm fix"                       block
test_case "commit -anm"          "g""it co""mmit -anm fix"                      block
test_case "commit -n after msg"  "g""it co""mmit -m fix -n"                     block
test_case "commit --amend -n"    "g""it co""mmit --amend -n"                    block
test_case "commit --no-ver"      "g""it co""mmit --no-ver -m fix"               block
test_case "commit --no-verif"    "g""it co""mmit -m fix --no-verif"             block
test_case "push --no-ver"        "g""it pu""sh --no-ver origin feat/x"          block
test_case "rebase --no-ver"      "g""it re""base --no-ver main"                 block
test_case "commit --no-gpg-s"    "g""it co""mmit --no-gpg-s -m fix"             block
test_case "reset --ha"           "g""it res""et --ha HEAD~1"                    block
test_case "reset --har"          "g""it res""et --har"                          block
test_case "push --del"           "g""it pu""sh --del origin feat/x"             block
test_case_in_dir "push --mir" "g""it pu""sh --mir origin" block "$FEATURE_REPO"
test_case_in_dir "push --pru" "g""it pu""sh --pru origin" block "$FEATURE_REPO"
test_case "clean --for"          "g""it cl""ean --for -d"                       block
test_case "branch --del --for"   "g""it br""anch --del --for feat/foo"          block
test_case "tag --del"            "g""it ta""g --del v1"                         block
test_case "config --glo"         "g""it co""nfig --glo user.name x"             block
test_case "config --sys"         "g""it co""nfig --sys user.name x"             block
test_case "restore --sta --wor ." "g""it res""tore --staged --wor ."            block
test_case "commit -mn is a message" "g""it co""mmit -mn"                        allow
test_case "commit -m -n message" "g""it co""mmit -m -n"                         allow
test_case "commit -am msg"       "g""it co""mmit -am fix"                       allow
test_case "commit -F -n file"    "g""it co""mmit -F -n"                         allow
test_case "commit --no-edit"     "g""it co""mmit --amend --no-edit"             allow
test_case "commit --no-status"   "g""it co""mmit --no-status -m fix"            allow
test_case "commit --no-post-rewrite" "g""it co""mmit --no-post-rewrite -m fix"  allow
test_case "commit -n after --"   "g""it co""mmit -m fix -- -n"                  allow
test_case "push -n dry run"      "g""it pu""sh -n origin feat/x"                allow
test_case "push --dry-run"       "g""it pu""sh --dry-run origin feat/x"         allow
test_case "push --dry"           "g""it pu""sh --dry origin feat/x"             allow
test_case "merge -n"             "g""it me""rge -n feat/x"                      allow
test_case "cherry-pick -n"       "g""it ch""erry-pick -n abc123"                allow
test_case "reset --soft"         "g""it res""et --soft HEAD~1"                  allow
test_case "reset --mixed"        "g""it res""et --mixed HEAD~1"                 allow
test_case "branch --list"        "g""it br""anch --list"                        allow
test_case "branch --show-current" "g""it br""anch --show-current"               allow
test_case "tag --list"           "g""it ta""g --list"                           allow
test_case "config --local"       "g""it co""nfig --local user.name x"           allow
test_case "config --get-regexp"  "g""it co""nfig --global --get-regexp user"    allow
test_case "config --glo --li"    "g""it co""nfig --glo --li"                    allow
test_case "restore --staged ."   "g""it res""tore --staged ."                   allow
test_case "restore --sta ."      "g""it res""tore --sta ."                      allow
test_case "clean -nfd dry run"   "g""it cl""ean -nfd"                           allow
test_case "clean -n -f -d"       "g""it cl""ean -n -f -d"                       allow
test_case "clean -fdn"           "g""it cl""ean -fdn"                           allow
test_case "clean --dry-run -f"   "g""it cl""ean --dry-run -fd"                  allow
test_case "clean --dry -f"       "g""it cl""ean --dry -fd"                      allow
test_case "clean -n"             "g""it cl""ean -n"                             allow
test_case "clean -fd still blocked with -e -n" "g""it cl""ean -fd -e -n"        block
test_case "clean -n then --no-dry-run" "g""it cl""ean -n --no-dry-run -fd"      block

# Shell constructs that used to hide a push from the guard. The shell parsing is shared with
# the external-CLI guard (.claude/scripts/shell_scan.py), so these cover the wrapper,
# compound-command, pipe-into-shell, and variable gaps that parser closes.
test_case "timeout wrapper push main"   "timeout 30 g""it pu""sh origin main"             block
test_case "timeout option wrapper"      "timeout -s KILL 30 g""it pu""sh origin main"     block
test_case "xargs wrapper push main"     "xargs g""it pu""sh origin main"                  block
test_case "xargs supplies the refspec"  "echo main | xargs g""it pu""sh origin"           block
test_case "stdbuf wrapper push main"    "stdbuf -o0 g""it pu""sh origin main"             block
test_case "nohup wrapper push main"     "nohup g""it pu""sh origin main"                  block
test_case "setsid wrapper push main"    "setsid g""it pu""sh origin main"                 block
test_case "nice wrapper push main"      "nice -n 5 g""it pu""sh origin main"              block
test_case "time wrapper push main"      "time g""it pu""sh origin main"                   block
test_case "exec wrapper push main"      "exec g""it pu""sh origin main"                   block
test_case "env -u wrapper push main"    "env -u FOO g""it pu""sh origin main"             block
test_case "sudo -u wrapper push main"   "sudo -u me g""it pu""sh origin main"             block
test_case "stacked wrappers push main"  "sudo env A=1 timeout 5 nohup g""it pu""sh origin main" block
test_case "for loop push main"          "for i in 1; do g""it pu""sh origin main; done"   block
test_case "while loop push main"        "while true; do g""it pu""sh origin main; done"   block
test_case "if body push main"           "if true; then g""it pu""sh origin main; fi"      block
test_case "brace group push main"       "{ g""it pu""sh origin main; }"                   block
test_case "negated push main"           "! g""it pu""sh origin main"                      block
test_case "find -exec push main"        "find . -name x -exec g""it pu""sh origin main \;" block
test_case "echo piped into bash"        "echo \"g\"\"it pu\"\"sh origin main\" | bash"    block
test_case "echo piped into path bash"   "echo \"g\"\"it pu\"\"sh origin main\" | /bin/bash" block
test_case "echo piped into sudo bash"   "echo \"g\"\"it pu\"\"sh origin main\" | sudo bash" block
test_case "echo piped into env bash"    "echo \"g\"\"it pu\"\"sh origin main\" | env bash" block
test_case "here-string into bash"       "bash <<< \"g\"\"it pu\"\"sh origin main\""       block
test_case "here-string with no space"   "bash<<<'g''it pu''sh origin main'"               block
test_case "heredoc into bash"           "bash <<EOF"$'\n'"g""it pu""sh origin main"$'\n'"EOF" block
test_case "quoted heredoc into bash"    "bash <<'EOF'"$'\n'"g""it pu""sh origin main"$'\n'"EOF" block
test_case "variable holds the program"  "G=g""it; \$G pu""sh origin main"                 block
test_case "variable holds program and subcommand" "G=\"g\"\"it pu\"\"sh\"; \$G origin main" block
test_case "unknown program pushing main" "\$TOOL pu""sh origin main"                      block
test_case "glob program name"           "/usr/bin/g?t pu""sh origin main"                 block
test_case "eval push main"              "eval \"g\"\"it pu\"\"sh origin main\""           block
test_case "command substitution push main" "echo \$(g""it pu""sh origin main)"            block
test_case "function forwards its arguments to git" "g() { g""it \"\$@\"; }; g pu""sh origin main" block
test_case "function forwards a whole command"    "r() { \"\$@\"; }; r g""it pu""sh origin main" block
test_case "function forwards a feature push"     "g() { g""it \"\$@\"; }; g sta""tus" allow
test_case "uppercase program name"              "GI""T pu""sh origin main"                  block
test_case "plain command skips the scanner"     "ls -la docs"                               allow
test_case "plain pipeline skips the scanner"    "cat notes.txt | head -5"                   allow
test_case "unterminated quote naming git" "g""it sta""tus 'unterminated"                  block

# Refspec words the guard cannot read literally.
test_case "brace refspec with empty arm" "g""it pu""sh origin {main,}"                    block
test_case "brace refspec under refs/heads" "g""it pu""sh origin refs/heads/{main,x}"      block
test_case "brace range refspec"         "g""it pu""sh origin {1..3}"                      block
test_case "ANSI-C quoted refspec"       "g""it pu""sh origin \$'ma\\x69n'"                block
test_case "ANSI-C quoted protected name in refspec" "g""it pu""sh origin \$'refs/heads/\\x6dain'" block
test_case "glob refspec in quotes"      "g""it pu""sh origin 'refs/heads/*:refs/heads/*'" block
test_case "glob refspec unquoted"       "g""it pu""sh origin 'feat/*'"                    block
test_case "variable refspec"            "g""it pu""sh origin \$BRANCH"                    block
test_case "quoted variable refspec"     "g""it pu""sh origin \"\$BRANCH\""                block
test_case "substitution refspec"        "g""it pu""sh origin \"\$(g""it branch --show-current)\"" block
test_case "variable-only target"        "g""it pu""sh \$ARGS"                              block
test_case "backslash in refspec"        "g""it pu""sh origin ma\\\\in"                    block
test_case "unknown --no-* global option" "g""it --no-advice pu""sh origin main"           block
test_case "unknown --opt=value global option" "g""it --future=1 pu""sh origin main"       block
test_case "unknown short global option" "g""it -Z pu""sh origin main"                     block
test_case "-P global option"            "g""it -P pu""sh origin main"                     block

# A bare push publishes HEAD of whichever repository git runs in, which is not always the
# hook's own directory.
test_case_in_dir "cd to main repo then bare push" "cd $MAIN_REPO && g""it pu""sh" block "$FEATURE_REPO"
test_case_in_dir "cd to main repo with semicolon" "cd $MAIN_REPO; g""it pu""sh" block "$FEATURE_REPO"
test_case_in_dir "cd then HEAD push" "cd $MAIN_REPO && g""it pu""sh origin HEAD" block "$FEATURE_REPO"
test_case_in_dir "pushd to main repo then bare push" "pushd $MAIN_REPO >/dev/null && g""it pu""sh" block "$FEATURE_REPO"
test_case_in_dir "subshell cd to main repo" "(cd $MAIN_REPO && g""it pu""sh)" block "$FEATURE_REPO"
test_case_in_dir "env -C main repo" "env -C $MAIN_REPO g""it pu""sh" block "$FEATURE_REPO"
test_case_in_dir "git -C main repo from a feature cwd" "g""it -C $MAIN_REPO pu""sh" block "$FEATURE_REPO"
test_case_in_dir "GIT_DIR main repo" "GIT_DIR=$MAIN_REPO/.git g""it pu""sh" block "$FEATURE_REPO"
test_case_in_dir "exported GIT_DIR main repo" "export GIT_DIR=$MAIN_REPO/.git; g""it pu""sh" block "$FEATURE_REPO"
test_case_in_dir "--git-dir= main repo" "g""it --git-dir=$MAIN_REPO/.git pu""sh" block "$FEATURE_REPO"
test_case_in_dir "--git-dir main repo" "g""it --git-dir $MAIN_REPO/.git pu""sh" block "$FEATURE_REPO"
test_case_in_dir "cd to a variable then bare push" "cd \"\$REPO\" && g""it pu""sh" block "$FEATURE_REPO"
test_case_in_dir "cd to home then bare push" "cd ~/repo && g""it pu""sh" block "$FEATURE_REPO"
test_case_in_dir "cd - then bare push" "cd - && g""it pu""sh" block "$FEATURE_REPO"
test_case_in_dir "-C variable then bare push" "g""it -C \"\$REPO\" pu""sh" block "$FEATURE_REPO"
test_case_in_dir "GIT_DIR variable then bare push" "GIT_DIR=\$X g""it pu""sh" block "$FEATURE_REPO"
test_case_in_dir "--work-tree then bare push" "g""it --work-tree=$MAIN_REPO pu""sh" block "$FEATURE_REPO"
test_case_in_dir "cd to main repo from a release cwd" "cd $MAIN_REPO && g""it pu""sh" block "$RELEASE_REPO"
test_case_in_dir "cd away from main cwd with ; still blocks" "cd $FEATURE_REPO; g""it pu""sh" block "$MAIN_REPO"

# False positives that must stay allowed.
test_case "quoted mention of a push"    "echo \"g\"\"it pu\"\"sh origin main\""           allow
test_case "single-quoted mention"       "echo 'run g''it pu''sh origin main by hand'"     allow
test_case "grep for a push"             "grep -rn 'g''it pu''sh origin main' docs"        allow
test_case "quoted heredoc mentions a push" "cat <<'EOF'"$'\n'"g""it pu""sh origin main"$'\n'"EOF" allow
test_case "unquoted heredoc mentions a push" "cat <<EOF"$'\n'"g""it pu""sh origin main"$'\n'"EOF" allow
test_case "arithmetic shift"            "echo \$((1<<2))"                                  allow
test_case "status through a wrapper"    "timeout 30 g""it sta""tus"                        allow
test_case "push feature through timeout" "timeout 30 g""it pu""sh origin feat/x"           allow
test_case "push feature through xargs"  "echo ok | xargs g""it sta""tus"                   allow
test_case "push feature in a loop"      "for b in a; do g""it pu""sh origin feat/x; done"  allow
test_case "push feature with unknown global option" "g""it --no-advice pu""sh origin feat/x" allow
test_case "push with a dynamic remote and literal branch" "g""it pu""sh \"\$REMOTE\" feat/x" allow
test_case "dynamic head that is plainly not git" "\$ROOT/bin/deploy pu""sh"               allow
test_case "commit with a heredoc message" "g""it co""mmit -m \"\$(cat <<'EOF'"$'\n'"it's a message with an apostrophe"$'\n'"EOF"$'\n'")\"" allow
test_case "git log piped to head"       "g""it log --oneline | head -5"                    allow
test_case_in_dir "cd to feature repo then bare push from main" "cd $FEATURE_REPO && g""it pu""sh" allow "$MAIN_REPO"
test_case_in_dir "git -C feature repo from a main cwd" "g""it -C $FEATURE_REPO pu""sh" allow "$MAIN_REPO"
test_case_in_dir "relative -C chain" "cd $FEATURE_REPO/.. && g""it -C $(basename "$FEATURE_REPO") pu""sh" allow "$MAIN_REPO"
test_case_in_dir "GIT_DIR feature repo from a main cwd" "GIT_DIR=$FEATURE_REPO/.git g""it pu""sh" allow "$MAIN_REPO"
test_case_in_dir "--git-dir feature repo from a main cwd" "g""it --git-dir=$FEATURE_REPO/.git pu""sh" allow "$MAIN_REPO"
test_case_in_dir "explicit feature refspec ignores the cwd branch" "cd \"\$X\" && g""it pu""sh origin feat/x" allow "$MAIN_REPO"
test_case_in_dir "cd to a directory that is not a repository" "cd .. && g""it pu""sh" allow "$FEATURE_REPO"
test_case_in_dir "subshell cd does not leak" "(cd $MAIN_REPO && g""it sta""tus); g""it pu""sh" allow "$FEATURE_REPO"

# Windows program names: an executable suffix or a full path still runs git.
test_case "git.exe reset --hard"        "g""it.exe re""set --hard HEAD~1"                  block
test_case "git.exe force push to main"  "g""it.exe pu""sh --force origin main"             block
test_case "GIT.EXE reset --hard"        "G""IT.EXE re""set --hard"                         block
test_case "quoted Windows path to git.exe" "\"C:\\Program Files\\Git\\cmd\\g""it.exe\" pu""sh --force origin main" block
test_case "forward-slash path to git.exe" "C:/Git/cmd/g""it.exe re""set --hard"            block
test_case "bash.exe -c wrapper"         "bash.exe -c \"g""it pu""sh --force origin main\"" block
test_case "git.exe status"              "g""it.exe sta""tus"                               allow
test_case "a program that only ends in git" "legit.exe re""set --hard"                     allow

# The PowerShell tool reaches the same guard.
test_case_tool PowerShell "PowerShell force push to main" "g""it pu""sh --force origin main" block
test_case_tool PowerShell "PowerShell reset after a semicolon" "g""it sta""tus; g""it re""set --hard" block
test_case_tool PowerShell "PowerShell reset after &&" "g""it fe""tch && g""it re""set --hard origin/main" block
test_case_tool PowerShell "PowerShell git status" "g""it sta""tus" allow
test_case_tool PowerShell "PowerShell command without git" "Get-ChildItem C:\\Users" allow
test_case_tool PowerShell "PowerShell read with a backslash path" "g""it -C C:\\repos\\x sta""tus" allow
# Runs on POSIX too. Without the backslash rewrite the scanner drops each `\`, reads the
# program as `C:toolsgit.exe`, and allows the push.
test_case_tool PowerShell "PowerShell drive-letter path to git.exe, force push" "C:\\tools\\g""it.exe pu""sh --force origin main" block
test_case_tool PowerShell "PowerShell call operator with a drive-letter git.exe" "& C:\\tools\\g""it.exe re""set --hard" block

# Drive-letter paths are absolute, so an earlier cd must not be joined in front of them.
if command -v cygpath >/dev/null 2>&1; then
  MAIN_REPO_WIN=$(cygpath -m "$MAIN_REPO")
  MAIN_REPO_BACKSLASH=$(cygpath -w "$MAIN_REPO")
  test_case_in_dir "cd then cd to a drive path, bare push from main" "cd /tmp && cd $MAIN_REPO_WIN && g""it pu""sh" block "$FEATURE_REPO"
  test_case_in_dir "cd then -C drive path, bare push from main" "cd /tmp && g""it -C $MAIN_REPO_WIN pu""sh" block "$FEATURE_REPO"
  test_case_in_dir "cd then -C quoted backslash drive path" "cd /tmp && g""it -C \"$MAIN_REPO_BACKSLASH\" pu""sh" block "$FEATURE_REPO"
  test_case_tool PowerShell "PowerShell cd to a backslash path, bare push from main" "cd $MAIN_REPO_BACKSLASH; g""it pu""sh" block "$FEATURE_REPO"
  test_case_tool PowerShell "PowerShell -C backslash path, bare push from main" "g""it -C $MAIN_REPO_BACKSLASH pu""sh" block "$FEATURE_REPO"
fi

printf '\n--- %d pass, %d fail ---\n' "$pass" "$fail"
exit "$fail"
