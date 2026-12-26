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

# A multi-line command: a Bash `\` continuation must read as the shell reads it. The
# guard reads the hook JSON itself, so no `jq` output shape reaches it.
shell_rows expect_rc <<'ROWS'
Bash	2	gh api repos/o/r/issues/1 \\\n-XDELETE
Bash	2	gh api repos/o/r/issues/1\\\n -XDELETE
Bash	2	gh api repos/o/r/issues/1 --meth\\\nod DELETE
Bash	0	gh pr view 1 \\\n  --json title
Bash	0	az account show \\\n  --query name -o tsv
ROWS

# Nothing in the guard path starts `jq`: a shim that leaves a marker must stay unused.
if [ -n "$real_jq" ]; then
  rm -f "$jq_marker_dir/called"
  expect_rc_marker_jq "guard path does not start jq" .claude/hooks/external-cli-write-guard.sh \
    '{"tool_name":"Bash","tool_input":{"command":"gh pr view 1"},"cwd":"."}' 0
  if [ -e "$jq_marker_dir/called" ]; then
    report 0 "guard path does not start jq (marker)" "jq ran"
  else
    report 1 "guard path does not start jq (marker)"
  fi
fi

# `read_hook_payload` turns the hook JSON into the text and options the scan judges. Each
# row is one rule of the parse table in the design; `windows` is passed in, so the Windows
# path rule runs on any host.
payload_rc=0
python3 -I - "$ROOT/.claude/scripts" > "$TMP_ROOT/payload.tsv" <<'PY' || payload_rc=$?
import sys

sys.path.insert(0, sys.argv[1])
from external_write.base import ActionError
from external_write.guard import read_hook_payload

ALLOW, ERROR = "allow", "error"


def payload(command='"ls"', cwd=None, tool="Bash", extra=""):
    parts = []
    if tool is not None:
        parts.append(f'"tool_name":{tool if tool.startswith(chr(34)) else chr(34) + tool + chr(34)}')
    if command is not None:
        parts.append(f'"tool_input":{{"command":{command}}}')
    if cwd is not None:
        parts.append(f'"cwd":{cwd}')
    if extra:
        parts.append(extra)
    return ("{" + ",".join(parts) + "}").encode("utf-8")


def want(scanned, cwd="", inexact=False, powershell=False, command=None):
    return (command if command is not None else scanned, scanned, cwd, inexact, powershell)


