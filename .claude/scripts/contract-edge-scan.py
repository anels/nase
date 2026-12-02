#!/usr/bin/env python3
"""Find other local repos that consume a symbol a PR removes or changes.

Reads a unified diff, extracts outward-facing symbols (HTTP routes, exported types and
methods, DTO fields, config keys, env vars, SQL objects, event names, feature flags), then
runs one read-only `git grep` per repo listed in `.local-paths` against that repo's default
branch ref. It reports where the symbols appear, so a reviewer can cite `repo:path:line`.

Usage:
  contract-edge-scan.py --diff FILE [--local-paths FILE] [--exclude-repo PATH ...]
                        [--include-added] [--max-symbols N] [--max-hits N]
                        [--timeout SECONDS] [--out FILE]

A hit means "this repo mentions the symbol", not "this repo breaks". The caller reads the
hit before claiming impact. A repo that is not cloned, or whose ref is old, is reported
as such and never read as "no consumers".

Exit 0 on success, even with no hits. Exit 1 when the diff cannot be read. Exit 2 on usage.
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))

from nase_script import utf8_stdio

DEFAULT_MAX_SYMBOLS = 20
DEFAULT_MAX_HITS = 4
DEFAULT_TIMEOUT = 20
MAX_PARSED_GREP_LINES = 5000
# `git grep --max-count` caps matches per file across every pattern at once. A low cap hides
# a symbol that sits lower in the file than another symbol's matches, so keep it generous.
MAX_MATCHES_PER_FILE = 40
HIT_TEXT_CHARS = 160
MIN_IDENT_LEN = 5
MIN_ROUTE_LEN = 4

HUNK_RE = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")
GREP_LINE_RE = re.compile(r"^(.*?):(\d+):(.*)$")
SECRET_LINE_RE = re.compile(
    r"(?i)(secret|password|passwd|token|api[_-]?key)\s*[:=]\s*\S{8,}"
)

TEST_PATH_RE = re.compile(
    r"(^|/)(tests?|__tests__|specs?|fixtures)(/|$)"
    r"|\.(test|spec)\.[jt]sx?$|Tests?\.cs$|_test\.(py|go)$|(^|/)test_[^/]+\.py$"
)
NOISE_SOURCE_RE = re.compile(
    r"\.(md|txt|lock|snap|min\.js|g\.cs)$|package-lock\.json$|(^|/)dist/"
)
SCHEMA_PATH_RE = re.compile(r"(?i)(dto|schema|contract|types?|models?|openapi|swagger)")

STOP_SYMBOLS = frozenset(
    {
        "get",
        "set",
        "name",
        "value",
        "type",
        "data",
        "index",
        "main",
        "test",
        "create",
        "update",
        "delete",
        "handle",
        "execute",
        "run",
        "init",
        "dispose",
        "tostring",
        "equals",
        "result",
        "response",
        "request",
        "options",
        "config",
        "settings",
        "error",
        "message",
        "status",
        "items",
        "count",
        "default",
        "start",
        "stop",
        "close",
        "open",
        "read",
        "write",
        "load",
        "save",
        "build",
        "process",
        "service",
        "client",
        "server",
        "manager",
        "helper",
        "context",
        "model",
        "entity",
        "program",
        "startup",
        "task",
        "event",
        "props",
        "state",
        "action",
        "command",
        "query",
        "handler",
        "factory",
        "builder",
        "provider",
    }
)

IDENT_KINDS = frozenset({"symbol", "method", "field", "flag"})
KIND_PRIORITY = {
    "route": 0,
    "symbol": 1,
    "method": 2,
    "field": 3,
    "config": 4,
    "sql": 5,
    "event": 6,
    "flag": 7,
}
DIRECTION_PRIORITY = {"removed": 0, "changed": 1, "added": 2}

_DECL_MODS = r"(?:(?:static|abstract|sealed|partial|async|readonly|default|declare|virtual|override)\s+)*"
_CS_TYPE = r"[\w<>\[\],.?]+"

# (kind, regex, path predicate or None). Group 1 is the symbol.
EXTRACTORS: list[tuple[str, re.Pattern[str], Any]] = [
    (
        "route",
        re.compile(r"""\[Http(?:Get|Post|Put|Delete|Patch)\(\s*"([^"]+)\""""),
        None,
    ),
    ("route", re.compile(r"""\[Route\(\s*"([^"]+)\""""), None),
    (
        "route",
        re.compile(r"""\.(?:get|post|put|delete|patch)\(\s*['"`](/[^'"`]+)"""),
        None,
    ),
    (
        "route",
        re.compile(r"""@\w+\.(?:route|get|post|put|delete|patch)\(\s*['"](/[^'"]+)"""),
        None,
    ),
    (
        "symbol",
        re.compile(
            rf"\b(?:public|export)\s+{_DECL_MODS}(?:class|interface|enum|struct|record|type|function|const)"
            r"\s+([A-Za-z_]\w+)"
        ),
        None,
    ),
    (
        "method",
        re.compile(
            rf"\bpublic\s+{_DECL_MODS}{_CS_TYPE}\s+([A-Z]\w+)\s*(?:<[^>]*>)?\s*\("
        ),
        None,
    ),
    ("field", re.compile(rf"\bpublic\s+{_CS_TYPE}\s+([A-Z]\w+)\s*\{{\s*get"), None),
    (
        "field",
        re.compile(r"^\s{2,}([A-Za-z_]\w*)\??\s*:\s*[A-Za-z\[{'\"]"),
        lambda p: (
            bool(SCHEMA_PATH_RE.search(p)) and p.endswith((".ts", ".tsx", ".d.ts"))
        ),
    ),
    (
        "field",
        re.compile(r'^\s*"([A-Za-z_]\w*)"\s*:'),
        lambda p: bool(SCHEMA_PATH_RE.search(p)) and p.endswith(".json"),
    ),
    ("config", re.compile(r"process\.env\.([A-Z][A-Z0-9_]+)"), None),
    ("config", re.compile(r"""GetEnvironmentVariable\(\s*"([^"]+)\""""), None),
    ("config", re.compile(r"""Configuration\[\s*"([^"]+)"\s*\]"""), None),
    ("config", re.compile(r"""GetSection\(\s*"([^"]+)\""""), None),
    (
        "config",
        re.compile(r"""os\.environ(?:\.get)?[\[(]\s*['"]([A-Z][A-Z0-9_]+)"""),
        None,
    ),
    (
        "sql",
        re.compile(
            r"""(?i)\b(?:ALTER|CREATE)\s+(?:OR\s+REPLACE\s+)?(?:TABLE|VIEW)\s+"""
            r"""(?:IF\s+(?:NOT\s+)?EXISTS\s+)?([\w.\[\]"]+)"""
        ),
        None,
    ),
    (
        "sql",
        re.compile(
            r"(?i)\b(?:ADD|DROP|RENAME)\s+COLUMN\s+(?:IF\s+(?:NOT\s+)?EXISTS\s+)?(\w+)"
        ),
        None,
    ),
    (
        "event",
        re.compile(
            r"""(?i)(?:topic|queue|eventname|eventtype|subject|channel)\w*\s*[:=]\s*["']([\w.:/-]{4,})["']"""
        ),
        None,
    ),
    (
        "flag",
        re.compile(
            r"""(?i)(?:isenabled|isfeatureenabled|getflag|featureflag|variation)\w*\(\s*["']([\w.:-]{4,})["']"""
        ),
        None,
    ),
]


