#!/usr/bin/env bash
set -euo pipefail

# Canonical auto-updater — Nix Packaging Standard.
#
# Reads config from .github/update.json (schema: update.schema.json in the
# canonical repo). Contract: exit 0 = success / no update, exit 1 = update
# failed, exit 2 = network or API error (retry next run).

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  : >"$GITHUB_OUTPUT"
  exec {outputs}>>"$GITHUB_OUTPUT"
else
  exec {outputs}>&1
fi
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

output() {
  case "$2" in
  *$'\n'*)
    echo "::error::output $1 would carry a line break, which breaks the step's outputs: $2" >&2
    exit 1
    ;;
  esac
  echo "$1=$2" >&"$outputs"
}
log() { echo "==> $*" >&2; }
warn() { echo "::warning::$*" >&2; }
err() { echo "::error::$*" >&2; }

MODE=update
case "${1-}" in
"") ;;
--check-config) MODE=check-config ;;
--rehearse) MODE=rehearse ;;
*)
  err "update.sh: argument '$1' is none of --check-config, --rehearse"
  exit 1
  ;;
esac
if [ "$MODE" = rehearse ]; then
  if ! UNCOMMITTED=$(git status --porcelain --untracked-files=no); then
    err "update.sh --rehearse compares its rewrite with git's HEAD, and git cannot read the tree at $PWD"
    exit 1
  fi
  if [ -n "$UNCOMMITTED" ]; then
    err "update.sh --rehearse compares its rewrite with git's HEAD, so every tracked file must be as committed; changed: $(tr '\n' ' ' <<<"$UNCOMMITTED")"
    exit 1
  fi
fi

# check_suite — run the flake check the way the build step is run, and report
# what actually failed. A flake check BUILDS its check derivations, so a
# builder failure surfaces here and never reaches the build step below;
# calling every red check an evaluation failure sends the reader to the wrong
# place. --no-eval-cache stops a cached evaluation reporting green, and
# --print-build-logs puts the builder's own output in the log the workflow
# classifies.
check_suite() {
  local clog="$scratch/check-suite.log" rc
  nix flake check --keep-going --no-eval-cache --print-build-logs 2>&1 | tee "$clog"
  rc=${PIPESTATUS[0]}
  if [ "$rc" -eq 0 ]; then
    return 0
  fi
  err "Check suite failed"
  local plain
  plain=$(sed 's/\x1b\[[0-9;]*m//g' "$clog")
  if grep -qE "Cannot build '/nix/store/[^']+\.drv'" <<<"$plain"; then
    output "error_type" "build-error"
  else
    output "error_type" "eval-error"
  fi
  return 1
}

heal_fixes() {
  [ "$MODE" != rehearse ] || return 0
  local heal_outputs
  heal_outputs=$(mktemp -p "$scratch")
  log "Heal: the temporary fixes in overlays/, judged against the moved source"
  if ! GITHUB_OUTPUT="$heal_outputs" bash "$here/heal-overlays.sh"; then
    err "heal-overlays.sh could not judge the temporary fixes against the moved source"
    output "error_type" "config-error"
    return 1
  fi
}

rehearse_sources() {
  [ "$MODE" = rehearse ] || return 0
  log "Rehearsal: this repo has no updater path to run, so the check suite alone fetches every source this store lacks"
  check_suite
}

sri_hashes_of_stdin() {
  local rc=0
  grep -oP '(?<![[:alnum:]_-])(md5|sha1|sha256|sha512)-[A-Za-z0-9+/]+=*' | sort -u || rc=$?
  [ "$rc" -le 1 ] || return "$rc"
}

rehearsal_matches_commit() {
  local rewritten file committed now hash_moved=no
  if ! rewritten=$(git diff --name-only HEAD); then
    err "rehearsal: git could not compare the tree with HEAD"
    return 1
  fi
  if [ -z "$rewritten" ]; then
    log "Rehearsal: the update to the pinned $1 reproduced what is committed"
    return 0
  fi
  git diff HEAD >&2
  while IFS= read -r file; do
    if ! committed=$(git show "HEAD:$file" | sri_hashes_of_stdin); then
      err "rehearsal: the hashes $file holds in HEAD could not be read"
      return 1
    fi
    now=""
    if [ -e "$file" ] && ! now=$(sri_hashes_of_stdin <"$file"); then
      err "rehearsal: the hashes the rewritten $file holds could not be read"
      return 1
    fi
    [ "$committed" = "$now" ] || hash_moved=yes
  done <<<"$rewritten"
  if [ "$hash_moved" = yes ]; then
    err "rehearsal: the update to the pinned $1 rewrote ${rewritten//$'\n'/ }, so what is committed is not what the sources yield now"
    output "error_type" "upstream-rerelease-hash-mismatch"
    return 1
  fi
  echo "::notice::rehearsal: the updater this lock pins writes ${rewritten//$'\n'/ } differently with the same sources" >&2
  log "Rehearsal: the update to the pinned $1 rewrote ${rewritten//$'\n'/ } with every hash as committed, so the updater writes them differently and nothing upstream moved; the rewrite stays in the tree for the lock update to carry"
  return 0
}

# re_esc <str> — backslash-escape every regex metacharacter so a dynamic
# string (a Nix identifier from update.json) is matched literally in
# grep -P, sed -E, and plain sed expressions. Nix identifiers only contain
# [A-Za-z0-9_'-]; escaping is defensive, not strictly required, but cheap.
re_esc() { printf '%s' "$1" | sed 's/[^[:alnum:]_]/\\&/g'; }

# regex-escape the current version so dots etc. are literal in the sed match.
esc() { printf '%s' "$1" | sed 's/[][\\.^$*/]/\\&/g'; }

replace_version_literal() {
  local from_re to_re
  from_re=$(esc "$1")
  # Preserve the `<attr> = ` / `<attr> ? ` prefix; swap only the quoted value.
  # The leading `\b` word boundary mirrors the read-side lookbehind so a
  # short attr (`version`) cannot match the tail of an identifier
  # (`myversion`); it must not be a `|` alternation — `|` is the s delimiter.
  sed -i -E "s|\b(${VERSION_ATTR_RE}[[:space:]]*[?=][[:space:]]*)\"${from_re}\"|\1\"$2\"|" \
    "$VERSION_FILE"
  # Confirm the new value landed on the target attr — not merely somewhere
  # in the file (a hash or a dependency string could match a bare literal).
  to_re=$(re_esc "$2")
  if ! grep -qP "(?<![A-Za-z_])${VERSION_ATTR_RE}\s*[?=]\s*\"${to_re}\"" "$VERSION_FILE"; then
    err "Version write did not take effect on attr '$VERSION_ATTR' in $VERSION_FILE"
    output "error_type" "version-write"
    exit 1
  fi
}

# read_current_rev — the package's own src rev, from either shape a repo may
# carry it in: a `rev = "..."` Nix literal, or version.json's .rev key.
read_current_rev() {
  [ -f "$REV_FILE" ] || return 0
  if [[ "$REV_FILE" == *.json ]]; then
    jq -r '.rev // empty' "$REV_FILE" 2>/dev/null || true
  else
    grep -oP 'rev\s*=\s*"\K[^"]+' "$REV_FILE" 2>/dev/null | head -1 || true
  fi
}

