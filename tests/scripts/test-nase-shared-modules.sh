#!/usr/bin/env bash
# Regression tests for .claude/scripts/nase_git.py, nase_fs.py, nase_gh.py and
# nase_time.py
#
# These modules hold the single copy of a policy every consumer depends on. What has
# to hold: every git call is bounded and a timeout is distinguishable from a failure; the
# environment is merged rather than replaced; a streaming read always reaps its process;
# the durable write is actually durable and leaves nothing behind; a failed `gh`
# read is classified the same way for every caller; and an instant is never silently
# compared against a calendar day.
#
# Run from repo root:  bash tests/scripts/test-nase-shared-modules.sh

set -uo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT" || exit 1
source "$ROOT/tests/lib/platform.sh"
# shellcheck source=tests/lib/fake-cli.sh
source "$ROOT/tests/lib/fake-cli.sh"

pass=0
fail=0

ok() {
  printf 'PASS  %s\n' "$1"
  pass=$((pass + 1))
}

bad() {
  printf 'FAIL  %s%s\n' "$1" "${2:+: $2}" >&2
  fail=$((fail + 1))
}

# Each case is a python program that prints nothing and exits 0, or raises.
run_case() {
  local name="$1" program="$2"
  local err
  if err=$(python3 -c "$program" 2>&1); then
    ok "$name"
  else
    bad "$name" "$(printf '%s' "$err" | tail -3 | tr '\n' ' ')"
  fi
}

PRELUDE='
import pathlib, sys
sys.path.insert(0, str(pathlib.Path("'"$ROOT"'") / ".claude" / "scripts"))
import nase_git, nase_fs, nase_gh, nase_time

def set_tz(olson, posix):
    # time.tzset does not exist on native Windows. There the C runtime reads a POSIX-style
    # TZ ("XXX-13" is UTC+13) and must be told to re-read it. The CRT accepts no more than
    # +13 east, so the Kiritimati (+14) case uses +13 and the Niue (-11) case uses -12, which
    # keeps the 25 hour gap.
    import os, time
    if hasattr(time, "tzset"):
        os.environ["TZ"] = olson
        time.tzset()
    else:
        import ctypes
        os.environ["TZ"] = posix
        ctypes.CDLL("ucrtbase")._tzset()

def use_stub(name):
    import os
    stub = os.path.join(os.environ["NASE_STUBS"], name)
    os.environ["PATH"] = stub + os.pathsep + os.environ["PATH"]
'

# Stub programs, one directory each, put on PATH by use_stub.
STUB=$(mktemp -d)
trap 'rm -rf "$STUB"' EXIT
export NASE_STUBS="$STUB"

# The git stubs are Python so that each is the very process a timeout or a kill has to
# end: a shell stub leaves a child holding the pipes on Windows.
git_stub() {
  mkdir -p "$STUB/$1"
  { printf '#!/usr/bin/env python3\n'; cat; } > "$STUB/$1/git"
  fake_cli_exact "$STUB/$1/git"
}

git_stub env <<'PY'
import os
names = ("NASE_PROBE_AMBIENT", "NASE_PROBE_MERGED")
print("ambient=%s merged=%s" % tuple(os.environ.get(name, "") for name in names))
PY
git_stub hung <<'PY'
import time
time.sleep(60)
PY
git_stub sleeper <<'PY'
import os, pathlib, time
pathlib.Path(os.environ["NASE_STUBS"], "sleeper-started").touch()
time.sleep(60)
PY
git_stub noisy <<'PY'
import sys
sys.stderr.buffer.write(bytes(1048576))
sys.stderr.flush()
sys.stdout.write("done")
PY
mkdir -p "$STUB/wrapper"
printf '#!/usr/bin/env bash\necho "stub $1"\n' > "$STUB/wrapper/gh"
fake_cli "$STUB/wrapper/gh"

# --- nase_git.run ---------------------------------------------------------

run_case "run returns captured stdout as bytes by default" "$PRELUDE"'
out = nase_git.run("rev-parse", "--show-toplevel", repo=".")
assert out.returncode == 0, out
assert isinstance(out.stdout, bytes), type(out.stdout)
'

run_case "run(text=True) returns str" "$PRELUDE"'
out = nase_git.run("rev-parse", "--show-toplevel", repo=".", text=True)
assert isinstance(out.stdout, str), type(out.stdout)
'

