#!/usr/bin/env bash
set -euo pipefail

for knob in kernel.apparmor_restrict_unprivileged_userns kernel.apparmor_restrict_unprivileged_unconfined; do
  f="/proc/sys/${knob//.//}"
  [ -e "$f" ] || continue
  sudo sysctl -w "$knob=0"
done
unshare --user --map-root-user true || {
  echo "::error::this runner refuses an unprivileged user namespace, so nothing wrapped in bwrap can be built or verified here"
  exit 1
}
