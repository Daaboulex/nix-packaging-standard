#!/usr/bin/env bash
set -uo pipefail

usage="usage: gui-starts-bare.sh <name> <seconds> <program> [argument...]
Passes when the compositor of this session shows a top-level window of the program and the program is still running after the seconds.
Runs inside a Weston session started with --debug, which lib.inBareSession gives it, and needs weston-debug on PATH."
[ $# -ge 3 ] || {
  echo "$usage" >&2
  exit 2
}
name=$1
seconds=$2
shift 2

PYTHONFAULTHANDLER=1 timeout "$seconds" "$@" >app.log 2>&1 &
app=$!
shown=no
while kill -0 "$app" 2>/dev/null; do
  if timeout 5 weston-debug scene-graph >scene.log 2>&1 && grep -q '(role xdg_toplevel, ' scene.log; then
    shown=yes
  fi
  sleep 0.5
done
wait "$app"
status=$?

bare="a session with no desktop data, no config, no portals and no bus services"
if [ "$status" -ne 124 ]; then
  cat app.log
  if [ "$shown" = yes ]; then
    echo "FAIL: $name showed a window and then exited with $status within $seconds seconds, in $bare"
  else
    echo "FAIL: $name exited with $status within $seconds seconds and showed no window, in $bare"
  fi
  exit 1
fi
if [ "$shown" != yes ]; then
  cat app.log scene.log
  echo "FAIL: $name kept running for $seconds seconds and the compositor never showed a top-level window of it, in $bare"
  exit 1
fi
echo "$name showed a top-level window and was still running after $seconds seconds, in $bare"
