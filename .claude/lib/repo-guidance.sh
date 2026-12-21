# shellcheck shell=bash
# Shared by the two repo-guidance wrappers. Source it; do not execute it.
#
# Every tool call passes through the notice wrapper, so this decides in plain bash, with no
# subprocess, whether the call can touch another repository. A wrong yes costs one Python
# start and a wrong no loses a notice, so anything unclear is a yes. A path held in a variable
# other than the home directory is not seen.

# repo_guidance_may_leave_workspace <hook_json> <workspace_root> - return 0 for yes.
# Turns on nocasematch for a Windows root, so call it only from a hook's own process.
repo_guidance_may_leave_workspace() {
  # Byte matching keeps the scans below fast on a large tool response.
  local LC_ALL=C
  local json="$1" root="${2//\\//}" head text cwd form end inside=0
  # Where a word can start: the separators `words_of` in the Python body splits on, or
  # the letter of a JSON escape such as `\n`.
  local start='(^|[[:space:]"'\''`=;|&()<>,]|\\[nrt])'

  case "$json" in
    *'"hook_event_name":"PreCompact"'* | *'"hook_event_name": "PreCompact"'*) return 0 ;;
  esac
  case "$json" in
    *'"tool_input":'*) ;;
    *) return 0 ;;
  esac
  head=${json%%'"tool_input":'*}
  text=${json#*'"tool_input":'}

  # The root as it can appear in JSON: `D:/x`, `D:\\x`, and the Git Bash form `/d/x`.
  root=${root%/}
  [[ "$root" =~ ^/([a-zA-Z])(/.*)$ ]] && [[ "${OSTYPE:-}" == msys* || "${OSTYPE:-}" == cygwin* ]] \
    && root="${BASH_REMATCH[1]}:${BASH_REMATCH[2]}"
  local -a forms=("$root")
  if [[ "$root" =~ ^[a-zA-Z]:/ ]]; then
    shopt -s nocasematch
    forms+=("${root//\//\\\\}" "/${root:0:1}${root:2}")
  fi

  [[ "$head" =~ \"cwd\":\ ?\"([^\"]*)\" ]] || return 0
  cwd=${BASH_REMATCH[1]}
  for form in "${forms[@]}"; do
    [[ "$cwd" == "$form" || "$cwd" == "$form"/* || "$cwd" == "$form"\\* ]] && inside=1
  done
  ((inside)) || return 0

  # The file tools name one path. Their content can mention any other and touches none.
  if [[ "$head" =~ \"tool_name\":\ ?\"(Read|Edit|Write|MultiEdit)\" ]]; then
    [[ "$text" =~ \"file_path\":\ ?(\"[^\"]*\") ]] || return 0
    text=${BASH_REMATCH[1]}
  else
    # The cost of this cut grows with the square of the input, so a long input is a yes.
    form=${text:0:16384}
    end=${form%%'"tool_response":'*}
    [[ "$end" != "$form" || ${#text} -le 16384 ]] || return 0
    text=$end
  fi

  # Drop the workspace root only where the path component ends, so `nase-02-other` stays.
  for form in "${forms[@]}"; do
    for end in / \\ '"' "'" ' '; do
      text=${text//"$form$end"/"_$end"}
    done
  done
  text=${text//'/dev/null'/_}

  local slash="${start}/[^[:space:]\"\\]"
  local drive="${start}[A-Za-z]:(/|\\\\\\\\)"
  local unc='(\\){4}'
  local home='~(/|\\\\)|\$(\{?HOME|env:)'
  local parent="(${start}|[/\\\\])"'\.\.([^A-Za-z0-9.]|$)'
  local wsl="(${start}|[/\\\\])"'wsl(\.exe)?([^A-Za-z0-9_-]|$)'
  [[ "$text" =~ $slash || "$text" =~ $drive || "$text" =~ $unc || "$text" =~ $home \
    || "$text" =~ $parent || "$text" =~ $wsl ]]
}
