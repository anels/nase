#!/usr/bin/env python3
"""PreToolUse guard: token-gate Jira mutations (policy layer).

Ported 1:1 from jira-write-guard.sh: same token modes, same gates, same
messages, same fail-closed behaviour. jira-write-guard.sh is now a thin shim
that runs this module, so hook-dispatch.sh, settings.json,
atlassian-generic-write-guard.sh, the docs and the test suites keep calling
the .sh path unchanged.

Each gated Jira tool call must be immediately preceded by a JSON token at
workspace/.jira-write-token, written by the calling skill after showing the
payload to the user and receiving explicit approval. Two token modes:

  - single-shot (legacy): binds the exact tool name + canonical payload sha;
    consumed once (deleted after a single allowed call). TTL 300s.
  - batch: binds an approved issue-key set + an op-count cap + TTL; consumed
    up to max_ops times within the TTL. Use for an approved multi-ticket
    batch (e.g. cancel N incidents) so one approval covers all the
    transitions and comments without re-deriving a sha per call. TTL 900s.

Batch mode trades the exact-payload binding for an issue allowlist plus a
hard op-count + TTL ceiling, so a runaway loop still cannot touch tickets
outside the approved set or exceed the approved op budget.

Reads tool input JSON from stdin, exits 2 to block (stderr reaches Claude).
"""

import contextlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
from datetime import datetime, timezone

HOOK_LABEL = "jira-write-guard"  # messages keep the historical hook name

SINGLE_TOKEN_TTL_SECONDS = 300
BATCH_TOKEN_TTL_SECONDS = 900
BATCH_TOKEN_MAX_OPS = 100

GATED_TOOL_SUFFIXES = (
    "__transitionJiraIssue",
    "__editJiraIssue",
    "__createJiraIssue",
    "__addCommentToJiraIssue",
    "__addOrEditJiraIssueComment",
    "__addWorklogToJiraIssue",
    "__createIssueLink",
    "__addGraphContext",
)

FORMAT_GATED_SUFFIXES = (
    "__editJiraIssue",
    "__addCommentToJiraIssue",
    "__addOrEditJiraIssueComment",
    "__createJiraIssue",
)

# Issue-key fields the bash original's jq filter read, in order.
ISSUE_KEY_FIELDS = (
    "issueIdOrKey",
    "issueKey",
    "key",
    "issue",
    "id",
    "inwardIssue",
    "outwardIssue",
    "inwardIssueKey",
    "outwardIssueKey",
    "fromIssueKey",
    "toIssueKey",
)

HOOK_DIR = os.path.dirname(os.path.abspath(__file__))
LOCK_HELPER = os.path.normpath(
    os.path.join(HOOK_DIR, os.pardir, "scripts", "workspace_lock.py")
)

# Working state the bash original kept in globals: the parsed hook input, the
# tool name, the token/log paths and the timestamp of this run.
S = {
    "INPUT": {},
    "TOOL": "",
    "TOKEN": "",
    "LOG": "",
    "TS": "",
}


def windows_msys_path(path):
    if os.name != "nt" or not os.environ.get("MSYSTEM") or not path.startswith("/"):
        return path
    cygpath = shutil.which("cygpath")
    if not cygpath:
        return path
    proc = subprocess.run(
        [cygpath, "-w", "--", path],
        check=False, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    )
    out = proc.stdout.decode("utf-8", "replace").strip() if proc.returncode == 0 else ""
    return out or path


def jq_number(value):
    """Render a JSON number the way jq prints it (1.0 becomes 1)."""
    if isinstance(value, float) and value.is_integer():
        return str(int(value))
    return str(value)


def jq_raw(value):
    """Render a JSON value the way `jq -r` prints it ("" for null and false)."""
    if value is None or value is False:
        return ""
    if value is True:
        return "true"
    if isinstance(value, (int, float)):
        return jq_number(value)
    return str(value)


def jq_tostring(value):
    """Render a JSON value the way jq's `tostring` does (true, not True)."""
    if value is True:
        return "true"
    if value is False:
        return "false"
    if isinstance(value, (int, float)):
        return jq_number(value)
    return str(value)


