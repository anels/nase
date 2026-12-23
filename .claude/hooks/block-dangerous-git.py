#!/usr/bin/env python3
"""PreToolUse Bash hook - block dangerous git operations (policy layer).

Ported 1:1 from block-dangerous-git.sh: same subcommand policy, same messages,
same fail-closed behaviour. Shell parsing stays in .claude/scripts/shell_scan.py
(shared with the external-CLI guard); this module applies the per-subcommand
policy to each scanned git invocation. block-dangerous-git.sh is now a thin shim
that execs this module, so hook-dispatch.sh, the guard list and the test suites
keep working unchanged.

Reads tool_input JSON from stdin, exits 2 to block (stderr reaches Claude).
"""

import json
import os
import re
import subprocess
import sys
from typing import ClassVar

from hook_paths import windows_msys_path

HOOK_LABEL = "block-dangerous-git.sh"  # messages keep the historical hook name

SCANNER_DIR = os.path.normpath(
    os.path.join(os.path.dirname(os.path.abspath(__file__)), os.pardir, "scripts")
)


def block_without_command(msg):
    sys.stderr.write(
        f"BLOCKED: {msg}\nThe user has prevented this operation. Ask before retrying.\n"
    )
    sys.exit(2)


def block(msg):
    sys.stderr.write(
        f"BLOCKED: {msg}\nCommand: {S.CMD}\nThe user has prevented this operation. Ask before retrying.\n"
    )
    sys.exit(2)


class S:
    """Working state.

    apply_command_string and apply_scanned_invocation save and restore the fields
    the bash original declared `local`, so a nested alias scan sees its own state
    and the outer invocation resumes untouched afterwards.
    """

    CMD = ""  # the command string under review (the outermost one)
    # scanner-output frame (local to apply_command_string in the original)
    SCAN_FIELDS: ClassVar[list] = []
    SCAN_IDX = 0
    SCAN_VAL = ""
    # per-invocation frame (local to apply_scanned_invocation in the original)
    INV_CWDS: ClassVar[list] = []
    INV_ARGS: ClassVar[list] = []
    INV_DYN: ClassVar[list] = []
    INV_ENV: ClassVar[list] = []
    INV_ENV_DYN: ClassVar[list] = []
    NORM_CMD = ""
    NORM_ARGS: ClassVar[list] = []
    NORM_DYN: ClassVar[list] = []
    C_CHAIN = ""
    C_DYNAMIC = 0
    GITDIR_OVERRIDE = ""
    GITDIR_DYNAMIC = 0
    WORKTREE_OVERRIDE = 0
    REMOTE_URL_OVERRIDE = 0
    CANDIDATE_DIRS: ClassVar[list] = []
    # written by collect_push_positionals (globals in the original)
    PUSH_REFSPECS: ClassVar[list] = []
    PUSH_UNVERIFIABLE = ""
    PUSH_REMOTE = ""
    PUSH_REMOTE_DYNAMIC = 0


def run_scanner(command_string):
    try:
        proc = subprocess.run(
            [
                "python3", "-S", "-c",
                "import sys; sys.path.insert(0, sys.argv[1]);"
                " import shell_scan; sys.exit(shell_scan.main(sys.argv[2:]))",
                SCANNER_DIR, "--argv0", "git",
            ],
            input=command_string.encode("utf-8", "surrogateescape"),
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            check=False,
            timeout=30,
        )
    except subprocess.TimeoutExpired:
        block("shell scanner timed out (failing closed)")
    out = proc.stdout.decode("utf-8", "replace")
    return out.split("\0")[:-1]  # drop the trailing NUL, like `read -d ''` does


def scan_next():
    if len(S.SCAN_FIELDS) <= S.SCAN_IDX:
        block("shell scanner output was truncated (failing closed)")
    S.SCAN_VAL = S.SCAN_FIELDS[S.SCAN_IDX]
    S.SCAN_IDX += 1
    return S.SCAN_VAL


# A drive-letter path (`C:/repo`) is absolute on Windows.
def is_absolute_dir(path):
    return path.startswith("/") or bool(re.match(r"[A-Za-z]:[/\\]", path))


def build_candidate_dirs():
    # Resolve the directories a bare `git push` could run in: the hook's own
    # directory, any cd/pushd the scanner saw, and every -C. "?" means the path
    # is not a literal.
    S.CANDIDATE_DIRS = []
    for cwd in S.INV_CWDS:
        if cwd == "?" or S.C_DYNAMIC != 0 or S.C_CHAIN.startswith("~"):
            d = "?"
        elif S.C_CHAIN == "":
            d = cwd
        elif is_absolute_dir(S.C_CHAIN) or cwd == "":
            d = S.C_CHAIN
        else:
            base = cwd[:-1] if cwd.endswith("/") else cwd
            d = base + "/" + S.C_CHAIN
        S.CANDIDATE_DIRS.append(d)


