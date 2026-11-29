#!/usr/bin/env bash
set -euo pipefail

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$ROOT"

PYTHON_BIN=$(command -v python3)
SCRIPT=".claude/scripts/reviewer-evidence.py"

failures=0
source "$ROOT/tests/lib/assert.sh"

assert_cmd "CODEOWNERS matching: last rule wins, empty owner leaves files unowned, odd syntax is reported" \
  "$PYTHON_BIN" - "$SCRIPT" <<'PY'
import sys
sys.path.insert(0, ".claude/scripts")
from nase_script import load_script

m = load_script("reviewer_evidence", __import__("pathlib").Path(sys.argv[1]))
text = """
# comment
*                 @acme/everyone
/docs/            @doc-owner
*.sql             @acme/data @dba
/build/vendor/
/src/**/gen/      @gen-owner
[ab].txt          @never
!/keep            @never
"""
rules, unsupported = m.parse_codeowners(text)
assert unsupported == ["[ab].txt", "!/keep"], unsupported
own = lambda p: m.owners_for(p, rules)
assert own("README.md") == ["@acme/everyone"]
assert own("docs/guide/a.md") == ["@doc-owner"]
assert own("deep/dir/q.sql") == ["@acme/data", "@dba"]
assert own("build/vendor/x.js") == [], "empty owner line must leave the file unowned"
assert own("src/a/b/gen/z.ts") == ["@gen-owner"]
assert own("src/a/b/other/z.ts") == ["@acme/everyone"]
assert own("docs.md") == ["@acme/everyone"], "/docs/ is a directory pattern"
PY

assert_cmd "a trailing star owns direct children only, and tab-separated comments are dropped" \
  "$PYTHON_BIN" - "$SCRIPT" <<'PY'
import sys
sys.path.insert(0, ".claude/scripts")
from pathlib import Path
from nase_script import load_script

m = load_script("reviewer_evidence", Path(sys.argv[1]))
rules, _ = m.parse_codeowners("/docs/*  @docs\t# lead\n/src/  @src # trailing\n")
own = lambda p: m.owners_for(p, rules)
assert own("docs/a.md") == ["@docs"], "tab comment must not become owners"
assert own("docs/a/b.md") == [], "/docs/* does not own nested files"
assert own("src/a/b.ts") == ["@src"]
PY

assert_cmd "the clone must be the PR's repo, and a hung clone does not abort the CODEOWNERS read" \
  "$PYTHON_BIN" - "$SCRIPT" <<'PY'
import sys
sys.path.insert(0, ".claude/scripts")
from pathlib import Path
from types import SimpleNamespace
from nase_script import load_script

m = load_script("reviewer_evidence", Path(sys.argv[1]))

def origin(url, code=0):
    return lambda *a, **k: SimpleNamespace(returncode=code, stdout=url + "\n", stderr="")

for url in ("git@github.com:UiPath/Insights.git", "https://github.com/uipath/insights", "https://github.com/UiPath/Insights/"):
    m.nase_git.run = origin(url)
    warnings = []
    assert m.clone_is_this_repo(Path("/x"), "UiPath", "Insights", warnings) and warnings == [], url

m.nase_git.run = origin("https://github.com/someone/Insights.git")
warnings = []
assert m.clone_is_this_repo(Path("/x"), "UiPath", "Insights", warnings) is False
assert warnings == ["the clone's origin is not UiPath/Insights; ignoring the clone"]

m.nase_git.run = origin("", code=128)
warnings = []
assert m.clone_is_this_repo(Path("/x"), "UiPath", "Insights", warnings) is True and len(warnings) == 1

def hang(*a, **k):
    raise m.nase_git.GitTimeout(["git", "show"], 30)

m.nase_git.run = hang
m.gh_read = lambda args: (None, "rate-limited")
assert m.read_codeowners("o", "r", "develop", Path("/x")) == (None, None, "rate-limited")
m.gh_read = lambda args: (None, "not-found")
assert m.read_codeowners("o", "r", "develop", Path("/x")) == (None, None, "git-timeout"), \
    "a hung clone is a read failure, not proof that CODEOWNERS is absent"
PY

assert_cmd "a GraphQL batch with one unresolved PR keeps the others" \
  "$PYTHON_BIN" - "$SCRIPT" <<'PY'
import json
import sys
sys.path.insert(0, ".claude/scripts")
from pathlib import Path
from types import SimpleNamespace
from nase_script import load_script

