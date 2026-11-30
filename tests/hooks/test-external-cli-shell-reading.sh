#!/usr/bin/env bash
# The CLI guard judges a command as the shell that runs it reads it: Bash or PowerShell.
set -euo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
# shellcheck source=tests/lib/test-external-cli-shell-reading-helpers.sh
source "$ROOT/tests/lib/test-external-cli-shell-reading-helpers.sh"

# PowerShell ends a quoted argument at its closing quote.
shell_rows expect_rc <<'ROWS'
PowerShell	2	gh api repos/o/r/issues/1 -H 'a:b'-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -H \"a:b\"-XDELETE
PowerShell	2	gh api graphql -f query='query{viewer{login}}' -f 'a=b'-fquery=mutation_x
PowerShell	0	gh pr view 1 --json 'title'--web
PowerShell	2	az rest --url 'https://example.invalid/x'--method delete
PowerShell	2	kubectl --context 'prod'delete get pod x
PowerShell	2	terraform '-chdir=x'apply output
PowerShell	2	& 'gh' api repos/o/r/issues/1 -H 'a:b'-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -H \u2018a:b\u2019-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -H \u201ca:b\u201d-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -H 'a:b\u2019 -XDELETE \u2018c:d'
PowerShell	2	gh api repos/o/r/issues/1 -H a,'b'-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -q.'-XDELETE'
PowerShell	2	gh api repos/o/r/issues/1 .'a'-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 {}-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 ]-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 ]]-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 >]-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 a> -XDELETE
PowerShell	2	gh api repos/o/r/issues/1 2>&1-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 2>-a:-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 *> -x:-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 --% #x -XDELETE
PowerShell	0	gh pr view 1 `-`-web
PowerShell	2	gh api repos/o/r/issues/1 {;} -XDELETE
PowerShell	2	gh api repos/o/r/issues/1 {\n} -XDELETE
PowerShell	2	gh api repos/o/r/issues/1 \"`-`XDELETE\"
PowerShell	2	gh api repos/o/r/issues/1 @'\n-XDELETE\n'@
PowerShell	2	gh api repos/o/r/issues/1 @\"\n`-XDELETE\n\"@
PowerShell	0	gh pr view 1 \"`u{2d}`u{2d}web\"
PowerShell	2	terraform apply{}
PowerShell	2	kubectl delete{} pod x
ROWS

# PowerShell also splits at spaces and control characters that a POSIX reader keeps.
shell_rows expect_rc <<'ROWS'
PowerShell	2	gh api repos/o/r/issues/1 -H a:b\u00a0-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -H a:b\u2028-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -H a:b\u0085-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -H a:b\f-XDELETE
PowerShell	2	az group show -n x\u00a0--debug\u3000; az group delete -n x
Bash	2	v='a\u000b-XGET'; gh api repos/o/r/issues -f title=x $v
Bash	2	v='a\u00a0-XGET'; gh api repos/o/r/issues -f title=x $v
ROWS

# NUL never reaches the shell as written, and a lone CR ends a PowerShell line.
shell_rows expect_rc <<'ROWS'
Bash	2	gh api repos/o/r/issues/1\u0000-XDELETE
PowerShell	2	gh api repos/o/r/issues/1\u0000-XDELETE
Bash	2	terraform output\u0000-json
PowerShell	2	kubectl get pod\u0000x
PowerShell	2	gh api repos/o/r/issues -f title=x\r-XGET
ROWS

# PowerShell joins a tab or line break after a comma into that argument.
shell_rows expect_rc <<'ROWS'
PowerShell	2	gh api repos/o/r/issues -f x=,\t-XGET
PowerShell	2	gh api repos/o/r/issues -f x=, \t-XGET
PowerShell	2	gh api repos/o/r/issues -f x=GET\t,y
PowerShell	2	gh api repos/o/r/issues -f x=,`\n-XGET `\n -q .n
PowerShell	2	gh api repos/o/r/issues/1 a, #c\nfoo -XDELETE
PowerShell	2	gh api repos/o/r/issues/1 a ,<#c#>\n-b -XDELETE
PowerShell	2	gh api repos/o/r/issues/1 a,\n-b -XDELETE
ROWS

# Text that POSIX reads as data or a comment runs in PowerShell.
shell_rows expect_rc <<'ROWS'
PowerShell	2	echo $((gh pr merge 1))
PowerShell	2	((az group delete -n x))
PowerShell	2	>& gh pr merge 1
PowerShell	2	$^=gh pr merge 1
PowerShell	2	$::a=az group delete -n x
PowerShell	2	Write-Output a<<E\ngh pr merge 1\nE
PowerShell	2	Write-Output x <# ' #> ; terraform apply # '
PowerShell	0	Write-Output \u2018 ' \u2019 ; kubectl delete pod x ; Write-Output \u2018 ' \u2019
PowerShell	2	Write-Output @'\nit's\n'@\ngh pr merge 1\nWrite-Output @'\nit's\n'@
PowerShell	2	Write-Output x\u00a0#'\ngh pr merge 1 #'
ROWS