def block_without_log(reason):
    """Early failure before TOOL/TOKEN/LOG exist: block without touching them."""
    sys.stderr.write(
        f"BLOCKED by {HOOK_LABEL}: {reason}.\n"
        "\n"
        "Jira mutation tools require a fresh JSON token at\n"
        "workspace/.jira-write-token before execution.\n"
        "\n"
        "Policy source: .claude/docs/external-mutation-policy.md\n"
    )
    sys.exit(2)


def consume_token():
    with contextlib.suppress(OSError):
        os.remove(S["TOKEN"])


def write_audit_log(line):
    try:
        with open(S["LOG"], "a", encoding="utf-8") as stream:
            stream.write(line + "\n")
    except OSError:
        pass  # `|| true`: a failed log write never turns an allowed call blocked


def block_format(reason, consume_flag="0"):
    if consume_flag == "1" and S["TOKEN"] and os.path.isfile(S["TOKEN"]):
        consume_token()
    sys.stderr.write(
        f"BLOCKED by {HOOK_LABEL}: {reason}.\n"
        "\n"
        "Jira body format rules (see .claude/docs/jira-write-pattern.md):\n"
        '  - Plain text: contentFormat "markdown" with a single-shot sha token.\n'
        '  - Rich bodies on the current MCP: contentFormat "html". It is a plain\n'
        "    string, so a single-shot sha token binds it.\n"
        '  - Mentions / rich nodes: contentFormat "adf" — but ADF JSON can drift\n'
        "    the single-shot payload sha, so it is allowed ONLY under\n"
        "    a batch/issue-allowlist token (which binds the issue set + op cap,\n"
        "    not the payload bytes). createJiraIssue cannot use a batch token, so\n"
        "    create with markdown, then addComment/editJiraIssue in ADF.\n"
        "  - Unset contentFormat is rejected — the default path is ambiguous.\n"
    )
    if S["LOG"]:
        write_audit_log(f"{S['TS']} BLOCKED {S['TOOL']} ({reason})")
    sys.exit(2)


def block(reason, consume_flag="1"):
    tool = S["TOOL"]
    now_utc = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    sys.stderr.write(
        f"BLOCKED by {HOOK_LABEL}: {reason}.\n"
        "\n"
        f"This Jira mutation tool ({tool}) requires a fresh JSON token at\n"
        "workspace/.jira-write-token before it can execute. Write it only with\n"
        ".claude/scripts/jira-write-token.py, and only after an AskUserQuestion\n"
        "has shown the payload(s) and the user has approved. Never write the\n"
        "token file by hand or without that approval.\n"
        "\n"
        "Single-shot token (one mutation, exact payload):\n"
        "  {\n"
        f'    "tool_name": "{tool}",\n'
        '    "issue_key": "PROJ-123",\n'
        f'    "created_at": "{now_utc}",\n'
        '    "payload_summary": "short human-readable summary",\n'
        '    "payload_sha256": "sha256 of jq -cS .tool_input"\n'
        "  }\n"
        "\n"
        f"Batch token (approved set, op-count cap, {BATCH_TOKEN_TTL_SECONDS}s TTL):\n"
        "  {\n"
        '    "approved_issues": ["PROJ-1", "PROJ-2"],\n'
        '    "max_ops": 6,\n'
        f'    "created_at": "{now_utc}",\n'
        '    "payload_summary": "cancel approved incidents"\n'
        "  }\n"
        "\n"
        "Policy source: .claude/docs/external-mutation-policy.md\n"
    )
    write_audit_log(f"{S['TS']} BLOCKED {S['TOOL']} ({reason})")
    if consume_flag == "1" and os.path.isfile(S["TOKEN"]):
        consume_token()
    sys.exit(2)


def nase_root():
    """The workspace root: NASE_ROOT, else the git toplevel (like hook-common.sh)."""
    env_root = os.environ.get("NASE_ROOT", "")
    if env_root:
        return windows_msys_path(env_root)
    proc = subprocess.run(
        ["git", "rev-parse", "--show-toplevel"],
        check=False, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    )
    if proc.returncode != 0:
        return None
    top = proc.stdout.decode("utf-8", "replace").strip()
    if not top:
        return None
    return windows_msys_path(top)