GIT_EXEC_CONFIG_KEYS = {
    "core.sshcommand", "core.ssh", "core.pager", "core.fsmonitor",
    "core.gitproxy", "credential.helper", "gpg.program", "diff.external",
}


def is_exec_config_key(key_lc):
    """Config keys whose value git runs as a program or shell command."""
    return (
        key_lc in GIT_EXEC_CONFIG_KEYS
        or key_lc.endswith(".program")
        or re.fullmatch(r"filter\.[^.\n]+\.(clean|smudge)", key_lc) is not None
        or re.fullmatch(r"(difftool|mergetool)\.[^.\n]+\.(cmd|difftoolcmd)", key_lc) is not None
    )


def scan_git_config_value(config_value):
    if "=" not in config_value:
        return
    key, value = config_value.split("=", 1)
    key_lc = key.lower()
    value_lc = value.lower()

    # A command-scoped remote or URL rewrite is invisible to the push-URL lookup
    # the allowlist does in a subprocess, so the allowlist must not trust it.
    if key_lc.startswith(("remote.", "url.")):
        S.REMOTE_URL_OVERRIDE = 1

    if key_lc == "include.path" or (
        key_lc.startswith("includeif.") and key_lc.endswith(".path")
    ):
        block(f"git config {key} (hidden config include can bypass git safety checks)")
    if key_lc == "core.hookspath":
        block("git config core.hooksPath (changes hook path)")
    if re.match(r"remote\..*\.push$", key_lc):
        block(f"git config {key} (rewrites the refspec a push sends, hiding the target branch)")
    if key_lc in ("commit.gpgsign", "tag.gpgsign") and value_lc in ("false", "no", "off", "0"):
        block(f"git config {key}=false (bypassing signing)")

    if is_exec_config_key(key_lc):
        block(f"git config {key} (the value is run as a program or shell command)")

    # Match any line of the raw key, because a multi-line key can hide the alias.
    if re.match(r"alias\.", key, re.IGNORECASE) or re.search(r"\nalias\.", key, re.IGNORECASE):
        alias_body = value[1:] if value.startswith("!") else "git " + value
        scan_nested_command(alias_body)


def scan_git_config_env_arg(config_env):
    key = config_env.split("=", 1)[0]
    key_lc = key.lower()
    if key_lc.startswith(("remote.", "url.")):
        S.REMOTE_URL_OVERRIDE = 1
    if key_lc == "include.path" or (
        key_lc.startswith("includeif.") and key_lc.endswith(".path")
    ):
        block(f"git --config-env {key} (hidden config include can bypass git safety checks)")
    if re.match(r"alias\.", key_lc):
        block("git --config-env alias.* (hidden alias body can bypass git safety checks)")
    if key_lc == "core.hookspath":
        block("git --config-env core.hooksPath (hidden hook path can bypass hooks)")
    if re.match(r"remote\..*\.push$", key_lc):
        block(f"git --config-env {key} (hidden push refspec can bypass protected-branch checks)")
    if key_lc in ("commit.gpgsign", "tag.gpgsign"):
        block(f"git --config-env {key} (hidden signing config can bypass signing)")

    if is_exec_config_key(key_lc):
        block(f"git --config-env {key} (the value is run as a program or shell command)")


def scan_git_env_assignment(assignment):
    if "=" not in assignment:
        return
    key, value = assignment.split("=", 1)
    key_lc = key.lower()
    if key_lc in ("git_config_global", "git_config_system"):
        block(f"git environment {key} (hidden config file override)")
    if key_lc == "git_config_parameters":
        value_lc = value.lower()
        unsafe = (
            "alias." in value_lc
            or "include.path" in value_lc
            or re.search(r"includeif\..*\.path", value_lc)
            or "core.hookspath" in value_lc
            or "commit.gpgsign" in value_lc
            or "tag.gpgsign" in value_lc
            or re.search(r"remote\..*\.push", value_lc)
            or "core.sshcommand" in value_lc
            or "core.fsmonitor" in value_lc
            or "core.gitproxy" in value_lc
            or "credential.helper" in value_lc
            or "gpg.program" in value_lc
        )
        if unsafe:
            block(f"git environment {key} (hidden unsafe config)")
    if key_lc in ("git_ssh_command", "git_ssh", "git_askpass", "ssh_askpass"):
        block(f"git environment {key} (the value is run as a program)")
    if re.match(r"git_config_key_[0-9]", key_lc):
        scan_git_config_env_arg(value + "=GIT_CONFIG_VALUE")


