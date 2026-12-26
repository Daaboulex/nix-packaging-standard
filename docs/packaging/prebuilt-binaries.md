# Prebuilt binaries that read their own file

Some prebuilt binaries read their own file at runtime: embedded resource maps, appended payloads, .NET single-file bundles.
`autoPatchelfHook`, `patchelf` or `strip` grows or reshapes the ELF, the embedded offsets shift, and the binary breaks at runtime while every build passes.

## Rules

| Rule | How |
|---|---|
| Install the binary byte-identical to its source. | No `patchelf`, no `strip`, `dontStrip` as needed. `lib.pristineBinaryCheck { pkgs, package, binaryPath }` proves it. |
| Start it through the host's loader instead of patching the interpreter. | `/lib64/ld-linux-x86-64.so.2` exists on FHS distributions and through nix-ld on NixOS. The wrapper fails with a clear message when it is absent. |
| Supply libraries through the wrapper's environment. | `LD_LIBRARY_PATH` or an `LD_PRELOAD` shim, never ELF surgery on the file that reads itself. Patching copies of ordinary libraries stays fine. |
| Give self-extraction a directory it may execute from. | Some apps extract into `$TMPDIR`, and a hardened host mounts `/tmp` noexec. The wrapper exports a `TMPDIR` under the XDG data or cache directory. |
| Take each library the vendor's own runtime ships from that runtime. | A check walks the program's `DT_NEEDED` entries and fails with the name of the library the environment lacks. |

## A download URL that never changes

An upstream with a rolling download URL can replace a release in place.
The fixed-output hash tells the two cases apart:

| Recorded hash | Means |
|---|---|
| Equals what upstream serves now | The corruption is local: a fixup phase changed the binary. |
| Differs from it | Upstream replaced the artifact: pin it again and say so in the commit. |

## An AppImage

nixpkgs' `appimageTools.extract` reports success when `unsquashfs` fails half way, on a full disk for example, and the package is then built from what was written.
Run its script with stop on error instead:

```nix
runCommand "${pname}-${version}-extracted" { nativeBuildInputs = [ appimageTools.appimage-exec ]; } ''
  bash -e "$(type -P appimage-exec.sh)" -x "$out" ${src}
''
```

nixpkgs needs `set -e` in [`appimage-exec.sh`](https://github.com/NixOS/nixpkgs/blob/master/pkgs/build-support/appimage/appimage-exec.sh); once it has that, use `appimageTools.extract` again.
