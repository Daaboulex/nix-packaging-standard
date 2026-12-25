#!/usr/bin/env bash
set -uo pipefail

usage="usage: gui-starts-bare.sh <name> <window seconds> <seconds> <program> [argument...]
Passes when the compositor of this session shows a top-level window of the program within the window seconds, and the program still runs the seconds after it.
Runs inside a Weston session started with --debug and --xwayland, which lib.inBareSession gives it, and needs weston-debug on PATH."
[ $# -ge 4 ] || {
  echo "$usage" >&2
  exit 2
}
name=$1
window_seconds=$2
seconds=$3
shift 3

PYTHONFAULTHANDLER=1 QT_FORCE_STDERR_LOGGING=1 "$@" >app.log 2>&1 &
app=$!
runs() {
  kill -0 "$app" 2>/dev/null
}
shown=no
deadline=$((SECONDS + window_seconds))
while runs && [ "$shown" = no ] && [ "$SECONDS" -lt "$deadline" ]; do
  if ! timeout 5 weston-debug scene-graph >scene.log 2>&1; then
    sleep 0.5
  elif grep -q '(role xdg_toplevel, ' scene.log; then
    shown=Wayland
  elif grep -q "(role xwayland, .*'top-level window" scene.log; then
    shown=X11
  else
    sleep 0.5
  fi
done
deadline=$((SECONDS + seconds))
while runs && [ "$shown" != no ] && [ "$SECONDS" -lt "$deadline" ]; do
  sleep 0.5
done

bare="a session with no desktop data, no config, no portals and no bus services"
if ! runs; then
  wait "$app"
  status=$?
  cat app.log
  if [ "$shown" != no ]; then
    echo "FAIL: $name showed a window and then exited with $status, in $bare"
  else
    echo "FAIL: $name exited with $status and showed no window, in $bare"
  fi
  exit 1
fi
kill "$app"
if [ "$shown" = no ]; then
  cat app.log scene.log
  echo "FAIL: $name kept running for $window_seconds seconds and the compositor never showed a top-level window of it, in $bare"
  exit 1
fi
echo "$name showed a top-level window on $shown and was still running $seconds seconds later, in $bare"
