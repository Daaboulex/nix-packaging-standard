#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

moved=$(bash "$here/move-action-pins.sh" "$here")
if [ -n "$moved" ]; then
  echo "follow-the-standard: moved the action pins of this repository's own workflows to the standard's:"
  printf '%s\n' "$moved"
fi

bash "$here/write-option-reference.sh" "$@"
