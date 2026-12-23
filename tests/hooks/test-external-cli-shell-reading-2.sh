#!/usr/bin/env bash
# Continues test-external-cli-shell-reading.sh: more command rows, the file-backed query
# cases, and the cases where the PowerShell parser gives no answer.
set -euo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
# shellcheck source=tests/lib/test-external-cli-shell-reading-helpers.sh
source "$ROOT/tests/lib/test-external-cli-shell-reading-helpers.sh"

# A CLI name can be quoted, or cut short by a NUL, with its first argument written
# against it.
shell_rows expect_rc <<'ROWS'
PowerShell	2	& 'gh'api repos/o/r/issues/1 -XDELETE
PowerShell	2	& 'az'group delete -n x
PowerShell	2	& \"kubectl\"delete pod x
PowerShell	2	& 'terraform'apply
PowerShell	2	gh\u0000pr merge 1
Bash	2	gh\u0000pr merge 1
PowerShell	0	Write-Output 'gh'.Length\ngh pr status
ROWS

# A PowerShell statement can open with a variable or a type and still run only reads. The
# POSIX reader sees a program built at run time; PowerShell's parser does not.
shell_rows expect_rc <<'ROWS'
PowerShell	0	$p = Get-Date
PowerShell	0	$p = Get-Date; $p.Year
PowerShell	0	& { $p = Get-Date }
PowerShell	0	Get-ChildItem D:\\repos -Directory | ForEach-Object { $p = Join-Path $_.FullName '.x'; [pscustomobject]@{Repo=$_.Name; Has=(Test-Path $p)} } | Format-Table
PowerShell	0	Get-NetTCPConnection -State Listen | ForEach-Object { [pscustomobject]@{Port=$_.LocalPort; Proc=(Get-Process -Id $_.OwningProcess).ProcessName} }
PowerShell	2	$x = 'g'+'h'; & $x pr merge 1
PowerShell	2	$x = 'g'+'h'; . $x pr merge 1
PowerShell	2	$a = 'g'; $b = 'h'; & ($a+$b) pr merge 1
PowerShell	2	$a = 'g'; & \"${a}h\" pr merge 1
PowerShell	2	$x = 'gh'
PowerShell	2	$x = gh pr merge 1
PowerShell	2	$x = (
PowerShell	2	$p = Get-Date\r$q = 1
PowerShell	2	$p = Get-Date\u0000
PowerShell	2	using namespace System.IO\n$p = Get-Date
PowerShell	2	configuration c { Import-DscResource -ModuleName x }; $p = 1
PowerShell	0	$p = Get-ChildItem 2>$null; $p | % -Process { $_.Name }
PowerShell	0	$x = 'a -> b'
PowerShell	0	$p = Get-Content 'a(1).txt'
PowerShell	0	# see b(c)\n$p = Get-Date
PowerShell	0	$x = Test-Path a; if($x){ Get-Date }
PowerShell	0	$x = 1, 2; foreach($f in $x) { Write-Output $f }
PowerShell	0	$p = Get-ChildItem | Where-Object { -not($_.Name) }
PowerShell	0	$x = 1; function Get-Zz { param([string[]]$s) $s }; Get-Zz a
PowerShell	0	$h = @{}; $h['a'] = [int]'1'; $env:ZZ = 'alias:x'; $h
PowerShell	0	$x = 1; try { Get-Date } catch [System.IO.IOException] { $x }
PowerShell	0	$x = Get-Date *>&1
Bash	2	$p = Get-Date
ROWS

# Only known read cmdlets pass that second reading. The git guard does not see a `git`
# behind `$out =`, so this guard has to keep blocking it.
shell_rows expect_rc <<'ROWS'
PowerShell	2	$out = git push --force origin main
PowerShell	2	$null = git clean -fdx
PowerShell	2	$x = 1; { git reset --hard }
PowerShell	2	$x = python3 .claude/scripts/confluence-publish.py attach 1 a.png
PowerShell	2	$x = 1; iex $x
PowerShell	2	$x = 1; ie`x $x
PowerShell	2	$x = 1; Start-Process $x
PowerShell	2	$x = 1; Set-Alias Get-Zz $x
PowerShell	2	$x = 1; pwsh -Command $x
PowerShell	2	$x = 1; ./Get-Date.ps1
ROWS

# Reads by verb, but these cmdlets write.
for cmdlet in 'Format-Volume -DriveLetter D' 'Out-File a.txt' 'Write-EventLog -LogName a' \
  'Convert-VHD a b' 'Get-WindowsUpdate -Install' 'ConvertTo-Zz a' 'Select-Zz a' 'Join-Zz a'; do
  printf 'PowerShell\t2\t$x = 1; %s\n' "$cmdlet"
done > "$TMP_ROOT/writers.tsv"
shell_rows expect_rc < "$TMP_ROOT/writers.tsv"

# Effects the parser lists no command for.
shell_rows expect_rc <<'ROWS'
PowerShell	2	$f = Get-ChildItem x; $f.Delete()
PowerShell	2	$x = [IO.Directory]::Delete('D:/x', $true)
PowerShell	2	$m = 'Delete'; $f.$m()
PowerShell	2	$m = 'Delete'; $f.'Delete'()
PowerShell	2	$x = Get-ChildItem | % Delete
PowerShell	2	$x = Get-ChildItem | ForEach-Object -MemberName Delete
PowerShell	2	$x = 1; [scriptblock]::Create($x).Invoke()
PowerShell	2	$alias:zz = $x
PowerShell	2	${function:Get-Zz} = $x
PowerShell	2	$x = 1; Get-Date > a.txt
PowerShell	2	$x = 1; Get-Date > $null/a.txt
PowerShell	2	$d = Get-Item x; $d.Delete{}
PowerShell	2	$f = Get-Item x; $f.\u2019Delete\u2019()
PowerShell	2	${C:/a.txt} = Get-Date
PowerShell	2	$x = 1; foreach (${C:/a.txt} in $x) { }
PowerShell	2	${al`ias:dir} = 'Remove-Item'; dir x
PowerShell	2	$f = Get-Item x; $f.IsReadOnly = $true
PowerShell	2	$f = Get-Item x; $y, $f.IsReadOnly = 1, $true
PowerShell	2	$f = Get-Item x; $f.Length++
PowerShell	2	$w = [IO.StreamWriter]'a.txt'
PowerShell	2	$w = 'a.txt' -as [IO.StreamWriter]
PowerShell	2	[IO.StreamWriter]$w = 'a.txt'
PowerShell	2	$x = 1; & {'Remove-Item'}.Ast.EndBlock.Extent.Text x
PowerShell	2	$x = Get-Item a | % {'Delete'}.Ast.EndBlock.Extent.Text
ROWS

