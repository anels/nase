"""Secret detection and redaction: the single copy every scanner shares.

verify-bundle, citation-validator, skill-eval-run and the PR helper each need to
answer "does this text carry a credential". Separate copies drifted, so the pattern
catalogue, the assignment heuristics, the placeholder rules and the chunked stream
scan live here and every consumer imports them.
"""

from __future__ import annotations

import hashlib
import io
import re
from typing import Any

SCAN_CHUNK = 64 * 1024
MAX_ASSIGNMENT_VALUE = 4 * 1024
SCAN_OVERLAP = MAX_ASSIGNMENT_VALUE + 1024
# Provider token shapes, as regex source. The detector, the redactor and the skill audit
# all build from this one string, so a new provider is added once.
PROVIDER_CREDENTIAL_SOURCE = (
    r"(?:AKIA|ASIA)[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35}|gh[pousr]_[A-Za-z0-9]{20,}"
    r"|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_-]{20,}|xox[baprs]-[A-Za-z0-9-]{10,}"
    r"|sk-[A-Za-z0-9_-]{20,}|[sr]k_(?:live|test)_[A-Za-z0-9]{16,}"
)
_REDACTION_RE = re.compile(
    rf"(?:\b(?:{PROVIDER_CREDENTIAL_SOURCE})\b|(?i:bearer|token)\s+[A-Za-z0-9._~+/=-]{{16,}})"
)
CREDENTIAL_ASSIGNMENT_RE = re.compile(
    rb"(?<![A-Za-z0-9_-])[\"']?(?P<key>[A-Za-z_][A-Za-z0-9_-]*)"
    rb"[\"']?[ \t]*(?::=|:(?!=)|=(?!=))[ \t]*"
)
SECRET_PATTERNS = (
    ("private-key", re.compile(rb"-----BEGIN (?:RSA |EC |OPENSSH |DSA )?PRIVATE KEY-----")),
    ("bearer-token", re.compile(rb"(?i)\bauthorization\s*:\s*bearer\s+[a-z0-9._~+/=-]{8,}")),
    ("known-token", re.compile(rb"\b(?:" + PROVIDER_CREDENTIAL_SOURCE.encode() + rb")\b")),
    # A bare `token` key names too many non-secrets (parser tokens, page cursors) to join
    # the credential names, so only a quoted opaque literal counts: 24+ token characters
    # mixing letters and digits.
    (
        "token-literal",
        re.compile(
            rb"(?i)(?<![A-Za-z0-9_-])[\"']?token[\"']?[ \t]*[:=][ \t]*"
            rb"([\"'])(?=[A-Za-z_-]*[0-9])(?=[0-9_-]*[A-Za-z])[A-Za-z0-9_-]{24,}\1"
        ),
    ),
)
CANONICAL_PLACEHOLDER_VALUE = re.compile(
    rb"(?i)^(?:null|none|false|your[_-][a-z0-9_-]+|(?:example|dummy|placeholder|redacted|changeme)(?:[_-](?:value|secret|token|password|key|credential)(?:[_-]\d+)?)?|"
    rb"<[^<>\r\n\"']{1,64}>)$"
)
# AWS's own published example key. This constant exists to recognise it AS a placeholder,
# so the literal is the point rather than an accident.
KNOWN_PLACEHOLDER_VALUE = re.compile(rb"(?i)^AKIAIOSFODNN7EXAMPLE\d*$")  # pragma: allowlist secret
IDENTIFIER_ECHO = re.compile(
    rb"^(?P<key>[A-Za-z_][A-Za-z0-9_]*)\s*[:=]\s*(?P<value>[A-Za-z_][A-Za-z0-9_]*)$"
)
REFERENCE_VALUE = re.compile(
    rb"(?ix)^(?:"
    rb"\$\{?[A-Z_][A-Z0-9_]*\}?|"
    rb"\$\([A-Z_][A-Z0-9_]*\)|"
    rb"(?:os\.)?getenv\([^\r\n)]*\)|"
    rb"os\.environ(?:\.get)?(?:\[[^\r\n]*\]|\([^\r\n)]*\))|"
    rb"process\.env\.[A-Z_][A-Z0-9_]*|"
    rb"environment\.getenvironmentvariable\([^\r\n)]*\)|"
    rb"(?:config|settings|credentials|env)\.[A-Z_][A-Z0-9_.]*|"
    rb"(?:str|string|bytes|secretstr|optional\[[A-Z0-9_.]+\])"
    rb")$"
)
# A brace placeholder standing where a credential value would go — the field an f-string
# interpolates into a connection string. Braces are the language's substitution syntax, so
# what stands there is a name to resolve at run time and the surrounding text is a template,
# not a credential. This is the brace twin of REFERENCE_VALUE's `${NAME}`, already absolved
# above; only the sigil differs. A literal written inside braces is not a usable credential
# either — an f-string raises on it rather than evaluating, and in a plain string nothing
# reads it as a password. Kept anchored to one placeholder: the content must name something
# (leading letter or underscore, so `{}` and `{0}` cannot wrap a literal) and nested braces
# are excluded. A real token inside braces is still caught by SECRET_PATTERNS, which runs
# before the assignment branch.
BRACE_INTERPOLATION_VALUE = re.compile(rb"^\{[A-Za-z_][^{}\r\n]*\}$")
SAFE_EXPRESSION_VALUE = re.compile(
    rb"(?is)^(?:await[ \t]+)?(?:"
    rb"secrets\.(?:token_bytes|token_hex|token_urlsafe|randbelow|choice)|"
    rb"getpass\.getpass|input|"
    rb"[A-Z_][A-Z0-9_.]*\.(?:get|read|fetch|retrieve)_secret|"
    # A snake_case retrieval call under any name: `find_one(docs, "Kind", name)`,
    # `load_config(path)`. The leading verb is what absolves it - a retrieval returns
    # whatever the store held, so the literals in its argument list are selectors, not the
    # value. Case-sensitively lower so a wrapper spelled `SecretStr("abc")` or `GetSecret`
    # cannot use this door, and the verb must lead so `wrap(...)` and `decrypt(...)` stay
    # flagged. This is the arg-bearing twin of CALL_EXPRESSION_VALUE below, which only
    # clears calls whose argument list holds no alphanumerics at all.
    rb"(?-i:(?:find|lookup|resolve|select|load|fetch|read|get)_[a-z0-9_]*)"
    rb")[ \t]*\([^\r\n]*\)$"
)
# `secret = find_one(...)` / `token = fetch()` - a call under any name whose argument list
# holds no alphanumeric character. Two facts absolve it: a value produced by a call is
# computed at run time (the COMMAND_SUBSTITUTION_VALUE argument), and an argument list
# without alphanumerics cannot carry a credential, since every format in SECRET_PATTERNS and
# every literal the assignment branch flags needs them. Prose quoting a code line is what
# needs this: a daily log describing this scanner's own `secret = find_one(...)` failed the
# workspace scan. The bar is alphanumeric-free rather than merely quote-free so that no call
# wrapper can launder a literal - `SecretStr("abc")` and `decrypt(letmein12)` stay flagged.
# Nested parens are excluded so the span stays anchored to one call. Calls with real
# arguments are covered, by name, by SAFE_EXPRESSION_VALUE and REFERENCE_VALUE above.
CALL_EXPRESSION_VALUE = re.compile(rb"^[A-Za-z_][A-Za-z0-9_.]*\([^A-Za-z0-9()\r\n]*\)$")
# `$(cmd --flag value)` — a shell/ADO command substitution that fetches the credential at
# run time. Arguments are allowed, so this cannot reuse REFERENCE_VALUE's bare `$(NAME)`
# alternative. Nested parens are excluded so the span stays anchored to one substitution.
COMMAND_SUBSTITUTION_VALUE = re.compile(rb"^\$\([^()\r\n]*\)$")
# The same substitution embedded in a larger value (`"Sql-$(openssl rand -hex 16)-Aa1!"`,
# `"$(cat token).suffix"`). A value that splices in command output is generated at run time,
# so it cannot be the literal credential no matter what surrounds it. The substitution must
# name something — a leading letter or underscore — so `$()` cannot launder a literal.
# A one- or two-letter name with no argument (`hunter$(x)2`) is neither a command with
# arguments nor a plausible variable macro, so it stays a literal.
EMBEDDED_COMMAND_SUBSTITUTION = re.compile(
    rb"\$\((?:[A-Za-z_][A-Za-z0-9_.-]{2,}|[A-Za-z_][^()\r\n]*[ \t][^()\r\n]*)\)"
)
# PowerShell also groups a command with a bare paren (`$password = (az ... )`). Bare parens
# are far weaker evidence than `$(`, so require a command word *plus* at least one argument —
# that keeps `(az keyvault secret show ...)` while `(azurePassword123XY)` stays a literal.
BARE_COMMAND_SUBSTITUTION = re.compile(rb"^\([A-Za-z_][A-Za-z0-9_.-]*[ \t]+[^()\r\n]*\)$")
# The same substitution when its closing paren is not on this line — PowerShell backtick and
# shell backslash continuations split `$(az keyvault secret show ...)` across lines, so the
# unquoted branch only ever sees the opening fragment. Restricted to a short digit-free
# command word so a truncated literal cannot pass as a CLI name.
OPEN_COMMAND_SUBSTITUTION = re.compile(rb"^\$?\([A-Za-z][A-Za-z_.-]{0,9}$")
# Markdown and code-excerpt punctuation that wraps a value inside prose without changing it
# (`` `$(VAR)` ``, `"{$var}"`). Trimmed only to re-test the reference shapes below: a literal
# secret cannot acquire a reference shape by losing quotes, so this widens nothing else.
DOC_WRAPPER_CHARS = b"`\"'{}"
# `${{ secrets.NAME }}` — the GitHub Actions expression. The value the unquoted branch sees
# is the `${{` fragment, so every workflow excerpt that wires a secret read as a literal.
ACTIONS_EXPRESSION_VALUE = re.compile(rb"^\$\{\{[^}\r\n]*\}\}$")
ACTIONS_EXPRESSION_OPEN = re.compile(rb"^\$\{\{$")
# `<API key secret>` — the same angle placeholder as CANONICAL_PLACEHOLDER_VALUE, but written
# with spaces, which the unquoted branch truncates at the first one.
ANGLE_PLACEHOLDER_SPAN = re.compile(rb"^<[^<>\r\n\"']{1,64}>$")
# `[REDACTED]` / `[JWT_REDACTED]` — the bracketed marker a redactor substitutes FOR a secret.
# Documentation about redaction quotes these constantly (`Password=[REDACTED]`), and a marker
# is the one value proven not to be the credential: it is what remains after removal. Kept
# deliberately narrow — upper-case, bracketed, and REDACTED must appear as a whole word — so
# no literal can acquire the shape. The closing bracket is optional because
# `assigned_value` strips a trailing `]` along with other value punctuation; requiring it
# would make the rule fire on the backticked form only and miss the bare one.
BRACKET_REDACTION_MARKER = re.compile(rb"^\[[A-Z0-9]*_?REDACTED(?:_[A-Z0-9]+)*\]?$")
# `https://x-access-token:${GITHUB_PAT}@github.com/owner/repo.git` — a clone URL whose
# credential position is filled at run time. `x-access-token` reads as a credential name and
# the value the unquoted branch sees is the reference *plus* the URL authority and path, so
# none of the fullmatch reference rules above can absolve it. The reference must start the
# value: everything after the `@` is host and path, which is not the credential. A pasted
# literal in that same position has no leading reference and stays flagged, and a real token
# after the `@` is still caught by SECRET_PATTERNS.
URL_CREDENTIAL_REFERENCE = re.compile(
    rb"(?ix)^(?:\$\{[A-Z_][A-Z0-9_]*\}|\$\([A-Z_][A-Z0-9_]*\)|\$[A-Z_][A-Z0-9_]*)"
    rb"@[A-Z0-9._~:/?\#\[\]!$&'()*+,;=%{}-]*$"
)
# `parsed_assignment` reports an unreadable value with an angle-wrapped sentinel. Those are
# fail-closed signals, not placeholders — the angle rules above must never absolve them.
FAIL_CLOSED_VALUES = frozenset({b"<overlong-quoted-value>", b"<unterminated-quoted-value>"})
# Prose, not an assignment. Markdown running text is full of incidental `key=` shapes whose
# value carries no secret at all, and each of these is provable rather than heuristic:
#   - no alphanumeric character at all (`...`, an elision, a stray backtick run, a `****`
#     mask). A long run of many distinct symbols is the exception: `!@#$%^&*()` is a
#     plausible password, so `is_symbol_filler` keeps it flagged.
#   - a bare short decimal, which is how a doc writes a *length* (`secret=32 chars`).
#   - a printf/format conversion specifier, which is a placeholder by definition.
NON_ALPHANUMERIC_VALUE = re.compile(rb"^[^A-Za-z0-9]{1,12}$")
COUNT_VALUE = re.compile(rb"^[0-9]{1,4}$")
FORMAT_SPECIFIER_VALUE = re.compile(rb"^%[-+ #0-9.]*[sdifgxXeEouc](?:\\[nrt])*[\"'`\\,]*$")
# Boolean switches that merely *describe* secrecy. `isSecret=true` is a pipeline flag, not a
# credential, and treating it as one flags every doc that explains how to set it.
CREDENTIAL_FLAG_NAMES = frozenset(
    {b"issecret", b"is_secret", b"hassecret", b"has_secret", b"requiresecret", b"require_secret",
     b"requireclientsecret", b"secretrequired", b"secret_required", b"usesecret", b"use_secret"}
)
SNAKE_CREDENTIAL_NAMES = (
    b"password",
    b"passwd",
    b"pwd",
    b"api_key",
    b"client_secret",
    b"access_token",
    b"refresh_token",
    b"auth_token",
    b"bearer_token",
    b"secret",
    b"secret_key",
    b"private_key",
    b"access_key",
    b"passphrase",
)
CAMEL_CREDENTIAL_SUFFIXES = (
    b"Password",
    b"Passwd",
    b"Pwd",
    b"ApiKey",
    b"ClientSecret",
    b"AccessToken",
    b"RefreshToken",
    b"AuthToken",
    b"BearerToken",
    b"Secret",
    b"SecretKey",
    b"PrivateKey",
    b"AccessKey",
    b"Passphrase",
)
SYMBOL_PASSWORD_MIN_LENGTH = 8
SYMBOL_PASSWORD_MIN_DISTINCT = 6
DELIMITED_SPANS = ((b"$((", b"))"), (b"${{", b"}}"), (b"$(", b")"), (b"<", b">"))


