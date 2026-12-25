# Steam compatibility tools

Prebuilt Proton builds package through `lib.steamCompatTool`.
nixpkgs' [`mkProtonBinDerivation`](https://nixos.org/manual/nixpkgs/unstable/#sec-pkgs-mkProtonBinDerivation) builds each tool, so it needs nixpkgs 26.11 or newer. The helper adds stable names, channels and pins.

- The tool is the output `steamcompattool`, consumed through `programs.steam.extraCompatPackages`.
- Proton applies the new `wine.inf` to a prefix an older build made.
- `overrideAttrs` sets `steamDisplayName` and `userSettings`, as nixpkgs documents them.

## The two names in `compatibilitytool.vdf`

The helper writes the file itself, because it carries two names with two jobs.

| Name | Job | Format | Examples |
|---|---|---|---|
| Key | What Steam saves in `config.vdf` as a game's choice | `<attribute><suffix>-<channel>`, lowercase, no version, no architecture | `proton-ge-latest`, `proton-ge-v10`, `proton-cachyos-v3-v11` |
| Display name | What the dropdown shows | `<Brand> <major> (<qualifiers>)`, upstream's facts only | `GE-Proton 11 (12, latest)`, `GE-Proton 10 (34)`, `UMU-Proton 9.0 (4e)` |

- The key never moves, so a game's choice survives every update.
- The native build and the x86_64 payload of one channel share a key, so one Steam root serving an aarch64 and an x86 client keeps one mapping.
- The brand is upstream's spelling and the major is written as upstream writes it.
- The brackets hold the variant word first, then the build (`buildOf tag`), then `latest` on the rolling channel.
- No architecture word appears in either name.

## What the repo hands the helper

A function from the nixpkgs the tools are built against to these facts:

| Argument | Meaning |
|---|---|
| `attribute`, `brand`, `homepage`, `description`, `license` | The tool's names and metadata. |
| `sources` | The rolling release's facts at the top, one entry per pinned release under `pins`. The updater's rollover writes them between the `# std:rolling-begin`, `# std:rolling-end` and `# std:pins-begin` markers. |
| `majorPattern` | Read from `.github/update.json`, so the helper and the updater share one expression. |
| `buildOf` | A tag to the build word shown in the display name. |
| `variantsOf` | A release to its variants, each `{ url, hash }` or a bare hash. |
| `assetUrl` | The URL of a bare-hash variant. Needed only when one exists. |
| `tokens` | Upstream's asset token to `{ system, suffix, qualifier }`: the system it runs on, the attribute suffix and the qualifier word. |
| `fetch` | Optional. Defaults to `fetchzip`. |

## What the helper returns

| Result | Use |
|---|---|
| `overlay` | The repo exports it as `flake.overlays.default`. No repo writes that overlay itself. |
| `forPkgs pkgs` | `perSystem` calls it with its `pkgs`; it returns `tools` and `checks`. |

`tools`, the attributes a flake exposes:

| Attribute | Is |
|---|---|
| `<attribute>` | The host's own build. |
| `<attribute><suffix>` | An instruction-set variant of it. |
| `<attribute>-x86_64<suffix>` | The x86_64 payload on every host, for an x86 client under emulation. On x86_64 it is the same derivation. |

- Channels are passthru (`.latest`, `.v<major>`), never top-level packages.
- The rolling release carries two channels: `latest`, and its own major shown as a pin. A consumer that names `v11` follows the newest 11 until upstream closes the line and the rollover freezes it.
- A pin inside the rolling major is refused: the rollover owns that line.
- Two pins of one major are refused.

`checks`:

| Check | Proves |
|---|---|
| `compat-tool-shape` | Every channel of every exposed token builds; the `proton` entry point and both vdf files exist; key and display name have their formats; no architecture or build-type word in either; no `latest` on a pin; no key twice for one client. |
| `overlay-applies` | Through the overlay, every tool attribute and every channel under it is the very derivation the flake exposes. |
