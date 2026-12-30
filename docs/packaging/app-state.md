# Where a packaged app keeps its state and finds its programs

## State goes to the XDG directories

A packaged app's state never sits loose in the home root.
The way to move it is the app's own mechanism: never a file moved by hand, never a store link over a path the app writes itself.

Try in this order and stop at the first that holds:

1. The app already follows XDG: do nothing.
2. It documents a variable or a flag: the wrapper or the module sets it to an absolute path.
3. It owns a pointer file of its own: activation seeds that file when it is absent and leaves it alone otherwise.
4. It hardcodes the path with no knob: the README names the upstream file and line that proves it.

A Home Manager module declares `xdg.configFile` or `xdg.dataFile`, or sets the documented variable.
`std-homestate` refuses `home.file.".<name>"`.

Three paths are never relocated:

| Path | Reason |
|---|---|
| `~/.ssh` | It has no mechanism at all. |
| `GNUPGHOME` | It derives a socket directory that systemd's own units do not agree with, so moving it breaks gpg-agent. |
| `~/.var` | It belongs to Flatpak. |

Prove where an app looks by reading its source or its documentation, and cite that in the commit.

## A tool's own state stays its own

- Nix seeds a tool's file once when it is absent and never replays it.
- No unit re-applies settings at login or boot.
- No store link sits over a file the program writes.
- A rewrite of the tool's own file is allowed only as a guarded migration of a legacy value, and is removed once every host has migrated.

## A package pins what it needs

A derivation names its dependencies and reaches them by store path.
`std-no-host-profile` refuses these paths in every tracked `*.nix` and `*.sh`:

- `/run/current-system`
- `/etc/profiles/per-user`
- `/nix/var/nix/profiles`
- `.nix-profile`

A profile holds whatever that machine has installed: the program can be another version, or absent, and nothing reports it at runtime.

Interfaces NixOS itself defines stay allowed: `/run/opengl-driver` is the graphics contract, and a daemon's socket under `/run` is that daemon's address.
Another distribution has no `/run/opengl-driver`, so a package that draws or computes on a GPU finds none there until Home Manager's `targets.genericLinux.gpu` creates it.

## Replacing an environment makes you own it

- Extending `PATH` or `LD_LIBRARY_PATH` for a wrapped program leaves its own lookups intact.
- Replacing one takes them over: every binary the program runs must be on the list, including helpers it runs internally and never documents.
- A missing helper is often read as a feature being unavailable, so the call returns success and the work does not happen.
- Pin the helpers the wrapped program runs, and assert the ones it cannot work without in a check.

## Libraries opened by name

A source build finds the libraries it opens with `dlopen` through its RUNPATH (`patchelf --add-rpath`, `addDriverRunpath`), proven by a check that resolves each one from the binary.
It never finds them through `LD_LIBRARY_PATH` in a wrapper, which leaks into every child process the program starts.
A prebuilt binary that reads its own file is the one exception: see [prebuilt binaries](prebuilt-binaries.md).
