#!/usr/bin/env bash
# Mirror workspace/skills/ into a private git repo so extracted skills are
# version-controlled without entering this public repository. The mirror
# remote is read from a gitignored file, so no personal URL lands here.
set -euo pipefail
cd "$(dirname "$0")/../.."

remote_file="workspace/.skills-repo-remote"
if [[ ! -s $remote_file ]]; then
  echo "No mirror configured. Write the PRIVATE repo URL into $remote_file (one line), e.g.:" >&2
  echo "  git@github.com:<you>/<private-repo>.git" >&2
  echo "The mirrored files are your personal workspace content; a public remote would publish them." >&2
  exit 0
fi
# one line only: a trailing note or stray newline must not become part of the URL
remote="$(head -n 1 "$remote_file" | tr -d '[:space:]')"

mirror="workspace/tmp/skills-mirror"
mkdir -p "$mirror"
if [[ -d $mirror/.git ]]; then
  git -C "$mirror" fetch --quiet origin main
  git -C "$mirror" reset --hard origin/main
elif ! git clone --quiet "$remote" "$mirror"; then
  rm -rf "$mirror"
  exit 1
fi

mkdir -p "$mirror/skills"
if compgen -G "workspace/skills/*.md" > /dev/null; then
  cp workspace/skills/*.md "$mirror/skills/"
fi
# deletions propagate: drop mirrored files that no longer exist locally
for f in "$mirror"/skills/*.md; do
  [[ -e $f ]] || continue
  base="$(basename "$f")"
  if [[ ! -f "workspace/skills/$base" ]]; then
    git -C "$mirror" rm --quiet "skills/$base"
  fi
done

git -C "$mirror" add -A skills
if git -C "$mirror" diff --cached --quiet; then
  echo "skills mirror up to date"
  exit 0
fi
git -C "$mirror" commit --quiet -m "sync workspace skills $(date +%F)"
git -C "$mirror" push --quiet origin HEAD:main
echo "skills mirror pushed ($(find "$mirror/skills" -name '*.md' | wc -l | tr -d ' ') files)"