# Skip git's global options to reach the subcommand. Any unrecognized `-` option
# before the subcommand is skipped as a flag: git has no other global option that
# takes a value, and an unknown one makes git itself exit before it does anything.
def parse_git_global_options():
    args = S.INV_ARGS
    dyn = S.INV_DYN
    n = len(args)
    idx = 1

    while idx < n:
        word = args[idx]
        if word == "-c":
            if idx + 1 < n:
                scan_git_config_value(args[idx + 1])
            idx += 2
        elif word == "--config-env":
            if idx + 1 < n:
                scan_git_config_env_arg(args[idx + 1])
            idx += 2
        elif word == "-C":
            if idx + 1 < n:
                if dyn[idx + 1] != 0:
                    S.C_DYNAMIC = 1
                elif is_absolute_dir(args[idx + 1]) or S.C_CHAIN == "":
                    S.C_CHAIN = args[idx + 1]
                else:
                    base = S.C_CHAIN[:-1] if S.C_CHAIN.endswith("/") else S.C_CHAIN
                    S.C_CHAIN = base + "/" + args[idx + 1]
            idx += 2
        elif word == "--git-dir":
            if idx + 1 < n:
                S.GITDIR_OVERRIDE = args[idx + 1]
                S.GITDIR_DYNAMIC = dyn[idx + 1]
            idx += 2
        elif word == "--work-tree":
            S.WORKTREE_OVERRIDE = 1
            idx += 2
        elif word in ("--namespace", "--exec-path", "--super-prefix", "--attr-source"):
            idx += 2
        elif word.startswith("-c") and len(word) > 2:
            scan_git_config_value(word[2:])
            idx += 1
        elif word.startswith("--config-env="):
            scan_git_config_env_arg(word[len("--config-env="):])
            idx += 1
        elif word.startswith("--git-dir="):
            S.GITDIR_OVERRIDE = word[len("--git-dir="):]
            S.GITDIR_DYNAMIC = dyn[idx]
            idx += 1
        elif word.startswith("--work-tree="):
            S.WORKTREE_OVERRIDE = 1
            idx += 1
        elif word.startswith("-"):
            idx += 1
        else:
            break

    S.NORM_CMD = "git"
    S.NORM_ARGS = []
    S.NORM_DYN = []
    while idx < n:
        S.NORM_ARGS.append(args[idx])
        S.NORM_DYN.append(dyn[idx])
        S.NORM_CMD += " " + args[idx]
        idx += 1


def apply_scanned_invocation():
    keys = (
        "INV_CWDS", "INV_ARGS", "INV_DYN", "INV_ENV", "INV_ENV_DYN",
        "NORM_CMD", "NORM_ARGS", "NORM_DYN", "C_CHAIN", "C_DYNAMIC",
        "GITDIR_OVERRIDE", "GITDIR_DYNAMIC", "WORKTREE_OVERRIDE", "REMOTE_URL_OVERRIDE",
        "CANDIDATE_DIRS",
    )
    saved = {k: getattr(S, k) for k in keys}
    try:
        S.INV_CWDS = []
        S.INV_ARGS = []
        S.INV_DYN = []
        S.INV_ENV = []
        S.INV_ENV_DYN = []
        S.NORM_CMD = ""
        S.NORM_ARGS = []
        S.NORM_DYN = []
        S.C_CHAIN = ""
        S.C_DYNAMIC = 0
        S.GITDIR_OVERRIDE = ""
        S.GITDIR_DYNAMIC = 0
        S.WORKTREE_OVERRIDE = 0
        S.REMOTE_URL_OVERRIDE = 0
        S.CANDIDATE_DIRS = []

        scan_next()  # via
        scan_next()  # stdin
        scan_next()  # head dynamic
        count = int(scan_next())
        for _ in range(count):
            S.INV_CWDS.append(scan_next())
        count = int(scan_next())
        for _ in range(count):
            S.INV_ENV_DYN.append(int(scan_next()))
            S.INV_ENV.append(scan_next())
        count = int(scan_next())
        for _ in range(count):
            S.INV_DYN.append(int(scan_next()))
            S.INV_ARGS.append(scan_next())

        for i, kv in enumerate(S.INV_ENV):
            scan_git_env_assignment(kv)
            key = kv.split("=", 1)[0]
            if key == "GIT_DIR":
                S.GITDIR_OVERRIDE = kv.split("=", 1)[1]
                S.GITDIR_DYNAMIC = S.INV_ENV_DYN[i]
            elif key == "GIT_WORK_TREE":
                S.WORKTREE_OVERRIDE = 1
        parse_git_global_options()
        build_candidate_dirs()
        apply_policy()
    finally:
        for k, v in saved.items():
            setattr(S, k, v)


def check(pattern, msg):
    if re.search(pattern, S.NORM_CMD):
        block(msg)


def option_takes_value(arg):
    return arg in (
        "-m", "--message", "-F", "--file", "-C", "-c",
        "--reuse-message", "--reedit-message", "--author", "--date",
        "--pathspec-from-file",
    )


# git accepts any unambiguous prefix of a long option, so `--no-ver` is
# `--no-verify`. An abbreviation that is ambiguous in git is an error there, so
# matching every prefix of a guarded flag can only block more, never let a real
# flag through.
def long_flag_matches(arg, flag):
    if not arg.startswith("--"):
        return False
    name = arg.split("=", 1)[0]
    if len(name) < 3:
        return False
    return flag.startswith(name)


