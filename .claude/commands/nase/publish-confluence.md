---
name: nase:publish-confluence
description: "Publish a local Markdown or HTML artifact to Confluence with tables, code, charts. Use for publish to Confluence."
argument-hint: "<path-to-md-or-html> [--space KEY] [--parent ID] [--rasterize-only CLASS]"
category: Reporting
---
Publish a finished local `.md`/`.html` artifact as a Confluence page, preserving structure and rendering charts Confluence cannot express. Triggers: "publish to Confluence", "share this report on the wiki", "put this doc on Confluence", or a path to a local report.
**Input:** `$ARGUMENTS` - an absolute path to a local `.md` or `.html` file. Optional: `--title`, `--rasterize-only <class>`, `--no-rasterize`, `--rasterize <selector>`, all of which pass straight through to `confluence-publish.py plan`. Two more are consumed here rather than by the script: `--space KEY` and `--parent ID` pin the destination, so the targeting ladder skips its search rungs and the confirm presents that space and parent as the only candidate.

Follow `.claude/docs/external-mutation-policy.md → The rule` - every Confluence write goes through draft-first plus an `AskUserQuestion` showing the concrete payload. Conversion rules live in `.claude/docs/confluence-publish-conversion.md → Rasterization` and `.claude/docs/confluence-publish-conversion.md → Splitting`; format selection in `.claude/docs/confluence-adf-pattern.md → Accepted write formats`; ledger writes follow `.claude/docs/workspace-write-guard.md → Append-Only Exceptions`.

## Step 1 - Input guard