def command_substitution_span(candidate: bytes) -> bytes | None:
    """Return a whole delimited span so a value containing spaces survives.

    The unquoted branch of `parsed_assignment` otherwise cuts the value at the first space,
    which turns `$(az keyvault secret show --query value)` into a `$(az` fragment, and
    `${{ secrets.NAME }}` / `<API key secret>` into `${{` / `<API`. None of those fragments
    can match a reference or placeholder shape. Leading doc wrappers are tolerated; the span
    ends at its own closing delimiter, so trailing prose stays out of the value.
    """
    prefix = len(candidate) - len(candidate.lstrip(DOC_WRAPPER_CHARS))
    for opener, closer in DELIMITED_SPANS:
        if candidate[prefix : prefix + len(opener)] != opener:
            continue
        end = candidate.find(closer, prefix + len(opener))
        if end < 0:
            return None
        return candidate[prefix : end + len(closer)]
    return None


def is_symbol_filler(value: bytes) -> bool:
    if not NON_ALPHANUMERIC_VALUE.fullmatch(value):
        return False
    return (
        len(value) < SYMBOL_PASSWORD_MIN_LENGTH
        or len(set(value)) < SYMBOL_PASSWORD_MIN_DISTINCT
    )


def reference_like(value: bytes) -> bool:
    if value in FAIL_CLOSED_VALUES:
        return False
    for candidate in (value, value.strip(DOC_WRAPPER_CHARS)):
        if not candidate:
            continue
        if (
            REFERENCE_VALUE.fullmatch(candidate)
            or BRACE_INTERPOLATION_VALUE.fullmatch(candidate)
            or SAFE_EXPRESSION_VALUE.fullmatch(candidate)
            or CALL_EXPRESSION_VALUE.fullmatch(candidate)
            or COMMAND_SUBSTITUTION_VALUE.fullmatch(candidate)
            or EMBEDDED_COMMAND_SUBSTITUTION.search(candidate)
            or BARE_COMMAND_SUBSTITUTION.fullmatch(candidate)
            or OPEN_COMMAND_SUBSTITUTION.fullmatch(candidate)
            or ACTIONS_EXPRESSION_VALUE.fullmatch(candidate)
            or ACTIONS_EXPRESSION_OPEN.fullmatch(candidate)
            or ANGLE_PLACEHOLDER_SPAN.fullmatch(candidate)
            or is_symbol_filler(candidate)
            or COUNT_VALUE.fullmatch(candidate)
            or FORMAT_SPECIFIER_VALUE.fullmatch(candidate)
            or URL_CREDENTIAL_REFERENCE.fullmatch(candidate)
        ):
            return True
    return False


