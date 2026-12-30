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
  probes = pkgs.writeScript "probes" ''
    #!${pkgs.python3}/bin/python3
    import ctypes
    for version in ["9", "8", "1"]:
        try:
            ctypes.CDLL("${pkgs.zlib}/lib/libz.so." + version)
            break
        except OSError:
            print("not in version", version)
  '';
  loads = pkgs.writeScript "loads" ''
    #!${pkgs.python3}/bin/python3
    import ctypes
    ctypes.CDLL("libz.so.1")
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
  probes = lookups "traced ${probes}" { };
  has = lookups "traced ${has}" { };
  declared = lookups "traced ${asks}" declared;
  stale = lookups "traced ${has}" declared;
  staleLibrary = lookups "LD_LIBRARY_PATH=${pkgs.coreutils}/bin:${pkgs.zlib}/lib traced ${loads}" {
    "libz.so.1" = "not here";
  };
  python = lookups ''
    for place in one two; do
      mkdir -p "$place/bin"
      ln -s ${pkgs.python3}/bin/python3 "$place/bin/python3"
      traced "$PWD/$place/bin/python3" -c pass
    done
  '' { };
  nothing = lookups "true" { };
  broken = lookups "traced ${pkgs.coreutils}/bin/false" { };
}
.${which}
