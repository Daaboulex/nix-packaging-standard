#!/usr/bin/env bash
set -euo pipefail

usage="usage: PKG_REPOS_DIR=<dir> fleet-repos.sh [--local] [repo...]
Prints one line per consumer under PKG_REPOS_DIR, or per named repo that is one, tab-separated: active or dormant, the repo, and the reason it is dormant.
A consumer is a git clone that holds .github/update.json. It is dormant when that file sets dormant, or when GitHub has it archived.
--local asks GitHub nothing and goes by the file alone."
STD="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPOS_DIR="${PKG_REPOS_DIR:?set PKG_REPOS_DIR to the directory holding the consumer clones}"

local_only=0
declare -A named=()
for arg in "$@"; do
  case "$arg" in
  --local) local_only=1 ;;
  -h | --help)
    echo "$usage"
    exit 0
    ;;
  -*)
    echo "fleet-repos: unknown option '$arg'" >&2
    echo "$usage" >&2
    exit 2
    ;;
  *) named["$arg"]=1 ;;
  esac
done
[ -d "$REPOS_DIR" ] || {
  echo "fleet-repos: PKG_REPOS_DIR '$REPOS_DIR' is not a directory" >&2
  exit 2
}

while IFS= read -r dir; do
  repo=${dir##*/}
  [ -e "$dir/.git" ] && [ -f "$dir/.github/update.json" ] || continue
  [ "$dir" -ef "$STD" ] && continue
  [ "${#named[@]}" -eq 0 ] || [ -n "${named[$repo]:-}" ] || continue
  if ! reason=$(jq -r '.dormant // empty' "$dir/.github/update.json"); then
    echo "fleet-repos: $repo/.github/update.json does not parse, so it cannot say the repo is dormant" >&2
    reason=""
  fi
  if [ -z "$reason" ] && [ "$local_only" -eq 0 ]; then
    origin=$(git -C "$dir" config --get remote.origin.url) || origin=""
    case "$origin" in
    *github.com[:/]*)
      archived=$(gh repo view "$origin" --json isArchived --jq .isArchived) || {
        echo "fleet-repos: could not ask GitHub whether $repo is archived; --local asks nothing" >&2
        exit 1
      }
      [ "$archived" != true ] || reason="archived on GitHub"
      ;;
    esac
  fi
  if [ -n "$reason" ]; then
    printf 'dormant\t%s\t%s\n' "$repo" "$reason"
  else
    printf 'active\t%s\t\n' "$repo"
  fi
done < <(find "$REPOS_DIR" -maxdepth 1 -mindepth 1 -type d | sort)