def is_identifier_echo(matched: bytes) -> bool:
    """Return whether a non-password credential field references an identifier, not a literal.

    Covers exact same-name references and the camel-cased variable references that named
    arguments produce constantly. Camel forms are matched case-sensitively, so an unquoted
    literal that merely contains the key word in lower case stays flagged.
    """
    echo = IDENTIFIER_ECHO.match(matched.strip())
    if not echo:
        return False
    key = echo.group("key").lower()
    if key == b"password":
        return False
    value = echo.group("value")
    if key == value.lower():
        return True

    words = [word for word in re.split(rb"[_-]|(?=[A-Z])", echo.group("key")) if word]
    upper_camel = b"".join(word[:1].upper() + word[1:].lower() for word in words)
    lower_camel = upper_camel[:1].lower() + upper_camel[1:]
    if upper_camel in value:
        return True
    return value.startswith(lower_camel) and value[len(lower_camel):][:1].isupper()


def is_credential_name(value: bytes) -> bool:
    normalized = value.replace(b"-", b"_").lower()
    if normalized in CREDENTIAL_FLAG_NAMES:
        return False
    if any(
        normalized == name or normalized.endswith(b"_" + name)
        for name in SNAKE_CREDENTIAL_NAMES
    ):
        return True
    # The suffix comparison is case-insensitive: a bare camelCase name such as
    # `apiKey` ends in `ApiKey` only after lowering, and the most common
    # JS/JSON key shapes are exactly these bare forms. (`clientSecret` was
    # already caught by the generic `Secret` suffix; the lowering keeps it so.)
    return any(value.lower().endswith(suffix.lower()) for suffix in CAMEL_CREDENTIAL_SUFFIXES)


