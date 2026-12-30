#!/usr/bin/env bash
set -euo pipefail

usage="usage: runtime-lookups.sh <script> <absent>
Runs the script, traces each program it starts with 'traced <program> [argument...]', and fails when one of them asked for a command or a shared library that was in none of the places it looked.
absent names a file with one '<name>TAB<reason>' line for each name that may be missing."
[ $# -eq 2 ] || {
  echo "$usage" >&2
  exit 2
}
script=$1
absent=$2
work=$(mktemp -d)
export RUNTIME_LOOKUPS_TRACE="$work/trace"
mkdir -p "$RUNTIME_LOOKUPS_TRACE" "$work/bin"

cat >"$work/bin/traced" <<TRACED
#!$BASH
exec $(type -P strace) --seccomp-bpf -ff -qq -s 4096 -e signal=none \\
  -e trace=execve,?open,openat,?access,faccessat,?faccessat2,?stat,?lstat,?newfstatat,?statx,?readlink,readlinkat \\
  -o "\$RUNTIME_LOOKUPS_TRACE/process" $(type -P env) PATH=/on-no-path/bin:/on-no-path/sbin "\$@"
TRACED
chmod +x "$work/bin/traced"

status=0
PATH="$work/bin:$PATH" bash -euo pipefail "$script" || status=$?
[ "$status" -eq 0 ] || {
  echo "FAIL: the script ended with $status before the lookups could be read"
  exit 1
}

shopt -s nullglob
traces=("$RUNTIME_LOOKUPS_TRACE"/process.*)
[ "${#traces[@]}" -gt 0 ] || {
  echo "FAIL: the script traced no program, so this check proves nothing; start the program with 'traced <program>'"
  exit 1
}

# why: libepoxy, in every GTK program, asks for libGLX.so.1 before libGL.so.1, and no Linux has a library of that name; every Python looks beside itself for pyvenv.cfg and a ._pth file, which are no commands
awk -v on_no_system=libGLX.so.1 -v beside_python='^(pyvenv[.]cfg|python[0-9.]*[.]_pth)$' '
  function of_any_version(library) {
    sub(/\.so.*/, "", library)
    return library
  }
  match($0, /"[^"]*"/) {
    path = substr($0, RSTART + 1, RLENGTH - 2)
    if (path !~ /^\/.*[^\/]$/) next
    name = folder = path
    sub(/.*\//, "", name)
    sub(/\/[^\/]*$/, "", folder)
    gone = $0 ~ /= -1 (ENOENT|ENOTDIR)/
    found = !gone && $0 !~ /= -1 /
    if (name ~ /^lib.*\.so(\.[0-9]+)*$/ && name !~ /\.(abi3|cpython-[^.]*)\.so$/) kind = "library"
    else if (folder ~ /\/s?bin$/ && name !~ beside_python) kind = "command"
    else next
    if (name == on_no_system) next
    if (kind == "library" && found) loaded[FILENAME, of_any_version(name)] = 1
    if (kind == "library" && gone) wanted[FILENAME, name] = 1
    if (found) got[kind, name] = 1
    else if (gone && !((kind, name, folder) in tried)) {
      tried[kind, name, folder] = 1
      places[kind, name]++
    }
  }
  END {
    for (key in wanted) {
      split(key, part, SUBSEP)
      if (!((part[1], of_any_version(part[2])) in loaded)) unmet[part[2]] = 1
    }
    for (key in places) {
      split(key, part, SUBSEP)
      if (part[1] == "library" ? part[2] in unmet || key in got : places[key] > 1) print part[1] "\t" part[2] "\t" ((key in got) ? "found" : "missing")
    }
  }
' "${traces[@]}" | sort >"$work/lookups"

failed=0
while IFS=$'\t' read -r kind name state; do
  reason=$(awk -F '\t' -v name="$name" '$1 == name { print $2 }' "$absent")
  if [ "$state" = missing ] && [ -z "$reason" ]; then
    echo "FAIL: the program asked for the $kind $name and it is in none of the places it looked. Give it to the program, or name it in absent with the reason it may be missing"
    failed=1
  elif [ "$state" = missing ]; then
    echo "ok: the $kind $name is missing, as declared: $reason"
  elif [ -n "$reason" ]; then
    echo "FAIL: absent names the $kind $name, and the program found it. Take the name out"
    failed=1
  fi
done <"$work/lookups"
[ "$failed" -eq 0 ] || exit 1
echo "every other command and library the program asked for was there (processes traced: ${#traces[@]})"