def parse_epoch(stamp):
    """Epoch seconds for a YYYY-MM-DDTHH:MM:SSZ stamp, or "" when unparseable."""
    if isinstance(stamp, str):
        # jq and python emit fractional seconds differently; the fraction
        # carries no precision we use, so drop it before parsing.
        stamp = re.sub(r"\.\d+(?=[+-]\d\d:?\d\d|Z|$)", "", stamp)
    try:
        parsed = datetime.strptime(stamp, "%Y-%m-%dT%H:%M:%S%z")
    except (ValueError, TypeError):
        return ""
    return int(parsed.timestamp())


def sha256_hex(text):
    import hashlib

    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def extract_issues(tool_input):
    """Port of the original jq filter: every issue key the payload names."""
    if not isinstance(tool_input, dict):
        return ""
    values = [
        jq_tostring(tool_input[field])
        for field in ISSUE_KEY_FIELDS
        if field in tool_input and tool_input[field] is not None
    ]
    relationship = jq_raw(tool_input.get("relationshipType"))
    if isinstance(relationship, str) and relationship.startswith("jira-work-item-") \
            and tool_input.get("objectIdentifier") is not None:
        values.append(jq_tostring(tool_input["objectIdentifier"]))
    if isinstance(relationship, str) and relationship.endswith("-jira-work-item") \
            and tool_input.get("targetObjectIdentifier") is not None:
        values.append(jq_tostring(tool_input["targetObjectIdentifier"]))
    unique = sorted(set(values))
    return ",".join(unique)