CASES = [
    ("empty input allows", b"", False, ALLOW),
    ("space, tab, CR, LF only allows", b" \t\r\n ", False, ALLOW),
    ("a form feed is not JSON", b"\x0c", False, ERROR),
    ("a no-break space is not JSON", b"\xc2\xa0", False, ERROR),
    ("not JSON blocks", b"{", False, ERROR),
    ("two JSON documents block", payload() + payload(), False, ERROR),
    ("a JSON array payload blocks", b"[]", False, ERROR),
    ("a JSON string payload blocks", b'"x"', False, ERROR),
    ("a null payload allows", b"null", False, ALLOW),
    ("a null tool_input allows", b'{"tool_input":null}', False, ALLOW),
    ("an array tool_input blocks", b'{"tool_input":[]}', False, ERROR),
    ("a string tool_input blocks", b'{"tool_input":"x"}', False, ERROR),
    ("NaN blocks", b'{"tool_input":{"command":"ls"},"n":NaN}', False, ERROR),
    ("a UTF-8 BOM is accepted", b"\xef\xbb\xbf" + payload(), False, want("ls", "")),
    ("a raw NUL byte is dropped", payload() + b"\x00", False, want("ls", "")),
    ("a raw NUL between tokens is dropped", b'{"tool_input"\x00:{"command":"ls"}}', False, want("ls", "")),
    ("high surrogate in a value blocks", payload(extra='"x":"\\ud800"'), False, ERROR),
    ("high surrogate in a key blocks", payload(extra='"\\ud800":1'), False, ERROR),
    ("high surrogate in an array blocks", payload(extra='"x":["\\ud800"]'), False, ERROR),
    ("high surrogate under a later duplicate key blocks", payload(extra='"x":"\\ud800","x":"b"'), False, ERROR),
    ("a surrogate pair is accepted", payload(command='"echo \\ud83d\\ude00"'), False, want("echo \U0001f600", "", True)),
    ("missing command allows", payload(command=None), False, ALLOW),
    ("null command allows", payload(command="null"), False, ALLOW),
    ("false command allows", payload(command="false"), False, ALLOW),
    ("empty command allows", payload(command='""'), False, ALLOW),
    ("command 0 blocks", payload(command="0"), False, ERROR),
    ("command true blocks", payload(command="true"), False, ERROR),
    ("an array command blocks", payload(command="[]"), False, ERROR),
    ("an object command blocks", payload(command="{}"), False, ERROR),
    ("a lone low surrogate becomes U+FFFD", payload(command='"echo \\udc00"'), False, want("echo \ufffd", "", True)),
    ("a newline-only command allows", payload(command='"\\n\\n"'), False, ALLOW),
    ("trailing newlines are stripped from the scan", payload(command='"ls\\n\\n"'), False, want("ls", "", False, False, "ls\n\n")),
    ("NUL characters leave the scan but not the command", payload(command='"l\\u0000s"'), False, want("ls", "", True, False, "l\x00s")),
    ("PowerShell turns backslashes into slashes", payload(command='"C:\\\\x\\\\gh.exe pr view 1"', tool="PowerShell"), False, want("C:/x/gh.exe pr view 1", "", True, True, "C:\\x\\gh.exe pr view 1")),
    ("a PowerShell tool name may end in a newline", payload(tool='"PowerShell\\n"'), False, want("ls", "", False, True)),
    ("a missing tool name is not PowerShell", payload(tool=None), False, want("ls", "")),
    ("a numeric tool name is not PowerShell", payload(tool="5"), False, want("ls", "")),
    ("exact text keeps its cwd", payload(cwd='"."'), False, want("ls", ".")),
    ("a null cwd is empty and exact", payload(cwd="null"), False, want("ls", "")),
    ("a false cwd is empty and exact", payload(cwd="false"), False, want("ls", "")),
    ("a numeric cwd makes the text inexact", payload(cwd="5"), False, want("ls", "", True)),
    ("non-ASCII text is inexact", payload(command='"echo \\u00e9"', cwd='"."'), False, want("echo \u00e9", "", True)),
    ("a backslash makes the text inexact", payload(command='"echo \\\\x"', cwd='"."'), False, want("echo \\x", "", True)),
    ("CR and trailing LF leave the cwd", payload(cwd='"a\\r\\n"'), False, want("ls", "a")),
    ("a -x cwd blocks", payload(cwd='"-x"'), False, ERROR),
    ("a -x y cwd blocks", payload(cwd='"-x y"'), False, ERROR),
    ("a -5x cwd blocks", payload(cwd='"-5x"'), False, ERROR),
    ("a --cwd=a b cwd blocks", payload(cwd='"--cwd=a b"'), False, ERROR),
    ("a -h x cwd blocks", payload(cwd='"-h x"'), False, ERROR),
    ("a -5 cwd is a number", payload(cwd='"-5"'), False, want("ls", "-5")),
    ("a -.5 cwd is a number", payload(cwd='"-.5"'), False, want("ls", "-.5")),
    ("a lone - cwd is kept", payload(cwd='"-"'), False, want("ls", "-")),
    ("a 16000-character cwd is kept", payload(cwd='"' + "a" * 16000 + '"'), False, want("ls", "a" * 16000)),
    ("a 16001-character cwd blocks", payload(cwd='"' + "a" * 16001 + '"'), False, ERROR),
    ("a cwd with a surrogate is withheld", payload(cwd='"a\\udc00"'), False, want("ls", "")),
]

for rooted, label in (("/d/repo", "slash"), ("\\repo", "backslash"), ("//d/repo", "double slash")):
    quoted = '"' + rooted.replace("\\", "\\\\") + '"'
    CASES.append((f"a rooted {label} cwd is withheld on Windows", payload(cwd=quoted), True, want("ls", "")))
    CASES.append((f"a rooted {label} cwd is kept elsewhere", payload(cwd=quoted), False, want("ls", rooted)))
for kept, label in (("D:/repo", "a drive"), ("\\\\server\\share\\x", "a UNC"), (".", "a relative")):
    quoted = '"' + kept.replace("\\", "\\\\") + '"'
    for windows in (True, False):
        CASES.append((f"{label} cwd is kept (windows={windows})", payload(cwd=quoted), windows, want("ls", kept)))

for label, data, windows, expected in CASES:
    try:
        got = read_hook_payload(data, windows)
    except ActionError as exc:
        got = ERROR if "could not parse tool input JSON" in str(exc) else f"ActionError({exc})"
    except Exception as exc:  # noqa: BLE001 - any other failure is a defect to report
        got = f"{type(exc).__name__}({exc})"
    if got is None:
        got = ALLOW
    elif not isinstance(got, str):
        got = tuple(got)
    if got == expected:
        print(f"ok\t{label}")
    else:
        print(f"bad\t{label}\tgot={got!r} want={expected!r}")
print("end\t")
PY
payload_end=0
while IFS=$'\t' read -r verdict label detail; do
  case "${verdict%$'\r'}" in
    ok) report 1 "$label" ;;
    end) payload_end=1 ;;
    *) report 0 "$label" "$detail" ;;
  esac
done < "$TMP_ROOT/payload.tsv"
report "$((payload_rc == 0 && payload_end == 1 ? 1 : 0))" "every payload case ran" "rc=$payload_rc"

shell_reading_summary
