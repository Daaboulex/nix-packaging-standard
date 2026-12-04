{ pkgs }:
pkgs.writeShellApplication {
  name = "std-hooks-current";
  runtimeInputs = [
    pkgs.coreutils
    pkgs.git
  ];
  text = ''
    # why: only a Nix build sets NIX_BUILD_TOP without IN_NIX_SHELL, and it runs the config evaluated from the very tree it checks
    if [ -n "''${NIX_BUILD_TOP:-}" ] && [ -z "''${IN_NIX_SHELL:-}" ]; then
      exit 0
    fi
    root=$(git rev-parse --show-toplevel)
    if ! installed=$(readlink "$root/.pre-commit-config.yaml"); then
      echo "std-hooks-current: $root/.pre-commit-config.yaml is not the link the dev shell installs; install the hooks with: nix develop -c true"
      exit 1
    fi
    system=$(nix config show system)
    declared=$(nix eval --raw --no-write-lock-file "$root#devShells.$system.default.hookConfig")
    if [ "$installed" != "$declared" ]; then
      echo "std-hooks-current: the hooks here run $installed, but this tree declares $declared; refresh them with: nix develop -c true"
      exit 1
    fi
  '';
}
