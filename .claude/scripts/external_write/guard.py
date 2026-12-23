from __future__ import annotations

import argparse
import json
import os
import re
import sys
from pathlib import Path, PureWindowsPath
from typing import NamedTuple

import shell_scan
import shell_text

from .account import launch_argv
from .base import ActionError
from .classification import (
    GH_API_LISTED_READ,
    GRAPHQL_FILE_BASE,
    GUARDED_EXECUTABLES,
    KUBECTL_CONTEXT_SWITCH,
    PYTHON_VALUE_OPTIONS,
    TERRAFORM_WORKSPACE_SWITCH,
    UNRECOGNIZED_SHELL_COMMAND,
    classify,
    gh_api_declaration_problem,
    graphql_file_words,
    program_name,
)

# A path prefix still names the same binary, so `/usr/bin/gh` counts; a longer word that
# merely starts with one does not, so `github`, `azure`, and `terraform-docs` do not.
GUARDED_MENTION_RE = re.compile(
    r"(?<![\w-])(?:"
    + "|".join(GUARDED_EXECUTABLES)
    + r")(?:\.(?:exe|cmd|bat|com))?(?![\w.-])",
    re.IGNORECASE,
)
EXACT_WORD_RULES = frozenset(
    {GH_API_LISTED_READ, KUBECTL_CONTEXT_SWITCH, TERRAFORM_WORKSPACE_SWITCH}
)


def mentions_guarded_executable(command: str) -> bool:
    """Report whether a guarded CLI name appears anywhere in the command text.

    Used only when static parsing has already failed, so it deliberately reads the raw
    text rather than the lexed segments: `eval 'gh pr create'` hides the name inside a
    single-quoted span that the lexer collapses into one harmless argument, and a
    function body assembled around it never reaches an executable position at all.

    It cannot see a name built by substitution (`$(printf 'g''h') pr create`). That is
    accepted: this guard bounds the commands this agent writes by mistake, and the cost of
    treating every unparseable command as guarded is that read-only work stops working.
    """
    return bool(GUARDED_MENTION_RE.search(command))


UNBINDABLE_HEADS = {"alias", "eval", "function", "source", "."}
SHELL_WORD_RE = re.compile(r"(?<![\w-])(?:bash|dash|ksh|sh|zsh)(?![\w.-])")


def runs_exactly(command: str, argvs: list[list[str]]) -> bool:
    """True when the command text is one program's words, single spaced, and nothing else.

    The exact-word rules need this. An assignment, an earlier command, a wrapper or a
    redirect can change where the program sends data, and a variable or a quote can give
    it other words: PowerShell reads `'f'-X` as two arguments.
    """
    return [command.strip(" \r\n").split(" ")] == argvs


VARIABLE_WORD_RE = re.compile(r"\$(?:[A-Za-z_]\w*|\{[A-Za-z_]\w*\})")


def is_variable_shell_script(invocation: shell_scan.Invocation) -> bool:
    """True for the nested script of `bash -c "$line"`: one named variable and nothing else.

    The scanner cannot read what the variable holds, so this is the same position as
    `bash script.sh`, a script this guard cannot read either. `command_argvs` lets it
    through only when no guarded CLI is named anywhere in the command text and no
    substitution builds text, so a loop over `uip` commands runs and a loop over
    `gh pr merge` lines does not. A script that mixes text with a variable (`$X pr merge`)
    or a substitution (`"$(printf g)h"`) is not this shape and stays unrecognized.
    """
    return (
        "shell-c" in invocation.via
        and len(invocation.argv) == 1
        and invocation.head_dynamic
        and bool(VARIABLE_WORD_RE.fullmatch(invocation.argv[0]))
    )