def assigned_value(matched: bytes) -> bytes | None:
    delimiter = re.search(rb"[:=]", matched)
    if delimiter is None:
        return None
    raw = matched[delimiter.end():].strip()
    if raw[:1] not in {b'"', b"'"}:
        return raw.rstrip(b",;)}]")
    if raw[:3] in {b'"""', b"'''"}:
        quote = raw[:3]
        end = raw.find(quote, 3)
        return None if end < 0 else raw[3:end]
    quote = raw[:1]
    escaped = False
    value = bytearray()
    for byte in raw[1:]:
        current = bytes((byte,))
        if escaped:
            value.extend(current)
            escaped = False
        elif current == b"\\":
            escaped = True
        elif current == quote:
            return bytes(value)
        else:
            value.extend(current)
    return None


def parsed_assignment(data: bytes, match: re.Match[bytes]) -> tuple[bytes, bytes] | None:
    start = match.end()
    if start >= len(data):
        return None
    triple_quote = data[start : start + 3]
    if triple_quote in {b'"""', b"'''"}:
        content_start = start + 3
        search_end = min(len(data), content_start + MAX_ASSIGNMENT_VALUE + 3)
        end = data.find(triple_quote, content_start, search_end)
        if end >= 0:
            complete = data[match.start() : end + 3]
            value = assigned_value(complete)
            return (complete, value) if value is not None else None
        reason = (
            b"<overlong-quoted-value>"
            if len(data) - content_start > MAX_ASSIGNMENT_VALUE
            else b"<unterminated-quoted-value>"
        )
        return data[match.start() : search_end], reason
    quote = data[start : start + 1]
    if quote in {b'"', b"'"}:
        escaped = False
        limit = min(len(data), start + MAX_ASSIGNMENT_VALUE + 2)
        for index in range(start + 1, limit):
            current = data[index : index + 1]
            if escaped:
                escaped = False
            elif current == b"\\":
                escaped = True
            elif current == quote:
                complete = data[match.start() : index + 1]
                value = assigned_value(complete)
                return (complete, value) if value is not None else None
            elif current in {b"\r", b"\n"}:
                return data[match.start() : index], b"<unterminated-quoted-value>"
        return data[match.start() : limit], b"<overlong-quoted-value>"

    line_end = min(len(data), start + MAX_ASSIGNMENT_VALUE)
    for separator in (b"\r", b"\n"):
        candidate = data.find(separator, start, line_end)
        if candidate >= 0:
            line_end = min(line_end, candidate)
    raw = data[start:line_end]
    # A JSONL record keeps its newlines as the two characters `\n`, so the real-newline cut
    # above never fires on one and an unquoted value ran to the end of the record. A redacted
    # `_authToken=[REDACTED_SECRET]}` then came back as a value with the rest of the record
    # glued on, and no placeholder shape can match that. A doubled backslash stays a literal
    # backslash (`C:\\new`), so it is not a line break. Like the `;` cut below, this only
    # shortens the span: a literal written before the escape is still what the matcher sees.
    escaped_line = re.search(rb"(?<!\\)\\[nr]", raw)
    if escaped_line:
        raw = raw[: escaped_line.start()]
    comment = re.search(rb"[ \t]+(?:#|//|/\*|--)", raw)
    if comment:
        raw = raw[: comment.start()]
    # A `;` ends the value in both shapes that reach here unquoted: a connection string's
    # `Password=<value>;Encrypt=false` pair list, and a shell command separator. Without the
    # cut the value swallowed the remaining pairs, so `Password=${VAR};Encrypt=false` never
    # matched the bare-reference shape. This only shortens the span, so no literal is
    # laundered: a literal written before the `;` is still what the matcher sees.
    semicolon = raw.find(b";")
    if semicolon >= 0:
        raw = raw[:semicolon]
    candidate = raw.strip().rstrip(b",;").strip()
    if reference_like(candidate):
        value = candidate
    else:
        value = command_substitution_span(candidate) or (
            candidate.split(None, 1)[0] if candidate.split(None, 1) else b""
        )
    if not value:
        return None
    return data[match.start() : start] + value, value


