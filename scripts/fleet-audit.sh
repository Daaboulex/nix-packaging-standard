#!/usr/bin/env bash
# fleet-audit - the green/red oracle for the *-nix packaging repos.
#
# A repo is "standardized" when every check below passes. This script IS the
# definition: run it, read the exit code. It composes the existing per-file
# checks (sync.sh, sync-meta.sh) with the fleet-wide conditions that no single
# repo can prove on its own (one archetype per repo, complete metadata, clean
# branches/issues, green CI).
#
#   PKG_REPOS_DIR=/path/to/repos ./scripts/fleet-audit.sh [options] [repo...]
#
# Options:
#   --local      only local / flake-state checks (no gh)
#   --remote     only remote / GitHub checks (gh)
#   --no-build   nix flake check --no-build (eval + conformance; full builds are
#                proven remotely by the CI-green check)
#   --skip-nix   skip nix flake check entirely (fast structural pass)
#
# Scope: every dir under PKG_REPOS_DIR holding a .github/update.json is a
# consumer. Repos without one (the standard itself, for one)
# are out of scope by construction. A repo
# with no git remote (an unpushed WIP) is audited locally and skipped remotely.
#
# Exit codes (tri-state, so a caller can tell certification from a fast scan
# from a defect): 0 = fully certified (every dimension ran, all pass); 1 = a
# real defect (RED); 2 = usage / environment error (cannot run); 3 = PARTIAL --
# ran clean but did NOT exercise every certification dimension (e.g. --local,
# --remote, --skip-nix, or no network reached the remote half), so certification
# is not claimed. Fails closed: a missing tool, an unreadable file, or an
# ambiguous result is a failure, never a pass; a partial run never reports 0.

set -uo pipefail

STD="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPOS_DIR="${PKG_REPOS_DIR:?set PKG_REPOS_DIR to the directory holding the packaging-repo clones}"
OWNER="${GH_OWNER:-Daaboulex}"
SCHEMA="$STD/update.schema.json"

# Known archetypes == the upstream.type enum in the schema. The schema is the
# one source of truth; derive the set from it so this can never drift.
mapfile -t KNOWN_TYPES < <(jq -r '.properties.upstream.properties.type.enum[]' "$SCHEMA" 2>/dev/null)

DO_LOCAL=1
DO_REMOTE=1
NIX_MODE="full" # full | no-build | skip
declare -a TARGETS=()
for arg in "$@"; do
  case "$arg" in
  --local) DO_REMOTE=0 ;;
  --remote) DO_LOCAL=0 ;;
  --no-build) NIX_MODE="no-build" ;;
  --skip-nix) NIX_MODE="skip" ;;
  -*)
    echo "fleet-audit: unknown option '$arg'" >&2
    exit 2
    ;;
  *) TARGETS+=("$arg") ;;
  esac
done

fails=0
warns=0
red() {
  printf 'FAIL  %s\n' "$1"
  fails=$((fails + 1))
}
ok() { printf 'ok    %s\n' "$1"; }
warn() {
  printf 'warn  %s\n' "$1"
  warns=$((warns + 1))
}
info() { printf 'info  %s\n' "$1"; }
hdr() { printf '\n== %s ==\n' "$1"; }

need() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "fleet-audit: required tool '$1' not found" >&2
    exit 2
  }
}
need jq
[ -f "$SCHEMA" ] || {
  echo "fleet-audit: schema not found at $SCHEMA" >&2
  exit 2
}
[ "${#KNOWN_TYPES[@]}" -gt 0 ] || {
  echo "fleet-audit: could not read upstream.type enum from schema" >&2
  exit 2
}
scratch=$(mktemp -d) || {
  echo "fleet-audit: could not create a scratch directory under ${TMPDIR:-/tmp}" >&2
  exit 2
}
trap 'rm -rf "$scratch"' EXIT

# --- resolve the consumer set ------------------------------------------------
declare -a fleet_mode=()
[ "$DO_REMOTE" -eq 1 ] || fleet_mode=(--local)
FLEET=$(PKG_REPOS_DIR="$REPOS_DIR" bash "$STD/scripts/fleet-repos.sh" "${fleet_mode[@]}" "${TARGETS[@]}") || {
  echo "fleet-audit: could not list the fleet under $REPOS_DIR" >&2
  exit 2
}
declare -a CONSUMERS=() AT_REST=() candidates=()
if [ "${#TARGETS[@]}" -gt 0 ]; then
  candidates=("${TARGETS[@]}")
else
  mapfile -t candidates < <(cut -f2 <<<"$FLEET")
fi
for name in "${candidates[@]}"; do
  [ -n "$name" ] || continue
  reason=$(awk -F'\t' -v r="$name" '$1 == "dormant" && $2 == r { print $3 }' <<<"$FLEET")
  if [ -n "$reason" ]; then
    AT_REST+=("$name: $reason")
  else
    CONSUMERS+=("$name")
  fi
done
if [ "${#AT_REST[@]}" -gt 0 ]; then
  hdr "at rest: a dormant repo is not audited"
  printf 'rest  %s\n' "${AT_REST[@]}"
fi
[ "${#CONSUMERS[@]}" -gt 0 ] || {
  echo "fleet-audit: no active consumer repos (a clone with .github/update.json that is not dormant) found under $REPOS_DIR" >&2
  exit 2
}

has_remote() { git -C "$REPOS_DIR/$1" remote get-url origin >/dev/null 2>&1; }