run_case "a failing command returns non-zero without raising" "$PRELUDE"'
out = nase_git.run("cat-file", "blob", "0" * 40, repo=".")
assert out.returncode != 0, out
assert out.stderr, "stderr must be captured, not discarded"
'

run_case "check=True raises CalledProcessError on failure" "$PRELUDE"'
import subprocess
try:
    nase_git.run("cat-file", "blob", "0" * 40, repo=".", check=True)
except subprocess.CalledProcessError:
    pass
else:
    raise AssertionError("check=True did not raise")
'

run_case "run merges env over the ambient one instead of replacing it" "$PRELUDE"'
import os
# The child has to report its own environment. Checking the parents proves nothing: the
# parent keeps its variables whatever is passed down.
use_stub("env")
os.environ["NASE_PROBE_AMBIENT"] = "kept"
out = nase_git.run("anything", text=True, env={"NASE_PROBE_MERGED": "added"})
assert out.returncode == 0, out.stderr
assert "merged=added" in out.stdout, out.stdout
assert "ambient=kept" in out.stdout, out.stdout
'

run_case "repo=None runs against the ambient repository" "$PRELUDE"'
out = nase_git.run("rev-parse", "--is-inside-work-tree", text=True)
assert out.stdout.strip() == "true", out
'

# A stub git that never returns is the only honest way to test the bound.
run_case "a hung git raises GitTimeout, not TimeoutExpired" "$PRELUDE"'
import subprocess, time
use_stub("hung")
started = time.monotonic()
try:
    nase_git.run("status", timeout=1)
except nase_git.GitTimeout as exc:
    elapsed = time.monotonic() - started
    assert elapsed < 20, f"bound did not fire promptly: {elapsed}s"
    assert "status" in str(exc), str(exc)
    assert "1" in str(exc), str(exc)
    # A caller must not have to know that a timeout is also a TimeoutExpired.
    assert isinstance(exc, subprocess.SubprocessError)
    assert not isinstance(exc, subprocess.TimeoutExpired)
else:
    raise AssertionError("a 60s git under a 1s bound did not time out")
'

run_case "the default bound is a real number of seconds, not None" "$PRELUDE"'
import inspect
default = inspect.signature(nase_git.run).parameters["timeout"].default
assert isinstance(default, (int, float)) and default > 0, default
assert nase_git.GIT_NETWORK_TIMEOUT_SECONDS > nase_git.GIT_TIMEOUT_SECONDS
'

# --- nase_git.resolve_root ------------------------------------------------

run_case "an explicit root wins over the environment" "$PRELUDE"'
import os, tempfile, pathlib
os.environ["NASE_ROOT"] = "/tmp"
with tempfile.TemporaryDirectory() as tmp:
    assert nase_git.resolve_root(tmp) == pathlib.Path(tmp).resolve()
'

run_case "NASE_ROOT is used when no explicit root is given" "$PRELUDE"'
import os, tempfile, pathlib
with tempfile.TemporaryDirectory() as tmp:
    os.environ["NASE_ROOT"] = tmp
    assert nase_git.resolve_root() == pathlib.Path(tmp).resolve()
'

run_case "env_var=None ignores the ambient root and falls back to git" "$PRELUDE"'
import os, pathlib
os.environ["NASE_ROOT"] = "/tmp"
resolved = nase_git.resolve_root(env_var=None)
assert resolved == pathlib.Path("'"$ROOT"'").resolve(), resolved
'

run_case "outside a repository it falls back to the working directory" "$PRELUDE"'
import os, tempfile, pathlib
os.environ.pop("NASE_ROOT", None)
with tempfile.TemporaryDirectory() as tmp:
    # A temp dir is outside any repo only if no ancestor is one; /tmp is not.
    previous = os.getcwd()
    os.chdir(tmp)
    try:
        resolved = nase_git.resolve_root()
        assert resolved.is_dir(), resolved
    finally:
        # Windows cannot remove the working directory, so leave it before the cleanup.
        os.chdir(previous)
'

# --- nase_git.streaming ---------------------------------------------------

run_case "streaming yields stdout and reaps the process" "$PRELUDE"'
with nase_git.streaming("rev-parse", "--show-toplevel", repo=".") as process:
    assert process.stdout is not None
    data = process.stdout.read()
    assert data.strip(), data
    assert process.wait(timeout=nase_git.GIT_TIMEOUT_SECONDS) == 0