m = load_script("reviewer_evidence", Path(sys.argv[1]))
body = {"data": {"repository": {"p1": {"number": 1, "reviews": {"nodes": []}}, "p2": None}},
        "errors": [{"type": "NOT_FOUND", "path": ["repository", "p2"]}]}
m.gh_run = lambda args, timeout=0: SimpleNamespace(returncode=1, stdout=json.dumps(body), stderr="gh: Could not resolve")
warnings = []
fetched = m.fetch_reviews("o", "r", [1, 2], warnings)
assert [pr["number"] for pr in fetched] == [1]
assert warnings == ["1 of 2 PRs in 1..2 could not be read"]

body = {"data": {"repository": {"p1": {"number": 1, "reviews": {"totalCount": 80, "nodes": []}}}}}
m.gh_run = lambda args, timeout=0: SimpleNamespace(returncode=0, stdout=json.dumps(body), stderr="")
warnings = []
m.fetch_reviews("o", "r", [1], warnings)
assert warnings == ["1 PRs have more than 50 reviews; later ones are not counted"]
warnings = []

m.gh_run = lambda args, timeout=0: SimpleNamespace(returncode=1, stdout="", stderr="HTTP 502")
assert m.fetch_reviews("o", "r", [1, 2], warnings) == []
assert len(warnings) == 1 and "transient-network" in warnings[0]
PY

assert_cmd "merge gate combines rulesets with classic protection and keeps an unreadable source visible" \
  "$PYTHON_BIN" - "$SCRIPT" <<'PY'
import sys
sys.path.insert(0, ".claude/scripts")
from pathlib import Path
from nase_script import load_script

m = load_script("reviewer_evidence", Path(sys.argv[1]))

def fake(answers):
    def gh_json(args):
        for needle, result in answers.items():
            if needle in args[-1]:
                return result
        raise AssertionError(args)
    return gh_json

m.gh_json = fake({
    "/rules/branches/": ([
        {"type": "required_status_checks", "parameters": {}},
        {"type": "pull_request", "parameters": {
            "required_approving_review_count": 1,
            "require_code_owner_review": True,
            "required_review_thread_resolution": True,
        }},
    ], None),
    "required_pull_request_reviews": (None, "not-found"),
})
gate = m.merge_gate("o", "r", "develop")
assert gate["sources"] == ["ruleset"]
assert gate["required_approvals"] == 1
assert gate["require_code_owner_review"] is True
assert gate["require_thread_resolution"] is True
assert gate["unreadable"] == []

m.gh_json = fake({
    "/rules/branches/": ([{"type": "pull_request", "parameters": {
        "required_reviewers": [{"minimum_approvals": 1, "reviewer": {"id": 7, "type": "Team"}}],
    }}], None),
    "required_pull_request_reviews": (None, "not-found"),
})
gate = m.merge_gate("o", "r", "develop")
assert gate["required_reviewers"] == [{"minimum_approvals": 1, "reviewer": {"id": 7, "type": "Team"}}]

m.gh_json = fake({
    "/rules/branches/": ([], None),
    "required_pull_request_reviews": (None, "auth-failed"),
})
gate = m.merge_gate("o", "r", "release/v1")
assert gate["sources"] == []
assert gate["unreadable"] == ["branch-protection:auth-failed"], \
    "a 403 must read as unknown, not as no rule"

m.gh_json = fake({
    "/rules/branches/": ([{"type": "pull_request", "parameters": {"required_approving_review_count": 1}}], None),
    "required_pull_request_reviews": ({"required_approving_review_count": 2, "require_code_owner_reviews": True}, None),
})
gate = m.merge_gate("o", "r", "develop")
assert gate["sources"] == ["ruleset", "branch-protection"]
assert gate["required_approvals"] == 2, "the stricter count applies"
assert gate["require_code_owner_review"] is True
PY

assert_cmd "ranking drops bots, the PR author, the requester, and counts one approval per PR" \
  "$PYTHON_BIN" - "$SCRIPT" <<'PY'
import sys
sys.path.insert(0, ".claude/scripts")
from pathlib import Path
from nase_script import load_script

m = load_script("reviewer_evidence", Path(sys.argv[1]))

def user(login):
    return {"login": login, "__typename": "User"}

def review(login, state, when="2026-11-01T00:00:00Z", typename="User"):
    return {"author": {"login": login, "__typename": typename}, "state": state, "submittedAt": when}

