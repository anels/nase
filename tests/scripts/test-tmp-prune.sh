#!/usr/bin/env bash
set -u

ROOT=$(git rev-parse --show-toplevel)
HELPER="$ROOT/.claude/scripts/tmp-prune.py"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/nase-tmp-prune.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

failures=0
source "$ROOT/tests/lib/assert.sh"
source "$ROOT/tests/lib/platform.sh"
if plat_perms_enforced; then PERMS=1; else PERMS=0; fi

# age <days-ago> <path>...: set mtime N days in the past.
age() {
  local stamp
  stamp=$(python3 -c "import time,sys; print(time.strftime('%Y%m%d%H%M', time.localtime(time.time()-float(sys.argv[1])*86400)))" "$1")
  shift
  touch -t "$stamp" "$@"
}

json_is() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if eval(sys.argv[2]) else 1)" "$1" "$2"; }

R="$TMP/root"
T="$R/workspace/tmp"
mkdir -p "$T/olddir/sub" "$T/mixeddir" "$T/keep" "$T/external-actions" "$T/.content-hashes" "$R/workspace/logs" "$R/workspace/kb" "$R/.claude"
for f in old.md referenced-kb.md referenced-log.md stale-log-ref.md recent.md olddir/sub/a.json \
  mixeddir/old.txt mixeddir/new.txt keep/helper.py external-actions/audit.json .content-hashes/h \
  tmp-prune-2099-01-01.tsv move-recovery-abc.md move-rollback-abc.md fsd-phases-b.md fsd-research-b.md \
  fsd-qa-b-state.json fsd-qa-b-r1.md fsd-secret-allowlist-b.txt kb-intake-2099-01-01.md; do
  printf x >"$T/$f"
done
age 10 "$T"/{.content-hashes/h,.content-hashes,tmp-prune-2099-01-01.tsv,move-recovery-abc.md,move-rollback-abc.md,fsd-phases-b.md,fsd-research-b.md,fsd-qa-b-state.json,fsd-qa-b-r1.md,fsd-secret-allowlist-b.txt,kb-intake-2099-01-01.md} \
  "$T"/{old.md,referenced-kb.md,referenced-log.md,stale-log-ref.md,olddir/sub/a.json,olddir/sub,olddir} \
  "$T"/{mixeddir/old.txt,mixeddir,keep/helper.py,keep,external-actions/audit.json,external-actions}
age 1 "$T/recent.md" "$T/mixeddir/new.txt"
printf 'see workspace/tmp/referenced-kb.md.\n' >"$R/workspace/kb/note.md"
printf x >"$T/report (1).pdf"
age 10 "$T/report (1).pdf"
printf 'saved to workspace/tmp/report (1).pdf here\n' >"$R/workspace/kb/spaced.md"
mkdir -p "$R/workspace/skills"
printf x >"$T/referenced-ledger.md"
printf x >"$T/referenced-skill.md"
age 10 "$T/referenced-ledger.md" "$T/referenced-skill.md"
printf '{"source_path": "workspace/tmp/referenced-ledger.md"}\n' >"$R/workspace/confluence-publications.jsonl"
printf 'reads workspace/tmp/referenced-skill.md\n' >"$R/workspace/skills/s.md"
printf -- '- 10:00 | draft at workspace/tmp/stale-log-ref.md\n' >"$R/workspace/logs/2099-01-01.md"
printf -- '- 10:00 | draft at workspace/tmp/referenced-log.md\n' >"$R/workspace/logs/2099-01-02.md"
printf -- '- 10:00 | nothing\n' >"$R/workspace/logs/2099-01-03-sre-tracker.md"

python3 "$HELPER" --root "$R" --log-days 1 --json >"$TMP/dry.json"
assert_cmd "dry-run deletes nothing" test -f "$T/old.md"
assert_cmd "dry-run counts the unreferenced old entries" \
  json_is "$TMP/dry.json" "d['targets']==4 and d['removed']==0 and d['kept']=={'never':11,'referenced':5,'recent':2} and sorted(d['target_paths'])==['workspace/tmp/fsd-qa-b-r1.md','workspace/tmp/old.md','workspace/tmp/olddir','workspace/tmp/stale-log-ref.md']"