# Options of `gh api` and `az rest` that take the next word as their value.
HTTP_VALUE_OPTIONS = frozenset({
    "-f", "-F", "--field", "--raw-field", "-H", "--header", "--headers", "-q", "--jq",
    "--query", "-t", "--template", "-p", "--preview", "--cache", "--hostname",
    "-o", "--output", "--url", "--uri", "-u", "--resource", "--uri-parameters",
    "--accept-media-type", "--api-version", "--area", "--detect", "--org", "--organization",
    "--query-parameters", "--route-parameters", "--subscription",
})
MANY_WORD_EXPANSIONS = ("[@]", "[*]", "$@", "$*", "${@", "${*")


def hides_http_options(invocation: shell_scan.Invocation, word_splits: bool) -> bool:
    """True when an unresolved word of `gh api` or `az rest` could become a flag.

    These commands take their HTTP method from flags, so `"${ARGS[@]}"` or a bare `$m`
    can turn a GET into a DELETE that no static read of the words would see.
    """
    argv = invocation.argv
    name = program_name(argv[0]) if argv else ""
    if (name == "gh" and argv[1:2] == ["api"]) or (name == "az" and argv[1:2] == ["rest"]):
        start = 2
    elif name == "az" and argv[1:3] == ["devops", "invoke"]:
        start = 3
    else:
        return False
    for index in range(start, len(argv)):
        word = argv[index]
        if not invocation.dyn[index]:
            continue
        if any(mark in word for mark in MANY_WORD_EXPANSIONS):
            return True
        # Unquoted, a value or a path suffix is word-split, and a later word can be a flag.
        if word_splits and index < len(invocation.split) and invocation.split[index]:
            return True
        if (
            word.startswith(("$", "`", "{", "-$", "--$"))
            and argv[index - 1] not in HTTP_VALUE_OPTIONS
        ):
            return True
    return False


def judged_commands(result: shell_scan.ScanResult):
    """Yield `(argv, words)` for every program the scanned command would run.

    `argv` is what `classify` judges and `words` is what the command says there, so a
    block can name the part it could not read.

    Parsing is `shell_scan`'s job. What stays here is the policy: an invocation whose
    program cannot be bound, a shell fed from a pipe or here-string, and a construct
    inside a nested script that cannot be bound all yield one `UNRECOGNIZED` marker,
    which `classify` fails closed on.

    A `< script.sh` redirect is deliberately not a shell-fed case: it reads a file named
    on the command line, which this guard cannot read either way, exactly like
    `bash script.sh`.
    """
    unnamed_scripts_allowed = not mentions_guarded_executable(result.visible_text) and not any(
        kind == "substitution" for kind, _ in result.events
    )
    for invocation in result.invocations:
        # `eval` already yields the marker, and a function call's arguments are re-read as a
        # command only for the git guard: here a function that forwards `"$@"` is caught by
        # the dynamic program in its own body, and re-reading every argument as a program
        # blocked `rec source ...` style helper calls for nothing.
        if "eval" in invocation.via or "function-call" in invocation.via:
            continue
        if unnamed_scripts_allowed and is_variable_shell_script(invocation):
            continue
        if (
            invocation.head_dynamic
            or (invocation.glob and invocation.glob[0])
            or invocation.name in UNBINDABLE_HEADS
        ):
            yield [UNRECOGNIZED_SHELL_COMMAND], invocation.argv
            continue
        yield invocation.argv, invocation.argv
        if (
            invocation.is_shell()
            and invocation.script_stdin
            and invocation.stdin in {"pipe", "herestring"}
        ):
            yield [UNRECOGNIZED_SHELL_COMMAND], invocation.argv
    if result.nested_opaque:
        yield [UNRECOGNIZED_SHELL_COMMAND], ["nested-script"]


def command_argvs(result: shell_scan.ScanResult):
    """Yield the argv `classify` judges for every program the scanned command would run."""
    for argv, _ in judged_commands(result):
        yield argv


