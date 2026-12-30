# The updater

`update.sh` finds a new upstream version and applies it, from the settings in [`.github/update.json`](update-json.md).
The Update workflow runs it from the standard a repo's `flake.lock` pins: it writes files the pinned `lib` reads, so the two are one version.
A `custom` repo's own `scripts/update.sh` holds to the same contract.

## A second source

The updater follows the one upstream `update.json` names. A theme, a data set or a helper program fetched beside it stays at its commit for good, and nothing says so.
Make it a flake input, and the weekly lock refresh moves it and runs the checks on what it brings:

```nix
inputs.foo-theme = {
  url = "github:foo/foo-theme";
  flake = false;
};
```

- Its version is the day of its commit, from `inputs.foo-theme.lastModifiedDate`.
- A source that is followed by its releases, or is too large to fetch at every evaluation, keeps its pin in a JSON file. The flake's [`after-lock-update`](ci.md) app points that file at the newest release, in the same weekly run.
- A patch fetched from another distribution is such a source too, and it is tied to the version it patches. Look at that distribution's newest one whenever a dependency the patch is about gets a new major version: it may apply, build, and no longer be enough.
- Keep a fixed commit only for a file that must not change, and say why in the repo's docs.

## Exit codes

| Code | Means | The workflow |
|---|---|---|
| 0 | No update needed, or an update applied and verified. | Pushes the update, if any. |
| 1 | A real failure: config, version read or write, hash extraction, build, verification. | Files or rewrites the `update-failed` issue. |
| 2 | The fetch of upstream's newest version failed after its retries. | Files nothing and tries again on the next run. |

- The updater does not tell a host that is down from a source that moved: every failed fetch is exit 2, a 404 included.
- `nix-update` does the update for a repo that declares `hashes`, keeps the `literal` scheme and the default `tagFilter`, and sets none of `variantAssets`, `pythonRequirements`, `majorPattern` and `trackOnly`. The updater does every other repo itself, with a hash loop of its own.
- `nix-update` exits 0 and changes nothing when the default package has no `src`, such as a `buildEnv` of several. The hash loop reads the failed build instead, and a rehearsal fails when a declared hash was never fetched.
- Where `nix-update` does the update, its failure for any reason is exit 1 with `updater-error`.
- The workflow counts consecutive exit-2 runs and files a week of them as `update-failed` with `error_type: stalled`, so a permanent failure cannot hide behind the transient exit.

## Outputs

Written to `$GITHUB_OUTPUT`, or to standard output without one.

| Output | Holds |
|---|---|
| `updated` | `true` when the tree was rewritten. |
| `old_version`, `new_version` | The version before and after. |
| `package_name`, `upstream_url` | For the commit and the issue. |
| `error_type` | The failure class on exit 1: `config-error`, `version-read`, `version-write`, `no-matching-tag`, `upstream-moved`, `hash-extraction`, `eval-error`, `build-error`, `updater-error`, `upstream-rerelease-hash-mismatch`, or `remirror-needed` for a hand-mirrored repo. |
| `auto_added` | The Python requirements the run added. |
| `pinned`, `variants` | The version a major rollover pinned, and the number of variants written. |

- The Update step reads them from `$GITHUB_OUTPUT` alone, never from a file under a fixed name, which two runs on one machine would share.
- A custom updater writes there too.

## Modes

| Invocation | Does |
|---|---|
| `update.sh` | The update. |
| `update.sh --check-config` | Every check the updater makes before it fetches, then stops: no network, no file written. `std-update-json` runs it on the repo's tree, so a config the updater would refuse fails `nix flake check`. |
| `update.sh --rehearse` | The update to the version already pinned, as if it were new, then compares the tree with git's `HEAD`. It refuses a tree with uncommitted changes. |

## What a rehearsal tells

Maintenance rehearses the update on its cadence, so an updater that broke shows before the next release needs it.

| The rewrite | Means | Result |
|---|---|---|
| Equals `HEAD` | The updater still reproduces the pin. | Exit 0. |
| Differs, and a pinned hash is gone | Upstream re-released under the pinned version. | Exit 1, `upstream-rerelease-hash-mismatch`. |
| Differs, and every pinned hash is kept beside a new one | Upstream added a source to the pinned release, such as one more variant. | Exit 0. The rewrite stays in the tree and lands with the lock. |
| Differs, and every file's set of hashes is unchanged | The updater now writes the same sources differently. | Exit 0. The rewrite stays in the tree and lands with the lock. |
| A declared hash was never fetched | The hash field is not reached by `.#default`. | `hash-extraction`, naming the field and its file. |

- `none`, `custom` and `trackOnly` repos have no updater path to rehearse. For them Maintenance fetches their pinned sources instead.

## What gates an update

1. The updater's own checks of the config.
2. `nix flake check --keep-going --no-eval-cache`, so one red run names every failing check.
3. The build of the default package, with [the check that its program starts](packaging/testing.md#a-program-that-starts).
4. The build on every other system the flake declares, in the workflow.

A custom updater gates a bump on the full `nix flake check`, never on `--no-build`, which evaluates every check and runs none. `fleet-audit` fails one that does.
