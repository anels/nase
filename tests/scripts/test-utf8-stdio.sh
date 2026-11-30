#!/usr/bin/env bash
# UTF-8 standard streams on a narrow locale. Windows gives a redirected stream the ANSI
# code page, so every entry script in .claude/scripts calls nase_script.utf8_stdio().
#
# What has to hold: each entry script calls it first under __main__ or is allowlisted here,
# importing a script never changes the streams and works under `python3 -I`, and Chinese
# text survives the calls that used to fail under cp1252.
#
# Run from repo root: bash tests/scripts/test-utf8-stdio.sh

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
SCRIPTS="$ROOT/.claude/scripts"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0

ok() { printf 'PASS  %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf 'FAIL  %s%s\n' "$1" "${2:+: $2}" >&2; fail=$((fail + 1)); }

cat > "$TMP/entry_scripts.py" <<'PY'
import ast
import importlib.util
import pathlib
import sys

SCRIPTS = pathlib.Path(sys.argv[2])
# Entry scripts that must not call utf8_stdio(), each with the reason.
ALLOWED = {
    "shell_scan.py": "the guards decode command text through it, and a decoding change can move a verdict",
    "prose-lint.py": "it configures stdout and stderr itself and reads stdin as bytes",
}


def is_main_guard(node):
    return isinstance(node, ast.If) and ast.unparse(node.test) == "__name__ == '__main__'"


def is_call(node):
    return isinstance(node, ast.Call) and getattr(node.func, "id", "") == "utf8_stdio"


entries = {}
for path in sorted(SCRIPTS.glob("*.py")):
    tree = ast.parse(path.read_text(encoding="utf-8"))
    guards = [node for node in tree.body if is_main_guard(node)]
    if guards:
        entries[path] = (tree, guards[0])

problems = [
    f"{name}: allowlisted but is not an entry script"
    for name in ALLOWED
    if SCRIPTS / name not in entries
]

if sys.argv[1] == "static":
    for path, (tree, guard) in entries.items():
        calls = [node for node in ast.walk(tree) if is_call(node)]
        if path.name in ALLOWED:
            if calls:
                problems.append(f"{path.name}: allowlisted ({ALLOWED[path.name]}) but calls utf8_stdio()")
            continue
        first = guard.body[0]
        if not (isinstance(first, ast.Expr) and is_call(first.value)):
            problems.append(f"{path.name}: the first statement under __main__ is not utf8_stdio()")
        elif calls != [first.value]:
            problems.append(f"{path.name}: utf8_stdio() is also called outside __main__")
        if not any(
            isinstance(node, ast.ImportFrom)
            and node.module == "nase_script"
            and any(alias.name == "utf8_stdio" for alias in node.names)
            for node in ast.walk(tree)
        ):
            problems.append(f"{path.name}: utf8_stdio is not imported from nase_script")
else:
    # Run with -I, so no script directory is on sys.path unless the script adds it. Each
    # load starts from the same path and without the local modules an earlier one imported.
    streams = (sys.stdin, sys.stdout, sys.stderr)
    for stream in streams:
        stream.reconfigure(encoding="latin-1")
    clean_path = list(sys.path)
    for path in entries:
        sys.path[:] = clean_path
        for name, module in list(sys.modules.items()):
            if str(getattr(module, "__file__", "") or "").startswith(str(SCRIPTS)):
                del sys.modules[name]
        spec = importlib.util.spec_from_file_location(f"probe_{path.stem.replace('-', '_')}", path)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        try:
            spec.loader.exec_module(module)
        except BaseException as exc:
            problems.append(f"{path.name}: import fails: {type(exc).__name__}: {exc}")
        if {stream.encoding for stream in streams} != {"latin-1"}:
            problems.append(f"{path.name}: importing it changed a stream encoding")
            for stream in streams:
                stream.reconfigure(encoding="latin-1")

print("\n".join(problems))
sys.exit(1 if problems else 0)
PY

if out=$(python3 "$TMP/entry_scripts.py" static "$SCRIPTS" 2>&1); then
  ok "every entry script calls utf8_stdio() under __main__ or is allowlisted"
else
  bad "every entry script calls utf8_stdio() under __main__ or is allowlisted" "$out"
fi
if out=$(python3 -I "$TMP/entry_scripts.py" import "$SCRIPTS" 2>&1); then
  ok "every entry script imports under python3 -I and leaves the streams alone"
else
  bad "every entry script imports under python3 -I and leaves the streams alone" "$out"
fi

# ── Chinese text under cp1252 ────────────────────────────────────────────────
# The fixtures are written by Python so no shell or argv code page touches them. The old
# log line must decode as cp1252, or the unfixed checker would skip it instead of blocking.
python3 - "$TMP" <<'PY' || { printf 'FAIL  fixture setup\n' >&2; exit 1; }
import json
import pathlib
import sys

tmp = pathlib.Path(sys.argv[1])


def write(name, text):
    path = tmp / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(text.encode("utf-8"))
    return path


old = "# Work Log\n\n## Sessions\n\n- 09:16 [done] 知识库测试工具\n"
log = write("root/workspace/logs/2026-10-01.md", old)
old.encode("utf-8").decode("cp1252")
for name, line in (
    ("keep.json", "- 09:30 | kb-review: 中文总结"),
    ("add-bad.json", "- 09:31 [wip] 中文总结"),
):
    payload = {"tool_name": "Write", "tool_input": {"file_path": str(log), "content": f"{old}{line}\n"}}
    write(name, json.dumps(payload, ensure_ascii=False))
write("root/workspace/kb/a.md", "知识库\n")
write("root/workspace/tmp/content.md", "知识库\n中文总结\n")
write("repos.json", json.dumps(
    [{"name": "知识库", "value": 3}, {"name": "测试工具", "value": 2}], ensure_ascii=False))
PY

narrow() { env -u PYTHONUTF8 PYTHONIOENCODING=cp1252 python3 "$@"; }

rc=0
narrow "$SCRIPTS/daily-log-line-check.py" < "$TMP/keep.json" > "$TMP/log.out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ ! -s "$TMP/log.out" ]; then
  ok "daily-log check passes a Write that keeps an older Chinese line"
else
  bad "daily-log check passes a Write that keeps an older Chinese line" "rc=$rc $(cat "$TMP/log.out")"
fi

rc=0
narrow "$SCRIPTS/daily-log-line-check.py" < "$TMP/add-bad.json" > "$TMP/log-bad.out" 2>&1 || rc=$?
if [ "$rc" -eq 2 ] && grep -qF -- '- 09:31 [wip] 中文总结' "$TMP/log-bad.out" \
  && ! grep -qF -- '09:16' "$TMP/log-bad.out"; then
  ok "daily-log check still blocks only the added Chinese line, and prints it as UTF-8"
else
  bad "daily-log check still blocks only the added Chinese line, and prints it as UTF-8" "rc=$rc $(cat "$TMP/log-bad.out")"
fi

GUARD="$SCRIPTS/workspace-write-guard.py"
staged=$(python3 "$GUARD" stage --root "$TMP/root" --target workspace/kb/a.md \
  --content-file workspace/tmp/content.md --skill test \
  | python3 -c 'import json, sys; sys.stdout.write(json.load(sys.stdin)["staged"])')
rc=0
narrow "$GUARD" diff --root "$TMP/root" --target workspace/kb/a.md --staged "$staged" \
  > "$TMP/diff.out" 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && grep -qF -- '+中文总结' "$TMP/diff.out"; then
  ok "workspace write guard prints a diff of Chinese text"
else
  bad "workspace write guard prints a diff of Chinese text" "rc=$rc $(cat "$TMP/diff.out")"
fi

rc=0
narrow "$SCRIPTS/chart-svg.py" treemap --data "$TMP/repos.json" > "$TMP/file.svg" 2>"$TMP/file.err" || rc=$?
if [ "$rc" -eq 0 ] && grep -qF '知识库' "$TMP/file.svg" && grep -qF '测试工具' "$TMP/file.svg"; then
  ok "chart-svg draws Chinese labels from a data file"
else
  bad "chart-svg draws Chinese labels from a data file" "rc=$rc $(tail -n 3 "$TMP/file.err")"
fi

rc=0
narrow "$SCRIPTS/chart-svg.py" treemap --data - < "$TMP/repos.json" > "$TMP/stdin.svg" 2>"$TMP/stdin.err" || rc=$?
if [ "$rc" -eq 0 ] && grep -qF '知识库' "$TMP/stdin.svg" && cmp -s "$TMP/file.svg" "$TMP/stdin.svg"; then
  ok "chart-svg --data - round-trips Chinese labels from stdin"
else
  bad "chart-svg --data - round-trips Chinese labels from stdin" "rc=$rc $(tail -n 3 "$TMP/stdin.err")"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