def has_flag(flag):
    skip_next = False
    for i in range(1, len(S.NORM_ARGS)):
        arg = S.NORM_ARGS[i]
        if skip_next:
            skip_next = False
            continue
        if arg == "--":
            return False
        if option_takes_value(arg):
            skip_next = True
            continue
        if long_flag_matches(arg, flag):
            return True
    return False


# Exact short-flag lookup that reads a cluster the way git does: scanning stops
# at an option that takes a value, because the rest of the cluster (or the next
# word) is that value. `-nm msg` has -n, `-mn` is the message "n", `-m -n` is
# the message "-n".
def has_short_cluster_flag(flag, value_chars, optional_chars):
    skip_next = False
    for i in range(1, len(S.NORM_ARGS)):
        arg = S.NORM_ARGS[i]
        if skip_next:
            skip_next = False
            continue
        if arg == "--":
            return False
        if arg.startswith("--"):
            if option_takes_value(arg):
                skip_next = True
            continue
        if not (arg.startswith("-") and len(arg) > 1):
            continue
        cluster = arg[1:]
        for j in range(len(cluster)):
            ch = cluster[j]
            if ch == flag:
                return True
            if ch in value_chars:
                if not (j + 1 < len(cluster)):
                    skip_next = True
                break
            if ch in optional_chars:
                break
    return False


# `git clean -n` and `--dry-run` list what would go and delete nothing, even
# with -f. `-e` takes a pattern, so `-e -n` is not a dry run. A later
# `--no-dry-run` cancels it.
def git_clean_is_dry_run():
    if has_flag("--no-dry-run"):
        return False
    if has_flag("--dry-run"):
        return True
    return has_short_cluster_flag("n", "e", "")


def has_short_flag(flag):
    skip_next = False
    for i in range(1, len(S.NORM_ARGS)):
        arg = S.NORM_ARGS[i]
        if skip_next:
            skip_next = False
            continue
        if arg == "--":
            return False
        if option_takes_value(arg):
            skip_next = True
            continue
        if re.match(r"-[^-]", arg) and flag in arg:
            return True
    return False


# A pathspec that covers the whole work tree: `.`, `./`, `..`, `*`, `:/`, `:(top)`.
WHOLE_TREE_RE = re.compile(r"^(\.{1,2}(/+\.{1,2})*/?|\*|:/\*?|:\(top\)\*?)$")


def has_whole_tree_pathspec():
    return any(WHOLE_TREE_RE.match(arg) for arg in S.NORM_ARGS[1:])


# A fresh Bash tool call has no positional parameters, so `git "$@"` only matters
# inside a function, and the scanner re-emits a function call with its real
# arguments. That makes a bare positional subcommand safe when the command
# defines a function and never rewrites the positionals with `set`. Anything
# else stays unverifiable.
def positional_forward_is_resolved(subcmd):
    if not re.match(r"^[$](@|\*|[0-9]|\{[0-9@*]+\})$", subcmd):
        return False
    if not re.search(
        r"(^|[^A-Za-z0-9_])(function\s+[A-Za-z0-9_]+|[A-Za-z0-9_]+\s*\(\))", S.CMD
    ):
        return False
    return not re.search(r"(^|[;&|(\{\s])set\s", S.CMD)


# A flag assembled from a variable (`-$F`, `--$F`) cannot be read, so block it.
# On reset and clean a bare variable word is blocked too, because it can carry
# `--hard` or `-f`.
def guard_dynamic_flag_words(subcmd):
    for idx in range(1, len(S.NORM_ARGS)):
        if S.NORM_DYN[idx] == 0:
            continue
        arg = S.NORM_ARGS[idx]
        if re.match(r"^-+[$`]", arg):
            block(
                f"git {subcmd} flag '{arg}' uses a variable or substitution this guard cannot"
                " verify (use a literal flag)"
            )
        if subcmd in ("reset", "clean") and re.match(r"^[$`]", arg):
            block(
                f"git {subcmd} argument '{arg}' uses a variable or substitution that could carry"
                " a destructive flag (use literals)"
            )


def git_config_is_read_only():
    # git's own read actions. `--list` and its short form print; every `--get`
    # variant queries. Anything else on a --global or --system invocation is
    # treated as a write. Only options before the key count. A later word is a
    # value, so `core.pager -l` or `core.pager --list` is still a write.
    idx = 1
    n = len(S.NORM_ARGS)
    while idx < n:
        arg = S.NORM_ARGS[idx]
        if arg == "-l":
            return True
        for flag in ("--get", "--get-all", "--get-regexp", "--get-urlmatch",
                     "--get-color", "--get-colorbool", "--list"):
            if long_flag_matches(arg, flag):
                return True
        if arg == "--":
            break
        if arg in ("--file", "--blob", "--type", "-f", "-t"):
            idx += 2
            continue
        if arg.startswith("-"):
            idx += 1
            continue
        break
    return False