assert process.returncode is not None
'

run_case "streaming kills the process when the body raises" "$PRELUDE"'
import os, time
# A child that writes nothing and sleeps: closing its stdout gives it no SIGPIPE, so
# only the kill ends it. A git command that streams would exit on the closed pipe by
# itself and the case would pass with the kill removed.
use_stub("sleeper")
marker = os.path.join(os.environ["NASE_STUBS"], "sleeper-started")


class Boom(Exception):
    pass


try:
    with nase_git.streaming("anything", timeout=5) as process:
        # Without this the case also passes when the real git ran and had already exited.
        deadline = time.monotonic() + 30
        while not os.path.exists(marker):
            assert time.monotonic() < deadline, "the stub git never started"
            time.sleep(0.05)
        started = time.monotonic()
        raise Boom
except Boom:
    pass
elapsed = time.monotonic() - started
assert process.returncode is not None, "process was never reaped"
assert elapsed < 5, f"waited out the bound instead of killing: {elapsed}s"
'

run_case "streaming with a file for stderr does not deadlock on a large stderr" "$PRELUDE"'
import tempfile, time
# Writes 1 MiB to stderr before finishing stdout. Against a pipe this wedges: the
# writer blocks on a full stderr pipe while the reader is still draining stdout.
use_stub("noisy")
started = time.monotonic()
with tempfile.TemporaryFile() as sink:
    with nase_git.streaming("anything", stderr=sink, timeout=20) as process:
        assert process.stdout is not None
        out = process.stdout.read()
        code = process.wait(timeout=20)
    sink.seek(0)
    err = sink.read()
assert out == b"done", out
assert code == 0, code
assert len(err) == 1048576, len(err)
assert time.monotonic() - started < 20, "took the full bound; likely deadlocked"
'

# --- nase_git.launch_argv -------------------------------------------------

run_case "launch_argv leaves argv alone off Windows" "$PRELUDE"'
import os
os.name = "posix"
assert nase_git.launch_argv(["git", "a&b"]) == ["git", "a&b"]
'

# The Windows rules, driven by a stand-in lookup so every platform runs them.
run_case "launch_argv resolves a PATH match and refuses the unsafe ones" "$PRELUDE"'
import os


def resolved(argv, found):
    nase_git.shutil.which = lambda name: found
    return nase_git.launch_argv(argv)


wrapper = os.path.abspath("gh.CMD")
program = os.path.abspath("gh.exe")
os.name = "nt"
assert resolved(["gh", "pr", "view"], wrapper) == [wrapper, "pr", "view"]
assert resolved(["gh", "pr"], None) == ["gh", "pr"]
# A match in the current directory comes back relative.
assert resolved(["gh", "pr"], os.path.join(os.curdir, "gh.bat")) == ["gh", "pr"]
for arg in ("a&b", "a|b", "a<b", "x>y", "a^b", "%PATH%", "!x!", "say \"hi\"", "a\rb", "a\nb"):
    assert resolved(["gh", arg], wrapper) == ["gh", arg], arg
    assert resolved(["gh", arg], program) == [program, arg], arg
# The batch file path is read by cmd.exe too, so syntax in a directory name counts.
for directory in ("R&D", "a^b", "%TEMP%", "x!y"):
    unsafe = os.path.abspath(os.path.join(directory, "gh.cmd"))
    assert resolved(["gh", "pr"], unsafe) == ["gh", "pr"], directory
    assert resolved(["gh", "pr"], os.path.abspath(os.path.join(directory, "gh.exe"))) == [
        os.path.abspath(os.path.join(directory, "gh.exe")), "pr"], directory
'

run_case "run starts a gh that Windows could only start as a .cmd wrapper" "$PRELUDE"'
use_stub("wrapper")
done = nase_gh.run(["gh", "probe"])
assert done.stdout.strip() == "stub probe", done
'

# Meaningful on Windows, where the lookup also searches the current directory.
run_case "a git.cmd in the current directory does not replace git" "$PRELUDE"'
import os, tempfile
os.environ.pop("NoDefaultCurrentDirectoryInExePath", None)
with tempfile.TemporaryDirectory() as tmp:
    (pathlib.Path(tmp) / "git.cmd").write_text("@echo planted\n")
    previous = os.getcwd()
    os.chdir(tmp)
    try:
        out = nase_git.run("--version", text=True)
    finally:
        os.chdir(previous)