def strip_diff_path(raw: str, prefix: str) -> str | None:
    value = raw.split("\t", 1)[0].strip()
    if value == "/dev/null":
        return None
    return value[len(prefix) :] if value.startswith(prefix) else value


def parse_diff(text: str) -> list[tuple[str, str, int, str]]:
    """Return (path, sign, line number, text) for every added or removed line."""
    out: list[tuple[str, str, int, str]] = []
    old_path: str | None = None
    new_path: str | None = None
    cur = ""
    rem_old = rem_new = old_no = new_no = 0
    for raw in text.splitlines():
        if rem_old > 0 or rem_new > 0:
            if raw.startswith("+"):
                out.append((cur, "+", new_no, raw[1:]))
                new_no += 1
                rem_new -= 1
            elif raw.startswith("-"):
                out.append((cur, "-", old_no, raw[1:]))
                old_no += 1
                rem_old -= 1
            elif raw.startswith("\\"):
                continue
            else:
                old_no += 1
                new_no += 1
                rem_old -= 1
                rem_new -= 1
            continue
        if raw.startswith("diff --git"):
            old_path = new_path = None
        elif raw.startswith("--- "):
            old_path = strip_diff_path(raw[4:], "a/")
        elif raw.startswith("+++ "):
            new_path = strip_diff_path(raw[4:], "b/")
        elif raw.startswith("@@"):
            match = HUNK_RE.match(raw)
            if not match:
                continue
            old_no = int(match.group(1))
            rem_old = int(match.group(2)) if match.group(2) is not None else 1
            new_no = int(match.group(3))
            rem_new = int(match.group(4)) if match.group(4) is not None else 1
            cur = new_path or old_path or ""
    return out


def route_symbol(value: str) -> str | None:
    parts = re.split(r"\{[^}]*\}|:[A-Za-z_]\w*|<[^>]*>", value)
    best = max(parts, key=len).strip()
    return best if len(best.strip("/")) >= MIN_ROUTE_LEN else None