# verify_artifact — build .#default and assert the configured artifact exists.
# Shared by the nix-update shim (standard case) and the full path, so both honor
# verify.binary / verify.check = elf | wrapper | desktop | eval identically.
verify_artifact() {
  local VERIFY_BINARY VERIFY_CHECK FOUND MISSING f
  local -a VERIFY_ARGS
  VERIFY_BINARY=$(echo "$CONFIG" | jq -r '.verify.binary // empty')
  read -ra VERIFY_ARGS <<<"$(echo "$CONFIG" | jq -r '.verify.args // "--version"')"
  VERIFY_CHECK=$(echo "$CONFIG" | jq -r '.verify.check // empty')
  if { [ -n "$VERIFY_BINARY" ] || [ "$VERIFY_CHECK" = "elf" ]; } && ! command -v file >/dev/null; then
    err "Artifact verification reads ELF headers with the 'file' tool, which is not on PATH"
    output "error_type" "verification-error"
    exit 1
  fi
  nix build .#default
  if [ -n "$VERIFY_BINARY" ]; then
    ./result/bin/"$VERIFY_BINARY" "${VERIFY_ARGS[@]}" 2>&1 || {
      err "Binary verification failed"
      output "error_type" "verification-error"
      exit 1
    }
    ftype=$(file ./result/bin/"$VERIFY_BINARY" 2>/dev/null || true)
    if grep -q ELF <<<"$ftype"; then
      MISSING=$(ldd ./result/bin/"$VERIFY_BINARY" 2>&1 | grep "not found" || true)
      [ -n "$MISSING" ] && {
        err "Missing shared libraries: $MISSING"
        output "error_type" "missing-deps"
        exit 1
      }
    fi
  elif [ "$VERIFY_CHECK" = "elf" ]; then
    FOUND=""
    while IFS= read -r f; do
      ftype=$(file "$f" 2>/dev/null || true)
      if grep -q ELF <<<"$ftype"; then
        FOUND="$f"
        break
      fi
    done < <(find result/bin/ result/lib/ -type f 2>/dev/null)
    [ -z "$FOUND" ] && {
      err "No ELF artifact found under result/bin or result/lib"
      output "error_type" "verification-error"
      exit 1
    }
  elif [ "$VERIFY_CHECK" = "wrapper" ]; then
    FOUND=$(find result/bin/ \( -type f -o -type l \) 2>/dev/null | head -1 || true)
    { [ -n "$FOUND" ] && [ -x "$FOUND" ]; } || {
      err "No executable wrapper found under result/bin"
      output "error_type" "verification-error"
      exit 1
    }
  elif [ "$VERIFY_CHECK" = "desktop" ]; then
    if ! FOUND=$(find result/share/applications/ -name "*.desktop") || [ -z "$FOUND" ]; then
      err "No desktop file found under result/share/applications"
      output "error_type" "verification-error"
      exit 1
    fi
  fi
  rm -f result
}

# --- Read config ---------------------------------------------------------
if [ ! -f .github/update.json ]; then
  log "No .github/update.json — skipping update"
  output "updated" "false"
  exit 0
fi

CONFIG=$(cat .github/update.json)
UPSTREAM_TYPE=$(echo "$CONFIG" | jq -r '.upstream.type')
PACKAGE=$(echo "$CONFIG" | jq -r '.package')
# packageFile: legacy default for hashes/build. versionFile/versionAttr
# locate the canonical package version (may differ — e.g. version literal in
# flake.nix while package.nix only takes it as an argument).
PACKAGE_FILE=$(echo "$CONFIG" | jq -r '.packageFile // "package.nix"')
VERSION_FILE=$(echo "$CONFIG" | jq -r --arg d "$PACKAGE_FILE" '.versionFile // $d')
VERSION_ATTR=$(echo "$CONFIG" | jq -r '.versionAttr // "version"')
VERSION_ATTR_RE=$(re_esc "$VERSION_ATTR")
# versionScheme: "literal" (default) writes the upstream string verbatim;
# "unstable-date" writes "<latest-tag>-unstable-<YYYY-MM-DD>" for
# commit-tracked repos (nixpkgs VCS-snapshot convention) — see below.
VERSION_SCHEME=$(echo "$CONFIG" | jq -r '.versionScheme // "literal"')
# revFile: file holding the package's own src `rev` literal (commit-tracked
# upstreams). Defaults to the version file; set it explicitly when a repo
# carries several `rev = "..."` literals (e.g. a bundled dependency's rev)
# so the updater bumps the package src rev and not a dependency's.
REV_FILE=$(echo "$CONFIG" | jq -r --arg d "$VERSION_FILE" '.revFile // $d')
# tagFilter: ERE matched against release/tag names for github-release and
# github-tag types (default ".*"). Lets a repo whose upstream publishes tags in
# several namespaces (desktop "2026.2" vs "android/2026.5") pin to the ones it
# packages — GitHub's "latest" flag can otherwise select a foreign namespace.
TAG_FILTER=$(echo "$CONFIG" | jq -r '.upstream.tagFilter // ".*"')
# How many 100-item pages of the tag/release list to search for a tagFilter
# match before giving up. Bounds fetch_paged_match so a filter that can never
# match still terminates instead of walking an unbounded history.
TAG_PAGE_LIMIT=10
# trackOnly: for hand-mirrored repos with no buildable artifact (the package is
# a reimplementation, not a fetched source). The updater detects upstream
# movement and files a "remirror-needed" reminder; it builds nothing, and it
# moves the marker only where trackFile carries a file ledger that ports none
# of the changed files. trackFile/trackKey locate the recorded upstream marker.
TRACK_ONLY=$(echo "$CONFIG" | jq -r '.trackOnly // false')
TRACK_FILE=$(echo "$CONFIG" | jq -r '.trackFile // "upstream-version.json"')
TRACK_KEY=$(echo "$CONFIG" | jq -r '.trackKey // "commit"')

output "package_name" "$PACKAGE"

refuse_unread() {
  local why_nothing_reads_it="$1" keys key unread=""
  shift
  local -a still_read=("$@")
  keys=$(jq -r '
    (["package", "description", "topics", "platforms", "dormant", "generated", "alsoInNixpkgs", "pythonRequirements", "upstream", "upstream.type"] + $ARGS.positional) as $read
    | [to_entries[], (.upstream | to_entries[] | .key |= "upstream." + .)]
    | map(select(.value != null and .value != [] and .value != false) | .key)
    | (. - $read) | sort | .[]' --args "${still_read[@]}" <<<"$CONFIG")
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    if [ "$UPSTREAM_TYPE" = custom ] && grep -qw -- "${key##*.}" scripts/update.sh; then continue; fi
    unread+="${unread:+, }$key"
  done <<<"$keys"
  [ -n "$unread" ] || return 0
  err "update.json sets $unread, which nothing reads: $why_nothing_reads_it. Delete it."
  output "updated" "false"
  output "error_type" "config-error"
  exit 1
}

# --- No-upstream / custom repos skip ------------------------------------
if [ "$UPSTREAM_TYPE" = "none" ] || [ "$UPSTREAM_TYPE" = "null" ]; then
  refuse_unread "with upstream type none no updater runs" \
    packageFile versionFile versionAttr upstream.owner upstream.repo
  log "Upstream type is 'none' — skipping"
  output "updated" "false"
  rehearse_sources || exit 1
  exit 0
fi
if [ "$UPSTREAM_TYPE" = "custom" ]; then
  refuse_unread "this repo's own scripts/update.sh does not name it"
  log "Upstream type is 'custom' — repo provides its own update logic"
  output "updated" "false"
  rehearse_sources || exit 1
  exit 0
fi

if [ "$TRACK_ONLY" = "true" ]; then
  refuse_unread "a trackOnly repo builds nothing" trackOnly trackFile trackKey \
    upstream.owner upstream.repo upstream.branch upstream.host upstream.project upstream.url
fi
if jq -e '.verify | (.binary != null and .check != null) or (.binary == null and .args != null)' <<<"$CONFIG" >/dev/null; then
  err "verify.check is read only without verify.binary, and verify.args only with it. Delete the one that is not read."
  output "updated" "false"
  output "error_type" "config-error"
  exit 1
fi

# --- Hash-config validation ---------------------------------------------
# A source FOD reports no field identity, so the router below can only map a
# mismatch to the one declared non-vendor field; a second is unattributable.
VARIANT_ASSETS=$(echo "$CONFIG" | jq -c '.variantAssets // empty')
DECLARED_HASHES=$(echo "$CONFIG" | jq '.hashes // [] | length')
DECLARED_SOURCE_HASHES=$(echo "$CONFIG" | jq '
  [.hashes // [] | .[] | if type == "string" then . else .field end
   | select(. != "vendorHash" and . != "npmDepsHash" and . != "cargoHash")] | length')
if [ -n "$VARIANT_ASSETS" ] && [ "$DECLARED_HASHES" -gt 0 ]; then
  err "variantAssets and hashes are mutually exclusive: variantAssets resolves every variant from its asset URL, so hashes[] must be empty"
  output "updated" "false"
  output "error_type" "config-error"
  exit 1
fi
if [ "$DECLARED_SOURCE_HASHES" -gt 1 ]; then
  err "hashes[] declares $DECLARED_SOURCE_HASHES source hashes: every source mismatch routes to the first field, leaving the rest dummied, so the loop can never converge — use variantAssets for a multi-variant release"
  output "updated" "false"
  output "error_type" "config-error"
  exit 1
fi
hash_field_files() {
  local rc=0 found
  found=$(grep -rlP "$(re_esc "$1")\s*[?=]\s*\"sha256-" --include='*.nix' .) || rc=$?
  if [ "$rc" -gt 1 ]; then
    err "Hash field '$1': grep could not read the tree (exit $rc)"
    output "error_type" "config-error"
    exit 1
  fi
  printf '%s' "$found" | sort
}
mapfile -t BARE_HASH_FIELDS < <(echo "$CONFIG" | jq -r '.hashes // [] | .[] | select(type == "string")')
for f in "${BARE_HASH_FIELDS[@]}"; do
  bound=$(hash_field_files "$f")
  if [[ "$bound" == *$'\n'* ]]; then
    err "Hash field '$f' is set in more than one file ($(tr '\n' ' ' <<<"$bound")), so which one the updater rewrites depends on directory order; declare it as {\"field\": \"$f\", \"file\": \"<path>\"} in hashes[]"
    output "updated" "false"
    output "error_type" "config-error"
    exit 1
  fi
done

# --- Get current version -------------------------------------------------
# trackOnly repos record the upstream marker (a commit) in trackFile, not a
# version literal — read it from there. Otherwise handle both `version = "x"`
# and parameterized `<attr>Version ? "x"` forms; the negative lookbehind keeps
# `versionAttr=version` from matching the tail of e.g. `portmasterVersion`.
if [ "$TRACK_ONLY" = "true" ]; then
  if [ ! -f "$TRACK_FILE" ]; then
    err "trackOnly: trackFile '$TRACK_FILE' not found"
    output "updated" "false"
    output "error_type" "config-error"
    exit 1
  fi
  CURRENT_VERSION=$(jq -r --arg k "$TRACK_KEY" '.[$k] // empty' "$TRACK_FILE" 2>/dev/null || true)
elif [ "$VERSION_FILE" = "version.json" ]; then
  CURRENT_VERSION=$(jq -r '.version // .rev' version.json)
else
  CURRENT_VERSION=$(grep -oP "(?<![A-Za-z_])${VERSION_ATTR_RE}\s*[?=]\s*\"\K[^\"]+" \
    "$VERSION_FILE" 2>/dev/null | head -1 || true)
fi
# rev-only reads its identity from the rev later, so an empty version literal is
# tolerable there; every other scheme needs a readable current version.
if [ -z "$CURRENT_VERSION" ] && [ "$VERSION_SCHEME" != "rev-only" ]; then
  if [ "$TRACK_ONLY" = "true" ]; then
    err "trackOnly: could not read marker '$TRACK_KEY' from '$TRACK_FILE'"
  else
    err "Could not read current version (attr '$VERSION_ATTR' in '$VERSION_FILE')"
  fi
  output "updated" "false"
  output "error_type" "version-read"
  exit 1
fi
if [ -n "$CURRENT_VERSION" ]; then
  output "old_version" "$CURRENT_VERSION"
  if [ "$TRACK_ONLY" = "true" ]; then
    log "Current marker: $CURRENT_VERSION ($TRACK_KEY in $TRACK_FILE)"
  else
    log "Current version: $CURRENT_VERSION ($VERSION_ATTR in $VERSION_FILE)"
  fi
fi

LEDGER=""
if [ "$TRACK_ONLY" = "true" ]; then
  LEDGER=$(jq -c '.files // empty' "$TRACK_FILE")
fi
if [ -n "$LEDGER" ] && [ "$UPSTREAM_TYPE" != "github-commit" ]; then
  err "trackOnly: '$TRACK_FILE' carries a file ledger, which is read against GitHub's compare and tree endpoints; upstream type '$UPSTREAM_TYPE' has neither"
  output "updated" "false"
  output "error_type" "config-error"
  exit 1
fi
if [ "$VERSION_SCHEME" = "unstable-date" ] || [ "$VERSION_SCHEME" = "rev-only" ]; then
  case "$UPSTREAM_TYPE" in
  github-commit | gitlab-commit | gitea-commit | git-ls-remote) ;;
  *)
    err "versionScheme '$VERSION_SCHEME' requires a commit-tracked upstream type; upstream.type is '$UPSTREAM_TYPE'"
    output "updated" "false"
    output "error_type" "config-error"
    exit 1
    ;;
  esac
