#!/usr/bin/env bash
set -uo pipefail

usage() {
  cat <<'USAGE'
release - verify HEAD of the standard against every consumer, then tag it and move the release branch to it.

  PKG_REPOS_DIR=/path/to/repos scripts/release.sh <version> --notes <file> [--skip <repo>]... [--dry-run]

  <version>      vMAJOR.MINOR.PATCH: newer than every tag.
  --notes <file> what this release changes, written for a person; it opens the tag message.
  --skip <repo>  leave this consumer out of the fleet check; the tag message names it.
  --dry-run      run every check and print the tag message, but tag and push nothing.

Refuses unless the tree is clean on main and pushed, the standard's CI passed on GitHub for that
commit, the release branch fast-forwards to it, and a dry run of the push passes the push hooks.

Fleet check: each consumer under PKG_REPOS_DIR is cloned at its origin/main (HEAD when it has no
remote), the clone is rolled to the candidate (pin and synced files), and every system it declares
is evaluated with std overridden to the candidate. Of the checks whose derivation the candidate
changed, those the standard defines are built on each system this host or its builders can build,
unless one needs a package or check of the consumer's own; every other changed check is evaluated
only, and the tag message counts both per system.

Exit: 0 released (or dry run passed), 1 refused or a consumer failed, 2 usage.
USAGE
}

STD="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

changed_drvs() {
  jq -r --arg s "$3" --slurpfile b "$1" \
    '($b[0] | [.[]? | .[]? | .drv]) as $old | (.[$s] // {}) | .[] | .drv | select(. as $d | $old | index($d) | not)' "$2"
}

fleet_check_system() {
  local base="$1" cand="$2" packages="$3" system="$4" here="$5" log="$6" changed standard own drv closure evaluated=0
  local -a build=()
  changed=$(changed_drvs "$base" "$cand" "$system") || return 1
  standard=$(jq -r --arg s "$system" '(.[$s] // {}) | .[] | select(.standard) | .drv' "$cand") || return 1
  own=$(jq -r --arg s "$system" --slurpfile p "$packages" \
    '((.[$s] // {}) | .[] | select(.standard | not) | .drv), (($p[0][$s] // {}) | .[])' "$cand") || return 1
  while IFS= read -r drv; do
    [ -n "$drv" ] || continue
    if [ "$here" = 1 ] && grep -qxF -- "$drv" <<<"$standard"; then
      closure=$(nix-store --query --requisites "$drv") || return 1
      if [ -z "$own" ] || ! grep -qxF -f <(printf '%s\n' "$own") <<<"$closure"; then
        build+=("$drv")
        continue
      fi
    fi
    evaluated=$((evaluated + 1))
  done <<<"$changed"
  if [ "${#build[@]}" -gt 0 ] && ! nix build --no-link --keep-going "${build[@]/%/^*}" >>"$log" 2>&1; then
    return 2
  fi
  printf '%s %s %s\n' "$system" "${#build[@]}" "$evaluated"
}

per_system() {
  local counts="$1"
  shift
  awk -v here="$*" '
    BEGIN { n = split(here, built_here, " "); for (i = 1; i <= n; i++) buildable[built_here[i]] = 1 }
    { built[$1] += $2; evaluated[$1] += $3 }
    END {
      for (s in built) printf "- %s: %d built, %d evaluated only%s\n", s, built[s], evaluated[s], (s in buildable) ? "" : ", no host here builds it"
    }
  ' "$counts" | sort
}

build_systems() {
  local builders
  nix config show system
  nix config show extra-platforms | tr ' ' '\n' | awk 'NF'
  builders=$(nix config show builders)
  case "$builders" in
  @*) builders=$(cat "${builders#@}") ;;
  esac
  printf '%s\n' "$builders" | tr ';' '\n' |
    awk '$1 !~ /^#/ && NF >= 2 && $2 != "-" { n = split($2, s, ","); for (i = 1; i <= n; i++) print s[i] }'
}

newer_than_every_tag() {
  local version="$1" newest
  newest=$(git -C "$STD" tag --list 'v*' | sort -V | tail -1)
  [ -z "$newest" ] && return 0
  [ "$newest" != "$version" ] && [ "$(printf '%s\n%s\n' "$newest" "$version" | sort -V | tail -1)" = "$version" ]
}

