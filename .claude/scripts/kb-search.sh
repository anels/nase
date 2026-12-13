#!/usr/bin/env bash
# requires bash 3.2+ (macOS default)
# kb-search.sh — Search KB files with filters, weighted relevance, and fuzzy fallback
#
# Usage: bash .claude/scripts/kb-search.sh [query] [in:general|projects|ops|cross-project] \
#              [tag:<tag>] [since:YYYY-MM-DD] [confidence:low|medium|high] \
#              [mentions:<path-or-fragment>] [--with-score] [--full] [--max-entry-lines N]
#
# Output: matched KB entries sorted by relevance + freshness, printed to stdout
# Exit 0: results found; Exit 2: no results; Exit 1: usage error
#
# When `mentions:<path>` is given without a query, the path itself is used as
# the query — answers "which KB entries reference this file/folder?" before edit.
#
# `mentions:` may be repeated. Several paths are swept once and rendered as one section
# per path, which is why a caller with ten changed paths pays one file walk instead of
# ten. One path renders exactly as it did before.
#
# One difference in the multi-path form: there is no fuzzy fallback. A path that would
# have fuzzy-matched alone gets none, whether or not a sibling path had hits. The
# fallback splits the joined paths into words and attributes any two-word hit to no
# particular path, so it would print entries under no `mentions:` header at all; and
# per-path fallback would cost an extra sweep for every path with no mentions, which is
# the common case. Splitting a file path into its segments and reporting whatever they
# hit is noise rather than a mention.
#
# Examples:
#   bash .claude/scripts/kb-search.sh "caching"
#   bash .claude/scripts/kb-search.sh "auth gotcha" in:projects tag:gotcha
#   bash .claude/scripts/kb-search.sh "EF Core" since:2026-01-01 confidence:high
#   bash .claude/scripts/kb-search.sh mentions:src/auth/handler.ts
#   bash .claude/scripts/kb-search.sh "timeout" mentions:src/checkout/

set -uo pipefail
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

log_kb_search_result() {
  local file_path="$1"
  local section_title="${2:-}"
  command -v python3 >/dev/null 2>&1 || return 0
  local args=(record --file "$file_path" --access search-result --source kb-search)
  # The matched entry's own heading, so the usage report can rank sections inside a
  # file instead of only whole files. Stripped of its `#` marks and trailing space.
  [ -n "$section_title" ] && args+=(--section "$section_title")
  # No --session: kb-usage-log.py reads the session id from the environment
  # itself (CLAUDE_CODE_SESSION_ID first), so the chain lives in one place.
  python3 "$SCRIPT_DIR/kb-usage-log.py" "${args[@]}" >/dev/null 2>&1 || true
}


QUERY_TERMS=()
DOMAIN_FILTER=""
TAG_FILTER=""
SINCE_DATE=""
CONF_FILTER=""
MENTIONS_PATHS=()
SHOW_SCORE=0
FULL_OUTPUT=0
MAX_ENTRY_LINES=24

while [ "$#" -gt 0 ]; do
  arg="$1"
  case "$arg" in
    --with-score) SHOW_SCORE=1 ;;
    --full)       FULL_OUTPUT=1 ;;
    --max-entry-lines)
      shift
      if ! [[ "${1:-}" =~ ^[0-9]+$ ]] || [ "${1:-0}" -lt 1 ]; then
        echo "ERROR: --max-entry-lines requires a positive integer" >&2
        exit 1
      fi
      MAX_ENTRY_LINES="$1" ;;
    --max-entry-lines=*)
      value="${arg#--max-entry-lines=}"
      if ! [[ "$value" =~ ^[0-9]+$ ]] || [ "$value" -lt 1 ]; then
        echo "ERROR: --max-entry-lines requires a positive integer" >&2
        exit 1
      fi
      MAX_ENTRY_LINES="$value" ;;
    in:*)        DOMAIN_FILTER="${arg#in:}" ;;
    tag:*)       TAG_FILTER="${arg#tag:}" ;;
    since:*)     SINCE_DATE="${arg#since:}" ;;
    confidence:*)CONF_FILTER="${arg#confidence:}" ;;
    mentions:*)  MENTIONS_PATHS+=("${arg#mentions:}") ;;
    *)           QUERY_TERMS+=("$arg") ;;
  esac
  shift
