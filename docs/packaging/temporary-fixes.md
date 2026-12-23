# Temporary fixes

Every temporary divergence from nixpkgs is one file under `overlays/`. There is no other place for one, and none is permanent.

| Kind | Example |
|---|---|
| A regression bridge | A package breaks on the new default Python, a dependency stops building, an upstream test suite goes incompatible. |
| An added dependency | The packaged upstream needs one nixpkgs' own package does not carry yet. |
| A version pin | |
| A patch to the packaged source | Upstream merged the change after the release the repo packages. |

Automation removes a fix once it does no work, and until then `fleet-audit` names it with its reason and its age.

## The shape of a fix

```nix
{
  meta = {
    reason = "torchao is disabled on python 3.14, nixpkgs' default python3";
    upstream = "https://github.com/NixOS/nixpkgs/...";
  };
  dropWhen = pkgs: (builtins.tryEval pkgs.python3Packages.torchao.drvPath).success;
  overlay = final: prev: { };
}
```

| Field | Rule |
|---|---|
| `meta.reason` | Required. One line saying what is broken. |
| `meta.upstream` | Optional. Where the real fix is tracked. |
| `meta.owns` | Optional. The files only this fix uses, repo-relative. |
| `meta.added` | Refused. The age is the date git first records the file. |
| `overlay` | Required. |
| `dropWhen` or `dropWhenBuilds` | Exactly one. |

## The heal predicate

It is probed against pkgs without this fix. True, or a clean build, means nixpkgs works again and the fix goes.

| Predicate | Use when the condition shows at | Fires when |
|---|---|---|
| `dropWhen = pkgs: <bool>` | Evaluation: an attribute exists again, a dependency is back in `propagatedBuildInputs`, an option is gone. | The boolean is true. |
| `dropWhenBuilds = pkgs: <drv>` | Build: a failing test suite, a `pkg-config` version reject, a patch that no longer applies. | That derivation builds without the fix. |

- The predicate tests the real condition. A version comparison (`pkgs.foo.version != "1.2.3"`) is forbidden: it fires on an unrelated bump, the fix is dropped while the breakage is live, and the repo breaks again.

- `dropWhenBuilds` never names a fixed-output derivation. Nix reports such a build as done whenever its output is already in the store, so the fix would read as healed on any machine that once fetched the file.

- A fix that rewrites a source URL tests the URL at evaluation instead:

  ```nix
  dropWhen = pkgs: !builtins.any (pkgs.lib.hasPrefix "https://broken.host/") pkgs.foo.src.urls;
  ```

An added dependency shows at evaluation, so it uses `dropWhen`:

```nix
{
  meta = {
    reason = "unsloth git-main added a structlog runtime dep; nixpkgs' unsloth predates it";
  };
  dropWhen =
    pkgs:
    builtins.any (d: (d.pname or "") == "structlog") (
      pkgs.python3Packages.unsloth.propagatedBuildInputs or [ ]
    );
  overlay = final: prev: { };
}
```

## A fix is one unit with its files

A pin the fix reads or a patch it applies is named in `meta.owns`, and the heal removes the fix and every file it owns in one commit.

```nix
{
  meta = {
    reason = "mesa main builds venus-protocol as a meson subproject nixpkgs' mesa does not provide";
    owns = [ "venus-protocol.json" ];
  };
  dropWhenBuilds = pkgs: pkgs.mesa-git;
  overlay = final: prev: { };
}
```

- Only the fix and the files it owns may name one of them by its repo-relative path.
- A doc that links the fix, a script that rewrites its pin or another fix that applies its patch would point at nothing after the heal. Such a file is refused.
- Either add that file to `meta.owns`, because it goes with the fix, or drop the reference.
- A reference by a bare file name from the same directory is not seen.

`scripts/check-fix-unit.sh` makes this one check in three places: `std-temporary-fixes` in `nix flake check`, the heal before it removes anything, and `fleet-audit`.

## A temporary patch to the packaged source

Its `overlay` adds the patch to the repo's own package, `meta.owns` names the patch, and its `dropWhenBuilds` is `lib.sourceContainsPatch`.
That derivation builds only when the patch applies in reverse to the unpacked source, which means the source already carries the change. It never builds the package.
A patch that applies neither way keeps the fix, and the package build fails on it.

A fix file is imported on its own, so it reaches `lib` through its flake:

```nix
{
  meta = {
    reason = "foo 2.3 crashes on an empty config; upstream merged the fix after the release";
    owns = [ "empty-config.patch" ];
  };
  dropWhenBuilds =
    pkgs:
    (builtins.getFlake (toString ../.)).inputs.std.lib.sourceContainsPatch {
      inherit pkgs;
      inherit (pkgs.foo) src;
      patch = ../empty-config.patch;
    };
  overlay = _final: prev: {
    foo = prev.foo.overrideAttrs (o: {
      patches = (o.patches or [ ]) ++ [ ../empty-config.patch ];
    });
  };
}
```

## How the repo composes them

| Output | Holds |
|---|---|
| `overlays.default` | The repo's permanent glue plus every fix. |
| `overlays.probe` | The glue alone. |

## When the probe runs

| Run | Probes against | Result |
|---|---|---|
| Maintenance, after `nix flake update` and before the verification build | The inputs the repo is moving to | The removals and the lock are verified together and land in one commit, or neither lands. |
| Update, after the hashes are rewritten and before the check suite | The committed lock | A source patch upstream has merged is removed in the update's own commit. |

- `heal-overlays.sh` probes each fix against the glue plus every other fix, composed in the order `overlays.default` composes them. With every fix removed, one fix that is still needed would break the probe of all the others.
- A red Maintenance run pushes nothing: the fixes stay, and the issue names what was kept and which removals were not pushed.

## What is refused

`heal-overlays.sh` and `fleet-audit` both stop on a fix with:

- no predicate, or both;
- a malformed `meta`;
- a `meta.owns` entry that is not a tracked file;
- a file outside the fix naming one of its files;
- a `dropWhenBuilds` that does not evaluate;
- a `dropWhenBuilds` on a fixed-output derivation;
- no exported `overlays.probe`.

A malformed fix is never read as still needed, which would pin it forever, nor as healed, which would drop it blind.
