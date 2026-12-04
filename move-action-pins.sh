#!/usr/bin/env bash
set -euo pipefail

usage="usage: move-action-pins.sh <standard tree>; in the current repo's own workflows, moves each action the standard's workflows pin to the commit and version they pin"
std="${1:?$usage}"
[ -d "$std/.github/workflows" ] || {
  echo "move-action-pins: $std has no .github/workflows to read the pins from" >&2
  exit 1
}

pins=$(grep -rhoE 'uses: [^ @]+@[0-9a-f]{40}( # [^ ]+)?' "$std/.github/workflows" | sed 's/^uses: //' | sort -u)
twice=$(awk '{ split($1, p, "@"); if (seen[p[1]] && seen[p[1]] != p[2]) print p[1]; seen[p[1]] = p[2] }' <<<"$pins" | sort -u)
if [ -n "$twice" ]; then
  echo "move-action-pins: the standard pins these actions at more than one commit, so no single pin can be followed: ${twice//$'\n'/ }" >&2
  exit 1
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
printf '%s\n' "$pins" >"$work/pins"

while IFS= read -r file; do
  [ -n "$file" ] || continue
  awk -v name="$file" -v moves="$work/moves" '
    FNR == NR {
      split($1, p, "@")
      sha[p[1]] = p[2]
      version[p[1]] = (NF >= 3 ? $3 : "")
      next
    }
    match($0, /uses: [^ @]+@[0-9a-f]{40}( # [^ ]+)?/) {
      token = substr($0, RSTART, RLENGTH)
      split(substr(token, 7), t, " ")
      split(t[1], p, "@")
      if ((p[1] in sha) && p[2] != sha[p[1]]) {
        moved = "uses: " p[1] "@" sha[p[1]] (version[p[1]] != "" ? " # " version[p[1]] : "")
        $0 = substr($0, 1, RSTART - 1) moved substr($0, RSTART + RLENGTH)
        print name ": " p[1] " " p[2] " -> " sha[p[1]] >>moves
      }
    }
    FNR != NR { print }
  ' "$work/pins" "$file" >"$work/rewritten"
  if ! cmp -s "$work/rewritten" "$file"; then
    cat "$work/rewritten" >"$file"
  fi
done < <(git ls-files -- '.github/workflows/*.yml' '.github/workflows/*.yaml')

if [ -s "$work/moves" ]; then
  cat "$work/moves"
fi
