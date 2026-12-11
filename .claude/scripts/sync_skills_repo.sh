#!/usr/bin/env bash
# Mirror workspace/skills/ into a private git repo so extracted skills are
# version-controlled without entering this public repository. The mirror
# remote is read from a gitignored file, so no personal URL lands here.
set -euo pipefail
cd "$(dirname "$0")/../.."

remote_file="workspace/.skills-repo-remote"
if [[ ! -s $remote_file ]]; then
  echo "No mirror configured. Write the private repo URL into $remote_file, e.g.:" >&2
  echo "  git@github.com:<you>/<private-repo>.git" >&2
  exit 0
fi
remote="$(tr -d '[:space:]' < "$remote_file")"

mirror="workspace/tmp/skills-mirror"
mkdir -p "$mirror"
if [[ -d $mirror/.git ]]; then
  git -C "$mirror" fetch origin main
  git -C "$mirror" reset --hard origin/main
else
  git clone --quiet "$remote" "$mirror"
fi

mkdir -p "$mirror/skills"
if compgen -G "workspace/skills/*.md" > /dev/null; then
  cp workspace/skills/*.md "$mirror/skills/"
fi

git -C "$mirror" add -A skills
if git -C "$mirror" diff --cached --quiet; then
  echo "skills mirror up to date"
  exit 0
fi
git -C "$mirror" commit --quiet -m "sync workspace skills $(date +%F)"
git -C "$mirror" push --quiet origin HEAD:main
echo "skills mirror pushed ($(find "$mirror/skills" -name '*.md' | wc -l | tr -d ' ') files)"
