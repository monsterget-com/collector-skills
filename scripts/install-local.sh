#!/usr/bin/env bash
# install-local.sh — copy collector skills from this repo into
# ${MONSTERGET_HOME:-$HOME/.monsterget}/skills.
#
# Usage:
#   scripts/install-local.sh                       # all collectors
#   scripts/install-local.sh tiktok-collector      # just one
#   scripts/install-local.sh --list                # what is in this repo
#
# This only copies skill folders. It never touches state.json / version.json,
# never installs a browser extension, and never logs anyone in — those are the
# human steps described in each skill's INSTALL.md.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="${MONSTERGET_HOME:-$HOME/.monsterget}/skills"

available() {
  local dir
  for dir in "$ROOT"/skills/*/; do
    [ -f "${dir}SKILL.md" ] && basename "$dir"
  done
}

if [ "${1:-}" = "--list" ]; then
  available
  exit 0
fi

if [ "$#" -eq 0 ]; then
  skills=()
  while IFS= read -r name; do skills+=("$name"); done < <(available)
else
  skills=("$@")
fi

mkdir -p "$DEST"
for skill in "${skills[@]}"; do
  if [ ! -f "$ROOT/skills/$skill/SKILL.md" ]; then
    echo "missing skill: $skill (expected $ROOT/skills/$skill/SKILL.md)" >&2
    exit 1
  fi
  mkdir -p "$DEST/$skill"
  cp -R "$ROOT/skills/$skill/." "$DEST/$skill/"
  echo "installed $skill -> $DEST/$skill"
done

cat <<EOF

Installed into $DEST

Next, two human steps (no script can do these):
  1. install the MonsterGet browser extension: https://monsterget.com/install
  2. log in to monsterget.com, then to the site you want to scrape

Then call a collector from any business skill, or directly:
  bash "$DEST/tiktok-collector/scripts/run-scrape.sh" /tiktok-search-video query "mike tyson" 20
EOF
