#!/usr/bin/env bash
set -uo pipefail

usage="usage: gui-starts-bare.sh <name> <seconds> <program> [argument...]
Starts the program in a session that holds nothing a desktop provides: a headless compositor, an empty home, no desktop data, no config, a session bus with no services.
Passes when the compositor shows a top-level window of it and the program is still running after the seconds.
Needs weston, weston-debug and dbus-run-session on PATH, and a TMPDIR it may fill."
[ $# -ge 3 ] || {
  echo "$usage" >&2
  exit 2
}
name=$1
seconds=$2
shift 2

work=$(mktemp -d "${TMPDIR:-/tmp}/gui-starts-bare.XXXXXX")
compositor=""
stop() {
  [ -z "$compositor" ] || kill "$compositor" 2>/dev/null
  rm -rf "$work"
}
trap stop EXIT

export HOME="$work/home" XDG_RUNTIME_DIR="$work/runtime" XDG_CONFIG_DIRS="$work/no-config" XDG_DATA_DIRS=""
export XDG_CONFIG_HOME="$HOME/.config" XDG_DATA_HOME="$HOME/.local/share" XDG_CACHE_HOME="$HOME/.cache" XDG_STATE_HOME="$HOME/.local/state"
unset DISPLAY DBUS_SESSION_BUS_ADDRESS XDG_CURRENT_DESKTOP XDG_SESSION_TYPE
mkdir -p "$HOME" "$XDG_RUNTIME_DIR" "$XDG_CONFIG_DIRS" "$work/no-services"
chmod 700 "$XDG_RUNTIME_DIR"
cat >"$work/session.conf" <<EOF
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN" "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>unix:dir=$XDG_RUNTIME_DIR</listen>
  <auth>EXTERNAL</auth>
  <servicedir>$work/no-services</servicedir>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
EOF

weston --backend=headless --renderer=pixman --socket=wayland-bare --idle-time=0 --debug >"$work/weston.log" 2>&1 &
compositor=$!
for _ in $(seq 100); do
  [ -S "$XDG_RUNTIME_DIR/wayland-bare" ] && break
  sleep 0.1
done
[ -S "$XDG_RUNTIME_DIR/wayland-bare" ] || {
  cat "$work/weston.log"
  echo "FAIL: the headless compositor did not start, so $name was not started"
  exit 1
}
export WAYLAND_DISPLAY=wayland-bare

PYTHONFAULTHANDLER=1 dbus-run-session --config-file="$work/session.conf" -- timeout "$seconds" "$@" >"$work/app.log" 2>&1 &
app=$!
shown=no
while kill -0 "$app" 2>/dev/null; do
  if scene=$(timeout 5 weston-debug scene-graph 2>"$work/scene.err"); then
    case "$scene" in *"(role xdg_toplevel, "*) shown=yes ;; esac
  elif ! kill -0 "$compositor" 2>/dev/null; then
    cat "$work/weston.log"
    echo "FAIL: the headless compositor stopped while $name ran"
    exit 1
  fi
  sleep 0.5
done
wait "$app"
status=$?

bare="a session with no desktop data, no config, no portals and no bus services"
if [ "$status" -ne 124 ]; then
  cat "$work/app.log"
  if [ "$shown" = yes ]; then
    echo "FAIL: $name showed a window and then exited with $status within $seconds seconds, in $bare"
  else
    echo "FAIL: $name exited with $status within $seconds seconds and showed no window, in $bare"
  fi
  exit 1
fi
if [ "$shown" != yes ]; then
  cat "$work/app.log"
  echo "FAIL: $name kept running for $seconds seconds and the compositor never showed a top-level window of it, in $bare"
  exit 1
fi
echo "$name showed a top-level window and was still running after $seconds seconds, in $bare"
