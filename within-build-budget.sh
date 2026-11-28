#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'USAGE'
within-build-budget - run a command and the Nix daemon in one systemd slice whose memory the kernel bounds, so
evaluation and every build share one budget and the runner agent keeps what it needs to stay alive.

  within-build-budget.sh <command> [argument]...

  budget     the available memory less RUNNER_AGENT_RESERVE_MIB, with no swap; past it the kernel ends the
             largest process in the slice, a builder or the command, and the runner lives on
  MEMINFO    the meminfo file to read the available memory from (default /proc/meminfo)

Exit: the command's own exit code; 2 on a usage error; 1 when the budget cannot be set (no MemAvailable, no
passwordless sudo, no systemctl), and then the command is not run. A caller that reads 2 as "try again later"
must not read a missing budget that way.
USAGE
}

[ "$#" -ge 1 ] || {
  usage >&2
  exit 2
}
refuse() {
  echo "::error::within-build-budget: $1; the command is not run without a memory budget" >&2
  exit 1
}

RUNNER_AGENT_RESERVE_MIB=1024
available_kib=$(awk '/^MemAvailable:/ { print $2 }' "${MEMINFO:-/proc/meminfo}")
[[ $available_kib =~ ^[0-9]+$ ]] || refuse "no MemAvailable in ${MEMINFO:-/proc/meminfo}"
budget_mib=$((available_kib / 1024 - RUNNER_AGENT_RESERVE_MIB))
[ "$budget_mib" -gt 0 ] || refuse "$((available_kib / 1024)) MiB available leaves nothing beside the $RUNNER_AGENT_RESERVE_MIB MiB the runner agent keeps"
for tool in systemctl systemd-run; do
  command -v "$tool" >/dev/null || refuse "no $tool on PATH"
done
sudo -n true || refuse "sudo asks for a password"
slice=stdbudget.slice

sudo mkdir -p /run/systemd/system/nix-daemon.service.d
printf '[Slice]\nMemoryMax=%sM\nMemorySwapMax=0\n' "$budget_mib" | sudo tee "/run/systemd/system/$slice" >/dev/null
printf '[Service]\nSlice=%s\nOOMPolicy=continue\n' "$slice" | sudo tee /run/systemd/system/nix-daemon.service.d/stdbudget.conf >/dev/null
sudo systemctl daemon-reload
sudo systemctl restart nix-daemon.service
echo "within-build-budget: evaluation and builds share $budget_mib MiB; past it the kernel ends the largest process in the slice, not the runner"
callers_environment=$(mktemp)
trap 'rm -f "$callers_environment"' EXIT
declare -px >"$callers_environment"
# why: one runner image refuses sudo -E, so the environment reaches the scope as a file it reads and removes
sudo systemd-run --quiet --scope --slice="$slice" -p OOMPolicy=continue --uid="$(id -u)" --gid="$(id -g)" \
  bash -c 'source "$1"; rm -f "$1"; shift; exec "$@"' within-build-budget "$callers_environment" "$@"