fi
if [ -n "$VARIANT_ASSETS" ]; then
  if [ "$UPSTREAM_TYPE" != "github-release" ]; then
    err "variantAssets requires upstream.type 'github-release'; upstream.type is '$UPSTREAM_TYPE'"
    output "error_type" "config-error"
    exit 1
  fi
  VA_FILE=$(echo "$VARIANT_ASSETS" | jq -r '.sourceFile // "sources.nix"')
  VA_PREFIX=$(echo "$VARIANT_ASSETS" | jq -r '.assetPrefix')
  VA_SUFFIX=$(echo "$VARIANT_ASSETS" | jq -r '.assetSuffix // ".tar.xz"')
  VA_DEFAULT=$(echo "$VARIANT_ASSETS" | jq -r '.defaultVariant // empty')
  if [ ! -f "$VA_FILE" ] || ! grep -q 'std:variants-begin' "$VA_FILE" ||
    ! grep -q 'std:variants-end' "$VA_FILE"; then
    err "variantAssets: '$VA_FILE' needs both '# std:variants-begin' and '# std:variants-end' markers"
    output "error_type" "config-error"
    exit 1
  fi
fi
PYREQ_FILE=$(echo "$CONFIG" | jq -r '.pythonRequirements.file // empty')
if [ -n "$PYREQ_FILE" ]; then
  PYREQ_ENV=$(echo "$CONFIG" | jq -r '.pythonRequirements.envFile // "package.nix"')
  MARKER="# std:requirements-auto-add"
  if ! grep -qF "$MARKER" "$PYREQ_ENV"; then
    err "pythonRequirements set but $PYREQ_ENV has no '$MARKER' marker"
    output "error_type" "config-error"
    exit 1
  fi
fi

if [ "$MODE" = check-config ]; then
  log "Config valid: every check the updater makes before it fetches passed"
  exit 0
fi
if [ "$TRACK_ONLY" = "true" ] && [ "$MODE" = rehearse ]; then
  rehearse_sources || exit 1
  exit 0
fi

# --- Standard case: nix-update shim -------------------------------------
# nix-update (Mic92) does the whole standard bump -- detect the latest forge
# release/commit, rewrite the version, and recompute EVERY fixed-output hash
# (source, cargoHash/vendorStaging, vendorHash, npmDepsHash) -- for a plain
# repo. The fleet-specific modes handled below do what nix-update cannot and
# keep the full path: variantAssets (multi-arch prebuilt), pythonRequirements
# (env+source), the unstable-date / rev-only version schemes, a tagFilter
# namespace, majorPattern (the outgoing major is pinned before the version
# moves) and trackOnly. A plain repo is the shim: nix-update, then the
# same verification chain. NIX_UPDATE lets the test suite stub the tool.
MAJOR_PATTERN=$(echo "$CONFIG" | jq -r '.majorPattern // empty')
NIX_UPDATE=${NIX_UPDATE:-"nix run --inputs-from . nixpkgs#nix-update --"}
if [ -z "$VARIANT_ASSETS" ] && [ "$TRACK_ONLY" != "true" ] &&
  [ -z "$PYREQ_FILE" ] && [ "$VERSION_SCHEME" = "literal" ] &&
  [ "$TAG_FILTER" = ".*" ] && [ -z "$MAJOR_PATTERN" ] && [ "$DECLARED_HASHES" -gt 0 ]; then
  log "Standard case: delegating detection + hashes to nix-update"
  # --override-filename points nix-update at the file that holds the version
  # literal: by default it rewrites the file that defines the package, and a
  # repo whose package.nix only takes the version as an argument then changes
  # nothing while nix-update has already seen the newer release.
  NIX_UPDATE_LOG="$scratch/nix-update.log"
  SUBPACKAGE_ARGS=()
  while IFS= read -r subpackage; do
    SUBPACKAGE_ARGS+=(--subpackage "$subpackage")
  done < <(echo "$CONFIG" | jq -r '.subpackages // [] | .[]')
  PINNED_ARGS=()
  if [ "$MODE" = rehearse ]; then
    PINNED=$CURRENT_VERSION
    PINNED_ARGS=(--version "$PINNED")
    CURRENT_VERSION="$PINNED-rehearsal"
    replace_version_literal "$PINNED" "$CURRENT_VERSION"
    log "Rehearsal: $VERSION_FILE set to $CURRENT_VERSION, so nix-update moves it to the pinned $PINNED as it would to a new release"
  fi
  NIX_UPDATE_FAILED=no
  if ! $NIX_UPDATE --flake default --override-filename "$VERSION_FILE" "${SUBPACKAGE_ARGS[@]}" "${PINNED_ARGS[@]}" 2>&1 | tee "$NIX_UPDATE_LOG"; then
    NIX_UPDATE_FAILED=yes
  fi
  SEEN_VERSION=$(grep -m1 -oP '^Update \S+ -> \K\S+' "$NIX_UPDATE_LOG" || true)
  if [ -n "$SEEN_VERSION" ]; then
    output "new_version" "$SEEN_VERSION"
  fi
  if [ "$NIX_UPDATE_FAILED" = yes ]; then
    err "nix-update failed"
    output "updated" "false"
    output "error_type" "updater-error"
    exit 1
  fi
  NEW_VERSION=$(grep -oP "(?<![A-Za-z_])${VERSION_ATTR_RE}\s*[?=]\s*\"\K[^\"]+" \
    "$VERSION_FILE" 2>/dev/null | head -1 || true)
  if [ "$NEW_VERSION" = "$CURRENT_VERSION" ] && [ -n "$SEEN_VERSION" ] && [ "$SEEN_VERSION" != "$CURRENT_VERSION" ]; then
    err "nix-update found $SEEN_VERSION but $VERSION_FILE still says $CURRENT_VERSION: it rewrote nothing in the file the version lives in"
    output "updated" "false"
    output "error_type" "config-error"
    exit 1
  fi
  if [ "$MODE" = rehearse ] && [ "$NEW_VERSION" != "$PINNED" ]; then
    err "rehearsal: nix-update was asked for the pinned $PINNED and left $VERSION_FILE at '$NEW_VERSION'"
    output "updated" "false"
    output "error_type" "updater-error"
    exit 1
  fi
  output "new_version" "$NEW_VERSION"
  if [ "$NEW_VERSION" = "$CURRENT_VERSION" ]; then
    log "Already up to date ($CURRENT_VERSION)"
    output "updated" "false"
    exit 0
  fi
  log "Update found: $CURRENT_VERSION -> $NEW_VERSION (nix-update)"
  output "updated" "true"
  heal_fixes || exit 1
  log "Step 1/2: nix flake check"
  if ! check_suite; then
    exit 1
  fi
  log "Step 2/2: nix build + artifact verification"
  if ! nix build .#default --no-link --print-build-logs --keep-going 2>&1; then
    err "Build failed"
    output "error_type" "build-error"
    exit 1
  fi
  verify_artifact
  if [ "$MODE" = rehearse ] && ! rehearsal_matches_commit "$PINNED"; then
    exit 1
  fi
  log "Update verified: $CURRENT_VERSION -> $NEW_VERSION"
  exit 0
