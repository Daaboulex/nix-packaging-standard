#!/usr/bin/env bash
set -euo pipefail

usage="usage: check-secretspec.sh <secretspec.toml> [name...]
Loads the manifest with secretspec itself, which reads no secret and no provider, and fails on anything secretspec says about it.
Then fails on each given name the manifest does not declare.
Needs secretspec and jq on PATH."
[ $# -ge 1 ] || {
  echo "$usage" >&2
  exit 2
}
manifest=$1
shift
[ -f "$manifest" ] || {
  echo "std-secretspec: no secretspec.toml at the top of the repo; std.secretspec.enable needs one that declares every secret the repo reads"
  exit 1
}

work=$(mktemp -d "${TMPDIR:-/tmp}/check-secretspec.XXXXXX")
trap 'rm -rf "$work"' EXIT
export HOME="$work/home"
mkdir -p "$HOME"

if ! SECRETSPEC_FILE="$manifest" secretspec schema >"$work/declared.json" 2>"$work/said"; then
  cat "$work/said"
  echo "std-secretspec: secretspec does not load secretspec.toml, as above"
  exit 1
fi
if [ -s "$work/said" ]; then
  cat "$work/said"
  echo "std-secretspec: secretspec loads secretspec.toml and has the above to say about it; a field it ignores has no effect"
  exit 1
fi
if ! declared=$(jq -r '.properties // {} | keys[]' "$work/declared.json"); then
  echo "std-secretspec: could not read the names secretspec lists as declared"
  exit 1
fi

undeclared=()
for name in "$@"; do
  grep -qxF -- "$name" <<<"$declared" || undeclared+=("$name")
done
if [ "${#undeclared[@]}" -gt 0 ]; then
  echo "std-secretspec: the repo reads these names and secretspec.toml does not declare them: ${undeclared[*]}"
  exit 1
fi
echo "std-secretspec: secretspec loads secretspec.toml, and it declares each of the $# name(s) the repo reads"
