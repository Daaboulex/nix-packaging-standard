# Checks, hooks and detections

A repo gets all of this by importing `inputs.std.flakeModules.base`.
`nix flake check` runs the checks. The hooks run at the commit and at the push, and once more in CI as the `pre-commit` check.

## What `base` provides

| Output | What it is |
|---|---|
| `checks.package-<name>` | Every package the flake declares, on each system its `meta.platforms` supports, so `nix flake check` builds it. |
| `checks.pre-commit` | Every hook below over the whole tree. |
| `checks.std-*` | The checks in the next table. |
| `formatter` | What `nix fmt` runs. |
| `devShells.default` | The shell with the hooks the repo configures. See [dev state](dev-state.md). |
| `checks.vm-<name>` | Every test declared under `std.vm`, on the systems where CI can boot it. See [testing a program that runs](packaging/testing.md). |
| `legacyPackages.vm`, `legacyPackages.vmFor` | The same tests by name, the second with a guest of any system. |
| `std-check-commit-messages`, an app | The commit-message hook over a commit range. |
| `std-write-option-reference`, an app | Writes `docs/OPTIONS.md`, where the flake names a module. |

The formatter and the dev shell exist on every system in `systems.nix`, whatever systems the repo's packages build for.

### What a local run covers

- Every check of the standard exists on each system the flake lists. A green `nix flake check` on one of them is CI's verdict on everything that is read from the tree.
- It leaves out the packages and the repo's own checks of the other systems. CI builds those.
- On a system the flake does not list it checks nothing and passes, with a warning that names the systems it left out. There, `nix flake check --no-build --all-systems` evaluates every check and builds none.

## Checks

