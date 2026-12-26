# Overlays

An overlay exists so a consumer gets the package built against their nixpkgs, with their overlays and their fixes applied.

## Write it from `final`

```nix
flake.overlays.default = final: _prev: {
  thing = final.callPackage ./package.nix { };
};
```

## Never hand back this flake's own build

```nix
flake.overlays.default = _final: prev: {
  thing = self.packages.${prev.stdenv.hostPlatform.system}.thing;
};
```

- It returns a package built against the nixpkgs in this repo's `flake.lock`.
- The consumer's nixpkgs, their overlays and their fixes are ignored.
- Their system carries a second nixpkgs closure for one package.
- It still evaluates, so nothing reports it.

## Build through it

A check that takes its package from `perSystem` never evaluates the overlay, and the overlay is all a consumer uses.
Take the flake's own packages from the overlay, and every check runs through it:

```nix
perSystem =
  { system, ... }:
  let
    pkgs = import inputs.nixpkgs {
      inherit system;
      overlays = [ self.overlays.default ];
    };
  in
  {
    packages.default = pkgs.thing;
  };
```

## The exception

A package the consumer cannot build, such as a prebuilt artifact fetched with this repo's own hashes, may be handed back.
The overlay says so in a comment naming the reason.

## Computed attribute names

An overlay that decides its attribute names from the pkgs it is given reads them from `prev`, never from `final`.
Through `final` it recurses forever. `lib.steamCompatTool` writes such an overlay itself for that reason.

## Temporary fixes

A repo's `overlays.default` is its permanent glue plus every temporary fix under `overlays/`.
See [temporary fixes](temporary-fixes.md).
