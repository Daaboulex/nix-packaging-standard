#!/usr/bin/env bash
set -euo pipefail

already_built="${1:-}"
os_release=${OS_RELEASE:-/etc/os-release}
version=$(sed -n 's/^VERSION_ID="\([0-9.]*\)"$/\1/p' "$os_release")
if ! grep -qx 'ID=ubuntu' "$os_release" || [ -z "$version" ]; then
  echo "declared-runners: this runs on ubuntu-latest, because the ARM runner takes its version, and $os_release names no Ubuntu version" >&2
  exit 1
fi
declared=$(nix eval --json .#checks --apply 'checks: builtins.filter (system: builtins.getAttr system checks != { }) (builtins.attrNames checks)')
runners=$(jq -c --arg already_built "$already_built" --arg arm "ubuntu-$version-arm" '
  { "x86_64-linux": "ubuntu-latest", "aarch64-linux": $arm } as $runner_for
  | map(select(. != $already_built) | $runner_for[.] // error("declared-runners: no GitHub runner builds \(.)"))
' <<<"$declared")
if [ -z "$already_built" ] && [ "$runners" = "[]" ]; then
  echo "declared-runners: the flake declares checks on no system, so nothing would verify it" >&2
  exit 1
fi
printf '%s\n' "$runners"