def excerpt(argv: list[str], words: list[str]) -> str:
    """The start of a command, for a block message, without values that may be secret.

    A guarded CLI shows its subcommands. Any other part shows its first word only, up to a
    space, a quote, or `=`, because in `$pw = hunter2` or `eval "TOKEN=x"` the next word is a value.
    """
    shown = [re.split(r"[\s='\"]", words[0], maxsplit=1)[0][:40]]
    if argv != [UNRECOGNIZED_SHELL_COMMAND]:
        for word in words[1:3]:
            if not re.fullmatch(r"[A-Za-z][\w-]{0,39}", word):
                break
            shown.append(word)
    more = len(words) > len(shown) or shown[0] != words[0]
    return f"`{' '.join(shown)}{' ...' if more else ''}`"


# Programs whose arguments are data to them, so a guarded CLI name among those arguments
# is text, not a command: `which gh`, `grep gh file`, `git log -- az`.
INERT_PROGRAMS = frozenset({
    "echo", "printf", "grep", "egrep", "fgrep", "rg", "ag", "which", "type", "whereis", "man",
    "cat", "head", "tail", "wc", "ls", "git", "jq", "sed", "diff", "cmp", "sort", "uniq", "cut",
    "tr", "tee", "test", "[", "[[", "true", "false", "basename", "dirname", "realpath", "cd",
    "mkdir", "touch", "cp", "mv", "rm", "chmod", "stat", "file", "open", "pbcopy", "less", "more",
    "date", "sleep", "read", "export", "unset", "set", "local", "declare", "alias", "unalias",
    "ack", "zgrep", "mdfind", "vim",
})
# Common words that are also program names. As the head of a command they are inert, but
# they turn up as plain arguments (`docker run --name test img ...`), so they must not end
# the scan of a carrier's arguments.
AMBIGUOUS_ARGUMENT_WORDS = frozenset({
    "test", "[", "[[", "file", "type", "set", "read", "local", "date", "open", "more", "man",
    "stat", "export", "unset", "declare", "alias", "unalias", "sleep", "true", "false", "cd",
})
# Programs that hand their arguments to another host, container, or terminal as a command.
EXEC_WRAPPERS = frozenset({
    "ssh", "docker", "podman", "sudo", "doas", "su", "script", "tmux", "screen", "watch",
    "nsenter",
})
# `npm install -g terraform` names a package, not a command. Only these subcommands are data.
PACKAGE_MANAGERS = frozenset({
    "npm", "pnpm", "yarn", "pip", "pip3", "brew", "apt", "apt-get", "cargo", "uv", "gem",
})
PACKAGE_DATA_SUBCOMMANDS = frozenset({
    "install", "i", "add", "remove", "uninstall", "update", "upgrade", "info", "view",
    "search", "list", "ls", "show", "test", "outdated",
})
# First window size for the loose-token read of inline code; grown below when a
# longer tail stays unrecognized (a mutating flag can sit beyond any fixed window).
INLINE_TOKEN_WINDOW = 32
# Interpreters whose inline code or stdin script cannot be parsed here.
INTERPRETERS_RE = re.compile(r"^(?:python[\d.]*|pypy3?|node|nodejs|deno|bun|perl|ruby|php|lua|osascript|awk|gawk|mawk|pwsh|powershell|tclsh|expect|groovy|jshell)$")
INLINE_CODE_FLAGS = frozenset({"-c", "-e", "-E", "-r", "-p", "--eval", "--command", "-command", "-Command", "--print"})
INTERPRETER_EXEC_RE = re.compile(
    r"subprocess|os\.(?:system|popen|exec\w*|spawn\w*)|popen|child_process|exec(?:Sync|File)\b|\bspawn(?:Sync)?\(|system\s*\(|"
    r"Open3|shell_exec|passthru|do shell script|IO\.popen|Runtime\.getRuntime|ProcessBuilder",
)
SCRIPT_FILE_RE = re.compile(r"\.(?:py|js|mjs|cjs|ts|rb|pl|php|lua|sh)$")


# vim, vi, less, and more run `!command` shell escapes from their arguments
# (`vim -c '!gh pr merge 1'`, `less '!gh pr merge 1'`); man hands its arguments
# to the same pagers. The escape payload is a command, not data, while search
# patterns like `+/gh pr merge` carry no `!` and stay data.
SHELL_ESCAPE_PROGRAMS = frozenset({"vim", "vi", "view", "less", "more", "man"})