def is_placeholder_match(matched: bytes) -> bool:
    value = assigned_value(matched)
    candidate = matched.strip() if value is None else value.strip()
    if candidate in FAIL_CLOSED_VALUES:
        return False
    if (
        value == b""
        or CANONICAL_PLACEHOLDER_VALUE.fullmatch(candidate)
        or KNOWN_PLACEHOLDER_VALUE.fullmatch(candidate)
    ):
        return True
    # A bracketed redaction marker survives Markdown wrappers and trailing sentence
    # punctuation the same way a run-time reference survives quotes. The marker regex is a
    # fixed literal shape, so widening the trim set cannot admit anything else, and the
    # fail-closed sentinel guard above still runs first.
    return any(
        BRACKET_REDACTION_MARKER.fullmatch(trimmed)
        for trimmed in (candidate, candidate.strip(DOC_WRAPPER_CHARS + b",;."))
        if trimmed
    )


def is_prompt_label(data: bytes, match: re.Match[bytes]) -> bool:
    if match.group("key").lower() != b"password":
        return False
    line_start = data.rfind(b"\n", 0, match.start()) + 1
    prefix = data[line_start : match.start()].rstrip()
    return bool(
        re.search(
            rb"(?i)(?:input|getpass(?:\.getpass)?)\s*\(\s*\\?$",
            prefix,
        )
    )


