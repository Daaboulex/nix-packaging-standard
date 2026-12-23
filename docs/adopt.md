# Adopting the standard

Every repo on the standard has one shape: a flake that packages one piece of software, with an overlay and a NixOS or Home Manager module where useful.
The standard treats every repo alike except along one declared field: `upstream.type` in `.github/update.json`, the way a new version is found.

## Which kind of repo

| The repo | `upstream.type` | What Update does |
|---|---|---|
| Packages upstream's releases | `github-release`, `github-tag`, `gitlab-tag` | Finds a new release, rewrites version and hashes, builds, pushes. |
| Packages an upstream branch | `github-commit`, `gitlab-commit`, `gitea-commit`, `git-ls-remote` | The same, by commit. See [packages that track a branch](packaging/git-tracking.md). |
| Mirrors upstream by hand | A commit type with `trackOnly` | Detects that upstream moved and files a reminder. Builds nothing. |
| Has an update path no type fits | `custom` | Runs the repo's own `scripts/update.sh`, which honours the [updater's contract](updater.md). |
| Follows no upstream | `none` | Nothing. The repo carries no Update workflow. |
| Is your own software | `none` with `owner` and `repo` naming yourself | Nothing. The repo is the upstream. |

Your own software, first-party, carries two more duties, which `fleet-audit` holds:

- a version literal the repo owns, and a `CHANGELOG.md`;
- for a Python app, the [one top-level package](packaging/python.md) check.

A fork keeps upstream's license. See [conventions](conventions.md#license).

## Steps

1. Write the flake:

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

2. Write `.github/update.json`: the package, its upstream, its description and topics. See [update.json](update-json.md).

3. Write the synced files into the repo, from a clone of the standard:

   ```bash
   PKG_REPOS_DIR=/path/to/repos ./sync.sh <repo>
   ```

4. Apply the description, topics and labels to GitHub:

   ```bash
   PKG_REPOS_DIR=/path/to/repos ./sync-meta.sh <repo>
   ```

5. Put the repo's own rules under `## This project` in `AGENTS.md` and `CONTRIBUTING.md`.

6. Run `direnv allow` once in the clone, then `nix flake check`.

Follow the `release` branch, never `main` and never a tag.
`std-follows-release` refuses any other url. The reason is in [the design notes](DESIGN.md).

## What a repo carries

`sync.sh` writes these, `std-conformance` holds them byte-identical, and `synced-files.json` is the one list:

| File in the repo | Purpose |
|---|---|
| `.github/workflows/ci.yml` | Calls the standard's CI. |
| `.github/workflows/update.yml` | Calls the standard's Update. Absent in a repo of type `none`. |
| `.github/workflows/maintenance.yml` | Calls the standard's Maintenance. |
| `.github/ISSUE_TEMPLATE/bug.yml`, `.github/ISSUE_TEMPLATE/request.yml`, `.github/ISSUE_TEMPLATE/task.yml`, `.github/ISSUE_TEMPLATE/config.yml` | The issue forms, with blank issues off. |
| `.envrc` | `use flake`, so the dev shell's pins reach every entry point. |
| `.editorconfig` | Editor defaults. |
| The top of `AGENTS.md` and `CONTRIBUTING.md` | The rules every repo shares. `sync.sh` rewrites only what stands above `## This project`. |

- Everything else runs from the standard and is never copied: the reusable workflows, the scripts they call, the hooks and the checks.
- A script copy the workflows no longer read is deleted by `sync.sh` and refused by `std-no-retired-copies`.
- A `custom` repo keeps its own `scripts/update.sh`.

## Repository variables

Set on GitHub, per repo. Any other value fails the run.

| Variable | Values | Unset means | Effect |
|---|---|---|---|
| `UPDATE_CADENCE` | `daily`, `weekly` | `daily` | How often Update looks for a new version. |
| `MAINTENANCE_CADENCE` | `daily`, `biweekly`, `weekly` | `weekly` | How often the lock is refreshed. |
| `RECLAIM_DISK` | `on`, `off` | `off` | Frees disk on the runner before a large source build. It costs minutes, so it is opt-in. |

A day a cadence skips starts no runner.

## Systems

- The standard's set is `x86_64-linux` and `aarch64-linux`, in `systems.nix`.

- A repo supports the systems its flake lists in `systems`. CI builds exactly those, each on a native runner.

- A system the flake does not list starts no runner, so CI is green by not trying. Every dropped system is therefore declared with a reason:

  ```json
  { "platforms": { "aarch64-linux": "amd64-only upstream .deb" } }
  ```

| Case | `fleet-audit` says |
|---|---|
| A system of the set is not built and has no reason | Red |
| A reason for a system the repo does build | Red, the reason is stale |
| A system is listed but builds no real output there, and has no reason | Red |

- "Untested" is not a reason: list the system and let its runner settle it.
- Real reasons: 32-bit only, a prebuilt amd64 binary, x86 assembly in upstream's source, a kernel or firmware pinned to x86.
- Support is per package: `base` adds a package to `checks.<system>` only where its `meta.platforms` allows, so one flake may mix portable and x86-only packages. A package with an x86-only dependency says so in its `meta.platforms`.

## Extending the standard in a repo

A repo adds what it needs in its own `perSystem`, never by patching the standard.

| Need | How |
|---|---|
| nixpkgs ships a module at the same option path | `disabledModules = [ "programs/foo.nix" ];` in the repo's module. |
| A dev shell with the repo's own toolchain | `lib.mkForce` the default shell with one built by `lib.mkDevShell`. |
| Vendored source trips the spell check | `_typos.toml` with `[files] extend-exclude`. |
| Vendored or special Markdown trips its linter | Extend `pre-commit.settings.hooks.rumdl.excludes` or its `settings.configuration`. |
| An unfree package in a module check | `config.nixpkgs.config.allowUnfree = true` in the check's config. |
| An unfree package in the flake | Import `pkgs` with `config.allowUnfree = true` in `perSystem`. |
| Words the commit-message check must refuse | `pre-commit.settings.hooks.check-commit-message.args`. See [conventions](conventions.md#private-names). |
| A tool the standard does not run | Add it to the repo's flake. It moves here when a second repo wants it. |
