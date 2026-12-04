{ pkgs, hookTool }:
pkgs.writeShellApplication {
  name = "std-home-proof";
  runtimeInputs = [
    pkgs.coreutils
    pkgs.findutils
    pkgs.git
  ];
  text = ''
    root=$(git rev-parse --show-toplevel)
    mkdir -p "$root/.devshell"
    probe=$(mktemp -d "$root/.devshell/home-proof.XXXXXX")
    trap 'rm -rf "$probe"' EXIT
    git clone -q --local --no-hardlinks "$root" "$probe/repo"
    mkdir -p "$probe/home" "$probe/tmp" "$probe/run"
    flake="$probe/repo"
    ref=$(sed -n 's/^use flake \([^ ]*\).*/\1/p' "$root/.envrc" 2>/dev/null | head -1)
    case "$ref" in
      ../Portable-Builder*)
        ln -s "$(cd "$root/../Portable-Builder" && pwd)" "$probe/Portable-Builder"
        flake="$probe/Portable-Builder''${ref#../Portable-Builder}"
        ;;
    esac
    in_shell() {
      (
        cd "$probe/repo" && env -i HOME="$probe/home" TMPDIR="$probe/tmp" XDG_RUNTIME_DIR="$probe/run" USER="''${USER:-user}" LOGNAME="''${USER:-user}" PATH="$PATH" TERM=dumb \
          NIX_SSL_CERT_FILE="''${NIX_SSL_CERT_FILE:-/etc/ssl/certs/ca-certificates.crt}" \
          SSL_CERT_FILE="''${SSL_CERT_FILE:-/etc/ssl/certs/ca-certificates.crt}" \
          nix develop "$flake" -c "$@"
      )
    }
    leftovers() {
      local did=$1 they=$2 written left ran status stray linked
      local hook_tmp=()
      written=$(cd "$probe/home" && find . -mindepth 1 \
        -not -path './.cache/nix*' -not -path './.local/state/nix*' -not -path './.local/share/nix*' -not -path './.config/nix*' \
        -not -path './.cache' -not -path './.local' -not -path './.local/state' -not -path './.local/share' -not -path './.config' | sort)
      left=$(cd "$probe/tmp" && find . -mindepth 1 \( -path './nix-develop-*' -o -path './nix-shell.*' \) -prune -o -print | sort)
      if [ -L "$probe/repo/.devshell/tmp" ]; then
        linked=$(readlink "$probe/repo/.devshell/tmp")
        hook_tmp=(-path "./''${linked#"$probe/run/"}" -prune -o)
      fi
      ran=$(cd "$probe/run" && find . -mindepth 1 "''${hook_tmp[@]}" -print | sort)
      status=$(git -C "$probe/repo" status --porcelain --ignored)
      stray=$(
        while IFS= read -r entry; do
          case "$entry" in
            "?? .devshell/" | "!! .devshell/" | "?? .pre-commit-config.yaml" | "!! .pre-commit-config.yaml") ;;
            "?? "* | "!! "*) printf '%s\n' "''${entry:3}" ;;
          esac
        done <<<"$status"
      )
      if [ -n "$written" ]; then
        echo "std-home-proof: $did in a fresh clone with an empty HOME, and $they wrote there; pin each tool into .devshell:"
        echo "$written"
      fi
      if [ -n "$left" ]; then
        echo "std-home-proof: $did with an empty TMPDIR of its own, and $they left this there beside Nix's own nix-develop-* and nix-shell.* folders; keep scratch files under the TMPDIR devStateHook sets:"
        echo "$left"
      fi
      if [ -n "$ran" ]; then
        echo "std-home-proof: $did with a runtime dir of its own, and $they left this there beside the temp folder devStateHook makes; keep scratch files in that folder, which TMPDIR and .devshell/tmp name:"
        echo "$ran"
      fi
      if [ -n "$stray" ]; then
        echo "std-home-proof: $did in a fresh clone, and $they left this untracked or ignored beside .devshell/ and .pre-commit-config.yaml; pin each tool into .devshell:"
        echo "$stray"
      fi
      found="$written$left$ran$stray"
    }
    in_shell true
    leftovers "entered the dev shell" it
    if [ -n "$found" ]; then
      exit 1
    fi
    echo "std-home-proof: entered the dev shell in a fresh clone with an empty HOME and an empty TMPDIR of its own, and it wrote nothing in HOME and left nothing in TMPDIR beside Nix's own folders"
    echo "std-home-proof: it left nothing in its runtime dir beside the temp folder devStateHook makes, and nothing untracked or ignored in the clone beside .devshell/ and .pre-commit-config.yaml"
    if ! in_shell ${hookTool} run --all-files --config .pre-commit-config.yaml --hook-stage pre-commit >"$probe/hooks.log" 2>&1; then
      cat "$probe/hooks.log"
      echo "std-home-proof: the hooks a commit runs failed over every file of the fresh clone, as above"
      exit 1
    fi
    leftovers "ran the hooks a commit runs over every file" they
    if [ -n "$found" ]; then
      exit 1
    fi
    echo "std-home-proof: then ran the hooks a commit runs over every file of the clone, and they too wrote nothing in HOME and left nothing in TMPDIR, the runtime dir or the clone beside those"
  '';
}