consumers_need_roll() {
  local -a carried
  mapfile -t carried < <(git -C "$STD" show "$2:synced-files.json" | jq -r '.[] | values')
  [ "${#carried[@]}" -gt 0 ] || {
    echo "release: synced-files.json at $2 names no file" >&2
    return 0
  }
  ! git -C "$STD" diff --quiet "$1" "$2" -- "${carried[@]}" .gitignore synced-files.json heads
}

update_runs() {
  local ref="$1" file name path
  local -a queue=(.github/workflows/package-update.yml) scripts
  local -A seen=()
  mapfile -t scripts < <(git -C "$STD" ls-tree -r --name-only "$ref" | grep -E '^(scripts/)?[^/]+\.sh$')
  while [ "${#queue[@]}" -gt 0 ]; do
    file=${queue[0]}
    queue=("${queue[@]:1}")
    [ -z "${seen[$file]:-}" ] || continue
    seen[$file]=1
    printf '%s\n' "$file"
    while IFS= read -r name; do
      for path in "${scripts[@]}"; do
        if [ "${path##*/}" = "$name" ]; then queue+=("$path"); fi
      done
    done < <(git -C "$STD" show "$ref:$file" | grep -oE '[A-Za-z0-9_-]+\.sh' | sort -u)
  done
}

update_run_changed() {
  local -a run
  mapfile -t run < <(update_runs "$2")
  ! git -C "$STD" diff --quiet "$1" "$2" -- "${run[@]}"
}

eval_checks() {
  local flake="$1"
  shift
  nix eval --json "$flake#checks" "$@" --option allow-import-from-derivation false \
    --apply 'builtins.mapAttrs (_: builtins.mapAttrs (_: c: { drv = c.drvPath; standard = (c.definedByTheStandard or false) == true; }))'
}

eval_packages() {
  local flake="$1"
  shift
  nix eval --json "$flake#packages" "$@" --option allow-import-from-derivation false \
    --apply 'builtins.mapAttrs (_: builtins.mapAttrs (_: p: p.drvPath))'
}

work=""
keep_work=0
remove_work() {
  [ -z "$work" ] || [ "$keep_work" -eq 1 ] || rm -rf "$work"
}

refuse() {
  echo "release: $1" >&2
  exit 1
}

publish() {
  git -C "$1" tag -a "$2" -F "$3" "$4" || refuse "could not create the tag"
  if ! git -C "$1" push --atomic origin "refs/tags/$2" "$4:refs/heads/release"; then
    git -C "$1" tag -d "$2" >/dev/null
    refuse "nothing was pushed: the tag $2 and the release branch move together or not at all, and the local tag is removed again"
  fi
}

