# Confining a program

A sandbox is for a program that should not have the home directory: one that shows web content, runs third-party code, or is a closed binary that updates itself.
It is off until a repo asks for it, because someone has to find out what the program needs. A program whose purpose is to open the user's files gains little from one.

[jail.nix](https://alexdav.id/projects/jail-nix/) writes the bubblewrap call and starts the filter for the session bus from a list of permissions. The standard pins it and adds what it lacks.

## A packaged program

```nix
packages.default = inputs.std.lib.sandboxed {
  inherit pkgs;
  package = unconfined;
  permissions = combinators: with combinators; [
    gui
    graphics
    network
    (session-bus {
      call = [
        "org.freedesktop.portal.Desktop=org.freedesktop.portal.OpenURI.OpenURI@/org/freedesktop/portal/desktop"
      ];
    })
    (readwrite (noescape ''"$HOME/.config/foo"''))
  ];
};
```

The result is the package with its command wrapped and its icons and menu entries kept. `passthru.unconfined` is the program without the sandbox.
The build fails when the package has no such program, and when a menu entry or a bus service would start one of its programs outside.

| Without a permission the program has | |
|---|---|
| Home | An empty one in memory. Whatever it writes there is gone when it ends. |
| Files | The store paths it was built with, and nothing of the system. |
| Environment | `HOME`, and the language, time zone, theme and desktop names where they are set. |
| Processes | Its own. |
| Network, devices, session bus | None. |

Every [permission of jail.nix](https://alexdav.id/projects/jail-nix/combinators/) can be given. Two come from the standard:

| Permission | Gives | In place of |
|---|---|---|
| `graphics` | The GPU's device nodes and the system's driver. | `gpu`, which finds a PCI card only. |
| `session-bus rules` | The session bus through a filter that lets the named calls pass. | `dbus`, which can leave its folder behind. |

- `gui` is for a Wayland session. A program that speaks only X11 gets `xwayland` beside it, an X server of its own.
- `gui`, `graphics` and `network` ask the Nix database for the paths behind a link of the system, so a test machine that starts one sets `nix.enable = true`.
- A folder the program keeps is named with `readwrite`, and it has to exist before the program starts: `add-runtime` runs a line in front of the sandbox.
- `unsafe-dbus` passes the bus as it is. Never use it: there the program can ask the user's service manager to start anything outside the sandbox.

## A Windows program

Wine, Proton and the Steam Runtime are no boundary, in their own authors' words. The boundary is the outer sandbox, and the runtime's container starts inside it.
`inputs.std.lib.jail { pkgs, basePermissions? }` returns jail.nix's own function for it, since the binds are only known at launch.
[cod-clients-nix](https://github.com/Daaboulex/cod-clients-nix/blob/main/pkgs/cod-launcher/sandbox.nix) is the example. It differs from the above in these points:

| Point | Reason |
|---|---|
| The whole store and the whole environment | The Proton build is chosen at launch, and Proton, DXVK and the drivers read their settings from the environment. |
| `share-ns "ipc"` | A Windows program draws through shared memory with the X server. |
| No Flatpak marker file, and no filter that blocks mounts | Each stops the Steam Runtime from starting its container. |
| Every start of Wine goes through it, the setup steps too | Setup runs in the folder the program can write to, and starts what the program left there. |

## Proving it

A sandbox is proven by a program that reports what it reaches, in a [virtual machine](testing.md#a-test-in-a-virtual-machine): that has a home, a system and a service manager to hide.
Start it twice: inside, where it must reach only what it was given, and through `unconfined`, where it must reach all of it. A probe that finds nothing outside either proves nothing.
[`vm.sandbox`](../../tests/vm/default.nix) of the standard is such a test, and with `desktops` the real program shows its window in one.
