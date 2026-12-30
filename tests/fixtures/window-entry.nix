{
  nixpkgs,
  standard,
  entry,
  class ? "",
}:
let
  pkgs = import nixpkgs { system = builtins.currentSystem; };
in
(import (standard + "/lib.nix")).guiStartsBare {
  inherit pkgs;
  seconds = 5;
  windowSeconds = 60;
  program = "${pkgs.weston}/bin/weston-flower";
  app = pkgs.runCommand "flower" { } ''
    mkdir -p "$out/share/applications"
    printf '%s\n' "[Desktop Entry]" "StartupWMClass=${class}" >"$out/share/applications/${entry}.desktop"
  '';
}