# PowerShell ends an argument that opens with `$x.y` or `$x[0]` where the expression
# ends, and ends `$x` before `=` or `..`.
shell_rows expect_rc <<'ROWS'
PowerShell	2	gh api repos/o/r/issues/1 $x.y-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 $x[0]-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 ${x}.y-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 $x::y-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -H $env:x.y-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -q:$x.y-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 a,$x.y-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 >$x.y-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 $${x}-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 @${x}-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -H >$x..a -XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -H >$x. -XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -H >$::..a -XDELETE
PowerShell	0	az group list >$x.y--debug
PowerShell	2	kubectl get pods $x.y--raw
PowerShell	2	terraform output $x[0]-json
PowerShell	0	gh pr view $pr.number --json title
PowerShell	0	gh pr list --author $me[0] --limit 5
PowerShell	0	gh pr list --json number | ForEach-Object { gh pr view $_.number --json title }
PowerShell	0	gh pr diff 1 > $env:TEMP\\d.txt
PowerShell	0	gh pr view 1 -R $repo --json title
PowerShell	0	Write-Output $x.y; gh pr status
ROWS

# PowerShell passes each later item of a `-name:value` list with the `-name:` prefix,
# so a flag written there never arrives and a subcommand can move.
shell_rows expect_rc <<'ROWS'
PowerShell	2	gh api repos/o/r/issues -f title=x -t:y, -XGET
PowerShell	2	gh api repos/o/r/issues -f title=x -t:'y', -XGET
PowerShell	2	gh api repos/o/r/issues -f title=x -t:$y, -XGET
PowerShell	2	gh api repos/o/r/issues -f title=x -t:y,z, -XGET
PowerShell	2	gh api repos/o/r/issues -f title=x -t:y, z, --method=GET
PowerShell	2	gh api repos/o/r/issues -f title=x –t:y, -XGET
PowerShell	2	gh pr -t:x, view merge 1
PowerShell	2	az group -o:x, list delete -n y
PowerShell	2	kubectl -n:x, get delete pod y
PowerShell	2	gh api repos/o/r/issues/1 a,-t:-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -t:-u:-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -t: -u:-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -t:-t:--method=DELETE
PowerShell	2	kubectl get pods -t:-u:--raw=/x
PowerShell	2	gh api repos/o/r/issues/1 -q${x}-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -q$(1)-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -q.$x.y-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -q.${x}.y-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -q.$x::y-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -q.(1)-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -q.@(1)-XDELETE
PowerShell	0	az group list -q.$x[0]--debug
PowerShell	2	gh api repos/o/r/issues/1 -t:.'y'-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -t: .'y'-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -t:-u.'y'-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -t:.$x.y-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -t:-u${x}-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -t:[-u$${x}-XDELETE
PowerShell	0	gh api repos/o/r/issues/1 -t:${x}${x}-XDELETE
PowerShell	2	gh api repos/o/r/issues/1 -t:<#y#> -XDELETE
PowerShell	0	az group list -t:.'y'--debug
PowerShell	0	gh pr view 1 -R:$repo --json title
PowerShell	0	gh pr view 1 -R:${repo} --json title
PowerShell	0	gh pr view 1 -R:'o/r' --json title
PowerShell	0	gh pr view 1 -R:o/r.name --json title
PowerShell	0	kubectl get pods -n:$ns -o name
PowerShell	0	gh api repos/o/r -q.name
PowerShell	0	gh api repos/o/r/pulls -q.[0].title
PowerShell	0	gh pr view 1 -R$repo --json title
PowerShell	0	gh pr view 1 -t:-1
PowerShell	0	gh pr view 1 -R: o/r --json title
PowerShell	0	gh pr view 1 -R:o/r --json title,state
PowerShell	0	gh pr list -L:5 --json number, title
PowerShell	0	gh pr list -L:5 | Select-Object number, title
PowerShell	0	kubectl get pods -n:x -o name
ROWS

# A Windows jq ends each line of a multi-line command with CRLF, which breaks a Bash
# `\` continuation apart unless the guard also reads the exact text.
shell_rows expect_rc_crlf_jq <<'ROWS'
Bash	2	gh api repos/o/r/issues/1 \\\n-XDELETE
Bash	2	gh api repos/o/r/issues/1\\\n -XDELETE
Bash	2	gh api repos/o/r/issues/1 --meth\\\nod DELETE
Bash	0	gh pr view 1 \\\n  --json title
Bash	0	az account show \\\n  --query name -o tsv
ROWS

shell_reading_summary
