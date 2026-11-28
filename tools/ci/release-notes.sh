#!/usr/bin/env bash
# Print the changelog for tag $1: commit subjects since the previous release
# (any channel for alpha/beta tags, the previous stable for stable tags).
set -euo pipefail
tag=${1:?usage: $0 <tag>}
if [[ $tag == *-* ]]; then
  prev=$(git describe --tags --abbrev=0 --match 'v*' "$tag^" 2>/dev/null || true)
else
  prev=$(git describe --tags --abbrev=0 --match 'v*' --exclude 'v*-*' "$tag^" 2>/dev/null || true)
fi
notes=$(git log --no-merges --pretty='- %s' "${prev:+$prev..}$tag")
[[ -n $prev ]] && notes="Changes since $prev:"$'\n\n'"$notes"
printf '%s\n' "$notes"