def _escape_payloads(argv: list[str]):
    """Token lists for shell-escape payloads inside an editor or pager command.

    The first escape joins the rest of the argv because the lexer may split the
    quoted escape into several words; later escapes are covered by that join,
    so only their own word is scanned (a long argv would otherwise rescan its
    whole tail once per escape).
    """
    words = argv[1:]
    first_escape = next((i for i, w in enumerate(words) if "!" in w), None)
    for index, word in enumerate(words):
        marker = word.find("!")
        if marker < 0:
            continue
        payload = word[marker + 1 :].strip("\"'")
        if index == first_escape:
            payload += " " + " ".join(words[index + 1 :])
        tokens = re.findall(r"[\w./:=@-]+", payload)
        if tokens:
            yield tokens


def _carried_words(argv: list[str]) -> list[str]:
    """The arguments a carrier hands on, up to the first program that only reads them.

    `ssh host grep 'gh pr merge' log` ends at `grep`: what follows is its pattern.
    """
    words = argv[1:]
    for index, word in enumerate(words):
        name = program_name(word)
        if name in INERT_PROGRAMS and name not in AMBIGUOUS_ARGUMENT_WORDS:
            return words[:index]
    return words


def _package_data_call(name: str, argv: list[str]) -> bool:
    if name not in PACKAGE_MANAGERS:
        return False
    subcommand = next((word for word in argv[1:] if not word.startswith("-")), "")
    return subcommand in PACKAGE_DATA_SUBCOMMANDS


def _nested_scripts(words: list[str]):
    for word in words:
        if re.search(r"\s", word) and GUARDED_MENTION_RE.search(word):
            yield word


def _interpreter_code(inv: shell_scan.Invocation, command: str) -> str | None:
    argv = inv.argv
    name = program_name(argv[0])
    if re.match(r"^(?:awk|gawk|mawk)$", name):
        return next((w for w in argv[1:] if not w.startswith("-")), None)
    skip_value = False
    for i, word in enumerate(argv[1:], 1):
        if skip_value:
            skip_value = False
            continue
        if word in PYTHON_VALUE_OPTIONS:
            skip_value = True
            continue
        short = word.startswith("-") and not word.startswith("--") and len(word) > 1
        if word in INLINE_CODE_FLAGS or (short and word[-1] in "ceE"):
            return " ".join(argv[i + 1 :])
        if not word.startswith("-"):
            return None  # a script file: the rest are its arguments, which are data
    if inv.script_stdin or inv.stdin in {"heredoc", "herestring"}:
        body = re.search(r"<<-?\s*[\"']?\w+", command)
        return command[body.start() :] if body else command
    return None


def _interpreter_mutation_windows(tokens: list[str]):
    """Yield mutation-classified tails that start at a guarded CLI token.

    Inline code is read as loose tokens, so a mutation longer than the first
    window would be missed unless the window grows. Growth is bounded: four
    steps per guarded token (32, 96, 288, 864) and a global budget of grown
    windows, because a document that mentions the names every line would make
    growth quadratic like the heredoc scan once was.
    """
    growth_budget = 24
    for i, token in enumerate(tokens):
        if program_name(token) not in GUARDED_EXECUTABLES:
            continue
        size = INLINE_TOKEN_WINDOW
        for _ in range(4):
            window = tokens[i : i + size]
            if classify(window).kind == "mutation":
                yield window
                break
            if i + size >= len(tokens):
                break
            if growth_budget <= 0:
                break
            growth_budget -= 1
            size *= 3