done

QUERY="${QUERY_TERMS[*]:-}"
# If no query but mentions: provided, the paths act as the query, answering "which KB
# entries reference this file or folder?" out of the box. Several paths become several
# search terms, and the results are rendered per path from the one sweep.
MENTIONS_AS_QUERY=0
if [ -z "$QUERY" ] && [ "${#MENTIONS_PATHS[@]}" -gt 0 ]; then
  MENTIONS_AS_QUERY=1
  QUERY="${MENTIONS_PATHS[*]}"
fi
if [ -z "$QUERY" ]; then
  echo "Usage: kb-search.sh <query> [in:general|projects|ops|cross-project] [tag:<tag>] [since:YYYY-MM-DD] [confidence:low|medium|high] [mentions:<path>] [--with-score] [--full] [--max-entry-lines N]" >&2
  exit 1
fi

# Derive once: is the mentions: filter a distinct extra constraint, or did it
# already act as the query (in which case per-entry re-filtering is redundant —
# every surviving entry already contains the path via the file-level grep).
# When a path is also the query, every surviving entry already contains it, so the
# per-entry re-check is redundant. It is a real extra constraint only alongside a
# separate query, which is the single-path case; several paths plus a query would mean
# "contains all of them", which no caller asks for.
MENTIONS_EXTRA=""
if [ "$MENTIONS_AS_QUERY" -eq 0 ] && [ "${#MENTIONS_PATHS[@]}" -eq 1 ]; then
  MENTIONS_EXTRA="${MENTIONS_PATHS[0]}"
fi
if [ "$MENTIONS_AS_QUERY" -eq 0 ] && [ "${#MENTIONS_PATHS[@]}" -gt 1 ]; then
  echo "ERROR: several mentions: paths need to act as the query; drop the separate query" >&2
  exit 1
fi

# ── determine search scope ─────────────────────────────────────────────────────
KB_ROOT="workspace/kb"
# Run from another directory, the relative root finds nothing and looks like "no results".
# Fall back to the workspace this script belongs to; results stay workspace-relative.
if [ ! -d "$KB_ROOT" ] && [ -d "$SCRIPT_DIR/../../$KB_ROOT" ]; then
  cd "$SCRIPT_DIR/../.." || exit 1
fi
case "$DOMAIN_FILTER" in
  general)      SEARCH_DIRS=("$KB_ROOT/general") ;;
  projects)     SEARCH_DIRS=("$KB_ROOT/projects") ;;
  ops)          SEARCH_DIRS=("$KB_ROOT/ops") ;;
  cross-project)SEARCH_DIRS=("$KB_ROOT/cross-project") ;;
  "")           SEARCH_DIRS=("$KB_ROOT") ;;
  *)
    echo "ERROR: unknown domain filter 'in:${DOMAIN_FILTER}'. Use: general, projects, ops, cross-project" >&2
    exit 1 ;;
esac


KB_FILES_TMP=$(mktemp)
# Reserved folders: keep in step with RESERVED_KB_SUBTREES in nase_domain_map.py.
find "${SEARCH_DIRS[@]}" -name "*.md" -not -name ".domain-map.md" -not -path "*/.domain-map.d/*" -not -path "$KB_ROOT/projects/verification/*" 2>/dev/null | sort > "$KB_FILES_TMP"

if [ ! -s "$KB_FILES_TMP" ]; then
  echo "No KB files found under: ${SEARCH_DIRS[*]}" >&2
  rm -f "$KB_FILES_TMP"
  exit 2
fi

