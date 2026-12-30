# Nix Packaging Standard

One flake module, three workflows and one updater that keep a set of Nix packaging repos built, updated and alike without upkeep in each repo. A repo is done when `scripts/fleet-audit.sh` reports it green.

## What a repo gets

| Part | Does | Page |
|---|---|---|
| `flakeModules.base` | The hooks, the formatter, the dev shell, and a check for every package and every rule. | [Checks and hooks](docs/checks.md) |
| `lib` | Helpers for checks, dev shells, temporary fixes and Steam compatibility tools. | [`lib`](docs/lib.md) |
| `std.vm` | A test declared once, booted for either system and on real desktops. | [Testing a program that runs](docs/packaging/testing.md) |
| CI | Builds every check on every system the flake declares. | [CI, Update and Maintenance](docs/ci.md) |
| Update | Finds a new upstream version, applies it, verifies it and pushes it. | [The updater](docs/updater.md), [`update.json`](docs/update-json.md) |
| Maintenance | Refreshes `flake.lock`, removes fixes upstream no longer needs, and rehearses the update. | [CI, Update and Maintenance](docs/ci.md) |
| Synced files | The workflow callers, issue forms, rule files and editor settings every repo carries. | [Adopting](docs/adopt.md#what-a-repo-carries) |

It works for a repo that packages someone else's releases, one that follows a branch, one that mirrors upstream by hand, and one that holds your own software. See [which kind of repo](docs/adopt.md#which-kind-of-repo).

## Install

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-parts.url = "github:hercules-ci/flake-parts";
    git-hooks = {
      url = "github:cachix/git-hooks.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    std = {
      url = "github:Daaboulex/nix-packaging-standard/release";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.git-hooks.follows = "git-hooks";
    };
  };

  outputs =
    inputs@{ flake-parts, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      imports = [ inputs.std.flakeModules.base ];
      perSystem =
        { pkgs, ... }:
        {
          packages.default = pkgs.callPackage ./package.nix { };
        };
    };
}
```

Follow the `release` branch, never `main` and never a tag. `std-follows-release` refuses anything else.
The remaining steps are in [adopting the standard](docs/adopt.md).

## Pages

| To | Read |
|---|---|
| Put a repo under the standard | [Adopting](docs/adopt.md) |
| Know the rules every repo keeps | [Conventions](docs/conventions.md) |
| See what is checked, and when | [Checks and hooks](docs/checks.md) |
| Declare how a repo updates | [`update.json`](docs/update-json.md) |
| Read an update or a failure | [The updater](docs/updater.md), [CI, Update and Maintenance](docs/ci.md) |
| Keep tool state out of the home directory | [Dev state](docs/dev-state.md) |
| Release the standard, roll it out, audit every repo | [Releasing](docs/fleet/release.md), [Rolling](docs/fleet/roll.md), [Auditing](docs/fleet/audit.md) |
| Put a repo to rest, and wake it | [Resting a repo](docs/fleet/rest.md) |
| Rewrite what is already published | [Editing published history](docs/fleet/history.md) |
| Know why it is built this way | [Design](docs/DESIGN.md) |

Packaging rules, one page each:

| Page | Covers |
|---|---|
| [When a package is done](docs/packaging/done.md) | Seven questions, and what answers each. |
| [Testing a program that runs](docs/packaging/testing.md) | Which test to use: the sandbox, a virtual machine of either system, or real desktops. |
| [Confining a program](docs/packaging/sandbox.md) | A sandbox around a packaged program, or around a Windows program under Wine, opt-in. |
| [Overlays](docs/packaging/overlays.md) | An overlay composes against the consumer's package set. |
| [Git-tracking packages](docs/packaging/git-tracking.md) | A `*-git` package inherits from nixpkgs. |
| [Patching](docs/packaging/patching.md) | Edits to upstream source fail loudly when upstream moves. |
| [Temporary fixes](docs/packaging/temporary-fixes.md) | A divergence from nixpkgs that removes itself. |
| [Shell](docs/packaging/shell.md) | Pipelines under `pipefail`, and errors that stay visible. |
| [App state](docs/packaging/app-state.md) | A packaged app keeps its state out of the home root. |
| [Python](docs/packaging/python.md) | Requirements coverage and package shape. |
| [Prebuilt binaries](docs/packaging/prebuilt-binaries.md) | A binary that reads itself at run time. |
| [Steam compatibility tools](docs/packaging/steam-compat-tools.md) | `lib.steamCompatTool`. |
| [A repo's own keys](docs/packaging/secrets.md) | Run-time keys declared with SecretSpec and kept age-encrypted, opt-in. |

## Limits

- Linux only: `x86_64-linux` and `aarch64-linux`.
- GitHub only: the workflows, the issues and the metadata sync are GitHub's.
- A green run means the outputs build and the repo's own tests pass. No runner has a GPU or a device, so what needs one is tested by hand.

## Contributing

[CONTRIBUTING.md](CONTRIBUTING.md) holds the rules, and [SECURITY.md](SECURITY.md) says how to report a vulnerability.

## License

MIT. See `LICENSE`.
