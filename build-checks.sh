#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'USAGE'
build-checks - build every check the flake in the current directory declares for one system, with
nix-fast-build sized to the machine it runs on. Every workflow and script builds through it. Its first line
names the machine: processor, cores, available memory and, on a hosted runner, the runner image.

  build-checks.sh <system>

  evaluation   one worker per EVAL_WORKER_MIB of available memory, at least one and at most one per
               core; each worker restarts once it passes EVAL_MAX_MEMORY_MIB
  build        one build task per core; how many builds really run at once stays nix's own max-jobs

  BUILD_WIDTH  one-build or one-core: one build task, the width retry-transient.sh narrows a run to after the
               kernel ended a build; unset, the full width above
  MEMINFO      the meminfo file to read the available memory from (default /proc/meminfo)
  CPUINFO      the cpuinfo file to read the processor's name from (default /proc/cpuinfo)

Exit: nix-fast-build's own exit code, or 2 on a usage error.
USAGE
}

[ "$#" -eq 1 ] || {
  usage >&2
  exit 2
}
system=$1

EVAL_MAX_MEMORY_MIB=4096
# why: a worker grows to its restart size, and the builds that run beside the evaluation need room too
EVAL_WORKER_MIB=$((EVAL_MAX_MEMORY_MIB * 3 / 2))

cores=$(nproc)
case ${BUILD_WIDTH:-} in
'') tasks=$cores narrowed="" ;;
one-build) tasks=1 narrowed=", narrowed to one build at a time" ;;
one-core) tasks=1 narrowed=", narrowed to one build at a time on one core" ;;
*)
  echo "build-checks: BUILD_WIDTH '$BUILD_WIDTH' is neither one-build nor one-core" >&2
  exit 2
  ;;
esac
available_kib=$(awk '/^MemAvailable:/ { print $2 }' "${MEMINFO:-/proc/meminfo}")
[[ $available_kib =~ ^[0-9]+$ ]] || {
  echo "build-checks: no MemAvailable in ${MEMINFO:-/proc/meminfo}" >&2
  exit 2
}
workers=$((available_kib / 1024 / EVAL_WORKER_MIB))
[ "$workers" -ge 1 ] || workers=1
[ "$workers" -le "$cores" ] || workers=$cores

processor=$(awk -F'[[:space:]]*:[[:space:]]*' '
  $1 == "model name" && model == "" { model = $2 }
  $1 == "CPU implementer" && implementer == "" { implementer = $2 }
  $1 == "CPU part" && part == "" { part = $2 }
  END { print (model != "" ? model : "implementer " implementer " part " part) }
' "${CPUINFO:-/proc/cpuinfo}")

echo "build-checks: runner $processor, $cores core(s), $((available_kib / 1024)) MiB available${ImageVersion:+, image ${ImageOS:-} $ImageVersion}"
echo "build-checks: $workers evaluation worker(s) for $((available_kib / 1024)) MiB available, $tasks build task(s) for $cores core(s)$narrowed"
# why: nix-fast-build drops a check built for any system but the runner's own, such as a 32-bit one, and says nothing
built_for=$(nix eval --json ".#checks.$system" --apply 'checks: map (check: check.system) (builtins.attrValues checks)' |
  jq -r --arg own "$system" '. + [$own] | unique | join(" ")')
echo "build-checks: the checks build for $built_for"
exec nix run --inputs-from . nixpkgs#nix-fast-build -- \
  -j "$tasks" --eval-workers "$workers" --eval-max-memory-size "$EVAL_MAX_MEMORY_MIB" \
  --systems "$built_for" --skip-cached --no-nom --flake ".#checks.$system"
