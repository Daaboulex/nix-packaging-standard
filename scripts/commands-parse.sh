#!/usr/bin/env bash
set -uo pipefail

usage="usage: commands-parse.sh <program> <command> <script>...
Passes when the program takes every command it finds in the scripts. <command> is an extended regular expression that matches a line holding one, with the command as its first group.
A program that parses its arguments ends with status 2 on one it does not know, and with 1 at most when there is only no daemon to talk to."
[ $# -ge 3 ] || {
  echo "$usage" >&2
  exit 2
}
program=$1
command=$2
shift 2
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

takes() {
  status=0
  eval "$1" </dev/null >/dev/null 2>"$work/said" || status=$?
  [ "$status" -le 1 ]
}

if takes "$program no-such-command"; then
  echo "FAIL: $program does not refuse a command it does not have, so this check would prove nothing"
  exit 1
fi

# why: a last line without a line end would be left out, or joined to the next script
awk 1 "$@" >"$work/scripts" || exit 1
while IFS= read -r line; do
  if [[ $line =~ $command ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  elif [[ $line =~ ^[[:space:]]*"$program " ]]; then
    printf '%s\n' "$line" >>"$work/missed"
  fi
done <"$work/scripts" | sort -u >"$work/commands"
if [ -s "$work/missed" ]; then
  cat "$work/missed"
  echo "FAIL: $command matches none of these $(wc -l <"$work/missed") lines, and each starts with $program"
  exit 1
fi
if [ ! -s "$work/commands" ]; then
  echo "FAIL: no line of $* matches $command, so there is no command to try"
  exit 1
fi

refused=0
while IFS= read -r line; do
  if ! takes "$line"; then
    refused=$((refused + 1))
    echo "$program ends with status $status on: $line"
    cat "$work/said"
  fi
done <"$work/commands"
total=$(wc -l <"$work/commands")
if [ "$refused" -gt 0 ]; then
  echo "FAIL: $program refuses $refused of $total commands"
  exit 1
fi
echo "$program takes all $total commands"