def carrier_argvs(result: shell_scan.ScanResult, command: str):
    """Yield argv tails of guarded CLIs that a non-guarded, non-inert program would run.

    Default-deny instead of a longer wrapper list: a guarded name that starts a
    mutation-shaped tail inside the argv of a program that is not guarded and not known to
    treat its arguments as data is judged as if it ran directly. `ssh host gh pr view 1`
    stays allowed (read), `ssh host gh pr merge 1` is blocked. Quoted arguments are
    re-scanned as scripts. Inline interpreter code and stdin scripts cannot be parsed, so
    they are read only when they contain an exec primitive, and then as loose tokens.
    Arguments after `interpreter script.py` belong to that script and are data.
    """
    for inv in result.invocations:
        argv = inv.argv
        if not argv or inv.function_call or inv.head_dynamic or "eval" in inv.via:
            continue
        name = program_name(argv[0])
        if name in UNBINDABLE_HEADS:
            continue
        if name in SHELL_ESCAPE_PROGRAMS:
            for tokens in _escape_payloads(argv):
                if classify(tokens).kind == "mutation":
                    yield tokens
        if name in GUARDED_EXECUTABLES or name in INERT_PROGRAMS or inv.is_shell():
            continue
        if _package_data_call(name, argv):
            continue
        if INTERPRETERS_RE.match(name):
            code = _interpreter_code(inv, command)
            if code is not None:
                if INTERPRETER_EXEC_RE.search(code):
                    tokens = re.findall(r"[\w./:=@-]+|--?[\w-]+", code)
                    yield from _interpreter_mutation_windows(tokens)
                continue
        words = _carried_words(argv)
        guarded_at = next(
            (i for i, w in enumerate(words) if program_name(w) in GUARDED_EXECUTABLES),
            len(words),
        )
        if INTERPRETERS_RE.match(name) and any(
            SCRIPT_FILE_RE.search(w) for w in words[:guarded_at]
        ):
            continue
        for i, word in enumerate(words):
            if (
                program_name(word) in GUARDED_EXECUTABLES
                and classify(words[i:]).kind == "mutation"
            ):
                yield words[i:]
        if name in EXEC_WRAPPERS:
            for text in _nested_scripts(words):
                yield from command_argvs(shell_scan.scan(text))


def dynamic_args_are_reads(result: shell_scan.ScanResult) -> bool:
    """True when the only dynamic parts are arguments of a `gh` read with a fixed verb.

    `gh pr view $(git branch --show-current)` cannot become a mutation through its
    argument, because the noun and verb are literal and `view` has no write flag. A
    substitution in the executable or verb position, anywhere inside a nested script,
    or around any other guarded CLI keeps failing closed: `gh api` and `kubectl get`
    arguments can carry flags or resource names the static checks exist to read.

    A guarded CLI that runs inside a substitution (`echo "$(gh pr view 5 --json title)"`)
    is judged like one at the top level. The scanner binds its words, `classify` reads
    its verb below, and the substitution only decides where the output goes.
    """
    if result.unparseable or result.top_opaque - {"substitution"}:
        return False
    for invocation in result.invocations:
        argv = invocation.argv
        if not argv or program_name(argv[0]) not in GUARDED_EXECUTABLES:
            continue
        if invocation.env_dynamic:
            return False
        if invocation.dynamic and not (
            program_name(argv[0]) == "gh"
            and len(argv) >= 3
            and not any(invocation.dyn[:3])
            and argv[1].lower() not in {"api", "auth"}
            and classify(argv).kind in {"read", "local"}
        ):
            return False
    return True


def lone_direct_gh_call(command: str, result: shell_scan.ScanResult) -> bool:
    """True when the command text is `gh` and its arguments, single-spaced, and no more.

    Only then does a file the guard reads match the file `gh` will open: another command
    could rewrite it or change directory first, and a wrapper could run `gh` elsewhere.
    The scanner reports no invocation for some of those, such as an assignment or a bare
    `xargs`, and PowerShell splits at quotes and some whitespace that the scanner keeps
    inside a word, so the text itself must be the one invocation's argv joined by spaces.
    """
    if result.unparseable or len(result.invocations) != 1:
        return False
    invocation = result.invocations[0]
    return (
        command.rstrip("\r\n").split(" ") == invocation.argv
        and invocation.name == "gh"
        and not invocation.via
        and not invocation.wrappers
        and not invocation.dynamic
        and not any(invocation.glob)
        and invocation.cwds == ("",)
    )


