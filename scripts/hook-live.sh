#!/usr/bin/env bash
set -uo pipefail

[ "$#" -eq 1 ] || {
  echo "usage: hook-live.sh <clone>" >&2
  exit 2
}
clone=$1
hook="the pre-commit hook of $clone"

registered_in_config() {
  local key event name
  while read -r key event; do
    [ "$event" = pre-commit ] || continue
    name=${key#hook.}
    name=${name%.event}
    [ "$(git -C "$clone" config --type=bool --get "hook.$name.enabled" 2>/dev/null)" = false ] && continue
    git -C "$clone" config --get-all "hook.$name.command"
  done < <(git -C "$clone" config --get-regexp '^hook\..*\.event$' 2>/dev/null)
}

file=$(git -C "$clone" rev-parse --path-format=absolute --git-path hooks/pre-commit 2>/dev/null) || file="$clone/.git/hooks/pre-commit"
text=$(registered_in_config)
if [ -f "$file" ]; then
  written=$(<"$file") || {
    echo "$file cannot be read"
    exit 1
  }
  text="$written"$'\n'"$text"
fi
[ -n "${text//[[:space:]]/}" ] || {
  echo "$clone has no pre-commit hook, as a file or in git's config, so a commit runs none of the repo's checks"
  exit 1
}
programs=$(grep -oE '/nix/store/[^/[:space:]"]+/bin/[^/[:space:]";]+' <<<"$text") || {
  echo "$hook runs no program from the store, so it is not a hook the dev shell installed"
  exit 1
}
while IFS= read -r program; do
  [ -x "$program" ] || {
    echo "$hook runs $program, which is no longer in the store"
    exit 1
  }
done <<<"$programs"
config=$(grep -oE -- '--config="?[^"[:space:]]+' <<<"$text") || {
  echo "$hook names no --config, so the config it runs cannot be checked"
  exit 1
}
while IFS= read -r named; do
  named=${named#--config=}
  named="$clone/${named#\"}"
  [ -e "$named" ] || {
    echo "$hook runs the config $named, which no longer resolves"
    exit 1
  }
done <<<"$config"