def decode_escaped_quotes(data: bytes) -> tuple[bytes, list[int]]:
    decoded = bytearray()
    offsets: list[int] = []
    index = 0
    while index < len(data):
        if data[index : index + 1] == b"\\" and data[index + 1 : index + 2] in {b'"', b"'"}:
            index += 1
        decoded.extend(data[index : index + 1])
        offsets.append(index)
        index += 1
    return bytes(decoded), offsets


def direct_secret_match(data: bytes) -> tuple[str, int] | None:
    for name, pattern in SECRET_PATTERNS:
        for match in pattern.finditer(data):
            matched = match.group(0)
            if is_placeholder_match(matched):
                continue
            return name, match.start()
    for match in CREDENTIAL_ASSIGNMENT_RE.finditer(data):
        if not is_credential_name(match.group("key")):
            continue
        if is_prompt_label(data, match):
            continue
        parsed = parsed_assignment(data, match)
        if parsed is None:
            continue
        matched, value = parsed
        if is_placeholder_match(matched):
            continue
        if reference_like(value):
            continue
        if is_identifier_echo(matched):
            continue
        return "credential-assignment", match.start()
    return None


def secret_match(data: bytes) -> tuple[str, int] | None:
    match = direct_secret_match(data)
    if match or (b'\\"' not in data and b"\\'" not in data):
        return match
    decoded, offsets = decode_escaped_quotes(data)
    match = direct_secret_match(decoded)
    if not match:
        return None
    kind, offset = match
    return kind, offsets[offset]


