# Repo Resolution & KB Loading - Shared Reference

Canonical algorithms used across nase skills. Skills with skill-specific deviations (e.g., onboard's batch mode) keep that logic inline and reference only the shared portions.

## Contents

- [Part 1: Repo Resolution](#part-1-repo-resolution) - resolve a URL or repo name to a local path
- [Part 2: KB File Loading](#part-2-kb-file-loading) - resolve a repo or domain to its KB file
- [Retired entries](#retired-entries) - the `retired:` field and what stops acting on the entry
- [Scope notes](#scope-notes) - what the trailing parenthetical on an entry may hold, and its size cap
- [Project groups](#project-groups) - the `### <group>` routing label under `## Projects`

---

## Part 1: Repo Resolution

Resolve a GitHub URL or repo name to a local filesystem path via `.local-paths`.

### Algorithm

1. **If input is a GitHub URL** (starts with `https://github.com/` or `git@github.com:`):
   - Extract repo name: take the last path segment, strip `.git` suffix.
     - Example: `https://github.com/Org/MyRepo` → `MyRepo`
     - Example: `git@github.com:Org/MyRepo.git` → `MyRepo`
   - **Check the retired marker first** (see Part 2). If the repo's domain-map entry carries `retired:`, stop here: report the
     entry's retirement date and KB path, and do not prompt for a local path. A retired repo has no working clone to resolve,
     so asking for one produces a wrong answer rather than no answer. Proceed only if the caller explicitly overrides.
   - Read `.local-paths` at the workspace root. Search for a line matching `{RepoName}={path}` (case-sensitive key match).
   - If found: use that local path for all subsequent steps. Print: `Resolved {url} → {path}`
   - If not found: use AskUserQuestion to ask the user for the local path. Once provided, append `{RepoName}={path}` to `.local-paths`. Then use that path for all subsequent steps.

2. **If input is a local path**: use it directly.

---

### Repo guidance files

Claude Code does not load the rules of a repo outside the workspace. The first call that touches one adds a `[repo-guidance]` notice listing its `CLAUDE.md`, `AGENTS.md`, imports, and matching `.claude/rules/`. Read those files before any decision. Without a notice, list them with:

```bash
python3 .claude/scripts/repo_guidance.py --repo {repo_path}
```

PR work reads the base-ref copies: add `--ref origin/{baseRefName}` and pipe the changed file names into `--paths-from -`. Someone else chose those names, so never put one in the command text.

## Part 2: KB File Loading

Load the right KB file for a repo.

### Algorithm

Use the script for deterministic resolution:

```bash
KB_FILE=$(bash .claude/scripts/kb-domain-resolve.sh "<repo-name-or-domain>")
```

The script normalises the name to a domain key (lowercase, hyphens), looks it up in the domain map (index `workspace/kb/.domain-map.md` plus shards in `workspace/kb/.domain-map.d/`), and returns the file path.
- Exit 0 + path on stdout: do not read a large KB file whole. Run `python3 .claude/scripts/kb-section.py outline "$KB_FILE" --depth 2`, which prints each heading with its line range and token estimate, then its `get` subcommand for only the sections the task needs. Read a short file whole only when the task needs all of it. For long build or PR sections, start with `get "$KB_FILE" "Build & Run Commands" --compact` or the same command for `"PR Gates"`. This folds dated subheadings into pointers regardless of age. Read any applicable or ambiguous note by heading without the flag before relying on it. Reuse sections already in the current context. Expand only for a named gap or conflicting evidence. Use KB claims as durable context and navigation. Verify actionable commands, IDs, owners, configuration, and current behavior against the repo or external source of truth before mutation.
- Exit 1 + error on stderr: script not found OR domain not in map → warn and proceed without KB context.

For a task scoped to concrete source/config paths, also run:

```bash
bash .claude/scripts/kb-search.sh mentions:<path> --max-entry-lines 8
```

Carry returned constraints into the workflow. A missing hit means no indexed KB
constraint was found; it does not prove the path has no operational constraint.

If the script is unavailable, fall back to manual lookup:
1. Derive domain key: lowercase, hyphen-separated (e.g. `MyRepo` → `my-repo`).
2. Grep the index and shards (`.domain-map.md` + `.domain-map.d/*.md`) for `- {domain} →`. Extract path (stop before any parenthetical description).
3. If not found: warn "No KB file for `{domain}`. Consider running `/nase:onboard {repo-path}` first."

### Map layout

The map is an index plus shards. `.domain-map.md` carries the format rules and one `Shard: <path>` line per shard; the rows live in `.domain-map.d/*.md`, one shard per top-level section (`## Projects` groups get one shard each, plus Cross-Project, General, and Ops). Scripts assemble index + shards through `nase_domain_map.py -> read_domain_map_text`; nothing else may open the index alone and call it the whole map.

Load only what the task needs. Resolution goes through the script above. A manual lookup reads the index shard list and then the one owning shard, never the assembled map whole. Writers stage the owning shard file; the index changes only when a shard is added or renamed.

### Retired entries

A domain-map entry may carry a `[retired:YYYY-MM-DD]` field alongside `[last-updated:YYYY-MM-DD]`:

```
- preen → workspace/kb/projects/preen.md [last-updated:2026-08-25] [retired:2026-08-25] (notes)
```

`retired:` means the upstream repo or domain no longer exists as a live target - archived on the host, deleted, or
permanently discontinued - and the KB file is kept as a historical record. The date is when it was retired, not when the
KB file was last touched.

Rules:

- The KB file stays readable and stays mapped. `kb-domain-resolve.sh` keeps returning its path, and reads of it are normal.
  Retirement changes what writers and freshness checks do, never what readers can see.
- **Refresh writers skip it.** `/nase:onboard` excludes retired entries from batch refresh, and single-repo resolution stops
  before prompting for a local path (Part 1).
- **Freshness checks exempt it.** `.claude/docs/kb-staleness.md -> Step B` classifies retired entries as `Retired` instead of
  aging them, because a KB file for a repo with no current code cannot diverge from current code.
- Both fields are positioned after the KB path, so the existing parsers keep working unchanged: `kb-domain-resolve.sh` takes
  the first whitespace-delimited token after `→`, and `kb-hygiene-scan.py -> domain_map_targets` reads only the path.
- Retiring is not deleting. Remove a KB file only when its content is wrong or duplicated, never merely because the repo went away.

### Scope notes

An entry may carry a trailing parenthetical:

```
- <key> → workspace/kb/<area>/<key>.md [last-updated:YYYY-MM-DD] (scope note)
```

The note answers one question - *is this the file I want?* - and nothing else. It is the only free-form
field in the map, and it is the one that grows without a reader noticing, because no consumer parses it:
`kb-domain-resolve.sh` stops at the first token after `→`, `kb-hygiene-scan.py -> domain_map_targets` reads
only the path, and the manual fallback in Part 2 stops before the parenthetical. Nothing fails when a note
turns into a changelog, so nothing stops it.

Rules:

- **80 characters, one clause.** Longer means the note is trying to be the KB file.
- **Scope, not content.** No dated events, PR numbers, commit SHAs, findings, counts, or status. A durable
  fact belongs in the target KB file, which is where the reader goes next anyway.
- **Rewrite in place; never append.** A refresh replaces the note. A `+`-prefixed fragment appended to an
  existing note is the failure mode this rule exists to stop.
- **Omit it when the key already answers the question.** `insights-tech-debt` needs no note.

The size cap is not cosmetic. `workspace-data-scan.py` reads the whole map into one payload under a
character cap. Past that cap it drops the header comment, then every scope note, and only then rows,
naming each dropped key. Unbounded notes push the map toward that last step, where a caller gets a
partial routing table and has to go back to the file for the rest.

### Project groups

Entries under `## Projects` are filed beneath a `### <group>` heading:

```
## Projects

### <group-a>
- <key> → workspace/kb/projects/<key>.md [last-updated:YYYY-MM-DD] (notes)
- <key-2> → workspace/kb/projects/<key-2>.md [last-updated:YYYY-MM-DD] (notes)

### <group-b>
- <key-3> → workspace/kb/projects/<key-3>.md [last-updated:YYYY-MM-DD] (notes)
```

The group is a **routing label, not a location**. The KB file's path on disk never changes, so every existing reference
to `workspace/kb/projects/<name>.md` keeps resolving - including the ones in `workspace/logs/`, `workspace/journals/`,
and `workspace/recaps/`, which are historical records and must not be rewritten to chase a directory move.

Rules:

- **Every entry belongs to exactly one group.** An entry with no `### ` heading above it, or a key listed under two
  headings, is a map defect - `/nase:kb-review` reports it rather than guessing.
- **Groups are for routing and reading, not for access control.** `kb-domain-resolve.sh` resolves a key regardless of
  its group; nothing needs to know the group to read a KB file.
- **Derived entries follow their subject.** A `<key>-tech-debt`, `<key>-decisions`, or `<key>-<contract>` entry sits in the
  same group as `<key>`, even though its file lives under `tech-debt/`, `decisions/`, or `contracts/`. The on-disk
  subdirectory splits by artifact type; the group splits by subject. They are different axes and neither replaces the other.
- Adding or renaming a group is a deliberate edit to this section plus the map. Do not invent a group inline.
