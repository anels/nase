#!/usr/bin/env bash
# Continues test-external-cli-shell-reading.sh: more command rows.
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

shell_reading_summary