assert out.stdout.startswith("git version"), out
'

# --- nase_fs digests ------------------------------------------------------

run_case "sha256_bytes matches the published digest of the empty string" "$PRELUDE"'
assert nase_fs.sha256_bytes(b"") == (
    "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
)
'

run_case "sha256_file agrees with sha256_bytes on the same content" "$PRELUDE"'
import tempfile, pathlib, os
data = os.urandom(4096)
with tempfile.TemporaryDirectory() as tmp:
    path = pathlib.Path(tmp) / "blob"
    path.write_bytes(data)
    assert nase_fs.sha256_file(path) == nase_fs.sha256_bytes(data)
'

run_case "sha256_file handles a file larger than one read buffer" "$PRELUDE"'
import tempfile, pathlib
data = b"x" * (5 * 1024 * 1024)
with tempfile.TemporaryDirectory() as tmp:
    path = pathlib.Path(tmp) / "big"
    path.write_bytes(data)
    assert nase_fs.sha256_file(path) == nase_fs.sha256_bytes(data)
'

# --- nase_fs.atomic_write -------------------------------------------------

run_case "atomic_write creates missing parent directories" "$PRELUDE"'
import tempfile, pathlib
with tempfile.TemporaryDirectory() as tmp:
    path = pathlib.Path(tmp) / "a" / "b" / "c.json"
    nase_fs.atomic_write(path, b"payload")
    assert path.read_bytes() == b"payload"
'

run_case "atomic_write replaces existing content whole" "$PRELUDE"'
import tempfile, pathlib
with tempfile.TemporaryDirectory() as tmp:
    path = pathlib.Path(tmp) / "f"
    path.write_bytes(b"the old longer content")
    nase_fs.atomic_write(path, b"new")
    assert path.read_bytes() == b"new"
'

run_case "atomic_write leaves no temporary file behind on success" "$PRELUDE"'
import tempfile, pathlib
with tempfile.TemporaryDirectory() as tmp:
    directory = pathlib.Path(tmp)
    nase_fs.atomic_write(directory / "f", b"x")
    assert sorted(p.name for p in directory.iterdir()) == ["f"], list(directory.iterdir())
'

run_case "atomic_write leaves no temporary file behind when the write fails" "$PRELUDE"'
import tempfile, pathlib
with tempfile.TemporaryDirectory() as tmp:
    directory = pathlib.Path(tmp)
    try:
        # Not bytes: the write raises after the temporary file already exists.
        nase_fs.atomic_write(directory / "f", "a string")  # type: ignore[arg-type]
    except TypeError:
        pass
    else:
        raise AssertionError("writing str did not raise")
    assert list(directory.iterdir()) == [], list(directory.iterdir())
'

if plat_modes_stored; then
run_case "atomic_write preserves the mode of the file it replaces" "$PRELUDE"'
import os, stat, tempfile, pathlib
# mkstemp creates at 0600 and os.replace carries that onto the target, so a 0644
# wrapper or manifest that loses its read bit is broken for every reader but one.
with tempfile.TemporaryDirectory() as tmp:
    for name, mode in (("kept.md", 0o644), ("hook.sh", 0o755), ("secret.json", 0o600)):
        target = pathlib.Path(tmp) / name
        target.write_bytes(b"old")
        os.chmod(target, mode)
        nase_fs.atomic_write(target, b"new")
        actual = stat.S_IMODE(target.stat().st_mode)
        assert target.read_bytes() == b"new", target.read_bytes()
        assert actual == mode, (name, oct(actual), oct(mode))
'
else
  # NTFS under Git Bash keeps no POSIX mode bits, so there is no mode to preserve or to mask.
  plat_count_skip
  printf 'SKIP  atomic_write preserves the mode of the file it replaces\n'
fi

if plat_modes_stored; then
run_case "atomic_write with an explicit mode overrides the old mode and the umask" "$PRELUDE"'
import os, stat, tempfile, pathlib
previous = os.umask(0o022)
try:
    with tempfile.TemporaryDirectory() as tmp:
        fresh = pathlib.Path(tmp) / "token.json"
        nase_fs.atomic_write(fresh, b"a", mode=0o600)
        assert stat.S_IMODE(fresh.stat().st_mode) == 0o600
        os.chmod(fresh, 0o644)
        nase_fs.atomic_write(fresh, b"b", mode=0o600)
        assert fresh.read_bytes() == b"b"
        assert stat.S_IMODE(fresh.stat().st_mode) == 0o600
