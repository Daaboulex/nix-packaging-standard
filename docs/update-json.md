# `.github/update.json`

One file per repo declares what the updater, the fleet scripts and GitHub's metadata read.
`update.schema.json` holds every field with its full description, and `std-update-json` holds a repo's file to it in `nix flake check`.

```json
{
  "package": "ripgrep",
  "description": "ripgrep packaged for NixOS - fast recursive line-oriented grep replacement, built from source",
  "topics": ["nix", "nixos", "flake", "ripgrep"],
  "upstream": { "type": "github-release", "owner": "BurntSushi", "repo": "ripgrep" },
  "packageFile": "package.nix",
  "hashes": ["hash", "cargoHash"],
  "verify": { "binary": "rg", "args": "--version" }
}
```

## Fields

`package` and `upstream` are required. An unknown field is refused, and so is one nothing reads for this kind of repo.

| Field | Default | Meaning |
|---|---|---|
| `package` | | The package or repo name. |
| `description`, `topics` | | The GitHub metadata. See [conventions](conventions.md#metadata). |
| `platforms` | | The reason for each system of the standard's set the flake does not build. See [adopting](adopt.md#systems). |
| `dormant` | | The reason the repo is at rest. See [resting a repo](fleet/rest.md). |
| `generated` | | What the repo's tools must create outside `.devshell/`, as `.gitignore` patterns. See [dev state](dev-state.md#what-a-tool-must-create-elsewhere). |
| `upstream` | | Where new versions come from. See below. |
| `alsoInNixpkgs` | | What the repo adds to each package nixpkgs has under the same name, one line per name. |
| `packageFile` | `package.nix` | The file `nix build .#default` centers on. `null` for a repo that builds nothing. |
| `versionFile` | `packageFile` | The file that holds the version literal. For a commit-tracked package prefer `version.json`. |
| `versionAttr` | `version` | The attribute to match, as `version = "x"` or as a default argument `<attr> ? "x"`. |
| `revFile` | `versionFile` | The file that holds the source's `rev` literal. Set it when several `rev` literals exist. |
| `versionScheme` | `literal` | How the version is written. See below. |
| `versionBase` | | The fallback base for `unstable-date`. |
| `majorPattern` | | Turns a new upstream major into a pin. See below. |
| `hashes` | | The hash fields to rewrite, in dependency order. See below. |
| `subpackages` | | Attributes of the default package whose own hashes are refreshed too. |
| `variantAssets` | | The mode for a release with one asset per variant. Excludes `hashes`. |
| `pythonRequirements` | | See [Python packages](packaging/python.md). |
| `trackOnly`, `trackFile`, `trackKey` | `false`, `upstream-version.json`, `commit` | The hand-mirrored mode. See below. |
| `verify` | `check` is `eval` | What proves an update. See below. |

## `upstream`

| `type` | Also required | Optional |
|---|---|---|
| `github-release`, `github-tag` | `owner`, `repo` | `tagFilter` |
| `github-commit` | `owner`, `repo` | `branch`, `tagFilter` |
| `gitlab-tag` | `project` | `host` |
| `gitlab-commit` | `project` | `host`, `branch` |
| `gitea-commit` | `host`, `owner`, `repo` | `branch` |
| `git-ls-remote` | `url` | `branch`, `tagFilter` |
| `custom` | | |
| `none` | | `owner`, `repo` when the repo is your own software |

- `branch` defaults to `main`.
- `tagFilter` is an extended regular expression that pins to one tag namespace when upstream publishes several. The newest matching tag wins.
- The tag search pages through the list until it matches, so a namespace stays reachable behind a high-volume one.
- A filter that matches nothing fails with `no-matching-tag`.
- A GitHub upstream that answers under another owner or name fails with `upstream-moved`, so a renamed or transferred repository is not followed through its redirect.
- Which type fits which repo: [adopting](adopt.md#which-kind-of-repo).

## `versionScheme`

For commit-tracked types. Both schemes other than `literal` compare by `rev`.

| Value | Writes |
|---|---|
| `literal` | Upstream's string verbatim. For a commit type, a bare 7-character hash. |
| `unstable-date` | `<base>-unstable-<YYYY-MM-DD>`, the nixpkgs convention for a snapshot. `<base>` is upstream's newest tag matching `tagFilter`, fetched again on every bump, and the day is the one upstream committed the snapshot on. |
| `rev-only` | The `rev`, its hash and date, and leaves the version string alone. For a package whose version is upstream's self-reported value. |

- `versionBase` is read only when upstream publishes no matching tag, or the type has no tag lookup (`gitlab-commit`, `gitea-commit`).
- A `git-ls-remote` upstream carries no tag dates, so its base is the highest numeric tag.
- With no tag and no `versionBase`, the base is the current version without its `-unstable-` suffix.
- A tag fetch that errors fails the run. It never falls back to a base that may be stale.

## `hashes`

```json
{ "hashes": ["hash", { "field": "vendorHash", "file": "agfs.nix" }] }
```

- List the SRI hash fields in the order they are evaluated, source first.
- An entry is a bare field name, found in the first `.nix` file that declares it, or `{ field, file }` when the name appears in several files.
- The updater rewrites a field by name, and only the first literal of that name in its file. A pinned release further down may repeat the name untouched.
- Two hashes of one release need distinct attribute names. Bind an extra one to a named literal: `cargoHash = "sha256-...";` then `hash = cargoHash;`.
- Exactly one entry may be a source hash. A failing source reports no field name, so the updater routes its mismatch to the single declared field that is not a vendor hash. Two fail as `config-error`: use `variantAssets`.

`subpackages` names attributes of the default package, exposed through `passthru`, whose own fixed-output hashes are refreshed too. Without it a hash in a separate derivation stays stale and the next bump fails on it.

## `variantAssets`

For a prebuilt release that ships one asset per variant. It needs `github-release`.

| Field | Default | Meaning |
|---|---|---|
| `assetPrefix` | required | The text before the tag in the asset name. |
| `assetSuffix` | `.tar.xz` | The text after the variant. |
| `defaultVariant` | | The variant whose asset carries no variant token. |
| `sourceFile` | `sources.nix` | The file holding the `variants` attribute set. |

- The updater lists the newest matching release's assets and reads each variant from `<assetPrefix><tag>-<variant><assetSuffix>`.
- It writes each variant as `{ url, hash }` between `# std:variants-begin` and `# std:variants-end`, with the URL it fetched.
- A newly published variant is picked up with no config change.
- A variant's name becomes a Nix attribute name, so it holds letters, digits, `_` and `-`. An asset that matches and gives any other name fails the run as `config-error`; no matching asset is passed over.
- Pins outside the markers are never rewritten.

## `majorPattern`

An extended regular expression that matches the whole version with one group, the major line. It may not contain `|`.

- When the newest tag's group differs from the current version's, the updater copies the rolling block of `versionFile` into the pins block, under the outgoing version, then writes the new version.
- The rolling block sits between `# std:rolling-begin` and `# std:rolling-end`; pins go right after `# std:pins-begin`. All three markers are required.
- A release inside the same major pins nothing, and a version already pinned is left alone.

## `trackOnly`

For a repo that mirrors upstream by hand. It needs a commit-tracked type.

- The updater compares upstream with the commit recorded under `trackKey` in `trackFile`.
- When upstream moved it files a `remirror-needed` issue. It builds nothing.

A `files` object in the track file is the file ledger. It needs `github-commit`.

| `decision` of a changed file | The run |
|---|---|
| Every changed file was only modified and is `not-ported` | Moves the marker and commits it. |
| `ported` | Stops for a person. |
| `left-to-nixos` | Stops for a person: the claim that NixOS does the same may no longer hold. |
| A file was added, removed or renamed | Stops for a person: the ledger itself must change. |

- The issue names each file with its decision and shows the start of its difference.
- A run that finds upstream unchanged checks that the ledger lists exactly the files upstream has, and fails as `config-error` naming each difference.

## `verify`

The updater reads it, so a repo of type `none` or `custom` and a `trackOnly` one have none.

| Field | Meaning |
|---|---|
| `check` | `eval`: evaluation and a clean build are the whole verification. `elf`, `wrapper`, `desktop`: the named artifact must also exist under `result/`. |
| `binary`, `args` | Run a built binary under `result/bin`. It takes the place of `check`. |

- A build that lacks the artifact fails the update as `verification-error`.
- A verified binary that misses a shared library fails as `missing-deps`.
- The binary runs on a CI runner, which has no GPU and no display. A verification is proven by dispatching the Update workflow once before it is called done.