# The block names the part it could not clear and never echoes a value.
guard=.claude/hooks/external-cli-write-guard.sh
message_row() {
  local tool="$1" command="$2" want="$3"
  if [ "$tool" = PowerShell ] && [ "$have_powershell" -eq 0 ]; then
    skipped=$((skipped + 1))
    return
  fi
  expect_rc "message [$tool] $command" "$guard" \
    "{\"tool_name\":\"$tool\",\"tool_input\":{\"command\":\"$command\"}}" 2 "$want"
  if [[ "$OUTPUT" == *hunter2* || "$OUTPUT" == *"raw external mutation"* ]]; then
    report 0 "message has no value and no mutation verdict: $command" "$OUTPUT"
  else
    report 1 "message has no value and no mutation verdict: $command" ""
  fi
}
message_row Bash 'ls; env $U claude -p hunter2' '`$U ...`'
message_row Bash 'eval \"export TOKEN=hunter2\"' '`eval ...`'
message_row Bash 'TOKEN=1; $X=hunter2' '`$X ...`'
message_row Bash 'ls; az frobnicate now --password hunter2' '`az frobnicate now ...`'
message_row Bash 'az frobnicate --password=hunter2' 'Use an explicit read-only command'
message_row Bash 'kubectl config use-context \"a\"; ls' 'only as the whole command'
message_row Bash 'bash -c \"$(cat hunter2)\"' 'cannot tell which program'
message_row PowerShell '$pw = '"'hunter2'"'; iex $pw' '`iex` is not a known read-only cmdlet'
message_row PowerShell '$env:PW = hunter2' 'one program is not a known read-only cmdlet'
message_row PowerShell '$env:PW=\"hunter2\"; & $x' 'named by a variable or an expression'
message_row PowerShell '$env:GH_TOKEN = '"'hunter2'"'; gh pr list' '`$env:GH_TOKEN ...`'
message_row PowerShell '$x = (' 'PowerShell reports a parse error'
message_row PowerShell '${C:/hunter2} = 1' 'it uses a drive variable'
message_row PowerShell '$x = 1; $x.hunter2 = 1' 'it uses an assignment to a property'