finally:
    os.umask(previous)
'
else
  plat_count_skip
  printf 'SKIP  atomic_write with an explicit mode overrides the old mode and the umask\n'
fi

if plat_modes_stored; then
run_case "atomic_write on a new file follows the umask, not mkstemp 0600" "$PRELUDE"'
import os, stat, tempfile, pathlib
# With no existing file there is no mode to carry over, but a brand new durable
# file must not land owner-only either or the next reader cannot open it.
previous = os.umask(0o022)
try:
    with tempfile.TemporaryDirectory() as tmp:
        fresh = pathlib.Path(tmp) / "fresh.md"
        nase_fs.atomic_write(fresh, b"hello")
        actual = stat.S_IMODE(fresh.stat().st_mode)
        assert actual == 0o644, oct(actual)
finally:
    os.umask(previous)
'
else
  # NTFS under Git Bash keeps no POSIX mode bits, so there is no mode to preserve or to mask.
  plat_count_skip
  printf 'SKIP  atomic_write on a new file follows the umask, not mkstemp 0600\n'
fi

run_case "fsync_dir flushes a real directory without error" "$PRELUDE"'
import tempfile
with tempfile.TemporaryDirectory() as tmp:
    nase_fs.fsync_dir(tmp)
'

# The durability claim holds only if the directory fsync runs after the rename. A test cannot
# stage the crash that would expose its absence, so record the calls instead.
run_case "atomic_write fsyncs the parent directory after the rename" "$PRELUDE"'
import os, tempfile
calls = []
real_replace = os.replace
def replace(source, target):
    calls.append("replace")
    real_replace(source, target)
nase_fs.os.replace = replace
nase_fs.fsync_dir = lambda path: calls.append(pathlib.Path(path))
with tempfile.TemporaryDirectory() as tmp:
    nase_fs.atomic_write(pathlib.Path(tmp) / "f", b"x")
    assert calls == ["replace", pathlib.Path(tmp)], calls
'

# --- nase_gh.failure_category ---------------------------------------------
#
# The categories drive retry decisions, so a misread is not cosmetic: a permanent
# failure read as transient is retried and then reported as a network problem, and a
# transient blip read as not-found becomes a false permanent verdict.

run_case "phrase-only stderr classifies without an HTTP status" "$PRELUDE"'
cases = {
    "pull request not found": "not-found",
    "could not resolve to a PullRequest": "not-found",
    "authentication required": "auth-failed",
    "API rate limit exceeded": "rate-limited",
    "network connection failed": "transient-network",
    "request timed out": "transient-network",
    "": "command-failed",
}
for stderr, expected in cases.items():
    actual, _ = nase_gh.failure_category(stderr)
    assert actual == expected, (stderr, actual, expected)
'

run_case "a status code classifies only in the HTTP <code> shape" "$PRELUDE"'
for stderr, expected in {
    "HTTP 404: Not Found": "not-found",
    "HTTP 401": "auth-failed",
    "HTTP 429": "rate-limited",
    "HTTP 503": "transient-network",
}.items():
    actual, _ = nase_gh.failure_category(stderr)
    assert actual == expected, (stderr, actual)
'

run_case "a PR number that looks like a status code is not a server error" "$PRELUDE"'
# gh echoes the number it was given. Matching bare "503" as a status read this
# permanent failure as transient, so it was retried and then reported as a network
# problem.
stderr = "GraphQL: Could not resolve to a PullRequest with the number of 503."
actual, _ = nase_gh.failure_category(stderr)
assert actual == "not-found", actual
'

run_case "rate limit reports the wait the authority asked for" "$PRELUDE"'
category, wait = nase_gh.failure_category("secondary rate limit; retry-after 42")
assert (category, wait) == ("rate-limited", 42), (category, wait)
category, wait = nase_gh.failure_category("API rate limit exceeded")
assert (category, wait) == ("rate-limited", None), (category, wait)
'