def scan_git_config_args():
    idx = 1
    n = len(S.NORM_ARGS)

    while idx < n:
        arg = S.NORM_ARGS[idx]
        if arg == "--":
            idx += 1
            break
        if arg in ("--file", "--blob", "--type", "--get-color", "--get-colorbool", "-f", "-t"):
            idx += 2
            continue
        if arg.startswith(("--file=", "--blob=", "--type=", "--get-color=", "--get-colorbool=")):
            idx += 1
            continue
        if arg.startswith("-"):
            idx += 1
            continue
        break

    if idx >= n:
        return
    key = S.NORM_ARGS[idx]
    if "=" in key:
        scan_git_config_value(key)
        return
    if idx + 1 >= n:
        return
    value = S.NORM_ARGS[idx + 1]
    scan_git_config_value(key + "=" + value)


# Name the branch HEAD points at in directory `directory` ("" means the hook's
# own directory), honoring --git-dir/GIT_DIR when one was given as a literal.
# Returns "" when it cannot tell, which the caller reads as "not a repository,
# nothing to protect".
def current_git_branch(directory):
    base = ["git"]
    if directory:
        base += ["-C", windows_msys_path(directory)]

    if S.GITDIR_OVERRIDE:
        base += ["--git-dir=" + windows_msys_path(S.GITDIR_OVERRIDE)]
        proc = subprocess.run(
                [*base, "symbolic-ref", "--quiet", "--short", "HEAD"],
            check=False, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        )
        if proc.returncode != 0:
            return ""
        return proc.stdout.decode("utf-8", "replace").rstrip("\n")

    proc = subprocess.run(
        [*base, "branch", "--show-current"],
        check=False, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    )
    branch = proc.stdout.decode("utf-8", "replace").rstrip("\n") if proc.returncode == 0 else ""
    if not branch:
        proc = subprocess.run(
                [*base, "symbolic-ref", "--quiet", "--short", "HEAD"],
            check=False, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        )
        if proc.returncode == 0:
            branch = proc.stdout.decode("utf-8", "replace").rstrip("\n")
    return branch


def is_protected_branch_name(name):
    return name in ("main", "master", "develop") or name.startswith("release/")


def protected_branch_push_msg(branch):
    if branch.startswith("release/"):
        return "default push from release/* branch (use cherry-pick PR flow instead)"
    return "default push from protected branch (main/master/develop) per CLAUDE.md"


def push_option_takes_value(arg):
    return arg in ("--receive-pack", "--exec", "--repo", "--push-option", "-o")


# A refspec word the guard cannot read literally could name a protected branch
# once the shell has expanded it: `$BR`, `{main,}`, `refs/heads/*:refs/heads/*`,
# `$'ma\x69n'` kept as text. Any such word fails closed.
def push_word_is_unverifiable(word):
    return any(c in word for c in "*?[{}$\\`")


def collect_push_positionals():
    idx = 1
    saw_remote = 0
    remote_dynamic = 0
    after_dashes = 0
    S.PUSH_REFSPECS = []
    S.PUSH_UNVERIFIABLE = ""
    S.PUSH_REMOTE = ""
    S.PUSH_REMOTE_DYNAMIC = 0

    n = len(S.NORM_ARGS)
    while idx < n:
        arg = S.NORM_ARGS[idx]
        if after_dashes == 0:
            if arg == "--":
                after_dashes = 1
                idx += 1
                continue
            if arg.startswith(("--receive-pack=", "--exec=", "--repo=", "--push-option=", "-o=")):
                idx += 1
                continue
            if arg.startswith("-"):
                if push_option_takes_value(arg):
                    idx += 2
                else:
                    idx += 1
                continue
        if saw_remote == 0:
            saw_remote = 1
            remote_dynamic = S.NORM_DYN[idx]
            S.PUSH_REMOTE = arg
            S.PUSH_REMOTE_DYNAMIC = remote_dynamic
        else:
            S.PUSH_REFSPECS.append(arg)
            if S.NORM_DYN[idx] != 0 or push_word_is_unverifiable(arg):
                S.PUSH_UNVERIFIABLE = arg
        idx += 1
    # `git push $ARGS` with nothing after the remote slot could be hiding the refspec.
    if remote_dynamic != 0 and not S.PUSH_REFSPECS:
        S.PUSH_UNVERIFIABLE = "<remote>"


def block_implicit_protected_push():
    need_branch = 0

    if not S.PUSH_REFSPECS:
        need_branch = 1
    else:
        for refspec in S.PUSH_REFSPECS:
            normalized = refspec[1:] if refspec.startswith("+") else refspec
            if normalized in ("HEAD", "@"):
                need_branch = 1
    if need_branch != 1:
        return

    # The branch a bare push publishes is HEAD of whichever repository git runs
    # in. A directory this guard cannot read literally, or a GIT_DIR/--work-tree
    # it cannot read, may be a protected branch, so it fails closed instead of
    # reading the hook's own repo.
    if (
        S.WORKTREE_OVERRIDE != 0
        or S.GITDIR_DYNAMIC != 0
        or S.GITDIR_OVERRIDE.startswith("~")
    ):
        block(
            "push with no explicit branch, but GIT_DIR/--git-dir/--work-tree is not a"
            " literal path this guard can read (name the branch: git push origin <branch>)"
        )
    for d in S.CANDIDATE_DIRS:
        if d == "?":
            block(
                "push with no explicit branch from a directory this guard cannot resolve"
                " (cd/pushd/-C with a variable or ~; use git -C <literal path> push origin"
                " <branch>)"
            )
        branch = current_git_branch(d)
        if not branch:
            continue
        if is_protected_branch_name(branch):
            block(protected_branch_push_msg(branch))


