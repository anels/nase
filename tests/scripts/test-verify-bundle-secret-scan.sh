#!/usr/bin/env bash

set -euo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)

python3 - "$ROOT" <<'PY'
import hashlib
import importlib.util
import json
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock


ROOT = Path(sys.argv[1])
sys.argv[:] = [sys.argv[0]]
BUNDLE = ROOT / ".claude/scripts/verify-bundle.py"
PLACEHOLDER_CREDENTIAL = b"api_" + b'key: "' + b"AKIAIOSFODNN7EX" + b'AMPLE1"'

spec = importlib.util.spec_from_file_location("verify_bundle", BUNDLE)
assert spec is not None and spec.loader is not None
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

sys.path.insert(0, str(ROOT / ".claude/scripts"))
import nase_secrets


class SecretScanTest(unittest.TestCase):
    def test_identifier_echo_is_not_a_credential(self):
        # A named argument or field initializer carries no literal value.
        for source in (
            b"                access" + b"Token" + b": accessToken,\n",
            b"access_" + b"token" + b" = access_token\n",
            b"client_" + b"secret" + b": client_secret,",
        ):
            with self.subTest(source=source):
                self.assertIsNone(module.secret_kind(source))

    def test_camel_cased_variable_echo_is_not_a_credential(self):
        # A named argument whose value is a differently named variable carries no literal either.
        for source in (
            b"                    access" + b"Token" + b": userAccessToken,\n",
            b"client_" + b"secret" + b": vendorClientSecret",
            b"api_" + b"key" + b" = apiKeyFromConfig",
        ):
            with self.subTest(source=source):
                self.assertIsNone(module.secret_kind(source))

    def test_unquoted_literal_containing_the_key_word_stays_flagged(self):
        # Lower-case containment is not a camel hump: this is a literal, not a variable reference.
        for source in (
            b"secret" + b"=mysecretvalue1234",
            b"api_key" + b"=myapikeyvalue123",
        ):
            with self.subTest(source=source):
                self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_camel_echo_does_not_mask_a_later_secret(self):
        source = b"access" + b"Token: userAccessToken,\n" + b"client_secret" + b"=abcdefgh12345678\n"
        self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_test_prefix_is_not_a_production_bypass(self):
        for source in (
            b"Access" + b"Token" + b'="test-access-token"',
            b"api_" + b"key" + b'="test_api_key_value"',
        ):
            with self.subTest(source=source):
                self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_unbound_test_substring_still_flagged(self):
        for source in (
            b"client_secret" + b' = "attestationKeyABC123"',
            b"client_secret" + b' = "prod-test-secret-ABC123"',
        ):
            with self.subTest(source=source):
                self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_common_default_password_stays_flagged(self):
        key = b"password"
        self.assertEqual(module.secret_kind(key + b"=" + key), "credential-assignment")

    def test_literal_credentials_still_flagged(self):
        # Keep fixture tokens non-contiguous so the scanner can inspect this source file.
        for source in (
            b"password" + b" = " + b'"hunter2sup3rsecret"',
            b'"password' + b'": "hunter2sup3rsecret"',
            b"ADMIN_PASSWORD" + b" = " + b'"recovery_canary_4735"',
            b"client_secret" + b"=" + b"abcdefgh12345678",
            b"refresh_token" + b": " + b"someOtherIdentifier",
            b"-----BEGIN RSA " + b"PRIVATE KEY-----",
            b"Authorization: " + b"Bearer " + b"abcdefgh1234",
        ):
            with self.subTest(source=source):
                self.assertIsNotNone(module.secret_kind(source))

    def test_quoted_credentials_are_scanned_as_full_values(self):
        # Short, spaced, Unicode-first, and punctuation-first values are still literals.
        values = (
            b'"two word passphrase"',
            b'"x7!"',
            '"密碼-canary"'.encode(),
            b'":starts-with-punctuation"',
        )
        for value in values:
            with self.subTest(value=value):
                source = b"ADMIN_PASSWORD" + b" = " + value
                self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_quoted_credential_allows_cpp_style_comment(self):
        source = b"ADMIN_PASSWORD" + b' = "two word canary" // local override'
        self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_common_trailing_comments_do_not_hide_credentials(self):
        for suffix in (b" /* local override */", b" -- local override"):
            with self.subTest(suffix=suffix):
                source = b"ADMIN_PASSWORD" + b' = "two word canary"' + suffix
                self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_unquoted_short_unicode_and_punctuation_values_are_flagged(self):
        for value in (b"x7!", "密碼-canary".encode(), b":local-canary"):
            with self.subTest(value=value):
                source = b"ADMIN_PASSWORD" + b"=" + value
                self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_runtime_references_are_not_literal_credentials(self):
        for source in (
            b"pass" + b"word = os.getenv(\"DB_PASSWORD\")",
            b"ADMIN_PASS" + b"WORD=$DATABASE_PASSWORD",
            b"pass" + b"word=config.password",
            b"pass" + b"word: str",
            b"pass" + b"word = secrets.token_urlsafe(32)",
            b"client_" + b"secret" + b' = vault.get_secret("client-secret")',
            b"pass" + b"word = getpass.getpass()",
            b"pass" + b'word = input("Pass' + b'word: ")',
        ):
            with self.subTest(source=source):
                self.assertIsNone(module.secret_kind(source))

    def test_camel_and_pascal_prefixed_keys_are_flagged(self):
        for key in (b"databasePassword", b"DatabasePassword"):
            with self.subTest(key=key):
                self.assertEqual(
                    module.secret_kind(key + b'="production-canary-4831"'),
                    "credential-assignment",
                )

    def test_bare_camel_case_keys_are_flagged(self):
        # Bare camelCase names end in a credential suffix only after
        # case-insensitive comparison: `apiKey` does not end in `ApiKey`.
        # `clientSecret` was already caught by the generic `Secret` suffix
        # and stays flagged; all-lowercase `apikey` is caught too.
        for key in (b"apiKey", b"accessToken", b"refreshToken", b"clientSecret", b"apikey"):
            with self.subTest(key=key):
                self.assertEqual(
                    module.secret_kind(key + b'="production-canary-4831"'),
                    "credential-assignment",
                )

    def test_arbitrary_calls_do_not_hide_hardcoded_values(self):
        for value in (b'evil("literal")', b'SecretStr("hardcoded-secret")', b'str("hardcoded-secret")'):
            with self.subTest(value=value):
                self.assertEqual(
                    module.secret_kind(b"ADMIN_PASS" + b"WORD=" + value),
                    "credential-assignment",
                )

    def test_safe_call_does_not_hide_nested_credential_assignment(self):
        source = (
            b"pass" + b'word = vault.get_secret("locator", '
            + b"client_" + b"secret" + b'="hardcoded-canary-4831")'
        )
        self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_long_credential_key_still_fails_closed(self):
        key = (b"a" * 129) + b"_PASSWORD"
        self.assertEqual(
            module.secret_kind(key + b'="long-key-canary-4831"'),
            "credential-assignment",
        )

    def test_triple_quoted_and_escaped_json_credentials_are_flagged(self):
        key = b"ADMIN_" + b"PASSWORD"
        triple = b'"' * 3
        escaped = b'{\\"' + key + b'\\":\\"escaped-json-canary-4831\\"}'
        for source in (
            key + b"=" + triple + b"triple-quoted-canary-4831" + triple,
            escaped,
        ):
            with self.subTest(source=source[:32]):
                self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_escaped_prompt_text_is_not_an_assignment(self):
        self.assertIsNone(module.secret_kind(b'input(\\"Pass' + b'word: \\")'))

    def test_short_declaration_and_overlong_quoted_value_fail_closed(self):
        self.assertEqual(
            module.secret_kind(b"ADMIN_PASSWORD" + b' := "short-declaration-canary"'),
            "credential-assignment",
        )
        overlong = b"ADMIN_PASS" + b"WORD=" + b'"' + (b"x" * 4097) + b'"'
        self.assertEqual(module.secret_kind(overlong), "credential-assignment")

    def test_long_quoted_assignment_is_found_across_stream_chunks(self):
        import io

        assignment = b"ADMIN_PASS" + b"WORD=" + b'"' + (b"x" * 4096) + b'"'
        source = (b"a" * (module.SCAN_CHUNK - 33)) + b"\n" + assignment
        self.assertEqual(module.secret_kind(source), "credential-assignment")
        self.assertEqual(module.scan_stream_for_secret(io.BytesIO(source))[0], "credential-assignment")

    def test_token_split_by_a_chunk_boundary_is_found(self):
        import io

        token = b"gh" + b"p_" + b"A1b2" * 9
        split = 12
        self.assertIsNone(module.secret_kind(token[:split]))
        self.assertIsNone(module.secret_kind(token[split:]))
        source = b"a" * (module.SCAN_CHUNK - split - 1) + b"\n" + token + b"\n"
        self.assertEqual(module.scan_stream_for_secret(io.BytesIO(source)), ("known-token", module.SCAN_CHUNK - split))

    def test_large_non_secret_blob_scans_without_regex_backtracking(self):
        source = (b"ordinary_identifier=" + (b"a" * 1024) + b"\n") * 2048
        # CPU time, because other processes on a busy machine do not add to it.
        started = time.process_time()
        self.assertIsNone(module.secret_kind(source))
        self.assertLess(time.process_time() - started, 3.0)

    def test_placeholder_word_inside_real_value_does_not_suppress(self):
        source = b"ADMIN_PASSWORD" + b' = "prod-dummy-value-9374"'
        self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_identifier_echo_does_not_mask_a_later_secret(self):
        # The scan must keep going past a benign match instead of returning on it.
        source = b"access" + b"Token: accessToken,\n" + b"client_secret" + b"=abcdefgh12345678\n"
        self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_quoted_self_named_value_is_still_flagged(self):
        source = b"password" + b" = " + b'"password"'
        self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_placeholder_marker_still_suppresses(self):
        self.assertIsNone(module.secret_kind(PLACEHOLDER_CREDENTIAL))
        self.assertIsNone(module.secret_kind(b"pass" + b'word=""'))

    def test_placeholder_does_not_mask_a_later_secret(self):
        source = (
            PLACEHOLDER_CREDENTIAL
            + b"\n"
            + b"client_secret"
            + b"=abcdefgh12345678\n"
        )
        self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_paren_variable_reference_is_not_a_credential(self):
        # ADO pipeline variables and shell command substitution both use `$(NAME)`; the
        # `$VAR` / `${VAR}` forms alone left every pipeline YAML excerpt flagged.
        for source in (
            b"SNOWFLAKE_" + b"PASSWORD: $(SNOWFLAKE_PASSWORD)",
            b"SNOWSQL_" + b"PWD=$(SNOWSQL_PWD)",
            b"api_" + b"key" + b": $(apiKey)",
        ):
            with self.subTest(source=source):
                self.assertIsNone(module.secret_kind(source))

    def test_doc_wrapped_reference_is_not_a_credential(self):
        # Markdown and code excerpts wrap the value in backticks, quotes or braces without
        # changing it. A literal cannot acquire a reference shape by losing wrappers.
        for source in (
            b"- Env var: `SNOWSQL_" + b"PWD: $(SNOWSQL_PWD)`",
            b'password' + b'={$sqlPassword}"`',
            b"pass" + b"word=`${DB_PASSWORD}`",
        ):
            with self.subTest(source=source):
                self.assertIsNone(module.secret_kind(source))

    def test_command_substitution_with_arguments_is_not_a_credential(self):
        # The unquoted branch cut the value at the first space, so an argument-bearing
        # substitution only ever reached the matcher as a `$(az` fragment.
        for source in (
            b"$pass" + b"word = $(az keyvault secret show --query value -o tsv)",
            b"$pass" + b"word = (az keyvault secret show `",
            b"pass" + b"word=$(aws secretsmanager get-secret-value --secret-id db)",
        ):
            with self.subTest(source=source):
                self.assertIsNone(module.secret_kind(source))

    def test_embedded_command_substitution_is_not_a_credential(self):
        # A value that splices command output into a larger string is generated at run time,
        # so the surrounding literal text cannot make it a hardcoded credential. The
        # full-match forms above only cover a value that IS the substitution.
        for source in (
            b"SQL_TEST_PASS" + b'WORD="Sql-$(openssl rand -hex 16)-Aa1!"',
            b"pass" + b'word="$(cat /run/secrets/db).suffix"',
            b"client_" + b"secret" + b"=prefix-$(vault read -field=value secret/app)",
        ):
            with self.subTest(source=source):
                self.assertIsNone(module.secret_kind(source))

    def test_empty_or_numeric_substitution_does_not_launder_a_literal(self):
        # `$()` names no command and `$(1)` is a capture reference, so neither proves the
        # value is generated; the literal around them must stay flagged.
        for source in (
            b"pass" + b"word=abcdefgh12345678$()",
            b"client_" + b"secret" + b"=abcdefgh12345678$(1)",
        ):
            with self.subTest(source=source):
                self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_embedded_substitution_does_not_mask_a_later_secret(self):
        source = (
            b"SQL_TEST_PASS" + b'WORD="Sql-$(openssl rand -hex 16)-Aa1!"\n'
            + b"client_secret"
            + b"=abcdefgh12345678\n"
        )
        self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_connection_string_reference_pair_is_not_a_credential(self):
        # The value of a `;`-delimited pair ends at the `;`. Without that cut the span ran on
        # into `Encrypt=false...`, so a referenced password never matched the bare shape.
        for source in (
            b"export CONN=" + b'"Server=db,1433;Pass' + b"word" + b"=${SQL_PASSWORD};Encrypt=false\"",
            b"Pass" + b"word" + b"=$(vault read -field=value secret/db);Encrypt=false",
        ):
            with self.subTest(source=source):
                self.assertIsNone(module.secret_kind(source))

    def test_literal_in_a_connection_string_pair_stays_flagged(self):
        # Narrowing the span must not launder a literal that sits before the `;`.
        source = b"Pass" + b"word" + b"=abcdefgh12345678;Encrypt=false"
        self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_parenthesised_literal_is_still_flagged(self):
        # Bare parens are weak evidence: without a command word plus an argument they must
        # not launder a literal.
        for source in (
            b"pass" + b"word = (azurePassword123XY)",
            b"pass" + b'word = "(az)"',
            b"client_" + b"secret" + b" = (abcdefgh12345678)",
        ):
            with self.subTest(source=source):
                self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_angle_placeholder_is_not_a_credential(self):
        for source in (
            b'"CacheRefresh' + b'Token": "<cache-refresh-token-value>"',
            b"pass" + b"word=<your-password-here>",
        ):
            with self.subTest(source=source):
                self.assertIsNone(module.secret_kind(source))

    def test_angle_placeholder_does_not_mask_a_later_secret(self):
        source = (
            b'"CacheRefresh' + b'Token": "<cache-refresh-token-value>"\n'
            + b"client_secret"
            + b"=abcdefgh12345678\n"
        )
        self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_fail_closed_sentinels_are_not_angle_placeholders(self):
        # The angle-placeholder rule must not absolve the scanner's own unreadable-value
        # sentinels, which are themselves angle-wrapped.
        for reason in (b"<overlong-quoted-value>", b"<unterminated-quoted-value>"):
            with self.subTest(reason=reason):
                self.assertFalse(nase_secrets.reference_like(reason))
                self.assertFalse(nase_secrets.is_placeholder_match(b"pass" + b"word=" + reason))

    def test_bracket_redaction_marker_is_a_placeholder(self):
        # A redaction marker is what remains AFTER the secret is removed, so documentation
        # about redaction quotes it constantly. Both the bare form and the Markdown
        # code-span form must be recognised, including trailing sentence punctuation.
        for source in (
            b"pass" + b"word=[REDACTED]",
            b"pass" + b"word=`[REDACTED]`,",
            b"to" + b"ken=[JWT_REDACTED]",
            b"api_" + b"key=[REDACTED_VALUE]",
        ):
            with self.subTest(source=source):
                self.assertIsNone(module.secret_kind(source))

    def test_bracket_marker_rule_stays_narrow(self):
        # Only the marker shape is absolved. A bracketed literal, a lower-case lookalike, and
        # a marker with a real value appended are all still credential assignments.
        for source in (
            b"pass" + b"word=[NotAMarker_9182]",
            b"pass" + b"word=[redacted_abcdefgh12345678]",
            b"pass" + b"word=[REDACTED]abcdefgh12345678",
        ):
            with self.subTest(source=source):
                self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_bracket_marker_does_not_mask_a_later_secret(self):
        source = b"pass" + b"word=[REDACTED]\n" + b"client_secret" + b"=abcdefgh12345678"
        self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_escaped_newline_ends_an_unquoted_value(self):
        # A JSONL record stores its newlines as the two characters `\n`, so the real-newline
        # cut never fired and the unquoted value swallowed the rest of the record. That made
        # an already-redacted value unrecognisable. The escape is a line break too.
        for source in (
            b"_auth" + b"To" + b"ken=[REDACTED_SECRET]}\\n" + b"registry=https://npm.pkg.github.com/",
            b"_auth" + b"To" + b"ken=[REDACTED_SECRET]\\n" + b"always-auth=true",
        ):
            with self.subTest(source=source):
                self.assertIsNone(module.secret_kind(source))

    def test_escaped_newline_does_not_absolve_a_real_value(self):
        # Cutting the span is only safe because a literal before the escape is still matched.
        for source in (
            b"pass" + b"word=abcdefgh12345678\\nnext=1",
            b"pass" + b"word=[REDACTED]abcdefgh12345678\\nnext=1",
        ):
            with self.subTest(source=source):
                self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_fail_closed_sentinels_are_not_bracket_markers(self):
        # The marker rule widens the trim set; the unreadable-value sentinels must still
        # fail closed through it.
        for reason in (b"<overlong-quoted-value>", b"<unterminated-quoted-value>"):
            with self.subTest(reason=reason):
                self.assertFalse(nase_secrets.is_placeholder_match(b"pass" + b"word=" + reason))

    def test_url_credential_position_reference_is_not_a_credential(self):
        # `git clone https://x-access-token:${PAT}@github.com/owner/repo.git` — the value the
        # scanner sees is the reference plus the URL authority and path, so no fullmatch
        # reference rule covers it. Real pipelines keep this line permanently.
        for source in (
            b'"https://x-access-' + b"token:${GITHUB_PAT}@github.com/${REPO_OWNER}/${REPO_NAME}.git\"",
            b"x-access-" + b"token:$GITHUB_PAT@github.com/owner/repo.git",
            b"access_" + b"token:$(SYSTEM_TOKEN)@dev.azure.com/org/project",
        ):
            with self.subTest(source=source):
                self.assertIsNone(module.secret_kind(source))

    def test_url_credential_position_literal_is_still_flagged(self):
        # The rule requires the reference to START the value. A pasted literal in the same
        # position has no leading reference, and a real token after the `@` is still caught
        # by the known-token pattern.
        self.assertEqual(
            module.secret_kind(b"x-access-" + b"token:abc123secretvalue@github.com/owner/repo.git"),
            "credential-assignment",
        )
        self.assertEqual(
            module.secret_kind(
                b"x-access-" + b"token:${PAT}@github.com/o/" + b"ghp_" + b"a" * 22 + b".git"
            ),
            "known-token",
        )

    def test_prose_shaped_values_are_not_credentials(self):
        # Markdown running text produces incidental `key=` shapes. Each of these values is
        # provably not a credential: no alphanumerics at all, a bare length, or a format
        # placeholder.
        for source in (
            b"contains a bearer token / `Pass" + b"word=...` / api key",
            b"D-SaaS pushed back (Jay: " + b"secret=32 chars)",
            b"printf 'client_secret" + b": %s\n'",
        ):
            with self.subTest(source=source):
                self.assertIsNone(module.secret_kind(source))

    def test_prose_shapes_do_not_launder_real_values(self):
        # The narrowing above must stay narrow: anything with alphanumerics, anything longer
        # than a length, and anything past the conversion character is still a literal.
        for source in (
            b"password" + b"=abcdefgh12345678",
            b"password" + b"=12345",
            b"password" + b"=%secretvalue123",
            b"client_secret" + b"=...abcdefgh12345678",
        ):
            with self.subTest(source=source):
                self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_call_expression_values_are_not_credentials(self):
        # Prose quoting a code line is the common source: the daily log that reported
        # `secret = find_one(...)` failed the workspace scan before this rule.
        for source in (
            b"fails closed on a `client_" + b"secret" + b" = find_one(...)` line",
            b"pass" + b"word = fetch()",
            b"api_" + b"key" + b"=lookup.api_key(...)",
        ):
            with self.subTest(source=source):
                self.assertIsNone(module.secret_kind(source))

    def test_snake_case_retrieval_calls_with_arguments_are_not_credentials(self):
        # Real code, not just prose: a product repo's Helm render-check workflow assigns a
        # `find_one(docs, "ExternalSecret", name)` lookup to a variable named after the
        # resource kind, which blocked every FSD run that touched that file. A retrieval
        # returns what the store held, so the literals in its argument list are selectors,
        # not the value.
        for source in (
            b"secret" + b' = find_one(docs, "ExternalSecret", name)',
            b"api_" + b"key" + b' = load_config(path, "prod")',
            b"client_" + b"secret" + b" = get_entry(store, 12)",
        ):
            with self.subTest(source=source):
                self.assertIsNone(module.secret_kind(source))

    def test_retrieval_call_rule_stays_narrow(self):
        # The verb has to lead and has to be lower snake_case, so a wrapper cannot use this
        # door to launder a pasted literal.
        for source in (
            b"client_" + b"secret" + b' = Find_One(docs, "hardcoded-canary-4831")',
            b"client_" + b"secret" + b' = findOne(docs, "hardcoded-canary-4831")',
            b"client_" + b"secret" + b' = unwrap_find(docs, "hardcoded-canary-4831")',
            b"client_" + b"secret" + b' = SecretStr("hardcoded-canary-4831")',
        ):
            with self.subTest(source=source):
                self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_call_expression_rule_stays_narrow(self):
        # An alphanumeric argument keeps the value flagged, so no call wrapper can launder a
        # pasted literal, and a trailing tail is not a call at all.
        for source in (
            b"client_" + b"secret" + b" = wrap(hardcoded-canary-4831)",
            b"pass" + b"word = wrap('hardcoded-canary-4831')",
            b"pass" + b"word = decrypt(letmein12)",
            b"api_" + b"key" + b" = fetch()extra",
        ):
            with self.subTest(source=source):
                self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_call_expression_does_not_mask_a_later_secret(self):
        source = (
            b"secret" + b" = find_one(...)\n"
            + b"client_secret" + b'="hardcoded-canary-4831"\n'
        )
        self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_dictionary_password_sample_is_still_flagged(self):
        # A short word+digits value carries no reference or placeholder shape. Accepting it
        # would blind the scanner to exactly the weak credentials it exists to catch.
        for source in (
            b"pass" + b"word=letmein12",
            b"pass" + b"word=trustno1",
        ):
            with self.subTest(source=source):
                self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_brace_interpolation_is_not_a_credential(self):
        # An f-string / format placeholder is substitution syntax: the value resolves at
        # run time, so what stands here is a template.
        field = b"pass" + b"word"
        opener, closer = b"{", b"}"
        for value in (
            opener + b"conn_dict['" + field.capitalize() + b"']" + closer,
            opener + b"cfg[" + b'"pw"' + b"]" + closer,
            opener + b"self." + field + closer,
            opener + b"settings.api_key" + closer,
            opener + field + closer,
        ):
            source = field + b"=" + value
            with self.subTest(source=source):
                self.assertIsNone(module.secret_kind(source))

    def test_connection_string_template_is_not_a_credential(self):
        # The exact shape that blocked an FSD bundle: one f-string whose every field is
        # interpolated, so no literal appears anywhere in it.
        field = b"pass" + b"word"
        opener, closer = b"{", b"}"

        def placeholder(name):
            return opener + b"conn_dict['" + name + b"']" + closer

        source = (
            b"conn_str = f"
            + b'"'
            + b"Server="
            + placeholder(b"Server")
            + b";UID="
            + placeholder(b"User Id")
            + b";"
            + b"PWD"
            + b"="
            + placeholder(field.capitalize())
            + b";Encrypt="
            + placeholder(b"Encrypt")
            + b'"'
        )
        self.assertIsNone(module.secret_kind(source))

    def test_brace_wrapper_cannot_launder_a_known_token(self):
        # SECRET_PATTERNS runs before the assignment branch, so a real token stays caught
        # whatever wraps it.
        source = b"PWD" + b"={" + b"ghp_" + b"A" * 24 + b"}"
        self.assertEqual(module.secret_kind(source), "known-token")

    def test_brace_interpolation_does_not_mask_a_later_secret(self):
        field = b"pass" + b"word"
        source = (
            field + b"={" + b"conn_dict['pw']" + b"}\n"
            + b"client_secret" + b'="hardcoded-canary-4831"\n'
        )
        self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_multiple_placeholders_in_one_value_stay_flagged(self):
        field = b"pass" + b"word"
        source = field + b"={a}{b}"
        self.assertEqual(module.secret_kind(source), "credential-assignment")

    def test_scanner_sources_do_not_trip_their_own_preflight(self):
        for path in (
            BUNDLE,
            ROOT / "tests/scripts/test-verify-bundle-secret-scan.sh",
            ROOT / "tests/hooks/test-stop-backup-safety.sh",
            ROOT / "tests/hooks/test-stop-backup-archive.sh",
            ROOT / "tests/hooks/test-stop-backup-locks.sh",
            ROOT / "tests/lib/test-stop-backup-safety-helpers.sh",
        ):
            with self.subTest(path=path):
                self.assertIsNone(module.secret_kind(path.read_bytes()))

    def test_self_contained_credential_lines(self):
        field = b"pass" + b"word"
        for line, expected in (
            (b"-----BEGIN " + b"PRIVATE KEY-----", False),
            (field + b' = "line-canary-4831" \\', False),
            (field + b' = "line-canary-4831', False),
            (field + b": login.secret,", True),
            (b"sec" + b'ret: "pw-123"', True),
        ):
            with self.subTest(line=line):
                self.assertIsNotNone(nase_secrets.secret_kind(line))
                self.assertIs(nase_secrets.credential_line_is_self_contained(line), expected)


