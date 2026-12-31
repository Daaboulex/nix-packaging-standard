#!/usr/bin/env bash
# Behavioral regression tests for the canonical update.sh, exercised end-to-end
# against stubbed curl/git/nix (no network; only Test 34 builds a one-line
# fixture derivation with the real nix). Guards the three defects fixed 2026-05:
#   1. tagFilter ignored in github-release  -> foreign namespace ("android/*") selected
#   2. no trackOnly mode                    -> version-read failure on hand-mirrored repos
#   3. version clobber                      -> a commit-tracked package lost its version
set -uo pipefail
# why: no test reads standard input, and a socket there makes a bash that starts with an empty environment read the machine's bashrc files
exec </dev/null

STD="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UPDATE="$STD/update.sh"
FIXTURES="$STD/tests/fixtures"
# why: the PATH stubs must be executable, and the temp directory may be mounted noexec where the repo's .devshell/ is not
mkdir -p "$STD/.devshell/work" || exit 1
WORK="$(mktemp -d "$STD/.devshell/work/tests.XXXXXX")" || exit 1
trap 'rm -rf "$WORK"' EXIT
# why: Nix prints nothing for what it already built, so a test that reads a passing build's output puts this in the build
this_run="${WORK##*.}"
export GIT_CEILING_DIRECTORIES="$WORK"

pass=0 fail=0
ok() {
  pass=$((pass + 1))
  printf '  ok   %s\n' "$1"
}
no() {
  fail=$((fail + 1))
  printf '  FAIL %s\n' "$1"
}
check() { # check <desc> <expected> <actual>
  if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (expected '$2', got '$3')"; fi
}

# Stub bin: curl emits $STUB_CURL_FILE; git ls-remote emits $STUB_GIT_REV;
# nix flake-check is ok, nix build emits $STUB_NIX_MISMATCH once (then succeeds).
BIN="$WORK/bin"
mkdir -p "$BIN"
cat >"$BIN/curl" <<'SH'
#!/usr/bin/env bash
[ -n "${STUB_CURL_ARGS:-}" ] && printf '%s\n' "$*" >>"$STUB_CURL_ARGS"
if [ -n "${STUB_CURL_STATUS:-}" ]; then
  for a in "$@"; do
    case "$a" in
    -[a-zA-Z]*S*) echo "curl: (22) The requested URL returned error: $STUB_CURL_STATUS" >&2 ;;
    esac
  done
  exit 22
fi
for a in "$@"; do
  case "$a" in
  https://api.github.com/repos/*)
    asked="${a#https://api.github.com/repos/}"
    case "$asked" in
    */*/*) ;;
    */*)
      printf '{"full_name":"%s"}\n' "${STUB_CURL_HOME:-$asked}"
      exit 0
      ;;
    esac
    ;;
  esac
  case "$a" in
  *raw.githubusercontent*)
    [ -n "${STUB_CURL_RAW_FILE:-}" ] && { cat "$STUB_CURL_RAW_FILE"; exit 0; }
    ;;
  */tags*)
    [ -n "${STUB_CURL_TAGS_FILE:-}" ] && { cat "$STUB_CURL_TAGS_FILE" || exit 1; exit 0; }
    ;;
  */compare/*)
    [ -n "${STUB_CURL_COMPARE_FILE:-}" ] && { cat "$STUB_CURL_COMPARE_FILE" || exit 1; exit 0; }
    ;;
  */git/trees/*)
    [ -n "${STUB_CURL_TREE_FILE:-}" ] && { cat "$STUB_CURL_TREE_FILE" || exit 1; exit 0; }
    ;;
  esac
done
# Paged list endpoints: serve $STUB_CURL_PAGE_DIR/page<N>.json, empty past the
# end, so the pagination walk can be exercised without a network.
if [ -n "${STUB_CURL_PAGE_DIR:-}" ]; then
  page=1
  for a in "$@"; do
    case "$a" in
    *page=*)
      page="${a##*page=}"
      page="${page%%&*}"
      ;;
    esac
  done
  [ -f "$STUB_CURL_PAGE_DIR/page$page.json" ] &&
    { cat "$STUB_CURL_PAGE_DIR/page$page.json"; exit 0; }
  echo '[]'
  exit 0
fi
cat "$STUB_CURL_FILE"
SH
STUB_REAL_GIT=$(command -v git)
export STUB_REAL_GIT
cat >"$BIN/git" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "ls-remote" ] && [ -n "${STUB_GIT_FAIL_ONCE:-}" ] && [ -f "$STUB_GIT_FAIL_ONCE" ]; then
  rm -f "$STUB_GIT_FAIL_ONCE"
  echo "stub: ls-remote failed once" >&2
  exit 128
fi
if [ "${1:-}" = "ls-remote" ]; then
  case "$*" in
    *--tags*) printf '%s' "${STUB_GIT_TAGS:-}"; exit 0 ;;
  esac
  printf '%s\trefs/heads/main\n' "$STUB_GIT_REV"
  exit 0
fi
exec "$STUB_REAL_GIT" "$@"
SH
cat >"$BIN/nix" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"prefetch-file"*)
    [ -n "${STUB_PREFETCH_FAIL:-}" ] && { echo "stub: the prefetch says why it failed" >&2; exit 1; }
    printf '{"hash":"sha256-%s="}\n' \
      "$(printf '%s' "${@: -1}" | sha256sum | cut -c1-43)"
    exit 0 ;;
  *"flake check --no-build"*) exit 0 ;;
  *"flake check"*)
    [ -n "${STUB_CHECKS_KILL:-}" ] && kill -TERM "$PPID"
    [ -n "${STUB_CHECKS_FAIL:-}" ] && { echo "stub: a check in the suite failed" >&2; exit 1; }
    exit 0 ;;
  "eval "*) echo true; exit 0 ;;
  *build*)
    [ -f "$STUB_NIX_FLAG" ] && exit 0
    : >"$STUB_NIX_FLAG"
    [ -n "${STUB_NIX_MISMATCH:-}" ] && cat "$STUB_NIX_MISMATCH"
    exit 1 ;;
  *) exit 0 ;;
esac
SH
# `file` stub: classify by ELF magic (7f 45 4c 46) so the elf-verify test is
# deterministic and host-independent — real `file` may be absent (e.g. a
# minimal NixOS) and we don't want the test to depend on its exact wording.
cat >"$BIN/file" <<'SH'
#!/usr/bin/env bash
p="${@: -1}"
if [ "$(head -c4 "$p" 2>/dev/null | od -An -tx1 | tr -d ' \n')" = "7f454c46" ]; then
  echo "$p: ELF 64-bit LSB executable"
else
  echo "$p: ASCII text"
fi
SH
# `sleep` stub: the updater's fetch retry backs off 2s+4s+8s, which is real
# behavior worth keeping and 14s of dead wall-clock to test against.
printf '#!/usr/bin/env bash\nexit 0\n' >"$BIN/sleep"
chmod +x "$BIN/curl" "$BIN/git" "$BIN/nix" "$BIN/file" "$BIN/sleep"

# why: the updater asks git itself for a commit's day, so the tests give it one real commit, made on a day no run falls on
UPSTREAM="$WORK/upstream"
UPSTREAM_DAY=2026-01-02
{
  git init -q "$UPSTREAM" &&
    GIT_AUTHOR_DATE="2020-02-02T12:00:00Z" GIT_COMMITTER_DATE="${UPSTREAM_DAY}T12:00:00Z" \
      git -C "$UPSTREAM" -c user.name=t -c user.email=t@localhost commit -q --allow-empty -m one &&
    UPSTREAM_REV=$(git -C "$UPSTREAM" rev-parse HEAD)
} || exit 1

run_update() { # run_update <repodir> [<update.sh argument>]  -> sets RC; outputs in <repodir>/out.env
  local dir="$1"
  (
    cd "$dir" && GITHUB_OUTPUT="$dir/out.env" PATH="$BIN:$PATH" \
      STUB_CURL_FILE="${STUB_CURL_FILE:-}" STUB_GIT_REV="${STUB_GIT_REV:-}" \
      STUB_CURL_RAW_FILE="${STUB_CURL_RAW_FILE:-}" \
      STUB_CURL_TAGS_FILE="${STUB_CURL_TAGS_FILE:-}" \
      STUB_NIX_MISMATCH="${STUB_NIX_MISMATCH:-}" STUB_NIX_FLAG="$dir/.nixflag" \
      STUB_CHECKS_FAIL="${STUB_CHECKS_FAIL:-}" \
      STUB_PREFETCH_FAIL="${STUB_PREFETCH_FAIL:-}" \
      STUB_GIT_TAGS="${STUB_GIT_TAGS:-}" \
      STUB_GIT_FAIL_ONCE="${STUB_GIT_FAIL_ONCE:-}" \
      STUB_CURL_ARGS="${STUB_CURL_ARGS:-}" STUB_CURL_STATUS="${STUB_CURL_STATUS:-}" \
      GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0="url.$UPSTREAM.insteadOf" GIT_CONFIG_VALUE_0=u \
      GIT_CONFIG_KEY_1="url.$UPSTREAM.insteadOf" GIT_CONFIG_VALUE_1=https://github.com/o/r \
      bash "$UPDATE" "${@:2}" >"$dir/log" 2>&1
  )
  RC=$?
}
get() { grep -E "^$2=" "$1/out.env" 2>/dev/null | tail -1 | cut -d= -f2-; }

# ---- Test 1: tagFilter excludes a foreign namespace ------------------------
echo "Test 1: github-release tagFilter skips android/*"
d="$WORK/t1"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x",
  "upstream": { "type": "github-release", "owner": "o", "repo": "r", "tagFilter": "^[0-9]" },
  "packageFile": "version.json", "hashes": [] }
JSON
printf '{ "version": "2026.2", "rev": "x", "hash": "sha256-x", "date": "x" }\n' >"$d/version.json"
STUB_CURL_FILE="$STD/tests/fixtures/mullvad-releases.json" run_update "$d"
check "selected desktop 2026.2, not android/2026.5" "2026.2" "$(get "$d" new_version)"
check "recognised up-to-date (no spurious update)" "false" "$(get "$d" updated)"

# ---- Test 2a: trackOnly detects drift, files reminder, writes nothing ------
echo "Test 2a: trackOnly drift -> remirror-needed, marker untouched"
d="$WORK/t2"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x",
  "upstream": { "type": "github-commit", "owner": "o", "repo": "r", "branch": "master" },
  "trackOnly": true, "trackFile": "upstream-version.json", "trackKey": "commit" }
JSON
printf '{ "commit": "aaaaaaa", "date": "x" }\n' >"$d/upstream-version.json"
printf '{ "sha": "bbbbbbbb000000000000000000000000000000000" }\n' >"$WORK/commit.json"
before="$(cat "$d/upstream-version.json")"
STUB_CURL_FILE="$WORK/commit.json" run_update "$d"
check "drift exits 1" "1" "$RC"
check "error_type remirror-needed" "remirror-needed" "$(get "$d" error_type)"
check "marker file NOT rewritten" "$before" "$(cat "$d/upstream-version.json")"

# ---- Test 2b: trackOnly already current -> clean no-op ---------------------
echo "Test 2b: trackOnly up-to-date -> exit 0, no update"
d="$WORK/t2b"
mkdir -p "$d/.github"
cp "$WORK/t2/.github/update.json" "$d/.github/update.json"
printf '{ "commit": "bbbbbbbb", "date": "x" }\n' >"$d/upstream-version.json"
STUB_CURL_FILE="$WORK/commit.json" run_update "$d"
check "up-to-date exits 0" "0" "$RC"
check "updated=false" "false" "$(get "$d" updated)"

echo "Test 2e: a file ledger lets the marker move by itself only past files nobody ported"
ledger_fixture() { # ledger_fixture <dir> <marker>
  mkdir -p "$1/.github"
  cp "$WORK/t2/.github/update.json" "$1/.github/update.json"
  cat >"$1/upstream-version.json" <<JSON
{
  "repo": "o/r",
  "commit": "$2",
  "date": "2026-01-01",
  "files": {
    "usr/lib/sysctl.d/tuning.conf": { "decision": "ported" },
    "usr/lib/modprobe.d/gpu.conf": { "decision": "left-to-nixos" },
    "usr/bin/tool": { "decision": "not-ported" }
  }
}
JSON
}
compare_of() { # compare_of <file> <status> <path>
  cat >"$1" <<JSON
{ "commits": [ { "commit": { "committer": { "date": "2026-02-03T04:05:06Z" } } } ],
  "files": [ { "filename": "$3", "status": "$2", "patch": "@@ -1 +1 @@\n-old line\n+new line" } ] }
JSON
}

d="$WORK/t2d"
ledger_fixture "$d" aaaaaaa
compare_of "$WORK/compare.json" modified usr/bin/tool
STUB_CURL_FILE="$WORK/commit.json" STUB_CURL_COMPARE_FILE="$WORK/compare.json" run_update "$d"
check "a change to a file nobody ported exits 0" "0" "$RC"
check "and reports an update" "true" "$(get "$d" updated)"
check "the marker moved to the new commit" "bbbbbbb" "$(jq -r .commit "$d/upstream-version.json")"
check "the date is the new commit's" "2026-02-03" "$(jq -r .date "$d/upstream-version.json")"
check "the ledger is kept" "3" "$(jq -r '.files | length' "$d/upstream-version.json")"

for blocked in "modified usr/lib/sysctl.d/tuning.conf ported" \
  "modified usr/lib/modprobe.d/gpu.conf left-to-nixos" \
  "added usr/lib/new.conf no decision yet" \
  "removed usr/bin/tool not-ported"; do
  read -r status path decision <<<"$blocked"
  d="$WORK/t2d-$status-$(basename "$path")"
  ledger_fixture "$d" aaaaaaa
  compare_of "$WORK/compare.json" "$status" "$path"
  before="$(cat "$d/upstream-version.json")"
  STUB_CURL_FILE="$WORK/commit.json" STUB_CURL_COMPARE_FILE="$WORK/compare.json" run_update "$d"
  check "a file $status upstream, $decision, stops for a person" "1 remirror-needed" "$RC $(get "$d" error_type)"
  check "and leaves the marker alone" "$before" "$(cat "$d/upstream-version.json")"
  check "and names the file with its decision" "1" "$(grep -cF "$status, $decision: $path" "$d/log")"
  check "and shows what changed in it" "1" "$(grep -cF '+new line' "$d/log")"
done

d="$WORK/t2d-current"
ledger_fixture "$d" bbbbbbb
printf '%s\n' '{ "truncated": false, "tree": [' \
  '{ "type": "blob", "path": "usr/lib/sysctl.d/tuning.conf" },' \
  '{ "type": "blob", "path": "usr/lib/modprobe.d/gpu.conf" },' \
  '{ "type": "tree", "path": "usr/bin" },' \
  '{ "type": "blob", "path": "usr/bin/tool" } ] }' >"$WORK/tree.json"
STUB_CURL_FILE="$WORK/commit.json" STUB_CURL_TREE_FILE="$WORK/tree.json" run_update "$d"
check "a ledger that lists every upstream file is a clean no-op" "0 false" "$RC $(get "$d" updated)"

printf '%s\n' '{ "truncated": false, "tree": [' \
  '{ "type": "blob", "path": "usr/lib/sysctl.d/tuning.conf" },' \
  '{ "type": "blob", "path": "usr/lib/modprobe.d/gpu.conf" },' \
  '{ "type": "blob", "path": "usr/lib/unlisted.conf" } ] }' >"$WORK/tree.json"
STUB_CURL_FILE="$WORK/commit.json" STUB_CURL_TREE_FILE="$WORK/tree.json" run_update "$d"
check "a ledger that does not match upstream fails as a config error" "1 config-error" "$RC $(get "$d" error_type)"
check "naming the file upstream has and the ledger lacks" "1" "$(grep -cF 'upstream has it, the ledger does not: usr/lib/unlisted.conf' "$d/log")"
check "and the file the ledger has and upstream lacks" "1" "$(grep -cF 'the ledger has it, upstream does not: usr/bin/tool' "$d/log")"

printf '{ "truncated": true, "tree": [] }\n' >"$WORK/tree.json"
STUB_CURL_FILE="$WORK/commit.json" STUB_CURL_TREE_FILE="$WORK/tree.json" run_update "$d"
check "a tree GitHub cut short is refused, not read as complete" "1 config-error" "$RC $(get "$d" error_type)"

d="$WORK/t2d-other-host"
ledger_fixture "$d" aaaaaaa
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x",
  "upstream": { "type": "git-ls-remote", "url": "u", "branch": "main" },
  "trackOnly": true, "trackFile": "upstream-version.json", "trackKey": "commit" }
JSON
STUB_GIT_REV="0bc68ab1962d62e66251a43a5b076f3c470b4189" run_update "$d"
check "a ledger on an upstream GitHub cannot compare is a config error" "1 config-error" "$RC $(get "$d" error_type)"

# ---- Test 2c: a retried ls-remote leaves the captured commit clean ---------
echo "Test 2c: one failed ls-remote, then the retry -> clean commit, clean outputs"
d="$WORK/t2c"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x",
  "upstream": { "type": "git-ls-remote", "url": "u", "branch": "main" },
  "trackOnly": true, "trackFile": "upstream-version.json", "trackKey": "commit" }
JSON
printf '{ "commit": "aaaaaaa", "date": "x" }\n' >"$d/upstream-version.json"
: >"$d/.git-fail-once"
STUB_GIT_REV="0bc68ab1962d62e66251a43a5b076f3c470b4189" STUB_GIT_FAIL_ONCE="$d/.git-fail-once" run_update "$d"
check "the stubbed ls-remote failure was consumed" "no" "$([ -e "$d/.git-fail-once" ] && echo yes || echo no)"
check "drift exits 1" "1" "$RC"
check "new_version is the commit, not a log line" "0bc68ab" "$(get "$d" new_version)"
check "every output line is key=value" "0" "$(grep -cvE '^[a-z_]+=' "$d/out.env")"
check "the retry is still in the log" "1" "$(grep -c 'Retry 1/3' "$d/log")"

# ---- Test 2d: the two writers of the default branch share one queue --------
echo "Test 2d: callers/update.yml and callers/maintenance.yml name one concurrency group"
group_of() { sed -n '/^concurrency:/,/^[^ ]/s/^  group: //p' "$1"; }
ugroup=$(group_of "$STD/callers/update.yml")
mgroup=$(group_of "$STD/callers/maintenance.yml")
check "update.yml names a concurrency group" "yes" "$([ -n "$ugroup" ] && echo yes || echo no)"
check "maintenance.yml queues behind update.yml's group" "$ugroup" "$mgroup"
check "the group is not per workflow" "no" "$(grep -qF 'github.workflow' <<<"$ugroup" && echo yes || echo no)"

echo "Test 3: a commit-tracked update writes version, rev and day beside each other, and the hash the failed build names"
d="$WORK/t3"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x",
  "upstream": { "type": "git-ls-remote", "url": "u", "branch": "main" },
  "versionFile": "version.json", "versionScheme": "unstable-date", "hashes": [ "hash" ] }
JSON
printf '{ "rev": "old0000000000000000000000000000000000000a", "version": "1.1.0-unstable-2026-01-01", "date": "2026-01-01" }\n' >"$d/version.json"
printf '{ hash = "sha256-OLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLD="; }\n' >"$d/package.nix"
NEWHASH="sha256-NEWNEWNEWNEWNEWNEWNEWNEWNEWNEWNEWNEWNEWNEW="
cat >"$WORK/mismatch.txt" <<EOF
error: hash mismatch in fixed-output derivation '/nix/store/zzz-source.drv':
         specified: sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
            got:    $NEWHASH
EOF
STUB_GIT_REV="$UPSTREAM_REV" STUB_GIT_TAGS="$(printf 'aaa\trefs/tags/v1.2.0\n')" \
  STUB_NIX_MISMATCH="$WORK/mismatch.txt" run_update "$d"
check "it exits 0 and names the version it wrote" "0 1.2.0-unstable-$UPSTREAM_DAY" "$RC $(get "$d" new_version)"
check "version, rev and the commit's day land in version.json" "1.2.0-unstable-$UPSTREAM_DAY $UPSTREAM_REV $UPSTREAM_DAY" \
  "$(jq -r '"\(.version) \(.rev) \(.date)"' "$d/version.json")"
check "the hash lands in the .nix file that holds it" "{ hash = \"$NEWHASH\"; }" "$(cat "$d/package.nix")"

echo "Test 4: the updater builds what it updated and runs none of it"
d="$WORK/t4"
mkdir -p "$d/.github" "$d/_out/bin"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x",
  "upstream": { "type": "git-ls-remote", "url": "u", "branch": "main" },
  "packageFile": "version.json", "hashes": [], "verify": { "binary": "x", "args": "--version" } }
JSON
printf '{ "rev": "old0000000000000000000000000000000000000a", "version": "1.0", "date": "x" }\n' >"$d/version.json"
printf '#!/usr/bin/env bash\ntouch "%s/ran"\n' "$d" >"$d/_out/bin/x"
chmod +x "$d/_out/bin/x"
ln -s _out "$d/result"
: >"$d/.nixflag"
STUB_GIT_REV="$UPSTREAM_REV" run_update "$d"
check "an update of a repo that still sets verify passes" "0 true" "$RC $(get "$d" updated)"
check "a commit type without a scheme writes its short hash, its rev and its day" "${UPSTREAM_REV:0:7} $UPSTREAM_REV $UPSTREAM_DAY" \
  "$(jq -r '"\(.version) \(.rev) \(.date)"' "$d/version.json")"
check "and the new program never ran on the runner" "no" "$([ -e "$d/ran" ] && echo yes || echo no)"

# ---- Test 5: first-party convention (none + self owner) is a clean no-op ----
# Owner-authored software declares upstream {type:none, owner:<self>}: the repo
# IS the upstream, so there is nothing to poll. The extra owner field must not
# trip the updater -- it must take the plain `none` branch and exit 0 cleanly,
# writing nothing. Guards the first-party convention against a future regression
# that starts treating a none-type's owner as something to fetch.
echo "Test 5: first-party (none + self owner) -> no-op, exit 0"
d="$WORK/t5"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x",
  "upstream": { "type": "none", "owner": "Daaboulex", "repo": "x" },
  "packageFile": "flake.nix" }
JSON
run_update "$d"
check "first-party exits 0" "0" "$RC"
check "updated=false" "false" "$(get "$d" updated)"
check "no error_type" "" "$(get "$d" error_type)"

# ---- Tests 6-8: heal-overlays.sh boundary behavior --------------------------
# The probe path needs a real flake + nix; these tests pin the fail-closed
# boundaries that need neither: no dir is a clean no-op, an empty dir and a
# malformed fix are hard errors.
HEAL="$STD/heal-overlays.sh"
run_heal() {
  (cd "$1" && GITHUB_OUTPUT="$1/out.env" bash "$HEAL" >"$1/log" 2>&1)
  RC=$?
}
geth() { grep "^$2=" "$1/out.env" 2>/dev/null | tail -1 | cut -d= -f2-; }

echo "Test 6: heal-overlays without overlays/ -> clean no-op, exit 0"
d="$WORK/t6"
mkdir -p "$d"
run_heal "$d"
check "no-dir exits 0" "0" "$RC"
check "healed empty" "" "$(geth "$d" healed)"

echo "Test 7: heal-overlays with empty overlays/ -> fail closed, exit 1"
d="$WORK/t7"
mkdir -p "$d/overlays"
run_heal "$d"
check "empty dir exits 1" "1" "$RC"

echo "Test 7b: a fix and the files it owns are one unit, and only a file of the unit may name one of them"
d="$WORK/t7b"
mkdir -p "$d/overlays" "$d/docs"
printf 'pin = importJSON ../pin.json;\n' >"$d/overlays/pinned.nix"
printf '{ }\n' >"$d/pin.json"
printf '{ }\n' >"$d/overlays/linked.nix"
printf 'See [overlays/linked.nix](../overlays/linked.nix).\n' >"$d/docs/notes.md"
printf 'overlays/linked.nix\n' >"$d/scratch.txt"
git -C "$d" init -q
git -C "$d" add overlays pin.json docs
unit() {
  (cd "$d" && git ls-files -z | bash "$STD/scripts/check-fix-unit.sh" "$@" >"$d/out" 2>&1)
  RC=$?
}
unit overlays/pinned.nix pin.json
check "a fix that owns the pin it reads passes" "0" "$RC"
unit overlays/linked.nix
check "a tracked file naming the fix is refused once per line with the value and the rule; an untracked one is not read" "1 1 0" \
  "$RC $(grep -c '^docs/notes.md:1: names overlays/linked.nix, a file of the temporary fix overlays/linked.nix; only the fix and the files its meta.owns names may name one' "$d/out") $(grep -c scratch.txt "$d/out")"
unit overlays/linked.nix docs/notes.md
check "a file the fix owns may name it" "0" "$RC"
unit overlays/pinned.nix pin.json absent.json
check "an owned file that is not tracked is refused by name" "1 1" "$RC $(grep -c '^overlays/pinned.nix: absent.json is not a tracked file' "$d/out")"

echo "Test 7c: heal-overlays keeps its scratch files in a directory of its own under TMPDIR and removes it"
d="$WORK/t7c"
mkdir -p "$d/overlays" "$d/bin" "$d/tmp"
cat >"$d/bin/nix" <<'SH'
#!/usr/bin/env bash
readlink "/proc/$$/fd/1" "/proc/$$/fd/2" >>"$STREAMS_AT"
case "$*" in
*hasDrop*) echo '{"reason":"r","owns":[],"hasDrop":true,"hasBuildDrop":false,"hasOverlay":true}' ;;
*) echo false ;;
esac
SH
chmod +x "$d/bin/nix"
printf '{ }\n' >"$d/overlays/kept.nix"
git -C "$d" init -q
git -C "$d" add overlays
(cd "$d" && PATH="$d/bin:$PATH" TMPDIR="$d/tmp" STREAMS_AT="$d/streams" GITHUB_OUTPUT="$d/out.env" bash "$HEAL" >"$d/log" 2>&1)
RC=$?
tmp=$(cd "$d/tmp" && pwd -P)
files=$(grep -c '^/' "$d/streams")
under=$(grep -c "^$tmp/" "$d/streams")
check "every file the probe writes is under the TMPDIR it was given, and nothing is left there" "0 1 0 0" \
  "$RC $((files > 0)) $((files - under)) $(find "$d/tmp" -mindepth 1 | wc -l)"

if command -v nix >/dev/null 2>&1; then
  echo "Test 8: heal-overlays malformed fix (no meta/dropWhen) -> fail closed, exit 1"
  d="$WORK/t8"
  mkdir -p "$d/overlays"
  echo '{ overlay = final: prev: { }; }' >"$d/overlays/broken.nix"
  run_heal "$d"
  check "malformed exits 1" "1" "$RC"

  echo "Test 8b: each fix is probed with every other fix applied, and never with itself"
  d="$WORK/t8b"
  mkdir -p "$d/overlays"
  NPH=$(nix eval --impure --raw --expr "(builtins.getFlake \"$STD\").inputs.nixpkgs.outPath")
  cat >"$d/flake.nix" <<NIX
{
  inputs.nixpkgs.url = "path:$NPH";
  outputs = { self, nixpkgs }: {
    overlays.probe = _final: _prev: { marker = "glue"; };
  };
}
NIX
  cat >"$d/overlays/a.nix" <<'NIX'
{
  meta = { reason = "a is still needed; it would read healed only if it were applied to its own probe"; };
  dropWhen = pkgs: builtins.match ".*[+]a.*" pkgs.marker != null;
  overlay = _final: prev: { marker = prev.marker + "+a"; };
}
NIX
  cat >"$d/overlays/b.nix" <<'NIX'
{
  meta = { reason = "b is healed once the other fixes stand, which a probe without them cannot see"; };
  dropWhen = pkgs: builtins.match ".*[+]a.*" pkgs.marker != null;
  overlay = _final: prev: { marker = prev.marker + "+b"; };
}
NIX
  git -C "$d" init -q
  git -C "$d" add -A
  git -C "$d" -c user.name=t -c user.email=t@localhost commit -qm fixture
  run_heal "$d"
  check "the probe runs" "0" "$RC"
  check "a fix healed beside the others is dropped" "b" "$(geth "$d" healed)"
  check "a fix is never judged with itself applied" "a" "$(geth "$d" kept)"

  echo "Test 8c: a healed fix is removed together with every file its meta.owns names"
  d="$WORK/t8c"
  mkdir -p "$d/overlays"
  cp "$WORK/t8b/flake.nix" "$d/flake.nix"
  printf '{ "rev": "1" }\n' >"$d/pin.json"
  cat >"$d/overlays/pinned.nix" <<'NIX'
{
  meta = { reason = "pinned reads a pin of its own, which has no use once the fix heals"; owns = [ "pin.json" ]; };
  dropWhen = _pkgs: true;
  overlay = _final: _prev: { pin = (builtins.fromJSON (builtins.readFile ../pin.json)).rev; };
}
NIX
  git -C "$d" init -q
  git -C "$d" add -A
  git -C "$d" -c user.name=t -c user.email=t@localhost commit -qm fixture
  run_heal "$d"
  check "the healed fix and the pin it owns are removed in one change" "0 pinned overlays/pinned.nix pin.json" \
    "$RC $(geth "$d" healed) $(git -C "$d" diff --cached --name-only | tr '\n' ' ' | sed 's/ $//')"

  echo "Test 8d: a fix that a file outside it names fails the heal before anything is removed"
  d="$WORK/t8d"
  mkdir -p "$d/overlays" "$d/docs"
  cp "$WORK/t8b/flake.nix" "$d/flake.nix"
  cat >"$d/overlays/linked.nix" <<'NIX'
{
  meta = { reason = "linked is named by a doc, which would point at nothing once the heal removed it"; };
  dropWhen = _pkgs: true;
  overlay = _final: _prev: { };
}
NIX
  printf 'See [the fix](../overlays/linked.nix).\n' >"$d/docs/notes.md"
  git -C "$d" init -q
  git -C "$d" add -A
  git -C "$d" -c user.name=t -c user.email=t@localhost commit -qm fixture
  run_heal "$d"
  check "the heal fails closed, names the reference and removes nothing" "1 1 " \
    "$RC $(grep -c '^::error::docs/notes.md:1: names overlays/linked.nix' "$d/log") $(git -C "$d" diff --cached --name-only)"

  echo "Test 8e: fleet-audit names a fix that a file outside it names"
  d="$WORK/t8e"
  mkdir -p "$d/repos"
  git clone -q "$WORK/t8d" "$d/repos/linked"
  git -C "$d/repos/linked" remote remove origin
  (cd "$d" && PKG_REPOS_DIR="$d/repos" bash "$STD/scripts/fleet-audit.sh" --local --no-build linked >"$d/log" 2>&1)
  check "the audit names the file, its line and the fix it names" "1" \
    "$(grep -c '^FAIL  linked: docs/notes.md:1: names overlays/linked.nix, a file of the temporary fix overlays/linked.nix' "$d/log")"
else
  echo "Test 8 skipped (nix unavailable)"
fi

# ---- Test 9: pythonRequirements auto-add above the marker -------------------
# A new upstream requirement (dasbus) whose normalized name exists as a
# python3Packages attr (nix eval stub answers true) is inserted above the
# marker; a requirement already in the env list (loguru) is left alone.
echo "Test 9: pythonRequirements auto-add inserts new dep above marker"
d="$WORK/t9"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x",
  "upstream": { "type": "github-release", "owner": "o", "repo": "r", "tagFilter": "^[0-9]" },
  "packageFile": "version.json", "hashes": [],
  "pythonRequirements": { "file": "requirements.txt", "envFile": "env.nix", "ignore": ["skipme"] } }
JSON
printf '{ "version": "2026.1", "rev": "x", "hash": "sha256-x", "date": "x" }\n' >"$d/version.json"
cat >"$d/env.nix" <<'NIX'
      ps: with ps; [
        loguru
        # std:requirements-auto-add
      ]
NIX
printf 'loguru==0.7.2\ndasbus==1.7\nskipme==1.0\n# a comment\n' >"$WORK/t9-reqs.txt"
: >"$d/.nixflag"
STUB_CURL_FILE="$STD/tests/fixtures/mullvad-releases.json" \
  STUB_CURL_RAW_FILE="$WORK/t9-reqs.txt" run_update "$d"
check "update exits 0" "0" "$RC"
check "updated=true" "true" "$(get "$d" updated)"
check "auto_added=dasbus" "dasbus" "$(get "$d" auto_added)"
check "dasbus sits above the marker" "dasbus" \
  "$(grep -B1 'std:requirements-auto-add' "$d/env.nix" | head -1 | tr -d ' ')"
check "loguru not duplicated" "1" "$(grep -c 'loguru' "$d/env.nix")"

# ---- Tests 10-11: classify-build-failure.sh ---------------------------------
CLASSIFY="$STD/classify-build-failure.sh"
RETRY="$STD/retry-transient.sh"
LATEST_RUN="$STD/scripts/latest-worked-run.jq"
EVAL="$STD/evaluate-every-system.sh"
ROLL="$STD/scripts/fleet-roll.sh"
SHRINK="$STD/scripts/check-baselines-shrink.sh"
ASSIST="$STD/scripts/check-assistant-files.sh"
SECTIONS="$STD/scripts/check-readme-sections.sh"
run_classify() {
  (GITHUB_OUTPUT="$1/out.env" bash "$CLASSIFY" "$2" >"$1/clog" 2>&1)
  RC=$?
}

echo "Test 10: classifier names hash-mismatch and extracts every failed drv"
d="$WORK/t10"
mkdir -p "$d"
: >"$d/out.env"
cat >"$d/build.log" <<'LOG'
error: Cannot build '/nix/store/aaaa-foo-1.0.drv'.
some noise
hash mismatch in fixed-output derivation '/nix/store/bbbb-src.drv'
error: Cannot build '/nix/store/cccc-bar-2.0.drv'.
ERROR:nix_fast_build:Failed attributes: .#checks.x86_64-linux.package-foo .#checks.x86_64-linux.package-bar
LOG
run_classify "$d" "$d/build.log"
check "classifier exits 0" "0" "$RC"
check "class hash-mismatch" "upstream-rerelease-hash-mismatch" "$(get "$d" class)"
check "both failed drvs listed" "2" "$(get "$d" failed_drvs | tr ' ' '\n' | grep -c drv)"
check "failed attrs captured" ".#checks.x86_64-linux.package-foo .#checks.x86_64-linux.package-bar" "$(get "$d" failed_attrs)"

echo "Test 11: classifier fail-safe on a missing log -> unclassified"
d="$WORK/t11"
mkdir -p "$d"
: >"$d/out.env"
run_classify "$d" "$d/nope.log"
check "missing log exits 0" "0" "$RC"
check "class unclassified" "unclassified" "$(get "$d" class)"

echo "Test 11b: an evaluation failure is named eval-error, a clean evaluation is not"
d="$WORK/t11b"
mkdir -p "$d"
: >"$d/out.env"
cat >"$d/build.log" <<'LOG'
       error: Failed assertions:
       - The `nixfmt-rfc-style` hook has been removed. Use `hooks.nixfmt` instead.
ERROR:nix_fast_build:EVAL: 10 successes, 2 failures
ERROR:nix_fast_build:Failed attributes: .#checks.x86_64-linux.std-devshell-order .#checks.x86_64-linux.pre-commit
LOG
run_classify "$d" "$d/build.log"
check "class eval-error" "eval-error" "$(get "$d" class)"
: >"$d/out.env"
printf 'ERROR:nix_fast_build:EVAL: 12 successes, 0 failures\n' >"$d/build.log"
run_classify "$d" "$d/build.log"
check "zero evaluation failures is not eval-error" "unclassified" "$(get "$d" class)"

echo "Test 11c: a build that downloads inside the sandbox is sandbox-download, even beside a DNS error"
d="$WORK/t11c"
mkdir -p "$d"
: >"$d/out.env"
cat >"$d/build.log" <<'LOG'
eden> -- [CPMUtil] Using bundled package zbic@11b08f2712264bbed731545085cbd9702096ceb7
eden>   status: [6;"Could not resolve hostname"]
eden> CMake Error at CMakeModules/CPMUtil.cmake:190 (file):
eden>   file DOWNLOAD cannot compute hash on failed download
error: Cannot build '/nix/store/aaaa-eden-0.2.1.drv'.
LOG
run_classify "$d" "$d/build.log"
check "class sandbox-download" "sandbox-download" "$(get "$d" class)"

echo "Test 11d: a build that fetched its crates and then failed is not transient; a refused fetch is"
d="$WORK/t11d"
mkdir -p "$d"
: >"$d/out.env"
cat >"$d/build.log" <<'LOG'
libc> trying https://static.crates.io/crates/libc/libc-0.2.177.crate
libc> curl: (22) The requested URL returned error: 403
libc> trying https://crates.io/api/v1/crates/libc/0.2.177/download
warning: unable to download 'https://cache.nixos.org/aaaa.narinfo': HTTP error 503 (curl error: HTTP response code said error); retrying in 266 ms
mesa> meson.build:21:0: ERROR: Value "true" for option "amd-options" is not in allowed choices: "use-llvm, virtio"
error: Cannot build '/nix/store/llll-mesa-27.0.0-devel-e6d7ecc.drv'.
LOG
run_classify "$d" "$d/build.log"
check "a refusal a working mirror or a retry recovered from does not make a real failure transient" "unclassified" "$(get "$d" class)"
: >"$d/out.env"
cat >"$d/build.log" <<'LOG'
libc> trying https://static.crates.io/crates/libc/libc-0.2.177.crate
libc>   % Total    % Received % Xferd  Average Speed   Time    Time     Time  Current
libc> curl: (22) The requested URL returned error: 403
libc> error: cannot download libc-0.2.177.tar.gz from any mirror
error: Cannot build '/nix/store/mmmm-libc-0.2.177.tar.gz.drv'.
LOG
run_classify "$d" "$d/build.log"
check "a crate fetch crates.io refused is transient" "transient-infra" "$(get "$d" class)"
: >"$d/out.env"
printf '%s\n' "error: unable to download 'https://static.crates.io/crates/libc/libc-0.2.177.crate': HTTP error 429" >"$d/build.log"
run_classify "$d" "$d/build.log"
check "nix's own crates.io 429 is transient" "transient-infra" "$(get "$d" class)"
: >"$d/out.env"
printf '%s\n' "error: unable to download 'https://example.org/x.tar.gz': Timeout was reached (28)" >"$d/build.log"
run_classify "$d" "$d/build.log"
check "nix's own network timeout is transient" "transient-infra" "$(get "$d" class)"
: >"$d/out.env"
printf '%s\n' "error: unable to download 'https://example.org/x.tar.gz': HTTP error 503" >"$d/build.log"
run_classify "$d" "$d/build.log"
check "an HTTP 503 is transient" "transient-infra" "$(get "$d" class)"
: >"$d/out.env"
printf '%s\n' "error: unable to download 'https://example.org/x.tar.gz': HTTP error 404" >"$d/build.log"
run_classify "$d" "$d/build.log"
check "an HTTP 404 is not transient, it is a source that is gone" "source-not-found" "$(get "$d" class)"
check "and its evidence names the URL" "error: unable to download 'https://example.org/x.tar.gz': HTTP error 404" "$(get "$d" evidence)"

: >"$d/out.env"
cat >"$d/build.log" <<'LOG'
error: Cannot build '/nix/store/44z1hqwrxds1n97lzigxprdpcs6sxcda-source.drv'.
       Last 17 log lines:
       > trying https://gitlab.example.org/api/v4/projects/a%2Fb/repository/archive.tar.gz?sha=2f8478c
       > 100 60.52M   0 60.52M   0      0 18.03M      0           00:03         17.08M
       > unpacking source archive /build/archive.tar.gz?sha=2f8478c
       > tar: This does not look like a tar archive
       > do not know how to unpack source archive /build/archive.tar.gz?sha=2f8478c
LOG
run_classify "$d" "$d/build.log"
check "a download that arrived broken is transient" "transient-infra" "$(get "$d" class)"
check "and its evidence is what tar said of it" "> tar: This does not look like a tar archive" "$(get "$d" evidence)"

echo "Test 11e: an evaluation that needed a derivation built is import-from-derivation, not a transient store race"
d="$WORK/t11e"
mkdir -p "$d"
: >"$d/out.env"
cat >"$d/build.log" <<'LOG'
error:
       error: path 'kppsfygrz2j6arlffj8dq6jx0zgprs36-written.drv' is not valid
evaluate-every-system: import from derivation: path 'kppsfygrz2j6arlffj8dq6jx0zgprs36-written.drv' is not valid. Something reads a derivation output while evaluating
LOG
run_classify "$d" "$d/build.log"
check "class import-from-derivation" "import-from-derivation" "$(get "$d" class)"
: >"$d/out.env"
printf '%s\n' "error: path '/nix/store/aaaa-foo' is not valid" >"$d/build.log"
run_classify "$d" "$d/build.log"
check "a store path missing during a build stays transient-infra" "transient-infra" "$(get "$d" class)"

with_escapes() { sed 's/\^\[/\x1b/g'; }

echo "Test 11f: a source that returns 404 is source-not-found, with the URL of the failing builder as evidence"
d="$WORK/t11f"
mkdir -p "$d"
: >"$d/out.env"
cat >"$d/build.log" <<'LOG'
source> trying https://github.com/GloriousEggroll/proton-ge-custom/releases/download/GE-Proton8-32/GE-Proton8-32.tar.gz
source> trying https://github.com/GloriousEggroll/proton-ge-custom/releases/download/GE-Proton11-14/GE-Proton11-14.tar.gz
source> trying https://github.com/GloriousEggroll/proton-ge-custom/releases/download/GE-Proton7-55/GE-Proton7-55.tar.gz
source> curl: (22) The requested URL returned error: 404
source> Warning: Problem (retrying all errors). Retrying in 1 second. 3 retries left.
source> unpacking source archive /build/GE-Proton8-32.tar.gz
source> curl: (22) The requested URL returned error: 404
source> error: cannot download source from any mirror
error: Cannot build '/nix/store/bpdbvak1dnsf2zki2g5805lp987pxjbf-source.drv'.
       Reason: builder failed with exit code 1.
       Output paths:
         /nix/store/b5szxi1hcn4yx43ml0mwmpjbc58csh92-source
       Last 20 log lines:
       >
       > trying https://github.com/GloriousEggroll/proton-ge-custom/releases/download/GE-Proton11-14/GE-Proton11-14.tar.gz
       >   % Total    % Received % Xferd  Average Speed  Time    Time    Time   Current
       >                                  Dload  Upload  Total   Spent   Left   Speed
       >
       >   0      0   0      0   0      0      0      0                              0
       > curl: (22) The requested URL returned error: 404
       > Warning: Problem (retrying all errors). Retrying in 1 second. 3 retries left.
       >
       >   0      0   0      0   0      0      0      0                              0
       > curl: (22) The requested URL returned error: 404
       > error: cannot download source from any mirror
       For full logs, run:
         nix log /nix/store/bpdbvak1dnsf2zki2g5805lp987pxjbf-source.drv
error: Cannot build '/nix/store/flwn45qrsvgs037w4zkfvnvpy9w4h9mz-proton-ge-GE-Proton11-14.drv'.
       Reason: 1 dependency failed.
LOG
run_classify "$d" "$d/build.log"
check "a source that 404s has its own class" "source-not-found" "$(get "$d" class)"
check "the evidence is the URL the failing builder tried, not one a builder beside it fetched" \
  "> trying https://github.com/GloriousEggroll/proton-ge-custom/releases/download/GE-Proton11-14/GE-Proton11-14.tar.gz" "$(get "$d" evidence)"

echo "Test 11g: an evaluation error quotes its last error: line, not the first frame of its trace"
d="$WORK/t11g"
mkdir -p "$d"
: >"$d/out.env"
cat >"$d/build.log" <<'LOG'
error:
       … while calling the 'derivationStrict' builtin
         at «nix-internal»/derivation-internal.nix:38:12:
           37|
           38|   strict = drvFunc drvAttrs;
             |            ^
           39|

       … while evaluating derivation 'eden-0.2.1-unstable-2026-11-24'
         whose name attribute is located at «github:NixOS/nixpkgs/2786a2a»/pkgs/stdenv/generic/make-derivation.nix:651:11

       … while evaluating attribute 'preConfigure' of derivation 'eden-0.2.1-unstable-2026-11-24'
         at /home/runner/work/eden-nix/eden-nix/package.nix:159:3:
          158|
          159|   preConfigure = ''
             |   ^
          160|     export CPM_SOURCE_CACHE=$PWD/.cache/cpm

       (stack trace truncated; use '--show-trace' to show the full, detailed trace)

       error: expected a Boolean but found a string: "true"
       at /home/runner/work/eden-nix/eden-nix/deps/default.nix:5:27:
            4|   manifest = lib.importJSON ./cpmfile.json;
            5|   fetchable = _: entry: !(entry.ci or false);
             |                           ^
            6|   version =
::error::The build failed before the source was fetched, so no new hash exists
LOG
run_classify "$d" "$d/build.log"
check "class eval-error" "eval-error" "$(get "$d" class)"
check "the evidence is the last error: line of the trace" 'error: expected a Boolean but found a string: "true"' "$(get "$d" evidence)"

echo "Test 11h: the step that failed names the class, and a pattern only refines it"
d="$WORK/t11h"
mkdir -p "$d"
: >"$d/out.env"
printf 'error: Cannot build %s.\nsomething nobody has a pattern for\n' "'/nix/store/kkkk-x.drv'" >"$d/build.log"
(GITHUB_OUTPUT="$d/out.env" bash "$CLASSIFY" "$d/build.log" build-error >"$d/clog" 2>&1)
check "a failure no pattern knows keeps the class of the step that failed" "build-error" "$(get "$d" class)"
: >"$d/out.env"
cat >"$d/build.log" <<'LOG'
error:
       … while evaluating attribute 'cargo_deps'
         at /nix/store/jr5xyi8j278ax1c55ivd3qgmfjxi2y94-nix-update-1.16.0/lib/python3.14/site-packages/nix_update/eval.nix:128:3:
          127|   go_modules_old = pkg.go-modules.outputHash or null;
          128|   cargo_deps = pkg.cargoDeps.outputHash or null;
             |   ^
          129|   cargo_vendor_deps = pkg.cargoDeps.vendorStaging.outputHash or null;

       … while evaluating a branch condition
         at /nix/store/jr5xyi8j278ax1c55ivd3qgmfjxi2y94-nix-update-1.16.0/lib/python3.14/site-packages/nix_update/eval.nix:57:7:
           56|       in
           57|       if packagesResult.success then packagesResult.value else (tryGetAttrPath attributePath flake).value
             |       ^
           58|     else

       (stack trace truncated; use '--show-trace' to show the full, detailed trace)

       error: opening file "/nix/store/0yn6db264w1lmpybqirmi7inkya372q7-source": No such file or directory
$ nix-instantiate --eval --json --strict /nix/store/jr5xyi8j278ax1c55ivd3qgmfjxi2y94-nix-update-1.16.0/lib/python3.14/site-packages/nix_update/eval.nix
fetch https://github.com/BurntSushi/ripgrep/releases.atom
Update 15.2.0 -> 16.0.0 in package.nix
Traceback (most recent call last):
subprocess.CalledProcessError: Command '['nix-instantiate', '--eval', '--json', '--strict']' returned non-zero exit status 1.
::error::nix-update failed
LOG
(GITHUB_OUTPUT="$d/out.env" bash "$CLASSIFY" "$d/build.log" updater-error >"$d/clog" 2>&1)
check "an evaluation failure inside the updater is refined to eval-error" "eval-error" "$(get "$d" class)"
check "and quotes the line that says what failed" 'error: opening file "/nix/store/0yn6db264w1lmpybqirmi7inkya372q7-source": No such file or directory' "$(get "$d" evidence)"
: >"$d/out.env"
(GITHUB_OUTPUT="$d/out.env" bash "$CLASSIFY" "$d/missing.log" updater-error >"$d/clog" 2>&1)
check "a missing log still carries the class of the step that failed" "updater-error" "$(get "$d" class)"

echo "Test 11i: in an update a fixed-output hash mismatch is a hash the updater missed"
d="$WORK/t11i"
mkdir -p "$d"
: >"$d/out.env"
cat >"$d/build.log" <<'LOG'
coolercontrol-ui> patching script interpreter paths in /nix/store/svlm5j8n8l6l2ll9x0apl2zcwi5m25i4-coolercontrol-ui-5.1.2-npm-deps
error: hash mismatch in fixed-output derivation '/nix/store/7jbm6zhh06w9i0kcszdwf0hhmdd7r0b4-coolercontrol-ui-5.1.2-npm-deps.drv':
         specified: sha256-hVbvYrPcqvoOGB6QTNISGbFYErLCo2MIKy+AwJLpbcc=
            got:    sha256-9zwQjaXwuzYVzTaBbIyjs/N074byZlRNntxJC0mpziw=
error: Cannot build '/nix/store/pgj15i761yambkvzbmdwks946lrgy8fn-coolercontrol-ui-5.1.2.drv'.
       Reason: 1 dependency failed.
LOG
(GITHUB_OUTPUT="$d/out.env" bash "$CLASSIFY" --update "$d/build.log" build-error >"$d/clog" 2>&1)
check "the updater missed a hash" "updater-missed-hash" "$(get "$d" class)"
check "the failing drvs are still listed" "/nix/store/pgj15i761yambkvzbmdwks946lrgy8fn-coolercontrol-ui-5.1.2.drv" "$(get "$d" failed_drvs)"
: >"$d/out.env"
run_classify "$d" "$d/build.log"
check "outside an update the same mismatch keeps its name" "upstream-rerelease-hash-mismatch" "$(get "$d" class)"

echo "Test 11j: a failing check of the repo's own, with no package failing, is check-error"
d="$WORK/t11j"
mkdir -p "$d"
: >"$d/out.env"
with_escapes >"$d/build.log" <<'LOG'
^[[2mopenwrt-series-applies>^[[0m applying 0008-mac80211-brcmfmac-enable-2.4-ghz-vht-on-bcm4366.patch
^[[2mopenwrt-series-applies>^[[0m patching file package/kernel/mac80211/Makefile
^[[2mopenwrt-series-applies>^[[0m Hunk #1 FAILED at 12.
^[[2mopenwrt-series-applies>^[[0m 1 out of 1 hunk FAILED -- saving rejects to file package/kernel/mac80211/Makefile.rej
^[[2mopenwrt-series-applies>^[[0m does not apply to this OpenWrt tree without fuzz, rebase it: 0008-mac80211-brcmfmac-enable-2.4-ghz-vht-on-bcm4366.patch
^[[2mopenwrt-series-applies>^[[0m ^[[31;1merror:^[[0m Cannot build '^[[35;1m/nix/store/3wgchy0rrd2ba67vkryrad0qm6hrvhhn-openwrt-series-applies.drv^[[0m'.^[[0m
^[[2mopenwrt-series-applies>^[[0m        Reason: ^[[31;1mbuilder failed with exit code 1^[[0m.^[[0m
WARNING:nix_fast_build.build:build openwrt-series-applies exited with 1 (attempt 1/1)
ERROR:nix_fast_build:BUILD: 10 successes, 1 failures
ERROR:nix_fast_build:Failed attributes: .#checks.aarch64-linux.openwrt-series-applies
LOG
(GITHUB_OUTPUT="$d/out.env" bash "$CLASSIFY" "$d/build.log" build-error >"$d/clog" 2>&1)
check "a patch that no longer applies in the repo's own check is check-error" "check-error" "$(get "$d" class)"
: >"$d/out.env"
printf '%s\n' 'ERROR:nix_fast_build:Failed attributes: .#checks.aarch64-linux.openwrt-series-applies .#checks.aarch64-linux.package-openwrt-build' >>"$d/build.log"
(GITHUB_OUTPUT="$d/out.env" bash "$CLASSIFY" "$d/build.log" build-error >"$d/clog" 2>&1)
check "a failing package beside it keeps the build class" "build-error" "$(get "$d" class)"

echo "Test 11j2: a hook run that failed names the hook that failed, not the last hook that ran"
d="$WORK/t11j2"
mkdir -p "$d"
: >"$d/out.env"
with_escapes >"$d/build.log" <<'LOG'
^[[2mpre-commit>^[[0m ruff-format..............................................................Passed
^[[2mpre-commit>^[[0m rumdl....................................................................Failed
^[[2mpre-commit>^[[0m - hook id: rumdl
^[[2mpre-commit>^[[0m   README.md:257:1: [MD076] Missing blank line between list items [*]
^[[2mpre-commit>^[[0m typos....................................................................Passed
^[[2mpre-commit>^[[0m ^[[31;1merror:^[[0m Cannot build '^[[35;1m/nix/store/sqnfg87wglp0yg48yj03v7k806fmsik3-pre-commit-run.drv^[[0m'.^[[0m
^[[2mpre-commit>^[[0m        Reason: ^[[31;1mbuilder failed with exit code 1^[[0m.^[[0m
^[[2mpre-commit>^[[0m        Last 25 log lines:
^[[2mpre-commit>^[[0m        > shfmt....................................................................Passed
^[[2mpre-commit>^[[0m        > typos....................................................................Passed
ERROR:nix_fast_build:BUILD: 10 successes, 1 failures
ERROR:nix_fast_build:Failed attributes: .#checks.x86_64-linux.pre-commit
LOG
(GITHUB_OUTPUT="$d/out.env" bash "$CLASSIFY" "$d/build.log" build-error >"$d/clog" 2>&1)
check "a failed hook run is check-error" "check-error" "$(get "$d" class)"
check "its evidence is the hook that failed" "rumdl....................................................................Failed" "$(get "$d" evidence)"

echo "Test 11k: lines carrying the attribute prefix nix-fast-build writes are read, Nix's own lines only"
d="$WORK/t11k"
mkdir -p "$d"
: >"$d/out.env"
with_escapes >"$d/build.log" <<'LOG'
^[[2mpackage-scx-git-full>^[[0m curl: (22) The requested URL returned error: 429
^[[2mpackage-scx-git-full>^[[0m Fetching https://static.crates.io/crates/windows-targets/0.48.5/download -> /nix/store/nh8wxvkrmc4za82817jdsrpm0ssgfypb-scx-git-1.1.4-unstable-2026-11-10-vendor-staging
^[[2mpackage-scx-git-full>^[[0m error: cannot download libbpf-linux-types-u128.patch from any mirror
^[[2mpackage-scx-git-full>^[[0m ^[[31;1merror:^[[0m Cannot build '^[[35;1m/nix/store/qw1m8jnzy32gkqxk23zsb8n93bcwk4k9-libbpf-linux-types-u128.patch.drv^[[0m'.^[[0m
^[[2mpackage-scx-git-full>^[[0m        Reason: ^[[31;1mbuilder failed with exit code 1^[[0m.^[[0m
^[[2mpackage-scx-git-full>^[[0m        Output paths:
^[[2mpackage-scx-git-full>^[[0m          ^[[35;1m/nix/store/0h0c14pmdcvv7g98ffbpyi7i92nyzj97-libbpf-linux-types-u128.patch^[[0m^[[0m
^[[2mpackage-scx-git-full>^[[0m        Last 20 log lines:
^[[2mpackage-scx-git-full>^[[0m        > trying https://github.com/libbpf/libbpf/commit/f90a9c487d7542d91fa584b83b6a624a4fbeb341.patch
^[[2mpackage-scx-git-full>^[[0m        > curl: (22) The requested URL returned error: 429
^[[2mpackage-scx-git-full>^[[0m        > Warning: Problem : HTTP error. Retrying in 1 second. 3 retries left.
^[[2mpackage-scx-git-full>^[[0m        > curl: (22) The requested URL returned error: 429
^[[2mpackage-scx-git-full>^[[0m        > error: cannot download libbpf-linux-types-u128.patch from any mirror
^[[2mpackage-scx-git-full>^[[0m        For full logs, run:
^[[2mpackage-scx-git-full>^[[0m          ^[[1mnix log /nix/store/qw1m8jnzy32gkqxk23zsb8n93bcwk4k9-libbpf-linux-types-u128.patch.drv^[[0m^[[0m
^[[2mpackage-scx-git-full>^[[0m Fetching https://static.crates.io/crates/windows-targets/0.52.6/download -> /nix/store/nh8wxvkrmc4za82817jdsrpm0ssgfypb-scx-git-1.1.4-unstable-2026-11-10-vendor-staging
^[[2mpackage-scx-git-full>^[[0m ^[[31;1merror:^[[0m Cannot build '^[[35;1m/nix/store/b5j4pkwxandz7qm0szsbzs36rd452did-scx-git-full-1.1.4-unstable-2026-11-10.drv^[[0m'.^[[0m
^[[2mpackage-scx-git-full>^[[0m        Reason: 1 dependency failed.
WARNING:nix_fast_build.build:build package-scx-git-full exited with 1 (attempt 1/1)
ERROR:nix_fast_build:BUILD: 12 successes, 1 failures
ERROR:nix_fast_build:Failed attributes: .#checks.aarch64-linux.package-scx-git-full
LOG
run_classify "$d" "$d/build.log"
check "a 429 inside a failed attribute's Nix block is transient" "transient-infra" "$(get "$d" class)"
: >"$d/out.env"
with_escapes >"$d/build.log" <<'LOG'
^[[2mpackage-mesa>^[[0m trying https://static.crates.io/crates/libc/libc-0.2.177.crate
^[[2mpackage-mesa>^[[0m curl: (22) The requested URL returned error: 429
^[[2mpackage-mesa>^[[0m meson.build:21:0: ERROR: Value "true" for option "amd-options" is not in allowed choices: "use-llvm, virtio"
^[[2mpackage-mesa>^[[0m ^[[31;1merror:^[[0m Cannot build '^[[35;1m/nix/store/llll-mesa-27.0.0-devel-e6d7ecc.drv^[[0m'.^[[0m
^[[2mpackage-mesa>^[[0m        Reason: builder failed with exit code 1.
^[[2mpackage-mesa>^[[0m        > meson.build:21:0: ERROR: Value "true" for option "amd-options" is not in allowed choices: "use-llvm, virtio"
ERROR:nix_fast_build:Failed attributes: .#checks.x86_64-linux.package-mesa
LOG
run_classify "$d" "$d/build.log"
check "a refusal streamed by another builder of the same attribute does not make a real failure transient" "unclassified" "$(get "$d" class)"

echo "Test 11l: a job that failed and sent no log is runner-lost, whatever another job's log says"
d="$WORK/t11l"
mkdir -p "$d"
: >"$d/out.env"
cat >"$d/build.log" <<'LOG'
=== log-update
error: unable to download 'https://example.org/x.tar.gz': HTTP error 503
runner-lost: no log reached the report from the verify job that failed, so its runner stopped before the job could keep one
LOG
(GITHUB_OUTPUT="$d/out.env" bash "$CLASSIFY" --update "$d/build.log" build-error >"$d/clog" 2>&1)
check "class runner-lost" "runner-lost" "$(get "$d" class)"
check "the evidence says no log came" "runner-lost: no log reached the report from the verify job that failed, so its runner stopped before the job could keep one" "$(get "$d" evidence)"

echo "Test 12: two source hashes are unattributable -> config-error before any fetch"
d="$WORK/t12"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x",
  "upstream": { "type": "github-release", "owner": "o", "repo": "r", "tagFilter": "^[0-9]" },
  "packageFile": "package.nix", "hashes": [ "hashX64", "hashArm64" ] }
JSON
printf 'version = "2026.1";\nhashX64 = "sha256-a";\nhashArm64 = "sha256-b";\n' >"$d/package.nix"
STUB_CURL_FILE="$STD/tests/fixtures/mullvad-releases.json" run_update "$d"
check "two source hashes exit 1" "1" "$RC"
check "error_type config-error" "config-error" "$(get "$d" error_type)"
check "failed before version read" "" "$(get "$d" old_version)"

echo "Test 12b: one source hash alongside vendor hashes stays allowed"
d="$WORK/t12b"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x",
  "upstream": { "type": "github-release", "owner": "o", "repo": "r", "tagFilter": "^[0-9]" },
  "packageFile": "version.json",
  "hashes": [ "hash", "cargoHash", "vendorHash", "npmDepsHash" ] }
JSON
printf '{ "version": "2026.2", "rev": "x", "hash": "sha256-x", "date": "x" }\n' >"$d/version.json"
STUB_CURL_FILE="$STD/tests/fixtures/mullvad-releases.json" run_update "$d"
check "source plus vendor hashes accepted" "0" "$RC"
check "no config error" "" "$(get "$d" error_type)"

echo "Test 12c: a bare hash field set in two files is refused before any fetch"
d="$WORK/t12c"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x",
  "upstream": { "type": "github-release", "owner": "o", "repo": "r", "tagFilter": "^[0-9]" },
  "packageFile": "package.nix", "hashes": [ "hash" ] }
JSON
printf 'version = "2026.1";\nhash = "sha256-a";\n' >"$d/package.nix"
printf 'hash = "sha256-b";\n' >"$d/wheel.nix"
STUB_CURL_FILE="$STD/tests/fixtures/mullvad-releases.json" run_update "$d"
check "an ambiguous bare field exits 1" "1" "$RC"
check "error_type config-error" "config-error" "$(get "$d" error_type)"
check "failed before version read" "" "$(get "$d" old_version)"
rm "$d/wheel.nix"
STUB_CURL_FILE="$STD/tests/fixtures/mullvad-releases.json" run_update "$d"
check "the same field in one file passes validation" "2026.1" "$(get "$d" old_version)"

echo "Test 13: variantAssets with a non-empty hashes[] -> config-error"
d="$WORK/t13"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x",
  "upstream": { "type": "github-release", "owner": "o", "repo": "r", "tagFilter": "^GE-Proton" },
  "packageFile": "package.nix", "versionFile": "sources.nix",
  "variantAssets": { "sourceFile": "sources.nix", "assetPrefix": "", "assetSuffix": ".tar.gz" },
  "hashes": [ "hashX64" ] }
JSON
printf '{\n  version = "GE-Proton11-1";\n}\n' >"$d/sources.nix"
STUB_CURL_FILE="$STD/tests/fixtures/ge-releases.json" run_update "$d"
check "mutually exclusive exit 1" "1" "$RC"
check "error_type config-error" "config-error" "$(get "$d" error_type)"

echo "Test 14: variantAssets defaultVariant captures the untagged asset"
d="$WORK/t14"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "ge",
  "upstream": { "type": "github-release", "owner": "o", "repo": "r", "tagFilter": "^GE-Proton" },
  "packageFile": "package.nix", "versionFile": "sources.nix",
  "variantAssets": { "sourceFile": "sources.nix", "assetPrefix": "",
                     "assetSuffix": ".tar.gz", "defaultVariant": "x86_64" },
  "hashes": [] }
JSON
cat >"$d/sources.nix" <<'NIX'
{
  version = "GE-Proton11-1";
  # std:variants-begin
  variants = {
    x86_64 = "sha256-OLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDA=";
  };
  # std:variants-end
  pins = {
    "GE-Proton10-34" = {
      variants = {
        x86_64 = "sha256-PINPINPINPINPINPINPINPINPINPINPINPINPINPINA=";
      };
    };
  };
}
NIX
: >"$d/package.nix"
: >"$d/.nixflag"
STUB_CURL_FILE="$STD/tests/fixtures/ge-releases.json" run_update "$d"
check "run succeeds" "0" "$RC"
check "version bumped" "GE-Proton11-2" "$(get "$d" new_version)"
check "two variants regenerated" "2" "$(get "$d" variants)"
check "untagged asset -> x86_64" "1" "$(grep -A1 '^    x86_64 = {$' "$d/sources.nix" | grep -c '/GE-Proton11-2\.tar\.gz";$')"
check "tagged asset -> aarch64" "1" "$(grep -A1 '^    aarch64 = {$' "$d/sources.nix" | grep -c '/GE-Proton11-2-aarch64\.tar\.gz";$')"
check "checksum assets ignored" "0" "$(grep -c 'sha512sum' "$d/sources.nix")"
check "pins left untouched" "1" "$(grep -c 'sha256-PINPIN' "$d/sources.nix")"

echo "Test 14b: each variant keeps the URL the updater fetched beside its hash"
d="$WORK/t14b"
mkdir -p "$d/.github"
cp "$WORK/t14/.github/update.json" "$d/.github/update.json"
a="https://example.invalid/GE-Proton11-3/GE-Proton11-3-aarch64.tar.gz"
x="https://example.invalid/GE-Proton11-3/GE-Proton11-3-x86_64.tar.gz"
cat >"$d/releases.json" <<JSON
[ { "tag_name": "GE-Proton11-3", "draft": false, "prerelease": false,
    "assets": [
      { "name": "GE-Proton11-3-aarch64.tar.gz", "browser_download_url": "$a" },
      { "name": "GE-Proton11-3-x86_64.sha512sum", "browser_download_url": "$x.sha512sum" },
      { "name": "GE-Proton11-3-x86_64.tar.gz", "browser_download_url": "$x" } ] } ]
JSON
cat >"$d/sources.nix" <<'NIX'
{
  version = "GE-Proton11-2";
  # std:variants-begin
  variants = {
    x86_64 = "sha256-OLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDA=";
  };
  # std:variants-end
}
NIX
cp "$d/sources.nix" "$d/sources.nix.before"
: >"$d/package.nix"
: >"$d/.nixflag"
STUB_CURL_FILE="$d/releases.json" run_update "$d"
check "run succeeds" "0" "$RC"
want=$(
  cat <<NIX
  # std:variants-begin
  variants = {
    aarch64 = {
      url = "$a";
      hash = "sha256-$(printf '%s' "$a" | sha256sum | cut -c1-43)=";
    };
    x86_64 = {
      url = "$x";
      hash = "sha256-$(printf '%s' "$x" | sha256sum | cut -c1-43)=";
    };
  };
  # std:variants-end
NIX
)
check "each variant holds its own asset's URL and hash" "$want" "$(sed -n '/std:variants-begin/,/std:variants-end/p' "$d/sources.nix")"

echo "Test 14c: an asset that names its variant wins over the untagged one"
d="$WORK/t14c"
mkdir -p "$d/.github"
cp "$WORK/t14/.github/update.json" "$d/.github/update.json"
u="https://example.invalid/GE-Proton11-3/GE-Proton11-3.tar.gz"
for order in tagged-first untagged-first; do
  tagged="{ \"name\": \"GE-Proton11-3-x86_64.tar.gz\", \"browser_download_url\": \"$x\" }"
  untagged="{ \"name\": \"GE-Proton11-3.tar.gz\", \"browser_download_url\": \"$u\" }"
  case "$order" in
  tagged-first) assets="$tagged, $untagged" ;;
  untagged-first) assets="$untagged, $tagged" ;;
  esac
  printf '[ { "tag_name": "GE-Proton11-3", "draft": false, "prerelease": false, "assets": [ %s ] } ]\n' "$assets" >"$d/releases.json"
  cp "$WORK/t14b/sources.nix.before" "$d/sources.nix"
  : >"$d/package.nix"
  : >"$d/.nixflag"
  STUB_CURL_FILE="$d/releases.json" run_update "$d"
  check "$order: run succeeds" "0" "$RC"
  check "$order: the variant is written once" "1" "$(grep -c '^    x86_64 = {$' "$d/sources.nix")"
  check "$order: from the asset that names it" "1" "$(grep -cF "url = \"$x\";" "$d/sources.nix")"
done

echo "Test 14d: a failed prefetch shows the prefetch's own error"
d="$WORK/t14d"
mkdir -p "$d/.github"
cp "$WORK/t14/.github/update.json" "$d/.github/update.json"
cp "$WORK/t14b/releases.json" "$d/releases.json"
cp "$WORK/t14b/sources.nix.before" "$d/sources.nix"
: >"$d/package.nix"
STUB_CURL_FILE="$d/releases.json" STUB_PREFETCH_FAIL=1 run_update "$d"
check "run fails" "1" "$RC"
check "error_type hash-extraction" "hash-extraction" "$(get "$d" error_type)"
check "the prefetch's own line reaches the log" "1" "$(grep -c 'stub: the prefetch says why it failed' "$d/log")"

# ---- Test 15: tagFilter match beyond the first page -------------------------
echo "Test 14e: a variant named with a hyphen is taken, and a name Nix cannot hold as an attribute fails the run"
d="$WORK/t14e"
mkdir -p "$d/.github"
cp "$WORK/t14/.github/update.json" "$d/.github/update.json"
u="https://example.invalid/GE-Proton11-4/GE-Proton11-4"
cat >"$d/releases.json" <<JSON
[ { "tag_name": "GE-Proton11-4", "draft": false, "prerelease": false,
    "assets": [
      { "name": "GE-Proton11-4-x86_64.tar.gz", "browser_download_url": "$u-x86_64.tar.gz" },
      { "name": "GE-Proton11-4-x86_64-llvm.tar.gz", "browser_download_url": "$u-x86_64-llvm.tar.gz" } ] } ]
JSON
cp "$WORK/t14b/sources.nix.before" "$d/sources.nix"
: >"$d/package.nix"
: >"$d/.nixflag"
STUB_CURL_FILE="$d/releases.json" run_update "$d"
check "run succeeds" "0" "$RC"
check "both variants are written" "2" "$(get "$d" variants)"
check "the hyphenated variant is an attribute" "1" "$(grep -c '^    x86_64-llvm = {$' "$d/sources.nix")"
jq '.[0].assets += [{name: "GE-Proton11-4-x86.64.tar.gz", browser_download_url: "https://example.invalid/odd"}]' "$d/releases.json" >"$d/odd.json"
cp "$WORK/t14b/sources.nix.before" "$d/sources.nix"
: >"$d/.nixflag"
STUB_CURL_FILE="$d/odd.json" run_update "$d"
check "a name that is no Nix attribute exits 1" "1" "$RC"
check "as a config-error" "config-error" "$(get "$d" error_type)"
check "and the log says which asset and why" "yes" "$(if grep -q "asset 'GE-Proton11-4-x86.64.tar.gz' gives the variant name 'x86.64', which cannot be a Nix attribute name" "$d/log"; then echo yes; else echo no; fi)"

# A single-page fetch made a tracked namespace invisible when upstream pushes a
# high-volume second namespace ahead of it: CachyOS/wine-cachyos carries ~370
# rolling experimental-* tags before the newest *-wine build tag, so
# github-tag + tagFilter found nothing and failed every scheduled run.
echo "Test 15: github-tag finds a tagFilter match on a later page"
d="$WORK/t15"
mkdir -p "$d/.github" "$d/pages"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x",
  "upstream": { "type": "github-tag", "owner": "o", "repo": "r", "tagFilter": "-wine$" },
  "packageFile": "package.nix", "versionAttr": "tag",
  "hashes": [] }
JSON
printf 'tag = "cachyos-10.0-20260425-wine";\n' >"$d/package.nix"
jq -nc '[range(100) | {name: "experimental-\(.)"}]' >"$d/pages/page1.json"
jq -nc '[range(100) | {name: "experimental-b\(.)"}]' >"$d/pages/page2.json"
jq -nc '[{name: "experimental-c0"}, {name: "cachyos-10.0-20260425-wine"},
         {name: "cachyos-10.0-20260407-wine"}]' >"$d/pages/page3.json"
STUB_CURL_PAGE_DIR="$d/pages" run_update "$d"
check "paged tag search exits 0" "0" "$RC"
check "newest -wine tag selected" "cachyos-10.0-20260425-wine" "$(get "$d" new_version)"
check "recognised up-to-date" "false" "$(get "$d" updated)"

# ---- Test 15b: an unmatchable filter still terminates -----------------------
echo "Test 15b: no tagFilter match anywhere -> bounded, fails closed"
d="$WORK/t15b"
mkdir -p "$d/.github" "$d/pages"
cp "$WORK/t15/.github/update.json" "$d/.github/update.json"
printf 'tag = "cachyos-10.0-20260425-wine";\n' >"$d/package.nix"
jq -nc '[range(100) | {name: "experimental-\(.)"}]' >"$d/pages/page1.json"
jq -nc '[{name: "experimental-tail"}]' >"$d/pages/page2.json"
STUB_CURL_PAGE_DIR="$d/pages" run_update "$d"
check "unmatchable filter exits 1" "1" "$RC"
check "error_type no-matching-tag" "no-matching-tag" "$(get "$d" error_type)"

echo "Test 15c: an upstream GitHub answers under another name fails the update as upstream-moved"
d="$WORK/t15c"
mkdir -p "$d/.github" "$d/pages"
cp "$WORK/t15/.github/update.json" "$d/.github/update.json"
printf 'tag = "cachyos-10.0-20260425-wine";\n' >"$d/package.nix"
cp "$WORK/t15/pages/"page*.json "$d/pages/"
STUB_CURL_HOME="new-home/r" STUB_CURL_PAGE_DIR="$d/pages" run_update "$d"
check "a moved upstream exits 1" "1" "$RC"
check "error_type upstream-moved" "upstream-moved" "$(get "$d" error_type)"
check "the log names where it answers now" "yes" "$(if grep -q 'new-home/r' "$d/log"; then echo yes; else echo no; fi)"
STUB_CURL_HOME="O/R" STUB_CURL_PAGE_DIR="$d/pages" run_update "$d"
check "the same name in another case is not a move" "0" "$RC"

echo "Test 15d: the highest version is the newest, not the one published last"
d="$WORK/t15d"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x",
  "upstream": { "type": "github-release", "owner": "o", "repo": "r" },
  "packageFile": "package.nix", "hashes": [] }
JSON
newest_beside() { # newest_beside <pinned> <tag, the last published first>...
  printf 'version = "%s";\n' "$1" >"$d/package.nix"
  shift
  printf '%s\n' "$@" | jq -nR '[inputs | {tag_name: ., draft: false, prerelease: false}]' >"$d/releases.json"
  : >"$d/.nixflag"
  STUB_CURL_FILE="$d/releases.json" run_update "$d"
  echo "$(get "$d" new_version) $(get "$d" updated)"
}
check "a last release of an older line is no update" "cachyos-11.0-20260601-slr false" \
  "$(newest_beside cachyos-11.0-20260601-slr cachyos-10.0-sunset-slr cachyos-11.0-20260601-slr)"
check "and does not hide the newer release under it" "cachyos-11.0-20260602-slr true" \
  "$(newest_beside cachyos-11.0-20260601-slr cachyos-10.0-sunset-slr cachyos-11.0-20260602-slr cachyos-11.0-20260601-slr)"
check "a release follows its own beta" "1.5.0 true" "$(newest_beside 1.5.0-beta.16 1.5.0 1.5.0-beta.16)"
check "and a late beta does not follow its release" "1.5.0 false" "$(newest_beside 1.5.0 1.5.0-beta.17 1.5.0)"
check "a leading v changes no order" "1.10.0 true" "$(newest_beside 1.9.0 1.9.1 v1.10.0 1.9.0)"

# ---- Test 16: standard case delegates to the nix-update shim ---------------
# A plain repo (declared hashes, literal scheme, no tagFilter / variantAssets /
# pythonRequirements / trackOnly) skips the full detection+hash path and calls
# nix-update, then the shared verification chain. NIX_UPDATE stubs the tool.
echo "Test 16: standard case delegates to the nix-update shim"
d="$WORK/t16"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x",
  "upstream": { "type": "github-release", "owner": "o", "repo": "r" },
  "packageFile": "package.nix", "hashes": [ "hash" ] }
JSON
printf '{\n  version = "1.0.0";\n  hash = "sha256-old";\n}\n' >"$d/package.nix"
cat >"$BIN/fake-nix-update" <<'SH'
#!/usr/bin/env bash
sed -i 's/version = "1.0.0"/version = "1.1.0"/' package.nix
SH
chmod +x "$BIN/fake-nix-update"
: >"$d/.nixflag"
NIX_UPDATE="fake-nix-update" run_update "$d"
check "shim exit 0" "0" "$RC"
check "shim updated true" "true" "$(get "$d" updated)"
check "shim new_version" "1.1.0" "$(get "$d" new_version)"

echo "Test 16b: shim reports no update when nix-update leaves the version"
d="$WORK/t16b"
mkdir -p "$d/.github"
cp "$WORK/t16/.github/update.json" "$d/.github/update.json"
printf '{\n  version = "1.0.0";\n  hash = "sha256-old";\n}\n' >"$d/package.nix"
cat >"$BIN/fake-nix-update-noop" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod +x "$BIN/fake-nix-update-noop"
: >"$d/.nixflag"
NIX_UPDATE="fake-nix-update-noop" run_update "$d"
check "shim no-op exit 0" "0" "$RC"
check "shim no-op updated false" "false" "$(get "$d" updated)"

echo "Test 16c: shim fails when nix-update sees a newer version but rewrites nothing"
d="$WORK/t16c"
mkdir -p "$d/.github"
cp "$WORK/t16/.github/update.json" "$d/.github/update.json"
printf '{\n  version = "1.0.0";\n  hash = "sha256-old";\n}\n' >"$d/package.nix"
cat >"$BIN/fake-nix-update-elsewhere" <<'SH'
#!/usr/bin/env bash
echo "Update 1.0.0 -> 1.1.0 in /elsewhere/default.nix"
echo "No changes detected, skipping remaining steps"
SH
chmod +x "$BIN/fake-nix-update-elsewhere"
: >"$d/.nixflag"
NIX_UPDATE="fake-nix-update-elsewhere" run_update "$d"
check "shim seen-but-unwritten exit 1" "1" "$RC"
check "shim seen-but-unwritten error_type" "config-error" "$(get "$d" error_type)"
check "shim seen-but-unwritten names the version it saw" "1.1.0" "$(get "$d" new_version)"

echo "Test 16d: shim points nix-update at the version file"
d="$WORK/t16d"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x",
  "upstream": { "type": "github-release", "owner": "o", "repo": "r" },
  "packageFile": "flake.nix", "hashes": [ "hash" ] }
JSON
printf '{\n  version = "1.0.0";\n  hash = "sha256-old";\n}\n' >"$d/flake.nix"
printf '{ version, src }: { inherit version src; }\n' >"$d/package.nix"
cat >"$BIN/fake-nix-update-override" <<'SH'
#!/usr/bin/env bash
file=""
while [ $# -gt 0 ]; do
  [ "$1" = "--override-filename" ] && file=$2
  shift
done
[ -n "$file" ] || { echo "no --override-filename given" >&2; exit 1; }
echo "Update 1.0.0 -> 1.1.0 in $file"
sed -i 's/version = "1.0.0"/version = "1.1.0"/' "$file"
SH
chmod +x "$BIN/fake-nix-update-override"
: >"$d/.nixflag"
NIX_UPDATE="fake-nix-update-override" run_update "$d"
check "shim with a versionFile exit 0" "0" "$RC"
check "shim with a versionFile updated true" "true" "$(get "$d" updated)"
check "shim rewrote the version file, not the package file" "1.1.0" "$(grep -oP 'version = "\K[^"]+' "$d/flake.nix")"

echo "Test 16e: shim hands every declared subpackage to nix-update"
d="$WORK/t16e"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x",
  "upstream": { "type": "github-release", "owner": "o", "repo": "r" },
  "packageFile": "package.nix", "hashes": [ "hash", "npmDepsHash" ], "subpackages": [ "ui", "docs" ] }
JSON
printf '{\n  version = "1.0.0";\n  hash = "sha256-old";\n  npmDepsHash = "sha256-old";\n}\n' >"$d/package.nix"
cat >"$BIN/fake-nix-update-args" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" >nix-update.args
sed -i 's/version = "1.0.0"/version = "1.1.0"/' package.nix
SH
chmod +x "$BIN/fake-nix-update-args"
: >"$d/.nixflag"
NIX_UPDATE="fake-nix-update-args" run_update "$d"
check "shim with subpackages exit 0" "0" "$RC"
check "each subpackage reaches nix-update" "--subpackage ui --subpackage docs" "$(grep -A1 -- '^--subpackage$' "$d/nix-update.args" | grep -v -- '^--$' | tr '\n' ' ' | sed 's/ $//')"

echo "Test 16f: a failing nix-update is named the updater's failure, and the version it saw is written before it exits"
d="$WORK/t16f"
mkdir -p "$d/.github"
cp "$WORK/t16/.github/update.json" "$d/.github/update.json"
printf '{\n  version = "15.2.0";\n  hash = "sha256-old";\n}\n' >"$d/package.nix"
cat >"$BIN/fake-nix-update-fails" <<'SH'
#!/usr/bin/env bash
echo "fetch https://github.com/BurntSushi/ripgrep/releases.atom"
echo "Update 15.2.0 -> 16.0.0 in package.nix"
sed -i 's/version = "15.2.0"/version = "16.0.0"/' package.nix
echo '       error: opening file "/nix/store/0yn6db264w1lmpybqirmi7inkya372q7-source": No such file or directory' >&2
echo "subprocess.CalledProcessError: Command '['nix-instantiate', '--eval']' returned non-zero exit status 1." >&2
exit 1
SH
chmod +x "$BIN/fake-nix-update-fails"
: >"$d/.nixflag"
NIX_UPDATE="fake-nix-update-fails" run_update "$d"
check "a failing nix-update fails the update" "1" "$RC"
check "it is named the updater's failure, not a build error" "updater-error" "$(get "$d" error_type)"
check "the version nix-update saw is the target version" "16.0.0" "$(get "$d" new_version)"

echo "Test 17: no-tracked-ignored-files check catches a tracked file inside an ignored dir"
d="$WORK/t17"
mkdir -p "$d/.claude"
(cd "$d" && git init -q && git config user.email t@t && git config user.name t &&
  printf '.claude/\n' >.gitignore && echo x >.claude/settings.json &&
  git add -f .gitignore .claude/settings.json && git commit -qm init)
GOT="$(cd "$d" && git ls-files -i -c --exclude-per-directory=.gitignore)"
check "check catches tracked+ignored file" ".claude/settings.json" "$GOT"

# ---- Tests 18: unstable-date base tracks upstream's tags --------------------

echo "Test 18: unstable-date takes its base from upstream's highest release tag and its day from the commit"
d="$WORK/t18"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x",
  "upstream": { "type": "github-commit", "owner": "o", "repo": "r", "branch": "main" },
  "versionScheme": "unstable-date",
  "packageFile": "package.nix", "hashes": [] }
JSON
printf '{\n  version = "1.1.1-unstable-2026-08-01";\n  rev = "old1111111111111111111111111111111111111";\n}\n' >"$d/package.nix"
printf '{ "sha": "%s" }\n' "$UPSTREAM_REV" >"$WORK/t18-commit.json"
printf '[{"name":"test-tag2"},{"name":"v1.2.0-rc1"},{"name":"v1.1.1"},{"name":"v1.1.2"},{"name":"v1.1.0"}]\n' >"$WORK/t18-tags.json"
: >"$d/.nixflag"
STUB_CURL_FILE="$WORK/t18-commit.json" STUB_CURL_TAGS_FILE="$WORK/t18-tags.json" run_update "$d"
check "base is upstream's highest release tag, junk and rc excluded" \
  "1.1.2-unstable-$UPSTREAM_DAY" "$(get "$d" new_version)"
check "derived base is what lands in the package" \
  "1.1.2-unstable-$UPSTREAM_DAY" "$(grep -oP 'version = "\K[^"]+' "$d/package.nix")"

echo "Test 18b: a tagless upstream keeps the base its version carries"
d="$WORK/t18b"
mkdir -p "$d/.github"
cp "$WORK/t18/.github/update.json" "$d/.github/update.json"
printf '{\n  version = "1.1.1-unstable-2026-08-01";\n  rev = "old1111111111111111111111111111111111111";\n}\n' >"$d/package.nix"
printf '[]\n' >"$WORK/t18b-tags.json"
: >"$d/.nixflag"
STUB_CURL_FILE="$WORK/t18-commit.json" STUB_CURL_TAGS_FILE="$WORK/t18b-tags.json" run_update "$d"
check "the base stays and the day moves" "1.1.1-unstable-$UPSTREAM_DAY" "$(get "$d" new_version)"

echo "Test 18c: a tag fetch error never invents a base"
d="$WORK/t18c"
mkdir -p "$d/.github"
cp "$WORK/t18/.github/update.json" "$d/.github/update.json"
printf '{\n  version = "1.1.1-unstable-2026-08-01";\n  rev = "old1111111111111111111111111111111111111";\n}\n' >"$d/package.nix"
before="$(cat "$d/package.nix")"
: >"$d/.nixflag"
STUB_CURL_FILE="$WORK/t18-commit.json" STUB_CURL_TAGS_FILE="/nonexistent-tags.json" run_update "$d"
check "tag fetch error exits 2 (retry next run)" "2" "$RC"
check "tag fetch error writes nothing" "$before" "$(cat "$d/package.nix")"

echo "Test 18d: unstable-date reads its rev from version.json, not only from .nix"
d="$WORK/t18d"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x",
  "upstream": { "type": "github-commit", "owner": "o", "repo": "r", "branch": "main" },
  "versionScheme": "unstable-date",
  "versionFile": "version.json", "hashes": [] }
JSON
printf '{ "version": "1.1.2-unstable-2026-08-01", "rev": "%s", "hash": "sha256-x", "date": "2026-08-01" }\n' "$UPSTREAM_REV" >"$d/version.json"
before="$(cat "$d/version.json")"
: >"$d/.nixflag"
STUB_CURL_FILE="$WORK/t18-commit.json" STUB_CURL_TAGS_FILE="$WORK/t18-tags.json" run_update "$d"
check "unchanged rev in version.json is a no-op" "false" "$(get "$d" updated)"
check "no-op leaves version.json byte-identical" "$before" "$(cat "$d/version.json")"

echo "Test 18e: a commit whose day cannot be read is retried on the next run, and nothing is written"
d="$WORK/t18e"
mkdir -p "$d/.github"
cp "$WORK/t18/.github/update.json" "$d/.github/update.json"
printf '{\n  version = "1.1.1-unstable-2026-08-01";\n  rev = "old1111111111111111111111111111111111111";\n}\n' >"$d/package.nix"
before="$(cat "$d/package.nix")"
printf '{ "sha": "%s" }\n' "${UPSTREAM_REV//[0-9a-f]/b}" >"$WORK/t18e-commit.json"
: >"$d/.nixflag"
STUB_CURL_FILE="$WORK/t18e-commit.json" STUB_CURL_TAGS_FILE="$WORK/t18-tags.json" run_update "$d"
check "a commit upstream does not serve exits 2" "2" "$RC"
check "and writes nothing" "$before" "$(cat "$d/package.nix")"
check "and git's own reason is in the log" "yes" "$(if grep -q "${UPSTREAM_REV//[0-9a-f]/b}" "$d/log" && grep -q '^fatal: ' "$d/log"; then echo yes; else echo no; fi)"

# ---- Test 19: a red check suite stops the update before it is pushed -------
echo "Test 19: a failing check aborts the update"
d="$WORK/t19"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x",
  "upstream": { "type": "github-release", "owner": "o", "repo": "r", "tagFilter": "^[0-9]" },
  "packageFile": "version.json", "hashes": [] }
JSON
printf '{ "version": "2026.1", "rev": "x", "hash": "sha256-x", "date": "x" }\n' >"$d/version.json"
: >"$d/.nixflag"
STUB_CHECKS_FAIL=1 STUB_CURL_FILE="$STD/tests/fixtures/mullvad-releases.json" run_update "$d"
check "update refuses to proceed" "1" "$RC"
check "reported as a check failure" "eval-error" "$(get "$d" error_type)"

echo "Test 10b: classifier reads coloured paths, every runner's attributes, and names a compile error"
d="$WORK/t10b"
mkdir -p "$d"
: >"$d/out.env"
printf '%s\n' \
  '=== log-ubuntu-latest' \
  "error: Cannot build '$(printf '\033[35;1m')/nix/store/eeee-eden-0.2.1.drv$(printf '\033[0m')'." \
  'eden> /build/source/src/core/memory/cheat_engine.cpp:240:47: error: '"'"'<unknown>'"'"' may be used uninitialized [-Werror=maybe-uninitialized]' \
  'ERROR:nix_fast_build:Failed attributes: .#checks.x86_64-linux.package-eden' \
  '=== log-ubuntu-24.04-arm' \
  'ERROR:nix_fast_build:Failed attributes: .#checks.aarch64-linux.package-eden .#checks.aarch64-linux.package-default' >"$d/build.log"
run_classify "$d" "$d/build.log"
check "classifier exits 0" "0" "$RC"
check "class compile-error" "compile-error" "$(get "$d" class)"
check "the coloured drv path is read" "/nix/store/eeee-eden-0.2.1.drv" "$(get "$d" failed_drvs)"
check "both runners' attributes are listed" "3" "$(get "$d" failed_attrs | tr ' ' '\n' | grep -c checks)"

echo "Test 10c: the classifier hands the report the line that named the class"
d="$WORK/t10c"
mkdir -p "$d"
: >"$d/out.env"
cat >"$d/build.log" <<'LOG'
error: Cannot build '/nix/store/hhhh-python3.14-unsloth-2026.10.8.drv'.
       Reason: builder failed with exit code 1.
python3.14-unsloth> Checking runtime dependencies for unsloth-2026.10.8-py3-none-any.whl
       >   - json5 not installed
       > Successfully built unsloth-2026.10.8-py3-none-any.whl
LOG
run_classify "$d" "$d/build.log"
check "a missing runtime dependency is named" "missing-python-dep" "$(get "$d" class)"
check "the evidence is the dependency line, not nix's header" "> - json5 not installed" "$(get "$d" evidence | tr -s ' ')"
d="$WORK/t10d"
mkdir -p "$d"
: >"$d/out.env"
cat >"$d/build.log" <<'LOG'
smoke> error: Cannot build '/nix/store/iiii-durdraw-0.31.1.drv'.
smoke>        > Builder called die: makeWrapper doesn't understand the arg --prefix PATH : /nix/store/jjjj-ansilove-4.2.2/bin
smoke>        > Backtrace:
ERROR:nix_fast_build:Failed attributes: .#checks.x86_64-linux.smoke
LOG
run_classify "$d" "$d/build.log"
check "a setup hook that dies is named" "setup-hook-error" "$(get "$d" class)"
check "its evidence carries the hook's own message" "1" "$(get "$d" evidence | grep -c "makeWrapper doesn't understand the arg")"
d="$WORK/t10e"
mkdir -p "$d"
: >"$d/out.env"
printf 'error: Cannot build %s.\nsomething nobody has a pattern for\n' "'/nix/store/kkkk-x.drv'" >"$d/build.log"
run_classify "$d" "$d/build.log"
check "an unknown failure stays unclassified" "unclassified" "$(get "$d" class)"
check "and carries no evidence" "" "$(get "$d" evidence)"

echo "Test 20: classifier names a substitution whose pattern upstream moved"
d="$WORK/t20"
mkdir -p "$d"
: >"$d/out.env"
cat >"$d/build.log" <<'LOG'
error: Cannot build '/nix/store/dddd-unsloth-2026.4.5.drv'.
       Reason: builder failed with exit code 1.
       > substituteStream() in derivation python3.14-unsloth: ERROR: pattern requires\ =\ \[\"setuptools==80.9.0\"\] doesn't match anything in file 'pyproject.toml'
LOG
run_classify "$d" "$d/build.log"
check "classifier exits 0" "0" "$RC"
check "class substitution-pattern-drift" "substitution-pattern-drift" "$(get "$d" class)"
check "the failing drv is still listed" "1" "$(get "$d" failed_drvs | tr ' ' '\n' | grep -c drv)"

echo "Test 21: a git-ls-remote base comes from upstream's newest release tag"
d="$WORK/t21"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x", "versionScheme": "unstable-date",
  "upstream": { "type": "git-ls-remote", "url": "u", "branch": "main" },
  "packageFile": "package.nix", "hashes": ["hash"] }
JSON
cat >"$d/package.nix" <<'NIX'
{ }: { rev = "1111111111111111111111111111111111111111"; version = "0.0.1-unstable-2020-01-01"; hash = "sha256-AAAA"; }
NIX
: >"$d/.nixflag"
STUB_GIT_REV="$UPSTREAM_REV" \
  STUB_GIT_TAGS="$(printf 'aaa\trefs/tags/v0.2.0\nbbb\trefs/tags/test-tag2\nccc\trefs/tags/v0.2.1\nddd\trefs/tags/0.0.3.git\neee\trefs/tags/v0.3.0-rc1\n')" \
  run_update "$d"
check "the newest release tag wins, junk and rc excluded" "0.2.1-unstable-$UPSTREAM_DAY" "$(get "$d" new_version)"

# ---- Test 22: check-shell-pipelines covers workflow files ------------------
# GitHub runs every step under `bash -eo pipefail`, so a piped grep in a
# workflow is the same fail-open as one in a script. The shipped ci.yml and
# maintenance.yml carried three such pipelines the .sh/.nix-only scan never saw.
echo "Test 22: check-shell-pipelines flags a workflow pipeline and accepts the here-string form"
CHECKER="$STD/scripts/check-shell-pipelines.sh"
d="$WORK/t22"
mkdir -p "$d/.github/workflows"
(cd "$d" && git init -q && git config user.email t@t && git config user.name t)
printf 'run: |\n  if ! nix eval .#x | grep -qx true; then exit 0; fi\n' >"$d/.github/workflows/ci.yml" # pipefail-safe: the fixture the checker must refuse
(cd "$d" && git add -A && git commit -qm bad && bash "$CHECKER" >"$d/log" 2>&1)
check "a piped grep -q in a workflow is refused" "1" "$?"
check "the finding names the workflow file" "1" "$(grep -c 'workflows/ci.yml' "$d/log")"
# shellcheck disable=SC2016
printf 'run: |\n  declared=$(nix eval .#x)\n  if [ "$declared" != true ]; then exit 0; fi\n' >"$d/.github/workflows/ci.yml"
(cd "$d" && git add -A && git commit -qm good && bash "$CHECKER" >"$d/log" 2>&1)
check "the captured form passes" "0" "$?"
printf 'if [ ! -e list ] || grep -q missing list; then\n  exit 1\nfi\n' >"$d/either.sh"
(cd "$d" && git add -A && git commit -qm either && bash "$CHECKER" >"$d/log" 2>&1)
check "grep -q on a file after || passes, as no producer is cut off" "0 " "$? $(cat "$d/log")"
printf 'if [ ! -e list ] || cat list | grep -q missing; then\n  exit 1\nfi\n' >"$d/either.sh" # pipefail-safe: the fixture the checker must refuse
(cd "$d" && git add -A && git commit -qm both && bash "$CHECKER" >"$d/log" 2>&1)
check "a piped grep -q is refused also where || stands in the same line" "1 1" "$? $(grep -c '^either.sh:1: ' "$d/log")"

if command -v nix >/dev/null 2>&1; then
  echo "Test 23: after-lock-update runs the flake's app and stages only what it rewrote"
  HOOK="$STD/after-lock-update.sh"
  NP=$(nix eval --impure --raw --expr "(builtins.getFlake \"$STD\").inputs.nixpkgs.outPath")
  hook_fixture() { # hook_fixture <dir> <app script, or empty for no apps>
    mkdir -p "$1"
    if [ -z "$2" ]; then
      printf '{ outputs = _: { }; }\n' >"$1/flake.nix"
    else
      cat >"$1/flake.nix" <<NIX
{
  inputs.nixpkgs.url = "path:$NP";
  outputs = { nixpkgs, ... }: {
    apps = nixpkgs.lib.genAttrs [ "x86_64-linux" "aarch64-linux" ] (system: {
      after-lock-update = {
        type = "app";
        program = "\${nixpkgs.legacyPackages.\${system}.writeShellScript "hook" ''$2''}";
      };
    });
  };
}
NIX
    fi
    printf 'old\n' >"$1/pinned.txt"
    (cd "$1" && git init -q && git config user.email t@t && git config user.name t && git add -A &&
      nix flake lock && git add -A && git commit -qm fixture) >"$1.setup.log" 2>&1 || {
        echo "  fixture setup failed:"
        sed "s/^/    /" "$1.setup.log"
      }
  }
  run_hook() {
    (cd "$1" && bash "$HOOK" >"$1.log" 2>&1)
    local rc=$?
    [ "$rc" -eq 0 ] || tail -5 "$1.log" | sed "s/^/    hook: /"
    return "$rc"
  }

  d="$WORK/t23a"
  hook_fixture "$d" ""
  run_hook "$d"
  check "a flake with no apps is a clean no-op" "0" "$?"
  check "and says there was no app to run" "1" "$(grep -c 'nothing to run' "$d.log")"
  check "and no option reference to write" "1" "$(grep -c 'nothing to write' "$d.log")"

  d="$WORK/t23b"
  hook_fixture "$d" 'echo new > pinned.txt'
  run_hook "$d"
  check "an app rewriting a tracked file exits 0" "0" "$?"
  check "the rewritten file is staged" "pinned.txt" "$(cd "$d" && git diff --cached --name-only)"

  d="$WORK/t23c"
  hook_fixture "$d" 'echo stray > stray.txt'
  run_hook "$d"
  check "an app leaving an untracked file fails closed" "1" "$?"
  check "the failure names the file" "1" "$(grep -c 'stray.txt' "$d.log")"

  d="$WORK/t23d"
  hook_fixture "$d" 'exit 3'
  if run_hook "$d"; then failed=0; else failed=1; fi
  check "a failing app fails the hook" "1" "$failed"

  d="$WORK/t23e"
  hook_fixture "$d" ""
  printf '{ outputs = _: { ' >"$d/flake.nix"
  (cd "$d" && git add -A)
  if run_hook "$d"; then failed=0; else failed=1; fi
  check "a flake that does not evaluate fails the hook" "1" "$failed"

  reference_fixture() { # reference_fixture <dir> <tracked|untracked>: a flake whose only check lives on another system
    mkdir -p "$1/docs"
    printf '%s\n' '{ outputs = _: { checks.riscv64-linux.std-option-reference.rendered = "the new page\n"; }; }' >"$1/flake.nix"
    [ "$2" = tracked ] && printf 'the old page\n' >"$1/docs/OPTIONS.md"
    (cd "$1" && git init -q && git config user.email t@t && git config user.name t && git add -A &&
      git commit -qm fixture) >"$1.setup.log" 2>&1 || {
        echo "  fixture setup failed:"
        sed "s/^/    /" "$1.setup.log"
      }
  }

  d="$WORK/t23pins"
  hook_fixture "$d" ""
  mkdir -p "$d/.github/workflows"
  printf '      - uses: DeterminateSystems/determinate-nix-action@16f94ba7aae399b9f9077c254b6719ec6de7e3e3 # v3.24.2\n' >"$d/.github/workflows/own.yml"
  (cd "$d" && git add -A && git commit -qm workflow)
  run_hook "$d"
  check "after-lock-update moves a stale action pin of the repo's own workflow and exits 0" "0" "$?"
  check "the workflow now carries the standard's pin" \
    "$(grep -rhoE -m1 'uses: DeterminateSystems/determinate-nix-action@[0-9a-f]{40} # [^ ]+' "$STD/.github/workflows" | head -1)" \
    "$(grep -oE 'uses: .*' "$d/.github/workflows/own.yml")"
  check "and it is staged" ".github/workflows/own.yml" "$(cd "$d" && git diff --cached --name-only)"

  d="$WORK/t23f"
  reference_fixture "$d" tracked
  run_hook "$d"
  check "an option reference is rewritten on a host the flake declares nothing for" "0" "$?"
  check "the page is what the check renders" "the new page" "$(cat "$d/docs/OPTIONS.md")"
  check "and it is staged" "docs/OPTIONS.md" "$(cd "$d" && git diff --cached --name-only)"

  d="$WORK/t23g"
  reference_fixture "$d" untracked
  run_hook "$d"
  check "a reference git does not track yet fails closed" "1" "$?"
  check "and the failure names it" "1" "$(grep -cx 'docs/OPTIONS.md' "$d.log")"
else
  echo "Test 23 skipped (nix unavailable)"
fi

echo "Test 24: report-failure keeps one open issue per failure and says how long it has failed"
REPORT="$STD/report-failure.sh"
GHBIN="$WORK/ghbin"
mkdir -p "$GHBIN"
cat >"$GHBIN/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_CALLS"
if [ -n "${STUB_GH_FAIL:-}" ]; then exit 1; fi
if [ -n "${STUB_GH_FAIL_TIMES:-}" ]; then
  n=0
  if [ -f "$GH_CALLS.fails" ]; then n=$(cat "$GH_CALLS.fails"); fi
  if [ "$n" -lt "$STUB_GH_FAIL_TIMES" ]; then
    echo $((n + 1)) >"$GH_CALLS.fails"
    exit 1
  fi
fi
prev=""
for a in "$@"; do
  if [ "$prev" = "--body-file" ]; then cp "$a" "$GH_BODY"; fi
  prev="$a"
done
case "$1 $2" in
"label list") cat "${STUB_GH_LABELS:-/dev/null}" ;;
"issue list") cat "$STUB_GH_LIST" ;;
"issue create") echo "https://github.com/o/r/issues/42" ;;
esac
exit 0
SH
chmod +x "$GHBIN/gh"
report_fixture() { # report_fixture <dir> <open-issues-json>
  mkdir -p "$1"
  : >"$1/out.env"
  : >"$1/calls"
  printf '%s\n' "$2" >"$1/list.json"
  printf 'update-failed\nmaintenance\n' >"$1/labels"
  printf '## Update failed: x 1 -> 2\n' >"$1/head.md"
  printf '%s\n' 'building x' "$(printf '\033[31m')error:$(printf '\033[0m') builder for x failed" "$(printf 'y%.0s' $(seq 1 500))" >"$1/build.log"
}
run_report() { # run_report <dir> <title>
  (cd "$1" && PATH="$GHBIN:$PATH" GH_CALLS="$1/calls" GH_BODY="$1/body.md" STUB_GH_LIST="$1/list.json" STUB_GH_LABELS="$1/labels" \
    STUB_GH_FAIL="${STUB_GH_FAIL:-}" STUB_GH_FAIL_TIMES="${STUB_GH_FAIL_TIMES:-}" REPORT_RETRY_DELAY=0 GITHUB_REPOSITORY=o/r GITHUB_RUN_ID=7 GITHUB_OUTPUT="$1/out.env" \
    FAILED_ATTRS=".#checks.x86_64-linux.package-x" FAIL_EVIDENCE="${FAIL_EVIDENCE:-}" \
    bash "$REPORT" update-failed "Update " "$2" "$1/head.md" "$1/build.log" >"$1/rlog" 2>&1)
  RC=$?
}
today=$(date -u +%F)

d="$WORK/t24a"
report_fixture "$d" '[]'
run_report "$d" "Update x 1 -> 2: build-error"
check "a first failure exits 0" "0" "$RC"
check "a first failure files one issue" "1" "$(grep -c '^issue create --label update-failed --title Update x 1 -> 2: build-error' "$d/calls")"
check "the issue number is reported" "42" "$(get "$d" number)"
check "the body says which run first reported it" "1" "$(grep -c "^First reported on $today by https://github.com/o/r/actions/runs/7$" "$d/body.md")"
check "the body names the failing target" "1" "$(grep -c '^\.#checks\.x86_64-linux\.package-x$' "$d/body.md")"
check "the first-error block opens on the plain error line" "1" "$(sed -n '/First error/,/<\/details>/p' "$d/body.md" | grep -c '^error: builder for x failed$')"
check "the body carries no terminal colour codes" "0" "$(grep -c $'\033' "$d/body.md")"
check "a long log line is cut to 300 characters" "300" "$(grep -m1 '^yyy' "$d/body.md" | tr -d '\n' | wc -c)"
check "an unclassified failure has no cause section" "0" "$(grep -c '^### Cause$' "$d/body.md")"

check "a repo that has the label gets no new one" "0" "$(grep -c '^label create' "$d/calls")"

d="$WORK/t24l"
report_fixture "$d" '[]'
printf 'bug\n' >"$d/labels"
run_report "$d" "Update x 1 -> 2: build-error"
check "a repo without the label still gets its issue" "0" "$RC"
check "the missing label is created first" "label create update-failed" "$(grep -m1 -E '^(label create|issue create)' "$d/calls" | cut -d' ' -f1-3)"
check "the issue is then filed under it" "1" "$(grep -c '^issue create --label update-failed' "$d/calls")"

d="$WORK/t24h"
report_fixture "$d" '[]'
FAIL_EVIDENCE="> - json5 not installed" run_report "$d" "Update x 1 -> 2: missing-python-dep"
check "a classified failure opens with its cause" "1" "$(grep -c '^### Cause$' "$d/body.md")"
check "the cause section quotes the line that named the class" "1" "$(awk '/^### Cause/ { f = 1 } f && /^<details/ { exit } f' "$d/body.md" | grep -c '^> - json5 not installed$')"
check "the cause comes before the first error" "1" "$(awk '/^### Cause/{c=NR} /First error/{f=NR} END {print (c && f && c < f) ? 1 : 0}' "$d/body.md")"

d="$WORK/t24b"
report_fixture "$d" '[{"number":7,"title":"Update x 1 -> 2: build-error","createdAt":"2026-10-04T06:10:00Z"}]'
run_report "$d" "Update x 1 -> 2: build-error"
check "a repeat failure exits 0" "0" "$RC"
check "a repeat failure files nothing new" "0" "$(grep -c '^issue create' "$d/calls")"
check "a repeat failure edits the open issue" "1" "$(grep -c '^issue edit 7 --title Update x 1 -> 2: build-error' "$d/calls")"
check "an unchanged failure adds no comment" "0" "$(grep -c '^issue comment' "$d/calls")"
days=$((($(date -u -d "$today" +%s) - $(date -u -d 2026-10-04 +%s)) / 86400))
check "the body counts the days the issue has been open" "1" "$(grep -c "^Open since 2026-10-04 ($days days); no run has succeeded since\. Latest failing run on $today: " "$d/body.md")"
check "the open issue keeps its number" "7" "$(get "$d" number)"

d="$WORK/t24c"
report_fixture "$d" '[{"number":7,"title":"Update x 1 -> 2: build-error","createdAt":"2026-10-04T06:10:00Z"}]'
run_report "$d" "Update x 1 -> 3: compile-error"
check "a changed failure edits the open issue" "1" "$(grep -c '^issue edit 7 --title Update x 1 -> 3: compile-error' "$d/calls")"
check "a changed report comments once, naming both titles" "1" "$(grep -c '^issue comment 7 --body Now reported as: Update x 1 -> 3: compile-error (previously: Update x 1 -> 2: build-error)' "$d/calls")"

d="$WORK/t24d"
report_fixture "$d" '[{"number":9,"title":"Update x 1 -> 2: build-error","createdAt":"2026-10-05T06:10:00Z"},{"number":7,"title":"Update x 1 -> 2: build-error","createdAt":"2026-10-04T06:10:00Z"},{"number":8,"title":"Maintenance: flake.lock update broke build (eval-error)","createdAt":"2026-10-04T06:10:00Z"}]'
run_report "$d" "Update x 1 -> 2: build-error"
check "a duplicate is closed into the oldest" "1" "$(grep -c '^issue close 9 --reason not planned --comment The same failure is tracked in #7\.' "$d/calls")"
check "an issue with another prefix is left alone" "0" "$(grep -c ' 8 ' "$d/calls")"
check "the oldest stays the open one" "1" "$(grep -c '^issue edit 7 ' "$d/calls")"

d="$WORK/t24e"
report_fixture "$d" '[]'
STUB_GH_FAIL=1 run_report "$d" "Update x 1 -> 2: build-error"
check "a failing gh fails the report" "1" "$RC"
check "a failing gh is tried three times before the report gives up" "3" "$(wc -l <"$d/calls")"

d="$WORK/t24g"
report_fixture "$d" '[]'
STUB_GH_FAIL_TIMES=2 run_report "$d" "Update x 1 -> 2: build-error"
check "a gh call that fails twice and then answers still files the issue" "0:42" "$RC:$(get "$d" number)"

d="$WORK/t24f"
report_fixture "$d" '[]'
rm "$d/build.log"
run_report "$d" "Update x 1 -> 2: build-error"
check "a missing log fails the report before any gh call" "1:0" "$RC:$(wc -l <"$d/calls")"

first_error() { sed -n '/<summary>First error<\/summary>/,/<\/details>/p' "$1/body.md" | sed '1,3d' | sed '/^```$/,$d'; }

d="$WORK/t24i"
report_fixture "$d" '[]'
with_escapes >"$d/build.log" <<'LOG'
^[[2mopenwrt-series-applies>^[[0m applying 0008-mac80211-brcmfmac-enable-2.4-ghz-vht-on-bcm4366.patch
^[[2mopenwrt-series-applies>^[[0m ^[[31;1merror:^[[0m Cannot build '^[[35;1m/nix/store/3wgchy0rrd2ba67vkryrad0qm6hrvhhn-openwrt-series-applies.drv^[[0m'.^[[0m
^[[2mopenwrt-series-applies>^[[0m        Reason: ^[[31;1mbuilder failed with exit code 1^[[0m.^[[0m
^[[2mopenwrt-series-applies>^[[0m        Output paths:
^[[2mopenwrt-series-applies>^[[0m          ^[[35;1m/nix/store/qb0vkik39d04nc9pg27dw0q6gipn4jqm-openwrt-series-applies^[[0m^[[0m
^[[2mopenwrt-series-applies>^[[0m        Last 25 log lines:
^[[2mopenwrt-series-applies>^[[0m        > patching file target/linux/bcm4908/image/Makefile
^[[2mopenwrt-series-applies>^[[0m        > patching file target/linux/bcm4908/image/asus_rt-ac86u/rom/etc/image_ident
^[[2mopenwrt-series-applies>^[[0m        > patching file target/linux/bcm4908/image/asus_rt-ac86u/rom/etc/image_version
^[[2mopenwrt-series-applies>^[[0m        > applying 0004-bcm63xx-cfe-add-board-files-kept-beside-the-package.patch
^[[2mopenwrt-series-applies>^[[0m        > patching file package/kernel/bcm63xx-cfe/Makefile
^[[2mopenwrt-series-applies>^[[0m        > applying 0005-bcm4908-enable-pcie.patch
^[[2mopenwrt-series-applies>^[[0m        > patching file target/linux/bcm4908/Makefile
^[[2mopenwrt-series-applies>^[[0m        > patching file target/linux/bcm4908/config-6.18
^[[2mopenwrt-series-applies>^[[0m        > patching file target/linux/bcm4908/patches-6.18/312-arm64-dts-broadcom-bcm4908-add-PCIe-controllers.patch
^[[2mopenwrt-series-applies>^[[0m        > patching file target/linux/bcm4908/patches-6.18/810-PCI-brcmstb-map-BCM4908-inbound-windows-through-UBUS.patch
^[[2mopenwrt-series-applies>^[[0m        > patching file target/linux/bcm4908/patches-6.18/816-PCI-brcmstb-unmask-the-BCM4908-interrupts-in-CPU_INTR1.patch
^[[2mopenwrt-series-applies>^[[0m        > patching file target/linux/bcm4908/patches-6.18/313-arm64-dts-broadcom-bcmbca-rt-ac86u-enable-PCIe.patch
^[[2mopenwrt-series-applies>^[[0m        > applying 0006-bcm4908-rt-ac86u-enable-wi-fi.patch
^[[2mopenwrt-series-applies>^[[0m        > patching file target/linux/bcm4908/base-files/lib/preinit/81_brcmfmac_nvram
^[[2mopenwrt-series-applies>^[[0m        > patching file target/linux/bcm4908/config-6.18
^[[2mopenwrt-series-applies>^[[0m        > patching file target/linux/bcm4908/image/Makefile
^[[2mopenwrt-series-applies>^[[0m        > applying 0007-bcm4908-rt-ac86u-add-usb-and-leds.patch
^[[2mopenwrt-series-applies>^[[0m        > patching file target/linux/bcm4908/base-files/etc/board.d/01_leds
^[[2mopenwrt-series-applies>^[[0m        > patching file target/linux/bcm4908/patches-6.18/314-arm64-dts-broadcom-bcmbca-rt-ac86u-add-USB-and-LEDs.patch
^[[2mopenwrt-series-applies>^[[0m        > applying 0008-mac80211-brcmfmac-enable-2.4-ghz-vht-on-bcm4366.patch
^[[2mopenwrt-series-applies>^[[0m        > patching file package/kernel/mac80211/Makefile
^[[2mopenwrt-series-applies>^[[0m        > Hunk #1 FAILED at 12.
^[[2mopenwrt-series-applies>^[[0m        > 1 out of 1 hunk FAILED -- saving rejects to file package/kernel/mac80211/Makefile.rej
^[[2mopenwrt-series-applies>^[[0m        > patching file package/kernel/mac80211/patches/brcm/880-wifi-brcmfmac-enable-2.4-GHz-VHT-on-BCM4366-before-AP-bring-up.patch
^[[2mopenwrt-series-applies>^[[0m        > does not apply to this OpenWrt tree without fuzz, rebase it: 0008-mac80211-brcmfmac-enable-2.4-ghz-vht-on-bcm4366.patch
^[[2mopenwrt-series-applies>^[[0m        For full logs, run:
^[[2mopenwrt-series-applies>^[[0m          ^[[1mnix log /nix/store/3wgchy0rrd2ba67vkryrad0qm6hrvhhn-openwrt-series-applies.drv^[[0m^[[0m
WARNING:nix_fast_build.build:build openwrt-series-applies exited with 1 (attempt 1/1)
^[[2mopenwrt-shipped-defaults>^[[0m ^[[35;1mwarning:^[[0m unknown setting 'lazy-trees'^[[0m
ERROR:nix_fast_build:Failed attributes: .#checks.aarch64-linux.openwrt-series-applies
LOG
run_report "$d" "Maintenance: flake.lock update failed (check-error)"
check "the excerpt opens on the failing builder's error" "openwrt-series-applies> error: Cannot build '/nix/store/3wgchy0rrd2ba67vkryrad0qm6hrvhhn-openwrt-series-applies.drv'." "$(first_error "$d" | head -1)"
check "the excerpt carries the builder's verdict" "1" "$(first_error "$d" | grep -c 'Hunk #1 FAILED at 12\.$')"
check "the excerpt ends on the builder's last line" "openwrt-series-applies>        > does not apply to this OpenWrt tree without fuzz, rebase it: 0008-mac80211-brcmfmac-enable-2.4-ghz-vht-on-bcm4366.patch" "$(first_error "$d" | tail -1)"

d="$WORK/t24j"
report_fixture "$d" '[]'
cp "$WORK/t11f/build.log" "$d/build.log"
run_report "$d" "Update proton-ge 1 -> 2: source-not-found"
check "a builder's own error line beside Nix's block does not open the excerpt" "error: Cannot build '/nix/store/bpdbvak1dnsf2zki2g5805lp987pxjbf-source.drv'." "$(first_error "$d" | head -1)"
check "the excerpt ends on the builder's verdict" "       > error: cannot download source from any mirror" "$(first_error "$d" | tail -1)"

d="$WORK/t24k"
report_fixture "$d" '[]'
cp "$WORK/t11g/build.log" "$d/build.log"
run_report "$d" "Update eden 1 -> 2: eval-error"
check "an evaluation error's excerpt ends on the last line of its trace" "            6|   version =" "$(first_error "$d" | tail -1)"

echo "Test 25: sync.sh writes the callers and deletes retired copies, except a custom updater; a first-party repo carries no Update caller"
SYNC="$STD/sync.sh"
HEADS="$STD/heads"
d="$WORK/t25"
for r in plain custom firstparty; do
  mkdir -p "$d/$r/.git" "$d/$r/.github/workflows" "$d/$r/scripts"
  printf 'stale\n' >"$d/$r/.github/workflows/ci.yml"
  printf 'stale\n' >"$d/$r/.github/workflows/update.yml"
  printf '#!/usr/bin/env bash\n' >"$d/$r/scripts/heal-overlays.sh"
  printf '#!/usr/bin/env bash\n' >"$d/$r/scripts/update.sh"
done
printf '{"upstream":{"type":"github-release"}}\n' >"$d/plain/.github/update.json"
printf '{"upstream":{"type":"custom"}}\n' >"$d/custom/.github/update.json"
printf '{"upstream":{"type":"none"}}\n' >"$d/firstparty/.github/update.json"
before=$(cd "$d/plain" && find . | sort)
PKG_REPOS_DIR="$d" bash "$SYNC" --check plain >"$d/check.log"
check "a repo carrying stale and retired files is reported as drift" "1" "$?"
check "--check changes nothing" "stale" "$(cat "$d/plain/.github/workflows/ci.yml")"
check "--check writes no file, also no .gitignore into a repo that has none" "$before" "$(cd "$d/plain" && find . | sort)"
check "--check names a missing .gitignore's baseline as drift" "yes" "$(if grep -q 'gitignore misses baseline' "$d/check.log"; then echo yes; else echo no; fi)"
PKG_REPOS_DIR="$d" bash "$SYNC" plain custom firstparty >"$d/log"
check "sync exits clean" "0" "$?"
if cmp -s "$STD/callers/ci.yml" "$d/plain/.github/workflows/ci.yml"; then same=yes; else same=no; fi
check "the CI workflow becomes the caller" "yes" "$same"
check "a retired script is deleted" "absent" "$([ -e "$d/plain/scripts/heal-overlays.sh" ] && echo present || echo absent)"
check "the canonical updater copy is deleted" "absent" "$([ -e "$d/plain/scripts/update.sh" ] && echo present || echo absent)"
check "a custom repo keeps its own updater" "present" "$([ -e "$d/custom/scripts/update.sh" ] && echo present || echo absent)"
check "a custom repo still loses the other retired copies" "absent" "$([ -e "$d/custom/scripts/heal-overlays.sh" ] && echo present || echo absent)"
if cmp -s "$STD/callers/update.yml" "$d/plain/.github/workflows/update.yml"; then same=yes; else same=no; fi
check "a repo with an upstream gets the Update caller" "yes" "$same"
check "a first-party repo loses its Update caller" "absent" "$([ -e "$d/firstparty/.github/workflows/update.yml" ] && echo present || echo absent)"
if cmp -s "$STD/callers/ci.yml" "$d/firstparty/.github/workflows/ci.yml"; then same=yes; else same=no; fi
check "a first-party repo still gets the CI caller" "yes" "$same"
if cmp -s "$STD/.github/ISSUE_TEMPLATE/task.yml" "$d/plain/.github/ISSUE_TEMPLATE/task.yml"; then same=yes; else same=no; fi
check "a repo gets the task form" "yes" "$same"
check "a repo is given no ignore line about the standard's own tree" "0" "$(grep -cE '^!|(^|/)tests/' "$d/plain/.gitignore")"
printf '!tests/fixtures/consumer-stale/CLAUDE.md\n' >>"$d/plain/.gitignore"
PKG_REPOS_DIR="$d" bash "$SYNC" plain >"$d/log"
check "such a line an earlier release wrote is taken out again" "0" "$(grep -cxF '!tests/fixtures/consumer-stale/CLAUDE.md' "$d/plain/.gitignore")"
printf '.planning/\nAI-tasks.json\n# AI agent artifacts — never tracked (also enforced by the no-ai-files CI gate)\n' >>"$d/plain/.gitignore"
PKG_REPOS_DIR="$d" bash "$SYNC" --check plain >"$d/check.log"
check "a line an earlier baseline carried, of one private setup or naming a gate that is gone, is named as drift" "3" "$(grep -c 'still ignores' "$d/check.log")"
PKG_REPOS_DIR="$d" bash "$SYNC" plain >"$d/log"
check "such a line is taken out of the repo's ignore list" "0" "$(grep -cE '^\.planning/$|^AI-tasks\.json$|no-ai-files' "$d/plain/.gitignore")"
check "the baseline gives a repo no such line" "0" "$(grep -cxE 'AI-progress\.json|AI-tasks\.json|\.session-handoff\*\.md|\.superpowers/|\.ai-context/|\.planning/' "$STD/.gitignore")"
check "no workflow names a file of that setup" "0" "$(cat "$STD"/.github/workflows/*.yml "$STD"/callers/*.yml | grep -c 'AI-')"
PKG_REPOS_DIR="$d" bash "$SYNC" --check plain custom firstparty >/dev/null
check "a synced repo is in sync" "0" "$?"
printf 'not json\n' >"$d/plain/.github/update.json"
if PKG_REPOS_DIR="$d" bash "$SYNC" --check plain >/dev/null 2>&1; then rc=passed; else rc=failed; fi
check "a malformed update.json fails the sync instead of guessing its type" "failed" "$rc"

echo "Test 25b: fleet-roll --build-on-ci is an option, and refuses --skip-build, which would skip its evaluation too"
d="$WORK/t25b"
mkdir -p "$d"
PKG_REPOS_DIR="$d" bash "$STD/scripts/fleet-roll.sh" --help >"$d/help"
check "--help names --build-on-ci" "yes" "$(grep -q -- '--build-on-ci' "$d/help" && echo yes || echo no)"
PKG_REPOS_DIR="$d" bash "$STD/scripts/fleet-roll.sh" --build-on-ci --skip-build >"$d/out" 2>&1
check "--build-on-ci with --skip-build exits 2" "2" "$?"
check "and says why" "yes" "$(grep -q 'build-on-ci still evaluates every system' "$d/out" && echo yes || echo no)"

echo "Test 25c: fleet-roll refuses notes the commit hook would refuse, before it reaches a repo"
d="$WORK/t25c"
mkdir -p "$d/repos"
printf 'A line of the notes that runs on well past the seventy-two characters a commit body may hold.\n' >"$d/long"
printf 'Only the lock moves; no synced file changes.\n' >"$d/fine"
PKG_REPOS_DIR="$d/repos" bash "$STD/scripts/fleet-roll.sh" --execute --notes "$d/long" >"$d/out" 2>&1
check "notes with a line over 72 exit 2" "2" "$?"
check "and the refusal carries the hook's own reason" "yes" "$(grep -q 'wrap the body at 72' "$d/out" && echo yes || echo no)"
(
  eval "$(sed -n '/^roll_message() {$/,/^}$/p' "$STD/scripts/fleet-roll.sh")"
  NOTES="$d/fine" roll_message v1.2.3 'Test: the canonical build, run locally before this push' | bash "$STD/scripts/check-commit-message.sh" /dev/stdin
) >"$d/fine.out" 2>&1
check "wrapped notes make a message the hook accepts" "0" "$?"

echo "Test 27: check-commit-message refuses each shape the standard names and accepts a conforming message"
CHECKER="$STD/scripts/check-commit-message.sh"
d="$WORK/t27"
mkdir -p "$d"
message() {
  printf '%b' "$2" >"$d/$1"
  bash "$CHECKER" buildhost "$d/$1" >"$d/$1.log" 2>&1
}
good='feat(std): check the commit message\n\nA terminal commit obeyed no shape.\n\nTest: tests/run.sh, all pass\n'
message good "$good"
check "a conforming message passes" "0" "$?"
message fix 'fix(std): keep the lock when a fetch fails\n\nbody\n\nCause: the retry never re-read it\nTest: tests/run.sh\n'
check "a fix commit with a Cause: line passes" "0" "$?"
message editor "$good# a comment git strips\n# ------------------------ >8 ------------------------\nsee /home/me, someone@example.com\n"
check "the editor's comments and the diff below the scissors line are not read" "0" "$?"
refused() {
  local rc=0
  message "$2" "$3" || rc=$?
  check "$1 is refused" "1" "$rc"
  check "$1 is named" "1" "$(grep -c -- "$4" "$d/$2.log")"
}
message coauthor 'feat(std): add stuff\n\nbody\n\nTest: none, docs\n\nCo-authored-by: Some One <12345+some-one@users.noreply.github.com>\n'
check "a human co-author through a GitHub noreply address passes" "0" "$?"
refused "a co-author with a personal address" coauthormail 'feat(std): add stuff\n\nbody\n\nTest: none, docs\n\nCo-authored-by: Some One <some.one@example.com>\n' 'noreply'
refused "a bot co-author" coauthorbot 'feat(std): add stuff\n\nbody\n\nTest: none, docs\n\nCo-authored-by: github-actions[bot] <41898282+github-actions[bot]@users.noreply.github.com>\n' 'noreply'
refused "a tool co-author" coauthortool 'feat(std): add stuff\n\nbody\n\nTest: none, docs\n\nCo-authored-by: Claude <12345+claude@users.noreply.github.com>\n' 'tool or a bot'
refused "a co-author line alone as the body" coauthoronly 'feat(std): add stuff\n\nTest: none, docs\n\nCo-authored-by: Some One <12345+some-one@users.noreply.github.com>\n' 'body is missing'
refused "a subject without type(scope)" shape 'Add stuff\n\nbody\n\nTest: none, docs\n' 'type(scope): summary'
refused "a capital after the prefix" capital 'feat(std): Add stuff\n\nbody\n\nTest: none, docs\n' 'capital letter'
refused "a full stop on the subject" stop 'feat(std): add stuff.\n\nbody\n\nTest: none, docs\n' 'full stop'
refused "a subject over 72 characters" long "feat(std): $(printf 'x%.0s' $(seq 70))\n\nbody\n\nTest: none, docs\n" '81 characters'
refused "no blank line after the subject" noblank 'feat(std): add stuff\nbody\n\nTest: none, docs\n' 'second line'
refused "no body beyond the Test: line" nobody 'feat(std): add stuff\n\nTest: none, docs\n' 'body is missing'
refused "no Test: line" notest 'feat(std): add stuff\n\nbody\n' 'no Test: line'
refused "a fix commit without a Cause: line" nocause 'fix(std): add stuff\n\nbody\n\nTest: none, docs\n' 'Cause: line'
refused "an email address" email 'feat(std): add stuff\n\nmail someone@example.com\n\nTest: none, docs\n' 'someone@example.com'
refused "a path under /home" home 'feat(std): add stuff\n\nsee /home/me/x\n\nTest: none, docs\n' 'under /home'
refused "an AI trailer" trailer 'feat(std): add stuff\n\nbody\n\nTest: none, docs\n\nCo-Authored-By: Bot\n' 'AI trailer'
refused "a word from the consumer's list" word 'feat(std): add stuff\n\nbuilt on Buildhost today\n\nTest: none, docs\n' 'names buildhost'
refused "a body line over 72 characters" wide "feat(std): add stuff\n\n$(printf 'x%.0s' $(seq 73))\n\nTest: none, docs\n" '73 characters'
message widetest "feat(std): add stuff\n\nbody\n\nTest: $(printf 'x%.0s' $(seq 90))\n"
check "a long Test: line is not a body line" "0" "$?"
message wideurl "feat(std): add stuff\n\nsee https://example.org/$(printf 'x%.0s' $(seq 80))\n\nTest: none, docs\n"
check "a long line holding a URL passes" "0" "$?"
refused "the first person" first 'feat(std): add stuff\n\nI tried the other way before this\n\nTest: none, docs\n' 'first person'
message io 'feat(std): add stuff\n\nthe I/O path and section I stay as they were\n\nTest: none, docs\n'
check "a capital I that is not a person passes" "0" "$?"
refused "a sentence about who asked for the change" owner 'feat(std): add stuff\n\nThe owner asked for a wider tab\n\nTest: none, docs\n' 'narrates the work'
message useful 'feat(std): add stuff\n\nthe user manager and the file owner keep their modes\n\nTest: none, docs\n'
check "the user and a file owner in technical prose pass" "0" "$?"
refused "a link to a chat session" chat 'feat(std): add stuff\n\nbody\n\nTest: none, docs\n\nClaude-Session: https://claude.ai/code/session_x\n' 'trace of the tool'
refused "a review-by-agents note" agents 'feat(std): add stuff\n\nfrom a 5-agent blind review\n\nTest: none, docs\n' 'trace of the tool'
message claudemd 'docs(std): add CLAUDE.md\n\nthe agent desktop app reads CLAUDE.md\n\nTest: none, docs\n'
check "a file name and an agent that is a program pass" "0" "$?"
refused "a Test: line that says where it ran" place 'feat(std): add stuff\n\nbody\n\nTest: nix flake check on the M1\n' 'says where it ran'
message onpush 'feat(std): add stuff\n\nbody\n\nTest: the workflow on push, and tests/run.sh on aarch64-linux\n'
check "a Test: line saying on push or on a system passes" "0" "$?"
message bodym1 'feat(std): add stuff\n\nthe M1 page size is 16K, so the build sets it\n\nTest: none, docs\n'
check "a chip named in the body as a fact about the code passes" "0" "$?"
refused "a date standing alone" date 'feat(std): add stuff\n\nmeasured on 2026-11-12 with both radios capped\n\nTest: none, docs\n' 'holds a date'
refused "a date that ends a sentence" dateend 'feat(std): add stuff\n\nthe table was read on 2026-11-12.\n\nTest: none, docs\n' 'holds a date'
message dateglued 'feat(std): add stuff\n\nmoves to 2026.4.5-unstable-2026-11-15 and reads\nlog-2026-11-15.txt under the tag v2026-11-15\n\nTest: none, docs\n'
check "a date inside a version, a file name or a tag passes" "0" "$?"
scanner=$(command -v ripsecrets) || scanner="$(nix build --no-link --print-out-paths --inputs-from "$STD" 'nixpkgs#ripsecrets')/bin/ripsecrets"
secretly() {
  printf '%b' "$2" >"$d/$1"
  SECRET_SCANNER=$scanner bash "$CHECKER" buildhost "$d/$1" >"$d/$1.log" 2>&1
}
token="ghp""_$(printf 'aB3dE5%.0s' 1 2 3 4 5 6)"
secretly token "feat(std): add stuff\n\nthe runner reads $token here\n\nTest: none, docs\n"
check "a token in the message is refused" "1" "$?"
check "and the token itself is not printed" "0" "$(grep -c "$token" "$d/token.log")"
secretly hashes 'feat(std): add stuff\n\nmoves the lock to 9d4b71d and to\nsha256-ThkfL3D/FhCiZFc9+3BtxwuMmpuK+/bGtXCSo1+yVew=\n\nTest: none, docs\n'
check "a commit id and a source hash are not a token" "0" "$?"
mkdir -p "$d/words"
printf 'grandpiano\n' >"$d/words/list"
privately() {
  printf '%b' "$2" >"$d/$1"
  (
    cd "$d/words" && git init -q . 2>/dev/null
    git -C "$d/words" config std.privateWords "$3"
    if [ -n "${4:-}" ]; then
      cd "$d/words" && GITHUB_ACTIONS=$4 bash "$CHECKER" "$d/$1" >"$d/$1.log" 2>&1
    else
      cd "$d/words" && env -u GITHUB_ACTIONS bash "$CHECKER" "$d/$1" >"$d/$1.log" 2>&1
    fi
  )
}
privately listed 'feat(std): add stuff\n\nbuilt on Grandpiano today\n\nTest: none, docs\n' "$d/words/list"
check "a word from the private list is refused" "1" "$?"
check "and it is named, on this computer only" "1" "$(grep -c 'names grandpiano' "$d/listed.log")"
privately compound 'feat(std): add stuff\n\nthe grandpiano_smu module loads\n\nTest: none, docs\n' "$d/words/list"
check "the same word inside an identifier passes" "0" "$?"
privately missing "$good" "$d/words/absent"
check "a private list that is configured and missing refuses the commit" "1" "$?"
privately onci 'feat(std): add stuff\n\nbuilt on Grandpiano today\n\nTest: none, docs\n' "$d/words/list" true
check "in CI no private name is read, so the same message passes" "0" "$?"
printf 'grand-piano 88\n' >"$d/words/spaced"
privately joined 'feat(std): add stuff\n\nbuilt with the GrandPiano88 here\n\nTest: none, docs\n' "$d/words/spaced"
check "a listed word written without its separators is refused" "1" "$?"
privately commas 'feat(std): add stuff\n\nthe Grand Piano, 88 was what it ran with\n\nTest: none, docs\n' "$d/words/spaced"
check "a listed word written with other separators is refused" "1" "$?"
privately apart 'feat(std): add stuff\n\nthe grand plan keeps a piano of 88 keys\n\nTest: none, docs\n' "$d/words/spaced"
check "the parts of a listed word spread over a sentence pass" "0" "$?"
message hwaddress 'feat(std): add stuff\n\nthe frame came from aa:bb:cc:dd:ee:ff then\n\nTest: none, docs\n'
check "a network hardware address is refused" "1" "$?"
message clocktime 'feat(std): add stuff\n\nthe log line reads 12:30:45 and the ratio 16:9\n\nTest: none, docs\n'
check "a clock time and a ratio are not a hardware address" "0" "$?"
host=$(uname -n | tr '[:upper:]' '[:lower:]')
part=$(tr '.-' '\n' <<<"$host" | awk 'length($0) >= 5 && /[a-z]/' | grep -vxE 'local|localhost|localdomain|nixos|linux|ubuntu|debian|server|desktop|laptop|github' | head -1)
if [ -n "$part" ] && [ -z "${GITHUB_ACTIONS:-}" ]; then
  message hostname "feat(std): add stuff\n\nmeasured on $part today\n\nTest: none, docs\n"
  check "a part of this computer's own name is refused without any list" "1" "$?"
else
  ok "this computer's name has no part to refuse, or this is CI, where no private name exists"
fi
readme_repo() {
  mkdir -p "$d/$1"
  (cd "$d/$1" && git init -q . 2>/dev/null && printf '%b' "$2" >README.md && git add README.md)
  printf '%b' "$3" >"$d/$1.msg"
  (cd "$d/$1" && env -u GITHUB_ACTIONS bash "$CHECKER" "$d/$1.msg" >"$d/$1.log" 2>&1)
}
if [ -n "$part" ] && [ -z "${GITHUB_ACTIONS:-}" ]; then
  readme_repo subject "# tool\n\nA tuner for the $part line of chips.\n" "feat(std): add stuff\n\nmeasured on $part today\n\nTest: none, docs\n"
  check "a part of this computer's name that the repo's README uses passes there" "0" "$?"
  readme_repo inname "# tool\n\nBuilt on $host only.\n" "feat(std): add stuff\n\nmeasured on $part today\n\nTest: none, docs\n"
  check "a README that holds the part only inside the full name keeps it refused" "1" "$?"
  if [ "$host" != "$part" ]; then
    readme_repo fullname "# tool\n\nA tuner for the $part line of chips.\n" "feat(std): add stuff\n\nmeasured on $host today\n\nTest: none, docs\n"
    check "the full name is refused even where the README uses a part of it" "1" "$?"
  else
    ok "this computer's name has one part, so there is no full name to tell apart"
  fi
else
  ok "no part of a computer's name to weigh against a README here"
fi

echo "Test 28: check-commit-range refuses a bad message anywhere in the pushed range and names its commit"
RANGE="$STD/scripts/check-commit-range.sh"
d="$WORK/t28"
mkdir -p "$d"
g() { git -C "$d" -c user.name=t -c user.email=1+t@users.noreply.github.com "$@"; }
g init -q
g commit -q --allow-empty -F "$WORK/t27/good"
first=$(g rev-parse HEAD)
g commit -q --allow-empty -F "$WORK/t27/shape"
g commit -q --allow-empty -F "$WORK/t27/fix"
range() { (cd "$d" && bash "$RANGE" "$1" "$2" bash "$CHECKER" buildhost >"$d/log" 2>&1); }
range "$first" HEAD
check "a bad message in the range is refused" "1" "$?"
check "the bad commit is named" "1" "$(grep -c '^FAIL .* Add stuff' "$d/log")"
check "the good commit after the base is not" "1" "$(grep -c '^ok ' "$d/log")"
range "$first" "$first"
check "an empty range checks the head commit alone, and a good one passes" "0" "$?"
range 0000000000000000000000000000000000000000 HEAD~1
check "an unknown base checks the head commit alone, and a bad one fails" "1" "$?"
range "$first" nosuchcommit
check "a head that is no commit fails" "1" "$?"
bad=$(g rev-parse HEAD~1)
pushed() { (cd "$d" && PRE_COMMIT_REMOTE_NAME=$1 bash "$RANGE" "$2" "$3" bash "$CHECKER" buildhost >"$d/log" 2>&1); }
g update-ref refs/remotes/origin/main "$bad"
pushed origin "$first" HEAD
check "a bad commit the remote already holds on another branch is not judged again" "0 0 1" \
  "$? $(grep -c '^FAIL ' "$d/log") $(grep -c '^ok ' "$d/log")"
pushed elsewhere "$first" HEAD
check "a remote that does not hold it still refuses it" "1" "$?"
g update-ref refs/remotes/origin/main HEAD
pushed origin "$first" HEAD
check "a range the remote holds in full passes and says so" "0 1" "$? $(grep -c 'already on origin' "$d/log")"
g update-ref -d refs/remotes/origin/main
judged() { (cd "$d" && STD_JUDGED_REF=$1 bash "$RANGE" "$2" "$3" bash "$CHECKER" buildhost >"$d/log" 2>&1); }
g update-ref refs/heads/default "$bad"
judged refs/heads/default "$first" HEAD
check "CI on another branch does not judge again what the default branch holds" "0 0 1" \
  "$? $(grep -c '^FAIL ' "$d/log") $(grep -c '^ok ' "$d/log")"
judged refs/heads/nosuchbranch "$first" HEAD
check "a judged ref that does not exist leaves the whole range to judge" "1" "$?"
g update-ref -d refs/heads/default
git -C "$d" -c user.name=t -c user.email=someone@example.org commit -q --allow-empty -F "$WORK/t27/good"
range HEAD~1 HEAD
check "a commit whose author address is not a GitHub noreply address is refused" "1" "$?"
check "and the address itself is not printed" "0" "$(grep -c 'example.org' "$d/log")"

echo "Test 28b: CI checks the messages even when the consumer's locked standard has no app"
CIMSG="$STD/scripts/check-commit-messages-ci.sh"
mkdir -p "$d/bin"
cat >"$d/bin/nix" <<'SH'
#!/usr/bin/env bash
case "$*" in
*currentSystem*) echo x86_64-linux ;;
*"--json .#apps"*)
  [ "$APPS" = fail ] && exit 1
  echo "$APPS"
  ;;
run*) echo "app ran: $*" ;;
esac
SH
chmod +x "$d/bin/nix"
ci() { (cd "$d" && APPS=$1 PATH="$d/bin:$PATH" bash "$CIMSG" "$2" "$3" >"$d/ci.log" 2>&1); }
ci '["x86_64-linux"]' "$first" HEAD
check "the app runs where this system has it" "0 1" "$? $(grep -c '^app ran: run .#std-check-commit-messages' "$d/ci.log")"
ci '["aarch64-linux"]' "$first" HEAD
check "another system with the app checks, this one does not" "0 1" "$? $(grep -cF 'checked on ["aarch64-linux"]' "$d/ci.log")"
ci '[]' "$first" HEAD
check "no app anywhere runs the standard's checker, which refuses the bad commit" "1 1" "$? $(grep -c '^FAIL .* Add stuff' "$d/ci.log")"
ci '[]' "$first" "$first"
check "no app anywhere and a good head passes" "0" "$?"
ci fail "$first" HEAD
st=$?
check "a flake whose apps do not evaluate fails, never skips" "failed" "$(if [ "$st" -ne 0 ]; then echo failed; else echo passed; fi)"

echo "Test 28c: CI builds only the checks a push changed, and every check when the commit before it is not proven"
TODO="$STD/scripts/checks-to-build.sh"
d="$WORK/t28c"
mkdir -p "$d/bin" "$d/repo"
git -C "$d/repo" init -q
git -C "$d/repo" -c user.name=t -c user.email=1+t@users.noreply.github.com commit -q --allow-empty -m before
proven=$(git -C "$d/repo" rev-parse HEAD)
git -C "$d/repo" -c user.name=t -c user.email='41898282+github-actions[bot]@users.noreply.github.com' commit -q --allow-empty -m refresh
automated=$(git -C "$d/repo" rev-parse HEAD)
git -C "$d/repo" -c user.name=t -c user.email=1+t@users.noreply.github.com commit -q --allow-empty -m now
cat >"$d/bin/nix" <<'SH'
#!/usr/bin/env bash
case "$*" in
*"rev="*)
  [ "$BEFORE" = fail ] && exit 1
  echo "$BEFORE"
  ;;
*)
  [ "$NOW" = fail ] && exit 1
  echo "$NOW"
  ;;
esac
SH
cat >"$d/bin/gh" <<'SH'
#!/usr/bin/env bash
[ "$GREEN_RUNS" = fail ] && exit 1
echo "$GREEN_RUNS"
SH
chmod +x "$d/bin/nix" "$d/bin/gh"
same='{"package":"/nix/store/a.drv","lint":"/nix/store/b.drv"}'
moved='{"package":"/nix/store/a.drv","lint":"/nix/store/b2.drv","added":"/nix/store/n.drv"}'
todo() { # todo <event> <base> <green runs> <before> <now>
  (cd "$d/repo" && GITHUB_EVENT_NAME=$1 GITHUB_REPOSITORY=owner/repo GREEN_RUNS=$3 BEFORE=$4 NOW=$5 PATH="$d/bin:$PATH" \
    bash "$TODO" "$2" x86_64-linux 2>"$d/why" | tr '\n' ' ' | sed 's/ $//')
}
check "a push that changed one check and added one builds those two" "added lint" "$(todo push "$proven" 1 "$same" "$moved")"
check "a push that changed no check builds nothing" "" "$(todo push "$proven" 1 "$same" "$same")"
check "a run that is not a push builds every check" "ALL" "$(todo pull_request "$proven" 1 "$same" "$moved")"
check "a commit before the push that has no green run builds every check" "ALL" "$(todo push "$proven" 0 "$same" "$moved")"
check "and the reason is said" "1" "$(grep -c 'no green CI run' "$d/why")"
check "a forge that does not answer builds every check" "ALL" "$(todo push "$proven" fail "$same" "$moved")"
check "a commit before the push that is not known here builds every check" "ALL" "$(todo push 0000000000000000000000000000000000000000 1 "$same" "$moved")"
check "a commit before the push that does not evaluate builds every check" "ALL" "$(todo push "$proven" 1 fail "$moved")"
check "a commit the automation published after its own build is proven without a run" "added lint" "$(todo push "$automated" 0 "$same" "$moved")"
(cd "$d/repo" && GITHUB_EVENT_NAME=push GITHUB_REPOSITORY=owner/repo GREEN_RUNS=1 BEFORE=$same NOW=fail PATH="$d/bin:$PATH" \
  bash "$TODO" "$proven" x86_64-linux >"$d/out" 2>/dev/null)
check "a head that does not evaluate fails, and reports no check as unchanged" "1 0" "$? $(wc -c <"$d/out" | tr -d ' ')"
check "the workflow reads that failure, never an empty list from a pipe" "0" "$(grep -c '< <(bash .*checks-to-build[.]sh' "$STD/.github/workflows/package-ci.yml")"

stub_budget() {
  cat >"$1/sudo" <<'SH'
#!/usr/bin/env bash
case $1 in
-n | mkdir | systemctl) exit 0 ;;
tee) exec cat >/dev/null ;;
esac
arguments=()
for argument in "$@"; do
  [ "$argument" != /proc/self/oom_score_adj ] || argument=/dev/null
  arguments+=("$argument")
done
exec "${arguments[@]}"
SH
  cat >"$1/systemd-run" <<'SH'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
  case $1 in
  -p) shift 2 ;;
  -*) shift ;;
  *) break ;;
  esac
done
exec "$@"
SH
  printf '#!/usr/bin/env bash\n' >"$1/systemctl"
  chmod +x "$1/sudo" "$1/systemd-run" "$1/systemctl"
}

echo "Test 28d: a check the source-build count leaves out is named in a warning, and the build step still builds it or fails"
d="$WORK/t28d"
mkdir -p "$d/bin"
stub_budget "$d/bin"
ci_step() {
  awk -v want="      - name: $1" '
    $0 == want { inside = 1; next }
    inside && /^      - / { exit }
    inside && /^        run: \|$/ { body = 1; next }
    body { sub(/^          /, ""); print }
  ' "$STD/.github/workflows/package-ci.yml" >"$d/step.sh"
}
cat >"$d/bin/nix" <<'SH'
#!/usr/bin/env bash
case "$*" in
*currentSystem*) echo x86_64-linux ;;
*nix-eval-jobs*) cat "$JOBS" ;;
*--dry-run*) cat "$DRY" ;;
*nix-fast-build*)
  printf '%s\n' "$*" >"$BUILDER_ARGS"
  echo "ERROR:nix_fast_build:EVAL: 1 successes, 1 failures"
  exit 1
  ;;
esac
SH
chmod +x "$d/bin/nix"
cat >"$d/jobs" <<'JSON'
{"attr":"light","attrPath":["light"],"drvPath":"/nix/store/aaaa-light.drv"}
{"attr":"heavy","attrPath":["heavy"],"error":"evaluation exceeded the memory budget of 4096 MiB (workers * max-memory-size) even when run alone"}
{"attr":"broken","attrPath":["broken"],"error":"error:\n       ... while evaluating the attribute 'drvPath'\n\n       error: attribute 'missing' missing"}
JSON
printf 'these 2 derivations will be built:\n  /nix/store/aaaa-light.drv\n  /nix/store/bbbb-dep.drv\n' >"$d/dry"
counted() { (cd "$d" && JOBS="$d/jobs" DRY=$1 PATH="$d/bin:$PATH" bash -e "$d/step.sh" >"$d/log" 2>&1); }
ci_step "Flag a build-the-world bump"
counted "$d/dry"
check "each check that did not evaluate is named in a warning on one line with its reason, and the count goes on" "0 2" \
  "$? $(grep -c -e '^::warning::check heavy .*even when run alone' -e "^::warning::check broken .*error: attribute 'missing' missing" "$d/log")"
check "the count names the checks it leaves out" "1" "$(grep -c '^will build from source this run: 2, without heavy broken,' "$d/log")"
printf 'this derivation will be built:\n  /nix/store/aaaa-light.drv\n' >"$d/dry1"
counted "$d/dry1"
check "one derivation to build is counted as one" "1" "$(grep -c '^will build from source this run: 1,' "$d/log")"
ci_step "Build the checks this push changed, or every check when the commit before it is not proven"
(cd "$d" && BUILDER_ARGS="$d/builder" GITHUB_EVENT_NAME=pull_request RUNNER_TEMP=$d STD=$STD PATH="$d/bin:$PATH" bash -e "$d/step.sh" >"$d/log" 2>&1)
check "the build step hands the whole check set to the builder, and the builder's failure fails it" "1 1" \
  "$? $(grep -c -- '--flake .#checks.x86_64-linux$' "$d/builder")"

echo "Test 26: release.sh builds only what the candidate changed, on the systems this host builds"
d="$WORK/t26"
mkdir -p "$d/bin"
(
  # shellcheck source=/dev/null
  source "$STD/scripts/release.sh"
  printf '{"x86_64-linux":{"a":{"drv":"/nix/store/a.drv","standard":true},"b":{"drv":"/nix/store/b.drv","standard":true}},"aarch64-linux":{"c":{"drv":"/nix/store/c.drv","standard":false}}}\n' >"$d/base.json"
  printf '{"x86_64-linux":{"a":{"drv":"/nix/store/a.drv","standard":true},"b":{"drv":"/nix/store/b2.drv","standard":true},"n":{"drv":"/nix/store/n.drv","standard":false}},"aarch64-linux":{"c":{"drv":"/nix/store/c.drv","standard":false}}}\n' >"$d/cand.json"
  check "a changed and a new check are the changed ones" "/nix/store/b2.drv /nix/store/n.drv" "$(changed_drvs "$d/base.json" "$d/cand.json" x86_64-linux | sort | tr '\n' ' ' | sed 's/ $//')"
  check "an unchanged system has nothing to build" "" "$(changed_drvs "$d/base.json" "$d/cand.json" aarch64-linux)"
  echo '{}' >"$d/empty.json"
  check "a HEAD that did not evaluate makes every candidate check changed" "3" "$(changed_drvs "$d/empty.json" "$d/cand.json" x86_64-linux | wc -l)"

  cat >"$d/bin/nix" <<'SH'
#!/usr/bin/env bash
case "$3" in
system) echo aarch64-linux ;;
extra-platforms) echo "" ;;
builders) echo "@$MACHINES" ;;
esac
SH
  chmod +x "$d/bin/nix"
  printf 'ssh-ng://a x86_64-linux,i686-linux /k 20 15 big-parallel - -\n# ssh-ng://b riscv64-linux /k 1 1 - - -\n' >"$d/machines"
  check "the host system and every builder's systems are buildable" "aarch64-linux i686-linux x86_64-linux" \
    "$(PATH="$d/bin:$PATH" MACHINES="$d/machines" build_systems | sort -u | tr '\n' ' ' | sed 's/ $//')"

  STD="$d/std"
  git init -q "$STD"
  git -C "$STD" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
  git -C "$STD" tag v2.42.0
  git -C "$STD" tag v2.9.0
  if newer_than_every_tag v3.0.0; then r=newer; else r=refused; fi
  check "a version past the newest tag is accepted" "newer" "$r"
  if newer_than_every_tag v2.42.0; then r=newer; else r=refused; fi
  check "the newest tag itself is refused" "refused" "$r"
  if newer_than_every_tag v2.10.0; then r=newer; else r=refused; fi
  check "a version older than the newest tag is refused, compared as versions" "refused" "$r"

  git init -q --bare "$d/remote.git"
  git -C "$STD" remote add origin "$d/remote.git"
  git -C "$STD" config user.name t
  git -C "$STD" config user.email t@t
  cat >"$d/remote.git/hooks/update" <<'SH'
#!/bin/sh
[ "$1" = refs/heads/release ] && exit 1
exit 0
SH
  chmod +x "$d/remote.git/hooks/update"
  echo notes >"$d/tagmsg"
  sha=$(git -C "$STD" rev-parse HEAD)
  if (publish "$STD" v3.0.0 "$d/tagmsg" "$sha") >"$d/publish.log" 2>&1; then rc=0; else rc=1; fi
  check "a refused branch move leaves no tag on the remote and none here" "1 0 0" \
    "$rc $(git -C "$d/remote.git" tag -l v3.0.0 | wc -l) $(git -C "$STD" tag -l v3.0.0 | wc -l)"
  rm "$d/remote.git/hooks/update"
  if (publish "$STD" v3.0.0 "$d/tagmsg" "$sha") >"$d/publish.log" 2>&1; then rc=0; else rc=1; fi
  check "the tag and the release branch arrive together" "0 1 $sha" \
    "$rc $(git -C "$d/remote.git" tag -l v3.0.0 | wc -l) $(git -C "$d/remote.git" rev-parse --verify -q refs/heads/release)"

  g() { git -C "$STD" -c user.name=t -c user.email=t@t "$@"; }
  mkdir -p "$STD/callers"
  printf '{"x/ci.yml":"callers/ci.yml","x/old.sh":null}\n' >"$STD/synced-files.json"
  printf 'one\n' >"$STD/callers/ci.yml"
  printf 'result\n' >"$STD/.gitignore"
  printf 'a\n' >"$STD/update.sh"
  g add -A && g commit -qm base && base=$(g rev-parse HEAD)
  printf 'b\n' >"$STD/update.sh"
  g commit -qam script && script=$(g rev-parse HEAD)
  printf 'result\n.devshell\n' >"$STD/.gitignore"
  g commit -qam ignore && ignore=$(g rev-parse HEAD)
  printf 'two\n' >"$STD/callers/ci.yml"
  g commit -qam caller && caller=$(g rev-parse HEAD)
  if consumers_need_roll "$base" "$script"; then r=roll; else r=none; fi
  check "a script change needs no roll" "none" "$r"
  if consumers_need_roll "$script" "$ignore"; then r=roll; else r=none; fi
  check "a new baseline .gitignore line needs a roll" "roll" "$r"
  if consumers_need_roll "$ignore" "$caller"; then r=roll; else r=none; fi
  check "a changed caller needs a roll" "roll" "$r"
  mkdir -p "$STD/heads"
  printf 'head\n' >"$STD/heads/AGENTS.md"
  g add -A && g commit -qm head && head=$(g rev-parse HEAD)
  if consumers_need_roll "$caller" "$head"; then r=roll; else r=none; fi
  check "a changed rule file head needs a roll" "roll" "$r"
  mkdir -p "$STD/.github/workflows" "$STD/scripts"
  printf 'run: bash build-checks.sh\n' >"$STD/.github/workflows/package-update.yml"
  printf 'bash retry-transient.sh\nbash check-fix-unit.sh\n' >"$STD/build-checks.sh"
  printf 'one\n' >"$STD/retry-transient.sh"
  printf 'one\n' >"$STD/scripts/check-fix-unit.sh"
  printf 'one\n' >"$STD/sync.sh"
  g add -A && g commit -qm workflow && workflow=$(g rev-parse HEAD)
  printf 'two\n' >"$STD/retry-transient.sh"
  g commit -qam retry && retry=$(g rev-parse HEAD)
  printf 'two\n' >"$STD/scripts/check-fix-unit.sh"
  g commit -qam unit && unit=$(g rev-parse HEAD)
  printf 'two\n' >"$STD/sync.sh"
  g commit -qam sync && synced=$(g rev-parse HEAD)
  if update_run_changed "$workflow" "$retry"; then r=changed; else r=same; fi
  check "a script that a script of the Update workflow runs is part of what the Update workflow runs" "changed" "$r"
  if update_run_changed "$retry" "$unit"; then r=changed; else r=same; fi
  check "so is one under scripts/" "changed" "$r"
  if update_run_changed "$unit" "$synced"; then r=changed; else r=same; fi
  check "a script the Update workflow never reaches is not" "same" "$r"
  tree=$(git -C "${UPDATE%/update.sh}" stash create)
  check "the real Update workflow reaches the updater, its heal and the fix-unit check through them" "3" \
    "$(STD="${UPDATE%/update.sh}" update_runs "${tree:-HEAD}" | grep -cxE 'update\.sh|heal-overlays\.sh|scripts/check-fix-unit\.sh')"
  printf '%s %s\n' "$pass" "$fail" >"$d/counts"
)
read -r pass fail <"$d/counts"

echo "Test 29: retry-transient retries only a transient failure, from the checked-out tree, within its budget"
d="$WORK/t29"
mkdir -p "$d/tree"
git -C "$d/tree" init -q
printf 'pin=old\n' >"$d/tree/version.txt"
git -C "$d/tree" add version.txt
git -C "$d/tree" -c user.name=t -c user.email=t@localhost commit -qm base
cat >"$d/updater.sh" <<'UPD'
echo "attempt" >>"$COUNT"
echo "seen=$(cat version.txt)" >>"$GITHUB_OUTPUT"
if grep -q 'pin=new' version.txt; then
  echo "Already up to date"
  exit 0
fi
printf 'pin=new\n' >version.txt
touch stray-file
echo "curl: (6) Could not resolve host: upstream.example"
exit 1
UPD
retry() {
  : >"$d/count"
  : >"$d/out"
  (cd "$d/tree" && git checkout -q -- . && git clean -qfd &&
    COUNT="$d/count" GITHUB_OUTPUT="$d/out" RETRY_BACKOFFS="${BACKOFFS:-0 0}" \
      bash "$RETRY" "$d/log" "$@" -- bash "$d/updater.sh" >/dev/null 2>&1)
  RC=$?
}
retry 600 --reset-tree
check "a retry from the checked-out tree still sees the failure" "1" "$RC"
check "it retried each backoff" "3" "$(wc -l <"$d/count" | tr -d ' ')"
check "the outputs of a failed attempt do not survive the retry" "1" "$(wc -l <"$d/out" | tr -d ' ')"
check "the log holds the final attempt" "1" "$(grep -c 'Could not resolve host' "$d/log")"
retry 600
check "without the reset the failed attempt's rewrite reads as up to date" "0" "$RC"
BACKOFFS=30 retry 10 --reset-tree
check "no retry starts past the budget" "1" "$(wc -l <"$d/count" | tr -d ' ')"
sed -i 's|echo "curl: (6) Could not resolve host: upstream.example"|echo "error: builder failed with exit code 2"|' "$d/updater.sh"
retry 600 --reset-tree
check "a real failure is not retried" "1" "$(wc -l <"$d/count" | tr -d ' ')"
check "and keeps its exit code" "1" "$RC"
cat >"$d/updater.sh" <<UPD
echo "attempt" >>"\$COUNT"
cat "$WORK/t11k/rate-limited.log"
exit 1
UPD
with_escapes >"$WORK/t11k/rate-limited.log" <<'LOG'
^[[2mpackage-scx-git-full>^[[0m ^[[31;1merror:^[[0m Cannot build '^[[35;1m/nix/store/qw1m8jnzy32gkqxk23zsb8n93bcwk4k9-libbpf-linux-types-u128.patch.drv^[[0m'.^[[0m
^[[2mpackage-scx-git-full>^[[0m        Reason: ^[[31;1mbuilder failed with exit code 1^[[0m.^[[0m
^[[2mpackage-scx-git-full>^[[0m        > curl: (22) The requested URL returned error: 429
^[[2mpackage-scx-git-full>^[[0m        > error: cannot download libbpf-linux-types-u128.patch from any mirror
ERROR:nix_fast_build:Failed attributes: .#checks.aarch64-linux.package-scx-git-full
LOG
retry 600
check "a GitHub 429 under the prefix nix-fast-build writes is retried" "3" "$(wc -l <"$d/count" | tr -d ' ')"

echo "Test 30: the run judged is the newest own run that did work, and a stopped schedule is named"
pick() {
  jq -r --argjson now 1793800000 --argjson scheduled "$1" -f "$LATEST_RUN" <<<"$2"
}
recent=2026-11-04T10:00:00Z
old=2026-10-30T10:00:00Z
check "a cadence-skipped day does not hide the run that did work" "completed/success" \
  "$(pick true "[{\"event\":\"schedule\",\"status\":\"completed\",\"conclusion\":\"skipped\",\"createdAt\":\"$recent\"},{\"event\":\"schedule\",\"status\":\"completed\",\"conclusion\":\"success\",\"createdAt\":\"$old\"}]")"
check "a fork pull request on main is not the repo's own run" "completed/failure" \
  "$(pick false "[{\"event\":\"pull_request\",\"status\":\"completed\",\"conclusion\":\"success\",\"createdAt\":\"$recent\"},{\"event\":\"push\",\"status\":\"completed\",\"conclusion\":\"failure\",\"createdAt\":\"$old\"}]")"
check "a workflow that only skipped is named with its count" "cadence-only/2" \
  "$(pick true "[{\"event\":\"schedule\",\"status\":\"completed\",\"conclusion\":\"skipped\",\"createdAt\":\"$recent\"},{\"event\":\"schedule\",\"status\":\"completed\",\"conclusion\":\"skipped\",\"createdAt\":\"$recent\"}]")"
check "a schedule with no run for days reads stopped, not green" "stopped/5" \
  "$(pick true "[{\"event\":\"schedule\",\"status\":\"completed\",\"conclusion\":\"success\",\"createdAt\":\"$old\"}]")"
check "a push-only workflow is never read as a stopped schedule" "completed/success" \
  "$(pick false "[{\"event\":\"push\",\"status\":\"completed\",\"conclusion\":\"success\",\"createdAt\":\"$old\"}]")"
check "no run at all is none" "none" "$(pick true '[]')"

# ---- Test 31: a hash field is rewritten once --------------------------------
# A repo with one channel per major keeps the pinned releases under the same
# field names as the rolling one (umu-proton-nix: hashX64 at the top and in
# each pin). set_hash used to rewrite every line that named the field, so the
# first update would have dummied and then overwritten every pin's hash with
# the rolling release's.
echo "Test 31: a hash field is rewritten once, the pinned release below keeps its own"
d="$WORK/t31"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "umu",
  "upstream": { "type": "github-release", "owner": "o", "repo": "r", "tagFilter": "^GE-Proton" },
  "packageFile": "sources.nix", "hashes": [ "hashX64" ] }
JSON
cat >"$d/sources.nix" <<'NIX'
{
  version = "GE-Proton11-1";
  hashX64 = "sha256-OLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDA=";
  pins = {
    "GE-Proton10-34" = {
      hashX64 = "sha256-PINPINPINPINPINPINPINPINPINPINPINPINPINPINA=";
    };
  };
}
NIX
NEWHASH="sha256-NEWNEWNEWNEWNEWNEWNEWNEWNEWNEWNEWNEWNEWNEWA="
cat >"$WORK/mismatch31.txt" <<EOF
error: hash mismatch in fixed-output derivation '/nix/store/zzz-source.drv':
         specified: sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
            got:    $NEWHASH
EOF
STUB_CURL_FILE="$FIXTURES/ge-releases.json" STUB_NIX_MISMATCH="$WORK/mismatch31.txt" run_update "$d"
check "update exits 0" "0" "$RC"
check "version bumped" "GE-Proton11-2" "$(get "$d" new_version)"
check "the rolling hash took the new value" "1" "$(grep -c "^  hashX64 = \"$NEWHASH\";" "$d/sources.nix")"
check "the pinned hash kept its own" "1" "$(grep -c 'sha256-PINPIN' "$d/sources.nix")"
check "no dummy hash was left behind" "0" "$(grep -c 'sha256-AAAA' "$d/sources.nix")"

# ---- Test 32: majorPattern pins the outgoing major ---------------------------
# A repo with one channel per major builds v10 from pins and latest from the
# rolling block. The day upstream opens major 11, latest moves on; without a
# pin for the last 10 the v10 channel vanishes and every consumer naming it
# breaks. With majorPattern the updater freezes the outgoing release first.
echo "Test 32: majorPattern pins the outgoing major before latest moves on"
d="$WORK/t32"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "ge",
  "upstream": { "type": "github-release", "owner": "o", "repo": "r", "tagFilter": "^GE-Proton" },
  "packageFile": "package.nix", "versionFile": "sources.nix",
  "majorPattern": "GE-Proton([0-9]+)-.*",
  "variantAssets": { "sourceFile": "sources.nix", "assetPrefix": "",
                     "assetSuffix": ".tar.gz", "defaultVariant": "x86_64" },
  "hashes": [] }
JSON
cat >"$d/sources.nix" <<'NIX'
{
  # std:rolling-begin
  version = "GE-Proton10-34";
  # std:variants-begin
  variants = {
    x86_64 = "sha256-OLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDA=";
  };
  # std:variants-end
  # std:rolling-end
  pins = {
    # std:pins-begin
    "GE-Proton9-27" = {
      variants = {
        x86_64 = "sha256-PINPINPINPINPINPINPINPINPINPINPINPINPINPINA=";
      };
    };
    # std:pins-end
  };
}
NIX
: >"$d/package.nix"
: >"$d/.nixflag"
STUB_CURL_FILE="$FIXTURES/ge-releases.json" run_update "$d"
check "rollover exits 0" "0" "$RC"
check "latest moved to the new major" "GE-Proton11-2" "$(get "$d" new_version)"
check "the outgoing release is reported pinned" "GE-Proton10-34" "$(get "$d" pinned)"
check "the new pin sits first in the pins block" "1" "$(grep -A1 'std:pins-begin' "$d/sources.nix" | grep -c '^    "GE-Proton10-34" = {$')"
check "the new pin carries the outgoing hash at pin depth" "1" "$(grep -c '^        x86_64 = "sha256-OLDOLD' "$d/sources.nix")"
check "the rolling variants no longer hold the outgoing hash" "0" "$(grep -c '^    x86_64 = "sha256-OLDOLD' "$d/sources.nix")"
check "the older pin is untouched" "1" "$(grep -c 'sha256-PINPIN' "$d/sources.nix")"
check "no marker was copied into the pin" "1" "$(grep -c 'std:variants-begin' "$d/sources.nix")"
check "the rolling version line is the only version line" "1" "$(grep -c '^  version = ' "$d/sources.nix")"

rolling_fixture() { # rolling_fixture <version> <with-markers: 1|0>
  local v=$1 begin="  # std:rolling-begin" end="  # std:rolling-end" pb="    # std:pins-begin" pe="    # std:pins-end"
  if [ "$2" != 1 ]; then
    begin=''
    end=''
    pb=''
    pe=''
  fi
  cat <<NIX | sed '/^$/d'
{
$begin
  version = "$v";
  # std:variants-begin
  variants = {
    x86_64 = "sha256-OLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDA=";
  };
  # std:variants-end
$end
  pins = {
$pb
    "GE-Proton9-27" = {
      variants = {
        x86_64 = "sha256-PINPINPINPINPINPINPINPINPINPINPINPINPINPINA=";
      };
    };
$pe
  };
}
NIX
}

echo "Test 32b: a release inside the same major pins nothing"
d="$WORK/t32b"
mkdir -p "$d/.github"
cp "$WORK/t32/.github/update.json" "$d/.github/update.json"
rolling_fixture GE-Proton11-1 1 >"$d/sources.nix"
: >"$d/package.nix"
: >"$d/.nixflag"
STUB_CURL_FILE="$FIXTURES/ge-releases.json" run_update "$d"
check "same-major update exits 0" "0" "$RC"
check "the update was applied" "true" "$(get "$d" updated)"
check "version bumped within the major" "GE-Proton11-2" "$(get "$d" new_version)"
check "nothing reported pinned" "" "$(get "$d" pinned)"
check "the pins block still holds the one pin" "1" "$(grep -c '^    "GE-Proton[0-9-]*" = {$' "$d/sources.nix")"

echo "Test 32c: majorPattern without the markers fails closed"
d="$WORK/t32c"
mkdir -p "$d/.github"
cp "$WORK/t32/.github/update.json" "$d/.github/update.json"
rolling_fixture GE-Proton10-34 0 >"$d/sources.nix"
: >"$d/package.nix"
STUB_CURL_FILE="$FIXTURES/ge-releases.json" run_update "$d"
check "missing markers exit 1" "1" "$RC"
check "error_type config-error" "config-error" "$(get "$d" error_type)"
check "sources.nix was not rewritten" "GE-Proton10-34" "$(sed -nE 's/^  version = "(.*)";$/\1/p' "$d/sources.nix")"

echo "Test 32d: majorPattern keeps a repo on the updater's own path, where nix-update would move it to the new major and pin nothing"
d="$WORK/t32d"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "umu",
  "upstream": { "type": "github-release", "owner": "o", "repo": "r" },
  "packageFile": "sources.nix", "majorPattern": "GE-Proton([0-9]+)-.*",
  "hashes": [ "hashX64" ] }
JSON
cat >"$d/sources.nix" <<'NIX'
{
  # std:rolling-begin
  version = "GE-Proton10-34";
  hashX64 = "sha256-OLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDA=";
  # std:rolling-end
  pins = {
    # std:pins-begin
    # std:pins-end
  };
}
NIX
cat >"$BIN/fake-nix-update-major" <<'SH'
#!/usr/bin/env bash
: >.nix-update-ran
sed -i 's/version = "GE-Proton10-34"/version = "GE-Proton11-2"/' sources.nix
SH
chmod +x "$BIN/fake-nix-update-major"
STUB_CURL_FILE="$FIXTURES/ge-releases.json" STUB_NIX_MISMATCH="$WORK/mismatch31.txt" NIX_UPDATE="fake-nix-update-major" run_update "$d"
check "the update exits 0" "0" "$RC"
check "nix-update is not handed the repo" "absent" "$([ -e "$d/.nix-update-ran" ] && echo present || echo absent)"
check "latest moved to the new major" "GE-Proton11-2" "$(get "$d" new_version)"
check "the outgoing release is reported pinned" "GE-Proton10-34" "$(get "$d" pinned)"
check "the pin carries the outgoing hash" "1" "$(grep -c '^      hashX64 = "sha256-OLDOLD' "$d/sources.nix")"
check "the rolling hash took the new value" "1" "$(grep -c "^  hashX64 = \"$NEWHASH\";" "$d/sources.nix")"

echo "Test 33: fleet-roll reinstalls a missing pre-commit hook whose config link is already current"
d="$WORK/t33"
mkdir -p "$d/bin" "$d/repo/.git/hooks"
printf 'hooks: []\n' >"$d/config.yaml"
ln -s "$d/config.yaml" "$d/repo/.pre-commit-config.yaml"
cat >"$d/bin/nix" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = develop ] || exit 0
if [ "$(readlink .pre-commit-config.yaml 2>/dev/null)" != "$STUB_CONFIG" ]; then
  [ -L .pre-commit-config.yaml ] && unlink .pre-commit-config.yaml
  ln -s "$STUB_CONFIG" .pre-commit-config.yaml
  printf '#!/usr/bin/env bash\nexec /nix/store/00000000000000000000000000000000-pre-commit/bin/pre-commit "$@"\n' >.git/hooks/pre-commit
  chmod +x .git/hooks/pre-commit
fi
SH
chmod +x "$d/bin/nix"
(
  eval "$(sed -n '/^hook_live() {$/,/^}$/p; /^refresh_hook() {$/,/^}$/p' "$ROLL")"
  export steplog="$d/steps.log" RELEASE_TREE="$d/std"
  PATH="$d/bin:$PATH" STUB_CONFIG="$d/config.yaml" refresh_hook "$d/repo" >"$d/refresh.out"
  check "the hook is installed although the config link already pointed at the current config, where git-hooks.nix installs nothing" "present" "$([ -x "$d/repo/.git/hooks/pre-commit" ] && echo present || echo absent)"
  check "the config link points at the current config again" "$d/config.yaml" "$(readlink "$d/repo/.pre-commit-config.yaml")"
  printf '%s %s\n' "$pass" "$fail" >"$d/counts"
)
read -r pass fail <"$d/counts"

echo "Test 34: the every-system evaluation refuses a read of a derivation output at evaluation time, even when the store holds the file"
d="$WORK/t34"
mkdir -p "$d/ifd-at-eval" "$d/ifd-free"
sys=$(nix eval --impure --raw --expr 'builtins.currentSystem')
sed "s/@system@/$sys/" "$FIXTURES/ifd-at-eval/flake.nix" >"$d/ifd-at-eval/flake.nix"
sed "s/@system@/$sys/" "$FIXTURES/ifd-free/flake.nix" >"$d/ifd-free/flake.nix"
for fixture in "$d/ifd-at-eval" "$d/ifd-free"; do git -C "$fixture" init -q && git -C "$fixture" add flake.nix; done
nix build --no-link --option allow-import-from-derivation true "path:$d/ifd-at-eval#checks.$sys.reads-at-eval" >"$d/build.log" 2>&1
check "the fixture builds, so the file it reads at evaluation is valid in the store" "0" "$?"
(cd "$d/ifd-at-eval" && bash "$EVAL") >"$d/ifd.log" 2>&1
check "a check reading a derivation output at evaluation fails although the store holds the file" "1" "$?"
check "and the failure names import from derivation" "yes" "$(grep -q 'import from derivation' "$d/ifd.log" && echo yes || echo no)"
(cd "$d/ifd-free" && bash "$EVAL") >"$d/free.log" 2>&1
check "a check reading the same file in its build step passes" "0" "$?"

echo "Test 35: check-baselines-shrink lets a baseline shrink and a floor rise, and refuses the opposite"
d="$WORK/t35"
b="$d/.std/baseline"
mkdir -p "$b"
g() { git -C "$d" -c user.name=t -c user.email=t@t "$@"; }
step() {
  g add .std
  g commit -q -m "$1"
}
shrink() { (cd "$d" && bash "$SHRINK" "$1" "$2" >"$d/log" 2>&1); }
g init -q
printf 'one\ntwo\n' >"$b/vulture.py"
printf '77\n' >"$b/coverage-python.floor"
printf '{\n"a": 1,\n"b": 2\n}\n' >"$b/basedpyright.json"
step start
shrink "" HEAD
check "a first commit has nothing before it and passes" "0" "$?"
printf 'one\n' >"$b/vulture.py"
printf '80\n' >"$b/coverage-python.floor"
printf '{\n"a": 1\n}\n' >"$b/basedpyright.json"
printf 'nullPointer:main.cpp\n' >"$b/cppcheck.txt"
step better
shrink HEAD~1 HEAD
check "a shorter baseline, a higher floor and a new baseline file pass" "0" "$?"
check "the new baseline file is named as new" "1" "$(grep -c '^new  .std/baseline/cppcheck.txt' "$d/log")"
printf 'one\nthree\n' >"$b/vulture.py"
step grown
shrink HEAD~1 HEAD
check "a baseline that gained a line is refused" "1" "$?"
check "and the file is named" "1" "$(grep -c '^FAIL .std/baseline/vulture.py gained 1 line' "$d/log")"
shrink 0000000000000000000000000000000000000000 HEAD
check "an unknown base compares the head with its first parent, and the growth is still refused" "1" "$?"
printf 'four\nthree\n' >"$b/vulture.py"
step swapped
shrink HEAD~1 HEAD
check "a line swapped for another, the count unchanged, is refused" "1" "$?"
printf '79\n' >"$b/coverage-python.floor"
step dropped
shrink HEAD~1 HEAD
check "a floor that dropped is refused" "1" "$?"
check "and the drop is named" "1" "$(grep -c 'drops the floor from 80 to 79' "$d/log")"
printf 'about eighty\n' >"$b/coverage-python.floor"
step garbled
shrink HEAD~1 HEAD
check "a floor that is not a whole number is refused" "1" "$?"
printf '{\n"a": 1,\n"c": 3\n}\n' >"$b/basedpyright.json"
step longer
shrink HEAD~1 HEAD
check "a JSON baseline with more lines is refused" "1" "$?"
shrink HEAD~1 nosuchcommit
check "a head that is no commit fails" "1" "$?"

echo "Test 36: check-assistant-files refuses a rules file over 200 lines, a path under /home and a personal email address"
d="$WORK/t36"
mkdir -p "$d"
seq 200 >"$d/CLAUDE.md"
seq 201 >"$d/AGENTS.md"
bash "$ASSIST" "$d/CLAUDE.md" >"$d/log" 2>&1
check "a file of 200 lines passes" "0" "$?"
bash "$ASSIST" "$d/CLAUDE.md" "$d/AGENTS.md" >"$d/log" 2>&1
check "a file of 201 lines is refused" "1" "$?"
check "and it is named with its length" "1" "$(grep -c 'AGENTS.md is 201 lines' "$d/log")"
printf 'Build in /home/someone/work.\n' >"$d/AGENTS.md"
bash "$ASSIST" "$d/AGENTS.md" >"$d/log" 2>&1
check "a path under /home is refused" "1" "$?"
printf 'Ask a.person@example.org.\n' >"$d/AGENTS.md"
bash "$ASSIST" "$d/AGENTS.md" >"$d/log" 2>&1
check "a personal email address is refused" "1" "$?"
check "and it is named" "1" "$(grep -c 'a.person@example.org' "$d/log")"
printf 'Credit 1+someone@users.noreply.github.com.\n' >"$d/AGENTS.md"
bash "$ASSIST" "$d/AGENTS.md" >"$d/log" 2>&1
check "a GitHub noreply address passes" "0" "$?"
bash "$ASSIST" "$HEADS/AGENTS.md" "$HEADS/CONTRIBUTING.md" >"$d/log" 2>&1
check "the standard's own heads pass" "0" "$?"

echo "Test 36b: check-no-errands refuses a line about who asks or waits, and reads no code"
ERRANDS="$HEADS/../scripts/check-no-errands.sh"
printf '# Notes\n\nOpen: does the vendor ship the 16K build?\n' >"$d/open.md"
bash "$ERRANDS" "$d/open.md" >"$d/log" 2>&1
check "an open point written as its question passes" "0" "$?"
printf '# Notes\n\nSam will ask the vendor about the 16K build.\n' >"$d/errand.md"
bash "$ERRANDS" "$d/errand.md" >"$d/log" 2>&1
check "a line about someone asking someone is refused" "1" "$?"
check "and it is named with its file and line" "1" "$(grep -c 'errand.md:3: ' "$d/log")"
printf '# Notes\n\nWaiting for the answer from upstream before the next release.\n' >"$d/waiting.md"
bash "$ERRANDS" "$d/waiting.md" >"$d/log" 2>&1
check "a line about waiting for an answer is refused" "1" "$?"
cat >"$d/code.md" <<'MD'
# Notes

```sh
echo "will ask the server"
```

~~~
will ask the server
~~~

The flag `will ask` prompts.
MD
bash "$ERRANDS" "$d/code.md" >"$d/log" 2>&1
check "the same words in a fenced block of either kind or in inline code pass" "0" "$?"
bash "$ERRANDS" "$HEADS/AGENTS.md" "$HEADS/CONTRIBUTING.md" "$HEADS/../README.md" >"$d/log" 2>&1
check "the standard's own rules and README pass" "0" "$?"

echo "Test 36c: untyped-issues.jq names an open issue from a person that has no single type"
UNTYPED="$HEADS/../scripts/untyped-issues.jq"
cat >"$d/issues.json" <<'JSON'
[
  {"number": 1, "title": "typed", "labels": [{"name": "type/bug"}, {"name": "waiting"}]},
  {"number": 2, "title": "bare", "labels": []},
  {"number": 3, "title": "old label", "labels": [{"name": "bug"}]},
  {"number": 4, "title": "two types", "labels": [{"name": "type/bug"}, {"name": "type/task"}]},
  {"number": 5, "title": "a failed refresh", "labels": [{"name": "maintenance"}]},
  {"number": 6, "title": "a failed update", "labels": [{"name": "update-failed"}]}
]
JSON
check "one without a type, one with an old label and one with two types are named, the automation's own are not" \
  "#2 bare; #3 old label; #4 two types" "$(jq -r -f "$UNTYPED" "$d/issues.json")"
echo '[{"number": 1, "title": "typed", "labels": [{"name": "type/task"}]}]' >"$d/typed.json"
check "a repo whose issues all carry one type names nothing" "" "$(jq -r -f "$UNTYPED" "$d/typed.json")"
UNSCOPED="$HEADS/../scripts/unscoped-issues.jq"
cat >"$d/titles.json" <<'JSON'
[
  {"number": 1, "title": "overlay: the frame counter drifts", "labels": [{"name": "type/bug"}]},
  {"number": 2, "title": "The frame counter drifts", "labels": [{"name": "type/bug"}]},
  {"number": 3, "title": "MAKO, lsfg-vk: frame generation on another GPU", "labels": [{"name": "upstream"}]},
  {"number": 4, "title": "Question: does it run on arm", "labels": []},
  {"number": 5, "title": "see https://example.org/x for details", "labels": []},
  {"number": 6, "title": "No part here", "labels": [{"name": "maintenance"}]}
]
JSON
check "a title without a part and a colon is named, also when its only colon sits in a link, and the automation's own is not" \
  "#2 The frame counter drifts; #5 see https://example.org/x for details" "$(jq -r -f "$UNSCOPED" "$d/titles.json")"

echo "Test 37: check-readme-sections holds a title and an install section, and asks for no marker"
readme_case() { # readme_case <name> <line>...  -> runs the hook in a directory holding that README
  d="$WORK/t37-$1"
  mkdir -p "$d"
  shift
  printf '%s\n' "$@" >"$d/README.md"
  (cd "$d" && bash "$SECTIONS" >"$d/log" 2>&1)
}
readme_case plain '# Tool' '' 'What it is.' '' '## Install' '' 'How.'
check "a page with a title and an install section passes, with no marker in it" "0" "$?"
readme_case quick '# Tool' '' '## Quick Start'
check "Quick Start counts as the install section" "0" "$?"
readme_case untitled 'What it is.' '' '## Installation'
check "a page with no title is refused" "1" "$?"
check "and the refusal says so" "1" "$(grep -c 'no title' "$d/log")"
readme_case uninstallable '# Tool' '' '## Usage' '' '<!-- BEGIN generated:installation -->'
check "a marker is not an install section" "1" "$?"
check "and the refusal names the section" "1" "$(grep -c 'how to install it' "$d/log")"
echo "Test 38: sync.sh writes the rule files, rewrites only their head, refuses one it cannot merge, and stops ignoring AGENTS.md"
d="$WORK/t38"
for r in fresh own unmergeable; do
  mkdir -p "$d/$r/.git" "$d/$r/.github"
  printf '{"upstream":{"type":"none"}}\n' >"$d/$r/.github/update.json"
done
printf 'result\nAGENTS.md\nCLAUDE.md\n' >"$d/fresh/.gitignore"
PKG_REPOS_DIR="$d" bash "$SYNC" --check fresh >/dev/null
check "a repo with no rule files is reported as drift" "1" "$?"
check "--check writes no rule file" "absent" "$([ -e "$d/fresh/AGENTS.md" ] && echo present || echo absent)"
PKG_REPOS_DIR="$d" bash "$SYNC" fresh >"$d/log"
check "sync exits clean on a repo with no rule files" "0" "$?"
if cmp -s "$HEADS/AGENTS.md" "$d/fresh/AGENTS.md"; then same=yes; else same=no; fi
check "a new AGENTS.md is the head" "yes" "$same"
if cmp -s "$HEADS/CONTRIBUTING.md" "$d/fresh/CONTRIBUTING.md"; then same=yes; else same=no; fi
check "a new CONTRIBUTING.md is the head" "yes" "$same"
check "AGENTS.md leaves the ignore list" "0" "$(grep -cxF 'AGENTS.md' "$d/fresh/.gitignore")"
check "CLAUDE.md stays on the ignore list" "1" "$(grep -cxF 'CLAUDE.md' "$d/fresh/.gitignore")"
PKG_REPOS_DIR="$d" bash "$SYNC" --check fresh >/dev/null
check "a synced repo is in sync" "0" "$?"
printf '# AGENTS.md\n\nAn older head.\n\n## This project\n\nBuild with make.\n' >"$d/own/AGENTS.md"
cp "$HEADS/CONTRIBUTING.md" "$d/own/CONTRIBUTING.md"
printf '\nTag a release by hand.\n' >>"$d/own/CONTRIBUTING.md"
PKG_REPOS_DIR="$d" bash "$SYNC" own >"$d/log"
check "sync exits clean on a repo with its own part" "0" "$?"
if cmp -s -n "$(wc -c <"$HEADS/AGENTS.md")" "$HEADS/AGENTS.md" "$d/own/AGENTS.md"; then same=yes; else same=no; fi
check "an older head is rewritten" "yes" "$same"
check "the repo's own part is kept" "Build with make." "$(tail -n 1 "$d/own/AGENTS.md")"
check "a file that already begins with the head is left alone" "Tag a release by hand." "$(tail -n 1 "$d/own/CONTRIBUTING.md")"
for name in AGENTS.md CONTRIBUTING.md; do
  if cmp -s -n "$(wc -c <"$HEADS/$name")" "$HEADS/$name" "$HEADS/../$name"; then same=yes; else same=no; fi
  check "the standard's own $name begins with its head" "yes" "$same"
done
printf '# Contributing\n\nSend a patch.\n' >"$d/unmergeable/CONTRIBUTING.md"
PKG_REPOS_DIR="$d" bash "$SYNC" unmergeable >"$d/log"
check "a rules file with no This project heading fails the sync" "1" "$?"
check "and it is named" "1" "$(grep -c 'MERGE  unmergeable/CONTRIBUTING.md' "$d/log")"
check "and its content is untouched" "Send a patch." "$(tail -n 1 "$d/unmergeable/CONTRIBUTING.md")"

echo "Test 39: sync-meta.sh names a repo that lacks a label and creates only the missing ones"
d="$WORK/t40"
mkdir -p "$d/repos/plain/.git" "$d/repos/plain/.github" "$d/bin"
git -C "$d/repos/plain" init -q
git -C "$d/repos/plain" remote add origin https://github.com/owner/plain.git
printf '{"description":"Plain packaged for NixOS","topics":["nix"]}\n' >"$d/repos/plain/.github/update.json"
cat >"$d/bin/gh" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >>"$GH_CALLS"
case "$1 $2" in
"repo view") printf '{"description":"Plain packaged for NixOS","repositoryTopics":[{"name":"nix"}]}\n' ;;
"label list") cat "$GH_LABELS" ;;
esac
SH
chmod +x "$d/bin/gh"
printf 'type/bug\ntype/feature\ntype/task\nlater\nupstream\n' >"$d/labels"
GH_CALLS="$d/calls" GH_LABELS="$d/labels" PATH="$d/bin:$PATH" PKG_REPOS_DIR="$d/repos" bash "$HEADS/../sync-meta.sh" --check plain >"$d/log" 2>&1
check "a repo lacking one label is drift" "1" "$?"
check "and the drift is named as labels" "1" "$(grep -c 'DRIFT  plain \[labels\]' "$d/log")"
: >"$d/calls"
GH_CALLS="$d/calls" GH_LABELS="$d/labels" PATH="$d/bin:$PATH" PKG_REPOS_DIR="$d/repos" bash "$HEADS/../sync-meta.sh" plain >"$d/log" 2>&1
check "the missing label is created" "1" "$(grep -c '^label create waiting ' "$d/calls")"
check "and no label that exists is created again" "1" "$(grep -c '^label create ' "$d/calls")"
printf 'waiting\n' >>"$d/labels"
GH_CALLS="$d/calls" GH_LABELS="$d/labels" PATH="$d/bin:$PATH" PKG_REPOS_DIR="$d/repos" bash "$HEADS/../sync-meta.sh" --check plain >"$d/log" 2>&1
check "a repo with every label is in sync" "0" "$?"
printf 'type/bug\ntype/feature\ntype/task\nlater\nwaiting\n' >"$d/labels"
GH_CALLS="$d/calls" GH_LABELS="$d/labels" PATH="$d/bin:$PATH" PKG_REPOS_DIR="$d/repos" bash "$HEADS/../sync-meta.sh" --check plain >"$d/log" 2>&1
check "a repo without the label for a matter another project must change is drift" "1" "$?"
printf 'upstream\nbug\nenhancement\n' >>"$d/labels"
GH_CALLS="$d/calls" GH_LABELS="$d/labels" PATH="$d/bin:$PATH" PKG_REPOS_DIR="$d/repos" bash "$HEADS/../sync-meta.sh" --check plain >"$d/log" 2>&1
check "a repo that still carries the forge's default labels is drift" "1" "$?"
: >"$d/calls"
GH_CALLS="$d/calls" GH_LABELS="$d/labels" PATH="$d/bin:$PATH" PKG_REPOS_DIR="$d/repos" bash "$HEADS/../sync-meta.sh" plain >"$d/log" 2>&1
check "each default label it carries is removed" "2" "$(grep -cE '^label delete (bug|enhancement) ' "$d/calls")"
check "and no label of the set is removed" "0" "$(grep -cE '^label delete (type/|later|waiting|upstream)' "$d/calls")"
mkdir -p "$d/repos/forms/.github/ISSUE_TEMPLATE"
git -C "$d/repos/forms" init -q
git -C "$d/repos/forms" remote add origin https://github.com/owner/forms.git
: >"$d/repos/forms/.github/ISSUE_TEMPLATE/task.yml"
printf 'type/bug\n' >"$d/labels"
GH_CALLS="$d/calls" GH_LABELS="$d/labels" PATH="$d/bin:$PATH" PKG_REPOS_DIR="$d/repos" bash "$HEADS/../sync-meta.sh" --check forms >"$d/log" 2>&1
check "a repo that carries the issue forms and no update.json is held to the labels too" "1" "$?"
check "and its drift is named as labels" "1" "$(grep -c 'DRIFT  forms \[labels\]' "$d/log")"

echo "Test 40: fleet-roll's restore removes a file the sync wrote, also one the restored ignore list hides again, and keeps what the clone held before"
d="$WORK/t41"
mkdir -p "$d/repo/notes"
git -C "$d/repo" init -q
printf 'result\nAGENTS.md\nnotes/\n' >"$d/repo/.gitignore"
git -C "$d/repo" add .gitignore
git -C "$d/repo" -c user.name=t -c user.email=t@t commit -qm base
printf 'kept\n' >"$d/repo/notes/a.txt"
(
  eval "$(sed -n '/^begin_writing() {$/,/^}$/p; /^shown_untracked() {$/,/^}$/p; /^shown_and_written_by_the_roll() {$/,/^}$/p; /^restore() {$/,/^}$/p' "$HEADS/../scripts/fleet-roll.sh")"
  export IN_FLIGHT="" HELD_BEFORE="$d/held"
  begin_writing "$d/repo"
  printf 'result\n' >"$d/repo/.gitignore"
  printf 'head\n' >"$d/repo/AGENTS.md"
  printf 'head\n' >"$d/repo/CONTRIBUTING.md"
  (
    export IN_FLIGHT=""
    restore "$d/repo" 2>/dev/null
    printf '%s %s\n' "$?" "$([ -e "$d/repo/CONTRIBUTING.md" ] && echo present || echo absent)" >"$d/unrecorded"
  )
  restore "$d/repo"
)
check "restore refuses a clone the roll did not record before writing, and leaves it as it is" "1 present" "$(cat "$d/unrecorded")"
check "the rule file the old ignore list hides is gone" "absent" "$([ -e "$d/repo/AGENTS.md" ] && echo present || echo absent)"
check "the other written file is gone" "absent" "$([ -e "$d/repo/CONTRIBUTING.md" ] && echo present || echo absent)"
check "the ignore list is the committed one again" "1" "$(grep -cxF 'AGENTS.md' "$d/repo/.gitignore")"
check "the file the clone held before the roll is kept, though the synced ignore list showed it" "kept" "$(cat "$d/repo/notes/a.txt" 2>/dev/null)"
check "and the repo is clean" "" "$(git -C "$d/repo" status --porcelain)"

echo "Test 41: the Track work section holds the words the owner fixed"
track_words() {
  awk '/^## Track work$/{on=1; print; next} on && /^## /{exit} on' "$1" | tr -s '[:space:]' ' ' | sed 's/ $//' | sha256sum | cut -d' ' -f1
}
fixed=aaa2d4ba212759c45833ba55dc40ca42263173daee06e02da4bdbddb8d1da803
check "heads/CONTRIBUTING.md carries them; a change needs his word and this value in the same commit" "$fixed" "$(track_words "$HEADS/CONTRIBUTING.md")"
sed 's/two cases only/three cases only/' "$HEADS/CONTRIBUTING.md" >"$WORK/t39.md"
if [ "$(track_words "$WORK/t39.md")" = "$fixed" ]; then rc=same; else rc=differs; fi
check "one changed word gives another value" "differs" "$rc"
sed 's/^- An open task is an issue in the repo it belongs to. /- An open task is an issue in the repo it belongs to.\n  /' "$HEADS/CONTRIBUTING.md" >"$WORK/t39.md"
check "another line wrap gives the same value" "$fixed" "$(track_words "$WORK/t39.md")"

echo "Test 41b: fleet-roll names a failed push by its cause, and a push the remote took counts as pushed"
d="$WORK/t41b"
mkdir -p "$d"
cat >"$d/network" <<'LOG'
std-home-proof...........................................................Passed
error: RPC failed; curl 56 Recv failure: Connection reset by peer
LOG
cat >"$d/hook" <<'LOG'
std-home-proof...........................................................Failed
error: failed to push some refs
LOG
git init -q --bare "$d/remote.git"
git init -q -b main "$d/clone"
git -C "$d/clone" remote add origin "$d/remote.git"
git -C "$d/clone" -c user.name=t -c user.email=t@t commit -q --allow-empty -m base
git -C "$d/clone" push -q origin main
(
  eval "$(sed -n '/^why_push_failed() {$/,/^}$/p' "$HEADS/../scripts/fleet-roll.sh")"
  eval "$(sed -n '/^remote_holds_head() {$/,/^}$/p' "$HEADS/../scripts/fleet-roll.sh")"
  eval "$(grep -x 'BRANCH=main' "$HEADS/../scripts/fleet-roll.sh")"
  check "a network failure after the hooks passed is not blamed on a hook" \
    "error: RPC failed; curl 56 Recv failure: Connection reset by peer" "$(why_push_failed "$d/network")"
  check "a failed hook is named as the hook" "1" "$(why_push_failed "$d/hook" | grep -c 'pre-push hook refused')"
  if remote_holds_head "$d/clone"; then r=held; else r=missing; fi
  check "a commit the remote holds counts as pushed" "held" "$r"
  git -C "$d/clone" -c user.name=t -c user.email=t@t commit -q --allow-empty -m next
  if remote_holds_head "$d/clone"; then r=held; else r=missing; fi
  check "a commit the remote does not hold does not" "missing" "$r"
  git -C "$d/clone" switch -q -c testing
  git -C "$d/clone" push -q origin testing
  if BRANCH=testing remote_holds_head "$d/clone"; then r=held; else r=missing; fi
  check "a roll into another branch asks the remote for that branch" "held" "$r"
  if BRANCH=main remote_holds_head "$d/clone"; then r=held; else r=missing; fi
  check "and the main branch there still does not hold it" "missing" "$r"
  printf '%s %s\n' "$pass" "$fail" >"$d/counts"
)
read -r pass fail <"$d/counts"

echo "Test 41c: fleet-roll rolls into the branch it is given, main when none is"
PKG_REPOS_DIR="$d" bash "$ROLL" --help >"$d/help"
check "the usage names the option" "1" "$(grep -c -- '--branch <name>' "$d/help")"
PKG_REPOS_DIR="$d" bash "$ROLL" --branch >"$d/out" 2>&1
check "a branch option without a name is refused" "2 1" "$? $(grep -c 'requires the name of a branch' "$d/out")"
check "no step names the main branch outright" "0" "$(grep -c 'origin/main\|push origin main\|refs/heads/main\|expected main' "$ROLL")"

standard_root="${HEADS%/heads}"
echo "Test 42: a repo carries main, and testing for a next release, and no other branch"
check "main and testing are no extra branch" "" "$(printf 'main\ntesting\n' | bash "$standard_root/scripts/extra-branches.sh")"
check "any other branch is named" "exp/try update/pkg-1.2" "$(printf 'main\nexp/try\ntesting\nupdate/pkg-1.2\n' | bash "$standard_root/scripts/extra-branches.sh" | tr '\n' ' ' | sed 's/ $//')"
check "a branch that only starts like testing is named" "testing-old" "$(printf 'main\ntesting-old\n' | bash "$standard_root/scripts/extra-branches.sh")"
check "the CI every repo carries runs on a push to testing" "1" "$(grep -c 'branches: \[main, master, testing\]' "$standard_root/callers/ci.yml")"
check "the audit reads the same list, for GitHub and for the clone" "2" "$(grep -c 'scripts/extra-branches.sh' "$standard_root/scripts/fleet-audit.sh")"

echo "Test 43: every check is built through build-checks.sh, its evaluation workers sized to the available memory"
d="$WORK/t43"
mkdir -p "$d/bin"
cat >"$d/bin/nix" <<'STUB'
#!/bin/sh
if [ "$1" = eval ]; then
  printf '%s\n' "${STUB_CHECK_SYSTEMS:-[\"x86_64-linux\",\"i686-linux\",\"x86_64-linux\"]}"
  exit 0
fi
printf '%s\n' "$*" >"$NIX_ARGS"
STUB
chmod +x "$d/bin/nix"
cores=$(nproc)
sized() {
  printf 'MemTotal: 99999999 kB\nMemAvailable: %s kB\n' "$1" >"$d/meminfo"
  : >"$d/args"
  (cd "$d" && PATH="$d/bin:$PATH" MEMINFO="$d/meminfo" NIX_ARGS="$d/args" bash "$standard_root/build-checks.sh" x86_64-linux >/dev/null 2>&1)
  RC=$?
}
workers() { sed -n 's/.*--eval-workers \([0-9]*\).*/\1/p' "$d/args"; }
sized $((5 * 1024 * 1024))
check "less memory than one worker needs still evaluates on one" "1" "$(workers)"
check "each worker restarts at its stated size" "1" "$(grep -c -- '--eval-max-memory-size 4096' "$d/args")"
check "one build task per core" "1" "$(grep -c -- "-j $cores " "$d/args")"
check "the checks of the system it is given are built" "1" "$(grep -c -- '--flake .#checks.x86_64-linux$' "$d/args")"
check "a check built for another system than the runner's, a 32-bit one, is built too, not dropped" "1" "$(grep -c -- '--systems i686-linux x86_64-linux ' "$d/args")"
STUB_CHECK_SYSTEMS='[]' sized $((5 * 1024 * 1024))
check "with no checks the runner's own system is still named" "1" "$(grep -c -- '--systems x86_64-linux ' "$d/args")"
sized $((12 * 1024 * 1024))
check "a worker per 6 GiB available" "$((cores < 2 ? cores : 2))" "$(workers)"
sized $((1024 * 1024 * 1024))
check "never more workers than cores" "$cores" "$(workers)"
printf 'MemTotal: 1 kB\n' >"$d/meminfo"
(cd "$d" && PATH="$d/bin:$PATH" MEMINFO="$d/meminfo" NIX_ARGS="$d/args" bash "$standard_root/build-checks.sh" x86_64-linux >/dev/null 2>&1)
check "a meminfo without MemAvailable is refused" "2" "$?"
check "the standard builds through build-checks.sh alone" "0" "$(
  bash "$standard_root/scripts/check-fast-build-callers.sh" "$standard_root" >/dev/null 2>&1
  echo $?
)"
mkdir -p "$d/tree/scripts" "$d/tree/.github/workflows"
cp "$standard_root/build-checks.sh" "$d/tree/"
mkdir -p "$d/tree/.devshell/work/copy"
cp "$standard_root/build-checks.sh" "$d/tree/.devshell/work/copy/"
check "a copy under the ignored dev state is not a caller" "0" "$(
  bash "$standard_root/scripts/check-fast-build-callers.sh" "$d/tree" >/dev/null 2>&1
  echo $?
)"
printf 'run: nix run --inputs-from . nixpkgs#nix-fast-build -- --flake .#checks.x\n' >"$d/tree/.github/workflows/ci.yml"
check "a workflow running nix-fast-build itself is refused" "1" "$(
  bash "$standard_root/scripts/check-fast-build-callers.sh" "$d/tree" >/dev/null 2>&1
  echo $?
)"
rm "$d/tree/.github/workflows/ci.yml"
sed -i "s/ --eval-workers \"\\\$workers\"//" "$d/tree/build-checks.sh"
check "build-checks.sh without its worker count is refused" "1" "$(
  bash "$standard_root/scripts/check-fast-build-callers.sh" "$d/tree" >/dev/null 2>&1
  echo $?
)"

echo "Test 44: fleet-audit names a lock behind the release, extra local branches and remotes, unpushed commits and a clone behind GitHub"
d="$WORK/t44"
mkdir -p "$d/bin" "$d/repos" "$d/gh/repos/owner/std/branches"
cat >"$d/bin/gh" <<'SH'
#!/usr/bin/env bash
case "$*" in
"repo view "*" --json isArchived --jq .isArchived")
  echo false
  exit 0
  ;;
esac
[ "$1" = api ] || exit 1
shift
expr=.
while [ $# -gt 0 ]; do
  case "$1" in
  --jq)
    expr=$2
    shift
    ;;
  --paginate) ;;
  *) endpoint=$1 ;;
  esac
  shift
done
[ -f "$GH_DATA/$endpoint" ] || {
  echo "gh: Not Found (HTTP 404)" >&2
  exit 1
}
jq -r "$expr" "$GH_DATA/$endpoint"
SH
printf '#!/usr/bin/env bash\nexit 0\n' >"$d/bin/sleep"
chmod +x "$d/bin/gh" "$d/bin/sleep"
pinned=1111111111111111111111111111111111111111
released=2222222222222222222222222222222222222222
printf '{"commit":{"sha":"%s"}}\n' "$released" >"$d/gh/repos/owner/std/branches/release"
printf '[{"name":"v1.1.0","commit":{"sha":"%s"}},{"name":"v1.0.0","commit":{"sha":"%s"}}]\n' "$released" "$pinned" >"$d/gh/repos/owner/std/tags"
g() { git -C "$d/repos/$1" -c user.name=t -c user.email=t@t "${@:2}"; }
consumer() { # consumer <name> <locked std rev>  -> a clone of owner/<name> with one commit on main
  mkdir -p "$d/repos/$1/.github" "$d/gh/repos/owner/$1"
  git init -q -b main "$d/repos/$1"
  printf '{"upstream":{"type":"none"}}\n' >"$d/repos/$1/.github/update.json"
  printf '{"nodes":{"std":{"locked":{"owner":"owner","repo":"std","rev":"%s","type":"github"},"original":{"owner":"owner","repo":"std","ref":"release","type":"github"}}}}\n' "$2" >"$d/repos/$1/flake.lock"
  g "$1" add -A
  g "$1" commit -qm base
  g "$1" remote add origin "https://github.com/owner/$1.git"
}
on_github() { # on_github <name> <main sha>  -> GitHub holds main at that commit
  printf '[{"name":"main","commit":{"sha":"%s"}}]\n' "$2" >"$d/gh/repos/owner/$1/branches"
}
consumer steady "$released"
on_github steady "$(g steady rev-parse HEAD)"
consumer trailing "$pinned"
on_github trailing "$(g trailing rev-parse HEAD)"
consumer cluttered "$released"
on_github cluttered "$(g cluttered rev-parse HEAD)"
g cluttered branch merged
g cluttered switch -q -c old-default
g cluttered commit -q --allow-empty -m kept
g cluttered switch -q main
g cluttered remote add fork https://github.com/someone/cluttered.git
consumer ahead "$released"
on_github ahead "$(g ahead rev-parse HEAD)"
g ahead commit -q --allow-empty -m one
g ahead commit -q --allow-empty -m two
consumer unfetched "$released"
on_github unfetched 3333333333333333333333333333333333333333
consumer unmerged "$released"
g unmerged commit -q --allow-empty -m upstream
on_github unmerged "$(g unmerged rev-parse HEAD)"
g unmerged update-ref refs/remotes/origin/main HEAD
g unmerged reset -q --hard HEAD~1
consumer detached "$pinned"
sed -i 's/"ref":"release"/"ref":"v1.0.0"/' "$d/repos/detached/flake.lock"
g detached commit -qam "follow a tag"
on_github detached "$(g detached rev-parse HEAD)"
printf '[]\n' >"$d/gh/repos/owner/steady/pulls?state=open&per_page=100"
printf '[{"number":7,"title":"fix: a crash","user":{"login":"someone"}},{"number":9,"title":"ci: bump","user":{"login":"dependabot[bot]"}}]\n' \
  >"$d/gh/repos/owner/trailing/pulls?state=open&per_page=100"
audit() { (cd "$d" && PATH="$d/bin:$PATH" GH_DATA="$d/gh" GH_OWNER=owner PKG_REPOS_DIR="$d/repos" bash "$standard_root/scripts/fleet-audit.sh" "$@" >"$d/log" 2>&1); }
audit --skip-nix steady trailing cluttered ahead unfetched unmerged detached
check "a lock that follows a ref which is no branch is named as one no refresh moves" "1" \
  "$(grep -c '^FAIL  detached: std follows v1.0.0, which is no branch of owner/std, so no lock refresh moves it$' "$d/log")"
check "a lock behind the release is named with the release it pins and the one the branch is at" "1" \
  "$(grep -c '^FAIL  trailing: flake.lock pins owner/std at v1.0.0 while its release branch is at v1.1.0$' "$d/log")"
check "a local branch other than the allowed ones is named, merged or not" "1" \
  "$(grep -c '^FAIL  cluttered: extra local branch(es): merged old-default$' "$d/log")"
check "a remote other than origin is named" "1" "$(grep -c '^FAIL  cluttered: remote(s) other than origin: fork$' "$d/log")"
check "commits on main that GitHub does not hold are named with their count" "1" \
  "$(grep -c '^FAIL  ahead: local main holds 2 commit(s) no branch on GitHub holds$' "$d/log")"
check "so are those of a local branch GitHub does not have" "1" \
  "$(grep -c '^FAIL  cluttered: local old-default holds 1 commit(s) no branch on GitHub holds$' "$d/log")"
check "a branch GitHub already holds is not named as unpushed" "0" "$(grep -c '^FAIL  cluttered: local merged' "$d/log")"
check "a clone behind GitHub's main is named with the count" "1" \
  "$(grep -c "^FAIL  unmerged: local main is 1 commit(s) behind GitHub's main$" "$d/log")"
check "a clone that lacks the commit GitHub's main is at is named behind, and nothing is counted" "1 0" \
  "$(grep -c "^FAIL  unfetched: GitHub's main points at a commit this clone has not fetched" "$d/log") $(grep -c '^FAIL  unfetched: local main' "$d/log")"
check "a clone in step with GitHub on the current release is not named" "0" \
  "$(grep -cE '^FAIL  steady: (flake.lock|extra local|remote\(s\)|local |GitHub)' "$d/log")"
check "an open pull request is named with its author, and fails nothing" "1 0" \
  "$(grep -cxF 'info  trailing: open pull request(s): #7 by someone: fix: a crash; #9 by dependabot[bot]: ci: bump' "$d/log") $(grep -c '^FAIL  trailing: .*pull request' "$d/log")"
check "a repo with none is said to have none" "1" "$(grep -c '^ok    steady: no open pull request$' "$d/log")"
check "pull requests that cannot be read are a failure" "1" "$(grep -c '^FAIL  ahead: could not read its open pull requests' "$d/log")"
audit --local --skip-nix ahead
check "a --local run compares nothing with GitHub" "0" "$(grep -c 'holds 2 commit(s)' "$d/log")"

echo "Test 44b: fleet-audit keeps its scratch files in a directory of its own under TMPDIR and removes it"
mkdir -p "$d/streams-bin" "$d/tmp"
cat >"$d/streams-bin/gh" <<'SH'
#!/usr/bin/env bash
readlink "/proc/$$/fd/2" >>"$STREAMS_AT"
exec "$GH_STUB" "$@"
SH
chmod +x "$d/streams-bin/gh"
(cd "$d" && PATH="$d/streams-bin:$d/bin:$PATH" GH_STUB="$d/bin/gh" STREAMS_AT="$d/streams" TMPDIR="$d/tmp" GH_DATA="$d/gh" GH_OWNER=owner PKG_REPOS_DIR="$d/repos" \
  bash "$standard_root/scripts/fleet-audit.sh" --remote --skip-nix steady >"$d/log" 2>&1)
tmp=$(cd "$d/tmp" && pwd -P)
files=$(grep '^/' "$d/streams" | grep -cvxF "$(cd "$d" && pwd -P)/log")
under=$(grep -c "^$tmp/" "$d/streams")
check "every file the audit makes for gh's errors is under the TMPDIR it was given, and nothing is left there" "1 0 0" \
  "$((files > 0)) $((files - under)) $(find "$d/tmp" -mindepth 1 | wc -l)"

echo "Test 45: the fleet watch names a repo it could not read, sweeps on, and dates its issue"
d="$WORK/t45"
mkdir -p "$d"
sed -n '/^ *script: |$/,$p' "$standard_root/.github/workflows/fleet-watch.yml" | sed '1d; s/^            //' >"$d/sweep.js"
cat >"$d/run.js" <<'JS'
const fs = require('fs');
const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
const sweep = new AsyncFunction('github', 'context', fs.readFileSync(process.argv[2], 'utf8'));
const content = (o) => ({ data: { content: Buffer.from(JSON.stringify(o)).toString('base64') } });
const written = [];
const github = {
  paginate: async () => [
    { name: 'unreadable', full_name: 'owner/unreadable', default_branch: 'main', archived: false },
    { name: 'red', full_name: 'owner/red', default_branch: 'main', archived: false },
    { name: 'asleep', full_name: 'owner/asleep', default_branch: 'main', archived: false }
  ],
  rest: {
    repos: {
      listForUser: () => {},
      getContent: async ({ repo, path }) => content(path === 'flake.lock'
        ? { nodes: { std: { original: { ref: 'release' } } } }
        : repo === 'asleep' ? { upstream: { type: 'none' }, dormant: 'kept for reference' } : { upstream: { type: 'none' } })
    },
    issues: {
      listForRepo: async () => ({ data: [] }),
      create: async ({ body }) => written.push(body),
      update: async ({ body }) => written.push(body),
      createComment: async () => {}
    },
    actions: {
      listWorkflowRuns: async ({ repo }) => {
        if (repo === 'unreadable') throw Object.assign(new Error('Server Error'), { status: 502 });
        return { data: { workflow_runs: [{ event: 'push', head_repository: { full_name: `owner/${repo}` }, status: 'completed', conclusion: 'failure', created_at: new Date().toISOString() }] } };
      }
    }
  }
};
sweep(github, { repo: { owner: 'owner', repo: 'standard' } }).then(
  () => process.stdout.write(written.join('\n')),
  (e) => {
    console.error(`the sweep stopped: ${e.message}`);
    process.exit(1);
  }
);
JS
node "$d/run.js" "$d/sweep.js" >"$d/body" 2>"$d/err"
check "one repo that cannot be read does not stop the sweep" "0 " "$? $(tr '\n' ' ' <"$d/err")"
check "it is named as unread, with the error" "1" "$(grep -c '^- unreadable: unread on this sweep (HTTP 502: Server Error)$' "$d/body")"
check "and the sweep goes on to the next repo" "1" "$(grep -c '^- red: ci.yml = failure$' "$d/body")"
check "the issue carries the time of its sweep" "1" "$(grep -cE '[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}' "$d/body")"
check "a dormant repo is named as dormant with its reason, and nothing of it is read as red or missing" "1 0" \
  "$(grep -c '^- asleep: kept for reference$' "$d/body") $(grep -c '^- asleep: .*=' "$d/body")"

echo "Test 46: the reports name the step that failed, a job that sent no log is runner-lost, and that run is dispatched once more"
mwf="$standard_root/.github/workflows/package-maintenance.yml"
uwf="$standard_root/.github/workflows/package-update.yml"
check "each stage of the Maintenance refresh names its class" "6" "$(grep -cE 'stage="[^"]+" class=[a-z-]+$' "$mwf")"
check "Maintenance classifies with the class of the step that failed" "1" "$(grep -cF "classify-build-failure.sh\" /tmp/lock-build.log \"\$STEP_CLASS\"" "$mwf")"
check "Update classifies as an update, with the class of the step that failed" "1" "$(grep -cF "classify-build-failure.sh\" --update /tmp/update.log \"\$ERROR_TYPE\"" "$uwf")"
check "the Update title carries the classifier's class" "1" "$(grep -cF "title=\"Update \$pkg\$versions: \$FAIL_CLASS\"" "$uwf")"
check "a Maintenance job whose runner is alive always sends a log" "3" "$(grep -cF "run: touch \"\$LOG\"" "$mwf")"
check "an Update job whose runner is alive always sends a log, the update job and each verify job" "2" "$(grep -cF "run: touch \"\$LOG\"" "$uwf")"
check "a Maintenance job that failed and sent no log is runner-lost" "1" "$(grep -cE '^ +echo "runner-lost: ' "$mwf")"
check "an Update job that failed and sent no log is runner-lost, the update job and a verify job" "2" "$(grep -cE '^ +echo "runner-lost: ' "$uwf")"
check "a lost Maintenance runner dispatches its run once more, and the retry dispatches nothing" "2" "$(grep -cE "runner-lost' && github.event_name != 'repository_dispatch'|event_type=maintenance-retry$" "$mwf")"
check "a lost Update runner dispatches its run once more, and the retry dispatches nothing" "2" "$(grep -cE "runner-lost' && github.event_name != 'repository_dispatch'|event_type=update-retry$" "$uwf")"
check "a dispatched retry passes the Maintenance cadence" "1" "$(grep -cF "[ \"\$EVENT\" = repository_dispatch ]" "$mwf")"
check "a dispatched retry passes the Update cadence" "1" "$(grep -cF "[ \"\$EVENT\" = repository_dispatch ]" "$uwf")"
check "the Maintenance caller starts the retry" "1" "$(grep -cF 'types: [maintenance-retry]' "$standard_root/callers/maintenance.yml")"
check "the Update caller starts the retry" "1" "$(grep -cF 'types: [update-retry]' "$standard_root/callers/update.yml")"

echo "Test 46b: an Update job that failed or lost its runner is reported and classed by the step that stopped it, and a day the cadence skips files nothing"
d="$WORK/t46b"
mkdir -p "$d/logs"
check "the finish job runs for a failed update job, and for no job the cadence skipped" "1" \
  "$(grep -cF "if: always() && ((needs.update.result == 'success' && needs.update.outputs.run == 'yes') || (needs.update.result == 'failure' && needs.update.outputs.run != 'no'))" "$uwf")"
check "a failed update job is a failure, whatever its updater exited with" "1" "$(grep -cE "^      FAILED: \\$\\{\\{ needs\\.update\\.result == 'failure' \\|\\| " "$uwf")"
check "and never a success that pushes" "1" "$(grep -cE "^      SUCCEEDED: \\$\\{\\{ needs\\.update\\.result == 'success' && " "$uwf")"
check "its class is the class of the step that stopped it, or runner-error when no step said" "1" \
  "$(grep -cF "ERROR_TYPE: \${{ (needs.update.result == 'failure' && (needs.update.outputs.stopped_class || 'runner-error')) || " "$uwf")"
check "each stage of the Update job names its class" "5" "$(grep -cE 'stage="[^"]+" class=[a-z-]+$' "$uwf")"
check "the update log is kept on every day the cadence did not skip" "1" "$(grep -cF "if: always() && steps.cadence.outputs.run != 'no'" "$uwf")"
awk '/- name: Gather the failure logs$/ { f = 1 } f && /^ +run: \|$/ { r = 1; next } r && $0 != "" && $0 !~ /^          / { exit } r { sub(/^          /, ""); print }' "$uwf" |
  sed "s#/tmp/#$d/#g" >"$d/gather.sh"
classed() { # classed <update job result> <class of the step that stopped> -> the class the report files
  : >"$d/out"
  (cd "$d" && UPDATE="$1" VERIFY=skipped bash gather.sh) || return 9
  GITHUB_OUTPUT="$d/out" bash "$standard_root/classify-build-failure.sh" --update "$d/update.log" "$2"
  sed -n 's/^class=//p' "$d/out"
}
check "a failed update job that sent no log lost its runner" "runner-lost" "$(classed failure runner-error)"
: >"$d/logs/log-update.log"
check "one that sent its log, even an empty one, keeps the class of the step that stopped it" "runner-error" "$(classed failure runner-error)"
rm "$d/logs/log-update.log"
check "an update job that succeeded is not lost for a log that is missing" "updater-error" "$(classed success updater-error)"

echo "Test 46c: a failed attempt is kept on a branch, whatever the version is called"
d="$WORK/t46c"
mkdir -p "$d/std"
printf '#!/usr/bin/env bash\nexit 0\n' >"$d/std/report-failure.sh"
awk '/- name: Report the failure$/ { f = 1 } f && /^ +run: \|$/ { r = 1; next } r && $0 != "" && $0 !~ /^          / { exit } r { sub(/^          /, ""); print }' "$uwf" |
  sed "s#/tmp/#$d/#g" >"$d/report.sh"
attempted() { # attempted <version> -> the branch the step pushed, and the one it names for the step that retires the others
  rm -rf "$d/origin" "$d/repo" "$d/out"
  git init -q --bare "$d/origin"
  git init -q -b main "$d/repo"
  (cd "$d/repo" && git remote add origin "$d/origin" && echo pin >sources.json &&
    env STD="$d/std" GITHUB_OUTPUT="$d/out" GITHUB_REPOSITORY=someone/two-sources PKG=two-sources NEW_VERSION="$1" \
      FAIL_CLASS=build-error ERROR_TYPE=build-error bash -e "$d/report.sh" >"$d/log" 2>&1) || return 9
  git -C "$d/origin" for-each-ref --format='%(refname:short)' refs/heads | tr '\n' ' '
  sed -n 's/^branch=//p' "$d/out"
}
check "a plain version names it" "update/two-sources-1.2-rc1+b_3 update/two-sources-1.2-rc1+b_3" "$(attempted 1.2-rc1+b_3)"
check "so do the versions of two sources" "update/two-sources-one-1.3.5-two-1.2.2 update/two-sources-one-1.3.5-two-1.2.2" "$(attempted "one 1.3.5, two 1.2.2")"
check "and the message of the attempt passes the commit-message check" "0" "$(
  git -C "$d/origin" log -1 --format=%B update/two-sources-one-1.3.5-two-1.2.2 >"$d/message"
  bash "$standard_root/scripts/check-commit-message.sh" "$d/message" >"$d/verdict" 2>&1
  echo $?
)"
check "a version that still makes no branch name says so" " 1" "$(attempted 1..2) $(grep -c "is not a valid branch name" "$d/issue-head.md")"
check "the step that retires old attempts keeps the branch the report names" "1" "$(grep -cF "KEEP: \${{ steps.report.outputs.branch }}" "$uwf")"

echo "Test 47: a red refresh that held back healed fixes names what failed, and blames no predicate"
d="$WORK/t47"
mkdir -p "$d/std"
printf '#!/usr/bin/env bash\nexit 0\n' >"$d/std/report-failure.sh"
awk '/- name: Report the failure$/ { f = 1 } f && /^ +run: \|$/ { r = 1; next } r && $0 != "" && $0 !~ /^          / { exit } r { sub(/^          /, ""); print }' "$mwf" |
  sed "s#/tmp/#$d/#g" >"$d/report.sh"
(cd "$d" && STD="$d/std" PREPARE=success STOPPED='' HEAL=success HEALED=venus-protocol KEPT=amd-options \
  FAIL_CLASS=check-error FAILED_ATTRS=.#checks.x86_64-linux.pre-commit bash report.sh)
check "the held-back fixes are named with the target that failed, and no predicate is blamed" "0 1 0" \
  "$? $(grep -c '^\*\*Healed fixes NOT pushed\*\*: .venus-protocol.\..* failed in .\.#checks\.x86_64-linux\.pre-commit.,' "$d/issue-head.md") $(grep -ci predicate "$d/issue-head.md")"

echo "Test 48: the commits the automation writes pass the commit-message check"
d="$WORK/t48"
mkdir -p "$d/bin" "$d/candidate"
echo patch >"$d/candidate/candidate.patch"
cat >"$d/bin/git" <<'SH'
#!/usr/bin/env bash
case "$1" in
diff) exit 1 ;;
commit)
  shift
  : >"$MESSAGE"
  while [ "$#" -gt 0 ]; do
    if [ "$1" = -m ]; then
      printf '%s\n\n' "$2" >>"$MESSAGE"
      shift
    fi
    shift
  done
  ;;
esac
exit 0
SH
chmod +x "$d/bin/git"
publish_step() { # publish_step <workflow> <step name>
  awk -v want="      - name: $2" '
    $0 == want { inside = 1; next }
    inside && /^      - / { exit }
    inside && /^        run: \|$/ { body = 1; next }
    body { sub(/^          /, ""); print }
  ' "$standard_root/.github/workflows/$1" | sed "s|/tmp/candidate|$d/candidate|g" >"$d/step.sh"
}
written() { # written <env assignments...> -> the checker's verdict on the message the step commits
  (cd "$d" && env PATH="$d/bin:$PATH" STD="$standard_root" MESSAGE="$d/message" BRANCH=main BUILT_ON=base \
    GITHUB_OUTPUT="$d/out" "$@" bash -e "$d/step.sh" >/dev/null 2>&1) || return 9
  bash "$standard_root/scripts/check-commit-message.sh" "$d/message" >"$d/verdict" 2>&1
}
publish_step package-maintenance.yml "Push the verified lock"
written HEALED=
check "a lock refresh" "0" "$?"
written HEALED="one-fix another-fix"
check "a lock refresh that drops healed fixes" "0 1" "$? $(grep -c 'one-fix another-fix' "$d/message")"
publish_step package-update.yml "Push the verified update"
written PKG=some-package OLDV=1.0.0-unstable-2026-01-01 NEWV=1.0.0-unstable-2026-01-02 AUTO_ADDED=
check "an update" "0 chore(update): some-package 1.0.0-unstable-2026-01-02" "$? $(sed -n 1p "$d/message")"
written PKG=some-package OLDV="one 1.3.4, two 1.2.2, three 1.1.2" NEWV="one 1.3.5, two 1.2.2, three 1.1.2, four 0.9.10" AUTO_ADDED=
check "an update of several sources, whose versions do not fit on one line" "0 chore(update): move some-package to its newest versions 1" \
  "$? $(sed -n 1p "$d/message") $(grep -c 'one 1.3.5, two 1.2.2' "$d/message")"
written PKG=some-package OLDV=1 NEWV=2 AUTO_ADDED="new-dep"
check "an update that adds a requirement" "0 1" "$? $(grep -c 'new-dep' "$d/message")"
check "every commit a workflow writes carries a Test line" "0" "$(
  grep -h -A3 'git commit ' "$standard_root"/.github/workflows/*.yml | awk '
    /git commit / { open++ }
    /Test: / { tested++ }
    END { print open - tested }'
)"

echo "Test 49: the updater runs from the standard the repo's lock pins, the rest from the release"
d="$WORK/t49"
mkdir -p "$d/bin" "$d/repo/.github" "$d/locked"
stub_budget "$d/bin"
printf '{ "upstream": { "type": "github-release" } }\n' >"$d/repo/.github/update.json"
cat >"$d/locked/update.sh" <<'SH'
#!/usr/bin/env bash
echo ran >"$RAN"
SH
cat >"$d/bin/nix" <<'SH'
#!/usr/bin/env bash
case "$*" in
*inputs.std.outPath*) [ -n "$LOCKED" ] || exit 1; printf '%s' "$LOCKED" ;;
*) exit 1 ;;
esac
SH
chmod +x "$d/bin/nix"
awk '
  $0 == "      - name: Run the updater, retrying only a transient fetch failure" { inside = 1; next }
  inside && /^      - / { exit }
  inside && /^        run: \|$/ { body = 1; next }
  body { sub(/^          /, ""); print }
' "$standard_root/.github/workflows/package-update.yml" >"$d/step.sh"
updater_step() { # updater_step <locked standard, empty when the lock cannot be read>
  rm -f "$d/ran" "$d/out"
  (cd "$d/repo" && PATH="$d/bin:$PATH" STD="$standard_root" LOCKED="$1" RAN="$d/ran" LOG="$d/log" \
    GITHUB_OUTPUT="$d/out" bash "$d/step.sh" >"$d/step.log" 2>&1)
}
updater_step "$d/locked"
check "the pinned standard's updater ran" "ran" "$(cat "$d/ran" 2>/dev/null)"
check "and its exit code is the step's" "exit_code=0" "$(grep '^exit_code=' "$d/out")"
updater_step ""
check "a lock whose standard cannot be read stops the step, named" "1 1" "$? $(grep -c "::error::.*flake.lock" "$d/step.log")"
printf '{ "upstream": { "type": "custom" } }\n' >"$d/repo/.github/update.json"
mkdir -p "$d/repo/scripts"
cat >"$d/repo/scripts/update.sh" <<'SH'
#!/usr/bin/env bash
echo own >"$RAN"
SH
updater_step "$d/locked"
check "a custom repo still runs its own updater" "own" "$(cat "$d/ran" 2>/dev/null)"

echo "Test 50: update.sh --check-config makes every check the updater makes before it fetches, and fetches and writes nothing"
d="$WORK/t50"
mkdir -p "$d/bin"
cat >"$d/bin/curl" <<'SH'
#!/usr/bin/env bash
echo "${0##*/} $*" >>"$CALLS"
exit 1
SH
for tool in git nix recorded-nix-update; do cp "$d/bin/curl" "$d/bin/$tool"; done
printf '#!/usr/bin/env bash\nexit 0\n' >"$d/bin/sleep"
chmod +x "$d/bin/"*
validated() { # validated <tree>  -> RC; its outputs in <tree>.out, its calls in $d/calls, tree=same|changed in $d/tree
  local before after
  : >"$d/calls"
  before=$(cd "$1" && find . -type f -exec sha256sum {} + | sort)
  (cd "$1" && CALLS="$d/calls" GITHUB_OUTPUT="$1.out" PATH="$d/bin:$PATH" NIX_UPDATE=recorded-nix-update \
    bash "$UPDATE" --check-config >"$1.log" 2>&1)
  RC=$?
  after=$(cd "$1" && find . -type f -exec sha256sum {} + | sort)
  if [ "$before" = "$after" ]; then echo same >"$d/tree"; else echo changed >"$d/tree"; fi
}
verdict() { printf 'rc=%s error=%s calls=%s' "$RC" "$(grep -E '^error_type=' "$1.out" | tail -1 | cut -d= -f2-)" "$(wc -l <"$d/calls" | tr -d ' ')"; }
tree_with() { # tree_with <name> <update.json> [<file> <content>]...  -> a fresh tree in $d/<name>
  local t="$d/$1"
  rm -rf "$t"
  mkdir -p "$t/.github"
  printf '%s\n' "$2" >"$t/.github/update.json"
  shift 2
  while [ "$#" -ge 2 ]; do
    printf '%s\n' "$2" >"$t/$1"
    shift 2
  done
}
cp -r "$FIXTURES/update-json/control" "$d/valid"
validated "$d/valid"
check "a valid config passes, with no fetch and no file changed" "rc=0 error= calls=0 tree=same" "$(verdict "$d/valid") tree=$(cat "$d/tree")"
cp -r "$FIXTURES/update-json/ambiguous" "$d/ambiguous"
validated "$d/ambiguous"
check "a bare hash field set in two files is refused as the updater refuses it" "rc=1 error=config-error calls=0" "$(verdict "$d/ambiguous")"
check "and the refusal names both files" "1" "$(grep -cF "is set in more than one file (./package.nix ./wheel.nix" "$d/ambiguous.log")"
release='"upstream": { "type": "github-release", "owner": "o", "repo": "r" }'
tag='"upstream": { "type": "github-tag", "owner": "o", "repo": "r" }'
variants='"versionFile": "sources.nix", "variantAssets": { "sourceFile": "sources.nix", "assetPrefix": "" }, "hashes": []'
marked=$'{\n  version = "1.0";\n  # std:variants-begin\n  # std:variants-end\n}'
tree_with unstable-date-on-a-tag '{ "package": "x", '"$tag"', "versionScheme": "unstable-date", "hashes": [ "hash" ] }' \
  package.nix '{ version = "1.0-unstable-2026-01-01"; rev = "aaaaaaa"; hash = "sha256-A"; }'
tree_with variants-on-a-tag '{ "package": "x", '"$tag"', '"$variants"' }' sources.nix "$marked"
tree_with variants-without-markers '{ "package": "x", '"$release"', '"$variants"' }' sources.nix '{ version = "1.0"; }'
tree_with requirements-without-marker '{ "package": "x", '"$release"', "hashes": [], "pythonRequirements": { "file": "requirements.txt", "envFile": "env.nix" } }' \
  package.nix '{ version = "1.0"; }' env.nix 'ps: [ ps.requests ]'
tree_with ledger-off-github '{ "package": "x", "upstream": { "type": "git-ls-remote", "url": "u" }, "trackOnly": true, "hashes": [] }' \
  upstream-version.json '{ "commit": "aaaaaaa", "files": { "a.c": { "decision": "ported" } } }'
gitlab='"upstream": { "type": "gitlab-tag", "project": "o/r"'
tree_with gitlab-with-a-filter '{ "package": "x", '"$gitlab"', "tagFilter": "^1" }, "hashes": [ "hash" ] }' package.nix '{ version = "1.0"; hash = "sha256-A"; }'
tree_with gitlab-without-hashes '{ "package": "x", '"$gitlab"' }, "hashes": [] }' package.nix '{ version = "1.0"; }'
for t in gitlab-with-a-filter gitlab-without-hashes unstable-date-on-a-tag variants-on-a-tag variants-without-markers requirements-without-marker ledger-off-github; do
  validated "$d/$t"
  check "$t: refused as a config error before any fetch" "rc=1 error=config-error calls=0" "$(verdict "$d/$t")"
done
unread() { # unread <name> <key>  -> whether that config is refused for that key alone
  validated "$d/$1"
  printf 'rc=%s names=%s' "$RC" "$(grep -oE 'sets [^:]*, which nothing reads' "$d/$1.log" | sed 's/^sets //; s/, which nothing reads$//')"
}
own='"upstream": { "type": "none", "owner": "o", "repo": "r" }'
custom='"upstream": { "type": "custom", "url": "https://example.invalid" }'
tree_with first-party '{ "package": "x", '"$own"', "packageFile": "flake.nix", "versionFile": "Cargo.toml", "versionAttr": "version", "hashes": [] }'
check "a first-party repo states its version file, which the audit reads" "rc=0 names=" "$(unread first-party)"
tree_with first-party-facts "$(jq -c '.dormant = "kept for reference" | .generated = ["runs/"] | .platforms = { "aarch64-linux": "no upstream build" }' "$standard_root/tests/configs/also-in-nixpkgs.json")"
check "and what the repo is, which other checks read" "rc=0 names=" "$(unread first-party-facts)"
tree_with first-party-verify '{ "package": "x", '"$own"', "verify": { "binary": null, "check": "wrapper" } }'
check "a first-party repo's verify is refused: no updater runs there, so nothing is verified" "rc=1 names=verify" "$(unread first-party-verify)"
tree_with custom-unread '{ "package": "x", '"$custom"', "packageFile": "package.nix", "hashes": [ "hash" ] }'
mkdir "$d/custom-unread/scripts"
cat >"$d/custom-unread/scripts/update.sh" <<'SH'
curl "$(jq -r .upstream.url .github/update.json)"
SH
check "a custom repo's keys its own updater does not read are refused" "rc=1 names=hashes, packageFile" "$(unread custom-unread)"
cat >>"$d/custom-unread/scripts/update.sh" <<'SH'
file=$(jq -r .packageFile .github/update.json) && jq -r ".hashes[]" .github/update.json
SH
check "and pass once it reads them" "rc=0 names=" "$(unread custom-unread)"
tree_with mirror-verify '{ "package": "x", "upstream": { "type": "github-commit", "owner": "o", "repo": "r" }, "trackOnly": true, "verify": { "check": "eval" } }' \
  upstream-version.json '{ "commit": "aaaaaaa" }'
check "a trackOnly repo's verify is refused: it builds nothing" "rc=1 names=verify" "$(unread mirror-verify)"

echo "Test 51: std-update-json runs the updater's own config checks on the repo"
check "std-update-json runs update.sh --check-config" "1" "$(grep -cF "bash \${../update.sh} --check-config" "$standard_root/flake-modules/base.nix")"

committed() { # committed <dir>  -> the dir as a git repository with every file committed
  git -C "$1" init -q
  git -C "$1" add -A
  git -C "$1" -c user.name=t -c user.email=t@localhost commit -qm pinned
}
classified() { # classified <log> <class of the step that failed>  -> the class the report would carry
  (GITHUB_OUTPUT="$WORK/classified.env" bash "$CLASSIFY" "$1" "$2" >/dev/null 2>&1)
  grep -E '^class=' "$WORK/classified.env" | tail -1 | cut -d= -f2-
  rm -f "$WORK/classified.env"
}

echo "Test 52: --rehearse walks nix-update from another version to the one pinned, and the tree must come back as committed"
d="$WORK/t52"
mkdir -p "$d/.github"
cp "$WORK/t16/.github/update.json" "$d/.github/update.json"
printf '{\n  version = "1.0.0";\n  hash = "sha256-old";\n}\n' >"$d/package.nix"
committed "$d"
cat >"$BIN/fake-nix-update-pinned" <<'SH'
#!/usr/bin/env bash
pin=""
while [ $# -gt 0 ]; do
  [ "$1" = --version ] && pin=$2
  shift
done
[ -n "$pin" ] || {
  echo "stub: no --version given, so this run looks upstream for the newest release" >&2
  exit 1
}
old=$(sed -nE 's/^  version = "(.*)";$/\1/p' package.nix)
echo "$old" >started-from
echo "Update $old -> $pin in package.nix"
sed -i "s/version = \"$old\"/version = \"$pin\"/" package.nix
if [ -n "${STUB_RECOMPUTED_HASH:-}" ]; then
  sed -i "s/hash = \"[^\"]*\"/hash = \"$STUB_RECOMPUTED_HASH\"/" package.nix
fi
if [ -n "${STUB_BREAKS_AFTER_THE_BUMP:-}" ]; then
  echo '       error: opening file "/nix/store/0yn6db264w1lmpybqirmi7inkya372q7-source": No such file or directory' >&2
  exit 1
fi
SH
chmod +x "$BIN/fake-nix-update-pinned"
: >"$d/.nixflag"
NIX_UPDATE="fake-nix-update-pinned" run_update "$d" --rehearse
check "the rehearsal passes" "0" "$RC"
check "nix-update starts from a version other than the pinned one, so its version change runs" "yes" \
  "$([ -s "$d/started-from" ] && [ "$(cat "$d/started-from")" != 1.0.0 ] && echo yes || echo no)"
check "and the tree comes back as committed" "" "$(git -C "$d" status --porcelain --untracked-files=no)"
git -C "$d" checkout -q -- .
STUB_RECOMPUTED_HASH="sha256-new" NIX_UPDATE="fake-nix-update-pinned" run_update "$d" --rehearse
check "a hash nix-update recomputes to another value fails the rehearsal" "1" "$RC"
check "the difference is shown" "1" "$(grep -cxF '+  hash = "sha256-new";' "$d/log")"
check "and named as a source whose content moved under its pin" "upstream-rerelease-hash-mismatch upstream-rerelease-hash-mismatch" \
  "$(get "$d" error_type) $(classified "$d/log" updater-error)"
git -C "$d" checkout -q -- .
STUB_BREAKS_AFTER_THE_BUMP=1 NIX_UPDATE="fake-nix-update-pinned" run_update "$d" --rehearse
check "a nix-update that breaks after the version change fails the rehearsal as the updater's own failure" "1 updater-error" "$RC $(get "$d" error_type)"

echo "Test 53: --rehearse rebuilds each declared hash of the pinned release under a dummy and keeps the pinned version"
d="$WORK/t53"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x",
  "upstream": { "type": "github-release", "owner": "o", "repo": "r", "tagFilter": "^[0-9]" },
  "packageFile": "package.nix", "hashes": [ "hash" ] }
JSON
pinned_hash="sha256-PINPINPINPINPINPINPINPINPINPINPINPINPINPINA="
moved_hash="sha256-NEWNEWNEWNEWNEWNEWNEWNEWNEWNEWNEWNEWNEWNEWA="
printf '{\n  version = "2026.1";\n  hash = "%s";\n}\n' "$pinned_hash" >"$d/package.nix"
committed "$d"
fetched() { printf "error: hash mismatch in fixed-output derivation '/nix/store/zzz-source.drv':\n         specified: sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\n            got:    %s\n" "$1" >"$WORK/t53-fetched.txt"; }
fetched "$pinned_hash"
STUB_CURL_FILE="$FIXTURES/mullvad-releases.json" STUB_NIX_MISMATCH="$WORK/t53-fetched.txt" run_update "$d" --rehearse
check "the rehearsal passes" "0" "$RC"
check "the source was fetched again under a dummy hash and its hash recomputed" "1" "$(grep -cF "Hash 'hash' (drv zzz-source.drv): $pinned_hash" "$d/log")"
check "the pinned 2026.1 stays and upstream's newer 2026.2 is not taken, so the tree is as committed" "" "$(git -C "$d" status --porcelain --untracked-files=no)"
git -C "$d" checkout -q -- .
rm -f "$d/.nixflag"
fetched "$moved_hash"
STUB_CURL_FILE="$FIXTURES/mullvad-releases.json" STUB_NIX_MISMATCH="$WORK/t53-fetched.txt" run_update "$d" --rehearse
check "a pinned source whose content moved fails the rehearsal" "1" "$RC"
check "and is named so, in the outputs and by the classifier" "upstream-rerelease-hash-mismatch upstream-rerelease-hash-mismatch" \
  "$(get "$d" error_type) $(classified "$d/log" updater-error)"

echo "Test 55: a declared hash no build of .#default reaches is named as the field that kept the dummy, not as a re-release"
d="$WORK/t55"
mkdir -p "$d/.github"
cat >"$d/.github/update.json" <<'JSON'
{ "package": "x",
  "upstream": { "type": "github-release", "owner": "o", "repo": "r", "tagFilter": "^[0-9]" },
  "packageFile": "package.nix", "hashes": [ "hash", "vendorHash" ] }
JSON
printf '{\n  version = "2026.1";\n  hash = "%s";\n  vendorHash = "sha256-VENDORVENDORVENDORVENDORVENDORVENDORVENDOA=";\n}\n' "$pinned_hash" >"$d/package.nix"
committed "$d"
fetched "$pinned_hash"
STUB_CURL_FILE="$FIXTURES/mullvad-releases.json" STUB_NIX_MISMATCH="$WORK/t53-fetched.txt" run_update "$d" --rehearse
check "the rehearsal fails" "1" "$RC"
check "naming the field that kept the dummy and its file" "1" "$(grep -cF "::error::rehearsal: hash field 'vendorHash' in ./package.nix kept the dummy" "$d/log")"
check "as a hash the updater cannot extract, not as a re-release" "hash-extraction updater-error" \
  "$(get "$d" error_type) $(classified "$d/log" updater-error)"

echo "Test 54:Maintenance rehearses the update on a store nothing was restored into, and pushes the lock only after it passed"
rehearsal_job=$(sed -n '/^  rehearse:$/,/^  [a-z-]*:$/p' "$mwf")
check "a job runs update.sh --rehearse" "1" "$(grep -cF "bash \"\$updater\" --rehearse" <<<"$rehearsal_job")"
check "the update.sh of the standard the refreshed lock pins, never the workflow's own" "1 0" \
  "$(grep -cF "updater=\"\$pinned_standard/update.sh\"" <<<"$rehearsal_job") $(grep -cF "\$STD/update.sh" <<<"$rehearsal_job")"
check "an update.sh too old for --rehearse is named and not run, since it would run a real update" "1" "$(grep -cF 'without --rehearse' <<<"$rehearsal_job")"
check "after the lock refresh" "1" "$(grep -cxF '    needs: prepare' <<<"$rehearsal_job")"
check "and restores no Nix store" "0" "$(grep -c 'cache-nix-action' <<<"$rehearsal_job")"
check "the lock is pushed only after the rehearsal passed" "1" "$(grep -cF "needs.rehearse.result == 'success'" "$mwf")"
check "a failed rehearsal files the maintenance issue under the updater's class" "2" "$(grep -cF "needs.rehearse.result == 'failure'" "$mwf")"

echo "Test 56: the updater is rehearsed where it has a path to rehearse, and everywhere else every pinned source no binary cache holds is fetched"
d="$WORK/t56"
mkdir -p "$d/bin" "$d/repo/.github" "$d/locked" "$d/old" "$d/std"
cat >"$d/locked/update.sh" <<'SH'
#!/usr/bin/env bash
[ "$1" = --rehearse ] && echo rehearsed >"$RAN"
SH
cat >"$d/old/update.sh" <<'SH'
#!/usr/bin/env bash
echo updated >"$RAN"
SH
stub_budget "$d/bin"
cp "$standard_root/within-build-budget.sh" "$standard_root/retry-transient.sh" "$standard_root/classify-build-failure.sh" "$d/std/"
cat >"$d/std/fetch-uncached-sources.sh" <<'SH'
#!/usr/bin/env bash
echo fetched >"$RAN"
SH
cat >"$d/bin/nix" <<'SH'
#!/usr/bin/env bash
case "$*" in
*inputs.std.outPath*) printf '%s' "$LOCKED" ;;
*) exit 1 ;;
esac
SH
chmod +x "$d/bin/nix"
awk '
  index($0, "      - name: Rehearse an update") == 1 { inside = 1; next }
  inside && /^      - / { exit }
  inside && /^        run: \|$/ { body = 1; next }
  body { sub(/^          /, ""); print }
' "$standard_root/.github/workflows/package-maintenance.yml" >"$d/step.sh"
rehearsed() { # rehearsed <update.json, empty for a repo without one> [<locked standard>] -> the step's exit code, what ran, and what the job hands the report
  rm -f "$d/repo/.github/update.json" "$d/ran"
  [ -z "$1" ] || printf '%s\n' "$1" >"$d/repo/.github/update.json"
  : >"$d/out"
  (cd "$d/repo" && PATH="$d/bin:$PATH" STD="$d/std" LOCKED="${2:-$d/locked}" RAN="$d/ran" LOG="$d/log" GITHUB_OUTPUT="$d/out" \
    bash -e "$d/step.sh" >"$d/step.log" 2>&1)
  echo "$? $(cat "$d/ran" 2>/dev/null) $(cat "$d/out")"
}
check "a repo on the standard's updater is rehearsed, and no source fetch runs apart from it" "0 rehearsed " "$(rehearsed '{ "upstream": { "type": "github-release" } }')"
check "a repo with no upstream has its pinned sources fetched" "0 fetched ran=source-fetch" "$(rehearsed '{ "upstream": { "type": "none" } }')"
check "a repo with its own updater has them fetched" "0 fetched ran=source-fetch" "$(rehearsed '{ "upstream": { "type": "custom" } }')"
check "a repo that only tracks its upstream has them fetched" "0 fetched ran=source-fetch" "$(rehearsed '{ "upstream": { "type": "github-commit" }, "trackOnly": true }')"
check "and the log says why its updater is not rehearsed" "1" "$(grep -c '^the updater is not rehearsed: ' "$d/step.log")"
check "a repo with no update config has them fetched" "0 fetched ran=source-fetch" "$(rehearsed '')"
check "an update.sh without --rehearse is named and not run, and the sources are fetched instead" "0 fetched ran=source-fetch 1" \
  "$(rehearsed '{ "upstream": { "type": "github-release" } }' "$d/old") $(grep -c '^::warning::.*without --rehearse' "$d/step.log")"

echo "Test 56b: fetch-uncached-sources fetches each fixed-output derivation the dry run would build, and refuses a plan it cannot read"
d="$WORK/t56b"
mkdir -p "$d/bin" "$d/shown"
cat >"$d/bin/nix" <<'SH'
#!/usr/bin/env bash
case "$*" in
*getFlake*) cat "$DRVS" ;;
*--dry-run*)
  cat "$DRY"
  exit "${DRY_RC:-0}"
  ;;
"derivation show "*) cat "$SHOWN/${3##*/}.json" ;;
*--keep-going*)
  for a in "$@"; do
    case "$a" in
    /*) echo "$a" ;;
    esac
  done >"$BUILT"
  exit "${BUILD_RC:-0}"
  ;;
*) exit 1 ;;
esac
SH
chmod +x "$d/bin/nix"
printf '["/nix/store/bbbb-pkg-1.0.drv", "/nix/store/ffff-pkg-check.drv"]\n' >"$d/drvs"
cat >"$d/plan" <<'PLAN'
these 3 derivations will be built:
  /nix/store/aaaa-one-src.drv
  /nix/store/bbbb-pkg-1.0.drv
  /nix/store/cccc-two-vendor.drv
these 2 paths will be fetched (1.00 MiB download, 4.00 MiB unpacked):
  /nix/store/dddd-bash-5.3
  /nix/store/eeee-curl-8.0-dev
PLAN
cat >"$d/shown/aaaa-one-src.drv.json" <<'JSON'
{"derivations":{"aaaa-one-src.drv":{"env":{"out":"/nix/store/oooo-one-src"},"structuredAttrs":{"outputHash":"sha256-A","urls":["https://example.org/one.tar.gz"]}}},"version":4}
JSON
cat >"$d/shown/bbbb-pkg-1.0.drv.json" <<'JSON'
{"derivations":{"bbbb-pkg-1.0.drv":{"env":{"out":"/nix/store/pppp-pkg-1.0"},"structuredAttrs":{"name":"pkg-1.0"}}},"version":4}
JSON
cat >"$d/shown/cccc-two-vendor.drv.json" <<'JSON'
{"/nix/store/cccc-two-vendor.drv":{"env":{"outputHash":"sha256-B","url":"https://example.org/two.git"}}}
JSON
printf 'this path will be fetched (1.00 MiB download, 4.00 MiB unpacked):\n  /nix/store/dddd-bash-5.3\n' >"$d/cached"
printf 'warning: Git tree is dirty\n' >"$d/noplan"
fetch_sources() { # fetch_sources <plan> [<env assignments>...] -> RC; its output in $d/log, what it built in $d/built
  local plan=$1
  shift
  : >"$d/built"
  (cd "$d" && env PATH="$d/bin:$PATH" DRVS="$d/drvs" DRY="$plan" SHOWN="$d/shown" BUILT="$d/built" "$@" \
    bash "$standard_root/fetch-uncached-sources.sh" >"$d/log" 2>&1)
  RC=$?
}
fetch_sources "$d/plan"
check "exactly the two fixed-output derivations are built, not the package nor what a cache serves" \
  "0 /nix/store/aaaa-one-src.drv^* /nix/store/cccc-two-vendor.drv^*" "$RC $(paste -sd' ' "$d/built")"
check "each source is named with its url, and the count is said" "3" \
  "$(grep -cxE 'fetching one-src from https://example.org/one.tar.gz|fetching two-vendor from https://example.org/two.git|fetched 2 pinned source\(s\) no binary cache holds' "$d/log")"
fetch_sources "$d/cached"
check "a plan that builds nothing exits 0, fetches nothing and says so" "0 0 1" \
  "$RC $(wc -l <"$d/built") $(grep -c '^nothing needed fetching: ' "$d/log")"
fetch_sources "$d/plan" BUILD_RC=1
check "a fetch that fails exits non-zero, after trying every source" "1 2" "$RC $(wc -l <"$d/built")"
fetch_sources "$d/plan" DRY_RC=1
check "a dry run that fails exits non-zero, named, and fetches nothing" "1 1 0" \
  "$RC $(grep -c '^::error::fetch-uncached-sources: the dry run failed' "$d/log") $(wc -l <"$d/built")"
fetch_sources "$d/noplan"
check "a dry run that printed no plan exits non-zero, named, and fetches nothing" "1 1 0" \
  "$RC $(grep -c '^::error::fetch-uncached-sources: the dry run printed no plan' "$d/log") $(wc -l <"$d/built")"
printf '[]\n' >"$d/drvs"
fetch_sources "$d/plan"
check "a flake with no package or check for this system has nothing to fetch, and says so" "0 0 1" \
  "$RC $(wc -l <"$d/built") $(grep -c '^nothing needed fetching: ' "$d/log")"

echo "Test 56c: a failed source fetch is reported as a pinned source that could not be fetched, under its own class"
d="$WORK/t56c"
mkdir -p "$d/std"
printf '#!/usr/bin/env bash\nexit 0\n' >"$d/std/report-failure.sh"
awk '/- name: Report the failure$/ { f = 1 } f && /^ +run: \|$/ { r = 1; next } r && $0 != "" && $0 !~ /^          / { exit } r { sub(/^          /, ""); print }' "$mwf" |
  sed "s#/tmp/#$d/#g" >"$d/report.sh"
reported() { # reported <what the rehearse job ran> -> the sentence the issue opens with
  (cd "$d" && STD="$d/std" PREPARE=success STOPPED='' VERIFY=success HEAL=success HEALED='' KEPT='' \
    FAIL_CLASS=source-not-found REHEARSAL="$1" bash report.sh >/dev/null 2>&1)
  sed -n 3p "$d/issue-head.md"
}
check "a failed source fetch is named as such, and a failed rehearsal of the updater still as the rehearsal" "1 1" \
  "$(reported source-fetch | grep -c '^A pinned source could not be fetched on a runner whose store was not restored\. ') $(reported '' | grep -c '^The rehearsal of an update to the version already pinned failed on a runner whose store was not restored\. ')"
check "the rehearse job hands the report what it ran" "1 1" \
  "$(grep -cxF "      ran: \${{ steps.rehearsal.outputs.ran }}" "$mwf") $(grep -cxF "          REHEARSAL: \${{ needs.rehearse.outputs.ran }}" "$mwf")"
step_class=$(sed -nE "s/.*needs\.rehearse\.outputs\.ran == 'source-fetch' && '([a-z-]+)'.*/\1/p" "$mwf")
printf "error: Cannot build '/nix/store/aaaa-one-src.drv'.\n       Reason: builder failed with exit code 1.\n" >"$d/unknown.log"
printf "error: hash mismatch in fixed-output derivation '/nix/store/aaaa-one-src.drv':\n" >"$d/moved.log"
check "a fetch that failed without a known pattern reads source-not-found, and a moved source still reads as its own class" \
  "source-not-found upstream-rerelease-hash-mismatch" "$(classified "$d/unknown.log" "$step_class") $(classified "$d/moved.log" "$step_class")"

echo "Test 58: a failed Maintenance stays named while the days after it ran only the cadence gate"
d="$WORK/t58"
gate_runs="$standard_root/tests/fixtures/cadence-gate-runs.json"
mkdir -p "$d/bin" "$d/repos/corecycler/.github"
cat >"$d/bin/gh" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
"repo view")
  case "$*" in
  *" --json isArchived --jq .isArchived") echo false ;;
  *)
    echo "gh: Not Found (HTTP 404)" >&2
    exit 1
    ;;
  esac
  ;;
"run list")
  while [ $# -gt 0 ]; do
    [ "$1" = --workflow ] && wf=$2
    shift
  done
  if [ "$wf" = maintenance.yml ]; then
    jq '.runs' "$GATE_RUNS"
  else
    echo '[{"event":"push","status":"completed","conclusion":"success","databaseId":1,"createdAt":"2026-11-27T10:00:00Z"}]'
  fi
  ;;
"api repos/owner/corecycler/actions/runs/"*)
  id=${2#repos/owner/corecycler/actions/runs/}
  jq -r --arg id "${id%%/*}" "{jobs: .jobs[\$id]} | $4" "$GATE_RUNS"
  ;;
*)
  echo "gh: Not Found (HTTP 404)" >&2
  exit 1
  ;;
esac
SH
cat >"$d/bin/date" <<SH
#!/usr/bin/env bash
[ "\$*" = +%s ] || exit 1
echo $(date -u -d 2026-11-27T14:00:00Z +%s)
SH
printf '#!/usr/bin/env bash\nexit 0\n' >"$d/bin/sleep"
chmod +x "$d/bin/gh" "$d/bin/date" "$d/bin/sleep"
git init -q -b main "$d/repos/corecycler"
printf '{"upstream":{"type":"none"}}\n' >"$d/repos/corecycler/.github/update.json"
git -C "$d/repos/corecycler" remote add origin https://github.com/owner/corecycler.git
(cd "$d" && PATH="$d/bin:$PATH" GATE_RUNS="$gate_runs" GH_OWNER=owner PKG_REPOS_DIR="$d/repos" \
  bash "$standard_root/scripts/fleet-audit.sh" --remote --skip-nix corecycler >"$d/log" 2>&1)
check "the audit names the failed refresh, not the gate-only days after it" "1 0" \
  "$(grep -c "^FAIL  corecycler: workflow 'maintenance.yml' latest run on main = failure$" "$d/log") $(grep -c 'green on main' "$d/log")"
sed -n '/^ *script: |$/,$p' "$standard_root/.github/workflows/fleet-watch.yml" | sed '1d; s/^            //' >"$d/sweep.js"
cat >"$d/run.js" <<'JS'
const fs = require('fs');
const fixture = JSON.parse(fs.readFileSync(process.argv[3], 'utf8'));
Date.now = () => Date.parse('2026-11-27T14:00:00Z');
const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
const sweep = new AsyncFunction('github', 'context', fs.readFileSync(process.argv[2], 'utf8'));
const content = (o) => ({ data: { content: Buffer.from(JSON.stringify(o)).toString('base64') } });
const own = { full_name: 'owner/corecycler' };
const written = [];
const github = {
  paginate: async () => [{ name: 'corecycler', full_name: 'owner/corecycler', default_branch: 'main', archived: false }],
  rest: {
    repos: {
      listForUser: () => {},
      getContent: async ({ path }) => content(path === 'flake.lock'
        ? { nodes: { std: { original: { ref: 'release' } } } }
        : { upstream: { type: 'none' } })
    },
    issues: {
      listForRepo: async () => ({ data: [] }),
      create: async ({ body }) => written.push(body),
      update: async ({ body }) => written.push(body),
      createComment: async () => {}
    },
    actions: {
      listWorkflowRuns: async ({ workflow_id }) => ({ data: { workflow_runs: workflow_id === 'maintenance.yml'
        ? fixture.runs.map(x => ({ id: x.databaseId, event: x.event, status: x.status, conclusion: x.conclusion, created_at: x.createdAt, head_repository: own }))
        : [{ id: 1, event: 'push', status: 'completed', conclusion: 'success', created_at: '2026-11-27T10:00:00Z', head_repository: own }] } }),
      listJobsForWorkflowRun: async ({ run_id }) => ({ data: { jobs: fixture.jobs[run_id] } })
    }
  }
};
sweep(github, { repo: { owner: 'owner', repo: 'standard' } }).then(
  () => process.stdout.write(written.join('\n')),
  (e) => {
    console.error(`the sweep stopped: ${e.message}`);
    process.exit(1);
  }
);
JS
node "$d/run.js" "$d/sweep.js" "$gate_runs" >"$d/body" 2>"$d/err"
check "the fleet watch names it too" "0 1" "$? $(grep -c '^- corecycler: maintenance.yml = failure$' "$d/body")"

echo "Test 59: the weekly Maintenance refresh is the one run that saves a Nix store, under the one key rule every run restores"
d="$WORK/t59"
mkdir -p "$d/bin"
store_steps() {
  awk '
    function emit() { printf "%s %s\t%s\t%s\t%s\t%s\n", file, job, key, prefix, save, purge; open = 0 }
    FNR == 1 { if (open) emit(); file = FILENAME; sub(/.*\//, "", file) }
    /^  [a-z][a-z-]*:$/ { if (open) emit(); job = $1; sub(/:$/, "", job) }
    /^      - / && open { emit() }
    /uses: nix-community\/cache-nix-action@/ { open = 1; key = ""; prefix = ""; save = "true"; purge = "false"; next }
    open && sub(/^ +primary-key: /, "") { key = $0 }
    open && sub(/^ +restore-prefixes-first-match: /, "") { prefix = $0 }
    open && sub(/^ +save: /, "") { save = $0 }
    open && sub(/^ +purge: /, "") { purge = $0 }
    END { if (open) emit() }
  ' "$@"
}
steps=$(store_steps "$standard_root"/.github/workflows/package-{ci,update,maintenance}.yml)
printf 'jobs:\n  a:\n    steps:\n      - uses: nix-community/cache-nix-action@x\n        with:\n          primary-key: k-1\n      - uses: nix-community/cache-nix-action@x\n        with:\n          primary-key: k-2\n' >"$d/twin.yml"
check "every Nix store cache step keys and restores by one rule, and the rule tells two rules apart" "3 1 2" \
  "$(wc -l <<<"$steps") $(cut -f2,3 <<<"$steps" | sort -u | wc -l) $(store_steps "$d/twin.yml" | cut -f2 | sort -u | wc -l)"
check "only the Maintenance verify saves a store, on the day the gate names" \
  "package-maintenance.yml verify \${{ needs.gate.outputs.store == 'save' }}" "$(awk -F'\t' '$4 != "false" { print $1 " " $4 }' <<<"$steps")"
check "so a pull request, a push and a tag save none" "false" "$(awk -F'\t' '$1 == "package-ci.yml build" { print $4 }' <<<"$steps")"
check "no cache step deletes a cache itself, since that would need actions: write in every job of its workflow" "" "$(awk -F'\t' '$5 != "false" { print $1 }' <<<"$steps")"
caches_wf="$standard_root/.github/workflows/package-caches.yml"
awk '/^          FAMILIES: \|$/ { f = 1; next } f && !/^            / { exit } f { sub(/^            /, ""); print }' "$caches_wf" >"$d/families"
awk '/^        run: \|$/ { r = 1; next } r && $0 != "" && $0 !~ /^          / { exit } r { sub(/^          /, ""); print }' "$caches_wf" >"$d/trim.sh"
key_rules=$(sed -n -E 's/^ +(primary-key|key): //p' "$standard_root"/.github/workflows/package-*.yml | sed -E 's/\$\{\{[^}]*\}\}/X/g' | sort -u)
families_of() {
  local n=0 family
  while IFS= read -r family; do
    [[ $1 =~ $family ]] && n=$((n + 1))
  done <"$d/families"
  echo "$n"
}
uncovered=""
while IFS= read -r rule; do
  [ "$(families_of "$rule")" = 1 ] || uncovered="$uncovered $rule"
done <<<"$key_rules"
check "every key a workflow saves a cache under belongs to exactly one family the trim knows, and no family is left without one" \
  "2 2 " "$(wc -l <<<"$key_rules") $(wc -l <"$d/families") $uncovered"
cache() { printf '{"id":%s,"ref":"%s","key":"%s","created_at":"%s"}\n' "$1" "$2" "$3" "$4"; }
{
  cache 1 refs/heads/main nix-Linux-X64-aaa 2026-12-06T13:03:24.238768Z
  cache 2 refs/heads/main nix-Linux-X64-bbb 2026-12-13T19:00:07.931812Z
  cache 3 refs/heads/main nix-Linux-X64-ccc 2026-12-20T10:05:31.382198Z
  cache 4 refs/heads/main nix-Linux-ARM64-aaa 2026-12-06T13:03:10.214643Z
  cache 5 refs/heads/main nix-Linux-ARM64-ccc 2026-12-20T10:04:58.309459Z
  cache 6 refs/heads/main update-streak-100 2026-12-22T13:02:08.747192Z
  cache 7 refs/heads/main update-streak-101 2026-12-23T12:46:24.508178Z
  cache 8 refs/heads/main determinatesystem-nix-installer-x86_64-linux-1 2026-12-04T21:17:59.280613Z
  cache 9 refs/heads/main determinatesystem-nix-installer-x86_64-linux-2 2026-12-10T21:17:59.280613Z
  cache 10 refs/heads/other nix-Linux-X64-old 2026-12-01T08:00:00.000000Z
} >"$d/caches"
cat >"$d/bin/gh" <<'SH'
#!/usr/bin/env bash
last=${*: -1}
case " $* " in
*" DELETE "*)
  echo "${last##*/}" >>"$GH_DELETED"
  [ "${last##*/}" != "${GH_REFUSES:-}" ]
  ;;
*)
  [ -r "$GH_CACHES" ] && cat "$GH_CACHES"
  ;;
esac
SH
chmod +x "$d/bin/gh"
trim() {
  : >"$d/deleted"
  PATH="$d/bin:$PATH" GITHUB_REPOSITORY=o/r GH_TOKEN=t GH_CACHES=$1 GH_DELETED="$d/deleted" GH_REFUSES=${2:-} \
    FAMILIES=$(cat "$d/families") bash "$d/trim.sh" >"$d/trim.out" 2>&1
  printf '%s %s' "$?" "$(sort -n "$d/deleted" | tr '\n' ' ')"
}
check "the trim deletes every cache but the newest of each family and ref, and leaves a cache of no family alone" "0 1 2 4 6 " "$(trim "$d/caches")"
check "and says what it kept and what it deleted" "4 4" \
  "$(grep -c '^kept ' "$d/trim.out") $(grep -c '^deleted ' "$d/trim.out")"
check "a delete the forge refuses fails the trim, after every other one was tried" "1 1 2 4 6 " "$(trim "$d/caches" 2)"
: >"$d/none"
check "a repo with no cache is not a failure" "0 " "$(trim "$d/none")"
check "a cache list that cannot be read fails the trim and deletes nothing" "1 " "$(trim "$d/absent" | sed 's/^[1-9][0-9]* /1 /')"
holders=$(grep -l 'actions: write' "$standard_root"/.github/workflows/*.yml "$standard_root"/callers/*.yml | sed "s|^$standard_root/||" | LC_ALL=C sort | tr '\n' ' ')
check "actions: write is held by the trim and by the two Maintenance callers, and by no other workflow" \
  ".github/workflows/maintenance.yml .github/workflows/package-caches.yml callers/maintenance.yml " "$holders"
jobs_with() {
  awk -v want="$2" '/^  [a-z][a-z-]*:$/ { job = $1; sub(/:$/, "", job) } index($0, want) { print job }' "$1" | sort -u | tr '\n' ' '
}
for caller in callers/maintenance.yml .github/workflows/maintenance.yml; do
  check "in $caller one job holds it: the one that calls the trim after a refresh the gate let run, also a failed one" "caches caches caches " \
    "$(jobs_with "$standard_root/$caller" 'actions: write')$(jobs_with "$standard_root/$caller" '/package-caches.yml')$(jobs_with "$standard_root/$caller" "if: \${{ !cancelled() && needs.maintenance.outputs.run == 'yes' }}")"
done
check "the refresh hands its gate's verdict to the caller" "1" \
  "$(grep -c "^        value: \${{ jobs.gate.outputs.run }}$" "$standard_root/.github/workflows/package-maintenance.yml")"
awk '/- name: Apply the repository.s cadence$/ { f = 1 } f && /^ +run: \|$/ { r = 1; next } r && $0 != "" && $0 !~ /^          / { exit } r { sub(/^          /, ""); print }' \
  "$standard_root/.github/workflows/package-maintenance.yml" >"$d/gate.sh"
cat >"$d/bin/date" <<'SH'
#!/usr/bin/env bash
echo "$DOW"
SH
chmod +x "$d/bin/date"
gate() {
  : >"$d/out"
  PATH="$d/bin:$PATH" DOW=$1 CADENCE=$2 EVENT=$3 GITHUB_REF_NAME=main DEFAULT_BRANCH=main GITHUB_OUTPUT="$d/out" bash "$d/gate.sh" >/dev/null
  printf '%s %s' "$?" "$(tr '\n' ' ' <"$d/out")"
}
check "a daily refresh on a weekday runs and restores the store" "0 run=yes store=restore " "$(gate 3 daily schedule)"
check "the Sunday refresh saves it" "0 run=yes store=save " "$(gate 7 daily schedule)"
check "a refresh dispatched on a weekday saves none" "0 run=yes store=restore " "$(gate 2 weekly workflow_dispatch)"

echo "Test 60: a line printed by a check that passed never names the class of the check that failed"
d="$WORK/t60"
mkdir -p "$d"
with_escapes >"$d/real.log" <<'LOG'
=== log-ubuntu-24.04-arm
^[[2mstd-detect-fixtures>^[[0m ^[[35;1mwarning:^[[0m unknown setting 'lazy-trees'^[[0m
^[[2mstd-detect-fixtures>^[[0m original builder: main.cpp:2:11: note: Null pointer dereference
^[[2mstd-detect-fixtures>^[[0m original builder: main.cpp:2:11: error: Null pointer dereference: pointer [ctunullpointer]
^[[2mstd-devshell-pins-before-hooks>^[[0m no Makefile or custom installCheckPhase, doing nothing
^[[2mstd-devshell-pins-before-hooks>^[[0m ^[[31;1merror:^[[0m Cannot build '^[[35;1m/nix/store/a92arlnn39dsms60qi2zcxkrzarrzdpm-std-devshell-pins-before-hooks.drv^[[0m'.^[[0m
^[[2mstd-devshell-pins-before-hooks>^[[0m        Reason: ^[[31;1mbuilder failed with exit code 1^[[0m.^[[0m
^[[2mstd-devshell-pins-before-hooks>^[[0m        Output paths:
^[[2mstd-devshell-pins-before-hooks>^[[0m          ^[[35;1m/nix/store/lwiy2nk3s5852pgvmgpgbbk99dm7mjnq-std-devshell-pins-before-hooks^[[0m^[[0m
WARNING:nix_fast_build.build:build std-devshell-pins-before-hooks exited with 1 (attempt 1/1)
ERROR:nix_fast_build:BUILD: 29 successes, 1 failures
ERROR:nix_fast_build:Failed attributes: .#checks.aarch64-linux.std-devshell-pins-before-hooks
LOG
classify_into() { # classify_into <log>
  : >"$d/out.env"
  GITHUB_OUTPUT="$d/out.env" bash "$standard_root/classify-build-failure.sh" "$1" build-error >"$d/clog" 2>&1
}
classify_into "$d/real.log"
check "the failed check is check-error, though a fixture that passed printed a compiler error" "check-error" "$(get "$d" class)"
check "and a check that died without a word has no line quoted for it" "" "$(get "$d" evidence)"
awk '{ print } /Output paths:/ { getline; print; print "^[[2mstd-devshell-pins-before-hooks>^[[0m        Last 1 log lines:"; print "^[[2mstd-devshell-pins-before-hooks>^[[0m        > mkDevShell runs prek-shimful-0.5.10 before devStateHook has pinned its home, so it writes the real home" }' "$d/real.log" | with_escapes >"$d/said.log"
classify_into "$d/said.log"
check "a check that says why it failed has that line quoted, not a line of a build before it" \
  "> mkDevShell runs prek-shimful-0.5.10 before devStateHook has pinned its home, so it writes the real home" "$(get "$d" evidence)"

echo "Test 61: the roll and the audit read a hook as live by the program it runs and the config it names, whatever the tool"
d="$WORK/t61"
mkdir -p "$d/programs/bin" "$d/repos"
for program in bash python3.14 pre-commit prek; do
  printf '#!/bin/sh\n' >"$d/programs/bin/$program"
  chmod +x "$d/programs/bin/$program"
done
present=$(nix-store --add "$d/programs")
check "the stand-in programs are in the store" "0" "$?"
gone=/nix/store/00000000000000000000000000000000-programs
cat >"$d/pre-commit.hook" <<'HOOK'
#!/nix/store/xl3n26zm1kv1zhj3mma2x929f4sx3dlh-bash-5.3p20/bin/bash
# File generated by pre-commit: https://pre-commit.com
# ID: 138fd403232d2ddd5efb44317e38bf03

# start templated
INSTALL_PYTHON=/nix/store/9zyabiswyisqky2gd1d3z1ig5rm7dd94-python3-3.14.10/bin/python3.14
ARGS=(hook-impl --config=.pre-commit-config.yaml --hook-type=pre-commit)
# end templated

HERE="$(cd "$(dirname "$0")" && pwd)"
ARGS+=(--hook-dir "$HERE" -- "$@")

exec /nix/store/34vq37n34i71lkqrkmbsidkv9b1mc8ii-pre-commit-4.7.0/bin/pre-commit "${ARGS[@]}"
HOOK
cat >"$d/prek.hook" <<'HOOK'
#!/bin/sh
# File generated by prek: https://github.com/j178/prek
# ID: 182c10f181da4464a3eec51b83331688

HERE="$(cd "$(dirname "$0")" && pwd)"
PREK="/nix/store/y950210rhfi28jkcg4hjx3f6rab755xp-prek-0.5.10/bin/prek"

# Check if the full path to prek is executable, otherwise fallback to PATH
if [ ! -x "$PREK" ]; then
    PREK="prek"
fi

exec "$PREK" hook-impl --hook-dir "$HERE" --script-version 4 --hook-type=pre-commit --config=".pre-commit-config.yaml" -- "$@"
HOOK
printf 'repos: []\n' >"$d/config.yaml"
clone() {
  git init -q "$d/repos/$1"
  sed -E "s#/nix/store/[a-z0-9]{32}-[^/]+#$3#g" "$d/$2.hook" >"$d/repos/$1/.git/hooks/pre-commit"
  chmod +x "$d/repos/$1/.git/hooks/pre-commit"
  ln -s "$d/$4" "$d/repos/$1/.pre-commit-config.yaml"
}
clone old-present pre-commit "$present" config.yaml
clone old-gone pre-commit "$gone" config.yaml
clone new-present prek "$present" config.yaml
clone new-gone prek "$gone" config.yaml
clone old-unlinked pre-commit "$present" collected.yaml
clone new-unlinked prek "$present" collected.yaml
git init -q "$d/repos/hookless"
ln -s "$d/config.yaml" "$d/repos/hookless/.pre-commit-config.yaml"
registered() {
  git init -q "$d/repos/$1"
  git -C "$d/repos/$1" config hook.prek-managed-pre-commit.event pre-commit
  git -C "$d/repos/$1" config hook.prek-managed-pre-commit.command \
    "PREK=$2/bin/prek; [ -x \$PREK ] || PREK=prek; exec \$PREK hook-impl --hook-type=pre-commit --config=.pre-commit-config.yaml --"
  ln -s "$d/$3" "$d/repos/$1/.pre-commit-config.yaml"
}
registered config-present "$present" config.yaml
registered config-gone "$gone" config.yaml
registered config-unlinked "$present" collected.yaml
registered config-off "$present" config.yaml
git -C "$d/repos/config-off" config hook.prek-managed-pre-commit.enabled false
roll_reads() {
  (
    STD=$standard_root
    eval "$(sed -n '/^hook_live() {$/,/^}$/p' "$standard_root/scripts/fleet-roll.sh")"
    for repo in "$@"; do
      if hook_live "$d/repos/$repo" >>"$d/roll.out"; then printf 'live '; else printf 'dead '; fi
    done
  )
}
audit_reads() {
  for repo in "$@"; do
    (cd "$d" && PKG_REPOS_DIR="$d/repos" bash "$standard_root/scripts/fleet-audit.sh" --local --skip-nix "$repo" >"$d/$repo.audit" 2>&1)
    case $(sed -n '/^== local pre-commit hooks are live ==$/,/^== /p' "$d/$repo.audit") in
    *FAIL*) printf 'dead ' ;;
    *ok*) printf 'live ' ;;
    *) printf 'unread ' ;;
    esac
  done
}
check "the roll reads each tool's hook live while its program is in the store and dead once it is gone" \
  "live dead live dead " "$(roll_reads old-present old-gone new-present new-gone)"
check "and so does the audit" "live dead live dead " "$(audit_reads old-present old-gone new-present new-gone)"
check "the roll reads a hook whose config no longer resolves as dead, whatever the tool, and a clone with no hook too" \
  "dead dead dead " "$(roll_reads old-unlinked new-unlinked hookless)"
check "and so does the audit" "dead dead dead " "$(audit_reads old-unlinked new-unlinked hookless)"
check "the roll reads a hook registered in git's config the same way: live, and dead once its program is gone, its config no longer resolves or it is switched off" \
  "live dead dead dead " "$(roll_reads config-present config-gone config-unlinked config-off)"
check "and so does the audit" "live dead dead dead " "$(audit_reads config-present config-gone config-unlinked config-off)"
echo "Test 62: a run names the gap between the standard its workflow runs at and the one its lock pins"
d="$WORK/t62"
mkdir -p "$d"
lock_pinning() {
  printf '{"nodes":{"root":{"inputs":{%s}},"std":{"locked":{"rev":"%s"}}},"root":"root"}\n' "$1" "$2"
}
lock_pinning '"std":"std"' 1111111 >"$d/trailing.lock"
lock_pinning '"std":"std"' 2222222 >"$d/level.lock"
lock_pinning '"nixpkgs":"nixpkgs"' 1111111 >"$d/no-std.lock"
check "a lock that pins another commit is named with both commits" \
  "::notice title=The workflow and the lock are at different commits of the standard::the workflow and its scripts run at 2222222; flake.lock pins 1111111 for the checks, hooks and lib until a lock refresh passes" \
  "$(bash "$standard_root/name-standard-gap.sh" "$d/trailing.lock" 2222222 2>&1)"
check "a lock that pins the running commit says nothing" "" "$(bash "$standard_root/name-standard-gap.sh" "$d/level.lock" 2222222 2>&1)"
check "a flake with no std input says nothing" "" "$(bash "$standard_root/name-standard-gap.sh" "$d/no-std.lock" 2222222 2>&1)"
(bash "$standard_root/name-standard-gap.sh" "$d/absent.lock" 2222222 >/dev/null 2>&1)
check "a lock that cannot be read fails the step" "1" "$((0 < $?))"

echo "Test 63: a build names the runner it ran on, and a failure report carries that line for each system"
d="$WORK/t63"
mkdir -p "$d/bin"
printf '#!/usr/bin/env bash\nexit 0\n' >"$d/bin/nix"
printf '#!/usr/bin/env bash\necho 4\n' >"$d/bin/nproc"
chmod +x "$d/bin/nix" "$d/bin/nproc"
printf 'MemTotal:       16384000 kB\nMemAvailable:    8192000 kB\n' >"$d/meminfo"
printf 'processor\t: 0\nmodel name\t: Example CPU 9000 8-Core\nprocessor\t: 1\nmodel name\t: Example CPU 9000 8-Core\n' >"$d/cpuinfo-named"
printf 'processor\t: 0\nCPU implementer\t: 0x41\nCPU part\t: 0xd49\n' >"$d/cpuinfo-coded"
runner_line() { # runner_line <cpuinfo> [VAR=value]...
  local cpuinfo=$1
  shift
  (cd "$d" && env -u ImageOS -u ImageVersion "$@" PATH="$d/bin:$PATH" MEMINFO="$d/meminfo" CPUINFO="$cpuinfo" \
    bash "$standard_root/build-checks.sh" x86_64-linux 2>&1) | grep '^build-checks: runner '
}
check "a build on a hosted runner names its CPU, cores, memory and image" \
  "build-checks: runner Example CPU 9000 8-Core, 4 core(s), 8000 MiB available, image ubuntu24 20260101.1.0" \
  "$(runner_line "$d/cpuinfo-named" ImageOS=ubuntu24 ImageVersion=20260101.1.0)"
check "a build outside a hosted runner names no image" \
  "build-checks: runner Example CPU 9000 8-Core, 4 core(s), 8000 MiB available" "$(runner_line "$d/cpuinfo-named")"
check "a CPU the kernel gives no model name for is named by its implementer and part" \
  "build-checks: runner implementer 0x41 part 0xd49, 4 core(s), 8000 MiB available" "$(runner_line "$d/cpuinfo-coded")"
report_fixture "$d/report" '[]'
cat >"$d/report/build.log" <<'LOG'
=== log-ubuntu-latest
build-checks: runner Example CPU 9000 8-Core, 4 core(s), 8000 MiB available, image ubuntu24 20260101.1.0
building x
error: builder for x failed
=== log-ubuntu-24.04-arm
build-checks: runner implementer 0x41 part 0xd49, 4 core(s), 8000 MiB available, image ubuntu24 20260101.1.0
build-checks: runner implementer 0x41 part 0xd49, 4 core(s), 8000 MiB available, image ubuntu24 20260101.1.0
LOG
run_report "$d/report" "Update x 1 -> 2: build-error"
check "the report names each system's runner once, under its own heading" \
  "### Runner|- ubuntu-latest: Example CPU 9000 8-Core, 4 core(s), 8000 MiB available, image ubuntu24 20260101.1.0|- ubuntu-24.04-arm: implementer 0x41 part 0xd49, 4 core(s), 8000 MiB available, image ubuntu24 20260101.1.0|" \
  "$(sed -n '/^### Runner$/,/^### \|^<details/p' "$d/report/body.md" | grep -E '^(### Runner|- )' | tr '\n' '|')"
report_fixture "$d/plain" '[]'
run_report "$d/plain" "Update x 1 -> 2: build-error"
check "a log that names no runner gets no runner section" "0" "$(grep -c '^### Runner$' "$d/plain/body.md")"

echo "Test 64: std-home-proof gives the shell an empty TMPDIR of its own and names what it left there beside Nix's own folders"
d="$WORK/t64"
mkdir -p "$d/bin" "$d/inherited" "$d/repo"
proof="$(nix build --no-link --print-out-paths "$standard_root#std-home-proof" 2>"$d/build.log")/bin/std-home-proof"
check "std-home-proof builds" "yes" "$([ -x "$proof" ] && echo yes || echo no)"
cat >"$d/bin/nix" <<'SH'
#!/usr/bin/env bash
case "$*" in
*currentSystem*) printf 'x86_64-linux' ;;
develop*)
  t="${TMPDIR:-${0%/bin/nix}/inherited}"
  mkdir -p "$t/nix-develop-1-0" "$t/nix-shell.AbCdEf"
  : >"$t/nix-develop-1-0/.attrs.sh"
  ln -sfn "${0%/bin/nix}/hooks.yaml" .pre-commit-config.yaml
  if [ -e "${0%/bin/nix}/stray" ]; then : >"$t/left-by-the-shell"; fi
  ;;
esac
SH
chmod +x "$d/bin/nix"
cat >"$d/hooks.yaml" <<'YAML'
repos:
  - repo: local
    hooks:
      - id: nothing
        name: nothing
        entry: "true"
        language: system
        pass_filenames: false
        always_run: true
YAML
printf 'use flake\n' >"$d/repo/.envrc"
git -C "$d/repo" init -q
git -C "$d/repo" add .envrc
git -C "$d/repo" -c user.name=t -c user.email=t@localhost commit -q -m fixture
prove() {
  (cd "$d/repo" && PATH="$d/bin:$PATH" "$proof") >"$d/$1.log" 2>&1
}
prove clean
check "a shell that leaves only Nix's own nix-develop-* and nix-shell.* folders passes" "0" "$?"
check "and Nix made them in a TMPDIR the proof gave the shell, not in the one it inherited" "" "$(ls -A "$d/inherited")"
: >"$d/stray"
prove stray
check "a shell that leaves anything else in that TMPDIR fails" "1" "$?"
check "and the failure names what it left" "1" "$(grep -c '^\./left-by-the-shell$' "$d/stray.log")"
check "and names none of Nix's own folders" "0" "$(grep -c '^\./nix-' "$d/stray.log")"

echo "Test 65: devStateHook points TMPDIR, TMP, TEMP and TEMPDIR at one short folder linked from .devshell/tmp, and leaves a real .devshell/tmp folder alone"
d="$WORK/t65"
mkdir -p "$d/run" "$d/outer" "$d/elsewhere" "$d/repo"
git -C "$d/repo" init -q
hook=$(nix eval --raw --file "$standard_root/lib.nix" devStateHook)
state="$(git -C "$d/repo" rev-parse --show-toplevel)/.devshell"
want="$d/run/d$(printf '%s' "$state" | sha256sum | cut -c1-6)"
cat >"$d/enter.sh" <<'SH'
eval "$HOOK"
printf '%s|%s|%s|%s|%s\n' "${DEVSHELL_TMP-unset}" "$TMPDIR" "$TMP" "$TEMP" "$TEMPDIR"
SH
enter() {
  (cd "$d/repo" && env HOOK="$hook" XDG_RUNTIME_DIR="$d/run" TMPDIR="$d/outer" TMP="$d/outer" TEMP="$d/outer" TEMPDIR="$d/outer" \
    bash "$d/enter.sh") 2>"$d/$1.err"
}
check "DEVSHELL_TMP and the four temp variables name one folder under the runtime dir" "$want|$want|$want|$want|$want" "$(enter first)"
check "the folder exists" "yes" "$([ -d "$want" ] && echo yes || echo no)"
check ".devshell/tmp links to it" "$want" "$(readlink "$state/tmp")"
ln -sfn "$d/elsewhere" "$state/tmp"
enter again >/dev/null
check "a link that points elsewhere is replaced" "$want" "$(readlink "$state/tmp")"
check "and nothing lands in the folder it pointed at" "" "$(ls -A "$d/elsewhere")"
rm "$state/tmp"
mkdir "$state/tmp"
: >"$state/tmp/kept"
check "a real .devshell/tmp folder leaves every temp variable as it was" "unset|$d/outer|$d/outer|$d/outer|$d/outer" "$(enter refused)"
check "and what it holds is untouched" "kept" "$(ls -A "$state/tmp")"
check "and the hook names it once, in one line" "1|1" "$(grep -cF "$state/tmp" "$d/refused.err")|$(wc -l <"$d/refused.err")"

echo "Test 66: the canonical .envrc sets TMPDIR, TMP, TEMP and TEMPDIR again after nix-direnv puts the caller's back, and only where the hook linked the folder"
d="$WORK/t66"
mkdir -p "$d/run" "$d/outer" "$d/repo"
git -C "$d/repo" init -q
state="$(git -C "$d/repo" rev-parse --show-toplevel)/.devshell"
want="$d/run/d$(printf '%s' "$state" | sha256sum | cut -c1-6)"
cat >"$d/load.sh" <<'SH'
use() {
  local saved=("$TMPDIR" "$TMP" "$TEMP" "$TEMPDIR")
  eval "$HOOK"
  export TMPDIR="${saved[0]}" TMP="${saved[1]}" TEMP="${saved[2]}" TEMPDIR="${saved[3]}"
}
. "$ENVRC"
printf '%s|%s|%s|%s\n' "$TMPDIR" "$TMP" "$TEMP" "$TEMPDIR"
SH
load() {
  (cd "$d/repo" && env HOOK="$hook" ENVRC="$standard_root/.envrc" XDG_RUNTIME_DIR="$d/run" TMPDIR="$d/outer" TMP="$d/outer" TEMP="$d/outer" TEMPDIR="$d/outer" \
    bash "$d/load.sh") 2>"$d/$1.err"
}
check "under direnv the four temp variables name the folder the hook linked" "$want|$want|$want|$want" "$(load linked)"
rm "$state/tmp"
mkdir "$state/tmp"
check "and with a real .devshell/tmp folder they stay the caller's" "$d/outer|$d/outer|$d/outer|$d/outer" "$(load refused)"

echo "Test 67: devStateHook pins rumdl's cache, coverage's data file and pytest's cache into .devshell, pytest's through a repo path with a space and after the options the caller set"
d="$WORK/t67"
repo="$d/with space/repo"
mkdir -p "$d/run" "$repo"
git -C "$repo" init -q
printf 'def test_one():\n    pass\n' >"$repo/test_one.py"
state="$(git -C "$repo" rev-parse --show-toplevel)/.devshell"
pytest_bin="$(nix build --no-link --print-out-paths --inputs-from "$standard_root" nixpkgs#python3Packages.pytest 2>"$d/build.log")/bin/pytest"
check "pytest builds" "yes" "$([ -x "$pytest_bin" ] && echo yes || echo no)"
cat >"$d/enter.sh" <<'SH'
eval "$HOOK"
printf '%s|%s|%s\n' "${RUMDL_CACHE_DIR-unset}" "${COVERAGE_FILE-unset}" "$PYTEST_ADDOPTS"
"$PYTEST" -q >"$LOG" 2>&1
SH
(cd "$repo" && env HOOK="$hook" PYTEST="$pytest_bin" LOG="$d/pytest.log" XDG_RUNTIME_DIR="$d/run" PYTEST_ADDOPTS="--junitxml=report.xml" \
  bash "$d/enter.sh") >"$d/entered" 2>"$d/entered.err"
IFS='|' read -r rumdl_cache coverage_file pytest_addopts <"$d/entered"
check "rumdl's cache is in .devshell" "$state/rumdl" "$rumdl_cache"
check "coverage's data file is in .devshell" "$state/coverage" "$coverage_file"
check "pytest's options keep the caller's first" "--junitxml=report.xml" "${pytest_addopts%% *}"
check "pytest ran with them" "yes" "$(grep -q '1 passed' "$d/pytest.log" && echo yes || echo no)"
check "and kept the option the caller set" "yes" "$([ -f "$repo/report.xml" ] && echo yes || echo no)"
check "and wrote its cache into .devshell" "yes" "$([ -f "$state/pytest/CACHEDIR.TAG" ] && echo yes || echo no)"
check "and none at the top of the repo" "no" "$([ -e "$repo/.pytest_cache" ] && echo yes || echo no)"

echo "Test 68: std-home-proof names what the shell left in its runtime dir beside the hook's temp folder, and what it left untracked or ignored in the clone beside .devshell/ and .pre-commit-config.yaml"
d="$WORK/t68"
mkdir -p "$d/bin" "$d/repo"
cat >"$d/bin/nix" <<'SH'
#!/usr/bin/env bash
case "$*" in
*currentSystem*) printf 'x86_64-linux' ;;
develop*)
  mkdir -p "$XDG_RUNTIME_DIR/d0a1b2c/made-by-a-test" .devshell
  ln -sfnT "$XDG_RUNTIME_DIR/d0a1b2c" .devshell/tmp
  ln -sfn "${0%/bin/nix}/hooks.yaml" .pre-commit-config.yaml
  if [ -e "${0%/bin/nix}/in-run" ]; then : >"$XDG_RUNTIME_DIR/left-in-run"; fi
  if [ -e "${0%/bin/nix}/in-clone" ]; then mkdir -p .ruff_cache && : >.ruff_cache/x && : >scratch.txt; fi
  ;;
esac
SH
chmod +x "$d/bin/nix"
cat >"$d/hooks.yaml" <<'YAML'
repos:
  - repo: local
    hooks:
      - id: nothing
        name: nothing
        entry: "true"
        language: system
        pass_filenames: false
        always_run: true
YAML
printf 'use flake\n' >"$d/repo/.envrc"
printf '.devshell/\n.pre-commit-config.yaml\n.ruff_cache/\n' >"$d/repo/.gitignore"
git -C "$d/repo" init -q
git -C "$d/repo" add .envrc .gitignore
git -C "$d/repo" -c user.name=t -c user.email=t@localhost commit -q -m fixture
leave() {
  (cd "$d/repo" && PATH="$d/bin:$PATH" "$proof") >"$d/$1.log" 2>&1
}
leave clean
check "a shell that leaves only the hook's temp folder in the runtime dir, and only .devshell/ and .pre-commit-config.yaml in the clone, passes" "0" "$?"
: >"$d/in-run"
leave run
check "a shell that leaves anything else in its runtime dir fails" "1" "$?"
check "and the failure names what it left" "1" "$(grep -c '^\./left-in-run$' "$d/run.log")"
check "and nothing in the hook's temp folder" "0" "$(grep -c '^\./d0a1b2c' "$d/run.log")"
rm "$d/in-run"
: >"$d/in-clone"
leave clone
check "a shell that leaves an untracked or an ignored entry in the clone fails" "1" "$?"
check "and the failure names each" "1 1" "$(grep -cx 'scratch\.txt' "$d/clone.log") $(grep -cx '\.ruff_cache/' "$d/clone.log")"
check "and neither .devshell/ nor .pre-commit-config.yaml" "0" "$(grep -cxE '\.devshell/|\.pre-commit-config\.yaml' "$d/clone.log")"

echo "Test 69: sync-meta, update.sh, check-commit-message and check-nix-blocks remove what they make under TMPDIR on every exit path, and heal-overlays without GITHUB_OUTPUT writes its outputs to stdout"
d="$WORK/t69"
mkdir -p "$d/bin" "$d/repos/plain/.github" "$d/update/.github" "$d/docs" "$d/healless"
for job in meta nix-update suite scanner blocks; do mkdir -p "$d/tmp/$job"; done
left_in() { find "$d/tmp/$1" -mindepth 1 -printf '%P\n'; }
cat >"$d/bin/gh" <<'SH'
#!/usr/bin/env bash
readlink "/proc/$$/fd/2" >>"$STREAMS_AT"
echo "gh: the query failed" >&2
exit 1
SH
cat >"$d/bin/killing-scanner" <<'SH'
#!/usr/bin/env bash
kill -TERM "$PPID"
SH
cp "$d/bin/killing-scanner" "$BIN/fake-nix-update-killed"
chmod +x "$d/bin/gh" "$d/bin/killing-scanner" "$BIN/fake-nix-update-killed"
git -C "$d/repos/plain" init -q
git -C "$d/repos/plain" remote add origin https://github.com/owner/plain.git
printf '{"description":"Plain packaged for NixOS","topics":["nix"]}\n' >"$d/repos/plain/.github/update.json"
(TMPDIR="$d/tmp/meta" STREAMS_AT="$d/streams" PATH="$d/bin:$PATH" PKG_REPOS_DIR="$d/repos" bash "$standard_root/sync-meta.sh" --check plain >"$d/meta.log" 2>&1)
check "sync-meta names the error gh gave" "1" "$(grep -c '^ERROR  plain: could not query GitHub metadata: gh: the query failed$' "$d/meta.log")"
check "from a file under the TMPDIR it was given" "1" "$(grep -c "^$(cd "$d/tmp/meta" && pwd -P)/" "$d/streams")"
check "and leaves nothing there" "" "$(left_in meta)"
cp "$WORK/t16/.github/update.json" "$d/update/.github/update.json"
printf '{\n  version = "1.0.0";\n  hash = "sha256-old";\n}\n' >"$d/update/package.nix"
TMPDIR="$d/tmp/nix-update" NIX_UPDATE="fake-nix-update-killed" run_update "$d/update" 2>>"$d/stopped.err"
check "update.sh stopped while nix-update ran" "143" "$RC"
check "and left nothing under TMPDIR" "" "$(left_in nix-update)"
printf '{\n  version = "1.0.0";\n  hash = "sha256-old";\n}\n' >"$d/update/package.nix"
TMPDIR="$d/tmp/suite" STUB_CHECKS_KILL=1 NIX_UPDATE="fake-nix-update" run_update "$d/update" 2>>"$d/stopped.err"
check "update.sh stopped while its check suite ran" "143" "$RC"
check "and left nothing under TMPDIR" "" "$(left_in suite)"
printf 'fix(update): keep the lock\n\nThe lock moved.\n\nTest: tests/run.sh\nCause: a race\n' >"$d/message"
(cd "$d" && TMPDIR="$d/tmp/scanner" SECRET_SCANNER="$d/bin/killing-scanner" bash "$CHECKER" "$d/message" >"$d/message.log" 2>&1) 2>>"$d/stopped.err"
check "check-commit-message stopped while its secret scanner ran" "143" "$?"
check "and left nothing under TMPDIR" "" "$(left_in scanner)"
cat >"$d/docs/README.md" <<'MD'
# Doc

```nix
{ a = 1; }
```
MD
gawk_bin="$(nix build --no-link --print-out-paths --inputs-from "$standard_root" 'nixpkgs#gawk^out' 2>"$d/gawk.log")/bin"
(cd "$d/docs" && TMPDIR="$d/tmp/blocks" PATH="$gawk_bin:$PATH" bash "$standard_root/scripts/check-nix-blocks.sh" >"$d/blocks.log" 2>&1)
check "check-nix-blocks passes a block that parses" "0" "$?"
check "and leaves nothing under TMPDIR" "" "$(left_in blocks)"
(cd "$d/healless" && env -u GITHUB_OUTPUT bash "$HEAL" 2>&1 | cat >"$d/heal.log")
check "heal-overlays without GITHUB_OUTPUT, piped as the maintenance workflow pipes it, exits 0 where there is nothing to heal" "0" "$?"
check "and writes its outputs to stdout" "1 1" "$(grep -cx 'kept=' "$d/heal.log") $(grep -cx 'healed=' "$d/heal.log")"

echo "Test 70: fleet-audit names what a clone holds untracked or ignored at any depth beside .devshell/, the names the canonical .gitignore enforces and the ones the repo declares as generated, and each worktree outside its .devshell/"
d="$WORK/t70"
mkdir -p "$d/repos"
fresh_clone() {
  git init -q -b main "$d/repos/$1"
  cp "$standard_root/.gitignore" "$d/repos/$1/.gitignore"
  mkdir -p "$d/repos/$1/src" "$d/repos/$1/crates/a"
  : >"$d/repos/$1/src/a.py"
  : >"$d/repos/$1/crates/a/lib.rs"
  if [ -n "${2:-}" ]; then
    mkdir -p "$d/repos/$1/.github"
    printf '%s\n' "$2" >"$d/repos/$1/.github/update.json"
  fi
  git -C "$d/repos/$1" add -A
  git -C "$d/repos/$1" -c user.name=t -c user.email=t@t commit -qm base
}
fresh_clone tidy
fresh_clone littered
fresh_clone declared '{"package":"d","upstream":{"type":"none"},"generated":["runs/","node_modules/","subprojects/",".qmlls.ini"]}'
fresh_clone half '{"package":"h","upstream":{"type":"none"},"generated":["runs/"]}'
fresh_clone unreadable '{"package":"u","upstream":{"type":"none"},"generated":"runs/"}'
for entry in tidy/.devshell/work littered/.devshell/work littered/.direnv littered/.ruff_cache littered/scratch littered/runs/1 littered/node_modules littered/src/__pycache__ \
  declared/runs/1 declared/node_modules declared/crates/a/subprojects/dep half/runs/1 half/scratch unreadable/runs/1; do
  mkdir -p "$d/repos/$entry"
  : >"$d/repos/$entry/kept"
done
: >"$d/repos/littered/src/out.log"
: >"$d/repos/declared/crates/a/.qmlls.ini"
ln -s /nix/store "$d/repos/littered/result"
ln -s /dev/null "$d/repos/littered/.pre-commit-config.yaml"
git -C "$d/repos/littered" worktree add -q --detach "$d/repos/littered/.devshell/work/inside"
git -C "$d/repos/littered" worktree add -q --detach "$d/outside"
outside=$(cd "$d/outside" && pwd -P)
anchored() {
  (cd "$d" && PKG_REPOS_DIR="$d/repos" bash "$standard_root/scripts/fleet-audit.sh" --local --skip-nix "$1" >"$d/$1.audit" 2>&1)
  sed -n '/^== local clones keep what their tools make under .devshell\/ ==$/,/^== /p' "$d/$1.audit"
}
named="untracked or ignored outside .devshell/, beside the names the standard's .gitignore enforces and the ones .github/update.json declares as generated:"
anchored littered >"$d/littered.section"
check "an entry outside .devshell/ that the canonical .gitignore does not enforce is named, ignored or not, at the top and below it" "1" \
  "$(grep -cxF "FAIL  littered: $named runs/ scratch/ src/out.log .ruff_cache/ node_modules/ src/__pycache__/" "$d/littered.section")"
check "a worktree outside .devshell/ is named, and one inside it is not" "1 0" \
  "$(grep -cxF "FAIL  littered: worktree(s) outside .devshell/: $outside" "$d/littered.section") $(grep -c 'work/inside' "$d/littered.section")"
: >"$d/repos/tidy/CLAUDE.local.md"
anchored tidy >"$d/tidy.section"
check "a clone with nothing outside .devshell/ and the enforced names, and no worktree outside it, is not named" "0 1" \
  "$(grep -c '^FAIL' "$d/tidy.section") $(grep -c '^ok    tidy: ' "$d/tidy.section")"
anchored declared >"$d/declared.section"
check "a name the repo declares as generated is not named, at the top or below it" "0 1" \
  "$(grep -c '^FAIL' "$d/declared.section") $(grep -c '^ok    declared: ' "$d/declared.section")"
anchored half >"$d/half.section"
check "beside a declared name, one the repo does not declare is still named" "1" "$(grep -cxF "FAIL  half: $named scratch/" "$d/half.section")"
anchored unreadable >"$d/unreadable.section"
check "a generated field that is no list is said, and nothing of that clone passes" "1 0" \
  "$(grep -cxF 'FAIL  unreadable: could not read the names .github/update.json declares as generated' "$d/unreadable.section") $(grep -c '^ok    unreadable: ' "$d/unreadable.section")"
check "the schema holds generated to a list of patterns, and a config with the field is among those CI holds to the schema" "array string 1 true runs/" \
  "$(jq -r '.properties.generated | "\(.type) \(.items.type) \(.minItems) \(.uniqueItems)"' "$standard_root/update.schema.json") $(jq -r '.generated[0]' "$standard_root/tests/configs/generated.json" 2>&1)"

echo "Test 71: the head every repo carries names .devshell/work/ as the one scratch place, the standard's own CONTRIBUTING.md begins with that head, and the dev state page names it too"
head_bytes=$(wc -c <"$HEADS/CONTRIBUTING.md")
check "heads/CONTRIBUTING.md names .devshell/work/ in one line" "1" "$(grep -cF '.devshell/work/' "$HEADS/CONTRIBUTING.md")"
check "the standard's own CONTRIBUTING.md begins with that head" "yes" \
  "$(if [ "$(head -c "$head_bytes" "$standard_root/CONTRIBUTING.md")" = "$(cat "$HEADS/CONTRIBUTING.md")" ]; then echo yes; else echo no; fi)"
check "the dev state page names it as the scratch place" "1" "$(grep -c 'is the one scratch place' "$standard_root/docs/dev-state.md")"
check "and says the temp folder lives on the runtime dir, which systemd sizes at 10 percent of RAM" "1" "$(grep -c 'systemd sizes at 10 percent of RAM' "$standard_root/docs/dev-state.md")"

echo "Test 72: sourceContainsPatch builds only on a source that already carries the patch, and is no fixed-output derivation"
d="$WORK/t72"
mkdir -p "$d/released" "$d/merged"
printf 'hello\n' >"$d/released/greeting.txt"
printf 'hello, world\n' >"$d/merged/greeting.txt"
cat >"$d/greeting.patch" <<'PATCH'
--- a/greeting.txt
+++ b/greeting.txt
@@ -1 +1 @@
-hello
+hello, world
PATCH
pinned_nixpkgs=$(nix eval --impure --raw --expr "(builtins.getFlake \"$standard_root\").inputs.nixpkgs.outPath")
helper_for_source() {
  printf '(import (/. + "%s/lib.nix")).sourceContainsPatch { pkgs = import (/. + "%s") { system = builtins.currentSystem; }; src = /. + "%s"; patch = /. + "%s/greeting.patch"; }' \
    "$standard_root" "$pinned_nixpkgs" "$1" "$d"
}
check "the derivation is not fixed-output" "false" "$(nix eval --impure --expr "($(helper_for_source "$d/released")) ? outputHash" 2>"$d/eval.log")"
nix build --no-link --impure --expr "$(helper_for_source "$d/released")" >"$d/released.log" 2>&1
rc=$?
check "it fails to build while the patch still applies forward, and patch names the hunk" "1 yes" \
  "$rc $(grep -q 'hunk FAILED' "$d/released.log" && echo yes || echo no)"
nix build --no-link --impure --expr "$(helper_for_source "$d/merged")" >"$d/merged.log" 2>&1
check "it builds once the source carries the change" "0" "$?"

echo "Test 73: the updater drops a fix whose patch the moved source already carries, before it builds"
mkdir -p "$WORK/t73-std"
cp "$standard_root/lib.nix" "$WORK/t73-std/lib.nix"
printf '{ outputs = _: { lib = import ./lib.nix; }; }\n' >"$WORK/t73-std/flake.nix"
cat >"$WORK/t73-nix-update" <<'SH'
#!/usr/bin/env bash
sed -i 's/version = "1.0.0"/version = "1.1.0"/' package.nix
SH
chmod +x "$WORK/t73-nix-update"
sys=$(nix eval --impure --raw --expr 'builtins.currentSystem')
source_patch_repo() {
  mkdir -p "$1/.github" "$1/overlays" "$1/upstream/1.0.0" "$1/upstream/1.1.0"
  printf 'hello\n' >"$1/upstream/1.0.0/greeting.txt"
  printf '%s\n' "$2" >"$1/upstream/1.1.0/greeting.txt"
  printf '1.1.0\n' >"$1/upstream/1.1.0/VERSION"
  cp "$WORK/t72/greeting.patch" "$1/greeting.patch"
  cp "$WORK/t16/.github/update.json" "$1/.github/update.json"
  cat >"$1/flake.nix" <<NIX
{
  inputs.nixpkgs.url = "path:$pinned_nixpkgs";
  inputs.std.url = "path:$WORK/t73-std";
  outputs =
    { self, nixpkgs, ... }:
    let
      fixes =
        if builtins.pathExists ./overlays then
          map (n: (import (./overlays + "/\${n}")).overlay) (builtins.attrNames (builtins.readDir ./overlays))
        else
          [ ];
    in
    {
      overlays.probe = final: _prev: { greeting = final.callPackage ./package.nix { }; };
      overlays.default = nixpkgs.lib.composeManyExtensions ([ self.overlays.probe ] ++ fixes);
      packages.$sys.default =
        (import nixpkgs { system = "$sys"; overlays = [ self.overlays.default ]; }).greeting;
    };
}
NIX
  cat >"$1/package.nix" <<'NIX'
{ stdenvNoCC }:
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "greeting";
  version = "1.0.0";
  src = ./upstream + "/${finalAttrs.version}";
  dontBuild = true;
  installPhase = "mkdir $out && cp greeting.txt $out/";
})
NIX
  cat >"$1/overlays/greeting.nix" <<'NIX'
{
  meta = {
    reason = "greeting 1.0.0 greets nobody; upstream merged the greeting after the release";
    owns = [ "greeting.patch" ];
  };
  dropWhenBuilds =
    pkgs:
    (builtins.getFlake (toString ../.)).inputs.std.lib.sourceContainsPatch {
      inherit pkgs;
      inherit (pkgs.greeting) src;
      patch = ../greeting.patch;
    };
  overlay = _final: prev: {
    greeting = prev.greeting.overrideAttrs (o: {
      patches = (o.patches or [ ]) ++ [ ../greeting.patch ];
    });
  };
}
NIX
  (cd "$1" && git init -q && git add -A && nix flake lock && git add -A &&
    git -c user.name=t -c user.email=t@localhost commit -qm fixture) >"$1.setup.log" 2>&1 || {
      echo "  fixture setup failed:"
      sed "s/^/    /" "$1.setup.log"
    }
}
update_source_patch_repo() {
  mkdir -p "$1.run"
  (cd "$1" && GITHUB_OUTPUT="$1.run/out.env" NIX_UPDATE="$WORK/t73-nix-update" bash "$UPDATE" >"$1.run/log" 2>&1)
  RC=$?
}
fix_files() { [ -f "$1/overlays/greeting.nix" ] && [ -f "$1/greeting.patch" ] && echo present || echo gone; }
d="$WORK/t73"
source_patch_repo "$d" "hello, world"
update_source_patch_repo "$d"
check "the update succeeds" "0 true" "$RC $(get "$d.run" updated)"
check "the fix and the patch it owns are gone, staged as removed for the update's own commit" "D  greeting.patch|D  overlays/greeting.nix|" \
  "$(git -C "$d" status --porcelain -- greeting.patch overlays | tr '\n' '|')"
check "the log names the healed fix, and none of the heal's outputs lands among the updater's" "1 0" \
  "$(grep -c '^==> overlays/greeting.nix: HEALED' "$d.run/log") $(grep -cE '^(kept|healed)=' "$d.run/out.env")"

echo "Test 73b: a moved source the patch still applies to keeps the fix and is built with it"
d="$WORK/t73b"
source_patch_repo "$d" "hello"
update_source_patch_repo "$d"
check "the update succeeds and the fix stays" "0 true present 1" \
  "$RC $(get "$d.run" updated) $(fix_files "$d") $(grep -cx '==> overlays/greeting.nix: still needed' "$d.run/log")"
built=$(cd "$d" && nix build --no-link --print-out-paths .#default 2>"$d.run/built.log")
check "the moved source is built with the patch applied" "1.1.0 hello, world" \
  "$(grep -oP 'version = "\K[^"]+' "$d/package.nix") $(cat "$built/greeting.txt")"

echo "Test 73c: a patch that neither applies nor reverse-applies to the moved source fails the update as a build error and keeps the fix"
d="$WORK/t73c"
source_patch_repo "$d" "goodbye"
update_source_patch_repo "$d"
check "the update fails as a build error, and the log names the hunk patch could not apply" "1 build-error yes" \
  "$RC $(get "$d.run" error_type) $(grep -q 'hunk FAILED' "$d.run/log" && echo yes || echo no)"
check "and the fix stays" "present 1" "$(fix_files "$d") $(grep -cx '==> overlays/greeting.nix: still needed' "$d.run/log")"

echo "Test 73d: a fix the heal cannot judge fails the update with the heal's own error"
d="$WORK/t73d"
source_patch_repo "$d" "hello, world"
printf '{ overlay = _final: _prev: { }; }\n' >"$d/overlays/greeting.nix"
git -C "$d" -c user.name=t -c user.email=t@localhost commit -qam "a fix without meta or predicate"
update_source_patch_repo "$d"
check "the update fails as a config error, and the log carries the heal's error" "1 config-error 1" \
  "$RC $(get "$d.run" error_type) $(grep -c '^::error::overlays/greeting.nix: malformed' "$d.run/log")"

echo "Test 74: within-build-budget runs the command beside the Nix daemon in one slice the kernel bounds, and never runs it without one"
d="$WORK/t74"
mkdir -p "$d/bin" "$d/written" "$d/tmp" "$d/nosys" "$d/tools" "$d/roothome"
printf 'echo "a bashrc was read" >&2\nPATH=%s\n' "$d/nowhere" >"$d/roothome/.bashrc"
cat >"$d/bin/sudo" <<'SH'
#!/usr/bin/env bash
printf 'sudo %s\n' "$*" >>"${0%/*}/../calls"
case $1 in
-n)
  [ -z "${SUDO_ASKS:-}" ] || {
    echo "sudo: a password is required" >&2
    exit 1
  }
  exit 0
  ;;
mkdir) exit 0 ;;
esac
exec env -i PATH="$PATH" HOME="${0%/*}/../roothome" ${SCOPE_REFUSED:+SCOPE_REFUSED=1} "$@"
SH
cat >"$d/bin/tee" <<'SH'
#!/usr/bin/env bash
cat >"${0%/*}/../written/${1##*/}"
SH
cat >"$d/bin/systemctl" <<'SH'
#!/usr/bin/env bash
exit 0
SH
cat >"$d/bin/systemd-run" <<'SH'
#!/usr/bin/env bash
[ -z "${SCOPE_REFUSED:-}" ] || {
  echo "Failed to start transient scope unit: Access denied" >&2
  exit 1
}
while [ "$#" -gt 0 ]; do
  case $1 in
  -p) shift 2 ;;
  -*) shift ;;
  *) break ;;
  esac
done
exec "$@"
SH
cat >"$d/bin/wrapped" <<'SH'
#!/usr/bin/env bash
printf '<%s>\n' "$@" >"${0%/*}/../argv"
printf '%s' "$BUDGET_PROBE" >"${0%/*}/../probe"
find "$TMPDIR" -type f >"${0%/*}/../left"
exit "$WRAPPED_EXIT"
SH
chmod +x "$d/bin/"*
cp "$d/bin/sudo" "$d/bin/tee" "$d/bin/wrapped" "$d/nosys/"
for tool in awk bash cat env find id mktemp rm; do ln -s "$(command -v "$tool")" "$d/tools/$tool"; done
probe=$'two  words\nand a "quote", a $dollar and a \\ backslash'
on_a_socket() {
  perl -MSocket -e '$^F = 10; socketpair(my $near, my $far, AF_UNIX, SOCK_STREAM, 0) or die "socketpair: $!"; open(STDIN, "<&", $near) or die "stdin: $!"; exec @ARGV; die "exec: $!"' "$@"
}
on_the_suites_input() { "$@"; }
budget() {
  rm -f "$d/argv" "$d/probe" "$d/left" "$d/adj" "$d/written/"*
  : >"$d/calls"
  (cd "$d" && PATH="${BUDGET_PATH:-$d/bin:$PATH}" MEMINFO="$d/meminfo" OOM_SCORE_ADJ="$d/adj" TMPDIR="$d/tmp" BUDGET_PROBE="$probe" \
    WRAPPED_EXIT="${WRAPPED_EXIT:-0}" "${BUDGET_INPUT:-on_the_suites_input}" bash "$standard_root/within-build-budget.sh" "$@" >"$d/out" 2>"$d/err")
  RC=$?
}
refused() { echo "$RC $(grep -c '^::error::within-build-budget: ' "$d/err") $(wc -l <"$d/calls") $([ -e "$d/argv" ] && echo ran || echo none)"; }
available() { printf 'MemTotal: 33554432 kB\nMemAvailable: %s kB\n' "$1" >"$d/meminfo"; }
available $((16 * 1024 * 1024))
budget wrapped "two words" "" --flag=x "\$HOME"
check "the command starts with the kernel's neutral preference, not the runner's mark that ends a job's processes first" "0" "$(cat "$d/adj" 2>&1)"
check "the command runs and its exit code is the run's" "0 " "$RC $(tr '\n' ' ' <"$d/err")"
check "the slice holds the whole available memory in MiB, and no swap" "[Slice]|MemoryMax=16384M|MemorySwapMax=0|" \
  "$(tr '\n' '|' <"$d/written/stdbudget.slice")"
check "the Nix daemon runs every build in that slice and lives on when the kernel ends one" "[Service]|Slice=stdbudget.slice|OOMPolicy=continue|" \
  "$(tr '\n' '|' <"$d/written/stdbudget.conf")"
check "both are written as root where systemd reads them, then the daemon is reloaded and restarted, before the command starts" \
  "sudo -n true|sudo mkdir -p /run/systemd/system/nix-daemon.service.d|sudo tee /run/systemd/system/stdbudget.slice|sudo tee /run/systemd/system/nix-daemon.service.d/stdbudget.conf|sudo systemctl daemon-reload|sudo systemctl restart nix-daemon.service|" \
  "$(head -6 "$d/calls" | tr '\n' '|')"
check "the command runs in a scope of that slice as the caller's own user and group, and the scope lives on when the kernel ends a process in it" \
  "systemd-run --quiet --scope --slice=stdbudget.slice -p OOMPolicy=continue --uid=$(id -u) --gid=$(id -g)" "$(sed -n '7s/.* \(systemd-run .*\) bash --norc -c .*/\1/p' "$d/calls")"
slice=$(sed -n 's/.*--slice=\([^ ]*\).*/\1/p' "$d/calls")
check "the slice's name holds no dash, since systemd nests a dashed name under a parent slice" "no dash" \
  "$(case $slice in *-*) echo dash ;; *) echo no dash ;; esac)"
check "sudo is never asked to keep the environment, which one runner image refuses" "0" "$(grep -cE '^sudo (-E|--preserve-env)' "$d/calls")"
check "the command and its arguments arrive intact" "<two words>|<>|<--flag=x>|<\$HOME>|" "$(tr '\n' '|' <"$d/argv")"
check "the caller's environment arrives whole, though sudo passes none of it" "$probe" "$(cat "$d/probe")"
check "the scope removes the environment file before the command starts, and the run leaves no file in the temp folder" "0 0" \
  "$(wc -l <"$d/left") $(find "$d/tmp" -type f | wc -l)"
check "the run says the budget it set" "1" "$(grep -c '^within-build-budget: evaluation and builds share 16384 MiB' "$d/out")"
check "no reserve is held back anywhere in the script" "0" "$(grep -ciE 'reserve|RUNNER_AGENT' "$standard_root/within-build-budget.sh")"
if command -v perl >/dev/null 2>&1; then
  BUDGET_INPUT=on_a_socket budget wrapped
  check "on a socket as standard input, which a bash with no SHLVL takes for a remote shell, neither bash reads a bashrc, so PATH stays the caller's and the command runs" \
    "0  ran" "$RC $(tr '\n' ' ' <"$d/err") $([ -e "$d/argv" ] && echo ran || echo none)"
else
  echo "  skip the socket as standard input: no perl here to make one"
fi
WRAPPED_EXIT=137 budget wrapped
check "a command the kernel ended reports its own 137 and leaves no file in the temp folder" "137 0" "$RC $(find "$d/tmp" -type f | wc -l)"
SCOPE_REFUSED=1 budget wrapped
check "a scope systemd refuses fails the run with its own error, runs nothing and leaves no file in the temp folder" "1 none 1 0" \
  "$RC $([ -e "$d/argv" ] && echo ran || echo none) $(grep -c '^Failed to start transient scope unit' "$d/err") $(find "$d/tmp" -type f | wc -l)"
budget
check "no command is a usage error" "2 none" "$RC $([ -e "$d/argv" ] && echo ran || echo none)"
printf 'MemTotal: 33554432 kB\n' >"$d/meminfo"
budget wrapped
check "a meminfo without MemAvailable is refused in one line, and nothing runs" "1 1 0 none" "$(refused)"
available 512
budget wrapped
check "less than one MiB available is refused in one line, and nothing runs" "1 1 0 none" "$(refused)"
printf 'MemTotal: 33554432 kB\nMemAvailable: unknown kB\n' >"$d/meminfo"
budget wrapped
check "a MemAvailable that is not a number is refused in one line, and nothing runs" "1 1 0 none" "$(refused)"
available $((16 * 1024 * 1024))
SUDO_ASKS=1 budget wrapped
check "sudo that asks for a password is refused in one line, and nothing runs as root" "1 1 1 none" "$(refused)"
BUDGET_PATH="$d/nosys:$d/tools" budget wrapped
check "a machine without systemctl is refused in one line, and nothing runs" "1 1 0 none" "$(refused)"

echo "Test 75: every evaluation and build a workflow runs through retry-transient.sh runs within the budget, and a step that runs one outside it is refused"
d="$WORK/t75"
mkdir -p "$d/tree/.github/workflows"
cp "$standard_root/build-checks.sh" "$d/tree/"
budgeted="bash \"\$STD/within-build-budget.sh\" bash \"\$STD/retry-transient.sh\""
check "CI builds the whole check set and the changed checks within the budget" "2" \
  "$(grep -cF "$budgeted" "$standard_root/.github/workflows/package-ci.yml")"
check "Maintenance builds, rehearses the updater and fetches the pinned sources within it" "3" \
  "$(grep -cF "$budgeted" "$standard_root/.github/workflows/package-maintenance.yml")"
check "Update runs the updater and builds within it" "2" "$(grep -cF "$budgeted" "$standard_root/.github/workflows/package-update.yml")"
check "the standard's workflows evaluate and build within the budget alone" "0" "$(
  bash "$standard_root/scripts/check-fast-build-callers.sh" "$standard_root" >/dev/null 2>&1
  echo $?
)"
stepped() {
  printf '%s\n' "jobs:" "  build:" "    steps:" "      - run: |" >"$d/tree/.github/workflows/w.yml"
  printf '          %s\n' "$@" >>"$d/tree/.github/workflows/w.yml"
  bash "$standard_root/scripts/check-fast-build-callers.sh" "$d/tree" >"$d/said" 2>&1
  echo $?
}
check "a build continued over two lines within the budget passes" "0" \
  "$(stepped "$budgeted \"\$LOG\" 13200 -- \\" "  bash \"\$STD/build-checks.sh\" \"\$SYS\"")"
check "a build continued over two lines outside the budget is refused" "1" \
  "$(stepped "bash \"\$STD/retry-transient.sh\" \"\$LOG\" 13200 -- \\" "  bash \"\$STD/build-checks.sh\" \"\$SYS\"")"
check "and the refusal names the workflow and the line the step starts on" "1" "$(grep -c '^  \.github/workflows/w\.yml:5: ' "$d/said")"
check "build-checks.sh run without retry-transient.sh outside the budget is refused" "1" "$(stepped "bash \"\$STD/build-checks.sh\" \"\$SYS\"")"
check "the updater run outside the budget is refused" "1" "$(stepped "bash \"\$updater\" --rehearse")"
check "a source fetch through retry-transient.sh outside the budget is refused" "1" \
  "$(stepped "RETRY_BACKOFFS=\"60 300\" bash \"\$STD/retry-transient.sh\" \"\$LOG\" 9000 -- bash \"\$STD/fetch-uncached-sources.sh\"")"
check "a budget inside the retry is refused, since the retry then runs outside it" "1" \
  "$(stepped "bash \"\$STD/retry-transient.sh\" \"\$LOG\" 13200 -- bash \"\$STD/within-build-budget.sh\" bash \"\$STD/build-checks.sh\" \"\$SYS\"")"
check "a step that only names the updater or runs after-lock-update.sh is no build" "0" \
  "$(stepped "echo \"updater: \$updater\"" "bash \"\$STD/after-lock-update.sh\" 2>&1 | tee -a \"\$LOG\"")"

echo "Test 76: a build the kernel ended past the run's memory is out-of-memory, quoting the builder's Killed line"
d="$WORK/t76"
mkdir -p "$d"
cat >"$d/fast.log" <<'LOG'
holds-four-gib> /build/.attr-0l2nkwhif96f51f4amnlf414lhl4rv9vh8iffyp431v6s28gsr90: line 1:     5 Killed                     python3 -c "held = bytearray(b'x') * (4 * 1024 ** 3); print(len(held))"
holds-four-gib> error: Cannot build '/nix/store/6mpry7l4h6axqw6wi78rx83zdrhy3glz-holds-four-gib.drv'.
holds-four-gib>        Reason: builder failed with exit code 137.
ERROR:nix_fast_build:Failed attributes: .#checks.x86_64-linux.holds-four-gib
LOG
cat >"$d/plain.log" <<'LOG'
holds-four-gib> /build/.attr-0l2nkwhif96f51f4amnlf414lhl4rv9vh8iffyp431v6s28gsr90: line 1:     5 Killed                     python3 -c "held = bytearray(b'x') * (4 * 1024 ** 3); print(len(held))"
error: Cannot build '/nix/store/6mpry7l4h6axqw6wi78rx83zdrhy3glz-holds-four-gib.drv'.
       Reason: builder failed with exit code 137.
LOG
sed -n 2,3p "$d/plain.log" >"$d/reason.log"
sed 's/exit code 137/exit code 1/' "$d/fast.log" >"$d/own.log"
killed=$(sed -n 1p "$d/fast.log")
classified() {
  : >"$d/out.env"
  GITHUB_OUTPUT="$d/out.env" bash "$CLASSIFY" "$@" >"$d/clog" 2>&1
  echo "$(get "$d" class) | $(get "$d" evidence)"
}
check "a builder the kernel ended under nix-fast-build is out-of-memory, not the check-error its failed check gives, and quotes its Killed line" \
  "out-of-memory | $killed" "$(classified "$d/fast.log" build-error)"
check "the same builder failing on its own exit code keeps the check-error" "check-error" "$(classified "$d/own.log" build-error | sed 's/ |.*//')"
check "a plain nix build the kernel ended is out-of-memory, not the build-error of its step, and quotes its Killed line" \
  "out-of-memory | $killed" "$(classified "$d/plain.log" build-error)"
check "with no Killed line in the log, the evidence is Nix's reason" "out-of-memory | Reason: builder failed with exit code 137." \
  "$(classified "$d/reason.log" build-error)"
check "in an update it is out-of-memory too" "out-of-memory" "$(classified --update "$d/plain.log" updater-error | sed 's/ |.*//')"
check "the CI page lists the class among the failure classes" "1" \
  "$(grep -c "^| \`out-of-memory\` | " "$standard_root/docs/ci.md")"

echo "Test 77: the CI page says what the memory budget is and that the kernel enforces it"
check "the CI page names the budget and the script that holds it" "1" \
  "$(grep -cF "Evaluation and builds share one budget (\`within-build-budget.sh\`)" "$standard_root/docs/ci.md")"
check "it says the kernel ends the largest process and a build it ended is classed out-of-memory" "1 1" \
  "$(grep -cF 'The kernel ends the largest process in the slice' "$standard_root/docs/ci.md") $(grep -cF "A build the kernel ended is classed \`out-of-memory\`" "$standard_root/docs/ci.md")"

echo "Test 78: a build the kernel ended runs again at once one step narrower, down to one build on one core, and the run names the width it fit at"
d="$WORK/t78"
mkdir -p "$d/tree"
git -C "$d/tree" init -q
printf 'pin=old\n' >"$d/tree/version.txt"
git -C "$d/tree" add version.txt
git -C "$d/tree" -c user.name=t -c user.email=t@localhost commit -qm base
cp "$WORK/t76/fast.log" "$d/killed.log"
cat >"$d/fake.sh" <<'SH'
echo call >>"$FAKE_DIR/calls"
call=$(($(wc -l <"$FAKE_DIR/calls")))
printf '%s' "${BUILD_WIDTH-unset}" >"$FAKE_DIR/width.$call"
printf '%s' "${NIX_CONFIG-}" >"$FAKE_DIR/config.$call"
echo $(($(git status --porcelain | wc -l))) >"$FAKE_DIR/dirty.$call"
touch "stray.$call"
echo "seen=$call" >>"$GITHUB_OUTPUT"
[ -z "$FAKE_SLEEP" ] || sleep "$FAKE_SLEEP"
read -ra plan <<<"$FAKE_PLAN"
echo "attempt $call"
case ${plan[call - 1]} in
built) exit 0 ;;
killed) cat "$FAKE_DIR/killed.log" ;;
transient) echo "curl: (6) Could not resolve host: upstream.example" ;;
failed) echo "error: builder failed with exit code 2" ;;
esac
exit $((100 + call))
SH
narrowing() { # narrowing <plan> <budget-seconds> [--reset-tree]
  local plan=$1
  shift
  rm -f "$d/calls" "$d/log" "$d/width."* "$d/config."* "$d/dirty."*
  : >"$d/outputs"
  git -C "$d/tree" clean -qfd
  (
    cd "$d/tree" && unset NIX_CONFIG BUILD_WIDTH && { [ -z "${HELD:-}" ] || export NIX_CONFIG="$HELD"; } &&
      FAKE_DIR="$d" FAKE_PLAN="$plan" FAKE_SLEEP="${FAKE_SLEEP:-}" GITHUB_OUTPUT="$d/outputs" RETRY_BACKOFFS="${BACKOFFS:-0 0}" \
        bash "$RETRY" "$d/log" "$@" -- bash "$d/fake.sh" >"$d/out" 2>&1
  )
  RC=$?
}
calls() { echo $(($(wc -l <"$d/calls"))); }
seen() { echo "$(cat "$d/width.$1")|$(tr '\n' ';' <"$d/config.$1")"; }
said() { grep -cxF -- "$1" "$d/out"; }
narrowed_once="::warning::the kernel ended a build past the memory budget at full width (exit 101); running it again at once with one build at a time"
narrowed_twice="::warning::the kernel ended a build past the memory budget with one build at a time (exit 102); running it again at once with one build at a time on one core"
fit_one_build="::notice::the run fit the memory budget only with one build at a time; its builds have outgrown full width"
fit_one_core="::notice::the run fit the memory budget only with one build at a time on one core; its builds have outgrown full width"
narrowing "killed built" 600
check "a build the kernel ended at full width runs once more and passes" "0 2" "$RC $(calls)"
check "the first attempt runs as wide as the machine, the second with one build at a time" "unset| one-build|max-jobs = 1" "$(seen 1) $(seen 2)"
check "the narrowing says what was ended and the width that comes next" "1" "$(said "$narrowed_once")"
check "the run says it fit the budget only with one build at a time" "1" "$(said "$fit_one_build")"
HELD="keep-going = true" narrowing "killed killed built" 600
check "ended twice, it runs a third time and passes" "0 3" "$RC $(calls)"
check "each narrowing adds its line after the NIX_CONFIG the caller set" \
  "unset|keep-going = true one-build|keep-going = true;max-jobs = 1 one-core|keep-going = true;max-jobs = 1;cores = 1" "$(seen 1) $(seen 2) $(seen 3)"
check "it says both narrowings, and that the run fit only on one core" "1 1 1" "$(said "$narrowed_once") $(said "$narrowed_twice") $(said "$fit_one_core")"
narrowing "killed killed killed" 600
check "ended at every width, the run stops after the third attempt with that attempt's exit code" "103 3" "$RC $(calls)"
check "and says a single build on one core alone passed the budget, with no notice of a fit" "1 0" \
  "$(said "::error::a single build on one core alone passed the memory budget (exit 103), so this runner cannot build it") $(grep -c '^::notice::' "$d/out")"
: >"$d/out.env"
GITHUB_OUTPUT="$d/out.env" bash "$CLASSIFY" "$d/log" >"$d/clog" 2>&1
check "the log holds the last attempt alone, and the report classes it out-of-memory" "attempt 3 out-of-memory" "$(grep '^attempt ' "$d/log") $(get "$d" class)"
FAKE_SLEEP=1 narrowing "killed built" 1
check "a time budget that cannot hold another attempt stops the narrowing, and says so" "101 1 1" \
  "$RC $(calls) $(grep -cE '^::warning::not narrowing: another [0-9]+s attempt would pass the 1s budget$' "$d/out")"
narrowing "failed built" 600
check "a failure that is not out-of-memory is not narrowed" "101 1 0" "$RC $(calls) $(grep -c '^::warning::' "$d/out")"
BACKOFFS=0 narrowing "killed transient built" 600
check "a transient failure after a narrowing retries at the same width, and the narrowing spent no backoff" "0 3 one-build|max-jobs = 1" \
  "$RC $(calls) $(seen 3)"
check "and the run says it fit only with one build at a time" "1" "$(said "$fit_one_build")"
BACKOFFS=900 narrowing "killed killed built" 600
check "a narrowing waits for no backoff" "0 3" "$RC $(calls)"
narrowing "killed built" 600 --reset-tree
check "with --reset-tree the narrowed attempt starts from the checked-out tree with empty outputs" "0 0 seen=2" \
  "$(cat "$d/dirty.1") $(cat "$d/dirty.2") $(cat "$d/outputs")"
narrowing "killed built" 600
check "without it the narrowed attempt sees what the ended one left" "1" "$(cat "$d/dirty.2")"

echo "Test 79: build-checks runs one build task at the width a narrowed run sets, and refuses a width it does not know"
d="$WORK/t79"
mkdir -p "$d/bin"
cat >"$d/bin/nix" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >"$NIX_ARGS"
STUB
chmod +x "$d/bin/nix"
printf 'MemTotal: 99999999 kB\nMemAvailable: %s kB\n' $((16 * 1024 * 1024)) >"$d/meminfo"
at_width() { # at_width [BUILD_WIDTH=<width>]
  : >"$d/args"
  (cd "$d" && env -u BUILD_WIDTH "$@" PATH="$d/bin:$PATH" MEMINFO="$d/meminfo" NIX_ARGS="$d/args" \
    bash "$standard_root/build-checks.sh" x86_64-linux >"$d/out" 2>"$d/err")
  RC=$?
}
sized() { sed -n 's/.* -j \([0-9]*\) --eval-workers \([0-9]*\) .*/\1 \2/p' "$d/args"; }
at_width
full=$(sized)
check "unset, it runs one build task per core and names no narrower width" "0 $(nproc) 0" "$RC ${full% *} $(grep -c 'one build at a time' "$d/out")"
at_width BUILD_WIDTH=one-build
check "one-build runs one build task, with the evaluation workers the memory gives" "0 1 ${full#* }" "$RC $(sized)"
check "and its first lines say it builds one at a time" "1" "$(head -2 "$d/out" | grep -c ', narrowed to one build at a time$')"
at_width BUILD_WIDTH=one-core
check "one-core runs one build task, with the evaluation workers the memory gives" "0 1 ${full#* }" "$RC $(sized)"
check "and its first lines say it builds one at a time on one core" "1" "$(head -2 "$d/out" | grep -c ', narrowed to one build at a time on one core$')"
at_width BUILD_WIDTH=wide
check "any other width is a usage error in one line, and nothing is built" "2 1 0" "$RC $(wc -l <"$d/err") $(wc -c <"$d/args")"

echo "Test 80: a download the cache stops serving from the offset it was resumed at is a transient fault"
d="$WORK/t80"
mkdir -p "$d"
: >"$d/out.env"
cat >"$d/build.log" <<'LOG'
warning: unable to download 'https://cache.nixos.org/nar/0lcr2gaszbw9b56hag8vn8hs0pnpr1bda6x6d4cjsynf46hlxvi8.nar.zst': HTTP error 200 (curl error: Failed sending data to the peer); retrying from offset 84919091 in 95 ms
error: unable to download 'https://cache.nixos.org/nar/0lcr2gaszbw9b56hag8vn8hs0pnpr1bda6x6d4cjsynf46hlxvi8.nar.zst': HTTP error 416
LOG
(GITHUB_OUTPUT="$d/out.env" bash "$CLASSIFY" "$d/build.log" build-error >"$d/clog" 2>&1)
check "a range the server refuses after a resumed download is transient-infra" "transient-infra" "$(get "$d" class)"
check "and its evidence is the refused download" \
  "error: unable to download 'https://cache.nixos.org/nar/0lcr2gaszbw9b56hag8vn8hs0pnpr1bda6x6d4cjsynf46hlxvi8.nar.zst': HTTP error 416" "$(get "$d" evidence)"

echo "Test 81: CI builds a change whose commit message is refused, and still fails for the message"
ci="$standard_root/.github/workflows/package-ci.yml"
step() { awk -v name="$1" '$0 ~ "^      - name: " name { on = 1; print; next } on && /^      - / { exit } on { print }' "$ci"; }
check "the message check lets the steps after it run" "1" "$(step 'Check every commit message in the range' | grep -c '^        continue-on-error: true$')"
check "and has an id the last step reads" "1" "$(step 'Check every commit message in the range' | grep -c '^        id: messages$')"
check "a last step fails the job when a message was refused" "1" \
  "$(step 'Fail the job when a commit message was refused' | grep -c "^        if: steps.messages.outcome == 'failure'$")"
check "and that step comes after the build" "yes" \
  "$(awk '/^      - name: Build the checks this push changed/ { b = NR } /^      - name: Fail the job when a commit message was refused/ { f = NR } END { print (b && f && f > b ? "yes" : "no") }' "$ci")"

echo "Test 82: a rehearsal whose rewrite keeps every pinned hash keeps the rewrite, also when upstream added a source, and one that moves a hash fails as a re-release"
d="$WORK/t82"
mkdir -p "$d"
a="https://example.invalid/GE-Proton11-3/GE-Proton11-3-aarch64.tar.gz"
x="https://example.invalid/GE-Proton11-3/GE-Proton11-3.tar.gz"
cat >"$d/releases.json" <<JSON
[ { "tag_name": "GE-Proton11-4", "draft": false, "prerelease": false,
    "assets": [ { "name": "GE-Proton11-4.tar.gz", "browser_download_url": "https://example.invalid/GE-Proton11-4/GE-Proton11-4.tar.gz" } ] },
  { "tag_name": "GE-Proton11-3", "draft": false, "prerelease": false,
    "assets": [
      { "name": "GE-Proton11-3-aarch64.tar.gz", "browser_download_url": "$a" },
      { "name": "GE-Proton11-3.tar.gz", "browser_download_url": "$x" } ] } ]
JSON
prefetched() { printf 'sha256-%s=' "$(printf '%s' "$1" | sha256sum | cut -c1-43)"; }
bare_variants() { # bare_variants <dir> <aarch64 hash>  -> a committed tree pinning GE-Proton11-3, each variant a bare hash as an older updater wrote it
  mkdir -p "$1/.github"
  cp "$WORK/t14/.github/update.json" "$1/.github/update.json"
  printf '{\n  version = "GE-Proton11-3";\n  # std:variants-begin\n  variants = {\n    aarch64 = "%s";\n    x86_64 = "%s";\n  };\n  # std:variants-end\n}\n' \
    "$2" "$(prefetched "$x")" >"$1/sources.nix"
  : >"$1/package.nix"
  committed "$1"
  : >"$1/.nixflag"
}
bare_variants "$d/same" "$(prefetched "$a")"
STUB_CURL_FILE="$d/releases.json" run_update "$d/same" --rehearse
check "a rewrite in another shape with every hash as committed passes the rehearsal, with no error class" "0 " "$RC $(get "$d/same" error_type)"
check "the rewrite stays in the tree" "sources.nix 1" "$(git -C "$d/same" diff --name-only HEAD) $(grep -cF "url = \"$x\";" "$d/same/sources.nix")"
check "and a notice names the file the updater this lock pins writes differently with the same sources" "1" \
  "$(grep -c '^::notice::rehearsal: the updater this lock pins writes sources\.nix differently with the same sources' "$d/same/log")"
bare_variants "$d/moved" "sha256-MOVEDMOVEDMOVEDMOVEDMOVEDMOVEDMOVEDMOVEDMOA="
STUB_CURL_FILE="$d/releases.json" run_update "$d/moved" --rehearse
: >"$d/out.env"
GITHUB_OUTPUT="$d/out.env" bash "$CLASSIFY" "$d/moved/log" updater-error >/dev/null 2>&1
check "the same rewrite with one hash moved fails as a source whose content moved under its pin, with no notice" \
  "1 upstream-rerelease-hash-mismatch upstream-rerelease-hash-mismatch 0" \
  "$RC $(get "$d/moved" error_type) $(get "$d" class) $(grep -c '^::notice::' "$d/moved/log")"
mkdir -p "$d/added/.github"
cp "$WORK/t14/.github/update.json" "$d/added/.github/update.json"
printf '{\n  version = "GE-Proton11-3";\n  # std:variants-begin\n  variants = {\n    x86_64 = "%s";\n  };\n  # std:variants-end\n}\n' "$(prefetched "$x")" >"$d/added/sources.nix"
: >"$d/added/package.nix"
committed "$d/added"
: >"$d/added/.nixflag"
STUB_CURL_FILE="$d/releases.json" run_update "$d/added" --rehearse
check "a rewrite that keeps every pinned hash and adds a variant upstream published since passes the rehearsal, with no error class" "0 " "$RC $(get "$d/added" error_type)"
check "the added variant stays in the tree for the lock update to carry" "sources.nix 1" "$(git -C "$d/added" diff --name-only HEAD) $(grep -cF "url = \"$a\";" "$d/added/sources.nix")"
check "and a notice says upstream added a source to the pinned release" "1" \
  "$(grep -c '^::notice::rehearsal: upstream added a source to the pinned GE-Proton11-3, which sources\.nix now holds' "$d/added/log")"
mkdir -p "$d/requirements/.github"
cp "$WORK/t9/.github/update.json" "$d/requirements/.github/update.json"
printf '{ "version": "2026.1", "rev": "x", "hash": "sha256-x", "date": "x" }\n' >"$d/requirements/version.json"
printf '      ps: with ps; [\n        loguru\n        # std:requirements-auto-add\n      ]\n' >"$d/requirements/env.nix"
committed "$d/requirements"
: >"$d/requirements/.nixflag"
STUB_CURL_FILE="$FIXTURES/mullvad-releases.json" STUB_CURL_RAW_FILE="$WORK/t9-reqs.txt" run_update "$d/requirements" --rehearse
check "a rewrite that only adds dependency names to a file holding no hash passes and stays in the tree, named in a notice" "0  env.nix 1 1" \
  "$RC $(get "$d/requirements" error_type) $(git -C "$d/requirements" diff --name-only HEAD) $(grep -cxE ' *dasbus' "$d/requirements/env.nix") $(grep -c '^::notice::rehearsal: the updater this lock pins writes env\.nix differently with the same sources' "$d/requirements/log")"
git -C "$d/same" -c user.name=t -c user.email=t@localhost commit -qam regenerated
STUB_CURL_FILE="$d/releases.json" run_update "$d/same" --rehearse
check "once that rewrite is committed the rehearsal reproduces it exactly: a clean tree and no notice" "0  0" \
  "$RC $(git -C "$d/same" status --porcelain --untracked-files=no) $(grep -c '^::notice::' "$d/same/log")"

echo "Test 83: Maintenance records what the rehearsal regenerated, builds it on top of the candidate, and pushes both in one commit that names it"
d="$WORK/t83"
mkdir -p "$d/candidate" "$d/base"
maintenance_step() { # maintenance_step <step name>  -> the step's script, reading $d/candidate where the job reads /tmp/candidate
  awk -v want="      - name: $1" '
    $0 == want { inside = 1; next }
    inside && /^      - / { exit }
    inside && /^        run: \|$/ { body = 1; next }
    inside && !body && sub(/^        run: /, "") { print; exit }
    body { sub(/^          /, ""); print }
  ' "$mwf" | sed "s|/tmp/candidate|$d/candidate|g"
}
git init -q --bare -b main "$d/origin.git"
printf '{ "std": "old" }\n' >"$d/base/flake.lock"
printf '{\n  x86_64 = "sha256-SAME";\n}\n' >"$d/base/sources.nix"
committed "$d/base"
git -C "$d/base" push -q "$d/origin.git" HEAD:refs/heads/main
printf '{ "std": "new" }\n' >"$d/base/flake.lock"
git -C "$d/base" add flake.lock
git -C "$d/base" diff --cached --binary >"$d/candidate/candidate.patch"
maintenance_step "Commit the candidate locally, so the rehearsal compares with it and a retry restores it" >"$d/commit.sh"
maintenance_step "Record what the rehearsal regenerated, so it rides with the lock once it is built" >"$d/record.sh"
recorded() { # recorded <clone>  -> the record step's exit code and outputs there
  : >"$d/out"
  (cd "$1" && GITHUB_OUTPUT="$d/out" bash -e "$d/record.sh" >"$d/record.log" 2>&1)
  echo "$? $(cat "$d/out")"
}
for clone in plain regenerated; do
  git clone -q "$d/origin.git" "$d/$clone"
  (cd "$d/$clone" && bash -e "$d/commit.sh")
done
printf '{\n  x86_64 = {\n    url = "https://example.invalid/x.tar.gz";\n    hash = "sha256-SAME";\n  };\n}\n' >"$d/regenerated/sources.nix"
check "a rehearsal that reproduced the candidate records nothing" "0  no" \
  "$(recorded "$d/plain") $([ -e "$d/candidate/regeneration.patch" ] && echo yes || echo no)"
check "one that rewrote a file hands its name on" "0 files=sources.nix" "$(recorded "$d/regenerated")"
check "and records the rewrite as a patch against the candidate" "0" \
  "$(
    git -C "$d/regenerated" apply --check -R "$d/candidate/regeneration.patch" >/dev/null 2>&1
    echo $?
  )"
rehearsal_job=$(sed -n '/^  rehearse:$/,/^  [a-z-]*:$/p' "$mwf")
check "the rehearse job records only where the updater itself ran, uploads the patch and hands its files on" "1 1 1" \
  "$(grep -cxF "        if: steps.rehearsal.outputs.ran != 'source-fetch'" <<<"$rehearsal_job") $(grep -cxF '          name: regeneration' <<<"$rehearsal_job") $(grep -cxF "      regenerated: \${{ steps.regeneration.outputs.files }}" <<<"$rehearsal_job")"
git clone -q "$d/origin.git" "$d/verify"
maintenance_step "Apply the candidate" >"$d/apply-candidate.sh"
maintenance_step "Apply the regeneration the rehearsal recorded" >"$d/apply-regeneration.sh"
: >"$d/out"
(cd "$d/verify" && bash -e "$d/apply-candidate.sh" && REGENERATED=sources.nix GITHUB_OUTPUT="$d/out" bash -e "$d/apply-regeneration.sh" >"$d/apply.log" 2>&1)
check "verify applies the candidate and then the regeneration, and hands on what it applied" "0 flake.lock sources.nix files=sources.nix" \
  "$? $(git -C "$d/verify" diff --cached --name-only | paste -sd' ') $(cat "$d/out")"
check "verify waits for the rehearsal, and builds only after it applied the candidate and then the regeneration" "yes" \
  "$(sed -n '/^  verify:$/,/^  [a-z-]*:$/p' "$mwf" | awk '
    $0 == "    needs: [gate, prepare, rehearse]" { n = NR }
    $0 == "      - name: Apply the candidate" { c = NR }
    $0 == "      - name: Apply the regeneration the rehearsal recorded" { r = NR }
    /^      - name: Build every check/ { b = NR }
    END { print (n && c && r && b && c < r && r < b ? "yes" : "no") }')"
maintenance_step "Push the verified lock" >"$d/push.sh"
published() { # published <branch> <files the verify jobs applied>  -> the step's exit code and the files its commit changed
  rm -rf "$d/publish"
  git clone -q "$d/origin.git" "$d/publish"
  (cd "$d/publish" && HEALED='' BRANCH=$1 REGENERATED=$2 STD="$standard_root" BUILT_ON=$(git rev-parse HEAD) \
    GITHUB_OUTPUT="$d/pushed" bash -e "$d/push.sh" >"$d/push.log" 2>&1)
  echo "$? $(git -C "$d/origin.git" show --name-only --format= "$1" | paste -sd' ')"
}
check "publish pushes the lock and the regeneration in one commit" "0 flake.lock sources.nix" "$(published regenerated sources.nix)"
git -C "$d/origin.git" log -1 --format=%B regenerated >"$d/message"
check "whose body names the regenerated files, and which passes the commit-message check" "1 0" \
  "$(tr '\n' ' ' <"$d/message" | tr -s ' ' | grep -c 'regenerated and built with it: sources\.nix\. ') $(
    cd "$d/publish" && bash "$standard_root/scripts/check-commit-message.sh" "$d/message" >/dev/null 2>&1
    echo $?
  )"
check "a run that regenerated nothing pushes the lock alone" "0 flake.lock" "$(published plain '')"
check "under the message it always carried" \
  "$(printf 'chore(flake): update flake.lock\n\nThe scheduled refresh moved the inputs to their latest revisions.\n\nTest: the flake checks, built by the run that made this commit')" \
  "$(git -C "$d/origin.git" log -1 --format=%B plain)"

echo "Test 84: a regeneration reaches publish only through a verify job that applied it before its build"
d="$WORK/t84"
mkdir -p "$d"
unbuilt() { # unbuilt <workflow>  -> each way a regeneration could reach publish without a verify job building it, one per line
  awk -v handed_line='      regenerated: ${{ steps.regeneration.outputs.files }}' \
    -v gated_line="        if: needs.verify.outputs.regenerated != ''" \
    -v verified="(needs.verify.result == 'success' || needs.verify.result == 'skipped')" '
    /^  [a-z][a-z-]*:$/ { job = substr($1, 1, length($1) - 1) }
    /^      - / { step = NR; gated = 0 }
    job == "verify" && $0 == handed_line { handed = 1 }
    job == "verify" && $0 == "        id: regeneration" { recorded = step }
    job == "verify" && index($0, "git apply --index /tmp/candidate/regeneration.patch") { applied = step }
    job == "verify" && index($0, "build-checks.sh") { built = step }
    job == "publish" && index($0, verified) { waits = 1 }
    job == "publish" && $0 == gated_line { gated = 1 }
    job == "publish" && $0 == "          name: regeneration" && !gated { print "publish downloads the regeneration without verify handing it on" }
    END {
      if (!handed || !recorded || recorded != applied) print "what verify hands publish is not the regeneration it applied"
      if (!applied || !built || applied > built) print "verify does not apply the regeneration before its build"
      if (!waits) print "publish runs after a verify job that failed"
    }
  ' "$1"
}
check "the Maintenance workflow lets no regeneration reach publish unbuilt" "" "$(unbuilt "$mwf")"
sed "s/^        if: needs\.verify\.outputs\.regenerated != ''\$/        if: needs.rehearse.outputs.regenerated != ''/" "$mwf" >"$d/rehearsed.yml"
sed 's/^\(      regenerated: \)\${{ steps\.regeneration\.outputs\.files }}$/\1${{ needs.rehearse.outputs.regenerated }}/' "$mwf" >"$d/handed.yml"
awk '
  $0 == "      - name: Apply the regeneration the rehearsal recorded" { held = $0 "\n"; holding = 1; next }
  holding && /^      - / { holding = 0 }
  holding { held = held $0 "\n"; next }
  { print }
  index($0, "build-checks.sh") { printf "%s", held }
' "$mwf" >"$d/late.yml"
sed "s/(needs\.verify\.result == 'success' || needs\.verify\.result == 'skipped')/needs.verify.result != 'cancelled'/" "$mwf" >"$d/failed.yml"
check "and it names each twin that would: a download on the rehearsal's word, an output verify did not apply, an apply after the build, a publish after a failed verify" \
  "publish downloads the regeneration without verify handing it on|what verify hands publish is not the regeneration it applied|verify does not apply the regeneration before its build|publish runs after a verify job that failed" \
  "$(unbuilt "$d/rehearsed.yml")|$(unbuilt "$d/handed.yml")|$(unbuilt "$d/late.yml")|$(unbuilt "$d/failed.yml")"

echo "Test 99: a repo's own workflows follow the action pins of the standard that runs them"
d="$WORK/t99"
mkdir -p "$d/std/.github/workflows" "$d/repo/.github/workflows"
new_sha=4b040423529d49b1a19ba918742e0aa9aa95031a
old_sha=16f94ba7aae399b9f9077c254b6719ec6de7e3e3
other=1111111111111111111111111111111111111111
cat >"$d/std/.github/workflows/a.yml" <<YML
      - uses: DeterminateSystems/determinate-nix-action@$new_sha # v3.24.3
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
YML
cat >"$d/repo/.github/workflows/own.yml" <<YML
jobs:
  probe:
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
      - uses: DeterminateSystems/determinate-nix-action@$old_sha # v3.24.2
      - uses: someone/else@$other # v1
      - uses: Daaboulex/nix-packaging-standard/.github/workflows/package-ci.yml@release
YML
(cd "$d/repo" && git init -q && git add -A && git -c user.email=t@t -c user.name=t commit -qm fixture)
(cd "$d/repo" && bash "$standard_root/move-action-pins.sh" "$d/std" >"$d/out" 2>&1)
check "moving the pins succeeds" "0" "$?"
check "an action the standard pins moves to the standard's commit and version" "1" \
  "$(grep -cxF "      - uses: DeterminateSystems/determinate-nix-action@$new_sha # v3.24.3" "$d/repo/.github/workflows/own.yml")"
check "an action already at the standard's commit, one the standard does not pin and a reusable workflow stay as they were" "3" \
  "$(grep -cE "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1$|someone/else@$other # v1$|package-ci.yml@release$" "$d/repo/.github/workflows/own.yml")"
check "the move is named" "1" "$(grep -c "own.yml: DeterminateSystems/determinate-nix-action $old_sha -> $new_sha" "$d/out")"
(cd "$d/repo" && bash "$standard_root/move-action-pins.sh" "$d/std" >"$d/out2" 2>&1)
check "a second run moves nothing and says nothing" "0 0" "$? $(wc -c <"$d/out2" | tr -d ' ')"
printf '      - uses: actions/checkout@%s # v6\n' "$other" >>"$d/std/.github/workflows/a.yml"
(cd "$d/repo" && bash "$standard_root/move-action-pins.sh" "$d/std" >"$d/out3" 2>&1)
check "a standard that pins one action at two commits is refused and named" "1 1" "$? $(grep -c 'actions/checkout' "$d/out3")"
(cd "$d/repo" && bash "$standard_root/move-action-pins.sh" "$d/nowhere" >"$d/out4" 2>&1)
check "a standard tree with no workflows is refused" "1" "$?"

echo "Test 100: a lock refresh, a roll and a release's fleet check rewrite the same files a repo derives from the standard"
check "after-lock-update follows the standard through the one script" "1" "$(grep -cF "bash \"\$here/follow-the-standard.sh\")" "$standard_root/after-lock-update.sh")"
check "fleet-roll follows the standard through the one script" "1" "$(grep -cF "bash \"\$RELEASE_TREE/follow-the-standard.sh\"" "$standard_root/scripts/fleet-roll.sh")"
check "release.sh's fleet check follows the standard through the one script, against the candidate" "1" "$(grep -cF "bash \"\$work/std/follow-the-standard.sh\" --override-input std" "$standard_root/scripts/release.sh")"
check "nothing calls the two parts on its own any more" "0 0" \
  "$(cat "$standard_root/after-lock-update.sh" "$standard_root/scripts/fleet-roll.sh" "$standard_root/scripts/release.sh" | grep -c 'move-action-pins.sh') $(cat "$standard_root/after-lock-update.sh" "$standard_root/scripts/fleet-roll.sh" "$standard_root/scripts/release.sh" | grep -c 'write-option-reference.sh')"
d="$WORK/t100"
mkdir -p "$d/repo/.github/workflows"
printf '      - uses: DeterminateSystems/determinate-nix-action@16f94ba7aae399b9f9077c254b6719ec6de7e3e3 # v3.24.2\n' >"$d/repo/.github/workflows/own.yml"
printf '{ outputs = _: { }; }\n' >"$d/repo/flake.nix"
(cd "$d/repo" && git init -q && git add -A && git -c user.email=t@t -c user.name=t commit -qm fixture)
if command -v nix >/dev/null 2>&1; then
  (cd "$d/repo" && bash "$standard_root/follow-the-standard.sh" >"$d/out" 2>&1)
  check "following the standard succeeds in a repo with no option reference" "0" "$?"
  check "and moves the stale pin of its own workflow to the pin the standard's workflows carry" \
    "$(grep -rhoE -m1 'uses: DeterminateSystems/determinate-nix-action@[0-9a-f]{40} # [^ ]+' "$standard_root/.github/workflows" | head -1)" \
    "$(grep -oE 'uses: .*' "$d/repo/.github/workflows/own.yml")"
  check "and says so" "1" "$(grep -c '^follow-the-standard: moved' "$d/out")"
fi

echo "Test 85: a consumer that builds nothing for this host has the standard's formatter and its dev shell with the consumer's own hooks here, and its packages and checks stay on its own systems"
d="$WORK/t85"
mkdir -p "$d/consumer" "$d/run" "$d/tmp"
sys=$(nix eval --impure --raw --expr 'builtins.currentSystem')
supported=$(nix eval --json "$standard_root#formatter" --apply 'builtins.attrNames' 2>"$d/supported.log")
other=$(nix eval --raw "$standard_root#formatter" --apply "f: builtins.head (builtins.filter (s: s != \"$sys\") (builtins.attrNames f))" 2>>"$d/supported.log")
cat >"$d/consumer/flake.nix" <<NIX
{
  inputs = {
    std.url = "git+file://$standard_root?shallow=1";
    nixpkgs.follows = "std/nixpkgs";
    flake-parts.follows = "std/flake-parts";
    git-hooks.follows = "std/git-hooks";
  };
  outputs =
    inputs:
    inputs.flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [ "$other" ];
      imports = [ inputs.std.flakeModules.base ];
      perSystem =
        { pkgs, ... }:
        {
          packages.default = pkgs.runCommand "never-built" { } "exit 1";
          pre-commit.settings.hooks.trim-trailing-whitespace.excludes = [ "^fixture-own-exclude$" ];
        };
    };
}
NIX
(cd "$d/consumer" && git init -q && git add -A &&
  git -c user.name=t -c user.email=t@localhost commit -q -m fixture) >"$d/setup.log" 2>&1
check "the fixture consumer declares only the other system" "0" "$?"
names() {
  nix eval --json "$d/consumer#$1" --apply 'builtins.attrNames' 2>>"$d/eval.log"
}
check "its packages stay on the one system it declares" "[\"$other\"]" "$(names packages)"
check "and so do its checks" "[\"$other\"]" "$(names checks)"
check "the formatter is there on every system the standard supports" "$supported" "$(names formatter)"
check "and so is the dev shell, which on this host is the standard's default alone" '["default"]' "$(names "devShells.$sys")"
(cd "$d/consumer" && TMPDIR="$d/tmp" nix fmt) >"$d/fmt.log" 2>&1
check "nix fmt runs on this host" "0" "$?"
(cd "$d/consumer" && TMPDIR="$d/tmp" XDG_RUNTIME_DIR="$d/run" nix develop -c true) >"$d/develop.log" 2>&1
check "the dev shell enters on this host" "0" "$?"
check "and installs the hooks the consumer declares, its own exclude included" "1" "$(grep -c 'fixture-own-exclude' "$d/consumer/.pre-commit-config.yaml")"
check "and the hook it installs runs a live program and that config" "" "$(bash "$standard_root/scripts/hook-live.sh" "$d/consumer")"
(cd "$d/consumer" && TMPDIR="$d/tmp" nix flake check) >"$d/check.log" 2>&1
check "nix flake check on this host builds none of the consumer's packages" "0" "$?"

echo "Test 86: the release's fleet check builds the changed checks the standard defines in a consumer, and only evaluates the consumer's own packages and checks"
d="$WORK/t86"
mkdir -p "$d/consumer" "$d/bin"
cat >"$d/consumer/flake.nix" <<NIX
{
  inputs = {
    std.url = "git+file://$standard_root?shallow=1";
    nixpkgs.follows = "std/nixpkgs";
    flake-parts.follows = "std/flake-parts";
    git-hooks.follows = "std/git-hooks";
  };
  outputs =
    inputs:
    inputs.flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [ "$sys" ];
      imports = [ inputs.std.flakeModules.base ];
      perSystem =
        { pkgs, self', ... }:
        {
          packages.default = pkgs.runCommand "consumer-package" { } "exit 1";
          checks.consumer-check = pkgs.runCommand "consumer-check" { } "exit 1";
          checks.std-named-like-the-standard = pkgs.runCommand "std-named-like-the-standard" { } "exit 1";
          std.detect.types-python = {
            mode = "report";
            paths = [ "." ];
            python = self'.packages.default;
          };
        };
    };
}
NIX
(cd "$d/consumer" && git init -q && git add -A &&
  git -c user.name=t -c user.email=t@localhost commit -q -m fixture) >"$d/setup.log" 2>&1
check "the fixture consumer is committed" "0" "$?"
real_nix=$(command -v nix)
cat >"$d/bin/nix" <<SH
#!/usr/bin/env bash
if [ "\$1" = build ]; then
  printf '%s\n' "\${@:2}" >>"$d/built"
  [ -z "\${STUB_BUILD_FAILS:-}" ]
  exit
fi
exec "$real_nix" "\$@"
SH
chmod +x "$d/bin/nix"
(
  # shellcheck source=/dev/null
  source "$standard_root/scripts/release.sh"
  flake="git+file://$d/consumer"
  eval_checks "$flake" >"$d/cand.json" 2>"$d/eval.log"
  check "the consumer's checks evaluate" "0" "$?"
  eval_packages "$flake" >"$d/packages.json" 2>>"$d/eval.log"
  check "and so do its packages" "0" "$?"
  marked() { jq -r --arg s "$sys" --arg n "$1" '.[$s][$n].standard' "$d/cand.json"; }
  check "a check the standard defines is marked as the standard's" "true" "$(marked std-conformance)"
  check "a detection the consumer switched on is too" "true" "$(marked std-detect-types-python)"
  check "the consumer's own check is not, even when its name starts like the standard's" "false false" "$(marked consumer-check) $(marked std-named-like-the-standard)"
  check "nor is the alias of its package" "false" "$(marked package-default)"
  package=$(jq -r --arg s "$sys" '.[$s].default' "$d/packages.json")
  detection=$(jq -r --arg s "$sys" '.[$s]["std-detect-types-python"].drv' "$d/cand.json")
  check "the detection's derivation needs the consumer's package" "1" "$(nix-store --query --requisites "$detection" | grep -cxF "$package")"
  echo '{}' >"$d/base.json"
  total=$(jq -r --arg s "$sys" '.[$s] | length' "$d/cand.json")
  expected=$(jq -r --arg s "$sys" '.[$s] | to_entries[] | select(.key | startswith("std-")) | select(.key != "std-named-like-the-standard" and .key != "std-detect-types-python") | .key' "$d/cand.json" | sort)
  counted=$(PATH="$d/bin:$PATH" fleet_check_system "$d/base.json" "$d/cand.json" "$d/packages.json" "$sys" 1 "$d/build.log")
  check "on a system this host builds, the standard's changed checks are built and the rest only evaluated" \
    "$sys $(wc -l <<<"$expected") $((total - $(wc -l <<<"$expected")))" "$counted"
  built=$(sed 's/\^\*$//' "$d/built" | grep '^/nix/store/' | while IFS= read -r drv; do
    jq -r --arg s "$sys" --arg d "$drv" '.[$s] | to_entries[] | select(.value.drv == $d) | .key' "$d/cand.json"
  done | sort)
  check "and what it builds is the checks the standard defines, but for the one that needs the consumer's package" "$expected" "$built"
  rm -f "$d/built"
  counted=$(PATH="$d/bin:$PATH" fleet_check_system "$d/base.json" "$d/cand.json" "$d/packages.json" "$sys" 0 "$d/build.log")
  check "on a system no host here builds, every changed check is evaluated and nothing is built" "$sys 0 $total absent" \
    "$counted $([ -e "$d/built" ] && echo present || echo absent)"
  cp "$d/cand.json" "$d/same.json"
  counted=$(PATH="$d/bin:$PATH" fleet_check_system "$d/same.json" "$d/cand.json" "$d/packages.json" "$sys" 1 "$d/build.log")
  check "an unchanged check is neither built nor counted" "$sys 0 0 absent" \
    "$counted $([ -e "$d/built" ] && echo present || echo absent)"
  PATH="$d/bin:$PATH" STUB_BUILD_FAILS=1 fleet_check_system "$d/base.json" "$d/cand.json" "$d/packages.json" "$sys" 1 "$d/build.log" >/dev/null
  check "a built check that fails fails the consumer" "2" "$?"
  printf '%s\n' "x86_64-linux 2 3" "aarch64-linux 0 4" "x86_64-linux 1 0" >"$d/counts"
  check "the tag message counts what was built and what only evaluated per system, and names a system no host here builds" \
    "- aarch64-linux: 0 built, 4 evaluated only, no host here builds it|- x86_64-linux: 3 built, 3 evaluated only" \
    "$(per_system "$d/counts" x86_64-linux i686-linux | paste -sd '|')"
  printf '%s %s\n' "$pass" "$fail" >"$d/counts.result"
)
read -r pass fail <"$d/counts.result"

echo "Test 87: a dev shell entered in a git worktree installs that worktree's hooks in its own hooks folder, prints no error, and leaves the main checkout's hooks alone"
d="$WORK/t87"
mkdir -p "$d/main" "$d/run" "$d/tmp"
hooked_consumer() { # hooked_consumer <dir> <trim-trailing-whitespace excludes, as Nix strings> <standard tree>
  cat >"$1/flake.nix" <<NIX
{
  inputs = {
    std.url = "git+file://$3?shallow=1";
    nixpkgs.follows = "std/nixpkgs";
    flake-parts.follows = "std/flake-parts";
    git-hooks.follows = "std/git-hooks";
  };
  outputs =
    inputs:
    inputs.flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [ "$sys" ];
      imports = [ inputs.std.flakeModules.base ];
      perSystem = _: {
        pre-commit.settings.hooks.trim-trailing-whitespace.excludes = [ $2 ];
      };
    };
}
NIX
}
enter() { # enter <checkout> <log>
  (cd "$1" && TMPDIR="$d/tmp" XDG_RUNTIME_DIR="$d/run" nix develop -c true) >"$2" 2>&1
}
hooked_consumer "$d/main" '"^LICENSE$"' "$standard_root"
printf '.devshell/\n.pre-commit-config.yaml\n' >"$d/main/.gitignore"
(cd "$d/main" && git init -q -b main && git config user.name t && git config user.email t@localhost &&
  git add -A && git commit -q -m fixture) >"$d/setup.log" 2>&1
check "the fixture consumer is committed" "0" "$?"
enter "$d/main" "$d/main.log"
check "the main checkout's dev shell enters" "0" "$?"
main_hooks() {
  git -C "$d/main" config --local --get-regexp '^hook\.'
  for hook in pre-commit commit-msg pre-push; do
    [ -f "$d/main/.git/hooks/$hook" ] || continue
    sha256sum "$d/main/.git/hooks/$hook"
    stat -c '%n %y' "$d/main/.git/hooks/$hook"
  done
}
side_installs() {
  local hook registered
  registered=$(git -C "$d/side" config --worktree --get-regexp '^hook\..*\.command$' 2>/dev/null)
  for hook in pre-commit commit-msg pre-push; do
    if grep -qsE -- '--config="?\.pre-commit-config\.yaml' "$own/$hook" ||
      grep -qE -- "--hook-type=$hook .*--config=\"?\.pre-commit-config\.yaml" <<<"$registered"; then
      printf '1 '
    else
      printf '0 '
    fi
  done
}
before=$(main_hooks)
git -C "$d/main" worktree add -q -b side "$d/side" >>"$d/setup.log" 2>&1
enter "$d/side" "$d/side.log"
check "the worktree's dev shell enters" "0" "$?"
check "and prints no error" "0" "$(grep -ci 'error' "$d/side.log")"
own="$(git -C "$d/side" rev-parse --absolute-git-dir)/hooks"
check "the worktree runs the hooks in its own folder" "$own" "$(git -C "$d/side" rev-parse --path-format=absolute --git-path hooks)"
check "where its dev shell installed them for its own config, as hook files or in the worktree's own git config" "1 1 1 " "$(side_installs)"
check "and the hook it installed runs a live program and that config" "" "$(bash "$standard_root/scripts/hook-live.sh" "$d/side")"
check "the main checkout's hooks are as they were" "$before" "$(main_hooks)"
check "and the main checkout still runs its own" "$d/main/.git/hooks" "$(git -C "$d/main" rev-parse --path-format=absolute --git-path hooks)"

echo "Test 88: a hook run from a checkout whose installed hook config is not the one its tree declares refuses before any other hook runs, names the refresh, and rewrites nothing"
d="$WORK/t88"
mkdir -p "$d/main" "$d/run" "$d/tmp" "$d/std"
shown_if_failed() { # shown_if_failed <status> <log> <what>
  [ "$1" -eq 0 ] || tail -n 40 "$2" | sed "s/^/    $3: /"
}
(cd "$standard_root" && git ls-files -z | tar --null -T - -cf - | tar -xf - -C "$d/std" &&
  cd "$d/std" && git init -q && git add -A && git -c user.name=t -c user.email=t@localhost commit -q -m standard) >"$d/setup.log" 2>&1
check "the standard is copied into a clean commit, as a CI checkout is" "0" "$?"
hooked_consumer "$d/main" '"^LICENSE$"' "$d/std"
printf '.devshell/\n.pre-commit-config.yaml\n' >"$d/main/.gitignore"
(cd "$d/main" && git init -q -b main && git config user.name t && git config user.email t@localhost &&
  git add -A && git commit -q -m fixture) >>"$d/setup.log" 2>&1
check "the fixture consumer is committed" "0" "$?"
enter "$d/main" "$d/main.log"
rc=$?
check "its dev shell installs the hooks of the config it declares" "0" "$rc"
shown_if_failed "$rc" "$d/main.log" enter
check "and, the standard being clean, writes the consumer's lock file as a CI run does" "yes" "$([ -e "$d/main/flake.lock" ] && echo yes || echo no)"
git clone -q "$d/main" "$d/other" >>"$d/setup.log" 2>&1
hooked_consumer "$d/other" '"^LICENSE$" "\\.patch$"' "$d/std"
(cd "$d/other" && git -c user.name=t -c user.email=t@localhost commit -qam 'exclude patches' &&
  git -C "$d/main" pull -q --ff-only "$d/other" main) >>"$d/setup.log" 2>&1
check "another clone moves the declared config on, and the checkout takes it without entering its dev shell" "1" "$(grep -c 'patch' "$d/main/flake.nix")"
printf 'context line \n' >"$d/main/x.patch"
printf 'feat(fixture): add a patch\n\nA patch keeps its context lines as they are.\n\nTest: none, a fixture\n' >"$d/message"
commit() { (cd "$d/main" && git add x.patch && PREK_HOME="$d/prek" PRE_COMMIT_HOME="$d/pre-commit" git commit -q -F "$d/message") >"$1" 2>&1; }
commit "$d/stale.log"
check "a commit from the stale checkout is refused" "1" "$?"
check "on one line that names the refresh" "1" "$(grep -c 'std-hooks-current: .*nix develop -c true' "$d/stale.log")"
check "before any other hook runs" "0" "$(grep -c 'trim-trailing-whitespace' "$d/stale.log")"
check "and the patch keeps its trailing space" "context line " "$(cat "$d/main/x.patch")"
enter "$d/main" "$d/refresh.log"
rc=$?
check "the dev shell refreshes the hooks" "0" "$rc"
shown_if_failed "$rc" "$d/refresh.log" enter
commit "$d/fresh.log"
rc=$?
check "then the same commit passes" "0" "$rc"
shown_if_failed "$rc" "$d/fresh.log" commit
if [ "$rc" -eq 0 ]; then
  committed=$(git -C "$d/main" show HEAD:x.patch)
else
  committed="no commit was made"
fi
check "and the config it declares leaves the patch as it was" "context line " "$committed"

echo "Test 89: the suite works in a folder under the repo's .devshell/work/, where its stubs can run, and git there never reaches the repo around it"
check "the work folder is under the repo's .devshell/work/" "yes" "$(case $WORK in "$standard_root/.devshell/work/"?*) echo yes ;; *) echo no ;; esac)"
mkdir -p "$WORK/t89/plain"
printf '#!/usr/bin/env bash\necho ran\n' >"$WORK/t89/stub"
chmod +x "$WORK/t89/stub"
check "a stub written there runs" "ran" "$("$WORK/t89/stub" 2>&1)"
check "git in a folder there that is no repository finds none above it" "128" "$(
  git -C "$WORK/t89/plain" rev-parse --show-toplevel >/dev/null 2>&1
  echo $?
)"

echo "Test 90: the updater and the heal write their outputs to GITHUB_OUTPUT or to their own stdout, the Update step reads no file under a fixed name, and a custom updater's outputs reach the step"
d="$WORK/t90"
mkdir -p "$d/bin" "$d/healless" "$d/repo/.github" "$d/repo/scripts"
cp -r "$FIXTURES/update-json/ambiguous" "$d/ambiguous"
(cd "$d/ambiguous" && env -u GITHUB_OUTPUT bash "$UPDATE" --check-config >"$d/outputs" 2>"$d/refusal")
check "the updater without GITHUB_OUTPUT refuses as it does with one" "1" "$?"
check "and prints its outputs on its stdout" "1" "$(grep -cx 'error_type=config-error' "$d/outputs")"
(cd "$d/ambiguous" && env -u GITHUB_OUTPUT bash "$UPDATE" --check-config >"$d/both" 2>&1)
check "with stdout and stderr in one file, both its outputs and its refusal stay there" "1 1" \
  "$(grep -cx 'error_type=config-error' "$d/both") $(grep -c 'is set in more than one file' "$d/both")"
check "the updater names no file under the temp directory" "0" "$(grep -c '/tmp/' "$UPDATE")"
(cd "$d/healless" && env -u GITHUB_OUTPUT bash "$HEAL" >"$d/heal" 2>&1)
check "heal-overlays with stdout and stderr in one file keeps both its outputs and its log line" "1 1 1" \
  "$(grep -cx 'kept=' "$d/heal") $(grep -cx 'healed=' "$d/heal") $(grep -c '^==> No overlays/' "$d/heal")"
awk '
  $0 == "      - name: Run the updater, retrying only a transient fetch failure" { inside = 1; next }
  inside && /^      - / { exit }
  inside && /^        run: \|$/ { body = 1; next }
  body { sub(/^          /, ""); print }
' "$standard_root/.github/workflows/package-update.yml" >"$d/step.sh"
check "the Update step reads no file under the temp directory" "0" "$(grep -c '/tmp/' "$d/step.sh")"
cat >"$d/bin/sudo" <<'SH'
#!/usr/bin/env bash
case $1 in
-n | mkdir | systemctl) exit 0 ;;
tee) exec cat >/dev/null ;;
esac
arguments=()
for argument in "$@"; do
  [ "$argument" != /proc/self/oom_score_adj ] || argument=/dev/null
  arguments+=("$argument")
done
exec env -i PATH="$PATH" "${arguments[@]}"
SH
cat >"$d/bin/systemd-run" <<'SH'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
  case $1 in
  -p) shift 2 ;;
  -*) shift ;;
  *) break ;;
  esac
done
exec "$@"
SH
printf '#!/usr/bin/env bash\n' >"$d/bin/systemctl"
chmod +x "$d/bin/"*
printf '{ "upstream": { "type": "custom" } }\n' >"$d/repo/.github/update.json"
cat >"$d/repo/scripts/update.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
OUTPUT_FILE="\${GITHUB_OUTPUT:-$d/update-outputs.env}"
: >"\$OUTPUT_FILE"
output() { echo "\$1=\$2" >>"\$OUTPUT_FILE"; }
output updated true
output new_version 2.0
SH
(cd "$d/repo" && PATH="$d/bin:$PATH" STD="$standard_root" LOG="$d/log" GITHUB_OUTPUT="$d/out" bash "$d/step.sh" >"$d/step.log" 2>&1)
check "a custom updater that falls back to a fixed file without GITHUB_OUTPUT runs in the Update step, through the budget whose sudo passes no environment" "0" "$?"
check "and its outputs reach the step's GITHUB_OUTPUT once each, beside the exit code" "updated=true|new_version=2.0|exit_code=0|" "$(tr '\n' '|' <"$d/out")"
check "and it never writes its fallback file" "no" "$([ -e "$d/update-outputs.env" ] && echo yes || echo no)"

echo "Test 91: std-home-proof runs the hooks a commit runs over every file of the fresh clone, fails when one fails, and names what they wrote in the home or left in the clone"
d="$WORK/t91"
mkdir -p "$d/bin" "$d/repo"
cat >"$d/bin/nix" <<'SH'
#!/usr/bin/env bash
[ "$1" = develop ] || exit 1
mkdir -p .devshell "$XDG_RUNTIME_DIR/d0a1b2c"
ln -sfnT "$XDG_RUNTIME_DIR/d0a1b2c" .devshell/tmp
ln -sfn "${0%/bin/nix}/hooks.yaml" .pre-commit-config.yaml
export TMPDIR="$XDG_RUNTIME_DIR/d0a1b2c" PREK_HOME="$PWD/.devshell/prek" PRE_COMMIT_HOME="$PWD/.devshell/pre-commit" XDG_CACHE_HOME="$PWD/.devshell/cache"
shift 3
exec "$@"
SH
cat >"$d/bin/hook" <<'SH'
#!/usr/bin/env bash
d=${0%/bin/hook}
echo ran >>"$d/ran"
if [ -e "$d/litter" ]; then : >left-by-a-hook.txt; fi
if [ -e "$d/declared" ]; then mkdir -p made && : >made/x; fi
if [ -e "$d/home" ]; then mkdir -p "$HOME/.hook-tool"; fi
if [ -e "$d/unpinned" ] && [ -z "${XDG_CACHE_HOME:-}" ]; then : >.tool-cache; fi
if [ -e "$d/outside-home" ] && [ -z "${PREK_HOME:-}" ]; then mkdir -p "$HOME/.other-tool"; fi
if [ -e "$d/fails" ]; then
  echo "hook: the fixture hook refused"
  exit 1
fi
SH
chmod +x "$d/bin/nix" "$d/bin/hook"
cat >"$d/hooks.yaml" <<YAML
repos:
  - repo: local
    hooks:
      - id: fixture
        name: fixture
        entry: $d/bin/hook
        language: system
        pass_filenames: false
        always_run: true
YAML
printf 'use flake\n' >"$d/repo/.envrc"
printf '.devshell/\n.pre-commit-config.yaml\n' >"$d/repo/.gitignore"
mkdir -p "$d/repo/.github"
printf '{"package":"f","upstream":{"type":"none"},"generated":["made/"]}\n' >"$d/repo/.github/update.json"
git -C "$d/repo" init -q
git -C "$d/repo" add .envrc .gitignore .github/update.json
git -C "$d/repo" -c user.name=t -c user.email=t@localhost commit -q -m fixture
hooked() {
  : >"$d/ran"
  (cd "$d/repo" && PATH="$d/bin:$PATH" "$proof") >"$d/$1.log" 2>&1
}
hooked clean
check "hooks that leave nothing pass" "0" "$?"
check "and they ran twice over the fresh clone, in the dev shell and outside it" "2" "$(wc -l <"$d/ran")"
check "and the proof says it ran them" "1" "$(grep -c '^std-home-proof: then ran the hooks a commit runs over every file' "$d/clean.log")"
check "and that it ran them outside the dev shell, where the hook tool's own state in the home is no finding" "1" \
  "$(grep -c '^std-home-proof: then ran the same hooks outside the dev shell' "$d/clean.log")"
: >"$d/litter"
hooked litter
check "a hook that leaves a file in the clone fails the proof" "1" "$?"
check "and the failure names the file, as left by the hooks" "1 1" \
  "$(grep -cx 'left-by-a-hook\.txt' "$d/litter.log") $(grep -c '^std-home-proof: ran the hooks a commit runs over every file in a fresh clone, and they left this untracked or ignored' "$d/litter.log")"
rm "$d/litter"
: >"$d/home"
hooked home
check "a hook that writes into the home fails the proof, naming what it wrote" "1 1" "$? $(grep -cx '\./\.hook-tool' "$d/home.log")"
rm "$d/home"
: >"$d/fails"
hooked fails
check "a hook that fails fails the proof, with the hook's own output" "1 1" "$? $(grep -c 'hook: the fixture hook refused' "$d/fails.log")"
rm "$d/fails"
: >"$d/unpinned"
hooked unpinned
check "a hook whose pin is only a variable of the dev shell fails the proof, which names what it left in the clone outside the shell" "1 1 1" \
  "$? $(grep -cx '\.tool-cache' "$d/unpinned.log") $(grep -c '^std-home-proof: ran the same hooks outside the dev shell in a fresh clone, and they left this untracked or ignored' "$d/unpinned.log")"
rm "$d/unpinned"
: >"$d/outside-home"
hooked outside-home
check "a hook that writes into the home outside the dev shell fails the proof, naming what it wrote" "1 1" "$? $(grep -cx '\./\.other-tool' "$d/outside-home.log")"
rm "$d/outside-home"
: >"$d/declared"
hooked declared
check "a hook that leaves a name the repo declares as generated passes" "0" "$?"
: >"$d/litter"
hooked declared-and-more
check "beside a declared name, a file the repo does not declare still fails the proof, which names that file alone" "1 1 0" \
  "$? $(grep -cx 'left-by-a-hook\.txt' "$d/declared-and-more.log") $(grep -cx 'made/' "$d/declared-and-more.log")"
rm "$d/litter" "$d/declared"
git init -q --bare "$d/remote.git"
git -C "$d/repo" remote add origin "$d/remote.git"
git -C "$d/repo" worktree add -q -b side "$d/side" 2>"$d/setup.log"
printf '#!/usr/bin/env bash\nexec "%s"\n' "$proof" >"$d/repo/.git/hooks/pre-push"
chmod +x "$d/repo/.git/hooks/pre-push"
cp "$d/repo/.git/config" "$d/config-before"
(cd "$d/side" && PATH="$d/bin:$PATH" git push -q origin side) >"$d/side.log" 2>&1
check "a push from a linked worktree, whose hooks git points at the real repository, passes" "0 side" "$? $(git -C "$d/remote.git" branch --format='%(refname:short)')"
check "and it leaves the settings of that repository as they were" "" "$(diff "$d/config-before" "$d/repo/.git/config")"
printf '{"package":"f","upstream":{"type":"none"},"generated":"made/"}\n' >"$d/repo/.github/update.json"
git -C "$d/repo" -c user.name=t -c user.email=t@localhost commit -q -m 'no list' .github/update.json
hooked no-list
check "a generated field that is no list fails the proof, which says so" "1 1" \
  "$? $(grep -cxF 'std-home-proof: could not read the names .github/update.json declares as generated' "$d/no-list.log")"

echo "Test 92: ruff run as its hook runs it, outside the dev shell, keeps its cache in .devshell/ruff of the repo it runs in, and the shell's RUFF_CACHE_DIR still names it inside"
d="$WORK/t92"
mkdir -p "$d/repo/src" "$d/shell"
ruff_bin="$(nix build --no-link --print-out-paths --inputs-from "$standard_root" nixpkgs#ruff 2>"$d/build.log")/bin/ruff"
check "ruff builds" "yes" "$([ -x "$ruff_bin" ] && echo yes || echo no)"
printf 'import os\n\nprint(os.sep)\n' >"$d/repo/src/a.py"
git -C "$d/repo" init -q
(cd "$d/repo" && env -u RUFF_CACHE_DIR "$ruff_bin" check --config "$standard_root/ruff.toml" src/a.py) >"$d/outside.log" 2>&1
check "outside the shell the hook's ruff passes a clean file" "0" "$?"
check "and keeps its cache in .devshell/ruff" "yes" "$([ -f "$d/repo/.devshell/ruff/CACHEDIR.TAG" ] && echo yes || echo no)"
check "and writes none at the top of the repo" "no" "$([ -e "$d/repo/.ruff_cache" ] && echo yes || echo no)"
rm -rf "$d/repo/.devshell" "$d/repo/.ruff_cache"
(cd "$d/repo" && RUFF_CACHE_DIR="$d/shell/ruff" "$ruff_bin" check --config "$standard_root/ruff.toml" src/a.py) >"$d/inside.log" 2>&1
check "inside the shell its RUFF_CACHE_DIR names the cache, and nothing lands in the repo" "0 yes no no" \
  "$? $([ -f "$d/shell/ruff/CACHEDIR.TAG" ] && echo yes || echo no) $([ -e "$d/repo/.devshell" ] && echo yes || echo no) $([ -e "$d/repo/.ruff_cache" ] && echo yes || echo no)"

echo "Test 101: the updater asks GitHub's API with the run's token and shows why a fetch failed"
for upstream in '"type": "github-release", "owner": "o", "repo": "r", "tagFilter": "^[0-9]"' \
  '"type": "github-tag", "owner": "o", "repo": "r"' \
  '"type": "github-commit", "owner": "o", "repo": "r", "branch": "main"'; do
  kind=$(sed -E 's/.*"type": "([^"]+)".*/\1/' <<<"$upstream")
  d="$WORK/t101-$kind"
  mkdir -p "$d/.github"
  printf '{ "package": "x", "upstream": { %s }, "packageFile": "version.json", "hashes": [] }\n' "$upstream" >"$d/.github/update.json"
  printf '{ "version": "2026.2", "rev": "x", "hash": "sha256-x", "date": "x" }\n' >"$d/version.json"
  : >"$d/args"
  GH_TOKEN=stub-run-token STUB_CURL_ARGS="$d/args" STUB_CURL_STATUS=403 run_update "$d"
  check "$kind: a refused fetch fails the updater as a fetch failure" "2" "$RC"
  check "$kind: the API was asked" "yes" "$(if grep -q 'api.github.com' "$d/args"; then echo yes; else echo no; fi)"
  check "$kind: every request to the API carries the run's token" "0" "$(grep 'api.github.com' "$d/args" | grep -vc 'Authorization: Bearer stub-run-token')"
  check "$kind: the log says what the API answered" "yes" "$(if grep -q 'returned error: 403' "$d/log"; then echo yes; else echo no; fi)"
  check "$kind: the token never reaches the log" "0" "$(grep -c 'stub-run-token' "$d/log")"
done
d="$WORK/t101-anonymous"
mkdir -p "$d/.github"
printf '{ "package": "x", "upstream": { "type": "github-tag", "owner": "o", "repo": "r" }, "packageFile": "version.json", "hashes": [] }\n' >"$d/.github/update.json"
printf '{ "version": "2026.2", "rev": "x", "hash": "sha256-x", "date": "x" }\n' >"$d/version.json"
: >"$d/args"
(
  unset GH_TOKEN GITHUB_TOKEN
  STUB_CURL_ARGS="$d/args" STUB_CURL_STATUS=403 run_update "$d"
)
check "without a token the updater asks the API anonymously" "yes 0" \
  "$(if grep -q 'api.github.com' "$d/args"; then echo yes; else echo no; fi) $(grep -c 'Authorization' "$d/args")"
updater_steps_without_token() {
  awk '
    /^      - name: / { if (runs && !token) print FILENAME ": " name; name = $0; runs = 0; token = 0 }
    /bash "\$updater"/ { runs = 1 }
    /GH_TOKEN: \$\{\{ github\.token \}\}/ { token = 1 }
    END { if (runs && !token) print FILENAME ": " name }
  ' "$1"
}
check "every workflow step that runs the updater hands it the run's token" "" \
  "$(for w in "$standard_root"/.github/workflows/package-*.yml; do updater_steps_without_token "$w"; done)"
check "the step check finds a step that runs the updater without the token" "1" \
  "$(printf "      - name: run\n        run: bash \"\$updater\"\n      - name: next\n" >"$d/workflow.yml" && updater_steps_without_token "$d/workflow.yml" | grep -c 'name: run')"

echo "Test 102: every job that builds checks or runs the updater first lets bwrap make a user namespace, through one script"
jobs_building_before_namespaces() {
  awk '
    /^  [A-Za-z0-9_-]+:$/ { job = $1; allowed = 0 }
    /allow-user-namespaces\.sh/ { allowed = 1 }
    /build-checks\.sh|bash "\$updater"/ { if (!allowed) print FILENAME ": " job }
  ' "$1" | sort -u
}
check "every such job runs allow-user-namespaces.sh before it builds or updates" "" \
  "$(for w in "$standard_root"/.github/workflows/package-*.yml; do jobs_building_before_namespaces "$w"; done)"
check "the restriction is lifted in one script, not copied into a workflow" "0" \
  "$(cat "$standard_root"/.github/workflows/*.yml | grep -c 'apparmor_restrict_unprivileged_userns')"
check "the job check finds a job that builds checks without lifting it" "1" \
  "$(printf "jobs:\n  build:\n    steps:\n      - run: bash \"\$STD/build-checks.sh\" x\n" >"$d/jobs.yml" && jobs_building_before_namespaces "$d/jobs.yml" | grep -c 'build:')"

echo "Test 103: a fix unit's age is read from git, so a fix unit that records its own date is refused"
d="$WORK/t103"
mkdir -p "$d/consumer/overlays"
sys=$(nix eval --impure --raw --expr 'builtins.currentSystem')
cat >"$d/consumer/flake.nix" <<NIX
{
  inputs = {
    std.url = "git+file://$standard_root?shallow=1";
    nixpkgs.follows = "std/nixpkgs";
    flake-parts.follows = "std/flake-parts";
    git-hooks.follows = "std/git-hooks";
  };
  outputs =
    inputs:
    inputs.flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [ "$sys" ];
      imports = [ inputs.std.flakeModules.base ];
    };
}
NIX
cat >"$d/consumer/overlays/undated.nix" <<'NIX'
{
  meta.reason = "a fix whose age git keeps";
  dropWhen = _pkgs: false;
  overlay = _final: _prev: { };
}
NIX
(cd "$d/consumer" && git init -q && git add -A && git -c user.name=t -c user.email=t@localhost commit -q -m fixture) >"$d/setup.log" 2>&1
(cd "$d/consumer" && nix build --no-link ".#checks.$sys.std-temporary-fixes") >"$d/undated.log" 2>&1
check "a fix unit without a date passes the fix-unit check" "0" "$?"
sed -i 's/meta.reason = "a fix whose age git keeps";/meta = { reason = "a fix that writes its age down"; added = "2000-01-01"; };/' "$d/consumer/overlays/undated.nix"
(cd "$d/consumer" && git add -A && git -c user.name=t -c user.email=t@localhost commit -q -m dated) >>"$d/setup.log" 2>&1
(cd "$d/consumer" && nix build --no-link ".#checks.$sys.std-temporary-fixes") >"$d/dated.log" 2>&1
check "a fix unit that records its own date is refused" "1" "$?"
check "and the refusal says the date is read from git" "yes" "$(if grep -q 'meta.added is not read' "$d/dated.log"; then echo yes; else echo no; fi)"

echo "Test 104: the whitespace hooks leave a patch file as it is, whose blank context lines carry one space"
d="$WORK/t104"
mkdir -p "$d/consumer"
sys=$(nix eval --impure --raw --expr 'builtins.currentSystem')
sed "s|\"\$sys\"|\"$sys\"|" "$WORK/t103/consumer/flake.nix" >"$d/consumer/flake.nix"
printf 'fix\n\n--- a/f\n+++ b/f\n@@ -1,3 +1,3 @@\n a\n \n-b\n+c\n' >"$d/consumer/fix.patch"
(cd "$d/consumer" && git init -q && git add -A && git -c user.name=t -c user.email=t@localhost commit -q -m fixture) >"$d/setup.log" 2>&1
(cd "$d/consumer" && nix build --no-link ".#checks.$sys.pre-commit") >"$d/build.log" 2>&1
check "the commit hooks pass a patch whose blank context line is a single space" "0" "$?"

echo "Test 105: fleet-audit counts a system as built only where the repo defines a check of its own, not on the checks the standard adds to every system"
d="$WORK/t105"
mkdir -p "$d/repos/halfbuilt/.github"
sys=$(nix eval --impure --raw --expr 'builtins.currentSystem')
other=$(nix eval --raw "$standard_root#formatter" --apply "f: builtins.head (builtins.filter (s: s != \"$sys\") (builtins.attrNames f))" 2>"$d/supported.log")
cat >"$d/repos/halfbuilt/flake.nix" <<NIX
{
  inputs = {
    std.url = "git+file://$standard_root?shallow=1";
    nixpkgs.follows = "std/nixpkgs";
    flake-parts.follows = "std/flake-parts";
    git-hooks.follows = "std/git-hooks";
  };
  outputs =
    inputs:
    inputs.flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [
        "$sys"
        "$other"
      ];
      imports = [ inputs.std.flakeModules.base ];
      perSystem =
        { pkgs, system, ... }:
        {
          checks = pkgs.lib.optionalAttrs (system == "$sys") { own = pkgs.emptyFile; };
        };
    };
}
NIX
printf '{"upstream":{"type":"none"}}\n' >"$d/repos/halfbuilt/.github/update.json"
(cd "$d/repos/halfbuilt" && git init -q && git add -A &&
  git -c user.name=t -c user.email=t@localhost commit -q -m fixture) >"$d/setup.log" 2>&1
mkdir -p "$d/repos/asleep/.github"
printf '{"package":"asleep","upstream":{"type":"none"},"dormant":"kept for reference"}\n' >"$d/repos/asleep/.github/update.json"
(cd "$d/repos/asleep" && git init -q) >>"$d/setup.log" 2>&1
(cd "$d" && PKG_REPOS_DIR="$d/repos" bash "$standard_root/scripts/fleet-audit.sh" --local --no-build >"$d/log" 2>&1)
check "the audit names a dormant repo as at rest and audits nothing of it" "1 0" "$(grep -c '^rest  asleep: kept for reference$' "$d/log") $(grep -cE '^(FAIL|warn|info|ok)  +asleep' "$d/log")"
check "the system with the repo's own check counts as built" "0" "$(grep -c "^FAIL  halfbuilt: does not build $sys " "$d/log")"
check "the system with only the standard's checks is named as not built" "1" \
  "$(grep -c "^FAIL  halfbuilt: does not build $other (no real output) and has no platforms reason" "$d/log")"

echo "Test 106: release.sh removes its work folder on every exit but a failed fleet check, whose logs it names"
d="$WORK/t106"
mkdir -p "$d/std" "$d/bin" "$d/tmp" "$d/repos" "$d/none"
(cd "$standard_root" && git ls-files -z | xargs -0 tar -cf -) | tar -xf - -C "$d/std"
(cd "$d/std" && git init -q -b main && git add -A && git -c user.name=t -c user.email=t@localhost commit -q -m fixture &&
  git clone -q --bare . "$d/origin.git" && git remote add origin "$d/origin.git" && git fetch -q origin) >"$d/setup.log" 2>&1
cat >"$d/bin/gh" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
"repo view") echo o/r ;;
"run list") echo completed/success ;;
*) exit 1 ;;
esac
SH
chmod +x "$d/bin/gh"
printf 'what it changes\n' >"$d/notes.md"
released() {
  (cd "$d" && PATH="$d/bin:$PATH" TMPDIR="$d/tmp" PKG_REPOS_DIR="$1" bash "$d/std/scripts/release.sh" v99.0.0 --notes "$d/notes.md" --dry-run >"$d/out" 2>&1)
}
released "$d/none"
check "a release that finds no consumer is refused, after its work folder was made" "1 1" "$? $(grep -c '^release: no consumer found under ' "$d/out")"
check "and leaves nothing in the temp directory" "0" "$(find "$d/tmp" -mindepth 1 -maxdepth 1 | wc -l)"
printf '#!/usr/bin/env bash\necho "the hook says no"\nexit 1\n' >"$d/std/.git/hooks/pre-push"
chmod +x "$d/std/.git/hooks/pre-push"
released "$d/none"
check "a release whose push a hook refuses is refused before the fleet is checked, and shows what the hook said" "1 1 0" \
  "$? $(grep -c '^the hook says no$' "$d/out") $(grep -c '^== release ' "$d/out")"
rm "$d/std/.git/hooks/pre-push"
mkdir -p "$d/repos/unreachable/.github"
printf '{"upstream":{"type":"none"}}\n' >"$d/repos/unreachable/.github/update.json"
(cd "$d/repos/unreachable" && git init -q && git remote add origin "$d/no-such-remote.git") >>"$d/setup.log" 2>&1
mkdir -p "$d/repos/asleep/.github"
printf '{"package":"asleep","upstream":{"type":"none"},"dormant":"kept for reference"}\n' >"$d/repos/asleep/.github/update.json"
(cd "$d/repos/asleep" && git init -q) >>"$d/setup.log" 2>&1
released "$d/repos"
check "a failed fleet check is refused and names the folder of its logs" "1 1" "$? $(grep -c "^FAILED 1 consumer(s); logs in $d/tmp/" "$d/out")"
check "and keeps that consumer's log there" "1" "$(find "$d/tmp" -name unreachable.log | wc -l)"
check "the fleet check names a dormant repo as at rest and checks nothing of it" "1" "$(grep -c '^rest  asleep: kept for reference$' "$d/out")"

echo "Test 107: fleet-roll.sh keeps every temp file in its one log folder, and removes that folder on every exit that names no failed repo"
d="$WORK/t107"
mkdir -p "$d/std" "$d/tmp" "$d/none" "$d/logdir"
(cd "$standard_root" && git ls-files -z | xargs -0 tar -cf -) | tar -xf - -C "$d/std"
(cd "$d/std" && git init -q -b main && git add -A && git -c user.name=t -c user.email=t@localhost commit -q -m fixture &&
  git clone -q --bare . "$d/origin.git" && git remote add origin "$d/origin.git" &&
  git checkout -q -b release && printf '{ }\n' >lib.nix && git -c user.name=t -c user.email=t@localhost commit -q -a -m "a release with no releaseUrl" &&
  git tag v0.0.1 && git push -q origin release v0.0.1 && git checkout -q main) >"$d/setup.log" 2>&1
(cd "$d" && TMPDIR="$d/tmp" PKG_REPOS_DIR="$d/none" bash "$d/std/scripts/fleet-roll.sh" >"$d/out" 2>&1)
check "a roll to a release that names no releaseUrl is refused, after its log folder was made" "2 1" "$? $(grep -c 'names no releaseUrl in lib.nix' "$d/out")"
check "and leaves nothing in the temp directory" "0" "$(find "$d/tmp" -mindepth 1 -maxdepth 1 | wc -l)"
(
  eval "$(sed -n '/^transient() {$/,/^}$/p' "$standard_root/scripts/fleet-roll.sh")"
  STD="$standard_root"
  printf 'error: unable to download: HTTP error 503\n' >"$d/build.log"
  LOGDIR="$d/logdir" TMPDIR="$d/tmp" transient "$d/build.log" >/dev/null 2>&1
  find "$d/tmp" -mindepth 1 -maxdepth 1 | wc -l >"$d/strays"
)
check "classifying a failed build leaves no file outside the log folder" "0" "$(cat "$d/strays")"
(cd "$d/std" && git init -q --bare "$d/released.git" && git remote set-url origin "$d/released.git" && git update-ref -d refs/remotes/origin/release &&
  git branch -q -f release main && git tag v0.0.2 main && git push -q origin main release v0.0.2) >>"$d/setup.log" 2>&1
mkdir -p "$d/fleet/asleep/.github"
printf '{"package":"asleep","upstream":{"type":"none"},"dormant":"kept for reference"}\n' >"$d/fleet/asleep/.github/update.json"
(cd "$d/fleet/asleep" && git init -q) >>"$d/setup.log" 2>&1
(cd "$d" && TMPDIR="$d/tmp" PKG_REPOS_DIR="$d/fleet" bash "$d/std/scripts/fleet-roll.sh" >"$d/roll.out" 2>&1)
check "a roll names a dormant repo as at rest, counts it and touches nothing of it" "0 1 1 ?? .github/" \
  "$? $(grep -c '^rest  asleep: kept for reference$' "$d/roll.out") $(grep -c 'dormant: 1 ' "$d/roll.out") $(git -C "$d/fleet/asleep" status --porcelain)"

echo "Test 108: one script lists the fleet and says which repos are dormant, by the field in update.json or by GitHub's archive flag"
d="$WORK/t108"
mkdir -p "$d/bin" "$d/repos"
consumer() {
  mkdir -p "$d/repos/$1/.github"
  printf '%s\n' "$2" >"$d/repos/$1/.github/update.json"
  (cd "$d/repos/$1" && git init -q && { [ -z "${3:-}" ] || git remote add origin "$3"; }) >>"$d/setup.log" 2>&1
}
consumer awake '{"package":"a","upstream":{"type":"none"}}'
consumer asleep '{"package":"b","upstream":{"type":"none"},"dormant":"kept for reference"}' https://github.com/o/asleep.git
consumer shelved '{"package":"c","upstream":{"type":"none"}}' https://github.com/o/shelved.git
consumer busy '{"package":"d","upstream":{"type":"none"}}' git@github.com:o/busy.git
consumer broken '{'
mkdir -p "$d/repos/notes" "$d/repos/unversioned/.github"
(cd "$d/repos/notes" && git init -q) >>"$d/setup.log" 2>&1
printf '{"package":"e","upstream":{"type":"none"}}\n' >"$d/repos/unversioned/.github/update.json"
cat >"$d/bin/gh" <<SH
#!/usr/bin/env bash
echo "\$*" >>"$d/gh.calls"
[ -z "\${GH_DOWN:-}" ] || { echo "gh: could not reach the forge" >&2; exit 1; }
case "\$*" in
"repo view "*shelved*" --json isArchived --jq .isArchived") echo true ;;
"repo view "*" --json isArchived --jq .isArchived") echo false ;;
*) exit 1 ;;
esac
SH
chmod +x "$d/bin/gh"
fleet() {
  : >"$d/gh.calls"
  PATH="$d/bin:$PATH" PKG_REPOS_DIR="$d/repos" bash "$standard_root/scripts/fleet-repos.sh" "$@" >"$d/out" 2>"$d/err"
}
fleet
check "every clone with an update.json is listed once with its state, and nothing else is" \
  "0 dormant asleep kept for reference|active awake |active broken |active busy |dormant shelved archived on GitHub|" \
  "$? $(tr '\t' ' ' <"$d/out" | tr '\n' '|')"
check "GitHub is asked only about a repo it hosts that the field left active" "2" "$(wc -l <"$d/gh.calls")"
check "an update.json that does not parse cannot say dormant, and that is said" "1" "$(grep -c 'broken/.github/update.json does not parse' "$d/err")"
fleet --local
check "--local asks GitHub nothing and goes by the field alone" "0 0 active" "$? $(wc -l <"$d/gh.calls") $(awk -F'\t' '$2 == "shelved" { print $1 }' "$d/out")"
GH_DOWN=1 fleet
check "a forge that does not answer fails the list, naming the repo and --local" "1 1" "$? $(grep -c 'could not ask GitHub whether busy is archived; --local asks nothing' "$d/err")"

echo "Test 109: the sync, the two schedule gates and the schema know a dormant repo"
PKG_REPOS_DIR="$d/repos" bash "$SYNC" --check asleep >"$d/sync.log" 2>&1
check "sync.sh leaves a dormant repo alone and says so" "0 1" "$? $(grep -c '^skip   asleep (dormant: kept for reference)$' "$d/sync.log")"
step_body() {
  awk -v name="$1" '$0 == "      - name: " name { f = 1 } f && /^ +run: \|$/ { r = 1; next } r && $0 != "" && $0 !~ /^          / { exit } r { sub(/^          /, ""); print }' "$2"
}
step_body "Apply the repository's update cadence" "$standard_root/.github/workflows/package-update.yml" >"$d/update-gate.sh"
step_body "Apply the repository's cadence" "$standard_root/.github/workflows/package-maintenance.yml" >"$d/maintenance-gate.sh"
gated() { # gated <repo> <event> <update|maintenance> [<branch the run was started on>]
  : >"$d/gate.out"
  (cd "$d/repos/$1" && CADENCE=daily EVENT=$2 GITHUB_REF_NAME=${4:-main} DEFAULT_BRANCH=main GITHUB_OUTPUT="$d/gate.out" bash "$d/$3-gate.sh" >"$d/gate.log" 2>&1)
  printf '%s %s' "$?" "$(sed -n 's/^run=//p' "$d/gate.out")"
}
for gate in update maintenance; do
  check "the $gate gate ends a scheduled run of a dormant repo" "0 no" "$(gated asleep schedule $gate)"
  check "and says why" "1" "$(grep -c 'dormant: kept for reference' "$d/gate.log")"
  check "the $gate gate runs a dormant repo that a person dispatched" "0 yes" "$(gated asleep workflow_dispatch $gate)"
  check "the $gate gate runs a scheduled run of an active repo" "0 yes" "$(gated awake schedule $gate)"
  check "the $gate gate stops a run started on another branch, whose work would land on the default one" "1 no 1" \
    "$(gated awake workflow_dispatch $gate update/foo-1.2) $(grep -c '^::error::this run was started on update/foo-1.2, but it writes to main' "$d/gate.log")"
done
check "both gates ask GitHub for the default branch" "2" \
  "$(cat "$standard_root"/.github/workflows/package-{update,maintenance}.yml | grep -cxF "          DEFAULT_BRANCH: \${{ github.event.repository.default_branch }}")"
check "and a run its gate stopped files no issue" "1" "$(grep -c "needs.update.result == 'failure' && needs.update.outputs.run != 'no'" "$standard_root/.github/workflows/package-update.yml")"
check "the Update job has the repo's files before its gate reads them" "checkout first" \
  "$(awk '/^      - uses: actions\/checkout@/ && !seen { print "checkout first"; seen = 1 } /- name: Apply the repository.s update cadence$/ && !seen { print "gate first"; seen = 1 }' "$standard_root/.github/workflows/package-update.yml")"
check "the Maintenance gate job fetches the one file it reads" "1" \
  "$(awk '/^  gate:$/ { f = 1; next } f && /^  [a-z]+:$/ { f = 0 } f' "$standard_root/.github/workflows/package-maintenance.yml" | grep -c 'sparse-checkout: .github/update.json')"
check "the schema holds dormant to a reason" "string 1" "$(jq -r '.properties.dormant | "\(.type) \(.minLength)"' "$standard_root/update.schema.json")"
check "a config pattern with the field is among those CI holds to the schema" "kept for reference" "$(jq -r '.dormant' "$standard_root/tests/configs/dormant.json" 2>&1)"

echo "Test 110: guiStartsBare passes a program that shows a window in a bare session and stays up, on Wayland or on X11 and however long the window takes, and fails one that shows none or exits"
d="$WORK/t110"
mkdir -p "$d"
pinned_nixpkgs=$(nix eval --impure --raw --expr "(builtins.getFlake \"$standard_root\").inputs.nixpkgs.outPath")
started_bare() {
  printf 'let pkgs = import (/. + "%s") { system = builtins.currentSystem; }; flower = pkgs.weston + "/bin/weston-flower"; in (import (/. + "%s/lib.nix")).guiStartsBare { inherit pkgs; app = pkgs.weston; seconds = 5; windowSeconds = %s; program = %s; %s }' \
    "$pinned_nixpkgs" "$standard_root" "${2:-60}" "$1" "${3:-}"
}
nix build --no-link --impure --expr "$(started_bare 'flower')" >"$d/shows.log" 2>&1
check "a program that shows a window and is still running at the end passes, in the Nix sandbox" "0" "$?"
nix build --no-link --impure --expr "$(started_bare 'pkgs.writeShellScript "slow" ("sleep 8; exec " + flower)')" >"$d/slow.log" 2>&1
check "a program whose window takes longer than it then has to stay up passes" "0" "$?"
nix build --no-link --impure --expr "$(started_bare 'pkgs.writeShellScript "by-session-type" ("printenv XDG_SESSION_TYPE | grep -x wayland && exec " + flower)')" >"$d/session-type.log" 2>&1
check "a program that picks Wayland by the session type a login sets finds it" "0" "$?"
nix build --no-link -L --impure --expr "$(started_bare "pkgs.writeShellScript \"xeyes-$this_run\" (\"exec \" + pkgs.xeyes + \"/bin/xeyes\")")" >"$d/x11.log" 2>&1
check "a program that only speaks X11 finds an X server, and the check says which of the two it took" "0 1" \
  "$? $(grep -c 'weston-.* showed a top-level window on X11 and was still running 5 seconds later' "$d/x11.log")"
nix build --no-link --impure --expr "$(started_bare 'pkgs.writeShellScript "idle" "exec sleep 600"' 5)" >"$d/idle.log" 2>&1
check "a program that keeps running and shows no window fails, and the failure says so" "1 1" \
  "$? $(grep -c 'FAIL: weston-.* kept running for 5 seconds and the compositor never showed a top-level window of it' "$d/idle.log")"
nix build --no-link --impure --expr "$(started_bare 'pkgs.coreutils + "/bin/false"')" >"$d/exits.log" 2>&1
check "a program that exits before it shows a window fails with its status" "1 1" \
  "$? $(grep -c 'FAIL: weston-.* exited with 1 and showed no window' "$d/exits.log")"
nix build --no-link --impure --expr "$(started_bare 'pkgs.writeShellScript "shows-then-exits" ("timeout 2 " + flower + "; exit 3")')" >"$d/crash.log" 2>&1
check "a program that shows a window and then exits fails with its status" "1 1" \
  "$? $(grep -c 'FAIL: weston-.* showed a window and then exited with 3, in' "$d/crash.log")"
asks_first='pkgs.writeShellScript "asks" ("command -v lspci || echo no GPU found; exec " + flower)'
nix build --no-link -L --impure --expr "$(started_bare "$asks_first" 60 'absent = { };')" >"$d/asks.log" 2>&1
check "with absent, a program that shows its window and asked for a command in vain fails, and the failure names the command" "1 1 1" \
  "$? $(grep -c '^gui-starts-bare.*showed a top-level window on Wayland' "$d/asks.log") $(grep -c '^gui-starts-bare.*FAIL: the program asked for the command lspci and' "$d/asks.log")"
nix build --no-link -L --impure --expr "$(started_bare "$asks_first" 60 'absent.lspci = "no GPU here";')" >"$d/declared.log" 2>&1
check "with that command declared absent it passes" "0" "$?"
with_entry() {
  printf 'import (/. + "%s/tests/fixtures/window-entry.nix") { nixpkgs = /. + "%s"; standard = /. + "%s"; entry = "%s"; class = "%s"; nameless = %s; }' \
    "$standard_root" "$pinned_nixpkgs" "$standard_root" "$1" "${2:-}" "${3:-false}"
}
nix build --no-link -L --impure --expr "$(with_entry flower)" >"$d/no-entry.log" 2>&1
check "a window whose application is no menu entry of the package fails, and the failure names it" "1 1" \
  "$? $(grep -c '^gui-starts-bare.*FAIL: the window of flower names org.freedesktop.weston.flower as its application' "$d/no-entry.log")"
nix build --no-link -L --impure --expr "$(with_entry flower "" true)" >"$d/nameless.log" 2>&1
check "a window that names no application fails, and the failure says that" "1 1" \
  "$? $(grep -c '^gui-starts-bare.*FAIL: the window of flower names no application, so' "$d/nameless.log")"
nix build --no-link --impure --expr "$(with_entry org.freedesktop.weston.flower)" >"$d/entry.log" 2>&1
check "one whose menu entry has the application's name passes" "0" "$?"
nix build --no-link --impure --expr "$(with_entry flower org.freedesktop.weston.flower)" >"$d/class.log" 2>&1
check "so does one whose menu entry names the application as StartupWMClass" "0" "$?"
check "the standard builds the helper as a check of its own, so CI runs it in the sandbox on every system it builds" "1" \
  "$(grep -c '^ *checks.gui-starts-bare = (import ./lib.nix).guiStartsBare {$' "$standard_root/flake.nix")"
echo "Test 111: a repo that opts into SecretSpec has its manifest loaded by the tool, every name it reads held to it, and its encrypted file left alone"
d="$WORK/t111"
mkdir -p "$d/consumer" "$d/plain"
sys=$(nix eval --impure --raw --expr 'builtins.currentSystem')
opted_in() {
  cat >"$d/consumer/flake.nix" <<NIX
{
  inputs = {
    std.url = "git+file://$standard_root?shallow=1";
    nixpkgs.follows = "std/nixpkgs";
    flake-parts.follows = "std/flake-parts";
    git-hooks.follows = "std/git-hooks";
  };
  outputs =
    inputs:
    inputs.flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [ "$sys" ];
      imports = [ inputs.std.flakeModules.base ];
      perSystem.std.secretspec = {
        enable = true;
        references = [ $1 ];
      };
    };
}
NIX
}
declared() {
  printf '[project]\nname = "fixture"\nrevision = "1.0"\n\n[profiles.default]\nAPI_KEY = { description = "the key the fixture reads"%s }\n' "$1" >"$d/consumer/secretspec.toml"
}
held() {
  (cd "$d/consumer" && git add -A && git -c user.name=t -c user.email=t@localhost commit -q --allow-empty -m "$1" &&
    nix build --no-link ".#checks.$sys.std-secretspec") >"$d/$1.log" 2>&1
}
opted_in '"API_KEY"'
declared ''
printf 'age-encryption.org/v1 \r\n-> te%s recipient  \nno newline at the end' h >"$d/consumer/vault.age"
(cd "$d/consumer" && git init -q) >"$d/setup.log" 2>&1
held declared
check "a manifest the tool loads, declaring every name the repo reads, passes" "0" "$?"
(cd "$d/consumer" && nix build --no-link ".#checks.$sys.pre-commit") >"$d/hooks.log" 2>&1
check "the whitespace hooks and the spell check leave an encrypted file as it is" "0" "$?"
check "the dev shell carries secretspec and age" "age secretspec" \
  "$(cd "$d/consumer" && nix eval --raw ".#devShells.$sys.default.nativeBuildInputs" --apply 'ps: builtins.concatStringsSep " " (builtins.sort builtins.lessThan (builtins.filter (n: n == "age" || n == "secretspec") (map (p: p.pname or "") ps)))' 2>"$d/shell.log")"
opted_in '"API_KEY" "OTHER_KEY"'
held undeclared
check "a name the repo reads and the manifest does not declare fails, and is named" "1 1" \
  "$? $(grep -c 'std-secretspec: the repo reads these names and secretspec.toml does not declare them: OTHER_KEY$' "$d/undeclared.log")"
opted_in '"API_KEY"'
declared ', colour = "red"'
held misspelled
check "a field the tool ignores fails, with what the tool said about it" "1 yes" \
  "$? $(if grep -q 'ignoring unknown secret field .colour.' "$d/misspelled.log"; then echo yes; else echo no; fi)"
printf '[project]\nname = "fixture"\n' >"$d/consumer/secretspec.toml"
held unloadable
check "a manifest the tool does not load fails, with the tool's own error" "1 1" \
  "$? $(grep -c 'std-secretspec: secretspec does not load secretspec.toml' "$d/unloadable.log")"
git -C "$d/consumer" rm -q --cached secretspec.toml
rm "$d/consumer/secretspec.toml"
held missing
check "a repo that opted in and has no manifest fails" "1 1" "$? $(grep -c 'std-secretspec: no secretspec.toml at the top of the repo' "$d/missing.log")"
sed '/perSystem.std.secretspec = {/,/};/d' "$d/consumer/flake.nix" >"$d/plain/flake.nix"
(cd "$d/plain" && git init -q && git add -A && git -c user.name=t -c user.email=t@localhost commit -q -m fixture) >>"$d/setup.log" 2>&1
check "a repo that did not opt in has no such check and no such tools in its shell" "false " \
  "$(cd "$d/plain" && nix eval ".#checks.$sys" --apply 'c: c ? std-secretspec' 2>"$d/plain.log") $(cd "$d/plain" && nix eval --raw ".#devShells.$sys.default.nativeBuildInputs" --apply 'ps: builtins.concatStringsSep " " (builtins.filter (n: n == "age" || n == "secretspec") (map (p: p.pname or "") ps))' 2>>"$d/plain.log")"
echo "Test 112: commandsParse passes scripts whose every command the packaged client takes, and fails when it cannot tell"
d="$WORK/t112"
mkdir -p "$d"
cat >"$d/picky.sh" <<'EOF'
case $1 in
set) exit 1 ;;
*)
  echo "unknown command $1" >&2
  exit 2
  ;;
esac
EOF
echo "exit 1" >"$d/takes-any.sh"
demo_from() {
  printf 'pkgs.writeShellScriptBin "demo" (builtins.readFile (/. + "%s"))' "$1"
}
parsed() {
  printf '%s\n' "${@:3}" | head -c -1 >"$d/$1.commands"
  nix build -L --no-link --impure --expr "$(printf 'let pkgs = import (/. + "%s") { system = builtins.currentSystem; }; in (import (/. + "%s/lib.nix")).commandsParse { inherit pkgs; name = "demo-commands-parse"; program = "demo"; client = %s; scripts = [ (pkgs.writeText "apply" (builtins.readFile (/. + "%s"))) ]; %s }' \
    "$pinned_nixpkgs" "$standard_root" "$2" "$d/$1.commands" "${pattern:-}")" >"$d/$1.log" 2>&1
}
parsed takes "$(demo_from "$d/picky.sh")" "  demo set volume 3" "echo $this_run" "demo set mute"
check "a script whose every command the client takes passes, with no daemon to answer" "0 1" \
  "$? $(grep -c '^demo-commands-parse> demo takes all 2 commands$' "$d/takes.log")"
parsed refuses "$(demo_from "$d/picky.sh")" "demo set volume 3" "demo unset mute"
check "a command the client refuses fails, and is named" "1 1" \
  "$? $(grep -c '^demo-commands-parse> demo ends with status 2 on: demo unset mute$' "$d/refuses.log")"
parsed empty "$(demo_from "$d/picky.sh")" "echo done"
check "a script with no command fails instead of passing on nothing" "1 1" \
  "$? $(grep -c '^demo-commands-parse> FAIL: no line of .* so there is no command to try$' "$d/empty.log")"
pattern='command = "^run (demo .*)$";' parsed wrapped "$(demo_from "$d/picky.sh")" "run demo set volume 3" "demo set mute"
check "a command the pattern leaves out fails, though the ones it finds are taken" "1 1 1" \
  "$? $(grep -c '^demo-commands-parse> demo set mute$' "$d/wrapped.log") $(grep -c '^demo-commands-parse> FAIL: .* matches none of these 1 lines, and each starts with demo$' "$d/wrapped.log")"
parsed blind "$(demo_from "$d/takes-any.sh")" "demo set volume 3"
check "a client that takes any command fails, because it could not refuse one" "1 1" \
  "$? $(grep -c '^demo-commands-parse> FAIL: demo does not refuse a command it does not have' "$d/blind.log")"
parsed gone pkgs.hello "demo set volume 3"
check "a client that is not in its package fails" "1 1" \
  "$? $(grep -c '^demo-commands-parse> demo ends with status 127 on: demo set volume 3$' "$d/gone.log")"
echo "Test 113: a command in a desktop session is judged by the status it ends with, also when systemd-run calls it a success"
d="$WORK/t113"
mkdir -p "$d"
cat >"$d/session.py" <<'PY'
import sys

sys.path.insert(0, sys.argv[1])

import std_desktop  # noqa: E402


class Machine:
    name = "machine"

    def __init__(self, *said):
        self.said = list(said)

    def wait_for_file(self, path):
        pass

    def wait_for_unit(self, unit, user):
        pass

    def execute(self, command):
        return self.said.pop(0)

    def succeed(self, command):
        status, output = self.execute(command)
        assert status == 0, output
        return output

    def wait_until_succeeds(self, command):
        while True:
            status, output = self.execute(command)
            if status == 0:
                return output


def told(status, output, by_systemd=0):
    return by_systemd, f"{output}\n{status}\n"


def questions_left_when_ready():
    machine = Machine(told(1, ""), told(0, "b true\n"))
    std_desktop.Plasma(machine, "alice", 1000).ready()
    return len(machine.said)


def run(*said):
    try:
        return std_desktop.Sway(Machine(said), "alice", 1000).run("grep x list")
    except AssertionError as error:
        return f"refused: {error}"


print(questions_left_when_ready())
print(repr(run(*told(0, "one\ntwo\n"))))
print(run(*told(1, "")))
print(run(0, ""))
PY
python3 -I "$d/session.py" "$standard_root/vm" >"$d/session.log" 2>&1
check "a desktop is ready once it answers, not once systemd-run says so" "0" "$(sed -n 1p "$d/session.log")"
check "what a command prints comes back unchanged" "'one\\ntwo\\n'" "$(sed -n 2p "$d/session.log")"
check "a command that fails is refused though systemd-run calls it a success" "refused: grep x list ended with status 1 and printed ''" "$(sed -n 3p "$d/session.log")"
check "a command that gives no status is refused" "refused: grep x list ended with status unknown and printed ''" "$(sed -n 4p "$d/session.log")"
echo "Test 114: a verified commit is pushed onto the commit it was built on, and the run starts once more when the branch has moved"
d="$WORK/t114"
mkdir -p "$d/bin"
cat >"$d/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CALLS"
SH
chmod +x "$d/bin/gh"
push_onto() { # push_onto <stands-still|moved|refuses> <event that started the run> -> its exit code
  rm -rf "$d/origin" "$d/run" "$d/other" "$d/calls" "$d/out"
  : >"$d/calls"
  : >"$d/out"
  git init -q --bare -b main "$d/origin"
  git clone -q "$d/origin" "$d/run" 2>/dev/null
  git -C "$d/run" -c user.name=t -c user.email=t@localhost commit -q --allow-empty -m base
  git -C "$d/run" push -q origin HEAD:main
  built_on=$(git -C "$d/run" rev-parse HEAD)
  git -C "$d/run" -c user.name=t -c user.email=t@localhost commit -q --allow-empty -m verified
  case "$1" in
  moved)
    git clone -q "$d/origin" "$d/other"
    git -C "$d/other" -c user.name=t -c user.email=t@localhost commit -q --allow-empty -m "pushed meanwhile"
    git -C "$d/other" push -q origin HEAD:main
    ;;
  refuses)
    printf '#!/usr/bin/env bash\nexit 1\n' >"$d/origin/hooks/pre-receive"
    chmod +x "$d/origin/hooks/pre-receive"
    ;;
  esac
  (cd "$d/run" && PATH="$d/bin:$PATH" CALLS="$d/calls" GITHUB_OUTPUT="$d/out" GITHUB_REPOSITORY=owner/repo \
    GITHUB_EVENT_NAME="$2" bash "$standard_root/push-verified.sh" "$built_on" main update-retry >"$d/log" 2>&1)
}
on_main() { git -C "$d/origin" log -1 --format=%s main; }
push_onto stands-still schedule
check "a branch that stood still gets the commit, and nothing is dispatched" "0 verified pushed=yes 0" \
  "$? $(on_main) $(cat "$d/out") $(wc -l <"$d/calls")"
push_onto moved schedule
check "a branch that moved keeps what was pushed, and the run starts once more" \
  "0 pushed meanwhile pushed=no api repos/owner/repo/dispatches -f event_type=update-retry" \
  "$? $(on_main) $(cat "$d/out") $(cat "$d/calls")"
check "the run says so" "1" "$(grep -c '^::notice::main moved from .* to .* while this run built' "$d/log")"
push_onto moved repository_dispatch
check "a retry that meets another push leaves the work to the next scheduled run" "0 pushed meanwhile pushed=no 0" \
  "$? $(on_main) $(cat "$d/out") $(wc -l <"$d/calls")"
push_onto refuses schedule
check "a push refused on a branch that stood still fails the run" "1 base  0" \
  "$? $(on_main) $(cat "$d/out") $(wc -l <"$d/calls")"
for called in "package-update.yml update-retry" "package-maintenance.yml maintenance-retry"; do
  read -r workflow retry <<<"$called"
  check "$workflow pushes through it, and closes no issue when nothing was pushed" "1 1 0" \
    "$(grep -cF "bash \"\$STD/push-verified.sh\" \"\$BUILT_ON\" \"\$BRANCH\" $retry" "$standard_root/.github/workflows/$workflow") $(
      grep -A3 'issues this clean run resolves' "$standard_root/.github/workflows/$workflow" | grep -c "steps.push.outputs.pushed != 'no'"
    ) $(grep -cF "git push origin \"HEAD:refs/heads/\$BRANCH\"" "$standard_root/.github/workflows/$workflow")"
done
echo "Test 115: a dev shell started in another repo's folder changes nothing there and says whose shell it is, and a clone of its own repo at another commit is its own"
d="$WORK/t115"
mkdir -p "$d/run" "$d/tmp" "$d/plain"
cat >"$d/state.sh" <<'SH'
printf '%s|%s\n' "$DEVSHELL_STATE" "${DEVSHELL_OF-unset}"
SH
start() { # start <flake> <folder> <log>
  (cd "$2" && TMPDIR="$d/tmp" XDG_RUNTIME_DIR="$d/run" nix develop "$1" -c bash "$d/state.sh") 2>"$3" | tail -n 1
}
holds() { # holds <repo>
  git -C "$1" config --local --list
  (cd "$1" && find . -printf '%p %y %l %s %T@\n' | sort)
}
for name in ours theirs; do
  mkdir "$d/$name"
  hooked_consumer "$d/$name" '"^LICENSE$"' "$standard_root"
  sed -i "1s/.*/{\n  description = \"the fixture called $name\";/" "$d/$name/flake.nix"
  printf '.devshell/\n.pre-commit-config.yaml\n' >"$d/$name/.gitignore"
  (cd "$d/$name" && git init -q -b main && git config user.name t && git config user.email t@localhost &&
    git add -A && git commit -q -m fixture) >>"$d/setup.log" 2>&1
  check "the shell of the repo called $name keeps its state in its own checkout" "$d/$name/.devshell|unset" "$(start "$d/$name" "$d/$name" "$d/$name.log")"
  check "installs its hooks there" "" "$(bash "$standard_root/scripts/hook-live.sh" "$d/$name")"
  check "and says nothing about another project" "0" "$(grep -c 'the fixture called' "$d/$name.log")"
done
before=$(holds "$d/theirs")
state=$(start "$d/ours" "$d/theirs" "$d/foreign.log")
check "a shell started in another repo's folder enters" "0" "$?"
check "and leaves every file, link, hook and setting there as it was" "" "$(diff <(printf '%s\n' "$before") <(holds "$d/theirs"))"
check "it says once whose shell it is and where it stands" "1" "$(grep -F 'the fixture called ours' "$d/foreign.log" | grep -cF "$d/theirs")"
check "and keeps its state under the runtime dir" "yes" "$(case $state in "$d/run/"?*"|unset") echo yes ;; *) echo no ;; esac)"
start "$d/ours" "$d/plain" "$d/plain.log" >/dev/null
check "a folder that is no repo stays empty" "" "$(ls -A "$d/plain")"
git clone -q "$d/ours" "$d/clone" >>"$d/setup.log" 2>&1
hooked_consumer "$d/clone" '"^LICENSE$" "\\.patch$"' "$standard_root"
sed -i '1s/.*/{\n  description = "the fixture called ours";/' "$d/clone/flake.nix"
check "a clone of its own repo with another flake.nix is its own checkout" "$d/clone/.devshell|unset" "$(start "$d/ours" "$d/clone" "$d/clone.log")"
check "and gets the hooks" "" "$(bash "$standard_root/scripts/hook-live.sh" "$d/clone")"
echo "Test 116: a job that installs Nix cannot write to the repo, and no checkout leaves its token on the disk"
d="$WORK/t116"
mkdir -p "$d"
cat >"$d/jobs.py" <<'PY'
import pathlib
import re
import sys

for path in map(pathlib.Path, sys.argv[1:]):
    head, _, jobs = path.read_text().partition("\njobs:\n")
    granted = re.search(r"^permissions:\n((?:  .*\n?)+)", head, re.M)
    for name, body in re.findall(r"^  ([a-z-]+):\n((?:(?:    .*)?\n?)*)", jobs, re.M):
        own = re.search(r"^    permissions:\n((?:      .*\n)+)", body, re.M)
        rights = (own or granted)[1].split()
        if "determinate-nix-action@" in body and "write" in rights:
            print(f"{path.name}: {name} installs Nix and may write")
        checkouts = body.count("actions/checkout@")
        if checkouts != body.count("persist-credentials: false"):
            print(f"{path.name}: {name} leaves its token on the disk")
        if checkouts and "write" in rights:
            print(f"{path.name}: {name} publishes", file=sys.stderr)
PY
judged() { python3 -I "$d/jobs.py" "$@" 2>"$d/publish.log" | paste -sd ' ' && [ "${PIPESTATUS[0]}" = 0 ] && echo "read them all"; }
check "no job of the shipped workflows does either" "read them all" "$(judged "$standard_root"/.github/workflows/*.yml | sed '/^$/d')"
check "and the jobs that write are the ones that publish or report" \
  "package-maintenance.yml: publish publishes package-maintenance.yml: report publishes package-update.yml: finish publishes" \
  "$(sort "$d/publish.log" | paste -sd ' ')"
check "every job runs on ubuntu-latest or on a runner declared-runners.sh names" "" \
  "$(grep -hE '^ +runs-on: ' "$standard_root"/.github/workflows/*.yml | grep -vE 'runs-on: (ubuntu-latest|\$\{\{ matrix\.os \}\})$')"
without_token() { grep -hE ' push (-f )?origin ' "$@" | grep -vE "git-credential' push |with_token push "; }
check "whatever pushes asks gh for the token" "" "$(without_token "$standard_root"/.github/workflows/*.yml "$standard_root/push-verified.sh")"
printf 'git push origin main\ngit -c user.name=x push -f origin main\n' >"$d/bare.sh"
check "and a push that does not is found" "2" "$(without_token "$d/bare.sh" | wc -l)"
sed 's/^  contents: read$/  contents: write/' "$standard_root/.github/workflows/package-update.yml" >"$d/wide.yml"
check "a write permission for the whole workflow is seen in the jobs that build" "wide.yml: update installs Nix and may write wide.yml: verify installs Nix and may write" \
  "$(judged "$d/wide.yml" | head -n 1)"
sed '0,/persist-credentials: false/{/persist-credentials: false/d}' "$standard_root/.github/workflows/package-ci.yml" >"$d/kept.yml"
check "a checkout that keeps its token is named with its job" "kept.yml: no-tracked-ignored-files leaves its token on the disk" "$(judged "$d/kept.yml" | head -n 1)"

echo "Test 117: a roll removes only what it wrote: a file a clone held stays when the release no longer ignores it, and an interrupt leaves a refused repo alone"
d="$WORK/t117"
mkdir -p "$d/std" "$d/tmp" "$d/bin" "$d/gitbin" "$d/programs/bin" "$d/fleet"
(cd "$standard_root" && git ls-files -z | xargs -0 tar -cf -) | tar -xf - -C "$d/std"
(cd "$d/std" && git init -q -b main && git add -A && git -c user.name=t -c user.email=t@localhost commit -q -m fixture &&
  git init -q --bare "$d/released.git" && git remote add origin "$d/released.git" &&
  git branch -q -f release main && git tag v0.0.2 main && git push -q origin main release v0.0.2) >"$d/setup.log" 2>&1
printf '#!/bin/sh\n' >"$d/programs/bin/pre-commit"
chmod +x "$d/programs/bin/pre-commit"
programs=$(nix-store --add "$d/programs")
printf 'repos: []\n' >"$d/config.yaml"
cat >"$d/bin/nix" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
"flake update")
  printf '{"nodes":{"std":{"locked":{"rev":"%s"}}}}\n' "$STUB_RELEASE_SHA" >flake.lock
  exit 0
  ;;
"develop --command")
  ln -sfn "$STUB_CONFIG" .pre-commit-config.yaml
  printf '#!/bin/sh\nexec %s/bin/pre-commit hook-impl --config=.pre-commit-config.yaml "$@"\n' "$STUB_PROGRAMS" >.git/hooks/pre-commit
  chmod +x .git/hooks/pre-commit
  exit 0
  ;;
esac
if [ "${1:-}" = eval ] && [ "${3:-}" = ".#checks" ]; then
  echo "error: flake does not provide attribute 'checks'" >&2
  exit 1
fi
exec "$STUB_REAL_NIX" "$@"
SH
cat >"$d/gitbin/git" <<'SH'
#!/usr/bin/env bash
if [ "$*" = "-C $STUB_REFUSED status --porcelain" ] && [ ! -e "$STUB_INTERRUPTED" ]; then
  : >"$STUB_INTERRUPTED"
  "$STUB_REAL_GIT" "$@"
  rc=$?
  roll=$PPID
  while above=$(awk '/^PPid:/ { print $2 }' "/proc/$roll/status") && grep -qa 'fleet-roll\.sh' "/proc/$above/cmdline"; do roll=$above; done
  kill -TERM "$roll"
  exit "$rc"
fi
exec "$STUB_REAL_GIT" "$@"
SH
chmod +x "$d/bin/nix" "$d/gitbin/git"
consumer_on_an_older_release() {
  local r="$d/fleet/$1"
  mkdir -p "$r/.github"
  printf '{"package":"%s","upstream":{"type":"none"}}\n' "$1" >"$r/.github/update.json"
  printf '{\n  inputs.std.url = "github:Daaboulex/nix-packaging-standard/release";\n  outputs = _: { };\n}\n' >"$r/flake.nix"
  printf '{"nodes":{"std":{"locked":{"rev":"0000000000000000000000000000000000000000"}}}}\n' >"$r/flake.lock"
  {
    cat "$standard_root/.gitignore"
    printf '.planning/\n'
  } >"$r/.gitignore"
  (cd "$r" && git init -q -b main && git add -A && git -c user.name=t -c user.email=t@localhost commit -q -m base) >>"$d/setup.log" 2>&1
}
real_nix=$(command -v nix)
real_git=$(command -v git)
released=$(git -C "$d/std" rev-parse main)
roll_the_fixture() {
  (cd "$d" && PATH="$1$d/bin:$PATH" TMPDIR="$d/tmp" PKG_REPOS_DIR="$d/fleet" \
    STUB_REAL_NIX="$real_nix" STUB_REAL_GIT="$real_git" STUB_PROGRAMS="$programs" STUB_CONFIG="$d/config.yaml" \
    STUB_RELEASE_SHA="$released" STUB_REFUSED="$d/fleet/refused" STUB_INTERRUPTED="$d/interrupted" \
    bash "$d/std/scripts/fleet-roll.sh" --skip-build "$2")
}
consumer_on_an_older_release holds
mkdir -p "$d/fleet/holds/.planning"
printf 'kept\n' >"$d/fleet/holds/.planning/notes.md"
check "the fixture clone is clean while its own ignore list hides the held file" "" "$(git -C "$d/fleet/holds" status --porcelain)"
roll_the_fixture "" holds >"$d/dry.out" 2>&1
check "a dry run to a release that no longer ignores a held file fails that repo and names the file" "1 1" \
  "$? $(grep -c '^FAIL  holds: .*\.planning/notes\.md' "$d/dry.out")"
check "the held file is still there, with what it held" "kept" "$(cat "$d/fleet/holds/.planning/notes.md" 2>/dev/null)"
check "the ignore list is the committed one again, so the clone is clean" "1 " \
  "$(grep -cxF '.planning/' "$d/fleet/holds/.gitignore") $(git -C "$d/fleet/holds" status --porcelain)"
check "and what the sync wrote is gone" "absent" "$([ -e "$d/fleet/holds/AGENTS.md" ] && echo present || echo absent)"

consumer_on_an_older_release plain
roll_the_fixture "" plain >"$d/plain.out" 2>&1
check "a dry run of a clone that holds nothing else rolls and restores it" "0 1 " \
  "$? $(grep -c '^  restored: clean$' "$d/plain.out") $(git -C "$d/fleet/plain" status --porcelain)"

consumer_on_an_older_release refused
printf 'local work\n' >"$d/fleet/refused/work.txt"
printf '\n' >>"$d/fleet/refused/flake.nix"
before=$(git -C "$d/fleet/refused" status --porcelain)
roll_the_fixture "$d/gitbin:" refused >"$d/interrupt.out" 2>&1
check "the roll was interrupted right after it read the refused clone's state" "present" "$([ -e "$d/interrupted" ] && echo present || echo absent)"
check "an interrupted roll leaves the local work of a repo it refused as not clean" "local work" "$(cat "$d/fleet/refused/work.txt" 2>/dev/null)"
check "and its changed file stays changed" "$before" "$(git -C "$d/fleet/refused" status --porcelain)"

echo "Test 118: fleet-audit names a clone with no remote whose nixpkgs is older than 30 days, since no scheduled refresh reaches it"
d="$WORK/t118"
mkdir -p "$d/repos"
locked_days_ago() {
  local r="$d/repos/$1"
  mkdir -p "$r/.github"
  printf '{"package":"%s","upstream":{"type":"none"}}\n' "$1" >"$r/.github/update.json"
  jq -n --argjson at "$(($(date +%s) - $2 * 86400))" \
    '{nodes: {root: {inputs: {nixpkgs: "nixpkgs_2"}}, nixpkgs: {locked: {lastModified: 0}}, nixpkgs_2: {locked: {lastModified: $at}}}, root: "root"}' >"$r/flake.lock"
  git init -q -b main "$r"
  [ -z "${3:-}" ] || git -C "$r" remote add origin "$3"
}
locked_days_ago stale 31
locked_days_ago fresh 29
locked_days_ago refreshed 90 https://github.com/o/refreshed.git
locked_days_ago unlocked 1
printf '{\n' >"$d/repos/unlocked/flake.lock"
locked_days_ago own 1
printf '{"nodes":{"root":{"inputs":{"std":"std"}}},"root":"root"}\n' >"$d/repos/own/flake.lock"
(cd "$d" && PKG_REPOS_DIR="$d/repos" bash "$standard_root/scripts/fleet-audit.sh" --local --skip-nix >"$d/audit" 2>&1)
sed -n '/^== local clones with no remote hold a nixpkgs/,/^== local clones keep/p' "$d/audit" >"$d/section"
check "a clone with no remote and a nixpkgs of 31 days is named with the way out" "1" \
  "$(grep -cxF 'FAIL  stale: it has no remote, so no Maintenance run refreshes its lock, and its nixpkgs is 31 days old; run nix flake update and the check there' "$d/section")"
check "one of 29 days passes" "1" "$(grep -c '^ok    fresh: ' "$d/section")"
check "a clone with a remote is left to its Maintenance run" "0" "$(grep -c 'refreshed' "$d/section")"
check "a lock that cannot be read is said, and does not pass" "1 0" "$(grep -c '^FAIL  unlocked: could not read ' "$d/section") $(grep -c '^ok    unlocked' "$d/section")"
check "a flake with no nixpkgs input of its own passes" "1" "$(grep -c '^ok    own: ' "$d/section")"

echo "Test 119: runtimeLookups fails a program that asked for a command or a library it could not find, and one whose declared gap is closed"
d="$WORK/t119"
mkdir -p "$d"
looked_up() {
  nix build --no-link -L --impure --expr "import $standard_root/tests/fixtures/runtime-lookups.nix { nixpkgs = $pinned_nixpkgs; standard = $standard_root; run = \"$this_run\"; which = \"$1\"; }" >"$d/$1.log" 2>&1
}
looked_up asks
check "a program that shrugs off a missing command fails, and the failure names the command" "1 1" \
  "$? $(grep -c '^lookups.*FAIL: the program asked for the command lspci and' "$d/asks.log")"
looked_up opens
check "so does one that shrugs off a missing library, and nothing else it probed is named, nor the one name no system has" "1 1 1" \
  "$? $(grep -c '^lookups.*FAIL: ' "$d/opens.log") $(grep -c '^lookups.*FAIL: the program asked for the library libabsent.so.7 and' "$d/opens.log")"
looked_up probes
check "a program that tries a library by version until one answers passes" "0" "$?"
looked_up python
check "a Python in two folders, which looks for its own files beside itself, passes" "0" "$?"
looked_up has
check "a program that was given the command passes" "0" "$?"
looked_up declared
check "a gap declared with its reason passes and is said" "0 1" "$? $(grep -c 'ok: the command lspci is missing, as declared: no GPU here' "$d/declared.log")"
looked_up stale
check "a declared gap the program no longer has fails" "1 1" "$? $(grep -c '^lookups.*FAIL: absent names the command lspci, and the program found it' "$d/stale.log")"
looked_up staleLibrary
check "and so does a declared library" "1 1" "$? $(grep -c '^lookups.*FAIL: absent names the library libz.so.1, and the program found it' "$d/staleLibrary.log")"
looked_up nothing
check "a script that traces no program fails" "1 1" "$? $(grep -c '^lookups.*FAIL: the script traced no program' "$d/nothing.log")"
looked_up broken
check "a script that fails fails the check with its status" "1 1" "$? $(grep -c '^lookups.*FAIL: the script ended with 1 ' "$d/broken.log")"

echo
echo "------------------------------------------"
echo "passed: $pass   failed: $fail"
[ "$fail" -eq 0 ]