GITHUB_REMOTE = re.compile(
    r"^(?:https://(?:[^@/\s]+@)?github\.com/|ssh://git@github\.com/|git@github\.com:)"
    r"([^/\s]+/[^/\s]+?)(?:\.git)?/?$",
    re.IGNORECASE,
)


def direct_push_allowlist():
    """GitHub repos (owner/name) the user lets take a plain push to main/master/develop."""
    raw = os.environ.get("NASE_DIRECT_PUSH_REPOS", "")
    return {slug.lower() for slug in re.split(r"[\s,]+", raw) if slug}


def github_slug(url):
    match = GITHUB_REMOTE.match(url.strip())
    return match.group(1).lower() if match else ""


def remote_push_slugs(directory, remote):
    """The GitHub repo of each push URL of `remote` in `directory`; "" marks a non-GitHub URL."""
    base = ["git"]
    if directory:
        base += ["-C", windows_msys_path(directory)]
    proc = subprocess.run(
        [*base, "remote", "get-url", "--push", "--all", remote],
        check=False, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    )
    urls = proc.stdout.decode("utf-8", "replace").split() if proc.returncode == 0 else []
    return {github_slug(url) for url in urls}


def push_target_is_allowlisted():
    """True only when the literal remote resolves, in every directory the push may run in,
    to a repo in NASE_DIRECT_PUSH_REPOS and no refspec forces. Anything unreadable is not."""
    allowlist = direct_push_allowlist()
    remote = S.PUSH_REMOTE
    if not allowlist or not remote or S.PUSH_REMOTE_DYNAMIC != 0 or push_word_is_unverifiable(remote):
        return False
    if S.GITDIR_OVERRIDE or S.GITDIR_DYNAMIC != 0 or S.WORKTREE_OVERRIDE != 0 or has_flag("--repo"):
        return False
    if S.REMOTE_URL_OVERRIDE != 0:
        return False
    if any(refspec.startswith("+") or ":+" in refspec for refspec in S.PUSH_REFSPECS):
        return False
    if "/" in remote or ":" in remote:
        return github_slug(remote) in allowlist
    if not S.CANDIDATE_DIRS:
        return False
    for d in S.CANDIDATE_DIRS:
        slugs = remote_push_slugs(d, remote) if d != "?" else set()
        if not slugs or not slugs <= allowlist:
            return False
    return True


PROTECTED_MSG = "push to protected branch (main/master/develop) per CLAUDE.md"
RELEASE_MSG = "push to release/* branch (use cherry-pick PR flow instead)"


