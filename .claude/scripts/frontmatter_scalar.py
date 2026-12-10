"""Small YAML-frontmatter scalar helpers used by workspace lifecycle scripts."""

from __future__ import annotations

import json
import re


# One definition of the frontmatter block, for every reader in this directory:
# `\s*` after the opening `---` absorbs a CRLF line ending so a file written on
# Windows still parses instead of reporting missing frontmatter.
FRONTMATTER_RE = re.compile(r"^---\s*\n(.*?)\n---\s*(?:\n|$)", re.DOTALL)


def extract_frontmatter_scalar(text: str, key: str) -> tuple[str | None, bool]:
    """Return the first value for ``key`` plus whether the frontmatter contract holds.

    The flag is True when the key is absent (callers supply their own default) or
    appears exactly once with a non-empty value. A duplicate or empty key returns
    False so callers can fail closed instead of guessing which value wins.
    """
    frontmatter = FRONTMATTER_RE.match(text)
    if not frontmatter:
        return None, True
    pattern = re.compile(rf"^{re.escape(key)}\s*:(.*)$", re.IGNORECASE)
    values = [
        found.group(1).strip()
        for line in frontmatter.group(1).splitlines()
        if (found := pattern.match(line))
    ]
    if not values:
        return None, True
    return values[0], len(values) == 1 and bool(values[0])


def normalize_scalar(raw: str) -> str:
    """Normalize one simple scalar without treating a quoted ``#`` as a comment."""
    value = raw.strip()
    if not value or value[0] not in {"'", '"'}:
        return value.split(" #", 1)[0].strip().lower()

    quote = value[0]
    parsed: list[str] = []
    index = 1
    while index < len(value):
        char = value[index]
        if quote == '"' and char == "\\" and index + 1 < len(value):
            parsed.extend((char, value[index + 1]))
            index += 2
            continue
        if (
            quote == "'"
            and char == quote
            and index + 1 < len(value)
            and value[index + 1] == quote
        ):
            parsed.append(quote)
            index += 2
            continue
        if char == quote:
            trailer = value[index + 1 :].strip()
            if trailer and not trailer.startswith("#"):
                return value.lower()
            return "".join(parsed).strip().lower()
        parsed.append(char)
        index += 1
    return value.lower()


def canonical_bool(raw: str | None) -> tuple[bool, bool]:
    if raw is None:
        return False, True
    value = raw.strip()
    if value[:1] in {"'", '"'}:
        return False, False
    value = value.split(" #", 1)[0].strip().lower()
    if value == "true":
        return True, True
    if value == "false":
        return False, True
    return False, False


def frontmatter_entry(text: str, key: str) -> str | None:
    """Return the entry for ``key``, from its line to the next ``key:`` line.

    Continuation lines are the blank and indented lines of a block scalar. A key
    with an inline value ends the entry at that line, so a ``|`` marker yields
    the key line alone; the wrapper generator forwards only inline values. Keys
    match case-insensitively, like ``extract_frontmatter_scalar``. Returns None
    when the file has no frontmatter block or the key is absent.
    """
    match = FRONTMATTER_RE.match(text)
    if not match:
        return None
    key_pattern = re.compile(rf"^{re.escape(key)}\s*:", re.IGNORECASE)
    next_key = re.compile(r"^[A-Za-z0-9_-]+\s*:")
    captured: list[str] = []
    collecting = False
    for line in match.group(1).splitlines():
        if collecting:
            if next_key.match(line):
                break
            if line == "" or line[:1] in (" ", "\t"):
                captured.append(line)
                continue
            break
        if key_pattern.match(line):
            captured.append(line)
            if line.split(":", 1)[1].strip():
                break
            collecting = True
    return "\n".join(captured).rstrip("\n") if captured else None


def unquote(value: str, *, json_double: bool = False) -> str:
    """Drop one layer of matching quotes, the way the old awk extractor did."""
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] == '"':
        if json_double:
            try:
                return json.loads(value)
            except json.JSONDecodeError:
                pass
        return value[1:-1].replace(r"\"", '"').replace(r"\\", "\\")
    if len(value) >= 2 and value[0] == value[-1] == "'":
        return value[1:-1]
    return value
