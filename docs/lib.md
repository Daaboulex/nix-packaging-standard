# `lib`

Helpers a consumer reaches as `inputs.std.lib.<name>`.
A helper is added when a repo needs it, and its arguments are read in `lib.nix`, those of a sandbox in `sandbox.nix`.

## Checks for a module

| Helper | For | What it proves |
|---|---|---|
| `nixosModuleCheck { nixpkgs, system, module, config?, overlays? }` | A repo that ships a NixOS module | The module evaluates in full, options, assertions and every `mkIf` path, without building the closure. `overlays` supplies the repo's overlay when the module names a package only the overlay holds. |
| `homeModuleCheck { nixpkgs, home-manager, system, module, config?, overlays? }` | A repo that ships a Home Manager module | The same, with unfree packages allowed. |
| `assertionRefusalCheck { pkgs, name, assertions, message }` | A module that must refuse a configuration | A failed assertion in `assertions` contains `message`. It reads the assertions alone, so a configuration that fails for another reason fails the test. |
| `commandsParse { pkgs, name, client, scripts, program?, command? }` | A module that writes a script which configures a daemon through its command line client | The packaged client takes every command in `scripts`. See [below](#the-commands-a-module-generates). |

```nix
checks.module-eval-nixos = inputs.std.lib.nixosModuleCheck {
  inherit (inputs) nixpkgs;
  inherit system;
  overlays = [ self.overlays.default ];
  module = ./module.nix;
  config.programs.foo = {
    enable = true;
    greeting = "hello";
  };
};
```

Set every option that is off by default in one of these checks or another: `std-module-options` names each one that stays unset, `null`, `false` or empty in all of them.
It looks at every check of every system in one evaluation. So a check that evaluates much to reach its verdict keeps the `assert` in an attribute of its derivation, `holds = assert ...; true;`. In front of `runCommand` it runs whenever something looks at the check, and a few of those together pass the memory a runner has.

### The commands a module generates

A client that parses its arguments refuses an unknown one without a daemon, so every command can be tried in the Nix sandbox. A release that drops or renames one then fails the check instead of a user's login.

```nix
checks.apply-commands-parse = inputs.std.lib.commandsParse {
  inherit pkgs;
  name = "apply-commands-parse";
  client = pkgs.foo;
  scripts = [ evaluated.config.systemd.services.foo-apply.serviceConfig.ExecStart ];
};
```

- `scripts` holds the script once for each configuration that generates other commands: every option set, and once for each value of an option with a fixed list.
- `program` is the client's name where it is not `meta.mainProgram`.
- `command` is the extended regular expression that finds a command in a line, with the command as its first group. The default takes a line that starts with `program`, and such a line that a pattern of your own leaves out fails the check.
- A command passes when the client ends with status 0 or 1. The check first tries a command no client has, and fails when that one is taken.

## Checks for a package

| Helper | For | What it proves |
|---|---|---|
| `drvEvalCheck { pkgs, name?, drv }` | A package CI cannot build, see [CI](ci.md) | The whole build graph of `drv` evaluates. It passes trivially on a system `meta.platforms` excludes. |
| `pristineBinaryCheck { pkgs, package, binaryPath, name? }` | A [prebuilt binary that reads its own file](packaging/prebuilt-binaries.md) | The installed binary is byte-identical to `package.src`. |
| `pythonSitePackagesCheck { pkgs, drv, package, name? }` | A [first-party Python app](packaging/python.md) | The built output ships one top-level import package and its dist-info. |
| `requirementsCoveredCheck { pkgs, env, src, file?, ignore? }` | A [Python env plus upstream source](packaging/python.md) | Every requirement in the source's requirements file is a distribution in the built env. |
| `guiStartsBare { pkgs, app, program?, seconds?, windowSeconds?, absent? }` | A package whose program opens a window | The program shows a top-level window in a [bare session](#a-gui-in-a-bare-session) and still runs `seconds` later. With `absent` it also finds every command and library it [asks for](#what-a-program-asks-for). |
| `inBareSession { pkgs, name, script, nativeBuildInputs? }` | A program that has to do its work in a session | `script` succeeds in that same bare session. |
| `runtimeLookups { pkgs, name, script, absent?, nativeBuildInputs? }` | Any package whose program starts other programs or opens libraries by name | Every command and library the program [asked for while it ran](#what-a-program-asks-for) was there. |
| `sourceContainsPatch { pkgs, src, patch }` | The heal predicate of a [temporary patch](packaging/temporary-fixes.md) | It builds only when the patch applies in reverse, which means the source already carries the change. It never builds the package. |

### A GUI in a bare session

A test inside a desktop session cannot see a dependency the desktop already provides: an icon theme, a settings schema, a portal.
`guiStartsBare` starts the program where none of that exists, inside the Nix sandbox. `inBareSession` runs a shell script there, for a check that also talks to the program. nixpkgs' `xwayland-run` starts and ends the session.

```nix
checks.gui-starts-bare = inputs.std.lib.guiStartsBare {
  inherit pkgs;
  app = self'.packages.default;
};
```

| The session holds | |
|---|---|
| A compositor | Headless Weston with its software renderer. `XDG_SESSION_TYPE` says `wayland`, as after a login. |
| An X server | Xwayland, as on any Wayland desktop, for a program that only speaks X11. |
| A session bus | With no services, so no portal and no settings daemon answers. |
| A home | Empty. No config and no desktop data on any search path. `HOME` names it and `XDG_CONFIG_HOME`, `XDG_CACHE_HOME` and `XDG_DATA_HOME` are unset, as on a fresh machine. Java ignores `HOME`, so a test of a Java program sets the three itself. |
| A GPU | None. OpenGL and Vulkan draw in software, through nixpkgs' Mesa. |

| Outcome | Verdict |
|---|---|
| The compositor shows a top-level window of the program, and it still runs `seconds` later | Pass, and the log says whether the window came through Wayland or X11 |
| The program runs for `windowSeconds` and shows no window | Fail |
| The window came through Wayland and names an application that is no menu entry of `app`, neither by file name nor by `StartupWMClass` | Fail: a desktop shows such a window without its icon and apart from its launcher |
| The program exits, with or without a window | Fail, with its exit status and its output |

- `program` names the window's program where it is not `meta.mainProgram`. The default is `lib.getExe app`.
- `seconds` is how long the program must stay up once its window is there. The default is 20.
- `windowSeconds` is how long the window may take, 120 by default. The check goes on as soon as the window shows, so only a program without one waits that long, and a loaded machine does not fail a program that is slow to start.
- A window names its application through the toolkit. Qt takes `setDesktopFileName`, or else the program's file name up to the first dot, which is nothing for the `.foo-wrapped` a Nix wrapper leaves. Patch the call in, or keep the program under its own name in `libexec` and write its wrapper to `bin` with `makeQtWrapper`.
- `absent` turns on [`runtimeLookups`](#what-a-program-asks-for) for the same run and names what may be missing. `absent = { };` allows nothing to be. Set it: a window shows just as well when half of the program's helpers are missing.
- The window is read from the compositor, not from the program's output, so the check needs no knowledge of the app.
- [`versionCheckHook`](packaging/testing.md#a-program-that-starts) in the package proves that the program starts. It never opens the window.

### What a program asks for

A program that finds no `lspci` or no `libnvidia-ml.so.1` seldom says so: it reports no GPU and goes on. The package builds and starts, and works on every machine that has the missing part installed by chance.
`runtimeLookups` runs the program under `strace` in a bare session, with nothing on `PATH`, and fails with the name of each command and library it looked for and found nowhere.

```nix
checks.runtime-lookups = inputs.std.lib.runtimeLookups {
  inherit pkgs;
  name = "foo-lookups";
  script = ''
    traced ${lib.getExe self'.packages.default} --scan
  '';
  absent."libcuda.so.1" = "it comes with the NVIDIA driver";
};
```

- `script` starts the program with `traced` in front, and has it do the work that needs the helpers. What the program never does in the test is never looked up, so let it scan, open, convert or play.
- `absent` names what may be missing, each with its reason. A name in it that the program does find fails the check.
- A command counts as looked for when the program tried two folders for it, or tried to start it. A library is a name of the form `lib*.so*`, and it is there when the same process got it in another version.
- A program that stays up is started with `&`; the script waits until its log shows the work and then ends it.

## Building blocks

| Helper | Kind | Use |
|---|---|---|
| `sandboxed { pkgs, package, permissions, program? }` | function | The package with its program in a sandbox. See [confining a program](packaging/sandbox.md). |
| `jail { pkgs, basePermissions? }` | function | jail.nix with the standard's additions, for a sandbox whose binds are only known at launch. |
| `steamCompatTool` | function | Packages a prebuilt Proton build. See [Steam compatibility tools](packaging/steam-compat-tools.md). |
| `patchAssertions` | shell text | Assertions for a `postPatch` that edits upstream source. See [changing upstream source](packaging/patching.md). |
| `mkDevShell { pkgs, config } args` | function | A dev shell that cannot get the order of its hook wrong. See [dev state](dev-state.md). |
| `devStateHook` | shell text | The exports that keep every tool's cache under `.devshell/`. `base` wires it into the default shell. |
| `releaseUrl` | string | The one `inputs.std.url` every consumer declares. |
| `failOpenPatterns` | list | The shell shapes `std-no-fail-open` refuses, each with a bad and a good example. |
| `failOpenScan { lib, src } pattern` | function | The shell text that searches a tree for one of those patterns. It fails when the tree cannot be read. |