def usable_symbol(kind: str, symbol: str) -> str | None:
    if kind == "route":
        return route_symbol(symbol)
    symbol = symbol.strip().strip('"')
    if kind in ("symbol", "method", "field"):
        if len(symbol) < MIN_IDENT_LEN or symbol.lower() in STOP_SYMBOLS:
            return None
    elif len(symbol) < MIN_IDENT_LEN:
        return None
    return symbol


def extract_symbols(
    changed: list[tuple[str, str, int, str]], include_added: bool
) -> list[dict[str, Any]]:
    found: dict[str, dict[str, Any]] = {}
    for path, sign, lineno, text in changed:
        if not path or TEST_PATH_RE.search(path) or NOISE_SOURCE_RE.search(path):
            continue
        for kind, regex, applies in EXTRACTORS:
            if applies is not None and not applies(path):
                continue
            for match in regex.finditer(text):
                symbol = usable_symbol(kind, match.group(1))
                if symbol is None:
                    continue
                entry = found.setdefault(
                    symbol,
                    {"symbol": symbol, "kind": kind, "sides": set(), "source": {}},
                )
                if KIND_PRIORITY[kind] < KIND_PRIORITY[entry["kind"]]:
                    entry["kind"] = kind
                entry["sides"].add(sign)
                entry["source"].setdefault(sign, f"{path}:{lineno}")
    symbols = []
    for entry in found.values():
        sides = entry["sides"]
        direction = (
            "changed"
            if sides == {"+", "-"}
            else "removed"
            if sides == {"-"}
            else "added"
        )
        if direction == "added" and not include_added:
            continue
        symbols.append(
            {
                "symbol": entry["symbol"],
                "kind": entry["kind"],
                "direction": direction,
                "source": entry["source"].get("-") or entry["source"].get("+"),
            }
        )
    symbols.sort(
        key=lambda s: (
            DIRECTION_PRIORITY[s["direction"]],
            KIND_PRIORITY[s["kind"]],
            s["symbol"],
        )
    )
    return symbols


def git(repo: Path, *args: str, timeout: int) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        capture_output=True,
        text=True,
        errors="replace",
        timeout=timeout,
        check=False,
    )


def load_repos(local_paths: Path) -> tuple[list[dict[str, Any]], list[dict[str, str]]]:
    repos: list[dict[str, Any]] = []
    skipped: list[dict[str, str]] = []
    seen: set[Path] = set()
    for raw_line in local_paths.read_text(
        encoding="utf-8", errors="replace"
    ).splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        key, value = key.strip(), value.strip()
        if key == "backup-target" or not ("/" in value or "\\" in value):
            continue
        path = Path(value).expanduser()
        if not (path / ".git").exists():
            skipped.append({"repo": key, "reason": "not a local git checkout"})
            continue
        resolved = path.resolve()
        if resolved in seen:
            continue
        seen.add(resolved)
        repos.append({"repo": key, "path": resolved})
    return repos, skipped


def resolve_ref(repo: Path, timeout: int) -> str:
    head = git(repo, "symbolic-ref", "-q", "refs/remotes/origin/HEAD", timeout=timeout)
    if head.returncode == 0 and head.stdout.strip():
        return head.stdout.strip().removeprefix("refs/remotes/")
    for candidate in ("origin/main", "origin/master", "origin/develop"):
        probe = git(
            repo,
            "rev-parse",
            "--verify",
            "-q",
            f"{candidate}^{{commit}}",
            timeout=timeout,
        )
        if probe.returncode == 0:
            return candidate
    return "HEAD"