run_case "a long retry-after is reported in full, not truncated" "$PRELUDE"'
# A four-digit cap reads "retry-after 12345" as 1234 and retries an order of
# magnitude early, which deepens the limit rather than clearing it.
for stderr, expected in {
    "secondary rate limit; retry-after 12345": 12345,
    "secondary rate limit; retry-after 3600": 3600,
    "secondary rate limit; retry-after 86400": 86400,
}.items():
    category, wait = nase_gh.failure_category(stderr)
    assert (category, wait) == ("rate-limited", expected), (stderr, category, wait)
'

run_case "a parsed HTTP status beats phrase tokens echoed from the request URL" "$PRELUDE"'
for stderr, expected in {
    "gh: Not Found (HTTP 404) https://api.github.com/repos/acme/auth-service/pulls/1": "not-found",
    "gh: Not Found (HTTP 404) https://api.github.com/repos/acme/network-tools/pulls/1": "not-found",
    "HTTP 403: Forbidden (https://api.github.com/repos/acme/timeout-lib)": "auth-failed",
    "HTTP 502: Bad Gateway https://api.github.com/repos/acme/login-app": "transient-network",
    "GraphQL: Could not resolve to a User with the login of 'x'": "not-found",
}.items():
    actual, _ = nase_gh.failure_category(stderr)
    assert actual == expected, (stderr, actual, expected)
'

run_case "a word merely starting with auth is not an auth failure" "$PRELUDE"'
# "author", which gh prints routinely, must not classify as auth-failed:
# citation-validator maps auth-failed to UNKNOWN and lets the artifact through
# behind a banner, while not-found is BROKEN and stops it.
for stderr, expected in {
    "HTTP 404: Not Found (author unknown)": "not-found",
    "pull request not found; author was deleted": "not-found",
    "GraphQL: author field is not present": "command-failed",
    "authorship could not be determined": "command-failed",
}.items():
    actual, _ = nase_gh.failure_category(stderr)
    assert actual == expected, (stderr, actual, expected)
'

run_case "real auth failures still classify as auth-failed" "$PRELUDE"'
for stderr in (
    "gh auth login required",
    "authentication required",
    "HTTP 401: Bad credentials",
    "You are not authorized to perform this action",
    "HTTP 403: Forbidden",
):
    actual, _ = nase_gh.failure_category(stderr)
    assert actual == "auth-failed", (stderr, actual)
'

run_case "gh inflections of a token still classify" "$PRELUDE"'
# gh does not print these tokens in one fixed form. An exact-word match reads every
# line below as command-failed, which drops a retryable rate limit and a real auth
# failure on the floor.
for stderr, expected in {
    "ssh: Could not resolve hostname github.com": "transient-network",
    "You have exceeded rate limits. Please wait 60 seconds": "rate-limited",
    "gh api: rate limiting in effect, retry after 3600": "rate-limited",
    "error refreshing OAuth token": "auth-failed",
    "unable to reauthenticate: token invalid": "auth-failed",
    "requested resource was unauthorised": "auth-failed",
}.items():
    actual, _ = nase_gh.failure_category(stderr)
    assert actual == expected, (stderr, actual, expected)
'

run_case "a transient failure outranks a not-found phrase in the same stderr" "$PRELUDE"'
# The module documents this precedence, and only a caller that retries acts on the
# difference. A wrong not-found there turns a recoverable blip into a permanent
# verdict; a wrong transient-network costs one retry.
stderr = "HTTP 503: Service Unavailable - pull request not found"
actual, _ = nase_gh.failure_category(stderr)
assert actual == "transient-network", actual
'

# --- nase_gh.run ----------------------------------------------------------

run_case "run reports a hang as exit 124 rather than raising" "$PRELUDE"'
done = nase_gh.run(["sh", "-c", "sleep 5"], timeout=0.3)
assert done.returncode == nase_gh.TIMEOUT_RETURNCODE, done
'

run_case "run reports a missing binary as exit 127 rather than raising" "$PRELUDE"'
done = nase_gh.run(["nase-gh-probe-does-not-exist"])
assert done.returncode == nase_gh.MISSING_BINARY_RETURNCODE, done
assert done.stderr, "a missing binary must say why"
'

run_case "run captures both streams and preserves the exit code" "$PRELUDE"'
done = nase_gh.run(["sh", "-c", "echo out; echo err >&2; exit 3"])
assert (done.returncode, done.stdout.strip(), done.stderr.strip()) == (3, "out", "err"), done
'