def apply_policy():  # noqa: C901 - one branch per git subcommand policy rule
    subcmd = S.NORM_ARGS[0] if S.NORM_ARGS else ""

    dyn0 = S.NORM_DYN[0] if S.NORM_DYN else 0
    if (dyn0 != 0 or "$" in subcmd or "`" in subcmd) and not positional_forward_is_resolved(subcmd):
        block(
            f"git subcommand '{subcmd}' uses a variable or substitution this guard cannot"
            " verify (use a literal subcommand)"
        )
    if subcmd in ("reset", "clean", "branch", "checkout", "switch", "restore", "tag",
                  "reflog", "stash", "update-ref", "commit", "push", "merge",
                  "rebase", "cherry-pick", "config"):
        guard_dynamic_flag_words(subcmd)

    if subcmd == "reset":
        if has_flag("--hard"):
            block("git reset --hard (loses uncommitted work)")
    elif subcmd == "clean":
        if (has_short_flag("f") or has_flag("--force")) and not git_clean_is_dry_run():
            block("git clean -f (deletes untracked files)")
    elif subcmd == "branch":
        if has_short_flag("D") or (
            (has_short_flag("d") or has_flag("--delete"))
            and (has_short_flag("f") or has_flag("--force"))
        ):
            block("git branch -D/--delete --force (force-deletes branch)")
    elif subcmd == "switch":
        if has_short_flag("f") or has_flag("--force") or has_flag("--discard-changes"):
            block("git switch -f/--discard-changes (discards local changes)")
    elif subcmd == "stash":
        if len(S.NORM_ARGS) > 1 and S.NORM_ARGS[1] == "clear":
            block("git stash clear (drops every stash)")
        if len(S.NORM_ARGS) > 1 and S.NORM_ARGS[1] == "drop":
            block("git stash drop (loses a saved stash)")
    elif subcmd == "worktree":
        # Plain `worktree remove` refuses a dirty worktree, so only --force
        # discards uncommitted changes and needs the block.
        if (len(S.NORM_ARGS) > 1 and S.NORM_ARGS[1] == "remove"
                and (has_flag("--force") or has_short_flag("f"))):
            block("git worktree remove --force (discards the worktree's uncommitted changes)")
    elif subcmd == "notes":
        if len(S.NORM_ARGS) > 1 and S.NORM_ARGS[1] == "remove":
            block("git notes remove (deletes a note with no recovery)")
    elif subcmd == "replace":
        if has_flag("--delete") or has_short_flag("d"):
            block("git replace -d (deletes a replace ref)")
    elif subcmd == "update-ref":
        # --stdin carries its own delete commands, which this guard cannot read.
        if has_flag("--stdin"):
            block("git update-ref --stdin (can delete branch, tag or stash refs this guard cannot read)")
        # Only a branch, tag, remote, stash or backup ref: tooling keeps its own
        # refs (refs/nase/...) and deletes them with update-ref -d. Only operands
        # are matched, so a -m message that mentions heads/ is not a ref.
        if has_short_flag("d") or has_flag("--delete"):
            ref_skip = 0
            ref_args_done = 0
            for ref_arg in S.NORM_ARGS[1:]:
                if ref_skip:
                    ref_skip = 0
                    continue
                if not ref_args_done:
                    if ref_arg == "--":
                        ref_args_done = 1
                        continue
                    if option_takes_value(ref_arg):
                        ref_skip = 1
                        continue
                    if ref_arg.startswith("-"):
                        continue
                if re.match(r"^(refs/)?(heads|tags|remotes)/", ref_arg) or re.match(r"^refs/(stash|original/)", ref_arg):
                    block("git update-ref -d on a branch, tag, remote, stash or backup ref (bypasses branch -D, tag -d and stash clear)")
    elif subcmd in ("checkout", "restore"):
        if subcmd == "checkout" and (has_short_flag("f") or has_flag("--force")):
            block("git checkout -f/--force (discards local changes)")
        if has_whole_tree_pathspec():
            # `git restore --staged` rewrites index entries from HEAD and leaves
            # every file alone, so a whole-tree pathspec cannot discard work
            # there. Adding --worktree, or using it on its own, does touch files
            # and still blocks. `git checkout` has no index-only mode, so it is
            # never exempt.
            if subcmd == "restore" and has_flag("--staged") and not has_flag("--worktree"):
                pass
            else:
                block("git checkout/restore . or :/ (discards working tree)")
    elif subcmd == "config":
        # An explicit read-only action is distinguishable from a write, so
        # reading user or system config is allowed. A bare `git config
        # --global some.key` is a read too, but telling that from `git config
        # --global some.key value` needs argument counting rather than a
        # flag, and this guard stays on the conservative end of anything it
        # cannot distinguish.
        if (has_flag("--global") or has_flag("--system")) and not git_config_is_read_only():
            block("git config --global/--system (modifies user/system config)")
        scan_git_config_args()
    elif subcmd in ("commit", "push", "merge", "rebase", "cherry-pick") and has_flag("--no-verify"):
        block("skipping hooks (--no-verify)")

    # -n is the short form of --no-verify for commit. On push, merge, rebase,
    # cherry-pick and clean it means something else (dry run, no stat, no
    # commit).
    if subcmd == "commit" and has_short_cluster_flag("n", "mFCct", "Su"):
        block("skipping hooks (commit -n is --no-verify)")

    if subcmd in ("commit", "push") and has_flag("--no-gpg-sign"):
        block("bypassing GPG signing")

    # Force-overwrite / delete - rewrites a published ref, breaks downstream
    # consumers.
    if subcmd == "tag" and (
        has_short_flag("f") or has_short_flag("d") or has_flag("--force") or has_flag("--delete")
    ):
        block("git tag -f/-d (overwrites or deletes a tag)")

    # Destroys the recovery safety net that protects unreferenced commits.
    if subcmd == "reflog" and len(S.NORM_ARGS) > 1 and S.NORM_ARGS[1] == "expire":
        block("git reflog expire (removes recovery safety net)")

    # Push to protected branches (any form: explicit ref, HEAD:ref, release/*).
    if subcmd == "push":
        collect_push_positionals()
        if S.PUSH_UNVERIFIABLE:
            block(
                f"git push target '{S.PUSH_UNVERIFIABLE}' uses a variable, glob, or brace expansion this"
                " guard cannot verify (use a literal branch name)"
            )
        block_implicit_protected_push()
        # A bare `--` between the remote and the refspec only ends option parsing,
        # so the regexes below read the command without it.
        while " -- " in S.NORM_CMD:
            S.NORM_CMD = S.NORM_CMD.replace(" -- ", " ")
        if S.NORM_CMD.endswith(" --"):
            S.NORM_CMD = S.NORM_CMD[:-3]
        remote_ref = r"[^\s-][^\s]*"
        protected_ref = r"((refs/)?heads/)?(main|master|develop)"
        release_ref = r"((refs/)?heads/)?release/"
        # NASE_DIRECT_PUSH_REPOS lifts only these three checks; force, deletion,
        # release/*, mirror, --all and implicit pushes stay blocked below.
        if not push_target_is_allowlisted():
            check(remote_ref + r"\s+\+?" + protected_ref + r"([\s:]|$)", PROTECTED_MSG)
            check(remote_ref + r"\s+[^\s]+:\+?" + protected_ref + r"([\s]|$)", PROTECTED_MSG)
            check(r"HEAD:\+?" + protected_ref + r"([\s]|$)", "push HEAD to protected branch")
        check(remote_ref + r"\s+\+?" + release_ref, RELEASE_MSG)
        check(remote_ref + r"\s+[^\s]+:\+?" + release_ref, RELEASE_MSG)
        check(r"HEAD:\+?" + release_ref,
              "push HEAD to release/* branch (use cherry-pick PR flow instead)")
        if re.search(r"(--force([\s]|=|$)|--force-with-lease|\s-f([\s]|$))", S.NORM_CMD):
            check(remote_ref + r"\s+" + protected_ref, "force push to main/master/develop")
        # Remote branch deletion via `git push <remote> :<branch>` or `--delete <branch>`.
        check(remote_ref + r"\s+:[A-Za-z0-9._/-]+([\s]|$)",
              "remote branch deletion (push remote :branch)")
        if has_flag("--delete") or has_short_flag("d"):
            block("remote branch deletion (push --delete/-d)")
        if has_flag("--mirror"):
            block("git push --mirror (rewrites/deletes remote refs)")
        if has_flag("--prune"):
            block("git push --prune (deletes remote refs missing locally)")
        if has_flag("--all"):
            block("git push --all (may push protected branches)")


