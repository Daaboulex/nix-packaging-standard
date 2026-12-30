#!/usr/bin/env bash
set -uo pipefail

usage="usage: gui-starts-bare.sh <name> <menu entries> <window seconds> <seconds> <program> [argument...]
Passes when the compositor of this session shows a top-level window of the program within the window seconds, and the program still runs the seconds after it.
Where the folder of menu entries has any, a Wayland window must name one of them as its application.
Runs inside a Weston session started with --debug and --xwayland, which lib.inBareSession gives it, and needs weston-debug on PATH."
[ $# -ge 5 ] || {
  echo "$usage" >&2
  exit 2
}
name=$1
menu_entries=$2
window_seconds=$3
seconds=$4
shift 4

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
[ "$shown" = no ] || timeout 5 weston-debug scene-graph >scene.log 2>&1 || true
kill "$app"
if [ "$shown" = no ]; then
  cat app.log scene.log
  echo "FAIL: $name kept running for $window_seconds seconds and the compositor never showed a top-level window of it, in $bare"
  exit 1
fi
shopt -s nullglob
entries=("$menu_entries"/*.desktop)
if [ "$shown" = Wayland ] && [ "${#entries[@]}" -gt 0 ]; then
  applications=$(sed -nE "s/.*\(role xdg_toplevel, .*top-level window( '.*')? of ([^']+)'\):$/\2/p" scene.log | sort -u)
  if ! grep -qixFf <(printf '%s\n' "${applications:-no application}") < <(
    for entry in "${entries[@]}"; do basename "$entry" .desktop; done
    sed -n 's/^StartupWMClass=//p' "${entries[@]}"
  ); then
    grep xdg_toplevel scene.log
    if [ -n "$applications" ]; then
      named="names $applications as its application, and no menu entry in $menu_entries has that as its file name or as StartupWMClass"
    else
      named="names no application"
    fi
    echo "FAIL: the window of $name $named, so a desktop shows it without its icon and apart from its launcher"
    exit 1
  fi
fi
echo "$name showed a top-level window on $shown and was still running $seconds seconds later, in $bare"
