# Python packages

## An env plus upstream source: cover the requirements

An app packaged as a `python.withPackages` env plus upstream source builds no wheel, so nixpkgs' runtime dependency check never runs.
A new upstream requirement would ship unnoticed and fail at the user's first import.

| Piece | What it does |
|---|---|
| `lib.requirementsCoveredCheck { pkgs, env, src, file?, ignore? }` | A check that compares the source's requirements file with the distributions in the built env, and fails by name. |
| `pythonRequirements { file, envFile?, ignore? }` in `.github/update.json` | The updater fetches the new tag's requirements file and adds each requirement nixpkgs resolves above the `# std:requirements-auto-add` marker in `envFile`. |

- A requirement whose PyPI name is no `python3Packages` attribute is left to the coverage check, which fails the update's build and names it.
- `envFile` without the marker fails the update as a config error.

## A first-party app: one top-level package

`site-packages` is one namespace: every application in a merged environment lands in the same directory.
A flat top-level module such as `cli.py` or `utils.py` collides with any other application that ships the same name.

- Ship everything under one package named after the project: `src/<name>/...`.
- Entry points read `<name>.module:fn`.
- No setuptools `py-modules`.
- Wire `lib.pythonSitePackagesCheck { pkgs, drv, package }`, which proves the built output holds that one package and its dist-info.

`fleet-audit` fails a first-party repo with a `pyproject.toml` at its root that does not wire the check.

## A subpackage: declare the version the artifact has

A component inside a monorepo release versions itself.
Passing the release version down to it makes the derivation contradict the wheel it builds, and nixpkgs' `pythonMetadataCheckPhase` fails on the difference.

- Declare the component's own version. It then agrees with the wheel's metadata, and an upstream bump of the component fails loudly.
- Use `pyprojectVersionPatchHook` only when the release version must be stamped in.
- That hook rewrites `pyproject.toml` in the source root, so it does not reach a project under `buildAndTestSubdir`.