def secret_kind(data: bytes) -> str | None:
    match = secret_match(data)
    return match[0] if match else None


def credential_line_is_self_contained(line: bytes) -> bool:
    """Whether a credential-shaped line carries its whole value, so redacting it hides it all.

    A private-key header, an escaped-newline continuation, or a quoted value cut off at the
    line end leaves part of the value on the following lines.
    """
    if secret_kind(line) == "private-key" or line.rstrip().endswith(b"\\"):
        return False
    for match in CREDENTIAL_ASSIGNMENT_RE.finditer(line):
        parsed = parsed_assignment(line, match)
        if parsed is not None and parsed[1] in FAIL_CLOSED_VALUES:
            return False
    return True


# Reviewed-exception support, shared by every caller that scans a whole workspace or a
# whole backup archive. Keeping the parser and the resume loop here is deliberate: the
# defect this mechanism was written for was three scan paths disagreeing about scope, and a
# second private copy would reintroduce exactly that.
ALLOWLIST_MAX_SKIPS = 64
ALLOWLIST_BUDGET_EXHAUSTED = object()


def parse_secret_scan_allowlist(text: str) -> tuple[set[tuple[str, str]], str | None]:
    """Parse `<sha256>  <path>  # reason` lines. Returns (entries, error).

    Any malformed line yields an error and NO entries, so a damaged allowlist fails the
    scan closed instead of silently acknowledging a subset.
    """
    entries: set[tuple[str, str]] = set()
    for number, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        fields = line.split("#", 1)[0].strip().split()
        if len(fields) != 2:
            return set(), f"line {number} is not '<sha256> <path>'"
        digest, target = fields
        if len(digest) != 64 or any(character not in "0123456789abcdef" for character in digest):
            return set(), f"line {number} has a malformed sha256"
        if target.startswith("/") or ".." in target.split("/") or "*" in target:
            return set(), f"line {number} has an unsafe or wildcard path"
        entries.add((digest, target))
    return entries, None