def acquire_workspace_lock(nase_root_path):
    """Acquire the workspace mutation lock; returns the lease nonce."""
    output = subprocess.run(
        [
            "python3", LOCK_HELPER, "acquire",
            "--root", nase_root_path,
            "--timeout-ms", "2000",
            "--owner-pid", str(os.getpid()),
        ],
        check=False, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
    )
    combined = output.stdout.decode("utf-8", "replace")
    if output.returncode != 0:
        if "workspace mutation lock is busy" in combined:
            block_without_log("workspace mutation lock is busy; token was not consumed")
        error = re.sub(r"[\r\n]+", " ", combined).strip()[:160]
        block_without_log(
            "workspace mutation lock is unavailable: "
            f"{error or 'unknown error'}; token was not consumed"
        )
    # stderr is captured for the failure message only. A successful acquire may
    # still warn there (NASE_WEAK_LOCK=1), so the lease is the last JSON line,
    # not the whole output.
    nonce = ""
    for line in reversed(combined.replace("\r", "").splitlines()):
        if line.startswith("{"):
            try:
                nonce = json.loads(line).get("nonce", "")
            except ValueError:
                nonce = ""
            break
    if not nonce:
        owner_path = os.path.join(
            nase_root_path, ".nase-locks", "workspace-mutation.lock", "owner.json"
        )
        try:
            with open(owner_path, encoding="utf-8") as stream:
                nonce = json.load(stream).get("nonce", "")
        except (OSError, ValueError):
            nonce = ""
        if nonce:
            subprocess.run(
                [
                    "python3", LOCK_HELPER, "release",
                    "--root", nase_root_path, "--nonce", nonce,
                ],
                check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
        block_without_log("workspace mutation lock returned an invalid lease")
    return nonce


def release_workspace_lock(nase_root_path, nonce, status):
    """Release the lease; a failed release forces the exit to 2."""
    proc = subprocess.run(
        [
            "python3", LOCK_HELPER, "release",
            "--root", nase_root_path, "--nonce", nonce,
        ],
        check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    if proc.returncode != 0:
        sys.stderr.write(
            f"BLOCKED by {HOOK_LABEL}: could not release workspace mutation lock.\n"
        )
        return 2
    return status


def run_batch_mode(tool, token_content, current_issues):
    """Approved issue set + op-count cap + TTL; consumed up to max_ops."""
    created_at = jq_raw(token_content.get("created_at"))
    payload_summary = jq_raw(token_content.get("payload_summary"))

    max_ops_raw = jq_raw(token_content.get("max_ops"))
    if not re.fullmatch(r"[0-9]+", max_ops_raw):
        block("batch token max_ops must be a positive integer")
    if len(max_ops_raw) > 4 or int(max_ops_raw) > BATCH_TOKEN_MAX_OPS:
        block(f"batch token max_ops exceeds the ceiling of {BATCH_TOKEN_MAX_OPS}")
    if int(max_ops_raw) <= 0:
        block("batch token exhausted (max_ops=0)")
    max_ops = int(max_ops_raw)

    raw_ttl = token_content.get("ttl_seconds")
    if raw_ttl is None or raw_ttl is False:
        ttl_value = BATCH_TOKEN_TTL_SECONDS
    elif isinstance(raw_ttl, (int, float)):
        ttl_value = BATCH_TOKEN_TTL_SECONDS if raw_ttl > BATCH_TOKEN_TTL_SECONDS else raw_ttl
    else:
        ttl_value = raw_ttl
    ttl_text = jq_tostring(ttl_value)
    if not re.fullmatch(r"[0-9]+", ttl_text):
        block("batch token ttl_seconds must be an integer")
    # ttl_seconds may only shorten the window; the ceiling is the documented
    # default. A digit string too long for shell arithmetic is clamped without
    # a numeric test.
    if len(ttl_text) > 9 or int(ttl_text) > BATCH_TOKEN_TTL_SECONDS:
        ttl_text = str(BATCH_TOKEN_TTL_SECONDS)

    # Optional tool allowlist. When present the current tool must match (exact
    # name or suffix, to tolerate MCP namespace-prefix differences).
    if "tools" in token_content:
        tools = token_content.get("tools")
        if not (
            isinstance(tools, list)
            and all(isinstance(item, str) and item for item in tools)
        ):
            block("batch token tools must be an array of non-empty strings")
        if tools and not any(tool == t or tool.endswith(t) for t in tools):
            block(f"batch token does not authorize tool {tool}", "0")

    created_ts = parse_epoch(created_at)
    if not created_ts:
        block(f"batch token created_at is not parseable: {created_at}")
    age = int(time.time()) - created_ts
    if age < 0 or age > int(ttl_text):
        block(f"batch token is stale or from the future: age={age}s ttl={ttl_text}s")

    approved_values = []
    approved_issues = token_content.get("approved_issues")
    if isinstance(approved_issues, list):
        approved_values.extend(approved_issues)
    if token_content.get("issue_key") not in (None, ""):
        approved_values.append(token_content["issue_key"])
    issue_keys = token_content.get("issue_keys")
    if isinstance(issue_keys, list):
        approved_values.extend(issue_keys)
    approved_csv = ",".join(
        sorted({jq_tostring(v) for v in approved_values if v is not None and v != ""})
    )
    if not approved_csv:
        block("batch token missing approved_issues")

    if not current_issues:
        # A Confluence comment has no issue key by design. Refusing it must not
        # spend the user's approved Jira batch.
        no_key_consume = "0" if tool.endswith("__executeWrite") else "1"
        block(
            "batch token cannot authorize a call with no issue key "
            "(use a single-shot token for createJiraIssue)",
            no_key_consume,
        )

    for current_issue in current_issues.split(","):
        if not current_issue:
            continue
        if f",{current_issue}," not in f",{approved_csv},":
            block(
                f"batch token issue mismatch: {current_issue} "
                f"not in approved set [{approved_csv}]",
                "0",
            )

    remaining = max_ops - 1
    if remaining <= 0:
        try:
            os.remove(S["TOKEN"])
        except OSError:
            block("could not consume exhausted batch token")
    else:
        tmp_path = f"{S['TOKEN']}.tmp.{os.urandom(6).hex()}"
        try:
            with open(tmp_path, "w", encoding="utf-8") as stream:
                token_content["max_ops"] = remaining
                stream.write(
                    json.dumps(token_content, ensure_ascii=False,
                               separators=(",", ":"))
                    + "\n"
                )
                stream.flush()
                os.fsync(stream.fileno())
            os.replace(tmp_path, S["TOKEN"])
            if sys.platform != "win32":
                directory_fd = os.open(os.path.dirname(S["TOKEN"]), os.O_RDONLY)
                try:
                    os.fsync(directory_fd)
                finally:
                    os.close(directory_fd)
        except OSError:
            with contextlib.suppress(OSError):
                os.remove(tmp_path)
            block("could not atomically decrement batch token max_ops")

    if not write_audit_log_allowed(
        f"{S['TS']} ALLOWED {S['TOOL']} | batch | issue: {current_issues} "
        f"| remaining: {remaining} | summary: {payload_summary or 'n/a'}"
    ):
        block("could not write Jira mutation audit log")
    sys.exit(0)


def write_audit_log_allowed(line):
    """Audit append that reports failure, unlike the best-effort blocked-path one."""
    try:
        with open(S["LOG"], "a", encoding="utf-8") as stream:
            stream.write(line + "\n")
        return True
    except OSError:
        return False


def run_single_shot_mode(token_content, tool_input, current_issues):
    """Exact tool + payload-sha binding, consumed once."""
    expected_tool = jq_raw(token_content.get("tool_name"))
    created_at = jq_raw(token_content.get("created_at"))
    payload_summary = jq_raw(token_content.get("payload_summary"))
    expected_payload_sha = jq_raw(token_content.get("payload_sha256"))

    expected_values = []
    if token_content.get("issue_key") not in (None, ""):
        expected_values.append(token_content["issue_key"])
    issue_keys = token_content.get("issue_keys")
    if isinstance(issue_keys, list):
        expected_values.extend(issue_keys)
    expected_issues = [
        jq_tostring(v) for v in expected_values if v is not None and v != ""
    ]
    expected_issues = sorted(set(expected_issues))

    if not expected_tool:
        block("token missing tool_name")
    if expected_tool != S["TOOL"]:
        block(f"token tool mismatch: expected {expected_tool}", "0")
    if not created_at:
        block("token missing created_at")
    if not expected_payload_sha:
        block("token missing payload_sha256")
    if (
        not expected_issues
        and not S["TOOL"].endswith("__createJiraIssue")
        and not S["TOOL"].endswith("__executeWrite")
    ):
        block("token missing issue_key")

    canonical_input = tool_input if tool_input is not None else {}
    try:
        canonical = json.dumps(
            canonical_input, sort_keys=True, separators=(",", ":"),
            ensure_ascii=False,
        )
    except (TypeError, ValueError):
        block("could not canonicalize tool_input")
    current_payload_sha = sha256_hex(canonical + "\n")
    if expected_payload_sha != current_payload_sha:
        block(
            f"token payload mismatch: expected {expected_payload_sha}, "
            f"got {current_payload_sha}",
            "0",
        )

    created_ts = parse_epoch(created_at)
    if not created_ts:
        block(f"token created_at is not parseable: {created_at}")
    age = int(time.time()) - created_ts
    if age < 0 or age > SINGLE_TOKEN_TTL_SECONDS:
        block(f"token is stale or from the future: age={age}s")

    approved_issues_csv = ",".join(expected_issues)

    if expected_issues:
        for expected_issue in expected_issues:
            if not expected_issue:
                continue
            if f",{expected_issue}," not in f",{current_issues},":
                block(
                    f"token issue mismatch: expected {expected_issue}, "
                    f"payload has {current_issues or 'none'}",
                    "0",
                )

    # Reverse check (defense in depth): the payload must not name an issue key
    # that the token did not approve, even if its sha happens to match. Batch
    # mode already enforces this; single-shot must too. This also covers
    # createIssueLink and addGraphContext, whose payloads name both endpoints.
    if current_issues and approved_issues_csv:
        for current_issue in current_issues.split(","):
            if not current_issue:
                continue
            if f",{current_issue}," not in f",{approved_issues_csv},":
                block(
                    f"token issue mismatch: payload has unapproved {current_issue}",
                    "0",
                )

    try:
        os.remove(S["TOKEN"])
    except OSError:
        block("could not consume single-shot token")
    if not write_audit_log_allowed(
        f"{S['TS']} ALLOWED {S['TOOL']} | issue: {approved_issues_csv or 'n/a'} "
        f"| summary: {payload_summary or 'n/a'}"
    ):
        block("could not write Jira mutation audit log")
    sys.exit(0)


def run_policy():
    tool_input = S["INPUT"].get("tool_input")
    token_path = S["TOKEN"]

    if not os.path.isfile(token_path):
        block("no jira-write-token present")

    try:
        with open(token_path, encoding="utf-8") as stream:
            token_content = json.load(stream)
    except (OSError, ValueError):
        token_content = None
    if not isinstance(token_content, dict):
        block("invalid token JSON")

    current_issues = extract_issues(tool_input)

    approved_issues = token_content.get("approved_issues")
    is_batch = "1" if (
        isinstance(approved_issues, list) and len(approved_issues) > 0
    ) else "0"

    # Format gate (body tools only). markdown is the plain-text default and
    # works with a single-shot sha token. html is the current MCP's rich-body
    # format and is also a plain string, so it binds to a sha the same way. ADF
    # is required for resolving @mentions and smart cards on the older MCP, but
    # its JSON can re-serialize and drift the single-shot payload sha, so ADF is
    # allowed ONLY under a batch token, which binds an issue set + op cap
    # instead of the payload bytes. An unset format is rejected.
    if S["TOOL"].endswith(FORMAT_GATED_SUFFIXES):
        content_format = jq_raw(
            tool_input.get("contentFormat") if isinstance(tool_input, dict) else None
        )
        if content_format in ("markdown", "html"):
            pass
        elif content_format == "adf":
            if S["TOOL"].endswith("__createJiraIssue"):
                block_format(
                    f'{S["TOOL"]} sent contentFormat "adf"; createJiraIssue must '
                    "use markdown because no issue key exists for a batch token"
                )
            if is_batch != "1":
                block_format(f'{S["TOOL"]} sent contentFormat "adf" under a single-shot token')
        else:
            block_format(f'{S["TOOL"]} sent contentFormat "{content_format or "<unset>"}"')

    if is_batch == "1":
        run_batch_mode(S["TOOL"], token_content, current_issues)
    run_single_shot_mode(token_content, tool_input, current_issues)


def main():
    raw_input_text = sys.stdin.read()
    try:
        S["INPUT"] = json.loads(raw_input_text)
    except ValueError:
        block_without_log("could not parse tool input JSON")
    if not isinstance(S["INPUT"], dict):
        block_without_log("could not parse tool input JSON")

    tool = jq_raw(S["INPUT"].get("tool_name"))
    if not tool:
        tool = ""
    S["TOOL"] = tool

    # addCommentToJiraIssue and addOrEditJiraIssueComment are the same write on
    # two Atlassian MCP tool generations. Both are gated; matching only the
    # older name left comment writes ungated on the current MCP. addGraphContext
    # creates the same issue relations as createIssueLink through the Teamwork
    # Graph, so it is gated too.
    if not S["TOOL"].endswith(GATED_TOOL_SUFFIXES):
        if S["TOOL"].endswith("__executeWrite"):
            # Not registered for this hook in settings.json.
            # atlassian-generic-write-guard.sh pipes a createConfluenceComment
            # call here so it gets the same single-shot token gate. Any other
            # generic-runner operation is that guard's to block, not ours.
            name = ""
            tool_input = S["INPUT"].get("tool_input")
            if isinstance(tool_input, dict):
                name = jq_raw(tool_input.get("name"))
            if name != "createConfluenceComment":
                sys.exit(0)
        else:
            sys.exit(0)

    nase_root_path = nase_root()
    if not nase_root_path:
        block_without_log("cannot resolve the project root")
    S["TOKEN"] = os.path.join(nase_root_path, "workspace", ".jira-write-token")
    S["LOG"] = os.path.join(nase_root_path, "workspace", "logs", ".jira-writes.log")
    try:
        os.makedirs(os.path.dirname(S["LOG"]), exist_ok=True)
    except OSError:
        block_without_log("could not create Jira mutation audit directory")

    S["TS"] = datetime.now(timezone.utc).astimezone().strftime("%Y-%m-%dT%H:%M:%S%z")

    if not shutil.which("python3"):
        block_without_log("python3 is required to serialize Jira token consumption")
    if not os.path.isfile(LOCK_HELPER):
        block_without_log("workspace mutation lock helper is missing")

    # The lock helper checks liveness with the Windows process table. os.getpid()
    # is already the Windows pid there, so the bash winpid workaround is gone.
    nonce = acquire_workspace_lock(nase_root_path)

    status = 0
    try:
        run_policy()
    except SystemExit as exc:
        status = exc.code if isinstance(exc.code, int) and exc.code is not None else 2
    except BaseException:
        status = 2
    sys.exit(release_workspace_lock(nase_root_path, nonce, status))


if __name__ == "__main__":
    main()
