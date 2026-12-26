# Packages that track a branch

For a package that follows an upstream branch instead of its releases, named `*-git`.

| Rule | Reason |
|---|---|
| Override `src`, `rev` and the hashes on the nixpkgs derivation. Do not fork a shared library or strip the build flags nixpkgs sets. | The closure stays in step with nixpkgs, and the drift is contained to `src`. |
| Check that the build produced a reasonable set of outputs, never the exact set. | An exact list breaks on every file upstream adds or removes. |
| When an override changes none of a package's code, skip its test suite whole with `doCheck = false`, never test by test. | Any override rebuilds from source and runs the whole upstream suite again, and nixpkgs' own build already proves the package. |
| Fetch crates from `static.crates.io`. | The `crates.io/api/v1` download endpoint rate-limits CI and answers 403. |
| When configure fails, compare the date of the pin with the version nixpkgs ships first. | The recipe is written for that version, so an older pin breaks on what upstream added since. |
| Package every dependency, and test real features end to end. | Nobody tested the commit before it arrives here. |

In `.github/update.json` such a repo uses a commit-tracked upstream type with `versionScheme` `unstable-date` or `rev-only`.
See [update.json](../update-json.md).
