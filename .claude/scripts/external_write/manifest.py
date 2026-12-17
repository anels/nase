from __future__ import annotations

import json
import posixpath
import re
from pathlib import Path
from typing import Any
from urllib.parse import unquote, urlsplit

from nase_fs import sha256_bytes, sha256_file
from nase_json import canonical_bytes

from .account import configured_github_account, github_target_host, github_target_owner
from .base import ActionError, sha256
from .classification import (
    GH_API_FIELD_FLAGS,
    GH_API_VALUE_LONG_FLAGS,
    GH_API_VALUE_SHORT_FLAGS,
    GRAPHQL_FILE_MAX_BYTES,
    classify,
    expand_gh_api_args,
    kubectl_command,
    option_values,
    program_name,
)
from .payload import external_action_dir, literal_at_file_fields, payload_files

MANIFEST_VERSION = 1
REVIEW_POST_REQUIRED = "use the evidence-bound review POST"


def action_payload(
    root: Path,
    system: str,
    summary: str,
    argv: list[str],
    github_owner: str | None = None,
    review_evidence: Path | None = None,
) -> dict[str, Any]:
    classification = classify(argv)
    if classification.kind != "mutation":
        if (
            argv
            and program_name(argv[0]) == "kubectl"
            and kubectl_command([word.lower() for word in argv[1:]]) is None
        ):
            raise ActionError(
                "kubectl has a global option this guard does not recognize; "
                "drop it or pass it as an environment setting, then prepare again"
            )
        raise ActionError("command is not an allowlisted external mutation")
    if system != classification.system:
        raise ActionError(f"system must be {classification.system} for this command")
    if github_owner and system != "github":
        raise ActionError("--github-owner is valid only for GitHub actions")
    offenders = literal_at_file_fields(root, argv)
    if offenders:
        raise ActionError(
            "gh api -f/--raw-field does not read files, so "
            f"{', '.join(offenders)} would post the path as the body text; "
            "build the payload with `jq -n --rawfile body \"$FILE\" '{body:$body}'` "
            'and pass `--input "$PAYLOAD_FILE"` instead '
            "(see .claude/docs/github-queries.md -> Reply To A Review Thread)"
        )
    files = payload_files(root, argv, system)
    payload = {"argv": argv, "payload_files": files}
    action = {
        "system": system,
        "summary": summary,
        "argv": argv,
        "payload_files": files,
        "payload_sha256": sha256(payload),
    }
    if system == "github":
        action["github_host"] = github_target_host(argv)
        owner = github_target_owner(argv, github_owner)
        action["github_owner"] = owner
        action["github_owner_override"] = github_owner is not None
        action["github_account"] = configured_github_account(root, owner)
    bind_review(action, review_evidence)
    return action


def graphql_source(action, arg):
    for entry in action.get("payload_files", []):
        if isinstance(entry, dict) and entry.get("arg") == arg:
            with Path(entry["path"]).open("rb") as stream:
                raw = stream.read(GRAPHQL_FILE_MAX_BYTES + 1)
            if len(raw) <= GRAPHQL_FILE_MAX_BYTES and sha256_bytes(raw) == entry["sha256"]:
                return raw.decode("utf-8-sig")
    raise ActionError(REVIEW_POST_REQUIRED)


def unique_keys(items):
    result = dict(items)
    if len(result) != len(items):
        raise ActionError(REVIEW_POST_REQUIRED)
    return result


def graphql_code(query):
    """Ignore reply text and comments when checking GraphQL operation fields."""
    if not isinstance(query, str):
        raise ActionError(REVIEW_POST_REQUIRED)
    parts = []
    closing = {"{": "}", "(": ")", "[": "]"}
    stack = []
    i = 0
    while i < len(query):
        char = query[i]
        if char == "#":
            while i < len(query) and query[i] not in "\r\n":
                i += 1
            parts.append(" ")
        elif query.startswith('"""', i):
            i += 3
            while i < len(query) and not query.startswith('"""', i):
                i += 4 if query.startswith(r'\"""', i) else 1
            if i >= len(query):
                raise ActionError(REVIEW_POST_REQUIRED)
            i += 3
            parts.append(" ")
        elif char == '"':
            try:
                _, i = json.JSONDecoder().raw_decode(query, i)
            except ValueError as exc:
                raise ActionError(REVIEW_POST_REQUIRED) from exc
            parts.append(" ")
        else:
            if char in closing:
                stack.append(closing[char])
            elif char in "})]" and (not stack or stack.pop() != char):
                raise ActionError(REVIEW_POST_REQUIRED)
            parts.append(char)
            i += 1
    if stack or "{" not in parts:
        raise ActionError(REVIEW_POST_REQUIRED)
    return "".join(parts)


def check_graphql(action, args, inputs):
    queries = [
        field.removeprefix("query=")
        for field in option_values(args, *GH_API_FIELD_FLAGS)
        if field.startswith("query=")
    ]
    if len(queries) + len(inputs) != 1:
        raise ActionError(REVIEW_POST_REQUIRED)
    try:
        if inputs:
            body = json.loads(graphql_source(action, inputs[0]), object_pairs_hook=unique_keys)
            query = body["query"]
        else:
            query = queries[0]
            if query.startswith("@"):
                query = graphql_source(action, query[1:])
    except (OSError, ValueError, TypeError, KeyError, RecursionError) as exc:
        raise ActionError(REVIEW_POST_REQUIRED) from exc
    if re.search(r"\b(?:add|submit)PullRequestReview\b", graphql_code(query), re.ASCII):
        raise ActionError(REVIEW_POST_REQUIRED)


