#!/usr/bin/env bash
set -uo pipefail

usage() {
  cat <<'USAGE'
retry-transient - run a command, retrying it after a failure the classifier names transient-infra, and running it
again narrower after one it names out-of-memory.

  retry-transient.sh <log> <budget-seconds> [--reset-tree] -- <command> [args]...

  <log>            receives the final attempt's output, so the report classifies the failure that stood
  <budget-seconds> no retry starts unless its backoff plus the last attempt's duration still fit in it
  --reset-tree     before a retry, restore the checked-out tree and empty $GITHUB_OUTPUT, so the retry
                   starts from what the first attempt saw instead of the rewrite a failed attempt left

  RETRY_BACKOFFS   seconds to wait before each retry of a transient failure (default "60 300 900")

  out-of-memory    runs again at once, with no backoff and none of RETRY_BACKOFFS spent, one step narrower each
                   time: one build at a time (max-jobs = 1 added to NIX_CONFIG, BUILD_WIDTH=one-build), then one
                   build at a time on one core (cores = 1 added too, BUILD_WIDTH=one-core); a transient retry
                   keeps the width it has, and a run that passed narrowed says the width it fit at

Exit: the final attempt's own exit code, or 2 on a usage error.
USAGE
}

[ "$#" -ge 4 ] || {
  usage >&2
  exit 2
}
log=$1
budget=$2
shift 2
[[ $budget =~ ^[0-9]+$ ]] || {
  echo "retry-transient: the budget '$budget' is not a whole number of seconds" >&2
  exit 2
}
reset=no
if [ "$1" = --reset-tree ]; then
  reset=yes
  shift
fi
[ "$1" = -- ] || {
  usage >&2
  exit 2
}
shift
[ "$#" -gt 0 ] || {
  usage >&2
  exit 2
}

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
attempt=$(mktemp)
cls=$(mktemp)
trap 'rm -f "$attempt" "$cls"' EXIT

run() {
  local began=$SECONDS
  "$@" 2>&1 | tee "$attempt"
  rc=${PIPESTATUS[0]}
  took=$((SECONDS - began))
}

classify() {
  : >"$cls"
  GITHUB_OUTPUT="$cls" bash "$here/classify-build-failure.sh" "$attempt"
}

width=full
described() {
  case $1 in
  full) echo "at full width" ;;
  one-build) echo "with one build at a time" ;;
  one-core) echo "with one build at a time on one core" ;;
  esac
}
narrow() {
  case $width in
  full)
    width=one-build
    NIX_CONFIG=${NIX_CONFIG:+$NIX_CONFIG$'\n'}'max-jobs = 1'
    ;;
  one-build)
    width=one-core
    NIX_CONFIG+=$'\ncores = 1'
    ;;
  esac
  export NIX_CONFIG BUILD_WIDTH=$width
}

read -ra backoffs <<<"${RETRY_BACKOFFS:-60 300 900}"
retries=0
start=$SECONDS
run "$@"
while [ "$rc" -ne 0 ]; do
  classify
  if grep -qx 'class=out-of-memory' "$cls"; then
    if [ "$width" = one-core ]; then
      echo "::error::a single build on one core alone passed the memory budget (exit $rc), so this runner cannot build it"
      break
    fi
    if [ $((SECONDS - start + took)) -gt "$budget" ]; then
      echo "::warning::not narrowing: another ${took}s attempt would pass the ${budget}s budget"
      break
    fi
    ended=$(described "$width")
    narrow
    echo "::warning::the kernel ended a build past the memory budget $ended (exit $rc); running it again at once $(described "$width")"
  elif grep -qx 'class=transient-infra' "$cls" && [ "$retries" -lt "${#backoffs[@]}" ]; then
    backoff=${backoffs[retries]}
    retries=$((retries + 1))
    if [ $((SECONDS - start + backoff + took)) -gt "$budget" ]; then
      echo "::warning::not retrying: the wait of ${backoff}s and another ${took}s attempt would pass the ${budget}s budget"
      break
    fi
    echo "::warning::transient fetch failure (exit $rc); retrying in ${backoff}s"
    sleep "$backoff"
  else
    break
  fi
  if [ "$reset" = yes ]; then
    if ! { git reset -q --hard HEAD && git clean -qfd; }; then
      echo "::error::could not restore the checked-out tree before the retry"
      break
    fi
    [ -z "${GITHUB_OUTPUT:-}" ] || : >"$GITHUB_OUTPUT"
  fi
  run "$@"
done
if [ "$rc" -eq 0 ] && [ "$width" != full ]; then
  echo "::notice::the run fit the memory budget only $(described "$width"); its builds have outgrown full width"
fi
cp "$attempt" "$log"
exit "$rc"