# --- nase_time ------------------------------------------------------------
#
# An instant and a calendar day are not the same kind of value, and mixing them is
# off by one for part of every day at a non-zero offset, always as a plausible number
# rather than an error. Every case pins a non-UTC zone so a machine running in UTC
# cannot pass vacuously.

run_case "parse_ts reads a Z suffix as UTC" "$PRELUDE"'
from datetime import datetime, timezone
got = nase_time.parse_ts("2026-09-26T16:54:49Z")
assert got == datetime(2026, 9, 26, 16, 54, 49, tzinfo=timezone.utc), got
assert got.tzinfo == timezone.utc, got.tzinfo
'

run_case "parse_ts reads a missing offset as UTC, not local" "$PRELUDE"'
from datetime import datetime, timezone
# Everything this repo writes stamps UTC, so a bare timestamp is an omission.
got = nase_time.parse_ts("2026-09-26T16:54:49")
assert got == datetime(2026, 9, 26, 16, 54, 49, tzinfo=timezone.utc), got
'

run_case "parse_ts normalizes a non-UTC offset onto UTC" "$PRELUDE"'
from datetime import datetime, timedelta, timezone
got = nase_time.parse_ts("2026-09-26T18:54:49+02:00")
assert got == datetime(2026, 9, 26, 16, 54, 49, tzinfo=timezone.utc), got
# The equality above compares instants, so it holds for a value still carrying +02:00.
# The fields are what prove the normalization happened.
assert (got.hour, got.minute) == (16, 54), got
assert got.utcoffset() == timedelta(0), got.utcoffset()
'

run_case "parse_ts returns None for an unreadable value instead of raising" "$PRELUDE"'
for bad in ("", "not-a-timestamp", "2026-13-45T99:99:99Z", "0001-01-01T00:00:00+05:00", None, 17, []):
    assert nase_time.parse_ts(bad) is None, bad
'

run_case "local_today is the user calendar day, not the UTC one" "$PRELUDE"'
import os, time
# Kiritimati is UTC+14 and Niue is UTC-11, so the two are 25 hours apart and their
# calendar dates differ at every instant. A local_today reading the UTC clock would
# return the same date under both and land on 0, which is the failure this pins down.
# The gap is 1 day for 23 hours out of 24 and 2 for the hour the 25th spills into,
# so both are correct and only 0 is not.
set_tz("Pacific/Kiritimati", "XXX-13")
east = nase_time.local_today()
set_tz("Pacific/Niue", "WST+12")
west = nase_time.local_today()
assert (east - west).days in (1, 2), (east, west)
'

run_case "calendar_day reads YYYY-MM-DD as local midnight" "$PRELUDE"'
import os, time
set_tz("Asia/Shanghai", "CST-8")
got = nase_time.calendar_day("2026-09-26")
assert (got.year, got.month, got.day) == (2026, 9, 26), got
assert (got.hour, got.minute, got.second) == (0, 0, 0), got
assert got.tzinfo is not None, "a calendar day must come back timezone-aware"
assert got.utcoffset().total_seconds() == 8 * 3600, got.utcoffset()
'

run_case "calendar_day raises ValueError on a malformed date" "$PRELUDE"'
for bad in ("26/09/2026", "", "2026-09-26T00:00:00", "not-a-date", "2026-13-01"):
    try:
        nase_time.calendar_day(bad)
    except ValueError:
        continue
    raise AssertionError(bad)
# strptime accepts an unpadded month or day, and the docstring promises strptime
# behavior rather than a stricter one, so this is contract, not a gap.
assert nase_time.calendar_day("2026-9-26").month == 9
'

run_case "local_now is timezone-aware and agrees with local_today" "$PRELUDE"'
import os, time
set_tz("America/Los_Angeles", "PST+8")
now = nase_time.local_now()
today = nase_time.local_today()
if today != now.date():
    # Two separate clock reads straddled local midnight. A second crossing in the
    # microseconds between these calls is not possible, so one resample settles it.
    now = nase_time.local_now()
    today = nase_time.local_today()
assert now.tzinfo is not None, "local_now must be aware so it can be compared"
assert now.date() == today, (now, today)
'

plat_skip_summary
printf '\n--- %s pass, %s fail ---\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]]