class CandidateAllowlistTest(unittest.TestCase):
    """The allowlist reaches the candidate scan, and only the lines it names."""

    def build_repo(self, lines: list[bytes]) -> tuple[Path, str, bytes]:
        directory = tempfile.mkdtemp()
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", directory], check=False))
        repo = Path(directory)
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        source = repo / "cfg.py"
        source.write_bytes(b"\n".join(lines) + b"\n")
        subprocess.run(["git", "-C", str(repo), "add", "cfg.py"], check=True)
        tree_oid = subprocess.run(
            ["git", "-C", str(repo), "write-tree"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()
        return repo, tree_oid, source.read_bytes()

    def preflight(self, repo: Path, tree_oid: str, allowlist: set) -> None:
        module.secret_preflight(repo, tree_oid, ["cfg.py"], "task", {}, {}, allowlist)

    def test_acknowledged_line_no_longer_blocks_the_bundle(self):
        sanctioned = b"DEFAULT_" + b"PASSWORD" + b' = "legacy-canary-4831"'
        repo, tree_oid, _ = self.build_repo([b"import os", sanctioned])
        with self.assertRaises(SystemExit):
            self.preflight(repo, tree_oid, set())
        key = (hashlib.sha256(sanctioned).hexdigest(), "cfg.py")
        self.preflight(repo, tree_oid, {key})

    def test_acknowledgement_covers_only_its_own_line(self):
        sanctioned = b"DEFAULT_" + b"PASSWORD" + b' = "legacy-canary-4831"'
        later = b"client_" + b"secret" + b"=abcdefgh12345678"
        repo, tree_oid, _ = self.build_repo([sanctioned, b"import os", later])
        key = (hashlib.sha256(sanctioned).hexdigest(), "cfg.py")
        with self.assertRaises(SystemExit) as raised:
            self.preflight(repo, tree_oid, {key})
        self.assertIn("at line 3", str(raised.exception))

    def test_allowlist_is_keyed_on_the_exact_line_and_path(self):
        sanctioned = b"DEFAULT_" + b"PASSWORD" + b' = "legacy-canary-4831"'
        repo, tree_oid, _ = self.build_repo([sanctioned])
        for key in (
            (hashlib.sha256(sanctioned + b" ").hexdigest(), "cfg.py"),
            (hashlib.sha256(sanctioned).hexdigest(), "other.py"),
        ):
            with self.subTest(key=key), self.assertRaises(SystemExit):
                self.preflight(repo, tree_oid, {key})

    def test_malformed_allowlist_file_fails_closed(self):
        directory = tempfile.mkdtemp()
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", directory], check=False))
        path = Path(directory) / "allowlist"
        path.write_text("not-a-sha256  cfg.py\n", encoding="utf-8")
        with self.assertRaises(SystemExit):
            module.load_secret_scan_allowlist(str(path))
        with self.assertRaises(SystemExit):
            module.load_secret_scan_allowlist(str(path.parent / "absent"))
        self.assertEqual(module.load_secret_scan_allowlist(None), set())


class ContextAllowlistTest(unittest.TestCase):
    """A context file the reviewer asked for honors the same acknowledgements as the candidate scan."""

    SANCTIONED = b"DEFAULT_" + b"PASSWORD" + b' = "legacy-canary-4831"'

    def build_contexts(self, lines: list[bytes]) -> list[dict]:
        directory = tempfile.mkdtemp()
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", directory], check=False))
        repo = Path(directory)
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        (repo / "cfg.py").write_bytes(b"\n".join(lines) + b"\n")
        subprocess.run(["git", "-C", str(repo), "add", "cfg.py"], check=True)
        tree_oid = subprocess.run(
            ["git", "-C", str(repo), "write-tree"], check=True, capture_output=True, text=True
        ).stdout.strip()
        return module.resolve_contexts(
            repo, tree_oid, tree_oid, [{"tree": "CANDIDATE", "path": "cfg.py"}]
        )

    def key(self, line: bytes, path: str = "cfg.py") -> tuple[str, str]:
        return hashlib.sha256(line).hexdigest(), path

    def test_unacknowledged_context_secret_still_blocks_the_bundle(self):
        contexts = self.build_contexts([b"import os", self.SANCTIONED])
        with self.assertRaises(SystemExit):
            module.context_secret_preflight(contexts, set())

    def test_acknowledged_context_line_is_redacted_and_no_longer_blocks(self):
        contexts = self.build_contexts([b"import os", self.SANCTIONED, b"print(os.name)"])
        module.context_secret_preflight(contexts, {self.key(self.SANCTIONED)})
        content = contexts[0]["content"]
        self.assertIn("import os", content)
        self.assertIn("print(os.name)", content)
        self.assertIn("<redacted-line:", content)
        self.assertNotIn("legacy-canary-4831", content)

    def test_acknowledgement_covers_only_its_own_context_line(self):
        later = b"client_" + b"secret" + b"=abcdefgh12345678"
        contexts = self.build_contexts([self.SANCTIONED, b"import os", later])
        with self.assertRaises(SystemExit):
            module.context_secret_preflight(contexts, {self.key(self.SANCTIONED)})

    def test_context_allowlist_is_keyed_on_the_exact_line_and_path(self):
        for key in (self.key(self.SANCTIONED + b" "), self.key(self.SANCTIONED, "other.py")):
            contexts = self.build_contexts([self.SANCTIONED])
            with self.subTest(key=key), self.assertRaises(SystemExit):
                module.context_secret_preflight(contexts, {key})


class DiffOmissionGapTest(unittest.TestCase):
    """An acknowledged line unblocks the build and is embedded only as a redaction marker."""

    def build_bundle(self, allowlist_line: bytes | None) -> tuple[int, dict, str]:
        directory = tempfile.mkdtemp()
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", directory], check=False))
        repo = Path(directory) / "repo"
        repo.mkdir()
        def run(*args: str) -> None:
            subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True)

        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        run("config", "user.email", "test@example.com")
        run("config", "user.name", "Test")
        (repo / "cfg.py").write_bytes(b"import os\n")
        run("add", "cfg.py")
        run("commit", "-q", "-m", "init")
        sanctioned = b"DEFAULT_" + b"PASSWORD" + b' = "legacy-canary-4831"'
        (repo / "cfg.py").write_bytes(b"import os\n" + sanctioned + b"\n")
        command = [
            sys.executable,
            str(BUNDLE),
            "--repo",
            str(repo),
            "--base",
            "HEAD",
            "--task",
            "acknowledge the reviewed constant",
            "--output",
            str(Path(directory) / "bundle.md"),
        ]
        if allowlist_line is not None:
            allowlist = Path(directory) / "allowlist"
            digest = hashlib.sha256(allowlist_line).hexdigest()
            allowlist.write_text(f"{digest}  cfg.py  # reviewed\n", encoding="utf-8")
            command += ["--secret-scan-allowlist", str(allowlist)]
        completed = subprocess.run(command, capture_output=True, text=True)
        bundle_path = Path(directory) / "bundle.md"
        if completed.returncode != 0 or not bundle_path.is_file():
            return completed.returncode, {}, ""
        text = bundle_path.read_text(encoding="utf-8")
        head = text.splitlines()[0]
        metadata = json.loads(head[len("<!-- fsd-artifact: ") : -len(" -->")])
        return completed.returncode, metadata, text

    def test_unacknowledged_candidate_secret_still_blocks_the_bundle(self):
        returncode, _, _ = self.build_bundle(None)
        self.assertNotEqual(returncode, 0)

    def test_acknowledged_candidate_line_is_embedded_redacted(self):
        sanctioned = b"DEFAULT_" + b"PASSWORD" + b' = "legacy-canary-4831"'
        returncode, metadata, text = self.build_bundle(sanctioned)
        self.assertEqual(returncode, 0)
        self.assertNotIn("## Full Diff Omitted", text)
        self.assertEqual(metadata["evidence_gaps"], [])
        self.assertIn(" import os", text)
        self.assertIn(f"+<redacted-line:{hashlib.sha256(sanctioned).hexdigest()[:12]}>", text)
        self.assertNotIn("legacy-canary-4831", text)


class AcknowledgedLineTest(unittest.TestCase):
    """A path whose every credential-shaped line is acknowledged and self-contained loses its gap.

    A deletion is listed without a diff; any other change embeds its diff with each
    acknowledged line replaced by a marker.
    """

    MODES = {"full": (), "sample": ("--max-full-diff-lines", "0")}
    FIELD = b"PASS" + b"WORD"
    UNINDENTED = b"DEFAULT_" + FIELD + b' = "removal-canary-4831"'
    INDENTED = b"    ADMIN_" + FIELD + b' = "removal-canary-9962"'
    BEARER = b"Authorization: " + b"Bearer " + b"removal_canary_17a2"
    SECTION = "## Acknowledged Removals"

    def fresh_repo(self) -> None:
        directory = tempfile.mkdtemp()
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", directory], check=False))
        self.root = Path(directory)
        self.repo = self.root / "repo"
        subprocess.run(["git", "init", "-q", str(self.repo)], check=True)
        self.git("config", "user.email", "test@example.com")
        self.git("config", "user.name", "Test")
        self.git("config", "core.autocrlf", "false")

    def git(self, *args: str) -> str:
        return subprocess.run(
            ["git", "-C", str(self.repo), *args], check=True, capture_output=True, text=True
        ).stdout.strip()

    def write(self, path: str, *lines: bytes) -> None:
        target = self.repo / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(b"".join(line + b"\n" for line in lines))

    def commit(self) -> None:
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "base")

    def base_with_fixture(self, *lines: bytes) -> None:
        self.fresh_repo()
        self.write("fixture.sh", *lines)
        self.write("other.txt", b"one")
        self.commit()

    def build(
        self, acknowledged: list[tuple[bytes, str]] | None, mode: str, *extra: str
    ) -> tuple[subprocess.CompletedProcess, dict, str]:
        output = self.root / "bundle.md"
        output.unlink(missing_ok=True)
        command = [
            sys.executable, str(BUNDLE), "--repo", str(self.repo), "--base", "HEAD",
            "--task", "remove the fixture", "--output", str(output),
            *self.MODES[mode], *extra,
        ]
        if acknowledged is not None:
            allowlist = self.root / "allowlist"
            allowlist.write_text(
                "".join(
                    f"{hashlib.sha256(line).hexdigest()}  {path}  # fake\n"
                    for line, path in acknowledged
                ),
                encoding="utf-8",
            )
            command += ["--secret-scan-allowlist", str(allowlist)]
        completed = subprocess.run(command, capture_output=True, text=True)
        self.assertNotIn("canary", completed.stderr)
        if not output.is_file():
            return completed, {}, ""
        self.assertEqual(completed.returncode, 0, completed.stderr)
        text = output.read_text(encoding="utf-8")
        self.assertNotIn("canary", text)
        head = text.splitlines()[0]
        metadata = json.loads(head[len("<!-- fsd-artifact: ") : -len(" -->")])
        return completed, metadata, text

    def gap(self, path: str = "fixture.sh", tree: str = "BASE") -> dict:
        return {"path": path, "reason": "credential_like_diff_omitted", "tree": tree}

    def marker(self, line: bytes) -> str:
        return f"<redacted-line:{hashlib.sha256(line).hexdigest()[:12]}>"

    def assert_embedded(self, acknowledged: list[tuple[bytes, str]], *expected: str) -> None:
        for mode in self.MODES:
            with self.subTest(mode=mode):
                _, metadata, text = self.build(acknowledged, mode)
                self.assertEqual(metadata["evidence_gaps"], [])
                self.assertNotIn("## Full Diff Omitted", text)
                for fragment in expected:
                    self.assertIn(fragment, text)

    def assert_gap_stays(
        self, acknowledged: list[tuple[bytes, str]] | None, expected: dict | None = None
    ) -> None:
        for mode in self.MODES:
            with self.subTest(mode=mode):
                completed, metadata, text = self.build(acknowledged, mode)
                self.assertEqual(completed.returncode, 0, completed.stderr)
                self.assertNotIn(self.SECTION, text)
                self.assertIn(expected or self.gap(), metadata["evidence_gaps"])

    def test_every_fully_acknowledged_removal_is_declared_without_a_gap(self):
        self.base_with_fixture(b"#!/bin/sh", self.UNINDENTED, self.INDENTED)
        self.write("second.sh", self.BEARER)
        self.commit()
        (self.repo / "fixture.sh").unlink()
        (self.repo / "second.sh").unlink()
        self.write("other.txt", b"two")
        acknowledged = [
            (self.UNINDENTED, "fixture.sh"),
            (self.INDENTED, "fixture.sh"),
            (self.BEARER, "second.sh"),
        ]
        for mode in self.MODES:
            with self.subTest(mode=mode):
                _, metadata, text = self.build(acknowledged, mode)
                self.assertEqual(metadata["evidence_gaps"], [])
                section = text.split(self.SECTION, 1)[1].split("```json\n", 1)[1].split("\n```", 1)[0]
                records = {item["path"]: item for item in json.loads(section)}
                self.assertEqual(set(records), {"fixture.sh", "second.sh"})
                self.assertEqual(records["fixture.sh"]["acknowledged_line_count"], 2)
                self.assertEqual(
                    records["fixture.sh"]["base_blob_oid"],
                    self.git("rev-parse", "HEAD:fixture.sh"),
                )
                self.assertIn("-one\n+two", text)
                self.assertNotIn("#!/bin/sh", text)

    def test_no_line_of_a_qualifying_removal_is_embedded(self):
        self.base_with_fixture(b"keep-out-of-bundle", self.UNINDENTED)
        (self.repo / "fixture.sh").unlink()
        for mode in self.MODES:
            with self.subTest(mode=mode):
                _, metadata, text = self.build([(self.UNINDENTED, "fixture.sh")], mode)
                self.assertEqual(metadata["evidence_gaps"], [])
                self.assertIn(self.SECTION, text)
                self.assertNotIn("keep-out-of-bundle", text)

    def test_removal_without_a_complete_acknowledgement_keeps_its_gap(self):
        self.base_with_fixture(self.UNINDENTED, self.INDENTED)
        (self.repo / "fixture.sh").unlink()
        for acknowledged in (
            None,
            [],
            [(self.INDENTED, "fixture.sh")],
            [(self.UNINDENTED, "other.txt"), (self.INDENTED, "other.txt")],
            [(self.UNINDENTED + b" ", "fixture.sh"), (self.INDENTED, "fixture.sh")],
        ):
            with self.subTest(acknowledged=acknowledged):
                self.assert_gap_stays(acknowledged)

    def test_every_hit_needs_its_own_acknowledgement(self):
        self.base_with_fixture(self.INDENTED, b"x", self.BEARER)
        (self.repo / "fixture.sh").unlink()
        self.assert_gap_stays([(self.BEARER, "fixture.sh")])

    def test_hit_spanning_lines_keeps_the_gap(self):
        spanning = (b"    Authorization:", b"    Bearer " + b"removal_canary_55c1")
        self.base_with_fixture(*spanning, self.INDENTED)
        (self.repo / "fixture.sh").unlink()
        self.assert_gap_stays([(self.INDENTED, "fixture.sh")])

    def test_removal_past_the_acknowledgement_budget_keeps_the_gap(self):
        lines = [
            b"    KEY_%d_" % number + self.FIELD + b' = "removal-canary-%04d"' % number
            for number in range(module.ALLOWLIST_MAX_SKIPS + 1)
        ]
        self.base_with_fixture(*lines)
        (self.repo / "fixture.sh").unlink()
        self.assert_gap_stays([(line, "fixture.sh") for line in lines])

    def test_removal_larger_than_a_context_item_keeps_the_gap(self):
        self.base_with_fixture(self.INDENTED, b"filler " * (module.ITEM_LIMIT // 7 + 1))
        (self.repo / "fixture.sh").unlink()
        self.assert_gap_stays([(self.INDENTED, "fixture.sh")])

    def test_added_path_with_an_acknowledged_line_embeds_its_redacted_diff(self):
        self.base_with_fixture(b"x")
        self.write("added.sh", b"visible-added-line", self.INDENTED)
        self.assert_embedded(
            [(self.INDENTED, "added.sh")], "+visible-added-line", "+" + self.marker(self.INDENTED)
        )

    def test_modified_path_with_acknowledged_lines_embeds_its_redacted_diff(self):
        for base, candidate, expected in (
            ((b"x", self.INDENTED), (b"x",), "-" + self.marker(self.INDENTED)),
            ((self.INDENTED, b"old"), (self.INDENTED, b"new"), " " + self.marker(self.INDENTED)),
        ):
            with self.subTest(base=base):
                self.base_with_fixture(*base)
                self.write("fixture.sh", *candidate)
                self.assert_embedded([(self.INDENTED, "fixture.sh")], expected)

    def test_line_acknowledged_for_another_path_keeps_its_gap(self):
        self.base_with_fixture(b"x", self.INDENTED)
        self.write("fixture.sh", b"x")
        self.assert_gap_stays([(self.INDENTED, "other.txt")])

    def test_line_that_is_not_self_contained_keeps_its_gap(self):
        continued = self.INDENTED + b" \\"
        pem_header = b"-----BEGIN " + b"PRIVATE KEY-----"
        for lines, acknowledged in (
            ((continued, b'    "continued-canary-5521"'), continued),
            ((pem_header, b"key-body-canary-5521"), pem_header),
        ):
            with self.subTest(acknowledged=acknowledged):
                self.base_with_fixture(b"x")
                self.write("added.sh", *lines)
                self.assert_gap_stays(
                    [(acknowledged, "added.sh")], self.gap("added.sh", "CANDIDATE")
                )

    def test_modified_hit_spanning_lines_keeps_the_gap(self):
        # Each removed line passes on its own; only the blanked base blob shows the hit.
        self.base_with_fixture(b"    Authorization:", b"    Bearer " + b"modified_canary_55c1", self.INDENTED)
        self.write("fixture.sh", b"x")
        self.assert_gap_stays([(self.INDENTED, "fixture.sh")])

    def test_spanning_hit_beside_a_clean_diff_keeps_its_gap(self):
        # The two base lines hit only together, so the per-path diff scan misses them;
        # the blob check must still keep the diff out.
        self.base_with_fixture(self.INDENTED)
        self.write(
            "config.sh", b"    Authorization:", b"    Bearer " + b"modified_canary_55c1", b"old"
        )
        self.commit()
        (self.repo / "fixture.sh").unlink()
        self.write("config.sh", b"new")
        for mode in self.MODES:
            with self.subTest(mode=mode):
                _, metadata, text = self.build([(self.INDENTED, "fixture.sh")], mode)
                self.assertIn(self.gap("config.sh", "BASE"), metadata["evidence_gaps"])
                self.assertIn(self.SECTION, text)

    def test_added_path_beside_a_removal_embeds_its_redacted_diff(self):
        self.base_with_fixture(self.INDENTED)
        (self.repo / "fixture.sh").unlink()
        self.write("added.sh", self.BEARER)
        acknowledged = [(self.INDENTED, "fixture.sh"), (self.BEARER, "added.sh")]
        for mode in self.MODES:
            with self.subTest(mode=mode):
                _, metadata, text = self.build(acknowledged, mode)
                self.assertIn(self.SECTION, text)
                self.assertEqual(metadata["evidence_gaps"], [])
                self.assertIn("+" + self.marker(self.BEARER), text)

    def test_renamed_path_embeds_its_redacted_diff(self):
        filler = [b"filler %d" % number for number in range(30)]
        self.base_with_fixture(*filler, self.INDENTED)
        (self.repo / "fixture.sh").unlink()
        self.write("renamed.sh", *filler, b"replacement")
        self.git("config", "diff.renames", "false")
        self.assert_embedded(
            [(self.INDENTED, "fixture.sh")], "+replacement", "-" + self.marker(self.INDENTED)
        )

    def test_file_replaced_by_a_directory_keeps_its_gap(self):
        self.base_with_fixture(self.INDENTED)
        (self.repo / "fixture.sh").unlink()
        self.write("fixture.sh/child.txt", b"child")
        # The candidate has a tree at the path, which the bundle already declares missing.
        self.assert_gap_stays(
            [(self.INDENTED, "fixture.sh")],
            {"path": "fixture.sh", "reason": "missing_blob", "tree": "CANDIDATE"},
        )

    def test_rename_onto_a_directory_does_not_carry_the_removal_inside_it(self):
        filler = [b"filler %d" % number for number in range(30)]
        for line in (self.UNINDENTED, self.INDENTED):
            self.fresh_repo()
            self.write("nested/fixture.sh", line)
            self.write("moved", *filler)
            self.commit()
            (self.repo / "nested/fixture.sh").unlink()
            (self.repo / "nested").rmdir()
            (self.repo / "moved").unlink()
            self.write("nested", *filler, b"replacement-content")
            for mode in self.MODES:
                with self.subTest(line=line, mode=mode):
                    _, metadata, text = self.build([(line, "nested/fixture.sh")], mode)
                    self.assertEqual(metadata["evidence_gaps"], [])
                    self.assertIn(self.SECTION, text)
                    self.assertIn("+replacement-content", text)

    def test_file_replaced_by_a_symlink_keeps_its_gap(self):
        self.base_with_fixture(self.INDENTED)
        (self.repo / "fixture.sh").unlink()
        try:
            (self.repo / "fixture.sh").symlink_to("other.txt")
        except OSError as exc:
            self.skipTest(f"symlinks unavailable: {exc}")
        self.git("config", "core.symlinks", "true")
        self.assert_gap_stays([(self.INDENTED, "fixture.sh")])

    def test_credential_shaped_path_name_keeps_its_gaps(self):
        name = "ADMIN_" + "PASS" + "WORD=name_canary_17a2.sh"
        self.fresh_repo()
        self.write(name, self.INDENTED)
        self.commit()
        (self.repo / name).unlink()
        for mode in self.MODES:
            with self.subTest(mode=mode):
                _, metadata, text = self.build([(self.INDENTED, name)], mode)
                self.assertNotIn(self.SECTION, text)
                self.assertEqual(
                    {item["reason"] for item in metadata["evidence_gaps"]},
                    {"credential_like_path_redacted", "credential_like_diff_omitted"},
                )

    def test_unsafe_unchanged_line_elsewhere_switches_to_per_path_diffs(self):
        self.base_with_fixture(self.INDENTED)
        filler = [b"filler %d" % number for number in range(30)]
        self.write("config.sh", self.UNINDENTED, *filler, b"old")
        self.commit()
        (self.repo / "fixture.sh").unlink()
        self.write("config.sh", self.UNINDENTED, *filler, b"new")
        acknowledged = [(self.INDENTED, "fixture.sh"), (self.UNINDENTED, "config.sh")]
        _, metadata, text = self.build(acknowledged, "full")
        self.assertIn("## Large Diff Sample", text)
        self.assertIn(self.SECTION, text)
        self.assertIn("-old\n+new", text)
        self.assertEqual(metadata["evidence_gaps"], [])
        # Too many paths for the per-path layout keeps the whole full diff withheld.
        _, metadata, text = self.build(acknowledged, "full", "--max-files", "1")
        self.assertIn("## Full Diff Omitted", text)
        self.assertNotIn(self.SECTION, text)
        self.assertIn(self.gap(), metadata["evidence_gaps"])
        self.assertIn(self.gap("config.sh", "CANDIDATE"), metadata["evidence_gaps"])

    def test_unacknowledged_candidate_hit_still_stops_the_bundle(self):
        self.base_with_fixture(self.INDENTED)
        (self.repo / "fixture.sh").unlink()
        self.write("added.sh", self.BEARER)
        for mode in self.MODES:
            with self.subTest(mode=mode):
                completed, _, text = self.build([(self.INDENTED, "fixture.sh")], mode)
                self.assertNotEqual(completed.returncode, 0)
                self.assertIn("CANDIDATE:added.sh at line 1", completed.stderr)
                self.assertEqual(text, "")

    def test_requested_base_context_shows_the_removed_file_redacted(self):
        self.base_with_fixture(b"visible-context-line", self.UNINDENTED)
        (self.repo / "fixture.sh").unlink()
        acknowledged = [(self.UNINDENTED, "fixture.sh")]
        _, metadata, _ = self.build(acknowledged, "full")
        request = self.root / "request.json"
        request.write_text(
            json.dumps(
                {
                    "base_oid": metadata["base_oid"],
                    "candidate_tree_oid": metadata["candidate_tree_oid"],
                    "contract_inventory_sha256": metadata["contract_inventory_sha256"],
                    "context_requests": [{"tree": "BASE", "path": "fixture.sh"}],
                }
            ),
            encoding="utf-8",
        )
        _, metadata, text = self.build(
            acknowledged, "full", "--context-request-file", str(request)
        )
        self.assertIn("visible-context-line", text)
        self.assertIn("<redacted-line:", text)
        self.assertEqual(metadata["evidence_gaps"], [])

    def test_final_scan_still_covers_the_removal_section(self):
        self.base_with_fixture(self.INDENTED)
        (self.repo / "fixture.sh").unlink()
        args = module.build_parser().parse_args(
            ["--repo", str(self.repo), "--base", "HEAD", "--task", "t"]
        )
        metadata, data = module.build_artifact(args)
        leaked = {"fixture.sh": {"path": self.BEARER.decode()}}
        with mock.patch.object(module, "acknowledged_removals", return_value=(leaked, [])):
            with self.assertRaises(SystemExit) as raised:
                module.build_bundle(args, metadata, data)
        self.assertIn("assembled bundle", str(raised.exception))
        self.assertNotIn("canary", str(raised.exception))


class RepoShapeTest(unittest.TestCase):
    def make_repo(self) -> Path:
        directory = tempfile.mkdtemp()
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", directory], check=False))
        repo = Path(directory) / "repo"
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        for key, value in (("user.email", "test@example.com"), ("user.name", "Test")):
            subprocess.run(["git", "-C", str(repo), "config", key, value], check=True)
        (repo / "sub").mkdir()
        (repo / "sub" / "a.txt").write_text("one\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)
        subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "init"], check=True)
        return repo

    def test_subdirectory_repo_is_refused(self):
        repo = self.make_repo()
        (repo / "sub" / "a.txt").write_text("two\n", encoding="utf-8")
        completed = subprocess.run(
            [sys.executable, str(BUNDLE), "--repo", str(repo / "sub"), "--base", "HEAD",
             "--candidate-tree-only"],
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(completed.returncode, 0)
        self.assertIn("repository root", completed.stderr)

    def test_repo_root_is_accepted(self):
        repo = self.make_repo()
        completed = subprocess.run(
            [sys.executable, str(BUNDLE), "--repo", str(repo), "--base", "HEAD",
             "--candidate-tree-only"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)

    def test_diff_cut_inside_a_multibyte_char_keeps_the_diff(self):
        repo = self.make_repo()
        git_base = subprocess.run(
            ["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True, check=True
        ).stdout.strip()
        # Two bodies of 2-byte characters; one of them puts the 64 KiB cut mid-character.
        seen_cut = False
        for prefix in ("", "x"):
            (repo / "sub" / "a.txt").write_text(prefix + "é" * 40000, encoding="utf-8")
            _, tree_oid = module.candidate_tree(repo)
            text, omitted = module.limited_diff(repo, git_base, tree_oid, "sub/a.txt", "sub/a.txt")
            self.assertFalse(omitted)
            self.assertNotIn("non-UTF-8", text)
            self.assertIn("diff truncated at 64 KiB", text)
            self.assertIn("é", text)
            seen_cut = True
        self.assertTrue(seen_cut)


unittest.main(verbosity=1)
PY
