# Testing a program that runs

Building proves that a program builds. Take the smallest test below that can fail when the program is broken, and let the tool named there do the work: a repo writes the test, never the harness.

| To prove | Use | Runs in |
|---|---|---|
| A module evaluates and sets what it should | [`nixosModuleCheck`, `homeModuleCheck`](../lib.md#checks-for-a-module) | The evaluation |
| A program starts and is the version its package says | [`versionCheckHook`](#a-program-that-starts) of nixpkgs, in the package | The Nix sandbox |
| A generated command is one the program takes | [`commandsParse`](../lib.md#the-commands-a-module-generates) | The Nix sandbox |
| A generated config is one the program takes | The packaged program itself, called in a check | The Nix sandbox |
| A program opens a window without a desktop's help | [`guiStartsBare`](../lib.md#a-gui-in-a-bare-session) | The Nix sandbox |
| A program finds every command and library it looks for | [`runtimeLookups`](../lib.md#what-a-program-asks-for), or `guiStartsBare` with `absent` | The Nix sandbox |
| A program does its work in a session | [`inBareSession`](../lib.md#a-gui-in-a-bare-session) | The Nix sandbox |
| A service, a kernel module, a boot | `std.vm.<name>` | A virtual machine |
| A program on a real desktop | `std.vm.<name>` with `desktops` | One virtual machine for each |
| A device rule opens the device to the user | `std.vm.<name>` with `usb` | A virtual machine |
| A package on another distribution | [nix-vm-test](#a-package-on-another-distribution) | One virtual machine for each |

## A program that starts

```nix
nativeInstallCheckInputs = [ versionCheckHook ];
doInstallCheck = true;
```

- Every build of the package then runs `meta.mainProgram` with `--version` or `--help`, on every system, and fails unless the package's version is in what it prints. A missing library fails it the same way.
- A program that has no such option gets an `installCheckPhase` that has it do something it can do without a display.
- The updater builds what it updated and never runs it: a new release runs in the sandbox first, never on the runner that holds the repo's token.

## A test in a virtual machine

`std.vm` takes what a [NixOS test](https://nixos.org/manual/nixos/stable/#sec-nixos-tests) takes and hands it to nixpkgs' own test driver.

```nix
perSystem.std.vm.daemon = {
  emulate = true;
  nodes.machine = {
    imports = [ self.nixosModules.default ];
    services.foo.enable = true;
  };
  testScript = ''
    machine.wait_for_unit("foo.service")
    machine.succeed("foo status")
  '';
};
```

| Command | Runs |
|---|---|
| `nix flake check` | The check `vm-daemon`, on the systems where CI runs it. |
| `nix build -L .#vm.daemon` | The same test, by name. |
| `nix run .#vm.daemon.driverInteractive` | The machine in a window, with a Python prompt that takes every line of a test script. |
| `nix build -L .#vmFor.aarch64-linux.daemon` | The same test with a guest of that system, on any machine. |

| Option | Holds |
|---|---|
| `nodes`, `testScript` | As in any NixOS test. |
| `desktops` | The desktops to run it on, see [below](#a-test-on-real-desktops). |
| `usb` | On: `machine` has virtual USB ports, see [below](#a-test-with-a-usb-device). |
| `emulate` | On: CI also runs it where it has no KVM. For a test that boots one machine and looks at a service. |
| `check` | Off: no check is made, and a person runs it by name. For a test that needs the network, a device or hours. |
| `test` | Every other option of a NixOS test, such as `enableOCR`. |
| `pkgs` | The package set of the machines, and what `pkgs` means in `test`. The default is the flake's own. |

A duration in the script is a `timedelta`: `machine.sleep(timedelta(seconds=3))`, after `from datetime import timedelta`. nixpkgs' test driver calls a bare number deprecated, and a test here fails on it, so that no test breaks on the day nixpkgs refuses it. The `desktop` helpers take plain seconds.

A value from Nix goes into the script as JSON, `json.loads(${builtins.toJSON (builtins.toJSON value)})`: the driver checks the script as Python, and Nix's `true` is none.

### Where it runs

| Machine | Guest | How |
|---|---|---|
| CI on x86_64-linux | x86_64-linux | KVM. Every test with `check` on. |
| CI on aarch64-linux | aarch64-linux | Emulated, since the runner has no KVM. Only a test with `emulate` on. |
| Any machine with `/dev/kvm` | Its own system | KVM. |
| Any machine | Any system, through `vmFor` | Emulated when the guest is of another system or there is no KVM. |

- An emulated machine is several times slower to boot. Prove a desktop on KVM.
- A guest of another system needs a few small derivations of that system built, which no cache holds: a builder for it, or the emulation NixOS sets up with `boot.binfmt.emulatedSystems`.
- A test that reads the processor's name or its features says which system it is for: declare it in that system's `perSystem` only.

## A test on real desktops

`desktops` runs the test once on each desktop it names: nixpkgs' own test of that desktop, with its user logged in, the repo's `nodes.machine` added and the repo's script in place of nixpkgs'.
The script gets `desktop`, the session of that user, which answers the same way on each.
The machine has 2 GB of memory. An app that needs more sets `nodes.machine.virtualisation.memorySize`.
A desktop nobody touches keeps its screen on, stays unlocked and never suspends, so a test can take as long as it needs. These are system-wide defaults, which a setting of the user overrides.

```nix
perSystem.std.vm.window = {
  desktops = [ "cinnamon" "cosmic" "gnome" "plasma" "sway" "xfce" ];
  nodes.machine.environment.systemPackages = [ self'.packages.default ];
  testScript = ''
    desktop.start("foo")
    window = desktop.wait_for_window("foo")
    assert window.title == "Foo", window
    machine.screenshot("window")
  '';
};
```

| In the script | Does |
|---|---|
| `desktop.start(command)`, `desktop.stop()` | Starts a program in the session and leaves it running, ends the one started last. |
| `desktop.run(command)` | Runs a command in the session and returns what it prints. |
| `desktop.wait_for_window(app)` | Waits for a window whose app id or class matches and that has a size, and returns it: `app`, `title`, `active`, `frame` as left, top, width and height. When the program that was started fails, the wait ends and shows what it said. |
| `desktop.activate(app)`, `desktop.wait_until_active(app)` | Asks for the focus, waits until the window has it. |
| `desktop.close(app)`, `desktop.wait_until_closed(app)` | Closes the window, waits until it is gone. |
| `desktop.windows()`, `desktop.matching(app)`, `desktop.active()` | Every window, those of one app, the one with the focus. |
| `desktop.tray()`, `desktop.wait_for_tray_item(id)` | The ids of the tray's items, waits for one. GNOME has a tray only with an extension. |

COSMIC tells other programs which windows are open and nothing more. There `active` is never true, `frame` is all zero, and asking for the focus or closing a window ends the test with that reason.

A desktop is added in `flake-modules/vm.nix` and `vm/std_desktop.py`: the name of nixpkgs' test of it, the tool that lists its windows, the settings that keep its screen on, and the standard's own tests on it.
CI does not run the one that leaves a desktop alone for 35 minutes: `nix build -L .#vm.idle-<desktop>` in the standard.

## A test with a USB device

With `usb` on, the kernel's own `dummy_hcd` gives `machine` eight USB ports, and `usb` in the script plugs in a device of any vendor and product.
It proves the udev rules of a package or a module without the device.
The device answers nothing, so the machine's kernel leaves its own drivers for controllers aside, which would drop it.

```nix
perSystem.std.vm.device = {
  usb = true;
  emulate = true;
  nodes.machine = {
    imports = [ self.nixosModules.default ];
    programs.foo.enable = true;
    services.getty.autologinUser = "alice";
    users.users.alice.isNormalUser = true;
  };
  testScript = ''
    machine.wait_until_succeeds("loginctl list-sessions | grep alice")
    device = usb.plug("0fd9", "0063", "Stream Deck Mini")
    assert usb.opens("alice", device.hidraw), device
    assert not usb.opens("alice", usb.plug("0fd9", "ffff").hidraw)
  '';
};
```

| In the script | Does |
|---|---|
| `usb.plug(vendor, product, name, hid)` | Plugs a device in, waits until udev is done with it, and returns it: `node` is its USB node and `hidraw` its raw HID node. `hid=False` is a device that speaks no HID. |
| `usb.opens(user, node)` | Whether that user can read and write the node. |
| `usb.unplug(device)` | Takes it out, and waits until its node is gone. |

- `TAG+="uaccess"` opens a device to the user who sits at the machine, so the test logs one in. It works only in a file that sorts before `73-seat-late.rules`. `services.udev.extraRules` writes `99-local.rules`, which is too late: ship the rules as a file of the package, or of `services.udev.packages`.
- The kernel takes four HID devices at a time: unplug one before the fifth.
- The device answers nothing. What the program makes of the real one's answers is not proven.

## A package on another distribution

[nix-vm-test](https://github.com/numtide/nix-vm-test) runs nixpkgs' test driver, with the same kind of script, on Debian, Ubuntu, Fedora, Rocky and Arch.
The standard does not wrap it: the repo that needs it declares it in its own flake. Its machines have no Secure Boot and cannot restart, so a test of either drives QEMU itself.