def report_unrecognized(
    judged: list[tuple[list[str], list[str]]], powershell_problem: str | None
) -> None:
    """Say which part of a command the guard could not clear, and what to change."""
    unread = [
        (argv, words) for argv, words in judged if classify(argv).kind == "unrecognized"
    ]
    # With none, an exact-word rule failed: the whole command has to be that one read.
    argv, words = unread[0] if unread else next(
        pair for pair in judged if classify(pair[0]) in EXACT_WORD_RULES
    )
    part = f": {excerpt(argv, words)}"
    if powershell_problem:
        # PowerShell's parser knows the cause; the first unread part is often an assignment.
        part = ""
        why = f"PowerShell reading: {powershell_problem}."
    elif argv == [UNRECOGNIZED_SHELL_COMMAND]:
        why = (
            "The guard cannot tell which program this part runs. Write the program name out, "
            "without a variable, an assignment, eval, source, alias, or a pipe into a shell."
        )
    elif unread:
        why = (
            "Use an explicit read-only command or prepare an allowlisted payload-bound "
            "mutation action with .claude/scripts/external-write-action.py."
        )
    else:
        why = "This form passes only as the whole command, in plain single-spaced words."
    print(f"BLOCKED: unrecognized external CLI command{part}\n  {why}", file=sys.stderr)


def guard_scan(
    command: str,
    cwd: str | None,
    inexact: bool,
    powershell: bool = False,
    raw: str | None = None,
) -> int:
    """Judge one reading of a command: 0 to allow it, 10 to block it.

    `raw` is the text as PowerShell receives it. Passing it lets PowerShell's own parser
    clear a command that this scan cannot bind.
    """
    result = shell_scan.scan(command)
    GRAPHQL_FILE_BASE.clear()
    if (
        cwd
        and lone_direct_gh_call(command, result)
        and graphql_file_words(result.invocations[0].argv)
    ):
        GRAPHQL_FILE_BASE.append(Path(cwd))
    unbindable_target = bool(command) and (result.unparseable or bool(result.top_opaque))
    # Failing closed here is only justified when a guarded CLI could actually be
    # reached. Blocking every command this parser cannot bind blocks the read-only
    # majority - a `$(...)` inside an `echo`, a backtick quoted in prose - and each
    # one costs a rewrite and a re-run without protecting anything. A command that
    # cannot be lexed at all also hides a `| bash`, so a shell name counts as reach too.
    reaches_guarded = mentions_guarded_executable(result.visible_text) or (
        result.unparseable and bool(SHELL_WORD_RE.search(result.visible_text))
    )
    if unbindable_target and reaches_guarded and not dynamic_args_are_reads(result):
        print(
            "BLOCKED: could not safely parse this command, and it names a guarded CLI "
            f"({', '.join(GUARDED_EXECUTABLES)}) or a shell.\n"
            "  For a read, run each guarded CLI as its own Bash call with literal words: no "
            "$(...), variables, or loops around it. Redirect to a file and process that file "
            "in a second call.\n"
            "  For a write, prepare a payload-bound action with "
            ".claude/scripts/external-write-action.py.",
            file=sys.stderr,
        )
        return 10
    judged = list(judged_commands(result))
    judged += [(argv, argv) for argv in carrier_argvs(result, command)]
    argvs = [argv for argv, _ in judged]
    classes = {classify(argv) for argv in argvs}
    kinds = {found.kind for found in classes}
    if "mutation" in kinds:
        print(
            "BLOCKED: raw external mutation. Prepare, show, authorize, and execute the action with "
            ".claude/scripts/external-write-action.py instead.",
            file=sys.stderr,
        )
        return 10
    if "unrecognized" in kinds or (
        classes & EXACT_WORD_RULES and (inexact or not runs_exactly(command, argvs))
    ):
        problem = None
        # `guard_shell_text` parses a command that names a guarded CLI. Parsing only the
        # others here keeps it to one PowerShell start within the hook's time limit.
        if raw is not None and not mentions_guarded_in_any_shell(raw):
            problem = shell_text.read_only_problem(raw, launch_argv)
            if problem is None:
                return 0
        report_unrecognized(judged, problem)
        return 10
    if any(hides_http_options(found, not powershell) for found in result.invocations):
        print(
            "BLOCKED: a variable or expansion in this `gh api` or `az rest` call can become "
            "a flag such as -X DELETE.\n"
            "  For a read, write the flags out and double-quote every variable; a quoted "
            "variable may be a flag value or follow a literal path prefix.\n"
            "  For a write, prepare a payload-bound action with "
            ".claude/scripts/external-write-action.py.",
            file=sys.stderr,
        )
        return 10
    return 0