gh_slug() {
  local u
  u=$(git -C "$REPOS_DIR/$1" remote get-url origin 2>/dev/null) || return 1
  u=${u%.git}
  u=${u#*://}
  u=${u#*@}
  u=${u#*[:/]}
  case "$u" in
  */*) printf '%s\n' "$u" ;;
  *) return 1 ;;
  esac
}

# ============================================================================
# LOCAL / FLAKE-STATE CHECKS
# ============================================================================
if [ "$DO_LOCAL" -eq 1 ]; then
  hdr "byte-conformance (sync.sh --check)"
  if PKG_REPOS_DIR="$REPOS_DIR" bash "$STD/sync.sh" --check "${TARGETS[@]}" >"$scratch/sync.log" 2>&1; then
    ok "all synced files byte-match the canonical"
  else
    red "sync.sh --check reported drift:"
    sed 's/^/      /' "$scratch/sync.log"
  fi

  hdr "local pre-commit hooks are live"
  # The hook records an ABSOLUTE store path that nix-collect-garbage can remove,
  # and no clone is gcrooted unless `direnv allow` has been run there. A dangling
  # hook fails the commit or runs whatever hook tool PATH holds; a MISSING hook
  # lets the commit succeed with the repo's gate never running, which is the
  # silent half and the reason this exists.
  hooks_dead=0
  for repo in "${CONSUMERS[@]}"; do
    why=$(bash "$STD/scripts/hook-live.sh" "$REPOS_DIR/$repo") && continue
    red "$repo: $why"
    hooks_dead=$((hooks_dead + 1))
  done
  if [ "$hooks_dead" -eq 0 ]; then
    ok "every clone has a pre-commit hook whose programs and config are still in place"
  else
    info "repair: run 'nix develop --command true' in the repo, or 'direnv allow' once to gcroot the devshell"
  fi

  hdr "local clones carry only the allowed branches and the origin remote"
  for repo in "${CONSUMERS[@]}"; do
    dir="$REPOS_DIR/$repo"
    if ! local_branches="$(git -C "$dir" for-each-ref --format='%(refname:lstrip=2)' refs/heads/)" ||
      ! remotes="$(git -C "$dir" remote)"; then
      red "$repo: could not read the clone's branches and remotes"
      continue
    fi
    extra="$(bash "$STD/scripts/extra-branches.sh" <<<"$local_branches")"
    others="$(grep -vxF origin <<<"$remotes")"
    [ -z "$extra" ] || red "$repo: extra local branch(es): ${extra//$'\n'/ }"
    [ -z "$others" ] || red "$repo: remote(s) other than origin: ${others//$'\n'/ }"
    [ -n "$extra$others" ] || ok "$repo: no extra local branch or remote"
  done

  hdr "local clones with no remote hold a nixpkgs no older than 30 days"
  now=$(date +%s)
  for repo in "${CONSUMERS[@]}"; do
    has_remote "$repo" && continue
    if ! locked_at="$(jq -r '.nodes[.root].inputs.nixpkgs as $input | if ($input | type) == "string" then .nodes[$input].locked.lastModified else "none" end | tostring' "$REPOS_DIR/$repo/flake.lock" 2>/dev/null)" ||
      ! [[ "$locked_at" =~ ^([0-9]+|none)$ ]]; then
      red "$repo: could not read the age of its nixpkgs from flake.lock"
    elif [ "$locked_at" = none ]; then
      ok "$repo: its flake locks no nixpkgs of its own"
    elif [ "$(((now - locked_at) / 86400))" -gt 30 ]; then
      red "$repo: it has no remote, so no Maintenance run refreshes its lock, and its nixpkgs is $(((now - locked_at) / 86400)) days old; run nix flake update and the check there"
    else
      ok "$repo: its nixpkgs is $(((now - locked_at) / 86400)) days old"
    fi
  done

  hdr "local clones keep what their tools make under .devshell/"
  enforced="$scratch/enforced"
  if ! git init -q "$enforced" || ! sed '/^# advisory/q' "$STD/.gitignore" >"$scratch/enforced-names"; then
    red "could not read the names the standard's .gitignore enforces from $STD/.gitignore"
  else
    for repo in "${CONSUMERS[@]}"; do
      dir="$REPOS_DIR/$repo"
      declared=""
      if [ -f "$dir/.github/update.json" ] && ! declared="$(jq -r '.generated // [] | .[]' "$dir/.github/update.json")"; then
        red "$repo: could not read the names .github/update.json declares as generated"
        continue
      fi
      {
        cat "$scratch/enforced-names"
        printf '%s\n' "$declared"
      } >"$enforced/.git/info/exclude"
      if ! status="$(git -C "$dir" --no-optional-locks status --porcelain --ignored)" ||
        ! worktrees="$(git -C "$dir" worktree list --porcelain)"; then
        red "$repo: could not read the clone's untracked entries and worktrees"
        continue
      fi
      entries="$(sed -nE 's#^(\?\?|!!) (.+)$#\2#p' <<<"$status")"
      allowed=""
      if [ -n "$entries" ]; then
        allowed="$(git -C "$enforced" -c core.excludesFile=/dev/null check-ignore --no-index --stdin <<<"$entries")"
        if [ $? -gt 1 ]; then
          red "$repo: could not match its untracked and ignored entries against the enforced and the declared names"
          continue
        fi
      fi
      stray=""
      while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        grep -qxF -- "$entry" <<<"$allowed" || stray="$stray $entry"
      done <<<"$entries"
      mapfile -t trees < <(sed -n 's/^worktree //p' <<<"$worktrees")
      outside=""
      for path in "${trees[@]:1}"; do
        case "$path" in "${trees[0]}/.devshell/"*) ;; *) outside="$outside $path" ;; esac
      done
      [ -z "$stray" ] || red "$repo: untracked or ignored outside .devshell/, beside the names the standard's .gitignore enforces and the ones .github/update.json declares as generated:$stray"
      [ -z "$outside" ] || red "$repo: worktree(s) outside .devshell/:$outside"
      [ -n "$stray$outside" ] || ok "$repo: nothing untracked or ignored outside .devshell/ beside the enforced and the declared names, and no worktree outside .devshell/"
    done
  fi

  hdr "metadata drift (sync-meta.sh --check)"
  # sync-meta compares update.json to LIVE GitHub metadata, so it only applies
  # to repos that have a remote -- a local-only WIP (no origin) has nothing to
  # compare and must not false-drift.
  declare -a meta_targets=()
  for r in "${CONSUMERS[@]}"; do has_remote "$r" && meta_targets+=("$r"); done
  if [ "${#meta_targets[@]}" -eq 0 ]; then
    warn "no repos with a remote to check metadata against"
  elif PKG_REPOS_DIR="$REPOS_DIR" GH_OWNER="$OWNER" bash "$STD/sync-meta.sh" --check "${meta_targets[@]}" >"$scratch/meta.log" 2>&1; then
    ok "GitHub description, topics and labels match the standard"
  else
    red "sync-meta.sh --check reported drift:"
    sed 's/^/      /' "$scratch/meta.log"
  fi

  hdr "per-repo: archetype, metadata completeness, license, first-party discipline"
  for repo in "${CONSUMERS[@]}"; do
    dir="$REPOS_DIR/$repo"
    uj="$dir/.github/update.json"
    [ -f "$uj" ] || {
      red "$repo: no .github/update.json"
      continue
    }
    # valid JSON + schema
    if ! jq -e . "$uj" >/dev/null 2>&1; then
      red "$repo: update.json is not valid JSON"
      continue
    fi
    if command -v check-jsonschema >/dev/null 2>&1; then
      if ! check-jsonschema --schemafile "$SCHEMA" "$uj" >"$scratch/schema.log" 2>&1; then
        red "$repo: update.json fails schema"
        sed 's/^/      /' "$scratch/schema.log"
      fi
    fi
    # archetype = upstream.type, must be a known value
    utype="$(jq -r '.upstream.type // "MISSING"' "$uj")"
    known=0
    for k in "${KNOWN_TYPES[@]}"; do [ "$utype" = "$k" ] && known=1; done
    if [ "$known" -eq 1 ]; then
      ok "$repo: archetype '$utype'"
    else
      red "$repo: unknown/absent archetype (upstream.type='$utype')"
    fi
    # metadata completeness: description + at least one topic
    desc="$(jq -r '.description // ""' "$uj")"
    ntopics="$(jq -r '.topics | length // 0' "$uj" 2>/dev/null || echo 0)"
    [ -n "$desc" ] || red "$repo: update.json missing 'description'"
    [ "${ntopics:-0}" -ge 1 ] || red "$repo: update.json missing 'topics'"
    if [ -f "$dir/.github/dependabot.yml" ]; then
      red "$repo: has .github/dependabot.yml (consumers carry none; actions are managed centrally in the standard)"
    fi
    # A custom updater keeps its own scripts/update.sh, so the canonical's
    # full check suite (v2.31.0) never reached it; `--no-build` evaluates every
    # build-time check and runs none. An eval-only pass beside the full suite
    # (one that evaluates every architecture first) is fine; what is refused
    # is a script whose only
    # flake check is `--no-build`.
    if [ "$utype" = "custom" ] && [ -f "$dir/scripts/update.sh" ]; then
      checks=$(grep -E 'nix flake check' "$dir/scripts/update.sh" || true)
      full=$(grep -vE -- '--no-build' <<<"$checks" || true)
      if [ -n "$checks" ] && [ -z "$full" ]; then
        red "$repo: custom scripts/update.sh gates a bump on 'nix flake check --no-build' alone (evaluates the build-time checks, runs none); run the full suite like the canonical's check_suite"
      fi
    fi
    # meta.license accuracy is NOT mechanically gateable here: module-only repos
    # carry no derivation, and overlay repos inherit meta (incl. license) from
    # the nixpkgs base they override, so a grep for `license =` false-fails both.
    # Accuracy is established out-of-band by the fleet license audit, not here.
    # first-party discipline (docs/adopt.md, exactly): a repo IS
    # first-party only when it has NO external upstream (upstream.type == none)
    # AND names the fleet owner as the upstream. A bare `none` with no owner is a
    # third-party pinned module/overlay; a fork/mirror that sets owner == the
    # fleet owner but keeps a TRACKED type (github-*, git-ls-remote, ...) is still
    # third-party and must NOT be held to the first-party discipline. A genuine
    # first-party repo must carry a self-owned version literal and a CHANGELOG.
    uowner="$(jq -r '.upstream.owner // ""' "$uj")"
    if [ "$utype" = "none" ] && [ "$uowner" = "$OWNER" ]; then
      [ -f "$dir/CHANGELOG.md" ] || red "$repo: first-party repo has no CHANGELOG.md"
      # Mirror update.sh's version read: the configured versionAttr in the
      # configured versionFile (defaults: attr `version`, file packageFile), with
      # the same negative-lookbehind so `version` cannot match `fooVersion` -- not
      # a broad repo scan a dependency's version literal could satisfy. A JSON
      # versionFile (version.json, package.json) is read structurally via jq --
      # the Nix-literal grep can never match JSON's `"version": "..."` syntax.
      vattr="$(jq -r '.versionAttr // "version"' "$uj")"
      vfile="$(jq -r '.versionFile // .packageFile // "package.nix"' "$uj")"
      if { [ -f "$dir/$vfile" ] && grep -qP "(?<![A-Za-z_])${vattr}\s*[?=]\s*\"" "$dir/$vfile"; } ||
        { [[ "$vfile" == *.json ]] && [ -f "$dir/$vfile" ] && jq -e --arg a "$vattr" '.[$a] | select(type == "string")' "$dir/$vfile" >/dev/null 2>&1; }; then
        :
      else
        red "$repo: first-party repo declares no '$vattr' literal in $vfile"
      fi
      # python first-party: the single-top-level-package gate must be WIRED
      # (std.lib.pythonSitePackagesCheck), not merely available -- a flat
      # top-level module collides in any merged site-packages (docs/packaging/python.md).
      if [ -f "$dir/pyproject.toml" ] && ! grep -q 'pythonSitePackagesCheck' "$dir/flake.nix" 2>/dev/null; then
        red "$repo: python first-party repo does not wire std.lib.pythonSitePackagesCheck in flake.nix"
      fi
    fi
  done

  # --- architecture honesty -------------------------------------------------
  # The fleet targets a canonical arch set (x86_64-linux + aarch64-linux); CI
  # runs a native runner for each. A repo's SUPPORTED arches are its flake
  # `systems` -- the executable truth CI builds. `declared == built` means an
  # arch a repo does NOT declare is silently unsupported and CI goes green by
  # not trying. This gate forbids that silence: every canonical arch a repo
  # drops must carry a one-line reason in update.json `platforms`, and a reason
  # for an arch the repo DOES build is stale. Needs `nix eval`; skipped under
  # --skip-nix. The canonical set is the standard's own per-system `formatter`
  # attrNames; per-repo support is read from `checks.<arch>` -- a repo supports
  # an arch only if it builds a REAL output there (a package or module/repo
  # check), not the per-system boilerplate every declared system carries.
  if [ "$NIX_MODE" != "skip" ]; then
    hdr "per-repo: architecture honesty (declared systems vs documented drops)"
    canon_json="$(nix eval --json "$STD#formatter" --apply 'builtins.attrNames' 2>"$scratch/arch.log")"
    if [ -z "$canon_json" ]; then
      red "architecture: could not read canonical arch set from the standard ($(tr '\n' ' ' <"$scratch/arch.log"))"
    else
      mapfile -t CANON < <(jq -r '.[]' <<<"$canon_json")
      for repo in "${CONSUMERS[@]}"; do
        dir="$REPOS_DIR/$repo"
        uj="$dir/.github/update.json"
        [ -f "$dir/flake.nix" ] || {
          red "$repo: no flake.nix (architecture)"
          continue
        }
        repo_arch_ok=1
        # A platforms reason for an arch outside the canonical set is meaningless.
        while IFS= read -r k; do
          [ -z "$k" ] && continue
          if ! jq -e --arg a "$k" 'index($a)' <<<"$canon_json" >/dev/null; then
            red "$repo: platforms reason for non-canonical arch '$k'"
            repo_arch_ok=0
          fi
        done < <(jq -r '.platforms // {} | keys[]' "$uj" 2>/dev/null)
        # "Supports arch" == builds a REAL output there: a package or module/repo
        # check, NOT what base emits for every declared system: the pre-commit
        # check and every check marked definedByTheStandard. So declaring an
        # arch in `systems` while building nothing real on it is NOT support -- it
        # needs a documented drop reason, same as not declaring it. This is what
        # keeps per-package meta.platforms filtering honest.
        built_arches=""
        for arch in "${CANON[@]}"; do
          reason="$(jq -r --arg a "$arch" '.platforms[$a] // ""' "$uj" 2>/dev/null)"
          real="$(nix eval --json "$dir#checks.$arch" --apply \
            'cs: builtins.length (builtins.filter (c: !(c.definedByTheStandard or false)) (builtins.attrValues (removeAttrs cs [ "pre-commit" ])))' \
            2>/dev/null)"
          if [ -n "$real" ] && [ "$real" -gt 0 ] 2>/dev/null; then
            built_arches="$built_arches $arch"
            if [ -n "$reason" ]; then
              red "$repo: builds $arch but update.json declares a drop reason for it (stale)"
              repo_arch_ok=0
            fi
          else
            if [ -z "$reason" ]; then
              red "$repo: does not build $arch (no real output) and has no platforms reason"
              repo_arch_ok=0
            fi
          fi
        done
        [ "$repo_arch_ok" -eq 1 ] && ok "$repo: architecture honest (builds:${built_arches:- none})"
      done
    fi
  else
    warn "architecture honesty skipped (--skip-nix; needs nix eval)"
  fi

  # --- off-CI build surface -------------------------------------------------
  # ci.yml builds ONLY `.#checks.<system>`. Packages exposed via
  # `flake.packages.<system>` are the standard's off-CI escape hatch (CUDA/ROCm,
  # very large builds): their CLOSURE is realized by NEITHER CI nor a local
  # `nix flake check` -- only off-CI against a project cache. They must stay
  # eval-gated (a drvEvalCheck in `checks`, which this run's nix flake check
  # exercises), but their build success is never proven here. Name them so a
  # green audit is never misread as "the off-CI build works". This is the
  # accepted off-CI exception (it does NOT fail the audit); it scopes what GREEN
  # means. Needs `nix eval`; skipped under --skip-nix.
  if [ "$NIX_MODE" != "skip" ]; then
    hdr "per-repo: off-CI build surface (realize NOT proven by CI / flake check)"
    canon_offci="$(nix eval --json "$STD#formatter" --apply 'builtins.attrNames' 2>/dev/null)"
    mapfile -t OFFCANON < <(jq -r '.[]?' <<<"${canon_offci:-[]}")
    offci_any=0
    for repo in "${CONSUMERS[@]}"; do
      dir="$REPOS_DIR/$repo"
      [ -f "$dir/flake.nix" ] || continue
      # An off-CI target is a `flake.packages.<arch>` whose build is in NO check:
      # flakeModules.base aliases each perSystem package into `checks` as
      # `package-<name>` (so CI builds it), so a package with no matching
      # `package-<name>` check is the off-CI escape hatch -- its closure is
      # realized off-CI only. Cheap + alias-proof: read attribute names only (no
      # drvPath, so the heavy CUDA/ROCm graph is never instantiated here), and
      # fail closed (an ambiguous `default` alias is listed, never dropped).
      targets=""
      for arch in "${OFFCANON[@]}"; do
        pkgs="$(nix eval --json "$dir#packages.$arch" --apply 'builtins.attrNames' 2>/dev/null || echo '[]')"
        checks="$(nix eval --json "$dir#checks.$arch" --apply 'builtins.attrNames' 2>/dev/null || echo '[]')"
        while IFS= read -r n; do
          [ -z "$n" ] && continue
          case " $targets " in *" $n "*) : ;; *) targets="$targets $n" ;; esac
        done < <(jq -rn --argjson p "$pkgs" --argjson c "$checks" '
          ($c | map(select(startswith("package-")) | ltrimstr("package-"))) as $built
          | $p | map(select(. as $n | ($built | index($n)) | not)) | .[]')
      done
      if [ -n "$targets" ]; then
        offci_any=1
        info "$repo: off-CI target(s) [${targets# }] -- realize proven off-CI only (project cache), not by CI/flake check; must stay eval-gated"
      fi
    done
    [ "$offci_any" -eq 0 ] && ok "no off-CI build targets (every declared build is covered by CI)"
  fi

  # --- documentation truth (documented .#outputs exist) ----------------------
  # A README that shows `nix build .#foo` / `.#foo` claims the flake produces an
  # output `foo`; when it does not
  # a copy-pasted command fails and the docs lie. Enumerate
  # the flake's real output attrs and red every documented local `.#<attr>` not
  # among them. Only local `.#` fragments are judged (unambiguously this flake);
  # nixpkgs and other-flake fragments carry no `.#` and are ignored. A structural
  # prefix token (a system, or an output-set name) is not a build target and is
  # skipped. Needs `nix eval`; skipped under --skip-nix.
  if [ "$NIX_MODE" != "skip" ]; then
    hdr "per-repo: documentation truth (documented .#outputs exist)"
    for repo in "${CONSUMERS[@]}"; do
      dir="$REPOS_DIR/$repo"
      # Enumerate on the repo's own system: a repo that builds one arch has no
      # outputs under the other, and reading the missing one would call every
      # documented attribute a lie.
      docsys="$(
        nix eval --json "$dir#packages" --apply 'builtins.attrNames' 2>/dev/null |
          jq -r '.[0] // empty' 2>/dev/null
      )"
      [ -n "$docsys" ] || docsys="x86_64-linux"
      [ -f "$dir/README.md" ] || {
        info "$repo: no README.md"
        continue
      }
      [ -f "$dir/flake.nix" ] || {
        red "$repo: no flake.nix (documentation truth)"
        continue
      }
      valid="$(
        for out in packages apps checks devShells; do
          nix eval --json "$dir#$out.$docsys" --apply 'builtins.attrNames' 2>/dev/null |
            jq -r '.[]?' 2>/dev/null
        done
      )"
      docs_ok=1
      while IFS= read -r attr; do
        [ -z "$attr" ] && continue
        # strip a leading packages./apps./checks./devShells. (+ optional system)
        # prefix; the OUTPUT is then the FIRST remaining segment. A trailing
        # `.version` / `.drvPath` is attribute access on that output (e.g.
        # `.#mesa-git.version`), not a separate target, so it must not be judged.
        norm="$(sed -E 's/^(packages|apps|checks|devShells)\.[a-z0-9_]+-linux\.//; s/^(packages|apps|checks|devShells)\.//' <<<"$attr")"
        head="${norm%%.*}"
        case "$head" in
        "" | packages | apps | checks | devShells | x86_64-linux | aarch64-linux) continue ;;
        esac
        if ! grep -qxF "$head" <<<"$valid"; then
          red "$repo: README documents .#$attr but the flake has no such output"
          docs_ok=0
        fi
      done < <(
        grep -oE '\.#[a-zA-Z0-9_.-]+' "$dir/README.md" 2>/dev/null |
          sed -E 's/^\.#//' | sort -u
      )
      [ "$docs_ok" -eq 1 ] && ok "$repo: documented .#outputs all resolve"
    done
  fi

  # --- temporary overlays (captured + heal-wired) ----------------------------
  # Every temporary divergence from nixpkgs -- a regression bridge, an added
  # dependency, a version pin -- is one { meta, predicate, overlay } fix per
  # file in overlays/.
  # Each must be well-formed, carry EXACTLY ONE heal
  # predicate (dropWhen for eval-visible, dropWhenBuilds for build-time-only),
  # and the repo must export overlays.probe (the composition WITHOUT fixes) for
  # the heal probe. Every live fix is NAMED here so a workaround can never hide;
  # the heal job in maintenance.yml removes one automatically once it fires.
  if [ "$NIX_MODE" != "skip" ]; then
    hdr "per-repo: temporary overlays (overlays/*.nix -- captured + heal-wired)"
    tmpov_any=0
    for repo in "${CONSUMERS[@]}"; do
      dir="$REPOS_DIR/$repo"
      [ -d "$dir/overlays" ] || continue
      mapfile -t ovfiles < <(find "$dir/overlays" -maxdepth 1 -name '*.nix' | sort)
      if [ ${#ovfiles[@]} -eq 0 ]; then
        red "$repo: overlays/ exists but holds no .nix fix (remove the empty dir)"
        continue
      fi
      if ! nix eval "$dir#overlays.probe" >/dev/null 2>&1; then
        red "$repo: has overlays/ fixes but exports no overlays.probe (the heal probe needs it)"
      fi
      for f in "${ovfiles[@]}"; do
        name="$(basename "$f" .nix)"
        m="$(nix eval --json --impure --expr \
          "let v = import $f; in { r = v.meta.reason; w = v.meta.owns or [ ]; d = v ? dropWhen; b = v ? dropWhenBuilds; o = v ? overlay; dated = v.meta ? added; }" \
          2>/dev/null)" || {
            red "$repo: overlays/$name.nix malformed (needs meta.reason, overlay, and one of dropWhen/dropWhenBuilds)"
            continue
          }
        if ! jq -e '(.d != .b) and .o and (.r | type == "string" and length > 0) and (.w | type == "array" and all(type == "string"))' <<<"$m" >/dev/null; then
          red "$repo: overlays/$name.nix malformed meta, meta.owns not a list of repository paths, missing overlay, or not exactly one of dropWhen/dropWhenBuilds"
          continue
        fi
        if jq -e '.dated' <<<"$m" >/dev/null; then
          red "$repo: overlays/$name.nix carries meta.added, which is not read any more: a fix's age is the date git first records the file; delete the field"
        fi
        owned=()
        owns=$(jq -r '.w[]' <<<"$m") || {
          red "$repo: overlays/$name.nix: could not read meta.owns"
          continue
        }
        [ -z "$owns" ] || mapfile -t owned <<<"$owns"
        if ! unit_errors=$(git -C "$dir" ls-files -z | (cd "$dir" && bash "$STD/scripts/check-fix-unit.sh" "overlays/$name.nix" "${owned[@]}") ); then
          while IFS= read -r line; do red "$repo: $line"; done <<<"$unit_errors"
          continue
        fi
        if jq -e '.b' <<<"$m" >/dev/null; then
          fixedOutput="$(nix eval --json --impure --expr \
            "let flake = builtins.getFlake \"$dir\"; pkgs = import flake.inputs.nixpkgs { system = builtins.currentSystem; config.allowUnfree = true; overlays = [ flake.overlays.probe ]; }; in ((import $f).dropWhenBuilds pkgs) ? outputHash" \
            2>/dev/null)" || fixedOutput="unevaluable"
          if [ "$fixedOutput" != "false" ]; then
            red "$repo: overlays/$name.nix dropWhenBuilds must name a derivation that is not fixed-output: a fetch reads as built once its output is in the store (got: $fixedOutput)"
            continue
          fi
        fi
        tmpov_any=1
        since=$(git -C "$dir" log --diff-filter=A --format=%as -- "overlays/$name.nix" | tail -n 1)
        info "$repo: temporary overlay '$name' (added ${since:-in a change not committed yet}): $(jq -r .r <<<"$m")"
      done
    done
    [ "$tmpov_any" -eq 0 ] && ok "no temporary overlays in the fleet"
  fi

  # --- overlays compose against the consumer ---------------------------------
  # An overlay written as `self.packages.${system}.thing` hands back a package
  # this repo already built against the nixpkgs in its own flake.lock. The
  # consumer's nixpkgs, their overlays and any fix they carry are ignored, and
  # their system gains a second closure for one package. It evaluates cleanly,
  # so nothing else catches it.
  hdr "per-repo: overlays compose against the consumer's nixpkgs"
  for repo in "${CONSUMERS[@]}"; do
    dir="$REPOS_DIR/$repo"
    [ -f "$dir/flake.nix" ] || continue
    body=$(awk '/overlays\.[a-zA-Z]+ = /{f=1} f{print} f&&/^ *};$/{exit}' "$dir/flake.nix" 2>/dev/null || true)
    # shellcheck disable=SC2016  # the pattern is literal on purpose: it must not expand
    if grep -q 'self\.packages\.\${' <<<"$body"; then
      red "$repo: overlay returns self.packages.\${system}, so a consumer gets this repo's build against its own nixpkgs instead of theirs; call the package with the consumer's set (final.callPackage)"
    fi
  done

  # --- license consistency (README License section <-> LICENSE file) ----------
  # The README's License section is static text; nothing else ties it to the
  # LICENSE actually shipped, so a relicense could drift silently.
  # Fingerprint the LICENSE and require the section to name it.
  # meta.license accuracy vs upstream remains the documented out-of-band
  # judgment (module/overlay repos carry no gateable literal).
  hdr "per-repo: license consistency (README License section names the LICENSE)"
  for repo in "${CONSUMERS[@]}"; do
    dir="$REPOS_DIR/$repo"
    [ -f "$dir/LICENSE" ] || {
      red "$repo: no LICENSE file"
      continue
    }
    [ -f "$dir/README.md" ] || {
      red "$repo: no README.md"
      continue
    }
    lic=""
    grep -q 'Permission is hereby granted, free of charge' "$dir/LICENSE" && lic="MIT"
    if grep -q 'GNU GENERAL PUBLIC LICENSE' "$dir/LICENSE"; then
      lic_head=$(head -5 "$dir/LICENSE" 2>/dev/null || true)
      if grep -q 'Version 2' <<<"$lic_head"; then lic="GPL-2.0"; else lic="GPL-3.0"; fi
    fi
    grep -q 'GNU AFFERO GENERAL PUBLIC LICENSE' "$dir/LICENSE" && lic="AGPL-3.0"
    grep -q 'Altered source versions must be plainly marked' "$dir/LICENSE" && lic="Zlib"
    grep -q 'This is free and unencumbered software' "$dir/LICENSE" && lic="Unlicense"
    if [ -z "$lic" ]; then
      red "$repo: LICENSE not recognized by the fingerprint set (extend fleet-audit)"
      continue
    fi
    stated="$(sed -n '/^## License$/,/^## /p' "$dir/README.md" | sed '1d;/^## /d')"
    if [ -z "$stated" ]; then
      red "$repo: README has no License section, so it does not say what the LICENSE file is"
      continue
    fi
    lic_ok=0
    case "$lic" in
    MIT) grep -qwi 'MIT' <<<"$stated" && lic_ok=1 ;;
    GPL-2.0) grep -qiE 'gpl[^0-9]{0,3}2' <<<"$stated" && lic_ok=1 ;;
    GPL-3.0) grep -qiE 'gpl[^0-9]{0,3}3' <<<"$stated" && ! grep -qi 'agpl' <<<"$stated" && lic_ok=1 ;;
    AGPL-3.0) grep -qi 'agpl' <<<"$stated" && lic_ok=1 ;;
    Zlib) grep -qi 'zlib' <<<"$stated" && lic_ok=1 ;;
    Unlicense) grep -qi 'unlicense' <<<"$stated" && lic_ok=1 ;;
    esac
    if [ "$lic_ok" -eq 1 ]; then
      ok "$repo: the README's License section names the LICENSE file's license ($lic)"
    else
      red "$repo: the README's License section does not name the LICENSE file's license ($lic)"
    fi
  done

  if [ "$NIX_MODE" != "skip" ]; then
    flag=""
    [ "$NIX_MODE" = "no-build" ] && flag="--no-build"
    hdr "nix flake check $flag (std-conformance + eval${flag:+ only})"
    for repo in "${CONSUMERS[@]}"; do
      dir="$REPOS_DIR/$repo"
      [ -f "$dir/flake.nix" ] || {
        red "$repo: no flake.nix"
        continue
      }
      if nix flake check $flag "$dir" >"$scratch/flake.log" 2>&1; then
        ok "$repo: nix flake check"
      else
        red "$repo: nix flake check failed"
        tail -8 "$scratch/flake.log" | sed 's/^/      /'
      fi
    done
  else
    warn "nix flake check skipped (--skip-nix)"
  fi
fi

# ============================================================================
# REMOTE / GITHUB CHECKS
# ============================================================================
if [ "$DO_REMOTE" -eq 1 ]; then
  need gh

  # gh, with ONE retry on a transient failure (token/keyring races, secondary
  # rate-limits, a network blip). On success: stdout on stdout, exit 0. On a
  # persistent failure: exit non-zero with gh's stderr in $scratch/gh.log, so the
  # caller fails CLOSED with the real reason instead of misreading an error body
  # as data -- a 401 body is not a stale branch, an empty hasIssuesEnabled is not
  # "Issues disabled". (Both were real false-REDs before this guard.)
  gh_try() {
    local out
    out="$(command gh "$@" 2>"$scratch/gh.log")" && {
      printf '%s' "$out"
      return 0
    }
    sleep 2
    out="$(command gh "$@" 2>"$scratch/gh.log")" || return 1
    printf '%s' "$out"
  }
  gherr() { tr '\n' ' ' <"$scratch/gh.log" | head -c 160; }

  # The fleet is every repo on GitHub carrying .github/update.json, not the
  # set that happens to be cloned here: sync, roll and this audit all walk the
  # clones, so a consumer with no clone is reached by none of them. A full
  # sweep must see the whole fleet; a named-target run is scoped by the caller
  # and skips this.
  if [ "${#TARGETS[@]}" -eq 0 ]; then
    hdr "remote: every GitHub consumer is cloned here (fleet discovery)"
    if ! remote_repos="$(gh_try repo list "$OWNER" --limit 200 --json name,isArchived --jq '.[] | select(.isArchived | not) | .name')"; then
      red "could not list the repositories of $OWNER (gh error: $(gherr))"
    elif [ -z "$remote_repos" ]; then
      red "the repository list of $OWNER came back empty (unexpected)"
    else
      missing=""
      while IFS= read -r name; do
        [ -n "$name" ] || continue
        if ! remote_dormant=$(gh_try api "repos/$OWNER/$name/contents/.github/update.json" --jq '.content | gsub("\n"; "") | @base64d | fromjson | .dormant // ""'); then
          case "$(cat "$scratch/gh.log")" in
          *"Not Found"*) continue ;;
          *)
            red "$name: could not read .github/update.json on GitHub (gh error: $(gherr))"
            continue
            ;;
          esac
        fi
        [ -z "$remote_dormant" ] || continue
        [ -f "$REPOS_DIR/$name/.github/update.json" ] || missing="$missing $name"
      done <<<"$remote_repos"
      if [ -z "$missing" ]; then
        ok "every GitHub consumer has a clone under $REPOS_DIR"
      else
        red "GitHub consumer(s) with no clone under $REPOS_DIR, so no sync, roll or audit ever reaches them:$missing"
      fi
    fi
  fi

  hdr "remote: branches normalized (main, testing for a next release, no stale update/*), and the clone holds what GitHub holds"
  for repo in "${CONSUMERS[@]}"; do
    has_remote "$repo" || {
      warn "$repo: no git remote - remote checks skipped (local-only repo)"
      continue
    }
    if ! heads="$(gh_try api "repos/$(gh_slug "$repo")/branches" --jq '.[] | "\(.name) \(.commit.sha)"')"; then
      red "$repo: could not list branches (gh error: $(gherr))"
      continue
    fi
    if [ -z "$heads" ]; then
      red "$repo: no branches returned (unexpected empty result)"
      continue
    fi
    branches="$(cut -d' ' -f1 <<<"$heads")"
    extra="$(bash "$STD/scripts/extra-branches.sh" <<<"$branches")"
    if [ -z "$extra" ]; then
      ok "$repo: only $(tr '\n' ' ' <<<"$branches" | sed 's/ $//')"
    else
      red "$repo: stale/extra branches: $(tr '\n' ' ' <<<"$extra")"
    fi
    dir="$REPOS_DIR/$repo"
    held=$fails
    shas=()
    unfetched=0
    while read -r name sha; do
      shas+=("$sha")
      if ! git -C "$dir" rev-parse -q --verify "$sha^{commit}" >/dev/null; then
        red "$repo: GitHub's $name points at a commit this clone has not fetched, so the clone is behind; its unpushed commits are counted once it has"
        unfetched=1
      elif git -C "$dir" rev-parse -q --verify "refs/heads/$name" >/dev/null; then
        if ! behind="$(git -C "$dir" rev-list --count "refs/heads/$name..$sha")"; then
          red "$repo: could not count the commits local $name lacks"
        elif [ "$behind" -gt 0 ]; then
          red "$repo: local $name is $behind commit(s) behind GitHub's $name"
        fi
      fi
    done <<<"$heads"
    [ "$unfetched" -eq 0 ] || continue
    if ! local_branches="$(git -C "$dir" for-each-ref --format='%(refname:lstrip=2)' refs/heads/)"; then
      red "$repo: could not list the clone's branches"
      continue
    fi
    while read -r b; do
      [ -n "$b" ] || continue
      if ! ahead="$(git -C "$dir" rev-list --count "refs/heads/$b" --not "${shas[@]}")"; then
        red "$repo: could not count the commits of local $b that GitHub lacks"
      elif [ "$ahead" -gt 0 ]; then
        red "$repo: local $b holds $ahead commit(s) no branch on GitHub holds"
      fi
    done <<<"$local_branches"
    [ "$fails" -eq "$held" ] && ok "$repo: the clone holds what GitHub holds and nothing more"
  done

  hdr "remote: each flake.lock pins the head of the branch its std input follows"
  for repo in "${CONSUMERS[@]}"; do
    if ! pin="$(jq -er '.nodes.std | select(.locked.owner and .locked.repo and .locked.rev and .original.ref) | "\(.locked.owner)/\(.locked.repo) \(.original.ref) \(.locked.rev)"' "$REPOS_DIR/$repo/flake.lock")"; then
      red "$repo: flake.lock has no std input locked from a GitHub branch"
      continue
    fi
    read -r src ref rev <<<"$pin"
    if ! head="$(gh_try api "repos/$src/branches/$ref" --jq '.commit.sha')"; then
      if grep -qF 'HTTP 404' "$scratch/gh.log"; then
        red "$repo: std follows $ref, which is no branch of $src, so no lock refresh moves it"
      else
        red "$repo: could not read the head of $src $ref (gh error: $(gherr))"
      fi
      continue
    fi
    if [ "$rev" = "$head" ]; then
      ok "$repo: flake.lock pins the head of $src $ref"
      continue
    fi
    if ! tags="$(gh_try api --paginate "repos/$src/tags" --jq '.[] | "\(.commit.sha) \(.name)"')"; then
      red "$repo: could not list the tags of $src (gh error: $(gherr))"
      continue
    fi
    pinned="$(awk -v sha="$rev" '$1 == sha { printf "%s%s", sep, $2; sep = " " }' <<<"$tags")"
    current="$(awk -v sha="$head" '$1 == sha { printf "%s%s", sep, $2; sep = " " }' <<<"$tags")"
    red "$repo: flake.lock pins $src at ${pinned:-$rev} while its $ref branch is at ${current:-$head}"
  done

  hdr "remote: Issues enabled + no unresolved automation report"
  for repo in "${CONSUMERS[@]}"; do
    has_remote "$repo" || continue
    # Issues must be ENABLED: update.yml/maintenance.yml report a failed update or
    # lock bump by FILING an issue. A repo with Issues disabled swallows every such
    # failure silently, so a disabled-Issues repo is a hard red, not a clean pass.
    if ! en="$(gh_try repo view "$(gh_slug "$repo")" --json hasIssuesEnabled --jq '.hasIssuesEnabled')"; then
      red "$repo: could not query Issues setting (gh error: $(gherr))"
      continue
    fi
    if [ "$en" != "true" ]; then
      red "$repo: GitHub Issues are disabled (the update/maintenance workflows cannot report failures)"
      continue
    fi
    # Only the AUTOMATION's own reports gate certification: an open `maintenance`
    # or `update-failed` issue means the plumbing is broken and unattended. A
    # human bug report is real work, not broken plumbing -- counting it made the
    # fleet permanently un-certifiable, which only teaches you to ignore the
    # oracle. Those are NAMED below so they can never hide either.
    # Repeating --label ANDs the labels, so querying `--label maintenance
    # --label update-failed` asks for issues carrying BOTH and never matches a
    # real report, which carries exactly one. One query, partitioned here.
    if ! issues="$(gh_try issue list -R "$(gh_slug "$repo")" --state open -L 200 --json number,title,labels)"; then
      red "$repo: could not query automation issues (gh error: $(gherr))"
      continue
    fi
    auto="$(printf '%s' "$issues" | jq -r '[.[] | select((.labels // []) | map(.name) | (index("maintenance") // index("update-failed"))) | "#\(.number) \(.title)"] | join("; ")')"
    n="$(printf '%s' "$issues" | jq -r '[.[] | select((.labels // []) | map(.name) | (index("maintenance") // index("update-failed")))] | length')"
    if [ "${n:-x}" = "0" ]; then
      ok "$repo: Issues enabled, no unresolved automation report"
    else
      red "$repo: $n unresolved automation report(s): $auto"
    fi
    other="$(printf '%s' "$issues" | jq -r '[.[] | select((.labels // []) | map(.name) | (index("maintenance") // index("update-failed")) | not) | "#\(.number) \(.title)"] | join("; ")')"
    [ -n "$other" ] && info "$repo: open bug report(s), not a plumbing failure: $other"
    untyped="$(printf '%s' "$issues" | jq -r -f "$STD/scripts/untyped-issues.jq")"
    [ -n "$untyped" ] && info "$repo: open issue(s) without exactly one type label: $untyped"
    unscoped="$(printf '%s' "$issues" | jq -r -f "$STD/scripts/unscoped-issues.jq")"
    [ -n "$unscoped" ] && info "$repo: open issue(s) whose title names no part: $unscoped"
  done

  hdr "remote: open pull requests"
  for repo in "${CONSUMERS[@]}"; do
    has_remote "$repo" || continue
    if ! pulls="$(gh_try api --paginate "repos/$(gh_slug "$repo")/pulls?state=open&per_page=100" --jq '.[] | "#\(.number) by \(.user.login): \(.title)"')"; then
      red "$repo: could not read its open pull requests (gh error: $(gherr))"
    elif [ -n "$pulls" ]; then
      info "$repo: open pull request(s): ${pulls//$'\n'/; }"
    else
      ok "$repo: no open pull request"
    fi
  done

  never_started_for_billing() {
    local jobs job ann
    jobs="$(gh_try api "repos/$1/actions/runs/$2/jobs?per_page=100" --jq '.jobs[] | select(.conclusion == "failure") | .id')" || return 1
    for job in $jobs; do
      ann="$(gh_try api "repos/$1/check-runs/$job/annotations" --jq '.[].message')" || return 1
      if grep -qF 'was not started because' <<<"$ann"; then return 0; fi
    done
    return 1
  }

  hdr "remote: CI complete + green (latest run that did work, per required workflow on main)"
  for repo in "${CONSUMERS[@]}"; do
    has_remote "$repo" || continue
    required=(ci.yml maintenance.yml update.yml)
    if [ "$(jq -r '.upstream.type' "$REPOS_DIR/$repo/.github/update.json")" = none ]; then
      required=(ci.yml maintenance.yml)
    fi
    repo_ok=1
    for wf in "${required[@]}"; do
      if ! runs="$(gh_try run list -R "$(gh_slug "$repo")" --branch main --workflow "$wf" -L 30 \
        --json event,conclusion,status,databaseId,createdAt)"; then
        red "$repo: could not list the runs of '$wf' (gh error: $(gherr))"
        repo_ok=0
        continue
      fi
      scheduled=true
      [ "$wf" != ci.yml ] || scheduled=false
      if [ "$scheduled" = true ]; then
        while read -r id conclusion; do
          [ "$conclusion" = success ] || break
          if ! cadence_gate_alone="$(gh_try api "repos/$(gh_slug "$repo")/actions/runs/$id/jobs?per_page=100" \
            --jq '[.jobs[] | select(.conclusion != "skipped")] | length == 1')"; then
            red "$repo: could not list the jobs of run $id of '$wf' (gh error: $(gherr))"
            repo_ok=0
            continue 2
          fi
          [ "$cadence_gate_alone" = true ] || break
          runs="$(jq --argjson id "$id" 'map(if .databaseId == $id then .conclusion = "skipped" else . end)' <<<"$runs")"
        done < <(jq -r '.[] | select(.event != "pull_request" and .conclusion != "skipped") | "\(.databaseId) \(.conclusion)"' <<<"$runs")
      fi
      latest="$(jq -r --argjson now "$(date +%s)" --argjson scheduled "$scheduled" \
        -f "$STD/scripts/latest-worked-run.jq" <<<"$runs")"
      case "$latest" in
      completed/success) ;;
      none | "")
        red "$repo: required workflow '$wf' has no run on main"
        repo_ok=0
        ;;
      stopped/*)
        red "$repo: workflow '$wf' has no run on main for ${latest#stopped/} days, so its daily schedule no longer fires"
        repo_ok=0
        ;;
      cadence-only/*)
        red "$repo: workflow '$wf' skipped each of its last ${latest#cadence-only/} runs on main, so it did no work in that window"
        repo_ok=0
        ;;
      queued/* | in_progress/* | requested/* | waiting/* | pending/*)
        # transient: a run is in flight. Not green yet, but not a failure --
        # warn (does not fail the audit); re-run once the run completes.
        warn "$repo: workflow '$wf' latest run on main is in progress ($latest)"
        ;;
      */null)
        red "$repo: workflow '$wf' latest run on main completed with no conclusion ($latest)"
        repo_ok=0
        ;;
      completed/*)
        run_id="$(jq -r 'map(select(.event != "pull_request" and .conclusion != "skipped")) | .[0].databaseId' <<<"$runs")"
        if never_started_for_billing "$(gh_slug "$repo")" "$run_id"; then
          red "$repo: workflow '$wf' latest run on main was never started: GitHub refused it at the Actions spending limit (a private repo past its included minutes)"
        else
          red "$repo: workflow '$wf' latest run on main = ${latest#completed/}"
        fi
        repo_ok=0
        ;;
      *)
        warn "$repo: workflow '$wf' latest run on main is $latest"
        ;;
      esac
    done
    [ "$repo_ok" -eq 1 ] && ok "$repo: CI/Maintenance/Update green on main"
  done
fi

# ============================================================================
# Coverage-honest verdict. "FLEET GREEN" is the FULL-certification signal and
# must mean every dimension actually ran: local conformance/eval/arch AND the
# remote half (open-issues, branches, and CI-green -- the ONLY proof that builds
# realize and that no failure issue is open). A partial run (only one half, or
# --skip-nix) cannot make that claim, so it gets a clearly-scoped PARTIAL
# verdict naming what was NOT audited -- never a bare GREEN, and never exit 0.
# Tri-state: 0 = GREEN (fully certified), 1 = RED (a real defect), 3 = PARTIAL
# (ran clean but coverage incomplete). 2 stays reserved for usage/environment
# errors. Fail-closed: absent coverage is surfaced, not silently passed.
fully_certified=0
if [ "$DO_LOCAL" -eq 1 ] && [ "$DO_REMOTE" -eq 1 ] && [ "$NIX_MODE" != "skip" ]; then
  fully_certified=1
fi

hdr "summary"
printf 'repos audited: %d   failures: %d   warnings: %d\n' "${#CONSUMERS[@]}" "$fails" "$warns"
printf 'coverage: local=%d remote=%d nix=%s\n' "$DO_LOCAL" "$DO_REMOTE" "$NIX_MODE"
if [ "$fails" -gt 0 ]; then
  echo "FLEET RED"
  exit 1
fi
if [ "$fully_certified" -ne 1 ]; then
  missing=""
  [ "$DO_REMOTE" -ne 1 ] && missing="$missing remote(open-issues,branches,clone-vs-GitHub,lock-vs-release,CI-green=build+issue proof)"
  [ "$DO_LOCAL" -ne 1 ] && missing="$missing local(conformance,metadata,eval,arch)"
  [ "$NIX_MODE" = "skip" ] && missing="$missing nix(eval,arch,off-CI-surface,flake-check)"
  echo "FLEET PARTIAL (local checks clean; NOT fully certified)"
  echo "  not audited:${missing:- none}"
  echo "  to fully certify: PKG_REPOS_DIR=$REPOS_DIR $0 ${TARGETS[*]:-}"
  exit 3
fi
echo "FLEET GREEN"
exit 0