def ref_facts(repo: Path, ref: str, timeout: int) -> tuple[str, int | None]:
    sha = git(repo, "rev-parse", "--short", ref, timeout=timeout).stdout.strip()
    stamp = git(repo, "log", "-1", "--format=%ct", ref, timeout=timeout).stdout.strip()
    age = max(0, int((time.time() - int(stamp)) // 86400)) if stamp.isdigit() else None
    return sha, age


def clean_text(text: str) -> str:
    text = text.strip()
    if SECRET_LINE_RE.search(text):
        return "[redacted: credential-like line]"
    return text if len(text) <= HIT_TEXT_CHARS else text[: HIT_TEXT_CHARS - 3] + "..."


def symbol_in_text(symbol: dict[str, Any], text: str) -> bool:
    if symbol["kind"] in IDENT_KINDS:
        return (
            re.search(rf"(?<![\w]){re.escape(symbol['symbol'])}(?![\w])", text)
            is not None
        )
    return symbol["symbol"] in text


def scan_repo(
    repo: dict[str, Any], symbols: list[dict[str, Any]], timeout: int
) -> tuple[dict[str, Any], list[tuple[dict[str, Any], dict[str, Any]]]]:
    path: Path = repo["path"]
    info: dict[str, Any] = {"repo": repo["repo"]}
    try:
        ref = resolve_ref(path, timeout)
        sha, age = ref_facts(path, ref, timeout)
        args = ["grep", "-n", "-I", "-F", "--max-count", str(MAX_MATCHES_PER_FILE)]
        for item in symbols:
            args += ["-e", item["symbol"]]
        args += [
            ref,
            "--",
            ".",
            ":(exclude)*.md",
            ":(exclude)*lock*",
            ":(exclude)*.min.*",
            ":(exclude)*.snap",
        ]
        result = git(path, *args, timeout=timeout)
    except subprocess.TimeoutExpired:
        info["skipped"] = f"git timed out after {timeout}s"
        return info, []
    except OSError as exc:
        info["skipped"] = f"git failed: {exc}"
        return info, []
    info.update({"ref": ref, "sha": sha, "ref_age_days": age})
    if result.returncode not in (0, 1):
        info["skipped"] = f"git grep exit {result.returncode}"
        return info, []
    hits: list[tuple[dict[str, Any], dict[str, Any]]] = []
    prefix = f"{ref}:"
    for line in result.stdout.splitlines()[:MAX_PARSED_GREP_LINES]:
        body = line[len(prefix) :] if line.startswith(prefix) else line
        match = GREP_LINE_RE.match(body)
        if not match:
            continue
        file_path, lineno, text = match.group(1), int(match.group(2)), match.group(3)
        hit = {
            "repo": repo["repo"],
            "ref": ref,
            "path": file_path,
            "line": lineno,
            "text": clean_text(text),
        }
        hits.extend((item, hit) for item in symbols if symbol_in_text(item, text))
    return info, hits


def build_report(args: argparse.Namespace, diff_text: str) -> dict[str, Any]:
    symbols = extract_symbols(parse_diff(diff_text), args.include_added)
    truncated = len(symbols) > args.max_symbols
    symbols = symbols[: args.max_symbols]
    report: dict[str, Any] = {
        "symbols": symbols,
        "consumers": [],
        "repos_scanned": [],
        "repos_skipped": [],
        "truncated": truncated,
    }
    if not symbols:
        return report
    local_paths = Path(args.local_paths)
    if not local_paths.is_file():
        report["repos_skipped"].append(
            {"repo": "*", "reason": f"{local_paths} not found"}
        )
        return report
    excluded = {Path(p).expanduser().resolve() for p in args.exclude_repo}
    repos, skipped = load_repos(local_paths)
    report["repos_skipped"].extend(skipped)
    by_symbol: dict[str, list[dict[str, Any]]] = {s["symbol"]: [] for s in symbols}
    for repo in repos:
        if repo["path"] in excluded:
            continue
        info, hits = scan_repo(repo, symbols, args.timeout)
        if "skipped" in info:
            report["repos_skipped"].append(
                {"repo": info["repo"], "reason": info["skipped"]}
            )
            continue
        report["repos_scanned"].append(info)
        for item, hit in hits:
            by_symbol[item["symbol"]].append(hit)
    for item in symbols:
        hits = by_symbol[item["symbol"]]
        report["consumers"].append(
            {
                **item,
                "repos_with_hits": sorted({h["repo"] for h in hits}),
                "hits": hits[: args.max_hits],
                "hits_omitted": max(0, len(hits) - args.max_hits),
            }
        )
    return report


def main() -> int:
    parser = argparse.ArgumentParser(description=(__doc__ or "").split("\n\n")[0])
    parser.add_argument("--diff", required=True, help="unified diff file")
    parser.add_argument(
        "--local-paths",
        default=str(Path(__file__).resolve().parents[2] / ".local-paths"),
    )
    parser.add_argument(
        "--exclude-repo",
        action="append",
        default=[],
        help="repo path to skip (the PR's own)",
    )
    parser.add_argument(
        "--include-added",
        action="store_true",
        help="also scan symbols the diff only adds",
    )
    parser.add_argument("--max-symbols", type=int, default=DEFAULT_MAX_SYMBOLS)
    parser.add_argument("--max-hits", type=int, default=DEFAULT_MAX_HITS)
    parser.add_argument("--timeout", type=int, default=DEFAULT_TIMEOUT)
    parser.add_argument("--out", help="write JSON here instead of stdout")
    args = parser.parse_args()
    try:
        diff_text = Path(args.diff).read_text(encoding="utf-8", errors="replace")
    except OSError as exc:
        print(f"cannot read diff: {exc}", file=sys.stderr)
        return 1
    payload = json.dumps(build_report(args, diff_text), indent=2, ensure_ascii=False)
    if args.out:
        Path(args.out).write_text(payload + "\n", encoding="utf-8")
    else:
        print(payload)
    return 0


if __name__ == "__main__":
    utf8_stdio()
    sys.exit(main())