If `$ARGUMENTS` has no readable file path, use `AskUserQuestion` to collect one. Do not guess a source. The file may live outside this workspace (a sibling repo's `workspace/reports/**` is normal); it is only ever read.

## Step 2 - Pre-publish gates (all block)

Run the two gates separately and branch on each exit code. The two use opposite conventions - `gitleaks` is clean on 0, `grep -l` is clean on 1 - so a single compound call cannot tell a finding from a clean run. Branch on `command -v` explicitly too, because `&&` collapses a missing binary onto the same exit code as a finding.

```bash
if command -v gitleaks >/dev/null; then
  gitleaks detect --no-git --source "{source}" --redact --no-banner; echo "gitleaks exit=$?"
else
  echo "gitleaks exit=absent"
fi
grep -l '\[CONFIDENTIAL' "{source}"; echo "confidential exit=$?"
```

`gitleaks` exit 0 is clean and 1 is a finding that stops the run; a **missing** `gitleaks` is neither, so say in the confirm that the source was not scanned rather than reporting it clean or treating the absence as a finding. For the marker, exit 0 means `[CONFIDENTIAL]` was found and stops the run, while exit 1 is the clean case. Report the redacted rule and line, never the value.

**Say plainly in the confirm that the scan is partial.** Verified: `gitleaks` flags `ghp_*` and `xoxb-*` but missed a SQL connection-string password in the same fixture. It is a lead, not a clean bill.

## Step 3 - Convert and measure

```bash
python3 .claude/scripts/confluence-publish.py plan \
  --source "{source}" --out-dir "workspace/tmp/confluence-{slug}"
```

**Scope what becomes an image.** With no flags, `plan` rasterizes every class the source lays out with `display: grid`, which cannot tell a bar chart from a grid-laid-out incident card - and an imaged card loses full-text search, copy-paste, and its inline links. Read the source's `<style>` and decide per grid class whether it is a chart container. Prose text converts as HTML. An `<svg>` or canvas is a chart, so rasterize it. Pass `--rasterize-only <class>` (repeatable) naming just the chart containers so everything else converts to ordinary HTML. Report in the confirm how many visuals each choice produces.

Exit 3 = a single block exceeds the cap; exit 4 = a nesting construct Confluence rejects. Both name the cause - relay it and stop; do not restructure the user's document.

Exit 5 = a captured chart holds an `<svg>` that draws nothing, so it would publish as a blank rectangle: the capture pass runs with JavaScript disabled, and a chart drawn at page load has no shapes in the markup. Relay it and stop. The source has to emit its geometry at build time - `.claude/scripts/chart-svg.py` does that for treemaps and time-axis lines - and that is the author's change to make, not a conversion flag.

**Relay the font-stack warning.** `plan` warns when a stack ends in a family headless Chrome does not resolve (`ui-sans-serif`, `ui-serif`, `ui-monospace`, `-apple-system`, …): those charts publish in serif while the source looks sans-serif in a browser, so the author cannot see it without opening the PNG.

**Shaping is on by default.** `plan` rewrites in-page links to the heading anchors Confluence answers to, folds runs of consecutive side-notes into one collapsed `ℹ️ Note`, stamps table column widths from each column's own content, and mirrors a source's navigation sidebar as a collapsed `Table of Contents`. Turn any of it off with `--no-group-notes`, `--no-colwidth`, `--toc never`. `.claude/docs/confluence-publish-conversion.md → In-page links and anchors` and `.claude/docs/confluence-publish-conversion.md → Note runs, contents and table widths` carry the rules; do not hand-patch the emitted body to get these effects, because the next month's run would need the same patch again.

Read `plan.json` for `title`, `pages[]`, `split_differs_without_visuals`, and `warnings` - `plan` flags a captured block that draws nothing (prose about to become an image), a `--rasterize-only` class that matched nothing (a typo that images nothing at all), and in-page links dropped because their target is a paragraph anchor rather than a heading. Relay any of them in the confirm; all three otherwise look like a clean plan.

## Steps 4-5 - Find the target, then confirm once

Work `.claude/docs/confluence-publish-targeting.md`: the six-rung ladder that resolves the destination
page, and the single batched `AskUserQuestion` that presents target, create-or-update, page structure,
and visuals. Run the ladder to completion before asking - an early rung producing a candidate does not
stop it, because the confirm ranks all candidates and shows the runner-up. Do not publish anything
until that confirm returns.

## Step 6 - Publish

**Re-check the source first.** Compare its current size and mtime against what Step 3 planned from:

```bash
stat -f '%m %z' "{source}"   # Linux: stat -c '%Y %s'
```

Anything between Step 3 and here - a credential prompt, this confirmation, a conversion bug worth fixing - is time the author can spend editing the file. Verified: a run that planned at 18:46 published a page at 19:29 carrying the 18:44 text, and the author had rewritten four sections at 19:10. The page said what the report used to say. If the source moved, re-run Step 3 and re-confirm rather than publishing what you hold.

```bash
python3 .claude/scripts/confluence-publish.py render --plan "workspace/tmp/confluence-{slug}/plan.json"
```

Then per page, parent (index 0) before children, because a child needs its parent's ID:

1. Create or update the page with its `page-{i}.body.html`, per the current-MCP table in `.claude/docs/confluence-adf-pattern.md → Accepted write formats`. Before the first write, call `getContentFormatGuide` and `getConfluenceSpace` once.
   - Create: `createConfluenceContent` with `cloudId`, `contentType: "page"`, `title`, `parent`, `body: {format, value}`.
   - Update: `getConfluenceContent`, then `updateConfluenceContent` with `contentId`, `snapshotToken`, `body`. On `snapshot_stale`, re-read and retry.
   - `format`: `html` for an HTML source, `markdown` for a Markdown one, never `storage`.
2. If that page has visuals, upload them and rewrite the body in place. An attachment needs a content ID, so this only works after the page exists:
   `attach` is a gated write (`.claude/docs/external-mutation-policy.md → Gate contract`); the Step 5 confirm is the approval:
   ```bash
   W=.claude/scripts/external-write-action.py
   M=$(python3 $W prepare --system confluence --summary "attach charts {i}" -- \
     python3 .claude/scripts/confluence-publish.py attach \
     --plan "workspace/tmp/confluence-{slug}/plan.json" \
     --page-index {i} --page-id {id} --account "{atlassian-email}" | jq -r .manifest)
   python3 $W authorize --manifest "$M" && python3 $W execute --manifest "$M"
   ```
   `--account` is the Atlassian account email; read it from `atlassianUserInfo`. `attach` is re-runnable: it retries pending items and refreshes a filename the page already has. **Then update the page again from the body file `attach` just rewrote** - a refresh mints a new media id, so an older body renders the old chart while every status says `attached`.
3. Append the ledger record for that page **as it lands**, so an interrupted fan-out leaves an accurate trail:
   ```bash
   python3 .claude/scripts/confluence-publish.py ledger-append \
     --source "{source}" --page-index {i} --page-id {id} --page-url "{url}" \
     --source-sha256 "{durable file SHA-256 captured before sending}" \
     --published-at "{ISO-8601}" --published-body-sha256 "{sha}" --format html \
     --cloud-id "{cloudId}" --space-key "{KEY}"
   ```
   Use the **durable** original path and pre-send byte digest even for derived copies. Reconcile drift before retrying. Scratch paths break repeat lookup and can duplicate pages. `ledger-append` rejects `workspace/tmp/` unless a throwaway probe passes `--allow-transient-source`.
   Repeat `--cloud-id` and `--space-key` on `ledger-lookup`. For moves to `done/`, confirm the former page IDs and target before using `--include-prior-effort` to recover missing indexes.

**Credential.** `attach` reads an Atlassian API token from the macOS keychain, falling back to `$CONFLUENCE_API_TOKEN` off macOS. Absent, it prints both setup commands; relay them and let the user store the token. Never ask for the token in chat, never echo it, and never put it on a command line.

**Site.** `--site` defaults to the host in `workspace/config.md` → `## Jira` → `baseUrl`. Pass `--site` explicitly when publishing to a different Atlassian tenant.

**Title conflict.** Confluence titles are unique per space, so a create can fail on a page someone made by hand. Surface the error and the conflicting page and let the user pick update-or-rename. Never auto-append a `(2)` suffix - that is how duplicates accumulate.

**Orphans.** If `ledger-lookup` reported orphans, name them with their URLs. Never delete Confluence content.

## Step 7 - Report and clean up

Per `.claude/docs/skill-contract.md → The contract`: pointer plus ≤ 5 lines. Include the page URLs, with PNGs grouped **by the page they attach to**. Then delete `workspace/tmp/confluence-{slug}/` so a sensitive report's bodies do not reach the next backup.

Append a daily-log line per `.claude/docs/daily-log-format.md`.

## Notes

- Report any visual whose `status` is not `attached`; its placeholder panel is still on the page naming the PNG, so the reader is not left with a silent gap.
- A rasterized subtree leaves no text duplicate, so whatever gets imaged stops being searchable. That is why the Step 3 scope matters.
- `updateConfluenceContent` replaces the whole body; the confirm says so.
- Markdown passthrough cannot express panels, expands, or inline cards, and is never rasterized. Use an HTML source when charts or those constructs matter.

## Portability

- The Atlassian host comes from `workspace/config.md`, never a hard-coded tenant. The credential comes from the keychain or the environment, never the repo.
- The targeting ladder's KB rung is skipped when `.domain-map.md` is absent.
- `tests/scripts/test-confluence-publish.sh` needs no credentials, network, or `workspace/`.
- Chrome and `gitleaks` are optional: without Chrome a visual reports `skipped:no-renderer` and keeps its placeholder; without `gitleaks` say so in the confirm rather than claiming the source was scanned.