fi

# --- Fetch latest upstream version --------------------------------------
fetch_latest() {
  local retries=3 delay=2 i
  for i in $(seq 1 $retries); do
    if RESULT=$(eval "$1") && [ -n "$RESULT" ] && [ "$RESULT" != "null" ]; then
      echo "$RESULT"
      return 0
    fi
    log "Retry $i/$retries (waiting ${delay}s)..."
    sleep $delay
    delay=$((delay * 2))
  done
  return 1
}

# why: GitHub answers an anonymous caller from the address runners share, and the run's token lifts that limit
# shellcheck disable=SC2329  # fetch_latest calls it through eval
github_api() {
  local auth=()
  [ -z "${GH_TOKEN:-}" ] || auth=(-H "Authorization: Bearer $GH_TOKEN")
  curl -sSfL "${auth[@]}" "$1"
}

# why: every host answers a commit's day in a shape of its own, and git reads it the same way from all of them
# shellcheck disable=SC2329  # fetch_latest calls it through eval
commit_day() {
  local repo="$scratch/commit-day"
  rm -rf "$repo"
  git init -q --bare "$repo" &&
    git -C "$repo" remote add origin "$1" &&
    git -C "$repo" fetch -q --depth 1 --filter=tree:0 origin "$2" &&
    git -C "$repo" show -s --format=%cs FETCH_HEAD
}

read_commit_day() {
  COMMIT_DAY=$(fetch_latest "commit_day '$COMMIT_REPO' '$FULL_REV'") || {
    warn "Failed to read the day of commit $FULL_REV from $COMMIT_REPO"
    output "updated" "false"
    exit 2
  }
}

# fetch_paged_match <api-url-with-per_page> <jq-selector> — page through a
# GitHub list endpoint until <jq-selector> (given $f = tagFilter) yields a
# value. A repo publishing several tag namespaces can push the tracked one far
# past the first page (CachyOS/wine-cachyos carries ~370 rolling experimental-*
# tags ahead of the newest *-wine build tag), and a single-page fetch would
# report "no match" forever, failing every scheduled run. Stops at the first
# match, at a short page (end of the list), or at TAG_PAGE_LIMIT.
# Sets PAGED_MATCH (the match) and PAGED_BODY (the page it came from, so a
# caller can read the matched entry's other fields — variantAssets needs the
# release's asset list); returns 1 when nothing matched, 2 on a fetch error.
# Deliberately not echo-and-capture: a command substitution runs in a subshell,
# which would drop PAGED_BODY.
fetch_paged_match() {
  local url="$1" selector="$2" page=1 body
  PAGED_MATCH=""
  PAGED_BODY=""
  while [ "$page" -le "$TAG_PAGE_LIMIT" ]; do
    body=$(fetch_latest "github_api '$url&page=$page'") || return 2
    PAGED_BODY="$body"
    PAGED_MATCH=$(echo "$body" | jq -r --arg f "$TAG_FILTER" "$selector")
    [ -n "$PAGED_MATCH" ] && return 0
    [ "$(echo "$body" | jq -r 'length')" -lt 100 ] && return 1
    page=$((page + 1))
  done
  return 1
}

# why: GitHub redirects a renamed or transferred repository, so a moved upstream keeps answering under its old name until someone else takes that name
require_upstream_home() {
  local asked="$1/$2" home
  home=$(fetch_latest "github_api 'https://api.github.com/repos/$asked'") || {
    warn "Failed to look up $asked"
    output "updated" "false"
    exit 2
  }
  home=$(echo "$home" | jq -r '.full_name // empty')
  if [ "${home,,}" != "${asked,,}" ]; then
    err "Upstream $asked has moved: GitHub answers it as '$home'. Set upstream.owner and upstream.repo in .github/update.json, and the same owner and repo where the package fetches its source"
    output "updated" "false"
    output "error_type" "upstream-moved"
    exit 1
  fi
}

FULL_REV="" COMMIT_REPO="" COMMIT_DAY=""
case "$UPSTREAM_TYPE" in
github-release)
  OWNER=$(echo "$CONFIG" | jq -r '.upstream.owner')
  REPO=$(echo "$CONFIG" | jq -r '.upstream.repo')
  require_upstream_home "$OWNER" "$REPO"
  # Pull the release list (newest first) and pick the newest published,
  # non-draft, non-prerelease tag whose name matches tagFilter. Filtering the
  # list — not trusting /releases/latest — is what lets a repo ignore a foreign
  # release namespace; GitHub's "latest" flag can point at any of them.
  RC=0
  # shellcheck disable=SC2016  # $f is a jq variable (--arg f), not a shell one
  fetch_paged_match \
    "https://api.github.com/repos/$OWNER/$REPO/releases?per_page=100" \
    'map(select((.draft | not) and (.prerelease | not)) | .tag_name | select(test($f)))[0] // empty' || RC=$?
  if [ "$RC" -eq 2 ]; then
    warn "Failed to fetch releases from $OWNER/$REPO"
    output "updated" "false"
    exit 2
  fi
  LATEST_TAG="$PAGED_MATCH"
  RELEASES="$PAGED_BODY"
  if [ -z "$LATEST_TAG" ]; then
    err "No release tag matched tagFilter '$TAG_FILTER' for $OWNER/$REPO (searched up to $TAG_PAGE_LIMIT pages)"
    output "updated" "false"
    output "error_type" "no-matching-tag"
    exit 1
  fi
  LATEST_VERSION="${LATEST_TAG#v}"
  output "upstream_url" "https://github.com/$OWNER/$REPO/releases/tag/$LATEST_TAG"
  ;;

github-tag)
  OWNER=$(echo "$CONFIG" | jq -r '.upstream.owner')
  REPO=$(echo "$CONFIG" | jq -r '.upstream.repo')
  require_upstream_home "$OWNER" "$REPO"
  RC=0
  # shellcheck disable=SC2016  # $f is a jq variable (--arg f), not a shell one
  fetch_paged_match \
    "https://api.github.com/repos/$OWNER/$REPO/tags?per_page=100" \
    'map(.name | select(test($f)))[0] // empty' || RC=$?
  if [ "$RC" -eq 2 ]; then
    warn "Failed to fetch tags from $OWNER/$REPO"
    output "updated" "false"
    exit 2
  fi
  LATEST_TAG="$PAGED_MATCH"
  if [ -z "$LATEST_TAG" ]; then
    err "No tag matched tagFilter '$TAG_FILTER' for $OWNER/$REPO (searched up to $TAG_PAGE_LIMIT pages)"
    output "updated" "false"
    output "error_type" "no-matching-tag"
    exit 1
  fi
  LATEST_VERSION="${LATEST_TAG#v}"
  output "upstream_url" "https://github.com/$OWNER/$REPO/releases/tag/$LATEST_TAG"
  ;;

