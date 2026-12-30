{
  nixpkgs,
  standard,
  run,
  which,
}:
let
  pkgs = import nixpkgs { system = builtins.currentSystem; };
  asks = pkgs.writeShellScript "asks" "command -v lspci || echo no GPU found";
  has = pkgs.writeShellScript "has" "PATH=$PATH:${pkgs.pciutils}/bin; command -v lspci";
  opens = pkgs.writeScript "opens" ''
    #!${pkgs.python3}/bin/python3
    import ctypes
    for library in ["libGLX.so.1", "libabsent.so.7"]:
        try:
            ctypes.CDLL(library)
        except OSError:
            print("no", library)
  '';
  declared.lspci = "no GPU here";
  lookups =
    script: absent:
    (import (standard + "/lib.nix")).runtimeLookups {
      inherit pkgs script absent;
      name = "lookups-${run}";
    };
in
{
  asks = lookups "traced ${asks}" { };
  opens = lookups "traced ${opens}" { };
  has = lookups "traced ${has}" { };
  declared = lookups "traced ${asks}" declared;
  stale = lookups "traced ${has}" declared;
  nothing = lookups "true" { };
  broken = lookups "traced ${pkgs.coreutils}/bin/false" { };
}
.${which}
