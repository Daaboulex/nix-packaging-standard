{
  nixpkgs,
  standard,
  entry,
  class ? "",
  nameless ? false,
}:
let
  pkgs = import nixpkgs { system = builtins.currentSystem; };
in
(import (standard + "/lib.nix")).guiStartsBare {
  inherit pkgs;
  seconds = 5;
  windowSeconds = 60;
  program = "${pkgs.weston}/bin/${if nameless then "weston-presentation-shm" else "weston-flower"}";
  app = pkgs.runCommand "flower" { } ''
    mkdir -p "$out/share/applications"
    printf '%s\n' "[Desktop Entry]" "StartupWMClass=${class}" >"$out/share/applications/${entry}.desktop"
  '';
}