# ── search function ───────────────────────────────────────────────────────────
# One awk pass per KB file does the whole per-entry job: find the matches, extract each
# match's enclosing section, apply the since/tag/confidence/mentions filters, and score
# the survivors. It emits one finished record per surviving section, so the shell loop
# below only has to pick the freshness date and append.
#
# The `\x1f` encode belongs here rather than in the shell: bash 3.2, the macOS default,
# is quadratic in a global pattern substitution, so an encode per entry does not scale.
# See the render loop's `tr` for the measurement.
#
# A section is the nearest enclosing `###`, `##`, or file `#` heading with nested
# headings kept inside, which supports dated entries and current-state sections alike.
#
# Inputs arrive through the environment, not -v: awk expands escape sequences in a -v
# assignment, and the terms below are regex-escaped with backslashes.
# Emits: score, entry date (`0000-00-00` when the section has no dated heading), the
# 1-based indices of the terms this entry contains, and the section text with newlines
# encoded as \x1f, the encoding the results file uses.
extract_scored_blocks() {
  local file="$1"
  KB_SEARCH_TERMS="$2" \
  KB_SINCE="$SINCE_DATE" \
  KB_TAG="$TAG_FILTER" \
  KB_CONFIDENCE="$CONF_FILTER" \
  KB_MENTIONS_EXTRA="$MENTIONS_EXTRA" \
  awk '
    function heading_level(line) {
      if (line ~ /^###### /) return 6
      if (line ~ /^##### /) return 5
      if (line ~ /^#### /) return 4
      if (line ~ /^### /) return 3
      if (line ~ /^## /) return 2
      if (line ~ /^# /) return 1
      return 0
    }

    # The entry date a `##` or `###` heading carries, or "" when it carries none. Accepts a
    # leading date (`## 2026-05-01 title`) and a trailing one (`## Title (2026-05-01)`,
    # `## Ad hoc <dash> 2026-05-01`). A `since` heading is a window, not an entry date.
    # Plain classes, because BSD awk has no `{n}` interval support.
    function heading_date(line,   rest, date_re) {
      date_re = "[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]"
      if (line !~ /^###? /) return ""
      rest = line
      sub(/^###? /, "", rest)
      if (rest ~ ("^" date_re)) return substr(rest, 1, 10)
      if (tolower(rest) ~ /since /) return ""
      if (match(rest, "[ (]" date_re "[)]?[ \t\r]*$")) return substr(rest, RSTART + 1, 10)
      return ""
    }

    # Scoring counts occurrences, not matching lines - several hits on one line each count,
    # which is the contract `grep -Fio <needle> | wc -l` set. The needle is the
    # regex-escaped term, so `gsub` still matches literally.
    function occurrences(haystack, needle_regex,   copy) {
      if (needle_regex == "") return 0
      copy = haystack
      return gsub(needle_regex, "", copy)
    }

    function join_lines(from, to,   i, out) {
      out = ""
      for (i = from; i <= to; i++) out = out (i == from ? "" : "\n") buf[i]
      return out
    }

    # A line that starts with the label and also contains the wanted value, both
    # case-insensitively. Replaces a grep for the label piped into a fixed-string grep
    # for the value. No apostrophes in here: the whole program sits inside shell single
    # quotes, and a stray one ends them.
    function field_matches(text, label, wanted,   n, i, parts, low) {
      n = split(text, parts, "\n")
      for (i = 1; i <= n; i++) {
        low = tolower(parts[i])
        if (index(low, tolower(label)) == 1 && index(low, tolower(wanted)) > 0) return 1
      }
      return 0
    }

    # `**Confidence:** high` is the unwritten default, so an entry with no field is high.
    # Both `**Confidence:**` and `**Confidence**:` spellings occur in the KB.
    # Compare the first word of the value, so `low` does not match inside "flow".
    function confidence_matches(text, wanted,   n, i, parts, low, found, rest) {
      n = split(text, parts, "\n")
      found = 0
      for (i = 1; i <= n; i++) {
        low = tolower(parts[i])
        if (match(low, /\*\*confidence(:\*\*|\*\*:)/)) {
          found = 1
          rest = substr(low, RSTART + RLENGTH)
          sub(/^[ \t]*/, "", rest)
          if (match(rest, /^[a-z]+/) && substr(rest, 1, RLENGTH) == tolower(wanted)) return 1
        }
      }
      return !found && tolower(wanted) == "high"
    }

    function line_matches(low,   i) {
      for (i = 1; i <= term_count; i++) {
        if (low ~ match_regex[i]) return 1
      }
      return 0
    }

    BEGIN {
      US = sprintf("%c", 31)
      # Escaping only adds backslashes before metacharacters, so lowercasing the
      # regex-escaped terms is still safe.
      term_count = split(ENVIRON["KB_SEARCH_TERMS"], terms, US)
      for (i = 1; i <= term_count; i++) {
        lower_terms[i] = tolower(terms[i])
        # A short plain word (NAT, EF, DB) matches as a whole word. As a substring it
        # hits "alternative", "native" and "international", and the real entries drown.
        # Longer terms and anything with punctuation (paths, flags, `C++`) stay
        # substring matches, because "folder" must still find "folders". The boundary is
        # spelled out rather than `\b`, which BSD awk does not support. An underscore
        # is a boundary so `env` still finds `env_var`, and a trailing `s` is allowed
        # so `test` still finds `tests`.
        if (length(lower_terms[i]) <= 4 && lower_terms[i] ~ /^[a-z0-9]+$/) {
          match_regex[i] = "(^|[^a-z0-9])" lower_terms[i] "s?([^a-z0-9]|$)"
        } else {
          match_regex[i] = lower_terms[i]
        }
      }
      since = ENVIRON["KB_SINCE"]
      tag = ENVIRON["KB_TAG"]
      confidence = ENVIRON["KB_CONFIDENCE"]
      mentions_extra = ENVIRON["KB_MENTIONS_EXTRA"]
      section_count = 0
      current = 0
    }

    {
      buf[NR] = $0
      # Track fenced code so a shell comment such as `# install step` is not read as a
      # heading. The fence delimiter line itself never counts as a heading either.
      fence_hit = 0
      fence_line = $0
      sub(/\r$/, "", fence_line)   # a CRLF closing fence must still close
      if (match(fence_line, /^ ? ? ?(```+|~~~+)/)) {
        fence_hit = 1
        fence_mark = substr(fence_line, RSTART, RLENGTH)
        sub(/^ +/, "", fence_mark)
        if (fence_char == "") {
          fence_char = substr(fence_mark, 1, 1)
          fence_len = length(fence_mark)
        } else if (substr(fence_mark, 1, 1) == fence_char && length(fence_mark) >= fence_len \
                   && substr(fence_line, RSTART + RLENGTH) ~ /^[ \t]*$/) {
          fence_char = ""
        }
      }
      in_fence[NR] = (fence_hit || fence_char != "") ? 1 : 0
      level = in_fence[NR] ? 0 : heading_level($0)
      if (level >= 1 && level <= 3) {
        section_count++
        section_start[section_count] = NR
        section_level[section_count] = level
        current = section_count
      }
      owner[NR] = current
      if (line_matches(tolower($0))) match_line[NR] = 1
    }

    END {
      last_end = 0
      for (line = 1; line <= NR; line++) {
        if (!(line in match_line)) continue
        if (last_end && line <= last_end) continue
        section = owner[line]
        if (section == 0) continue

        start = section_start[section]
        boundary_level = section_level[section] == 1 ? 2 : section_level[section]
        end = NR
        for (next_section = section + 1; next_section <= section_count; next_section++) {
          if (section_level[next_section] <= boundary_level) {
            end = section_start[next_section] - 1
            break
          }
        }
        if (line > end) continue

        # Claim the whole section before the filters run, so one section yields at most
        # one result however many of its lines matched.
        last_end = end

        # A sentinel rather than an empty string when the section carries no dated
        # heading. Tab is IFS whitespace, so the reader collapses adjacent tabs: an
        # empty middle field shifts the entry text into the date variable and leaves
        # the entry empty, which dropped every undated section. The shell already
        # substitutes this same value when it has no date to work with.
        entry_date = "0000-00-00"
        for (i = start; i <= end; i++) {
          if (!in_fence[i] && (found_date = heading_date(buf[i])) != "") {
            entry_date = found_date
            break
          }
        }

        if (since != "" && entry_date != "0000-00-00" && entry_date < since) continue

        entry = join_lines(start, end)

        if (tag != "" && !field_matches(entry, "**Tags:**", tag)) continue
        if (confidence != "" && !confidence_matches(entry, confidence)) continue
        if (mentions_extra != "" && index(entry, mentions_extra) == 0) continue

        header_line = tolower(buf[start])
        body = tolower(join_lines(start + 1, end))

        header_hits = 0
        body_hits = 0
        matched_terms = ""
        for (i = 1; i <= term_count; i++) {
          term_header = occurrences(header_line, match_regex[i])
          term_body = occurrences(body, match_regex[i])
          header_hits += term_header
          body_hits += term_body
          # Which terms this entry actually holds, so a caller sweeping several paths at
          # once can render a section per path without a second pass over the files.
          if (term_header + term_body > 0) {
            matched_terms = matched_terms (matched_terms == "" ? "" : ",") i
          }
        }
        score = header_hits * 2 + body_hits
        # Never empty: the alternation matched a line inside this entry, so some term
        # occurs in it. An empty middle field would collapse under the tab IFS used to
        # read this record back.
        if (matched_terms == "") matched_terms = "0"

        encoded = entry
        gsub(/\n/, US, encoded)
        print score "\t" entry_date "\t" matched_terms "\t" encoded
      }
    }
  ' "$file"
}


TMPDIR_SEARCH=$(mktemp -d)
trap 'rm -rf "$TMPDIR_SEARCH"; rm -f "$KB_FILES_TMP"' EXIT

RESULTS_FILE="$TMPDIR_SEARCH/results.txt"
TOP_RESULTS_FILE="$TMPDIR_SEARCH/top-results.txt"
FUZZY=false

# Detect stat dialect once. On Linux, `stat -f` means filesystem-info mode and
# silently succeeds with a multi-line dump — corrupting downstream tab records.
if stat -c '%y' "$KB_FILES_TMP" >/dev/null 2>&1; then
  STAT_KIND="gnu"
else
  STAT_KIND="bsd"
fi

file_mtime_for() {
  local f="$1"
  if [ "$STAT_KIND" = "gnu" ]; then
    stat -c '%y' "$f" 2>/dev/null | cut -d' ' -f1
  else
    stat -f '%Sm' -t '%Y-%m-%d' "$f" 2>/dev/null
  fi
}

run_search() {
  local terms=("$@")
  # Escape regex metacharacters in each term so a literal `|` in user input is not
  # interpreted as ERE alternation. `term_list` is the escaped terms, \x1f separated;
  # awk builds the per-term match and scoring regexes from it.
  local term_list=""
  local term escaped
  for term in "${terms[@]}"; do
    escaped=$(printf '%s' "$term" | sed 's/[][\\^$.*+?(){}|]/\\&/g')
    if [ -z "$term_list" ]; then
      term_list="$escaped"
    else
      term_list="$term_list"$'\x1f'"$escaped"
    fi
  done

  : > "$RESULTS_FILE"

  while IFS= read -r kb_file; do
    [ -f "$kb_file" ] || continue

    # File mtime — once per file, not per entry. STAT_KIND chosen above.
    local file_mtime
    file_mtime=$(file_mtime_for "$kb_file")

    local score entry_date matched_terms entry_enc fresh_date
    while IFS=$'\t' read -r score entry_date matched_terms entry_enc; do
      [ -n "$entry_enc" ] || continue

      # Freshness: prefer newer of entry date vs file mtime
      fresh_date="$entry_date"
      if [[ -n "$file_mtime" ]] && [[ "$file_mtime" > "$fresh_date" ]]; then
        fresh_date="$file_mtime"
      fi

      # Result record: score, freshness, matched term indices, file, entry. The entry's
      # newlines are already \x1f encoded, so the record stays one line.
      printf '%s\t%s\t%s\t%s\t%s\n' \
        "$score" "${fresh_date:-0000-00-00}" "$matched_terms" "$kb_file" "$entry_enc" \
        >> "$RESULTS_FILE"
    done < <(extract_scored_blocks "$kb_file" "$term_list")
  done < "$KB_FILES_TMP"
}

# Try exact search first. Several mentions: paths are several terms, so that one sweep
# can answer for all of them; anything else stays a single term, as before.
if [ "$MENTIONS_AS_QUERY" -eq 1 ] && [ "${#MENTIONS_PATHS[@]}" -gt 1 ]; then
  run_search "${MENTIONS_PATHS[@]}"
else
  run_search "$QUERY"
fi

# Fuzzy fallback if no results. Several mentions: paths never fuzzy-match (see header).
MULTI_MENTIONS=0
[ "$MENTIONS_AS_QUERY" -eq 1 ] && [ "${#MENTIONS_PATHS[@]}" -gt 1 ] && MULTI_MENTIONS=1
if [ ! -s "$RESULTS_FILE" ] && [ "$MULTI_MENTIONS" -eq 0 ]; then

  IFS=' -_' read -ra RAW_PARTS <<< "$QUERY"
  # Words under three characters ("ai", "of", "to") match everywhere and carry no
  # signal. Drop them unless that would leave fewer than two words to search.
  PARTS=()
  for part in "${RAW_PARTS[@]}"; do
    [ "${#part}" -ge 3 ] && PARTS+=("$part")
  done
  [ ${#PARTS[@]} -lt 2 ] && PARTS=("${RAW_PARTS[@]}")
  if [ ${#PARTS[@]} -ge 2 ]; then
    FUZZY=true
    run_search "${PARTS[@]}"
    # Matching any one word returned hundreds of entries for a four-word query (one
    # real session saw 241 to 1641 "partial matches", none usable). Keep an entry only
    # when it holds at least two of the words, three once the query has four or more.
    # Field 3 lists the matched term indices.
    awk -F'\t' -v need="$(( ${#PARTS[@]} >= 4 ? 3 : 2 ))" '{ if (split($3, hit, ",") >= need) print }' \
      "$RESULTS_FILE" > "$RESULTS_FILE.fuzzy" && mv "$RESULTS_FILE.fuzzy" "$RESULTS_FILE"
  fi
fi

if [ ! -s "$RESULTS_FILE" ]; then
  echo "No KB entries found for \"${QUERY}\"${DOMAIN_FILTER:+ in:$DOMAIN_FILTER}${TAG_FILTER:+ tag:$TAG_FILTER}${SINCE_DATE:+ since:$SINCE_DATE}${CONF_FILTER:+ confidence:$CONF_FILTER}${MENTIONS_EXTRA:+ mentions:$MENTIONS_EXTRA}."
  echo ""
  echo "Suggestions:"
  echo "  - Try broader terms or individual keywords"
  echo "  - Run /nase:learn ${QUERY} to research and add this topic"
  exit 2
fi


FILTER_LABEL=""
[ -n "$DOMAIN_FILTER" ] && FILTER_LABEL+=" in:$DOMAIN_FILTER"
[ -n "$TAG_FILTER" ]    && FILTER_LABEL+=" tag:$TAG_FILTER"
[ -n "$SINCE_DATE" ]    && FILTER_LABEL+=" since:$SINCE_DATE"
[ -n "$CONF_FILTER" ]   && FILTER_LABEL+=" confidence:$CONF_FILTER"
[ -n "$MENTIONS_EXTRA" ] && FILTER_LABEL+=" mentions:$MENTIONS_EXTRA"

# Entries whose matched-term field includes this 1-based index. Called once per path when
# several are swept together; with an empty index it passes everything through, which is
# the single-section path and byte-identical to the pre-change output.
select_for_term() {
  local index="$1" source="$2" target="$3"
  if [ -z "$index" ]; then
    cp "$source" "$target"
    return 0
  fi
  awk -F'\t' -v want="$index" '
    {
      count = split($3, terms, ",")
      for (i = 1; i <= count; i++) {
        if (terms[i] == want) {
          print
          next
        }
      }
    }
  ' "$source" > "$target"
}

# One rendered section: header, top ten by relevance, telemetry, entries.
render_section() {
  local label="$1" term_index="$2"
  local section_file="$TMPDIR_SEARCH/section.txt"
  select_for_term "$term_index" "$RESULTS_FILE" "$section_file"

  local result_count
  result_count=$(wc -l < "$section_file" | tr -d ' ')
  if [ "$result_count" -eq 0 ]; then
    echo "## KB Search — \"${label}\" · no results${FILTER_LABEL}"
    echo ""
    echo "---"
    echo ""
    return 1
  fi

  if [ "$FUZZY" = true ]; then
    echo "## KB Search — \"${label}\" · ${result_count} partial match(es)"
    echo "⚠️  No exact match. Showing partial matches."
  else
    echo "## KB Search — \"${label}\" · ${result_count} result(s)${FILTER_LABEL}"
  fi
  echo ""

  # Sort: by score desc, then freshness desc, then file asc; take top 10.
  sort -t$'\t' -k1,1rn -k2,2r -k4,4 "$section_file" | head -10 > "$TOP_RESULTS_FILE"

  # Name the truncation. A header count of 23 above ten printed entries otherwise
  # reads as "these are the results".
  local shown_count
  shown_count=$(wc -l < "$TOP_RESULTS_FILE" | tr -d ' ')
  if [ "$result_count" -gt "$shown_count" ]; then
    echo "Showing the top ${shown_count} of ${result_count} by relevance; narrow the query or add a filter to see the rest."
    # Where the hidden hits sit, so the filter to add is obvious: `in:<area>` takes
    # exactly these names. Path is workspace/kb/<area>/<file>.
    if [ -z "$DOMAIN_FILTER" ]; then
      echo "Hits by area (narrow with in:<area>): $(cut -f4 "$section_file" | awk -F/ '{a = ($3 ~ /^(general|projects|ops|cross-project)$/) ? $3 : "other"; c[a]++} END {for (a in c) print c[a], a}' | sort -rn | awk '{printf "%s%s %s", (NR > 1 ? ", " : ""), $2, $1}')"
    fi
    echo ""
  fi

  while IFS=$'\t' read -r _score _fresh _terms kb_file entry; do
    [ -n "$kb_file" ] || continue
    # The entry text opens with its own heading line; that heading is the section
    # the report ranks. Only a heading line counts: anything else is entry body,
    # and recording it would rank a content fragment as a section. The dedup
    # window in kb-usage-log.py collapses same-section repeats.
    first_line=$(printf '%s' "$entry" | tr '\037' '\n' | sed -n '1p')
    case "$first_line" in
      \#*) section_title=$(printf '%s' "$first_line" | sed 's/^##* *//;s/ *$//') ;;
      *) section_title="" ;;
    esac
    log_kb_search_result "$kb_file" "$section_title"
  done < "$TOP_RESULTS_FILE"

  local score fresh_date matched_terms kb_file entry decoded total_lines remaining
  while IFS=$'\t' read -r score fresh_date matched_terms kb_file entry; do
    if [ "$SHOW_SCORE" -eq 1 ]; then
      echo "**Score:** $score"
    fi
    echo "**File:** \`${kb_file}\`"
    # `tr`, not a global pattern substitution. bash 3.2 is the macOS default and its
    # global pattern substitution is quadratic: measured at 17 seconds for one 32 KB
    # entry with 400 separators, against 0.011 seconds through `tr`. The subprocess is
    # the fast path here, which is the opposite of what it looks like.
    decoded=$(printf '%s' "$entry" | tr '\037' '\n')
    if [ "$FULL_OUTPUT" -eq 1 ]; then
      printf '%s\n' "$decoded"
    else
      total_lines=$(printf '%s\n' "$decoded" | wc -l | tr -d ' ')
      printf '%s\n' "$decoded" | sed -n "1,${MAX_ENTRY_LINES}p"
      if [ "$total_lines" -gt "$MAX_ENTRY_LINES" ]; then
        remaining=$((total_lines - MAX_ENTRY_LINES))
        echo "... (${remaining} more lines; rerun with --full to show complete entries)"
      fi
    fi
    echo ""
    echo "---"
    echo ""
  done < "$TOP_RESULTS_FILE"
  return 0
}

if [ "$MENTIONS_AS_QUERY" -eq 1 ] && [ "${#MENTIONS_PATHS[@]}" -gt 1 ]; then
  # One section per path, from the single sweep above. Exit 0 when any path had a hit,
  # so a caller reading the exit code still learns whether the sweep found anything.
  ANY_RESULTS=1
  for path_index in "${!MENTIONS_PATHS[@]}"; do
    render_section "mentions:${MENTIONS_PATHS[$path_index]}" "$((path_index + 1))" && ANY_RESULTS=0
  done
  exit "$ANY_RESULTS"
fi

render_section "$QUERY" ""