prs = [
    {"number": 1, "author": user("alice"), "reviews": {"nodes": [
        review("bob", "COMMENTED"), review("bob", "APPROVED", "2026-11-02T00:00:00Z"),
        review("bob", "APPROVED", "2026-11-03T00:00:00Z"),
        review("alice", "COMMENTED"),
        review("claude", "COMMENTED", typename="Bot"),
        review("me", "APPROVED"),
        review("carol", "APPROVED"),
    ]}},
    {"number": 2, "author": user("alice"), "reviews": {"nodes": [
        review("bob", "APPROVED"),
        review("dave", "COMMENTED"),
        review("ghost-bot[bot]", "APPROVED"),
        {"author": None, "state": "APPROVED", "submittedAt": None},
    ]}},
    {"number": 3, "author": user("carol"), "reviews": {"nodes": [review("carol", "APPROVED")]}},
]
ranked = m.rank_reviewers(prs, {1: 3, 2: 1, 3: 9}, {"alice", "me"})
logins = [r["login"] for r in ranked]
assert logins == ["bob", "carol", "dave"], logins
bob = ranked[0]
assert bob["approvals"] == 2 and bob["reviewed_prs"] == 2
assert bob["overlap_files"] == 4
assert bob["last_approved"] == "2026-11-03T00:00:00Z"
assert ranked[1]["approvals"] == 1, "carol's self-review on PR 3 must not count"
assert ranked[2]["approvals"] == 0 and ranked[2]["reviewed_prs"] == 1
PY

assert_cmd "gate eligibility needs an owner from every group and is unknown, never a silent false" \
  "$PYTHON_BIN" - "$SCRIPT" <<'PY'
import sys
sys.path.insert(0, ".claude/scripts")
from pathlib import Path
from nase_script import load_script

m = load_script("reviewer_evidence", Path(sys.argv[1]))
gate = {"require_code_owner_review": True}
team = {"owner": "@acme/core", "kind": "team", "members": ["Alice", "bob"], "members_status": "ok"}
one = [{"owners": ["@acme/core"], "path_count": 1}]

def run(owners, ranked_logins=("alice", "eve"), rule=True):
    ranked = [{"login": name} for name in ranked_logins]
    m.mark_gate_eligibility(ranked, {"require_code_owner_review": rule}, owners)
    return [(r["satisfies_code_owner_review"], r["covers_owner_groups"]) for r in ranked]

assert run({"owners": [team], "owner_groups": one}) == [(True, 1), (False, 0)]

hidden = {"owner": "@acme/secret", "kind": "team", "members": None, "members_status": "auth-failed"}
two = [{"owners": ["@acme/core"], "path_count": 1}, {"owners": ["@acme/secret"], "path_count": 1}]
assert run({"owners": [team, hidden], "owner_groups": two}) == [(None, 1), (False, 0)], \
    "an unlisted team leaves the answer unknown only for someone who could still clear every group"

bob = {"owner": "@bob", "kind": "user"}
split = [{"owners": ["@acme/core"], "path_count": 1}, {"owners": ["@bob"], "path_count": 1}]
assert run({"owners": [team, bob], "owner_groups": split}, ("alice", "bob")) == [(False, 1), (True, 2)], \
    "alice owns one group, so she cannot clear a PR that also touches bob's paths"

assert run({"owners": [team], "owner_groups": one}, rule=False) == [(None, None), (None, None)]

def run_gate(gate, paths_complete=True):
    ranked = [{"login": "alice"}, {"login": "eve"}]
    m.mark_gate_eligibility(ranked, gate, {"owners": [team], "owner_groups": one}, paths_complete)
    return [r["satisfies_code_owner_review"] for r in ranked]

assert run_gate({"require_code_owner_review": False, "unreadable": ["branch-protection:auth-failed"]}) == [True, False], \
    "an unreadable gate may hide a code-owner rule, so the check stays on"
assert run_gate({"require_code_owner_review": True}, paths_complete=False) == [None, False], \
    "a cut-short file list cannot prove that anyone clears every owner group"
assert run({"owners": [team], "owner_groups": []}) == [(None, None), (None, None)], \
    "no owned path means no code-owner approval is required"

email = {"owner": "x@acme.io", "kind": "email"}
mail = [{"owners": ["x@acme.io"], "path_count": 1}]
assert run({"owners": [email], "owner_groups": mail}) == [(None, 0), (None, 0)], \
    "an email owner cannot be matched to a login"

zed = {"owner": "@zed", "kind": "user"}
assert run({"owners": [zed], "owner_groups": [{"owners": ["@zed"], "path_count": 1}]}, ("Zed",)) == [(True, 1)], \
    "individual owners match case-insensitively"
PY

assert_cmd "team members are listed only when a code-owner review is required" \
  "$PYTHON_BIN" - "$SCRIPT" <<'PY'