github-commit)
  OWNER=$(echo "$CONFIG" | jq -r '.upstream.owner')
  REPO=$(echo "$CONFIG" | jq -r '.upstream.repo')
  require_upstream_home "$OWNER" "$REPO"
  BRANCH=$(echo "$CONFIG" | jq -r '.upstream.branch // "main"')
  LATEST_COMMIT=$(fetch_latest "github_api 'https://api.github.com/repos/$OWNER/$REPO/commits/$BRANCH' | jq -r '.sha'") || {
    warn "Failed to fetch commits from $OWNER/$REPO"
    output "updated" "false"
    exit 2
  }
  LATEST_VERSION="${LATEST_COMMIT:0:7}"
  FULL_REV="$LATEST_COMMIT"
  COMMIT_REPO="https://github.com/$OWNER/$REPO"
  output "upstream_url" "https://github.com/$OWNER/$REPO/commit/$LATEST_COMMIT"
  ;;

gitlab-tag)
  HOST=$(echo "$CONFIG" | jq -r '.upstream.host // "gitlab.com"')
  PROJECT=$(echo "$CONFIG" | jq -r '.upstream.project')
  ENCODED="${PROJECT//\//%2F}"
  LATEST_TAG=$(fetch_latest "curl -sSfL 'https://$HOST/api/v4/projects/$ENCODED/repository/tags?per_page=1' | jq -r '.[0].name'") || {
    warn "Failed to fetch tags from $PROJECT"
    output "updated" "false"
    exit 2
  }
  LATEST_VERSION="${LATEST_TAG#v}"
  output "upstream_url" "https://$HOST/$PROJECT/-/releases/$LATEST_TAG"
  ;;

gitlab-commit)
  HOST=$(echo "$CONFIG" | jq -r '.upstream.host // "gitlab.com"')
  PROJECT=$(echo "$CONFIG" | jq -r '.upstream.project')
  ENCODED="${PROJECT//\//%2F}"
  BRANCH=$(echo "$CONFIG" | jq -r '.upstream.branch // "main"')
  LATEST_COMMIT=$(fetch_latest "curl -sSfL 'https://$HOST/api/v4/projects/$ENCODED/repository/branches/$BRANCH' | jq -r '.commit.id'") || {
    warn "Failed to fetch from GitLab $PROJECT"
    output "updated" "false"
    exit 2
  }
  LATEST_VERSION="${LATEST_COMMIT:0:7}"
  FULL_REV="$LATEST_COMMIT"
  COMMIT_REPO="https://$HOST/$PROJECT.git"
  output "upstream_url" "https://$HOST/$PROJECT/-/commit/$LATEST_COMMIT"
  ;;

gitea-commit)
  HOST=$(echo "$CONFIG" | jq -r '.upstream.host')
  OWNER=$(echo "$CONFIG" | jq -r '.upstream.owner')
  REPO=$(echo "$CONFIG" | jq -r '.upstream.repo')
  BRANCH=$(echo "$CONFIG" | jq -r '.upstream.branch // "main"')
  LATEST_COMMIT=$(fetch_latest "curl -sSfL 'https://$HOST/api/v1/repos/$OWNER/$REPO/branches/$BRANCH' | jq -r '.commit.id'") || {
    warn "Failed to fetch from Gitea $HOST/$OWNER/$REPO"
    output "updated" "false"
    exit 2
  }
  LATEST_VERSION="${LATEST_COMMIT:0:7}"
  FULL_REV="$LATEST_COMMIT"
  COMMIT_REPO="https://$HOST/$OWNER/$REPO.git"
  output "upstream_url" "https://$HOST/$OWNER/$REPO/commit/$LATEST_COMMIT"
  ;;

git-ls-remote)
  URL=$(echo "$CONFIG" | jq -r '.upstream.url')
  BRANCH=$(echo "$CONFIG" | jq -r '.upstream.branch // "main"')
  LATEST_COMMIT=$(fetch_latest "git ls-remote '$URL' 'refs/heads/$BRANCH' | cut -f1") || {
    warn "Failed to ls-remote $URL"
    output "updated" "false"
    exit 2
  }
  LATEST_VERSION="${LATEST_COMMIT:0:7}"
  FULL_REV="$LATEST_COMMIT"
  COMMIT_REPO="$URL"
  output "upstream_url" "$URL"
  ;;

*)
  err "Unknown upstream type: $UPSTREAM_TYPE"
  output "updated" "false"
  exit 2
  ;;
esac

if [ "$MODE" = rehearse ]; then
  if [ -n "${LATEST_TAG:-}" ]; then
    LATEST_TAG="${LATEST_TAG%"$LATEST_VERSION"}$CURRENT_VERSION"
  fi
  LATEST_VERSION=$CURRENT_VERSION
  log "Rehearsal: updating to the pinned $CURRENT_VERSION${LATEST_TAG:+ (tag $LATEST_TAG)}, not to upstream's newest"
fi