main() {
  local version="" dry=0 arg notes=""
  declare -a skip=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    --dry-run) dry=1 ;;
    --notes)
      shift
      [ -n "${1:-}" ] || {
        usage >&2
        exit 2
      }
      notes="$1"
      ;;
    --skip)
      shift
      [ -n "${1:-}" ] || {
        usage >&2
        exit 2
      }
      skip+=("$1")
      ;;
    -*)
      echo "release: unknown option '$1'" >&2
      exit 2
      ;;
    *)
      [ -z "$version" ] || {
        usage >&2
        exit 2
      }
      version="$1"
      ;;
    esac
    shift
  done
  [[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    usage >&2
    exit 2
  }
  local repos_dir="${PKG_REPOS_DIR:?set PKG_REPOS_DIR to the directory holding the consumer clones}"
  for arg in git nix jq gh; do
    command -v "$arg" >/dev/null || refuse "required tool '$arg' not found"
  done

  [ -z "$(git -C "$STD" status --porcelain)" ] || refuse "the working tree is not clean"
  [ "$(git -C "$STD" rev-parse --abbrev-ref HEAD)" = main ] || refuse "not on main"
  git -C "$STD" fetch --quiet origin || refuse "could not fetch the standard's remote"
  local sha
  sha=$(git -C "$STD" rev-parse HEAD)
  [ "$sha" = "$(git -C "$STD" rev-parse origin/main)" ] || refuse "HEAD $sha is not origin/main; push main first"
  newer_than_every_tag "$version" || refuse "$version is not newer than every existing tag ($(git -C "$STD" tag --list 'v*' | sort -V | tail -1))"
  [ -z "$(git -C "$STD" ls-remote --tags origin "refs/tags/$version")" ] || refuse "$version already exists on the remote"
  [ -n "$notes" ] && [ -s "$notes" ] || refuse "no --notes file, or it is empty; say what $version changes, for a person"
  if git -C "$STD" rev-parse -q --verify refs/remotes/origin/release >/dev/null; then
    git -C "$STD" merge-base --is-ancestor origin/release "$sha" ||
      refuse "origin/release is not an ancestor of $sha, so the release branch would not fast-forward"
  fi
  local slug ci
  slug=$(gh repo view "$(git -C "$STD" remote get-url origin)" --json nameWithOwner --jq .nameWithOwner) ||
    refuse "could not resolve the GitHub repository of origin"
  ci=$(gh run list -R "$slug" --workflow ci.yml --commit "$sha" --limit 1 --json status,conclusion --jq '.[0] | "\(.status)/\(.conclusion)"') ||
    refuse "could not read the CI runs of $sha"
  [ "$ci" = completed/success ] || refuse "CI on $sha is '${ci:-no run}', not completed/success"
  git -C "$STD" push --dry-run origin "$sha:refs/heads/release" ||
    refuse "the push that would publish $version is refused, as said above, so the fleet was not checked"

  work=$(mktemp -d -t std-release-XXXXXX)
  trap remove_work EXIT
  mkdir -p "$work/std" "$work/clones" "$work/logs"
  git -C "$STD" archive "$sha" | tar -x -C "$work/std" || refuse "could not extract $sha"
  local release_url
  release_url=$(nix eval --raw --file "$work/std/lib.nix" releaseUrl) || refuse "could not read releaseUrl from lib.nix"
  local -a systems
  mapfile -t systems < <(build_systems | sort -u)
  [ "${#systems[@]}" -gt 0 ] || refuse "could not read which systems this host builds"
  echo "== release $version ($sha): this host builds ${systems[*]}"

  local verified=0 failed=0 repo dir clone log s counted rc here s_built s_evaluated
  local -a failures=() skipped=()
  : >"$work/counts"
  local fleet state reason
  local -a resting=()
  fleet=$(PKG_REPOS_DIR="$repos_dir" bash "$STD/scripts/fleet-repos.sh") || refuse "could not list the fleet under $repos_dir"
  while IFS=$'\t' read -r state repo reason; do
    [ -n "$repo" ] || continue
    dir="$repos_dir/$repo"
    if [ "$state" = dormant ]; then
      resting+=("$repo")
      echo "rest  $repo: $reason"
      continue
    fi
    if grep -qxF "$repo" <<<"$(printf '%s\n' "${skip[@]}")"; then
      skipped+=("$repo")
      echo "skip  $repo"
      continue
    fi
    clone="$work/clones/$repo"
    log="$work/logs/$repo.log"
    local target
    if git -C "$dir" remote get-url origin >/dev/null 2>&1; then
      if ! git -C "$dir" fetch --quiet origin >>"$log" 2>&1; then
        failures+=("$repo: could not fetch origin; $log")
        continue
      fi
      if ! target=$(git -C "$dir" rev-parse --verify -q refs/remotes/origin/main); then
        failures+=("$repo: origin has no main branch")
        continue
      fi
    else
      target=$(git -C "$dir" rev-parse HEAD)
    fi
    if ! { git clone --quiet --shared --no-checkout "$dir" "$clone" &&
      git -C "$clone" checkout --quiet --detach "$target"; } >>"$log" 2>&1; then
      failures+=("$repo: could not clone $target; $log")
      continue
    fi
    if ! eval_checks "git+file://$clone" >"$work/$repo.base.json" 2>>"$log"; then
      echo "{}" >"$work/$repo.base.json"
      echo "  $repo: HEAD does not evaluate, so every check of the candidate counts as changed" | tee -a "$log"
    fi
    sed -i -E "s#\"github:Daaboulex/nix-packaging-standard[^\"]*\"#\"$release_url\"#" "$clone/flake.nix"
    if ! grep -qF "\"$release_url\"" "$clone/flake.nix"; then
      failures+=("$repo: flake.nix names no std input this script can point at $release_url")
      continue
    fi
    if ! PKG_REPOS_DIR="$work/clones" bash "$work/std/sync.sh" "$repo" >>"$log" 2>&1; then
      failures+=("$repo: sync.sh failed; $log")
      continue
    fi
    if ! (cd "$clone" && bash "$work/std/follow-the-standard.sh" --override-input std "git+file://$STD?rev=$sha") >>"$log" 2>&1; then
      failures+=("$repo: its own workflows' action pins and docs/OPTIONS.md could not be rewritten against $version, as the roll will; $log")
      continue
    fi
    git -C "$clone" add -A
    if ! git -C "$clone" diff --cached --quiet; then
      git -C "$clone" -c user.name=release -c user.email=release@localhost commit --quiet -m "roll to $version" >>"$log" 2>&1 ||
        {
          failures+=("$repo: could not commit the roll in the clone; $log")
          continue
        }
    fi
    if ! eval_checks "git+file://$clone" --override-input std "git+file://$STD?rev=$sha" >"$work/$repo.cand.json" 2>>"$log"; then
      failures+=("$repo: does not evaluate against $version; $log")
      continue
    fi
    if ! eval_packages "git+file://$clone" --override-input std "git+file://$STD?rev=$sha" >"$work/$repo.packages.json" 2>>"$log"; then
      failures+=("$repo: its packages do not evaluate against $version; $log")
      continue
    fi
    local repo_failed=0
    for s in $(jq -r 'keys[]' "$work/$repo.cand.json"); do
      here=0
      if grep -qxF "$s" <<<"$(printf '%s\n' "${systems[@]}")"; then
        here=1
      fi
      counted=$(fleet_check_system "$work/$repo.base.json" "$work/$repo.cand.json" "$work/$repo.packages.json" "$s" "$here" "$log")
      rc=$?
      case $rc in
      0)
        printf '%s\n' "$counted" >>"$work/counts"
        read -r _ s_built s_evaluated <<<"$counted"
        echo "  $repo on $s: $s_built changed check(s) built, $s_evaluated evaluated only"
        ;;
      2)
        failures+=("$repo: a changed check the standard defines fails on $s; $log")
        repo_failed=1
        ;;
      *)
        failures+=("$repo: could not tell which changed checks of $s the standard defines; $log")
        repo_failed=1
        ;;
      esac
    done
    if [ "$repo_failed" -eq 0 ]; then
      verified=$((verified + 1))
      echo "ok    $repo"
    fi
  done <<<"$fleet"

  failed=${#failures[@]}
  if [ "$failed" -gt 0 ]; then
    keep_work=1
    printf '\nFAILED %s consumer(s); logs in %s\n' "$failed" "$work/logs"
    printf '  %s\n' "${failures[@]}"
    exit 1
  fi
  [ "$verified" -gt 0 ] || refuse "no consumer found under $repos_dir"

  local msg="$work/tag-message" counts
  counts=$(per_system "$work/counts" "${systems[@]}") || refuse "could not count the changed checks per system from $work/counts"
  {
    printf 'nix-packaging-standard %s\n\n' "$version"
    cat "$notes"
    printf '\n'
    printf 'Fleet check: %s consumer(s) cloned at origin/main, rolled to %s and evaluated on\n' "$verified" "$sha"
    printf 'every declared system. Of the changed checks, those the standard defines were built\n'
    printf 'where this host builds the system, and every other one was evaluated only:\n'
    printf '%s\n' "$counts"
    if [ "${#skipped[@]}" -gt 0 ]; then
      printf '\nLeft out of the fleet check on request: %s\n' "${skipped[*]}"
    fi
    if [ "${#resting[@]}" -gt 0 ]; then
      printf '\nDormant and not checked: %s\n' "${resting[*]}"
    fi
  } >"$msg"
  echo
  cat "$msg"

  local prev
  prev=$(git -C "$STD" tag --list 'v*' | sort -V | tail -1)
  local roll_needed=0 update_changed=0
  if [ -n "$prev" ] && consumers_need_roll "$prev" "$sha"; then
    roll_needed=1
  fi
  if [ -n "$prev" ] && update_run_changed "$prev" "$sha"; then
    update_changed=1
  fi

  if [ "$dry" -eq 1 ]; then
    echo
    echo "DRY RUN: nothing tagged or pushed."
    exit 0
  fi
  publish "$STD" "$version" "$msg" "$sha"
  echo
  echo "released $version: origin/release is $sha"
  if [ "$roll_needed" -eq 1 ]; then
    echo "What consumers carry changed since $prev; each consumer fails std-conformance, std-rule-files or std-devstate at its next lock refresh until rolled:"
    echo "  PKG_REPOS_DIR=$repos_dir $STD/scripts/fleet-roll.sh --execute --notes <file>"
  fi
  if [ "$update_changed" -eq 1 ]; then
    echo "The Update workflow or a script it runs changed since $prev, and nothing ran it before this release."
    echo "Every consumer runs it at 06:00 UTC; dispatch it on one consumer now and read the run:"
    echo "  gh workflow run update.yml -R Daaboulex/ripgrep-nix"
  fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