def apply_command_string(command_string):
    fields = run_scanner(command_string)
    saved = (S.SCAN_FIELDS, S.SCAN_IDX, S.SCAN_VAL)
    S.SCAN_FIELDS = fields
    S.SCAN_IDX = 0
    try:
        if len(S.SCAN_FIELDS) < 2 or S.SCAN_FIELDS[-1] != "END":
            block("shell scanner failed (failing closed)")
        kind = scan_next()
        while len(S.SCAN_FIELDS) - 1 > S.SCAN_IDX:
            scan_next()
            if S.SCAN_VAL != "INV":
                block("shell scanner output was malformed (failing closed)")
            apply_scanned_invocation()
        # A shell runs the commands before a syntax error, so the invocations
        # above still count. What cannot be judged is the rest: with git named
        # anywhere, refuse.
        if kind == "unparseable=1" and re.search("git", command_string, re.IGNORECASE):
            block("could not safely parse this command and it names git (rewrite it with plain quoting)")
    finally:
        S.SCAN_FIELDS, S.SCAN_IDX, S.SCAN_VAL = saved


def scan_nested_command(nested):
    if nested:
        apply_command_string(nested)


def main():
    raw = sys.stdin.read()
    try:
        data = json.loads(raw)
    except Exception:
        block_without_command(f"{HOOK_LABEL} could not parse Bash tool input JSON")
    if not isinstance(data, dict):
        block_without_command(f"{HOOK_LABEL} could not parse Bash tool input JSON")
    tool_input = data.get("tool_input")
    if not isinstance(tool_input, dict):
        block_without_command(f"{HOOK_LABEL} could not parse Bash tool input JSON")
    tool_name = data.get("tool_name")
    if tool_name is None or tool_name is False:
        tool_name = ""
    elif not isinstance(tool_name, str):
        tool_name = str(tool_name)
    command = tool_input.get("command")
    if command is None or command is False or command == "":
        sys.exit(0)
    if not isinstance(command, str):
        command = str(command)
    S.CMD = command

    # PowerShell reads a backslash as a literal path separator, where the POSIX
    # scanner would read an escape and drop it, so the command is scanned with
    # forward slashes instead.
    scan_cmd = command.replace("\\", "/") if tool_name == "PowerShell" else command

    # Fast path. A command with no "git" in it and no character that could
    # assemble the word (a quote, backslash, `$`, backtick, brace, or glob
    # character) cannot run git, so it needs no scan. Case is folded because a
    # case-insensitive filesystem runs `GIT` as git.
    if not re.search("git", scan_cmd, re.IGNORECASE) and not any(
        c in scan_cmd for c in "$`\\'\"{}*?["
    ):
        sys.exit(0)

    apply_command_string(scan_cmd)
    sys.exit(0)


if __name__ == "__main__":
    try:
        main()
    except SystemExit:
        raise
    except Exception:
        # The bash original installed a fail-closed EXIT trap: an unexpected
        # error must never look like an allow. Exit 2 here for the same reason.
        sys.exit(2)