python3 "$HELPER" --root "$R" --log-days 1 --apply --manifest "$TMP/manifest.tsv" --json >"$TMP/apply.json"
assert_cmd "old file removed" test ! -e "$T/old.md"
assert_cmd "old directory removed" test ! -e "$T/olddir"
assert_cmd "kb reference protects entry" test -f "$T/referenced-kb.md"
assert_cmd "reference to a name with spaces protects entry" test -f "$T/report (1).pdf"
assert_cmd "recent log reference protects entry" test -f "$T/referenced-log.md"
assert_cmd "reference outside the log window does not protect" test ! -e "$T/stale-log-ref.md"
assert_cmd "recent file kept" test -f "$T/recent.md"
assert_cmd "directory with a recent child kept" test -f "$T/mixeddir/old.txt"
assert_cmd "keep/ never deleted" test -f "$T/keep/helper.py"
assert_cmd "external-actions/ never deleted" test -f "$T/external-actions/audit.json"
assert_cmd ".content-hashes never deleted" test -f "$T/.content-hashes/h"
assert_cmd "earlier prune manifest never deleted" test -f "$T/tmp-prune-2099-01-01.tsv"
assert_cmd "move-recovery file never deleted" test -f "$T/move-recovery-abc.md"
assert_cmd "move-rollback file never deleted" test -f "$T/move-rollback-abc.md"
assert_cmd "fsd phase/research/QA state never deleted" test -f "$T/fsd-phases-b.md" -a -f "$T/fsd-research-b.md" -a -f "$T/fsd-qa-b-state.json" -a -f "$T/fsd-secret-allowlist-b.txt"
assert_cmd "kb-intake queue file never deleted" test -f "$T/kb-intake-2099-01-01.md"
assert_cmd "fsd QA round output is prunable" test ! -e "$T/fsd-qa-b-r1.md"
assert_cmd "publication ledger reference protects entry" test -f "$T/referenced-ledger.md"
assert_cmd "workspace skill reference protects entry" test -f "$T/referenced-skill.md"
assert_cmd "apply reports every target removed" json_is "$TMP/apply.json" "d['removed']==4 and not d['failed']"
assert_cmd "manifest lists exactly the deleted entries" \
  bash -c "[[ \$(cut -f1 '$TMP/manifest.tsv' | sort | tr '\n' ' ') == 'workspace/tmp/fsd-qa-b-r1.md workspace/tmp/old.md workspace/tmp/olddir workspace/tmp/stale-log-ref.md ' ]]"