def review_request(action):
    argv = action["argv"]
    if action["system"] != "github":
        return None
    command = [arg.lower() for arg in argv[1:3]]
    if command == ["pr", "review"]:
        raise ActionError(REVIEW_POST_REQUIRED)
    if command[:1] != ["api"]:
        return None
    args, understood = expand_gh_api_args(argv[2:])
    targets = []
    methods = [m.upper() for m in option_values(args, "--method", "-X")]
    inputs = option_values(args, "--input")
    tokens = iter(args)
    for arg in tokens:
        if arg in GH_API_VALUE_LONG_FLAGS or (len(arg) == 2 and arg[0] == "-" and arg[1] in GH_API_VALUE_SHORT_FLAGS):
            next(tokens, None)
            continue
        if arg.startswith("-"):
            continue
        try:
            endpoint = urlsplit(arg)
            path = posixpath.normpath("/" + unquote(endpoint.path).lstrip("/"))
        except ValueError as exc:
            raise ActionError("invalid GitHub review endpoint") from exc
        if path.casefold() == "/graphql" and (
            not methods or "POST" in methods or inputs or option_values(args, *GH_API_FIELD_FLAGS)
        ):
            if not understood or endpoint.query:
                raise ActionError(REVIEW_POST_REQUIRED)
            check_graphql(action, args, inputs)
        match = re.fullmatch(
            r"/(?:repos/([^/]+/[^/]+)|repositories/[^/]+)/pulls/([^/]+)/reviews(/[^/]+/events)?",
            path, re.I,
        )
        if match:
            if not match[1] or match[3] or not re.fullmatch("[0-9]+", match[2]):
                raise ActionError(REVIEW_POST_REQUIRED)
            targets.append((match[1], int(match[2])))
    if not targets:
        return None
    if (not understood or len(targets) != 1 or methods not in ([], ["POST"])
            or len(inputs) != 1 or option_values(args, *GH_API_FIELD_FLAGS)
            or any(item.split("=")[0] == "--paginate" for item in args)):
        raise ActionError("use a single review POST with one --input file")
    return (*targets[0], inputs[0])


def bind_review(action, evidence):
    request = review_request(action)
    if request is None:
        if evidence is not None:
            raise ActionError("--review-evidence requires a review POST")
        return
    if evidence is None:
        raise ActionError("review POST requires --review-evidence")
    from review_evidence import EvidenceError, evaluate

    try:
        _, payload, binding = evaluate(evidence)
    except EvidenceError as exc:
        raise ActionError(str(exc)) from exc
    repo, number, arg = request
    if (binding["repo"].casefold() != repo.casefold() or binding["number"] != number
            or binding["viewer"].casefold() != action["github_account"].casefold()
            or repo.split("/")[0].casefold() != action["github_owner"].casefold()):
        raise ActionError("review evidence does not match target or reviewer")
    expected = sha256_bytes(canonical_bytes(payload, trailing_newline=True))
    if not any(entry["arg"] == arg and entry["sha256"] == expected
               and not entry.get("implicit") for entry in action["payload_files"]):
        raise ActionError("review payload differs from the eligible drafts or verdict")
    binding["record"] = str(evidence.resolve())
    action["review"] = binding


def ensure_manifest_path(root: Path, path: Path) -> Path:
    resolved = path.resolve()
    try:
        resolved.relative_to(external_action_dir(root).resolve())
    except ValueError as exc:
        raise ActionError(
            "manifest must live under workspace/tmp/external-actions"
        ) from exc
    return resolved


def load_manifest(root: Path, path: Path) -> tuple[Path, dict[str, Any]]:
    resolved = ensure_manifest_path(root, path)
    try:
        data = json.loads(resolved.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise ActionError(f"cannot read manifest: {exc}") from exc
    if (
        not isinstance(data, dict)
        or data.get("version") != MANIFEST_VERSION
        or not isinstance(data.get("action"), dict)
    ):
        raise ActionError("manifest schema is invalid")
    action = data["action"]
    if data.get("action_sha256") != sha256(action):
        raise ActionError("manifest action hash does not match")
    argv = action.get("argv")
    if not isinstance(argv, list) or not all(isinstance(value, str) for value in argv):
        raise ActionError("manifest argv is invalid")
    classification = classify(argv)
    if classification.kind != "mutation" or classification.system != action.get("system"):
        raise ActionError("manifest command is not an allowlisted mutation")
    if action.get("system") == "github" and (
        not isinstance(action.get("github_account"), str)
        or not isinstance(action.get("github_owner"), str)
        or not isinstance(action.get("github_owner_override"), bool)
        or action.get("github_host") != "github.com"
    ):
        raise ActionError("GitHub manifest target or account is invalid")
    if review_request(action) or "review" in action:
        review = action.get("review")
        if (action["system"] != "github" or not isinstance(action.get("summary"), str)
                or not isinstance(review, dict) or not isinstance(review.get("record"), str)):
            raise ActionError("review manifest missing evidence, prepare it again")
        try:
            digest = sha256_file(review["record"])
        except OSError as exc:
            raise ActionError("review evidence unavailable, prepare it again") from exc
        if digest != review.get("evidence_sha256"):
            raise ActionError("review evidence changed, prepare it again")
        # Reconstruct from the actual command, input files and evidence. A
        # self-consistent manifest hash cannot establish the review target.
        rebuilt = action_payload(
            root, action["system"], action["summary"], argv,
            action["github_owner"] if action["github_owner_override"] else None,
            Path(review["record"]),
        )
        if sha256(rebuilt) != data["action_sha256"]:
            raise ActionError("review binding changed, prepare it again")
    expected_payload = sha256(
        {"argv": argv, "payload_files": action.get("payload_files", [])}
    )
    if action.get("payload_sha256") != expected_payload:
        raise ActionError("manifest payload hash does not match")
    return resolved, data