def gh_api_declaration_scan(command: str) -> int:
    """Judge every `gh api` the command would run: 0 to allow it, 10 to block it."""
    result = shell_scan.scan(command)
    for argv in list(command_argvs(result)) + list(carrier_argvs(result, command)):
        problem = gh_api_declaration_problem(argv)
        if problem:
            print(f"BLOCKED by gh-api-read-guard: {problem}", file=sys.stderr)
            return 10
    return 0


def mentions_guarded_in_any_shell(text: str) -> bool:
    """Like `mentions_guarded_executable`, through quotes, NULs, and Windows paths.

    A quote or NUL can sit inside a name or end it, so both readings count.
    """
    marks = "[\0'\"`\u2018-\u201e]"
    return any(
        mentions_guarded_executable(variant)
        or mentions_guarded_executable(variant.replace("\\", "/"))
        for variant in (text, re.sub(marks, "", text), re.sub(marks, " ", text))
    )


def guard_shell_text(raw: str, scanned: str, powershell: bool) -> int:
    """Judge the exact command text as the shell that runs it reads it.

    This can only add a block: `scanned`, the text the hook passes on, already passed.
    It drops NUL bytes, and a Windows `jq` ends each of its lines with CRLF.
    """
    if not mentions_guarded_in_any_shell(raw):
        return 0
    reason, reading = shell_text.read(
        raw, powershell, mentions_guarded_in_any_shell, launch_argv
    )
    if reason:
        shell = "PowerShell" if powershell else "the shell"
        print(
            f"BLOCKED: the guard cannot confirm how {shell} reads this command: "
            f"{reason}. Rewrite it with plain quotes, spaces, and line breaks.",
            file=sys.stderr,
        )
        return 10
    # Outer spaces and line ends add no word, and `runs_exactly` ignores them too.
    if reading.strip(" \r\n") == scanned.strip(" \r\n"):
        return 0
    return guard_scan(reading, None, True, powershell)


HOOK_PARSE_ERROR = "could not parse tool input JSON"
HIGH_SURROGATE_RE = re.compile("[\ud800-\udbff]")
LOW_SURROGATE_RE = re.compile("[\udc00-\udfff]")
ANY_SURROGATE_RE = re.compile("[\ud800-\udfff]")
# Printable ASCII with no backslash, then line ends: text that reaches the shell unchanged.
EXACT_COMMAND_RE = re.compile(r"[ -\[\]-~]*[\r\n]*")
# An option value that argparse takes as a number rather than as a flag.
NUMBER_LIKE_RE = re.compile(r"-(\d*\.)?\d+")
MAX_EXACT_CWD = 16_000


class HookCall(NamedTuple):
    command: str
    scanned: str
    cwd: str
    inexact: bool
    powershell: bool


def _has_high_surrogate(value: object) -> bool:
    if isinstance(value, str):
        return bool(HIGH_SURROGATE_RE.search(value))
    if isinstance(value, list):
        return any(_has_high_surrogate(item) for item in value)
    return False


