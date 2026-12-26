#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'USAGE'
push-verified - push the commit a run has verified, or leave it when the branch moved while the run built.

  push-verified.sh <built-on> <branch> <retry-event>

  <built-on>     the commit of <branch> the run built its change on
  <branch>       the branch that gets HEAD
  <retry-event>  the repository_dispatch type that starts the calling workflow

  A result is verified for the commit it was built on. When someone pushed in the meantime nothing is pushed, and
  the run is dispatched once more to build on the new commit. A run that is that retry leaves it to the next
  scheduled one.

Writes pushed=yes or pushed=no to $GITHUB_OUTPUT.
Exit: 0 in both cases, 1 when the push is refused although the branch stood still, 2 on a usage error.
USAGE
}

[ "$#" -eq 3 ] || {
  usage >&2
  exit 2
}
built_on=$1
branch=$2
retry=$3
with_token() { git -c credential.helper='!gh auth git-credential' "$@"; }

if with_token push origin "HEAD:refs/heads/$branch"; then
  echo "pushed=yes" >>"$GITHUB_OUTPUT"
  exit 0
fi

with_token fetch origin "$branch"
now=$(git rev-parse FETCH_HEAD)
if [ "$now" = "$built_on" ]; then
  echo "push-verified: the push was refused, and $branch still stands at $built_on" >&2
  exit 1
fi

echo "pushed=no" >>"$GITHUB_OUTPUT"
if [ "$GITHUB_EVENT_NAME" = repository_dispatch ]; then
  next="this run was the retry already, so the next scheduled run builds on the new commit"
else
  gh api "repos/$GITHUB_REPOSITORY/dispatches" -f event_type="$retry"
  next="the run starts once more on the new commit"
fi
echo "::notice::$branch moved from $built_on to $now while this run built, so nothing is pushed: $next"