# A `${name}` may hold quotes and separators, which a POSIX reader would act on.
shell_rows expect_rc <<'ROWS'
PowerShell	2	Write-Output ${a'}; gh pr merge 1; Write-Output ${b'}
PowerShell	2	Write-Output \"${a'}\"; gh pr merge 1; Write-Output \"'}\"
PowerShell	2	Write-Output @\"\n${a'}\n\"@; gh pr merge 1; Write-Output @\"\n${b'}\n\"@
PowerShell	2	Write-Output \"$${a\"; gh pr merge 1; Write-Output \"}\"
PowerShell	2	Write-Output x$${ <# ' #> }; gh pr merge 1; Write-Output y$${ <# ' #> }
PowerShell	0	Write-Output ${env:ProgramFiles(x86)}; gh pr status
PowerShell	0	Write-Output \"${env:ProgramFiles(x86)} $$ ${a b}\"; gh pr status
PowerShell	0	Write-Output @\"\n${repo} $$\n\"@; gh pr status
ROWS

# A here-string header takes any space before its line break. An opener inside a word
# is placed only after a plain assignment or a hashtable key.
shell_rows expect_rc <<'ROWS'
PowerShell	2	Write-Output @'\f\na'b\n'@\ngh pr merge 1 #'
PowerShell	2	Write-Output @' \na'b\n'@\ngh pr merge 1 #'
PowerShell	2	(Get-Variable x).Value =@'\na'b\n'@\ngh pr merge 1 #'
PowerShell	0	Write-Output a=@'\nx'; gh pr status
PowerShell	0	Write-Output $a=@'\nx'; gh pr status
PowerShell	0	& { Write-Output a=@'\nx'; gh pr status }
PowerShell	0	gh pr status | % { $x +=@\"\nit's\n\"@ }
PowerShell	0	gh pr list | ForEach-Object { $env:x=@'\nhello\n'@ }
PowerShell	0	@{x=@'\nhello\n'@}\ngh pr status
PowerShell	0	Write-Output @{a=1; b=@'\nhello\n'@}; gh pr status
PowerShell	0	gh pr list --json number | Select-Object @{ n =@'\nname\n'@;e={$_.number}}
ROWS

# `((` and `=(` stay arithmetic or an array unless the group names a guarded CLI.
shell_rows expect_rc <<'ROWS'
PowerShell	0	gh pr list --json number | ConvertFrom-Json | Select-Object @{n='x';e=($_.number)}
PowerShell	0	gh api \"repos/o/r/pulls?page=$(($page+1))\"
PowerShell	2	Write-Output @{ a=(gh pr merge 1) }
PowerShell	2	$x=((az group delete -n x))
PowerShell	2	Write-Output \"$((gh pr merge 1))\"
ROWS

# `gh api` and `az rest` take their method from flags, so a word that can expand into
# flags hides a write. A variable inside a value or after a literal path stays a read.
shell_rows expect_rc <<'ROWS'
Bash	2	ARGS=(-X PUT -f merge_method=squash); gh api repos/o/r/pulls/12/merge \"${ARGS[@]}\"
Bash	2	for m in -XDELETE; do gh api repos/o/r/issues/comments/1 $m; done
Bash	2	gh api repos/o/r/issues/comments/1 \"$FLAG\"
Bash	2	gh api repos/o/r/issues/comments/1 -q .id \"$@\"
Bash	2	gh api repos/o/r/issues/1 -q \"${ARGS[@]}\"
Bash	2	gh api repos/o/r/issues/1 {-q.id,-XDELETE}
Bash	2	ARGS=(--method DELETE); az rest --url https://management.azure.com/subscriptions/x \"${ARGS[@]}\"
Bash	2	az rest --url https://management.azure.com/subscriptions/x $EXTRA
Bash	0	gh api \"repos/$OWNER/$REPO/pulls/$NUMBER\"
Bash	0	gh api --paginate \"repos/$OWNER/$REPO/pulls/$NUMBER/files\" -q \"$FILTER\"
Bash	0	gh api \"repos/$OWNER/$REPO/pulls/12\" --jq .title
Bash	2	gh api repos/$OWNER/$REPO/pulls/12 --jq .title
Bash	2	gh api repos/o/r/issues/comments/1 -q $X
Bash	2	gh api repos/o/r/issues/comments/1$X
Bash	2	gh api repos/o/r/issues/comments/`cat id`
Bash	0	az devops invoke --org \"$ORG\" --area build --resource builds
Bash	0	az rest --url https://management.azure.com/subscriptions/x --resource \"$APP\"
ROWS

# Ordinary quoting stays allowed in both shells.
shell_rows expect_rc <<'ROWS'
Bash	0	gh pr view 1 --json title --jq '.title'
PowerShell	0	gh pr view 1 --json title --jq '.title'
Bash	0	gh api repos/o/r -H 'Accept: application/vnd.github+json'
PowerShell	0	gh api repos/o/r -H 'Accept: application/vnd.github+json'
Bash	0	gh api repos/o/r/issues/1 -H 'a:b'-XDELETE
Bash	0	gh pr list --search \"a\u00a0b \u2014 \u201cc\u201d it\u2019s\"
PowerShell	0	gh pr list --search \"a\u00a0b \u2014 c\" --limit 5
PowerShell	0	gh pr list --search 'a\u00a0b \u2014 c'
PowerShell	0	gh pr list --json title -q .[].title
PowerShell	0	gh api repos/o/r -q.name
PowerShell	0	az vm list --query \"[?powerState=='VM running'].{Name:name}\" -o table
PowerShell	0	kubectl get pods -o jsonpath=\"{.items[0].metadata.name}\"
PowerShell	0	terraform show -no-color | Select-String 'x'
PowerShell	0	gh pr view 1 `\n  --json title `\n  -q .title
PowerShell	0	gh pr diff 1 >'my diff.txt'
PowerShell	0	if ((gh pr view 1 --json state -q .state) -eq 'OPEN'){ 'yes' }else{ 'no' }
PowerShell	0	gh pr view 1 2>&1 | Select-String x
PowerShell	0	gh pr list --json number | ForEach-Object { $_.number; 'x' }
PowerShell	0	try { gh pr view 1 } catch { 'no'; 'pr' }
PowerShell	0	gh pr list --search \"a\u2019s b\"
PowerShell	0	(gh pr view 1 --json title | ConvertFrom-Json).title
PowerShell	0	gh pr view 1 | Where-Object { $_ -match 'a(b)c' }
PowerShell	0	# it's a note\ngh pr status
PowerShell	0	<#\n a note\n#>\nGet-Date; gh pr status
PowerShell	0	@'\nuse `gh pr view` here\n'@ | Set-Content b.md
PowerShell	0	Write-Host 'a'.Length\ngh pr status
PowerShell	0	Write-Output 'x'-y; Get-Date
PowerShell	0	gh pr list --json number,title,state
PowerShell	0	Write-Output 'a',\n  'b'\ngh pr status
ROWS

# A doubled parenthesis in an expandable here-string still runs.
shell_rows expect_rc <<'ROWS'
PowerShell	2	Write-Output @\"\n$((gh pr merge 1))\n\"@
PowerShell	2	Write-Output @\"\n$( ((az group delete -n x)) )\n\"@
PowerShell	2	Write-Output @\"\n\"$((terraform apply))\"\n\"@
PowerShell	2	Write-Output @\"\n$( \"$((kubectl delete pod x))\" )\n\"@
PowerShell	0	gh api graphql -f query='query($n: Int!){viewer{repositories(first: $n){totalCount}}}' -F n=1
PowerShell	0	'{\"title\": \"a b\", \"draft\": true}' | Set-Content body.json; gh pr status
PowerShell	0	gh pr list --json number --jq '{n: .[0].number}'
PowerShell	0	python3 .claude/scripts/external-write-action.py prepare --system github --action x -- gh pr comment 1 -R o/r --body '{\"a\": \"b c\"}'
ROWS

# A script block holds commands, a split block can hide a flag, and a quoted stop-parsing
# token still makes PowerShell drop words. `using` and `Import-DscResource` are refused
# unparsed, because the parser may load what they name.
shell_rows expect_rc <<'ROWS'
PowerShell	2	Start-Job -ScriptBlock{gh pr merge 1}
PowerShell	2	gh pr view 1 --jq { gh pr merge 1 }
PowerShell	2	gh api repos/o/r/issues/1 -t:a{b}-XDELETE
PowerShell	2	gh api repos/o/r/issues -f title=x -t '--%' -XGET
PowerShell	2	gh api repos/o/r/issues -f title=x -t ('--%') -XGET
PowerShell	2	using module x; gh pr view 1
PowerShell	2	<# n #> using assembly x.dll\ngh pr view 1
PowerShell	2	configuration c { Import-DscResource -ModuleName x }; gh pr view 1
PowerShell	2	gh pr view 1 )
ROWS

# `& { ... }` runs a block written out in the command, so its commands are judged and the
# block is not a program named at run time.
shell_rows expect_rc <<'ROWS'
PowerShell	0	& { gh pr view 1 }
PowerShell	0	1..3 | ForEach-Object { & {gh pr view $_} }
PowerShell	2	& { gh pr merge 1 }
PowerShell	2	& { gh api repos/o/r/issues/1 -H 'a:b'-XDELETE }
ROWS

# A program named by a parenthesized expression is blocked only when the expression names
# a guarded CLI, reads included. Commands written elsewhere in the text are still judged.
shell_rows expect_rc <<'ROWS'
PowerShell	0	& (Join-Path $root 'tool.ps1'); gh pr status
PowerShell	0	& (Get-Command python).Source script.py; gh pr status
PowerShell	0	&( Get-Command  github-tool )pr list; gh pr status
PowerShell	2	& (Get-Command gh) pr view 1
PowerShell	2	& (Get-Command gh) pr merge 1
PowerShell	2	& (Get-Command gh).Source pr merge 1
PowerShell	2	& (Get-Command az) group delete -n x --yes
PowerShell	2	&(gcm GH.exe)pr merge 1
PowerShell	2	& ( ( Get-Command 'g''h' , gh )[1] ).Source pr merge 1
PowerShell	2	& (\n  Get-Command `\n  g`h\n) pr merge 1
PowerShell	2	& (Get-Command \"C:\\tools\\gh\") pr merge 1
PowerShell	2	& (Join-Path $root 'tool.ps1'); gh pr merge 1
PowerShell	2	& (Join-Path $root 'tool.ps1'); gh api repos/o/r/issues/1 -H 'a:b'-XDELETE
PowerShell	2	& (Get-Command python).Source (gh api repos/o/r/issues/1 -H 'a:b'-XDELETE)
ROWS

# A word that joins literal text to a variable keeps the text before the first `$`, so a
# flag or field name stays visible and the word itself is still unknown.
shell_rows expect_rc <<'ROWS'
PowerShell	0	kubectl --context=$ctx get pods
PowerShell	0	kubectl --namespace=$ns get pods
PowerShell	0	kubectl \"--context=$ctx\" get pods
PowerShell	0	kubectl --context=\"$env:CTX\" get pods
PowerShell	0	terraform \"-chdir=$dir\" output
PowerShell	0	terraform -chdir=\"$root\\infra\" validate
PowerShell	0	gh api graphql -f query=\"query { viewer { login } } # $note\"
PowerShell	0	terraform -chdir=C:\\infra\\$envName plan
PowerShell	0	terraform output -state=C:\\state\\$name.tfstate
PowerShell	0	kubectl -s=https://$apiHost get pods
PowerShell	2	terraform -chdir=C:\\infra\\$envName apply
PowerShell	2	gh api repos/o/r/issues/1 -t:\"$x\"-XDELETE
PowerShell	2	gh api repos/o/r -XDEL$x
PowerShell	2	gh api repos/o/r/issues/1 -H 'a:b'-XDEL$x
PowerShell	2	gh api repos/o/r/issues/1 -H 'a:b'\"-XDEL$x\"
PowerShell	2	gh api repos/o/r/issues/1 -H 'a:b'\"-X$m\"
PowerShell	2	gh api repos/o/r/issues/1 -H 'a:b'\"--method=$m\"
PowerShell	2	kubectl \"--context=$ctx\" delete pod x
PowerShell	2	terraform \"-chdir=$dir\" apply
PowerShell	2	gh api graphql -f query='query{viewer{login}}' -f 'a=b'-fquery=\"query{a} $y\"
PowerShell	2	gh api graphql -f query='query{viewer{login}}' -f 'a=b'-fquery=\"query{a} $y mutation{b}\"
PowerShell	2	gh api graphql -f query=query\u201c{a} $y mutation{b}\u201d
PowerShell	2	gh api graphql -f query=query\u201c{a} $mutation\u201d
ROWS

# The other commands in such a text are judged too, so they keep their meaning: `select`
# is Select-Object, not the shell keyword, and a script path keeps its file extension.
shell_rows expect_rc <<'ROWS'
PowerShell	0	gh pr list --json number,title | ConvertFrom-Json | select -Property number, title
PowerShell	0	gh pr list --json number,title | ConvertFrom-Json | select -Property number,title
PowerShell	0	python3 \"$env:CLAUDE_PROJECT_DIR/.claude/scripts/external-write-action.py\" prepare --system github --action x -- gh pr comment 1 -R o/r --body hi
PowerShell	0	python3 \"$root\\.claude\\scripts\\external-write-action.py\" prepare --system github --action x -- gh pr comment 1 -R o/r --body hi
PowerShell	0	python3 $root/x.py prepare --system github --action x -- gh pr comment 1 -R o/r --body hi
PowerShell	2	gh pr list | select -Property a, b; gh pr merge 1
PowerShell	2	gh pr list | select -Property a, b; gh api repos/o/r/issues/1 -H 'a:b'-XDELETE
PowerShell	2	gh pr merge \"$n.py\"
PowerShell	2	python3 \"$root/x\" gh api repos/o/r/issues/1 -H 'a:b'-XDELETE
ROWS

# The exact-word reads stay allowed, because their reading is the text already judged,
# outer spaces and line ends aside.
shell_rows expect_rc <<'ROWS'
PowerShell	0	gh api repos/o/r/issues -X OPTIONS
PowerShell	0	gh api repos/o/r/issues -X GET --input body.json
PowerShell	0	kubectl config use-context prod
PowerShell	0	terraform workspace select dev
PowerShell	0	 kubectl config use-context prod
PowerShell	0	terraform workspace select dev \n
PowerShell	0	 gh api repos/o/r/issues -X OPTIONS \n
ROWS

if [ "$have_powershell" -eq 1 ]; then
  query_dir="$TMP_ROOT/query"
  mkdir -p "$query_dir"
  printf 'query { viewer { login } }\n' > "$query_dir/q.graphql"
  # A Windows short name such as `RUNNER~1` puts a `~` inside a path.
  cp "$query_dir/q.graphql" "$query_dir/q~1.graphql"
  printf 'mutation { closePullRequest }\n' > "$query_dir/m~1.graphql"
  query_cwd=$(cygpath -m "$query_dir" 2>/dev/null || printf '%s' "$query_dir")
  for row in 'q.graphql 0' 'q~1.graphql 0' 'm~1.graphql 2'; do
    expect_rc "shell reading [PowerShell] file-backed GraphQL ${row% *}" \
      .claude/hooks/external-cli-write-guard.sh \
      "{\"tool_name\":\"PowerShell\",\"cwd\":\"$query_cwd\",\"tool_input\":{\"command\":\"gh api graphql -F query=@${row% *}\"}}" "${row##* }"
  done

  # The guard parses the command and never runs it.
  marker="$query_cwd/invoked"
  expect_rc "shell reading [PowerShell] parsed command" \
    .claude/hooks/external-cli-write-guard.sh \
    "{\"tool_name\":\"PowerShell\",\"tool_input\":{\"command\":\"Set-Content -Path '$marker' -Value x; gh pr status\"}}" 0
  report "$([ -e "$marker" ] && echo 0 || echo 1)" "shell reading runs nothing"

  # A hook that outlives its time limit blocks the call, so a long read-only command with
  # many escapes must still be read quickly.
  long_command=$(python3 -c 'print("gh pr status; echo " + ("a" + chr(96) + "a") * 20000)')
  started=$SECONDS
  expect_rc "shell reading [PowerShell] long command stays quick" \
    .claude/hooks/external-cli-write-guard.sh \
    "{\"tool_name\":\"PowerShell\",\"tool_input\":{\"command\":\"$long_command\"}}" 0
  took=$((SECONDS - started))
  report "$((took < 15 ? 1 : 0))" "shell reading long command time" "${took}s, limit 15s"
fi

# Whatever keeps the parser from answering is a reason to refuse the command.
cat > "$TMP_ROOT/fake_parser.py" <<'PY'
import base64
import sys
import time

mode = sys.argv[1]
one_word = b'{"errors":0,"effects":[],"commands":[{"words":[%s]}]}'
answers = {
    "shape": b'{"errors":0}',
    "errors": b'{"errors":1,"commands":[],"effects":[]}',
    "no effects": b'{"errors":0,"commands":[]}',
    "new effect": b'{"errors":0,"commands":[],"effects":["zz"]}',
    "no value": one_word % b'{"kind":"other","text":"x"}',
    "no string": one_word % b'{"kind":"expandable","text":"x","value":null}',
}
if mode == "exit":
    sys.exit(1)
if mode == "text":
    sys.stdout.write("not base64")
if mode == "sleep":
    time.sleep(60)
if mode in answers:
    sys.stdout.write(base64.b64encode(answers[mode]).decode())
PY
cat > "$TMP_ROOT/fail_closed.py" <<'PY'
import os
import sys
import time

sys.path.insert(0, ".claude/scripts")
import shell_text

folder = os.path.dirname(os.path.abspath(__file__))


def missing(argv):
    raise FileNotFoundError(argv[0])


def fake(mode):
    return lambda argv: [sys.executable, os.path.join(folder, "fake_parser.py"), mode]


USING = "it opens with a `using` statement"
cases = [
    ("using after `<#>`", missing, USING, "<#> n #> using module x; gh pr view 1"),
    ("using after comments", missing, USING, "# n\r\n`\n <# n #> UsInG module x; gh pr view 1"),
    ("not found", missing, "no PowerShell was found"),
    ("relative path", lambda argv: argv, "no PowerShell was found"),
    ("cannot start", lambda argv: [os.path.join(folder, "absent")], "PowerShell could not start"),
    ("exits non-zero", fake("exit"), "PowerShell exited with code 1"),
    ("not base64", fake("text"), "PowerShell's answer could not be read"),
    ("wrong shape", fake("shape"), "PowerShell's answer could not be read"),
    ("word without value", fake("no value"), "PowerShell's answer could not be read"),
    ("expandable without text", fake("no string"), "PowerShell's answer could not be read"),
    ("no effects", fake("no effects"), "PowerShell's answer could not be read"),
    ("unknown effect", fake("new effect"), "PowerShell's answer could not be read"),
    ("parse error", fake("errors"), "PowerShell reports a parse error"),
    ("too slow", fake("sleep"), "PowerShell did not answer in time"),
]
for label, find, want, *command in cases:
    started = time.monotonic()
    reason, _ = shell_text.read(
        *command or ["gh pr view 1"], True, lambda text: "gh" in text, find
    )
    took = time.monotonic() - started
    ok = int(reason == want and took < 10)
    print(f"{ok}\tshell reading fails closed: {label}\t{reason}, {took:.1f}s")
PY
python3 "$TMP_ROOT/fail_closed.py" | tr -d '\r' > "$TMP_ROOT/fail_closed.tsv"
while IFS=$'\t' read -r ok label detail; do
  report "$ok" "$label" "$detail"
done < "$TMP_ROOT/fail_closed.tsv"

shell_reading_summary