| Check | Refuses |
|---|---|
| `std-conformance` | A synced file that differs from the standard's copy. |
| `std-no-retired-copies` | A copy of a script the workflows no longer read. |
| `std-rule-files` | An `AGENTS.md` or `CONTRIBUTING.md` that is missing or does not begin with the standard's head, and a `CLAUDE.md` tracked at the top of the repo. |
| `std-follows-release` | An `inputs.std.url` that is not the `release` branch, `lib.releaseUrl`. |
| `std-update-json` | A `.github/update.json` that breaks the schema or any check `update.sh --check-config` makes. |
| `std-nixpkgs-overlap` | A line in `alsoInNixpkgs` for a package this repo does not have. It warns about a package nixpkgs also has under the same name when no line says what this repo adds. |
| `std-module-options` | An option that stays unset, `null`, `false` or empty in every `nixosModuleCheck` and `homeModuleCheck`, so nothing evaluates what it does. |
| `std-nix-blocks-parse` | A `nix` code block in a tracked Markdown file that parses neither as an expression nor as the body of an attribute set. |
| `std-tool-caches` | A config file of ruff, pytest, coverage or mypy that does not place the tool's cache under `.devshell/`. |
| `std-devstate` | A `.gitignore` that misses a baseline entry. |
| `std-devshell-order` | A dev shell that runs the hook tool before `devStateHook`. |
| `std-homestate` | A `home.file` in the home root. |
| `std-meta-maintainers` | A maintainer entry that is not the nixpkgs shape. |
| `std-no-fail-open` | A shell shape that reports success while doing nothing, and an in-place edit nothing checks. |
| `std-no-deprecated-system` | A read of `pkgs.system`. |
| `std-no-host-profile` | A path under the host's profile. |
| `std-temporary-fixes` | A file outside a temporary fix that names one of the fix's files. |
| `std-option-reference` | A `docs/OPTIONS.md` that is missing or differs from the modules, and a README that does not link to it. Only where the flake names a module under `std.option-reference`. |
| `std-secretspec` | A `secretspec.toml` the tool does not load or warns about, and a secret name the repo reads that it does not declare. Only where the flake sets `std.secretspec.enable`, see [a repo's own keys](packaging/secrets.md). |

Each check says what it refuses and how to fix it in its own output.

## Hooks

Rendered from `flake-modules/hooks.nix`:

<!-- BEGIN generated:hooks -->
| When | Hooks |
|---|---|
| at the commit | `actionlint`, `check-added-large-files`, `check-assistant-files`, `check-merge-conflicts`, `check-no-errands`, `check-readme-sections`, `check-shell-pipelines`, `deadnix`, `end-of-file-fixer`, `lychee`, `mixed-line-endings`, `nixfmt`, `ripsecrets`, `ruff`, `ruff-format`, `rumdl`, `shfmt`, `statix`, `std-hooks-current`, `taplo`, `trim-trailing-whitespace`, `typos` |
| on the commit message | `check-commit-message` |
| at the push | `check-pushed-commits`, `std-home-proof`, `std-hooks-current` |
<!-- END generated:hooks -->

| Hook | Note |
|---|---|
| `std-hooks-current` | Runs before every other hook and refuses a checkout whose installed hook config is not the one the tree declares. See [dev state](dev-state.md). |
| `std-home-proof` | Proves at the push that the dev shell and the hooks, run inside the shell and outside it, write nothing outside `.devshell/`. See [dev state](dev-state.md). |
| `check-commit-message`, `check-pushed-commits` | See [conventions](conventions.md#commit-messages). |

A repo changes a hook in its own `perSystem`, never by patching the standard. See [adopting the standard](adopt.md#extending-the-standard-in-a-repo).

## What runs per language

A tool starts in the repo that wants it, in that repo's own flake, and moves here when a second repo turns the same tool on.

| Language | What the standard runs | Without a tool, and why |
|---|---|---|
| Nix | `nixfmt`, `deadnix`, `statix` | |
| Shell | `shfmt`, and `shellcheck` as a detection | |
| Python | `ruff`, `ruff-format`, and detections for types, dead code, coverage and mutation | |
| Markdown | `rumdl`, `lychee`, `typos`, `check-no-errands` | |
| TOML | `taplo` | |
| Workflow files | `actionlint`, and `zizmor` as a detection | |
| C and C++ | `cppcheck` and PMD CPD as detections | No formatter or linter: one repo holds them. |
| Shader source, Meson build files | | One repo holds them. |
| TypeScript, JavaScript | | One repo each. |
| JSON | The update data is held to its schema. | Written by tools, and a formatter would fight the writer. |
| PowerShell, C#, HTML | | A handful of files. |

## Detections

A detection is an existing tool run over the repository as a flake check.
It is switched on per repository and per language. Unset is off, and there is no bundle.

```nix
perSystem.std.detect.shell = {
  mode = "report";
  paths = [ "." ];
};
```

- Every detection takes `mode`, `paths` and an optional `exclude`: files or directories under `paths` to leave out.
- Each becomes the check `std-detect-<name>`.
- A detection that is switched on fails when a path it names does not exist, or when its paths hold no file of its language.

<!-- BEGIN generated:detections -->
| `std.detect.<name>` | Tool | Finds | Exit on findings | Extra options | Judged leftovers live in |
|---|---|---|---|---|---|
| `shell` | shellcheck | quoting faults, unreachable code and functions never called, in `.sh` and `.bash` | 1 |  | a `shellcheck disable` directive at the line |
| `workflows` | zizmor | workflow files that give a job more rights than it needs, keep a token on the disk, run a value from outside as code, or take an action that is not pinned | 13 14 |  | a `# zizmor: ignore[<audit>]` comment at the line |
| `duplicates-cpp` | PMD CPD | copied C and C++, also with names and values changed | 4 | `minimumTokens` | `exclude` |
| `duplicates-python` | PMD CPD | copied Python, exact copies only | 4 | `minimumTokens` | `exclude` |
| `dead-python` | vulture | functions, classes and variables nothing uses | 3 |  | an allow-list `.py` file under `paths`; `[tool.vulture]` in `pyproject.toml` |
| `analysis-cpp` | cppcheck | null dereferences, dangling lifetimes, missing returns; with `unusedFunction`, functions nothing calls | 7 | `checks`, `suppressions` | the `suppressions` list |
| `types-python` | basedpyright | type errors | 1 | `baseline`, `python` | the `baseline` file |
| `coverage-python` | coverage.py under pytest | total coverage under a floor | 2 | `floor`, `python` | the `floor` file, one whole number |
| `mutation-python` | mutmut | tests that run code without checking its result | none: report only |  |  |
<!-- END generated:detections -->

### Modes

| Mode | Passes on | Fails on |
|---|---|---|
| `gate` | A clean run | Any finding: the tool's own exit code is the verdict. |
| `report` | A clean run and the tool's findings codes | Any other exit code, so a crash or a timeout is never read as a report. |

Both modes keep the tool's output: build `.#checks.<system>.std-detect-<name>` and read `result/report`.

### Baselines

- Baselines live in `.std/baseline/`, in each tool's own format, and only shrink.
- CI runs `scripts/check-baselines-shrink.sh` over every push: a file there may not gain a line, a `.floor` file may not drop, and a `.json` baseline may not grow in lines.
- A new baseline file is accepted, and shows as a new file in the diff.
- A finding in new code is silenced where it is, with the tool's own marker.

### Adopting a detection

1. Prove it fails on a planted defect. `std-detect-fixtures` in this repository builds, for every detection, a planted defect that must fail the gate and a clean control that must pass it.
2. Run it as a report while the findings are judged.
3. Make it a gate once they are fixed.

### What no detection covers

A green run never implies any of these:

- Copied Nix, shell or Meson code.
- A renamed copy in Python.
- The same logic written differently, in any language.
- Unused Nix files and flake inputs.
- C++ coverage: gcovr has to run inside the instrumented build, so a repo that wants a floor adds it to its own check.

### Limits of single tools

| Tool | Limit |
|---|---|
| shellcheck, cppcheck | A file that does not parse gets the same exit code as a finding, so in report mode a parse failure appears in the report instead of failing the check. |
| zizmor | The gate holds findings of medium and high severity. The `release` branch of the standard counts as pinned, every other action needs its full commit. It runs without the network, so it does not look up known faults of an action. |
| shellcheck | It reads a script template as written: a `@placeholder@` that Nix fills in at build time is reported as a constant. |
| vulture | Anything reached by a decorator, `getattr` or a framework counts as unused until `[tool.vulture]` names it. |
| mutmut | It exits 0 whatever survives, so `mutation-python` takes `mode = "report"` only. Some survivors are harmless: a change no test could notice. It imports the project with nixpkgs' mutmut, so it fits a project without dependencies. |
| coverage.py | It counts a line that ran, not a line whose result was checked. That is what `mutation-python` is for. |