import sys
sys.path.insert(0, ".claude/scripts")
from pathlib import Path
from nase_script import load_script

m = load_script("reviewer_evidence", Path(sys.argv[1]))
calls = []

def fake_expand(org, slug):
    calls.append((org, slug))
    return ["Alice"], None

m.expand_team = fake_expand
text = "* @acme/core @solo\n"
warnings = []
off = m.code_owners(".github/CODEOWNERS", text, ["a.py"], False, warnings)
assert calls == [], "no members call without a code-owner rule"
team = next(o for o in off["owners"] if o["kind"] == "team")
assert team["members"] is None and team["members_status"] == "not-needed"

on = m.code_owners(".github/CODEOWNERS", text, ["a.py"], True, warnings)
assert calls == [("acme", "core")]
team = next(o for o in on["owners"] if o["kind"] == "team")
assert team["members"] == ["Alice"] and team["members_status"] == "ok"
assert warnings == []

missing = m.code_owners(None, None, ["a.py"], True, warnings)
assert missing["owners"] == [] and warnings == ["CODEOWNERS not found at the base branch"]

warnings.clear()
m.code_owners(None, None, ["a.py"], True, warnings, "rate-limited")
assert warnings == ["cannot read CODEOWNERS: rate-limited"], \
    "a failed read must not be reported as a repo without CODEOWNERS"

two = m.code_owners(".github/CODEOWNERS", "/a/ @alice\n/b/ @bob\n", ["a/x", "b/y", "b/z", "c/q"], False, [])
assert two["owner_groups"] == [
    {"owners": ["@alice"], "path_count": 1},
    {"owners": ["@bob"], "path_count": 2},
]
assert two["unowned_paths"] == ["c/q"]
PY

assert_cmd "CODEOWNERS falls back to GitHub when the clone has no copy at the base ref" \
  "$PYTHON_BIN" - "$SCRIPT" <<'PY'
import sys
sys.path.insert(0, ".claude/scripts")
from pathlib import Path
from types import SimpleNamespace
from nase_script import load_script

m = load_script("reviewer_evidence", Path(sys.argv[1]))
m.nase_git.run = lambda *a, **k: SimpleNamespace(returncode=128, stdout="", stderr="bad ref")
asked = []

def fake_read(args):
    asked.append(args[4])
    if args[4].endswith("contents/CODEOWNERS"):
        return "* @acme/core\n", None
    return None, "not-found"

m.gh_read = fake_read
location, text, problem = m.read_codeowners("o", "r", "develop", Path("/nonexistent"))
assert (location, text, problem) == ("CODEOWNERS", "* @acme/core\n", None)
assert asked == ["repos/o/r/contents/.github/CODEOWNERS", "repos/o/r/contents/CODEOWNERS"], \
    "locations are tried in the order GitHub uses"
PY

assert_cmd "named review bots typed as User are not ranked" \
  "$PYTHON_BIN" - "$SCRIPT" <<'PY'
import sys
sys.path.insert(0, ".claude/scripts")
from pathlib import Path
from nase_script import load_script

m = load_script("reviewer_evidence", Path(sys.argv[1]))
prs = [{"number": 1, "author": {"login": "a", "__typename": "User"}, "reviews": {"nodes": [
    {"author": {"login": "coderabbitai", "__typename": "User"}, "state": "APPROVED", "submittedAt": "2026-11-01T00:00:00Z"},
    {"author": {"login": "bob", "__typename": "User"}, "state": "APPROVED", "submittedAt": "2026-11-01T00:00:00Z"},
]}}]
assert [r["login"] for r in m.rank_reviewers(prs, {1: 1}, set())] == ["bob"]
PY

assert_cmd "PR numbers come from squash and merge-commit subjects only" \
  "$PYTHON_BIN" - "$SCRIPT" <<'PY'
import sys
sys.path.insert(0, ".claude/scripts")
from pathlib import Path
from nase_script import load_script

m = load_script("reviewer_evidence", Path(sys.argv[1]))
assert m.pr_number("feat(x): add y [IN-1] (#5674)") == 5674
assert m.pr_number("Merge pull request #42 from a/b") == 42
assert m.pr_number("fix: mention (#12) in the middle of a subject") is None
assert m.pr_number("chore: no number") is None
PY

assert_cmd "a number-only ref without --repo is a usage error" \
  bash -c '"$1" "$2" 77 >/dev/null 2>&1; test "$?" -eq 2' _ "$PYTHON_BIN" "$SCRIPT"

[[ "$failures" -eq 0 ]] || exit 1
echo "reviewer-evidence tests passed"