def _discard(stream: Any, count: int) -> None:
    """Skip `count` bytes without seeking; zip member streams are not seekable."""
    while count > 0:
        chunk = stream.read(min(count, SCAN_CHUNK))
        if not chunk:
            return
        count -= len(chunk)


def scan_source_for_secret(
    open_stream: Any,
    relative_path: str | None,
    allowlist: set[tuple[str, str]],
    used: set[tuple[str, str]] | None = None,
) -> Any:
    """First hit on `relative_path` that the allowlist does not acknowledge.

    `open_stream()` must return a fresh binary stream each call. An acknowledged line
    suppresses only itself: the scan resumes at the following byte, so a real secret
    elsewhere in the same source is still reported.
    """
    start = 0
    for _ in range(ALLOWLIST_MAX_SKIPS + 1):
        with open_stream() as stream:
            if start:
                _discard(stream, start)
            match = scan_stream_for_secret(stream)
        if match is None:
            return None
        kind, offset = match
        absolute = start + offset
        with open_stream() as stream:
            head = stream.read(absolute)
            tail = stream.readline()
        line_start = head.rfind(b"\n") + 1
        line_bytes = head[line_start:] + tail.rstrip(b"\r\n")
        number = head.count(b"\n") + 1
        key = (hashlib.sha256(line_bytes).hexdigest(), relative_path or "")
        if relative_path is not None and key in allowlist:
            if used is not None:
                used.add(key)
            start = line_start + len(line_bytes) + 1
            continue
        return kind, number
    return ALLOWLIST_BUDGET_EXHAUSTED


def scan_stream_for_secret(stream: Any) -> tuple[str, int] | None:
    carry = b""
    processed = 0
    while chunk := stream.read(SCAN_CHUNK):
        data = carry + chunk
        match = secret_match(data)
        if match:
            kind, offset = match
            return kind, max(0, processed - len(carry) + offset)
        processed += len(chunk)
        carry = data[-SCAN_OVERLAP:]
    return None


def stream_secret_kind(data: bytes) -> str | None:
    """Kind of the first secret in `data`, scanned in chunks like a file or blob.

    This is the streamed read, which is not the same call as the whole-buffer
    `secret_kind`: the two can disagree on a large buffer, so a caller must keep the one
    it already used.
    """
    hit = scan_stream_for_secret(io.BytesIO(data))
    return str(hit[0]) if hit else None


def redact_secrets(text: str, replacement: str = "<redacted>") -> str:
    """Replace every provider token and `bearer`/`token` credential in `text`.

    Redaction is deliberately narrower than detection: it needs no context, so it covers
    token shapes and not `name=value` assignments. Use it on one-line diagnostics.
    """
    return _REDACTION_RE.sub(replacement, text)
