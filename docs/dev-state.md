# Dev state

A project's dev shell never writes the home directory, and what its tools create stays in one ignored folder: `.devshell/`.

## Where each thing goes

| What | Where | Set by |
|---|---|---|
| Each tool's cache and home | `.devshell/<tool>` | `lib.devStateHook`, which exports the tool's own variable |
| Temp files | A short folder per repo under `$XDG_RUNTIME_DIR`; `.devshell/tmp` links to it | `lib.devStateHook`, as `TMPDIR`, `TMP`, `TEMP` and `TEMPDIR` |
| Scratch work | `.devshell/work/`, one folder per job, removed when the work lands | People and assistants |
| Build outputs, `.direnv/`, tool litter | Untracked | The baseline `.gitignore`, held by `std-devstate` |
| A file a tool must create beside the code | Where the tool puts it | The repo's `generated` list in `.github/update.json` |

- `.devshell/work/` is the one scratch place.
- `CARGO_HOME` and `HF_HOME` stay machine-wide on purpose: their registry and model caches are shared.
- A tool the hook does not pin is pinned from `$DEVSHELL_STATE` in the repo's own shell.
- The synced `.envrc` (`use flake`, after one `direnv allow`) carries the exports to every entry point: `nix develop`, `nix run`, `nix shell` and a tool started by hand.

## The temp folder

- A unix socket path holds at most 108 bytes, and a test that binds one under a temp folder inside a clone overruns it. That is why the temp folder is the one place kept outside the tree.
- The temp folder lives on the runtime dir, which systemd sizes at 10 percent of RAM. A job that needs more sets its own `TMPDIR`.
- Where `XDG_RUNTIME_DIR` is unset the folder falls back to `/tmp`, under a name any user there can predict.
- nix-direnv puts the caller's four variables back after the hook, so the `.envrc` sets them again from `$DEVSHELL_TMP`.
- Nix makes its own `nix-develop-*` and `nix-shell.*` folders in the `TMPDIR` it starts with, before any hook runs. A caller that runs `nix develop` once per command points `TMPDIR` at the repo's `.devshell/tmp`.
- Nix refuses a `TMPDIR` that does not exist. The link resolves only after a first entry, and until its folder is cleared, as a reboot does.

## Outside the dev shell

An editor, an assistant or a hook run by hand starts a tool without the shell's variables. A pin in the tool's own config file holds there too.

| Tool | Pin outside the shell |
|---|---|
| ruff | The `ruff.toml` the hooks pass sets `cache-dir = ".devshell/ruff"`. A repo with ruff settings of its own adds that line to them. Inside the shell `RUFF_CACHE_DIR` still wins. |
| rumdl | None. The config the hook passes turns the cache off. |
| prek | None possible: it has no setting for its home. A commit made outside the shell keeps prek's own state in the user's cache folder, `.cache/prek`. |
| pytest, coverage, mypy | None shipped. A repo that configures them in a file of its own sets the pin there, and `std-tool-caches` refuses the file without it. coverage resolves `data_file` against the working directory, not the file. |

What such a run leaves in a clone is named by `fleet-audit`.

## What a tool must create elsewhere

Some tools write beside the code and cannot be told otherwise: meson's `subprojects/`, a language server's file per crate, a trial that keeps its `runs/`. A repo declares those in `.github/update.json`:

```json
{
  "generated": ["runs/", "subprojects/", ".qmlls.ini"]
}
```

- Each entry is a pattern written as in `.gitignore`, matched from the top of the repo, so a name with no slash matches at any depth.
- `fleet-audit` reads every untracked or ignored entry of a clone at any depth. It fails on each one that is neither under `.devshell/`, nor a name the baseline `.gitignore` enforces, nor declared.
- `std-home-proof` accepts a declared name in its fresh clone too, so the proof and the audit hold one rule.
- A name the baseline only lists as advisory, such as `__pycache__/` or `node_modules/`, is hidden from `git status` and still named by the audit until the repo declares it or the tool is pinned.
- A cache or scratch folder a tool can be told to move is pinned under `.devshell/` and not declared.

## The proof

`std-home-proof` runs at the push.

1. It enters the dev shell in a fresh clone with an empty home, an empty `TMPDIR` and a runtime dir of its own.
2. It runs the hooks a commit runs over every file of that clone.
3. It runs the same hooks once more outside the dev shell, with none of its variables and a second empty home, as a commit from an editor or an assistant does.
4. After each step it fails on anything written in the home, left in the `TMPDIR` or the runtime dir beside the folders Nix and the hook make, or left untracked or ignored in the clone beside `.devshell/`, the generated hook config and the names the repo [declares as generated](#what-a-tool-must-create-elsewhere).

- Outside the shell the home may hold the hook tool's own state, `.cache/prek`, and nothing else.
- It does not run a repo's tests: no one command runs them in every repo. The checks of a flake build in the Nix sandbox, which cannot write into the clone.
- A test that gives a program an empty home sets `XDG_CONFIG_HOME`, `XDG_CACHE_HOME` and `XDG_DATA_HOME` with `HOME`. In a session that exports the three, the program writes to the real home otherwise.

## The dev shell

Every shell is built by `lib.mkDevShell`, which runs these in order:

1. The pins of `devStateHook`.
2. In a git worktree, a hooks folder of its own for that worktree.
3. The removal of hook wrappers another hook tool generated.
4. The hook install.
5. The caller's own `shellHook`.

`std-devshell-order` refuses a shell that runs the hook tool before the pins, since the tool would write its cache into the home first.

### In the folder of another project

`nix develop <flake>` runs these steps in the folder it is started from, whatever project that is.

- The folder is the shell's own when the `flake.nix` at its top holds the `description` of the shell's flake. So a worktree or a clone at another commit is its own.
- In any other folder steps 2 to 4 are left out, and the state goes to a folder under `$XDG_RUNTIME_DIR` that a reboot clears.
- A `description` with an escape in it, such as `\"`, does not stand in the file as it reads. Such a shell takes every folder as its own.

### Where the hooks are installed

- On Git 2.54 or later, [prek](https://prek.j178.dev/reference/cli/) registers its hooks in git's config: the repository's for a main checkout, the worktree's own for a linked worktree. It writes no hook file.
- On an older Git, and with pre-commit, the hooks are files in the hooks folder.
- `scripts/hook-live.sh` reads either form, so the roll and the audit judge a hook by the program it runs and the config it names.

### Why the wrappers of another hook tool are removed

- pre-commit and prek each move a hook they do not recognise to `<hook>.legacy` and run it too.
- A wrapper of the other tool there finds itself as its own legacy hook and refuses every commit.
- So `mkDevShell` deletes each git hook whose second line reads `# File generated by <tool>:` for a tool other than the configured one, and the checkout's link to the generated config with it.
- A hook a person wrote carries no such line and is left alone.

### Why a worktree gets its own hooks folder

The hook installer otherwise writes the hooks every worktree shares, and records them under a path relative to the main checkout. In a worktree, where `.git` is a file, that path names no folder.

## A stale hook config

The hook config is a snapshot taken when the dev shell is entered.

- `std-hooks-current` runs before every other hook, at the commit and at the push.
- It evaluates the config the tree declares (`devShells.<system>.default.hookConfig`) and refuses when the checkout runs another one.
- The refresh is `nix develop -c true`.
- Inside a Nix build, such as the `pre-commit` check, it passes: the config there is evaluated from the tree it checks.