def _reject_high_surrogates(pairs: list[tuple[str, object]]) -> dict[str, object]:
    for key, value in pairs:
        if _has_high_surrogate(key) or _has_high_surrogate(value):
            raise ValueError("unpaired high surrogate")
    return dict(pairs)


def _reject_constant(name: str) -> object:
    raise ValueError(name)


def _hook_object(data: bytes) -> dict[str, object] | None:
    text = data.replace(b"\0", b"").decode("utf-8-sig", errors="replace")
    if not text.strip(" \t\r\n"):
        return None
    try:
        payload = json.loads(
            text,
            object_pairs_hook=_reject_high_surrogates,
            parse_constant=_reject_constant,
        )
    except (ValueError, RecursionError):
        raise ActionError(HOOK_PARSE_ERROR) from None
    if payload is None:
        return None
    if not isinstance(payload, dict):
        raise ActionError(HOOK_PARSE_ERROR)
    return payload


def _hook_cwd(payload: dict[str, object], command: str, windows: bool) -> str | None:
    """The working directory to trust for `command`, or None when the text is inexact."""
    if not EXACT_COMMAND_RE.fullmatch(command):
        return None
    cwd = payload.get("cwd")
    if cwd is None or cwd is False:
        return ""
    if not isinstance(cwd, str):
        return None
    cwd = cwd.replace("\r", "").replace("\0", "").rstrip("\n")
    if len(cwd) >= 2 and cwd[0] == "-" and not NUMBER_LIKE_RE.fullmatch(cwd):
        raise ActionError(HOOK_PARSE_ERROR)
    if len(cwd) > MAX_EXACT_CWD:
        raise ActionError(HOOK_PARSE_ERROR)
    # Git Bash rewrote a rooted path given as an argument; read here it would name the
    # current drive, and `query=@file` could then open a different file than `gh` does.
    rooted = windows and (
        cwd.startswith("/")
        or (cwd.startswith("\\") and not PureWindowsPath(cwd).drive)
    )
    if ANY_SURROGATE_RE.search(cwd) or rooted:
        return ""
    return cwd


def read_hook_payload(data: bytes, windows: bool) -> HookCall | None:
    """Read one PreToolUse payload as the old `jq` steps did; None means allow it."""
    payload = _hook_object(data)
    if payload is None:
        return None
    tool_input = payload.get("tool_input")
    if tool_input is None:
        return None
    if not isinstance(tool_input, dict):
        raise ActionError(HOOK_PARSE_ERROR)
    command = tool_input.get("command")
    if command is None or command is False or command == "":
        return None
    if not isinstance(command, str):
        raise ActionError(HOOK_PARSE_ERROR)
    command = LOW_SURROGATE_RE.sub("�", command)
    scanned = command.replace("\0", "").rstrip("\n")
    if not scanned:
        return None
    tool_name = payload.get("tool_name")
    powershell = (
        isinstance(tool_name, str)
        and tool_name.replace("\r", "").replace("\0", "").rstrip("\n") == "PowerShell"
    )
    if powershell:
        scanned = scanned.replace("\\", "/")
    cwd = _hook_cwd(payload, command, windows)
    return HookCall(command, scanned, cwd or "", cwd is None, powershell)


def cmd_guard(args: argparse.Namespace) -> int:
    # `getattr`: a caller that builds its own namespace passes only the text as run.
    if getattr(args, "hook_payload", False):
        call = read_hook_payload(sys.stdin.buffer.read(), os.name == "nt")
        if call is None:
            return 0
        if getattr(args, "gh_api_declaration", False):
            return gh_api_declaration_scan(call.scanned)
        raw = call.command if call.powershell else None
        verdict = guard_scan(call.scanned, call.cwd, call.inexact, call.powershell, raw)
        if verdict:
            return verdict
        return guard_shell_text(call.command, call.scanned, call.powershell)
    command = args.command
    if command is None:
        command = sys.stdin.buffer.read().decode("utf-8", errors="replace")
    return guard_scan(command, args.cwd, False)