# One reference in each durable source. Each one alone must protect its entry.
D="$TMP/durable"
mkdir -p "$D/workspace/tmp"
python3 - "$HELPER" "$D" <<'PY'
import importlib.util, pathlib, sys
sys.path.insert(0, str(pathlib.Path(sys.argv[1]).parent))
spec = importlib.util.spec_from_file_location("tmp_prune", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
root = pathlib.Path(sys.argv[2])
sources = [
    "workspace/efforts/e.md", "workspace/kb/k.md", "workspace/tasks/t.md",
    "workspace/journals/j.md", "workspace/recaps/r.md", "workspace/stats/s.md",
    "workspace/context.md", "workspace/communication-style.md",
    "workspace/confluence-publications.jsonl", "workspace/skills/s.md", ".claude/c.md",
]
missing = [d for d in module.DURABLE if not any(s == d or s.startswith(d + "/") for s in sources)]
assert not missing, f"no case for {missing}"
for number, source in enumerate(sources):
    path = root / source
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(f"see workspace/tmp/entry-{number}.md\n", encoding="utf-8")
    (root / f"workspace/tmp/entry-{number}.md").write_text("x", encoding="utf-8")
(root / "workspace/tmp/loose.md").write_text("x", encoding="utf-8")
PY
assert_cmd "every durable source has a case" test "$?" -eq 0
age 10 "$D"/workspace/tmp/*.md
python3 "$HELPER" --root "$D" --json >"$TMP/durable.json"
assert_cmd "a reference in any durable source protects its entry" \
  json_is "$TMP/durable.json" "d['target_paths']==['workspace/tmp/loose.md'] and d['kept']['referenced']==11"

printf x >"$T/second.md"
age 10 "$T/second.md"
python3 "$HELPER" --root "$R" --apply --manifest "$TMP/manifest.tsv" >/dev/null
assert_cmd "second run appends to the manifest" \
  bash -c "[[ \$(wc -l <'$TMP/manifest.tsv') -eq 5 ]] && grep -q 'workspace/tmp/old.md' '$TMP/manifest.tsv' && grep -q second.md <<< \"\$(tail -1 '$TMP/manifest.tsv')\""

printf x >"$T/old2.md"
age 10 "$T/old2.md"
printf 'x\n' >"$R/workspace/kb/unreadable.md"
chmod 000 "$R/workspace/kb/unreadable.md"
python3 "$HELPER" --root "$R" --apply >/dev/null 2>&1
rc=$?
chmod 644 "$R/workspace/kb/unreadable.md"
if [[ $(id -u) -ne 0 && $PERMS -eq 1 ]]; then
  assert_cmd "unreadable reference source exits 2" test "$rc" -eq 2
  assert_cmd "unreadable reference source deletes nothing" test -f "$T/old2.md"
elif [[ $PERMS -eq 0 ]]; then
  plat_count_skip  # chmod 000 leaves the file readable on NTFS under Git Bash
  printf 'SKIP  unreadable reference source\n'
fi

mkdir -p "$T/stuck"
printf x >"$T/stuck/f"
age 10 "$T/stuck/f" "$T/stuck"
chmod 555 "$T/stuck"
python3 "$HELPER" --root "$R" --apply --manifest "$TMP/fail.tsv" --json >"$TMP/fail.json"
rc=$?
chmod 755 "$T/stuck"
if [[ $(id -u) -ne 0 && $PERMS -eq 1 ]]; then
  assert_cmd "partial delete failure still exits 0" test "$rc" -eq 0
  assert_cmd "failed entry reported and excluded from bytes" json_is "$TMP/fail.json" "len(d['failed'])==1 and d['failed'][0].startswith('stuck:') and d['targets']==2 and d['removed']==1 and d['bytes']==1"
  assert_cmd "failed entry still in manifest" grep -q 'workspace/tmp/stuck' "$TMP/fail.tsv"
elif [[ $PERMS -eq 0 ]]; then
  plat_count_skip  # chmod 555 does not make the directory undeletable on NTFS under Git Bash
  printf 'SKIP  partial delete failure\n'
fi

printf x >"$T/old3.md"
age 10 "$T/old3.md"
python3 "$HELPER" --root "$R" --apply --manifest "$TMP/no-such-dir/m.tsv" >/dev/null 2>&1
rc=$?
assert_cmd "unwritable manifest exits 2" test "$rc" -eq 2
assert_cmd "unwritable manifest deletes nothing" test -f "$T/old3.md"
(cd "$TMP" && python3 "$HELPER" --root "$R" --manifest rel.tsv >/dev/null)
assert_cmd "relative manifest resolves against --root" test -f "$R/rel.tsv" -a ! -e "$TMP/rel.tsv"

python3 "$HELPER" --root "$TMP/missing" >/dev/null 2>&1
assert_cmd "missing workspace/tmp exits 2" test $? -eq 2
python3 "$HELPER" --root "$R" --days 0 >/dev/null 2>&1
assert_cmd "non-positive --days exits 2" test $? -eq 2
python3 "$HELPER" --root "$R" --days nan >/dev/null 2>&1
assert_cmd "nan --days exits 2" test $? -eq 2

# Names the reference regex cannot match are searched as fixed text.
N="$TMP/unusual"
mkdir -p "$N/workspace/tmp/run (a)" "$N/workspace/kb"
printf x >"$N/workspace/tmp/run (a)/out.txt"
printf x >"$N/workspace/tmp/notes (b).md"
printf x >"$N/workspace/tmp/gone (c).md"
age 10 "$N/workspace/tmp/run (a)/out.txt" "$N/workspace/tmp/run (a)" "$N/workspace/tmp/notes (b).md" "$N/workspace/tmp/gone (c).md"
printf 'see workspace/tmp/run (a) and workspace/tmp/notes (b).md for detail\n' >"$N/workspace/kb/ref.md"
python3 "$HELPER" --root "$N" --apply >/dev/null
assert_cmd "apply keeps a referenced directory with an unusual name" test -f "$N/workspace/tmp/run (a)/out.txt"
assert_cmd "apply keeps a referenced file with an unusual name" test -f "$N/workspace/tmp/notes (b).md"
assert_cmd "apply still removes an unreferenced unusual name" test ! -e "$N/workspace/tmp/gone (c).md"

# A name with bytes that are not UTF-8 reaches the scan with lone surrogates.
printf 'see workspace/tmp/a?b here\n' >"$N/workspace/kb/ref.md"
python3 - "$HELPER" "$N" <<'PY'
import importlib.util
import sys
from pathlib import Path

spec = importlib.util.spec_from_file_location("tmp_prune", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
name = "a\udcffb"
found = module.referenced(Path(sys.argv[2]), 0, [name])
assert name in found, found
PY
assert_cmd "a name that is not UTF-8 does not stop the reference scan" test $? -eq 0

E="$TMP/evidence"
mkdir -p "$E/workspace/tmp" "$E/workspace/kb/__pycache__"
evidence=(utf16.md utf16-nomark.md nul.md backslash.md json.md Case-Report.md "Spaced (Case).md" "spaced back (1).md" nul-list.md nul-last.md)
for f in "${evidence[@]}" unmentioned.md cached.md; do
  printf x >"$E/workspace/tmp/$f"
  age 10 "$E/workspace/tmp/$f"
done
python3 - "$E/workspace/kb" <<'PY'
import sys
from pathlib import Path

kb = Path(sys.argv[1])
(kb / "utf16.md").write_bytes("see workspace/tmp/utf16.md\n".encode("utf-16"))
(kb / "utf16-nomark.md").write_bytes("see workspace/tmp/utf16-nomark.md\n".encode("utf-16-le"))
(kb / "nul.md").write_bytes(b"\0 see workspace/tmp/nul.md\n")
(kb / "nul-list.md").write_bytes(b"workspace/tmp/nul-list.md\0workspace/tmp/nul-last.md\0")
(kb / "backslash.md").write_bytes(b"see D:\\nase\\workspace\\tmp\\backslash.md and workspace\\tmp\\spaced back (1).md\n")
(kb / "ledger.json").write_bytes(b'{"path": "workspace\\\\tmp\\\\json.md"}\n')
(kb / "case.md").write_bytes(b"see Workspace/TMP/case-report.md and workspace/tmp/spaced (case).md\n")
(kb / "__pycache__" / "x.pyc").write_bytes(b"workspace/tmp/cached.md")
PY
python3 "$HELPER" --root "$E" --apply --json >"$TMP/evidence.json"
labels=("a UTF-16 source" "a UTF-16 source without a byte order mark" "a source with a NUL byte" "a path with backslashes" \
  "a JSON-escaped path" "a path in other letter case" "an unusual name in other letter case" "an unusual name after backslashes" \
  "a NUL-separated list" "the end of a NUL-separated list")
for i in "${!evidence[@]}"; do
  assert_cmd "a mention in ${labels[$i]} protects the entry" test -f "$E/workspace/tmp/${evidence[$i]}"
done
assert_cmd "an unmentioned entry beside them is still removed" test ! -e "$E/workspace/tmp/unmentioned.md"
assert_cmd "a mention inside __pycache__ does not protect" test ! -e "$E/workspace/tmp/cached.md"

# Runs on every platform: the chmod 000 case above cannot make a file unreadable on Windows.
printf x >"$E/workspace/tmp/unmentioned.md"
age 10 "$E/workspace/tmp/unmentioned.md"
python3 - "$HELPER" "$E" <<'PY'
import importlib.util
import os
import sys
from pathlib import Path

spec = importlib.util.spec_from_file_location("tmp_prune", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
root = Path(sys.argv[2])
real_scandir, real_listdir, real_read = os.scandir, os.listdir, Path.read_bytes


def deny(real, suffix):
    def call(path, *args):
        if str(path).endswith(suffix):
            raise PermissionError(13, "denied", str(path))
        return real(path, *args)
    return call


os.scandir = deny(real_scandir, "kb")
assert module.referenced(root, 0, ["unmentioned.md"]) is None, "unlistable folder"
os.scandir = real_scandir
(root / "workspace/logs").mkdir()
os.listdir = deny(real_listdir, "logs")
assert module.referenced(root, 14, ["unmentioned.md"]) is None, "unlistable logs"
assert module.referenced(root, 0, ["unmentioned.md"]) is not None, "logs are not read with --log-days 0"
os.listdir = real_listdir
assert module.referenced(root, 14, ["unmentioned.md"]) is not None, "empty logs"
Path.read_bytes = deny(real_read, "nul.md")
assert module.referenced(root, 0, ["unmentioned.md"]) is None, "unreadable file"
sys.argv = ["tmp-prune.py", "--root", str(root), "--apply"]
assert module.main() == 2
PY
assert_cmd "a folder or file that cannot be read stops the scan with exit 2" test $? -eq 0
assert_cmd "a failed scan deletes nothing" test -f "$E/workspace/tmp/unmentioned.md"

ln -s "$TMP/no-such-kb" "$E/workspace/journals" 2>/dev/null
if [[ -L $E/workspace/journals ]]; then
  python3 "$HELPER" --root "$E" --apply >/dev/null 2>&1
  assert_cmd "a source that is a dangling link stops the scan with exit 2" test $? -eq 2
  assert_cmd "a dangling source deletes nothing" test -f "$E/workspace/tmp/unmentioned.md"
else
  plat_count_skip  # Git Bash cannot make a link to a missing target
  printf 'SKIP  dangling reference source\n'
fi

O="$TMP/readonly"
mkdir -p "$O/workspace/tmp/clone/objects"
printf x >"$O/workspace/tmp/clone/objects/pack"
printf x >"$O/workspace/tmp/single.md"
age 10 "$O/workspace/tmp/clone/objects/pack" "$O/workspace/tmp/single.md" "$O/workspace/tmp/clone/objects" "$O/workspace/tmp/clone"
chmod 444 "$O/workspace/tmp/clone/objects/pack" "$O/workspace/tmp/single.md"
python3 "$HELPER" --root "$O" --apply --json >"$TMP/readonly.json"
assert_cmd "a folder with a read-only file is removed" test ! -e "$O/workspace/tmp/clone"
assert_cmd "a read-only file is removed" test ! -e "$O/workspace/tmp/single.md"
assert_cmd "read-only entries are not reported as failed" json_is "$TMP/readonly.json" "d['removed']==2 and not d['failed']"

python3 - "$HELPER" <<'PY'
import importlib.util
import os
import sys

spec = importlib.util.spec_from_file_location("tmp_prune", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
refusal = OSError("Cannot call rmtree on a symbolic link")
try:
    module.retry_writable(os.path.islink, "entry", refusal)
except OSError as exc:
    assert exc is refusal, exc
else:
    raise AssertionError("a refused junction was counted as removed")

# A link that cannot be deleted keeps the mode of its target.
changed = []
os.chmod = lambda path, mode: changed.append(path)
for check in ("islink", "isjunction"):
    real = getattr(os.path, check)
    setattr(os.path, check, lambda path: True)
    try:
        module.retry_writable(os.unlink, "entry", refusal)
    except OSError as exc:
        assert exc is refusal and not changed, (check, exc, changed)
    else:
        raise AssertionError(check)
    setattr(os.path, check, real)
PY
assert_cmd "a refusal to follow a link is not retried" test $? -eq 0

plat_skip_summary
printf '\n%d failed\n' "$failures"
[[ $failures -eq 0 ]]