# --- trackOnly: detect upstream movement, never write or build ----------
# A hand-mirrored repo has no buildable artifact to bump. Compare the recorded
# marker to the upstream HEAD; if they differ, exit 1 with `remirror-needed` so
# the workflow files a reminder for a human to re-mirror (and then bump
# trackFile). Nothing is built. A `files` map in trackFile, upstream path to
# { "decision": "ported" | "left-to-nixos" | "not-ported" }, narrows that: the
# marker moves by itself when every changed file was only modified and is
# marked not-ported, and a run that finds upstream unchanged checks that the
# map lists exactly the files upstream has.
if [ "$TRACK_ONLY" = "true" ]; then
  NEW_REF="${FULL_REV:-$LATEST_VERSION}"
  output "new_version" "${NEW_REF:0:7}"
  if [ "${CURRENT_VERSION:0:7}" = "${NEW_REF:0:7}" ] || [ "$CURRENT_VERSION" = "$NEW_REF" ]; then
    if [ -n "$LEDGER" ]; then
      TREE=$(fetch_latest "github_api 'https://api.github.com/repos/$OWNER/$REPO/git/trees/$NEW_REF?recursive=1'") || {
        warn "Failed to fetch the tree of $OWNER/$REPO at $NEW_REF"
        output "updated" "false"
        exit 2
      }
      if [ "$(jq -r '.truncated' <<<"$TREE")" != "false" ]; then
        err "trackOnly: GitHub cut the tree of $OWNER/$REPO short, so the ledger cannot be checked against it"
        output "updated" "false"
        output "error_type" "config-error"
        exit 1
      fi
      UNLISTED=$(jq -r --argjson ledger "$LEDGER" \
        '[.tree[] | select(.type == "blob") | .path] as $upstream
         | (($upstream - ($ledger | keys)) | map("upstream has it, the ledger does not: " + .))
         + ((($ledger | keys) - $upstream) | map("the ledger has it, upstream does not: " + .))
         | .[]' <<<"$TREE")
      if [ -n "$UNLISTED" ]; then
        err "trackOnly: the file ledger in '$TRACK_FILE' does not match upstream at $CURRENT_VERSION"
        printf '%s\n' "$UNLISTED" >&2
        output "updated" "false"
        output "error_type" "config-error"
        exit 1
      fi
    fi
    log "Already up to date (marker $CURRENT_VERSION)"
    output "updated" "false"
    exit 0
  fi
  if [ -n "$LEDGER" ]; then
    COMPARE=$(fetch_latest "github_api 'https://api.github.com/repos/$OWNER/$REPO/compare/$CURRENT_VERSION...$NEW_REF'") || {
      warn "Failed to compare $CURRENT_VERSION with $NEW_REF in $OWNER/$REPO"
      output "updated" "false"
      exit 2
    }
    CHANGED=$(jq -r '.files | length' <<<"$COMPARE")
    NEEDS_A_PERSON=$(jq -r --argjson ledger "$LEDGER" \
      '.files[]
       | ($ledger[.filename].decision // "no decision yet") as $decision
       | select(.status != "modified" or $decision != "not-ported")
       | "\(.status), \($decision): \(.filename)"' <<<"$COMPARE")
    if [ "$CHANGED" -lt 300 ] && [ -z "$NEEDS_A_PERSON" ]; then
      NEW_DATE=$(jq -r '.commits[-1].commit.committer.date[0:10]' <<<"$COMPARE")
      jq --arg key "$TRACK_KEY" --arg commit "${NEW_REF:0:7}" --arg date "$NEW_DATE" \
        '.[$key] = $commit | .date = $date' "$TRACK_FILE" >"$TRACK_FILE.new"
      mv "$TRACK_FILE.new" "$TRACK_FILE"
      log "Upstream advanced: $CURRENT_VERSION -> ${NEW_REF:0:7}; $CHANGED file(s) changed and the ledger ports none of them, so the marker moves by itself"
      output "updated" "true"
      exit 0
    fi
    log "Upstream advanced: $CURRENT_VERSION -> ${NEW_REF:0:7} — these files need a person:"
    if [ "$CHANGED" -ge 300 ]; then
      log "GitHub lists at most 300 changed files and this comparison reached that, so none is cleared"
    fi
    printf '%s\n' "$NEEDS_A_PERSON" >&2
    jq -r --argjson ledger "$LEDGER" \
      '.files[]
       | select(.status != "modified" or ($ledger[.filename].decision // "") != "not-ported")
       | "--- \(.filename)\n\((.patch // "(no text difference to show)") | split("\n") | .[0:40] | join("\n"))"' \
      <<<"$COMPARE" >&2
  else
    log "Upstream advanced: $CURRENT_VERSION -> ${NEW_REF:0:7} — manual re-mirror needed"
  fi
  output "updated" "false"
  output "error_type" "remirror-needed"
  exit 1
fi

# --- versionScheme: unstable-date ---------------------------------------
# Commit-tracked repos default to a bare 7-char SHA as the version, which
# is not orderable by builtins.compareVersions. "unstable-date" instead
# writes "<base>-unstable-<YYYY-MM-DD>" (the nixpkgs VCS-snapshot
# convention). The base is upstream's newest tagFilter-matching tag, refetched
# on every bump for a github-commit or git-ls-remote upstream, so a new release
# cannot leave it understating the snapshot; update.json `versionBase` is the
# fallback for a tagless upstream, and for a type that cannot list tags.
# why: two commits of one day share a version string, so the rev decides whether upstream moved
if [ "$VERSION_SCHEME" = "unstable-date" ] && [ "$MODE" != rehearse ]; then
  CURRENT_REV=$(read_current_rev)
  if [ -n "$CURRENT_REV" ] && [ "$CURRENT_REV" = "$FULL_REV" ]; then
    log "Already up to date (rev $FULL_REV)"
    output "updated" "false"
    exit 0
  fi
  BASE=""
  if [ "$UPSTREAM_TYPE" = "github-commit" ]; then
    RC=0
    # shellcheck disable=SC2016  # $f is a jq variable (--arg f), not a shell one
    fetch_paged_match \
      "https://api.github.com/repos/$OWNER/$REPO/tags?per_page=100" \
      'map(.name | select(test($f)))[0] // empty' || RC=$?
    if [ "$RC" -eq 2 ]; then
      warn "Failed to fetch tags from $OWNER/$REPO"
      output "updated" "false"
      exit 2
    fi
    [ -n "$PAGED_MATCH" ] && BASE="${PAGED_MATCH#v}"
  elif [ "$UPSTREAM_TYPE" = "git-ls-remote" ]; then
    # ls-remote carries no dates, so the newest tag is the highest version
    # rather than the most recently created one. The shape filter is what makes
    # that safe: an upstream carrying a tag like test-tag2 or 0.0.3.git sorts it
    # above every release, and the base would then be junk.
    TAGS=$(fetch_latest "git ls-remote --tags --refs '$URL'") || {
      warn "Failed to fetch tags from $URL"
      output "updated" "false"
      exit 2
    }
    BASE=$(echo "$TAGS" | sed 's|.*refs/tags/||; s/^v//' |
      { grep -E "$TAG_FILTER" || true; } |
      { grep -E '^[0-9]+(\.[0-9]+)*$' || true; } | sort -V | tail -1)
  fi
  [ -z "$BASE" ] && BASE=$(echo "$CONFIG" | jq -r '.versionBase // empty')
  [ -z "$BASE" ] && BASE="${CURRENT_VERSION%%-unstable-*}"
  if [ -z "$BASE" ]; then
    err "versionScheme 'unstable-date': upstream published no tag, update.json has no versionBase, and the current version is empty"
    output "updated" "false"
    output "error_type" "config-error"
    exit 1
  fi
  read_commit_day
  LATEST_VERSION="${BASE}-unstable-$COMMIT_DAY"
fi

# --- versionScheme: rev-only --------------------------------------------
# Git-snapshot packages (e.g. mesa-git) keep a human-set marketing `version`
# (the upstream's self-reported version, bumped manually) alongside a rev+hash
# that track every commit. "rev-only" bumps rev (and hash + date) and leaves
# `version` untouched; comparison is by rev so the unchanged version string
# never gates. WRITE_VERSION drives the writer below.
WRITE_VERSION=1
if [ "$VERSION_SCHEME" = "rev-only" ] && [ "$MODE" != rehearse ]; then
  WRITE_VERSION=0
  CURRENT_REV=$(read_current_rev)
  if [ -n "$CURRENT_REV" ] && [ "$CURRENT_REV" = "$FULL_REV" ]; then
    log "Already up to date (rev $FULL_REV)"
    output "updated" "false"
    exit 0
  fi
  # Identity for this scheme is the rev, not the (unchanged) version string.
  output "old_version" "${CURRENT_REV:0:7}"
  LATEST_VERSION="${FULL_REV:0:7}"
fi

log "Latest version: $LATEST_VERSION"
output "new_version" "$LATEST_VERSION"

# --- Compare -------------------------------------------------------------
if [ "$MODE" != rehearse ] && [ "$VERSION_SCHEME" != "unstable-date" ] && [ "$VERSION_SCHEME" != "rev-only" ] && [ "$CURRENT_VERSION" = "$LATEST_VERSION" ]; then
  log "Already up to date"
  output "updated" "false"
  exit 0
fi
if [ "$MODE" != rehearse ] && [ "$VERSION_FILE" = "version.json" ] && [ -n "$FULL_REV" ] && [ -z "$COMMIT_DAY" ]; then
  read_commit_day
fi
log "Update found: $CURRENT_VERSION -> $LATEST_VERSION"
output "updated" "true"

# --- Major rollover: keep the outgoing line reachable as a pin -----------
# A repo that offers one channel per major (v10, v11) beside a rolling latest
# loses the old line the day upstream opens a new one: latest moves on and no
# pin names the last release of the old major. With majorPattern set, the
# release leaving the rolling block is copied into the pins block first, so
# the v<major> channel keeps resolving with no hand edit. Both blocks are
# marker-delimited in versionFile, the way the variants block is.
if [ -n "$MAJOR_PATTERN" ] && [ "$WRITE_VERSION" -eq 1 ] && [ "$MODE" != rehearse ]; then
  major_of() { printf '%s\n' "$1" | sed -nE "s|^${MAJOR_PATTERN}\$|\\1|p"; }
  CUR_MAJOR=$(major_of "$CURRENT_VERSION")
  NEW_MAJOR=$(major_of "$LATEST_VERSION")
  if [ -z "$CUR_MAJOR" ] || [ -z "$NEW_MAJOR" ]; then
    err "majorPattern '$MAJOR_PATTERN' must match the whole version with one group; it did not match '$CURRENT_VERSION' or '$LATEST_VERSION'"
    output "error_type" "config-error"
    exit 1
  fi
  if [ "$CUR_MAJOR" != "$NEW_MAJOR" ]; then
    for marker in rolling-begin rolling-end pins-begin pins-end; do
      if ! grep -q "# std:$marker" "$VERSION_FILE"; then
        err "majorPattern needs the '# std:$marker' marker in $VERSION_FILE"
        output "error_type" "config-error"
        exit 1
      fi
    done
    if grep -qF "\"$CURRENT_VERSION\" = {" "$VERSION_FILE"; then
      log "major $CUR_MAJOR -> $NEW_MAJOR: $CURRENT_VERSION is pinned already"
    else
      awk -v old="$CURRENT_VERSION" -v attr="$VERSION_ATTR" '
        /# std:rolling-begin/ { rolling = 1 }
        /# std:rolling-end/ { rolling = 0 }
        rolling && $0 !~ ("^[[:space:]]*" attr "[[:space:]]*=") && !/# std:/ { body = body "    " $0 "\n" }
        { lines[++n] = $0 }
        END {
          for (i = 1; i <= n; i++) {
            print lines[i]
            if (lines[i] ~ /# std:pins-begin/) printf "    \"%s\" = {\n%s    };\n", old, body
          }
        }
      ' "$VERSION_FILE" >"$VERSION_FILE.tmp" && mv "$VERSION_FILE.tmp" "$VERSION_FILE"
      log "major $CUR_MAJOR -> $NEW_MAJOR: pinned $CURRENT_VERSION before moving on"
      output "pinned" "$CURRENT_VERSION"
    fi
  fi
fi

# --- Write the new version ----------------------------------------------
if [ "$MODE" = rehearse ]; then
  log "Rehearsal: the pinned version and rev stay as committed"
elif [ "$VERSION_FILE" = "version.json" ]; then
  DAY="${COMMIT_DAY:-$(date -u +%Y-%m-%d)}"
  if [ "$WRITE_VERSION" -eq 1 ]; then
    jq --arg v "$LATEST_VERSION" --arg r "${FULL_REV:-$LATEST_VERSION}" --arg day "$DAY" \
      '.version = $v | .rev = $r | .date = $day' \
      version.json >version.json.tmp && mv version.json.tmp version.json
  else
    # rev-only: bump rev + date, keep the human-set version string.
    jq --arg r "${FULL_REV:-$LATEST_VERSION}" --arg day "$DAY" \
      '.rev = $r | .date = $day' \
      version.json >version.json.tmp && mv version.json.tmp version.json
  fi
else
  if [ "$WRITE_VERSION" -eq 1 ]; then
    replace_version_literal "$CURRENT_VERSION" "$LATEST_VERSION"
  fi
  # Commit-tracked repos: also bump the `rev` attr in the configured file.
  if [ -n "$FULL_REV" ] && [ -f "$REV_FILE" ]; then
    CUR_REV=$(grep -oP 'rev\s*=\s*"\K[^"]+' "$REV_FILE" | head -1 || true)
    [ -n "$CUR_REV" ] && sed -i "s|rev = \"$CUR_REV\"|rev = \"$FULL_REV\"|" "$REV_FILE"
  fi
fi

# --- Variant-asset discovery (multi-arch prebuilt release) --------------
# A release that ships one prebuilt asset per CPU microarchitecture (e.g.
# proton-cachyos <tag>-x86_64 / -x86_64_v3 / -arm64) cannot use the field-name
# loop below: the assets share a fetchzip derivation name and only the default
# variant is ever built here, so a mismatch cannot be routed to the right one.
# Instead enumerate the release's assets, take each <variant> from
# <assetPrefix><tag>-<variant><assetSuffix>, prefetch it unpacked (the exact
# FOD hash fetchzip produces — proven equal to `nix hash path` of the unpacked
# tree), and regenerate the marker-delimited rolling `variants` attrset in
# sourceFile. A newly published variant (a future -x86_64_v4) is picked up with
# no config change; a dropped one disappears. Pins sit outside the markers and
# are never rewritten. Mutually exclusive with `hashes` (which stays empty).
# defaultVariant names the variant whose asset carries no `-<variant>` token,
# exactly <assetPrefix><tag><assetSuffix>.
if [ -n "$VARIANT_ASSETS" ]; then
  VA_ASSETS=$(echo "$RELEASES" | jq -c --arg t "$LATEST_TAG" 'map(select(.tag_name==$t))[0].assets // []')
  VA_MATCH="${VA_PREFIX}${LATEST_TAG}-"
  VA_BLOCK=""
  VA_COUNT=0
  declare -A VA_URL=() VA_NAMED_BY_ASSET=()
  while IFS=$'\t' read -r a_name a_url; do
    [ -n "$a_name" ] || continue
    if [ -n "$VA_DEFAULT" ] && [ "$a_name" = "${VA_PREFIX}${LATEST_TAG}${VA_SUFFIX}" ]; then
      [ -n "${VA_NAMED_BY_ASSET[$VA_DEFAULT]:-}" ] || VA_URL[$VA_DEFAULT]=$a_url
      continue
    fi
    case "$a_name" in
    "$VA_MATCH"*"$VA_SUFFIX") ;;
    *) continue ;;
    esac
    variant="${a_name#"$VA_MATCH"}"
    variant="${variant%"$VA_SUFFIX"}"
    case "$variant" in
    "" | [!A-Za-z_]* | *[!A-Za-z0-9_-]*)
      err "variantAssets: asset '$a_name' gives the variant name '$variant', which cannot be a Nix attribute name. Narrow assetPrefix or assetSuffix until the asset no longer matches"
      output "updated" "false"
      output "error_type" "config-error"
      exit 1
      ;;
    esac
    VA_URL[$variant]=$a_url
    VA_NAMED_BY_ASSET[$variant]=1
  done < <(echo "$VA_ASSETS" | jq -r '.[] | [.name, .browser_download_url] | @tsv')
  while IFS= read -r variant; do
    [ -n "$variant" ] || continue
    a_url=${VA_URL[$variant]}
    log "variant '$variant': prefetch $a_url"
    if ! v_prefetched=$(nix store prefetch-file --unpack --hash-type sha256 --json "$a_url"); then
      err "variantAssets: prefetch failed for $a_url"
      output "error_type" "hash-extraction"
      exit 1
    fi
    v_hash=$(jq -r '.hash // empty' <<<"$v_prefetched")
    if [ -z "$v_hash" ]; then
      err "variantAssets: the prefetch of $a_url returned no hash"
      output "error_type" "hash-extraction"
      exit 1
    fi
    printf -v VA_BLOCK '%s    %s = {\n      url = "%s";\n      hash = "%s";\n    };\n' \
      "$VA_BLOCK" "$variant" "$a_url" "$v_hash"
    VA_COUNT=$((VA_COUNT + 1))
  done < <(printf '%s\n' "${!VA_URL[@]}" | sort)
  if [ "$VA_COUNT" -eq 0 ]; then
    VA_WANTED="'${VA_MATCH}*${VA_SUFFIX}'"
    [ -n "$VA_DEFAULT" ] && VA_WANTED="$VA_WANTED or '${VA_PREFIX}${LATEST_TAG}${VA_SUFFIX}'"
    err "variantAssets: no asset matched $VA_WANTED in release $LATEST_TAG"
    output "error_type" "no-matching-tag"
    exit 1
  fi
  VA_NEW="  variants = {"$'\n'"${VA_BLOCK}  };"
  awk -v repl="$VA_NEW" '
    /std:variants-begin/ { print; print repl; skip = 1; next }
    /std:variants-end/ { skip = 0; print; next }
    !skip { print }
  ' "$VA_FILE" >"$VA_FILE.tmp" && mv "$VA_FILE.tmp" "$VA_FILE"
  log "variantAssets: regenerated $VA_COUNT variant(s) in $VA_FILE"
  output "variants" "$VA_COUNT"
fi

# --- Extract hashes (iterative build-fail-parse) ------------------------
# update.json `hashes` entries are either a bare field name (auto-located in
# the first *.nix file declaring it) or {"field","file"} to disambiguate when
# a name like `hash` appears in several files.
#
# A version bump invalidates EVERY fixed-output hash at once, so a field
# cannot be isolated by dummying it alone (the others are stale too, and the
# build fails unpredictably). Instead: dummy all declared hashes, then build
# repeatedly — each failed build names one fixed-output derivation and its
# correct hash; the drv name maps to a declared field. Repeat until clean.
DUMMY_HASH="sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

declare -a HF_FIELD=() HF_FILE=()
# HF_DONE[idx] — the real hash a field has already been resolved to this
# run. Used to detect an undeclared fixed-output derivation: if a build
# mismatch routes to a field already resolved to a *different* hash, the
# extractor is oscillating — fail clearly instead of looping to the cap.
declare -A HF_DONE=()
mapfile -t HASH_ENTRIES < <(echo "$CONFIG" | jq -c '.hashes // [] | .[]')
for entry in "${HASH_ENTRIES[@]}"; do
  if [ "$(echo "$entry" | jq -r 'type')" = "string" ]; then
    f=$(echo "$entry" | jq -r '.')
    file=$(hash_field_files "$f")
  else
    f=$(echo "$entry" | jq -r '.field')
    file=$(echo "$entry" | jq -r '.file')
  fi
  if [ -z "$file" ] || [ ! -f "$file" ]; then
    err "Hash field '$f': could not resolve a .nix file ('$file')"
    output "error_type" "hash-extraction"
    exit 1
  fi
  HF_FIELD+=("$f")
  HF_FILE+=("$file")
done

# set_hash <field> <file> <value> — replaces the field's sha256 value,
# preserving whichever operator (`=` or `?`) was used. Only the FIRST literal
# of that field in the file is rewritten: the rolling release's facts come
# first, and a pinned release below it may carry the same field name (the
# shape the major rollover writes) without being clobbered.
set_hash() {
  local field_re
  field_re=$(re_esc "$1")
  if [[ "$2" == *.json ]]; then
    # JSON-resident hash (e.g. version.json `"hash": "sha256-..."`): swap the
    # value via the `"key":` form, leaving the file's formatting intact.
    sed -i -E "0,/\"${field_re}\"[[:space:]]*:[[:space:]]*\"sha256-[^\"]*\"/{s|(\"${field_re}\"[[:space:]]*:[[:space:]]*)\"sha256-[^\"]*\"|\1\"${3}\"|}" "$2"
  else
    sed -i -E "0,/${field_re}[[:space:]]*[?=][[:space:]]*\"sha256-[^\"]*\"/{s|(${field_re}[[:space:]]*[?=][[:space:]]*)\"sha256-[^\"]*\"|\1\"${3}\"|}" "$2"
  fi
}

if [ "${#HF_FIELD[@]}" -gt 0 ]; then
  for i in "${!HF_FIELD[@]}"; do
    set_hash "${HF_FIELD[$i]}" "${HF_FILE[$i]}" "$DUMMY_HASH"
  done
  HASH_MAX=$((${#HF_FIELD[@]} + 2))
  BUILD_OUTPUT=""
  for ((iter = 1; iter <= HASH_MAX; iter++)); do
    BUILD_RC=0
    BUILD_OUTPUT=$(nix build .#default --no-link 2>&1) || BUILD_RC=$?
    grep -q 'hash mismatch in fixed-output' <<<"$BUILD_OUTPUT" || break
    BLOCK=$(echo "$BUILD_OUTPUT" | grep -A3 'hash mismatch in fixed-output derivation' | head -4)
    DRV=$(echo "$BLOCK" | grep -oP "derivation '\K[^']+" | head -1)
    GOT=$(echo "$BLOCK" | grep -oP 'got:\s+sha256-\K\S+' | head -1 || true)
    [ -z "$GOT" ] && GOT=$(echo "$BLOCK" | grep -oP 'use\s+"sha256-\K[^"]+' | head -1 || true)
    if [ -z "$GOT" ]; then
      err "hash mismatch reported but no replacement hash could be parsed"
      output "error_type" "hash-extraction"
      exit 1
    fi
    # Map the failing derivation's name to a declared hash field. Cargo
    # vendor derivations vary by nixpkgs version: legacy `*-vendor.tar.gz`
    # / `*cargo*` and the newer fetchCargoVendor `*-vendor-staging`. Go is
    # always `*-go-modules`, npm `*-npm-deps`.
    case "$DRV" in
    *go-modules*) WANT="vendorHash" ;;
    *npm-deps* | *-npm-*) WANT="npmDepsHash" ;;
    *cargo* | *vendor.tar* | *vendor-staging*) WANT="cargoHash" ;;
    *) WANT="" ;;
    esac
    IDX=-1
    for i in "${!HF_FIELD[@]}"; do
      if [ -n "$WANT" ] && [ "${HF_FIELD[$i]}" = "$WANT" ]; then
        IDX=$i
        break
      fi
    done
    if [ "$IDX" -lt 0 ]; then
      # source hash: the declared field that is not a known vendor field
      for i in "${!HF_FIELD[@]}"; do
        case "${HF_FIELD[$i]}" in
        vendorHash | npmDepsHash | cargoHash) ;;
        *)
          IDX=$i
          break
          ;;
        esac
      done
    fi
    if [ "$IDX" -lt 0 ]; then
      err "undeclared hash for derivation ${DRV##*/}: not a known vendor type and no declared source hash field — add it to .github/update.json hashes[]"
      output "error_type" "hash-extraction"
      exit 1
    fi
    # Oscillation guard: a mismatch routed to an already-resolved field
    # means an undeclared FOD is being misrouted onto it — fail clearly.
    PREV="${HF_DONE[$IDX]:-}"
    if [ -n "$PREV" ] && [ "$PREV" != "sha256-$GOT" ]; then
      err "undeclared hash for derivation ${DRV##*/}: routed onto the already-resolved '${HF_FIELD[$IDX]}' field — a fixed-output derivation is missing from .github/update.json hashes[]"
      output "error_type" "hash-extraction"
      exit 1
    fi
    HF_DONE[$IDX]="sha256-$GOT"
    log "Hash '${HF_FIELD[$IDX]}' (drv ${DRV##*/}): sha256-$GOT"
    set_hash "${HF_FIELD[$IDX]}" "${HF_FILE[$IDX]}" "sha256-$GOT"
  done
  if grep -q 'hash mismatch in fixed-output' <<<"$BUILD_OUTPUT"; then
    err "Hash extraction did not converge after $HASH_MAX iterations"
    output "error_type" "hash-extraction"
    exit 1
  fi
  if [ "$MODE" = rehearse ] && [ "$BUILD_RC" -eq 0 ]; then
    for i in "${!HF_FIELD[@]}"; do
      if [ -z "${HF_DONE[$i]:-}" ]; then
        err "rehearsal: hash field '${HF_FIELD[$i]}' in ${HF_FILE[$i]} kept the dummy: .#default built without fetching what it hashes, so the updater can never recompute it; drop it from hashes[] or hash something .#default builds"
        output "error_type" "hash-extraction"
        exit 1
      fi
    done
  fi
fi

# --- Python requirements auto-add (env+source python apps) ---------------
# An app packaged as python.withPackages + upstream source carries no wheel
# metadata, so pythonRuntimeDepsCheckHook never runs -- a NEW upstream
# requirement would ship silently and fail only at the user's runtime import.
# When update.json sets pythonRequirements, fetch the new tag's requirements
# file and, for each requirement whose PEP503-normalized name resolves to a
# python3Packages attr and is absent from the env list, insert it above the
# '# std:requirements-auto-add' marker. lib.requirementsCoveredCheck then
# proves REAL coverage during the verification build below, so an unmappable
# name (pypi name != nixpkgs attr) fails the run naming the requirement.
if [ -n "$PYREQ_FILE" ]; then
  if [ -z "${LATEST_TAG:-}" ]; then
    warn "pythonRequirements: no upstream tag resolved (non-tag upstream); skipping auto-add -- the coverage check still gates the build"
  else
    REQS=$(curl -sfL "https://raw.githubusercontent.com/$OWNER/$REPO/$LATEST_TAG/$PYREQ_FILE" || true)
    if [ -z "$REQS" ]; then
      warn "pythonRequirements: could not fetch $PYREQ_FILE at $LATEST_TAG; skipping auto-add -- the coverage check still gates the build"
    else
      PYREQ_IGNORE=" $(echo "$CONFIG" | jq -r '(.pythonRequirements.ignore // []) | join(" ")' | tr '[:upper:]' '[:lower:]') "
      AUTO_ADDED=""
      while IFS= read -r reqline; do
        req=$(printf '%s' "$reqline" | sed 's/#.*//; s/;.*//' | sed -E 's/[[<>=!~ ].*//' | tr -d '[:space:]')
        [ -n "$req" ] || continue
        attr=$(printf '%s' "$req" | tr '[:upper:]' '[:lower:]' | sed -E 's/[._]+/-/g')
        case "$PYREQ_IGNORE" in *" $attr "*) continue ;; esac
        grep -qE "(^|[^A-Za-z0-9_-])${attr}([^A-Za-z0-9_-]|$)" "$PYREQ_ENV" && continue
        exists=$(nix eval --impure --expr "let f = builtins.getFlake (toString ./.); p = import f.inputs.nixpkgs { system = builtins.currentSystem; }; in p.python3Packages ? \"$attr\"" 2>/dev/null || echo false)
        [ "$exists" = "true" ] || {
          log "pythonRequirements: '$req' has no python3Packages.$attr -- left for the coverage check"
          continue
        }
        sed -i "s|^\([[:space:]]*\)$MARKER|\1$attr\n\1$MARKER|" "$PYREQ_ENV"
        AUTO_ADDED="$AUTO_ADDED $attr"
        log "pythonRequirements: added '$attr' (new upstream requirement '$req')"
      done <<<"$REQS"
      output "auto_added" "${AUTO_ADDED# }"
    fi
  fi
fi

heal_fixes || exit 1

# --- Verification chain --------------------------------------------------
log "Step 1/3: nix flake check"
if ! check_suite; then
  exit 1
fi

log "Step 2/3: nix build (clean)"
# --keep-going: enumerate EVERY failing dependency in one run instead of
# fail-fast one-at-a-time (a rolling nixpkgs can break several deps at once;
# serial discovery costs one full round-trip per dep).
if ! nix build .#default --no-link --print-build-logs --keep-going 2>&1; then
  err "Build failed"
  output "error_type" "build-error"
  exit 1
fi

log "Step 3/3: artifact verification"
verify_artifact

if [ "$MODE" = rehearse ] && ! rehearsal_matches_commit "${CURRENT_VERSION:-$(read_current_rev)}"; then
  exit 1
fi
log "Update verified: $CURRENT_VERSION -> $LATEST_VERSION"
exit 0
