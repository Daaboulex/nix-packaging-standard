{ pkgs, sandboxed }:
let
  probe = pkgs.stdenv.mkDerivation {
    name = "std-probe";
    dontUnpack = true;
    nativeBuildInputs = [
      pkgs.gobject-introspection
      pkgs.wrapGAppsHook3
    ];
    buildInputs = [
      pkgs.gtk3
      pkgs.libayatana-appindicator
      (pkgs.python3.withPackages (python: [ python.pygobject3 ]))
    ];
    installPhase = ''
      mkdir -p "$out/bin"
      { echo "#!/usr/bin/env python3"; cat ${./window-and-tray.py}; } > "$out/bin/std-probe"
      chmod +x "$out/bin/std-probe"
    '';
  };

  reach = pkgs.writeShellApplication {
    name = "reach";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.jq
      pkgs.procps
      pkgs.systemd
    ];
    text = ''
      answer() { if "$@" >/dev/null 2>&1; then echo true; else echo false; fi; }
      service_manager() {
        answer busctl --user call org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager "$@"
      }
      jq --null-input --compact-output \
        --arg home "$(ls -A "$HOME")" \
        --argjson environment "$(answer test -n "''${TOKEN:-}")" \
        --argjson system "$(answer test -e /run/current-system)" \
        --argjson processes "$(answer pgrep -x systemd)" \
        --argjson network "$(answer grep -q eth0 /proc/net/dev)" \
        --argjson allowed_call "$(service_manager GetDefaultTarget)" \
        --argjson other_call "$(service_manager GetUnit s default.target)" \
        '$ARGS.named'
    '';
  };

  reachWithMenuEntry =
    pkgs.runCommand "std-reach"
      {
        pname = "std-reach";
        version = "1";
        meta.mainProgram = "std-reach";
      }
      ''
        mkdir -p "$out/bin" "$out/share/applications"
        ln -s ${pkgs.lib.getExe reach} "$out/bin/std-reach"
        printf '[Desktop Entry]\nType=Application\nName=Reach\nExec=%s\n' "$out/bin/std-reach" \
          >"$out/share/applications/std-reach.desktop"
      '';

  confined = sandboxed {
    inherit pkgs;
    package = reachWithMenuEntry;
    permissions =
      combinators: with combinators; [
        graphics
        (session-bus {
          call = [
            "org.freedesktop.systemd1=org.freedesktop.systemd1.Manager.GetDefaultTarget@/org/freedesktop/systemd1"
          ];
        })
      ];
  };

  everyDesktop = [
    "cinnamon"
    "cosmic"
    "gnome"
    "plasma"
    "sway"
    "xfce"
  ];

  whereTheProbeIsDrawn = ''
    import time
    from datetime import timedelta

    from PIL import Image, ImageChops


    def drawn():
        machine.screenshot("window")
        red, green, blue = Image.open(machine.out_dir / "window.png").convert("RGB").split()
        magenta = ImageChops.darker(ImageChops.darker(red, blue), ImageChops.invert(green))
        return magenta.point(lambda value: 255 if value > 200 else 0).getbbox()


    def drawn_in(window):
        limit = time.monotonic() + 60
        while not (box := drawn()):
            assert time.monotonic() < limit, f"no screenshot shows the open window {window}"
            machine.sleep(timedelta(seconds=1))
        return box
  '';
in
{
  sandbox = {
    emulate = true;
    nodes.machine = {
      environment.systemPackages = [ confined ];
      users.users.alice = {
        isNormalUser = true;
        uid = 1000;
        linger = true;
      };
    };
    testScript = ''
      import json

      NOTHING_BUT_THE_ALLOWED_CALL = {
          "home": "",
          "environment": False,
          "system": False,
          "processes": False,
          "network": False,
          "allowed_call": True,
          "other_call": False,
      }


      def reached_by(program):
          said = machine.succeed(f"su - alice -c 'XDG_RUNTIME_DIR=/run/user/1000 TOKEN=secret {program}'")
          return json.loads(said)


      machine.wait_for_unit("multi-user.target")
      machine.wait_for_unit("default.target", "alice")
      machine.succeed("su - alice -c 'touch private'")

      with subtest("a program in the sandbox reaches what it was given and nothing else"):
          reached = reached_by("std-reach")
          assert reached == NOTHING_BUT_THE_ALLOWED_CALL, reached

      with subtest("so does the one its menu entry starts"):
          entry = "/run/current-system/sw/share/applications/std-reach.desktop"
          reached = reached_by(machine.succeed(f"sed -n s/^Exec=//p {entry}").strip())
          assert reached == NOTHING_BUT_THE_ALLOWED_CALL, reached

      with subtest("it leaves nothing behind"):
          machine.fail("ls -d /tmp/tmp.*")

      with subtest("the same program outside reaches all of it"):
          reached = reached_by("${confined.unconfined}/bin/std-reach")
          assert "private" in reached.pop("home").split(), reached
          assert all(reached.values()), reached
    '';
  };

  usb = {
    emulate = true;
    usb = true;
    nodes.machine = {
      services.udev.packages = [
        (pkgs.writeTextDir "lib/udev/rules.d/70-std.rules" ''
          SUBSYSTEM=="hidraw", ATTRS{idVendor}=="0fd9", ATTRS{idProduct}=="0063", TAG+="uaccess"
          SUBSYSTEM=="usb", ATTR{idVendor}=="0fd9", ATTR{idProduct}=="0063", TAG+="uaccess"
          SUBSYSTEM=="usb", ATTR{idVendor}=="16d0", ATTR{idProduct}=="0bd7", TAG+="uaccess"
        '')
      ];
      services.getty.autologinUser = "alice";
      users.users.alice.isNormalUser = true;
      users.users.bob.isNormalUser = true;
    };
    testScript = ''
      machine.wait_until_succeeds("loginctl list-sessions | grep alice")

      with subtest("the user at the machine opens a device a rule names, and nobody else does"):
          named = usb.plug("0fd9", "0063", "A deck")
          assert usb.opens("alice", named.hidraw), named
          assert usb.opens("alice", named.node), named
          assert not usb.opens("bob", named.hidraw), named
          assert "A deck" in machine.succeed(f"cat {named.path}/product")

      with subtest("a device no rule names stays closed, plugged in beside the first"):
          other = usb.plug("0fd9", "ffff")
          assert not usb.opens("alice", other.hidraw), other
          assert usb.opens("alice", named.hidraw), named

      with subtest("so does one that speaks no HID, and it opens by its rule"):
          assert usb.opens("alice", usb.plug("16d0", "0bd7", hid=False).node)
          assert not usb.opens("alice", usb.plug("16d0", "ffff", hid=False).node)

      with subtest("a device can be taken out"):
          usb.unplug(named)
          machine.fail(f"test -e {named.hidraw}")

      with subtest("a controller the kernel has a driver of its own for is there too"):
          for product, vendor in (("0ce6", "054c"), ("2009", "057e")):
              controller = usb.plug(vendor, product)
              assert not usb.opens("alice", controller.hidraw), controller
              usb.unplug(controller)

      with subtest("and more of them one after the other than the kernel takes at a time"):
          for _ in range(5):
              usb.unplug(usb.plug("0fd9", "0063"))
    '';
  };

  sandboxed-window = {
    desktops = [ "sway" ];
    nodes.machine.nix.enable = true;
    nodes.machine.environment.systemPackages = [
      (sandboxed {
        inherit pkgs;
        package = probe;
        permissions =
          combinators: with combinators; [
            gui
            graphics
            (session-bus { })
          ];
      })
    ];
    testScript = ''
      from datetime import timedelta

      minute = timedelta(minutes=1)

      with subtest("a sandboxed program shows its window"):
          desktop.start("std-probe")
          window = desktop.wait_for_window("std probe")
          assert window.title == "Std probe", window

      with subtest("closing it ends the sandbox and leaves nothing behind"):
          desktop.close("std probe")
          desktop.wait_until_closed("std probe")
          machine.wait_until_fails("pgrep -u alice bwrap", timeout=minute)
          machine.wait_until_fails("ls -d /tmp/tmp.*/socket", timeout=minute)
    '';
  };

  service = {
    emulate = true;
    nodes.machine.systemd.services.probe = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.Type = "oneshot";
      script = "uname -m > /run/probe";
    };
    testScript = ''
      machine.wait_for_unit("multi-user.target")
      machine.wait_for_file("/run/probe")
      said = machine.succeed("cat /run/probe").strip()
      assert said == "${pkgs.stdenv.hostPlatform.uname.processor}", f"the guest says it is {said}"

      for name, waits in (("timeout", lambda: machine.succeed("true", timeout=9)), ("sleep", lambda: machine.sleep(1))):
          with subtest(f"a bare number as the {name} fails the test"):
              try:
                  waits()
              except UserWarning as refused:
                  assert "deprecated" in str(refused), refused
              else:
                  raise AssertionError("nixpkgs' test driver only warned")
    '';
  };

  idle = {
    desktops = everyDesktop;
    check = false;
    nodes.machine.environment.systemPackages = [ probe ];
    test.extraPythonPackages = python: [ python.pillow ];
    testScript = ''
      ${whereTheProbeIsDrawn}

      desktop.start("std-probe")
      drawn_in(desktop.wait_for_window("std probe"))

      with subtest("the screen shows the desktop however long nobody touches it"):
          for minutes in range(1, 36):
              time.sleep(60)
              assert drawn(), f"after {minutes} idle minutes the screen no longer shows the open window"
    '';
  };

  session = {
    desktops = everyDesktop;
    nodes.machine.environment.systemPackages = [ probe ];
    test.extraPythonPackages = python: [ python.pillow ];
    testScript = ''
      ${whereTheProbeIsDrawn}

      with subtest("a program that was not started has no window"):
          assert not desktop.matching("std probe"), desktop.windows()
          try:
              desktop.wait_for_window("std probe", timeout=2)
          except AssertionError as error:
              assert "no window of std probe" in str(error), error
          else:
              raise AssertionError("a window was found though none is open")

      with subtest("a started program that fails ends the wait, which shows what it said"):
          desktop.start("sh -c 'echo the probe gives up >&2; exit 3'")
          try:
              desktop.wait_for_window("std probe", timeout=60)
          except AssertionError as error:
              assert "the probe gives up" in str(error), error
          else:
              raise AssertionError("a window was found though the program failed")

      with subtest("a started program shows its window"):
          desktop.start("std-probe")
          window = desktop.wait_for_window("std probe")
          assert window.title == "Std probe", window

      with subtest("a screenshot shows it where its frame says"):
          machine.sleep(timedelta(seconds=3))
          left, top, right, bottom = drawn_in(window)
          if not isinstance(desktop, std_desktop.Cosmic):
              frame = desktop.wait_for_window("std probe").frame
              title_bar = 0 if isinstance(desktop, std_desktop.X11) else 60
              off = (
                  left - frame[0],
                  top - frame[1],
                  frame[0] + frame[2] - right,
                  frame[1] + frame[3] - bottom,
              )
              assert all(
                  -1 <= gap <= room for gap, room in zip(off, (4, 4 + title_bar, 4, 4), strict=True)
              ), f"the frame is {frame} and the content is drawn in {(left, top, right, bottom)}"

      can_steer = not isinstance(desktop, std_desktop.Cosmic)
      if can_steer:
          with subtest("the window takes the focus when it is asked to"):
              desktop.activate("std probe")
              desktop.wait_until_active("std probe")

      if not isinstance(desktop, std_desktop.Gnome):
          with subtest("its item is in the tray"):
              desktop.wait_for_tray_item("std-probe-item")

      with subtest("the window is gone once it is closed"):
          if can_steer:
              desktop.close("std probe")
          else:
              desktop.stop()
          desktop.wait_until_closed("std probe")

      with subtest("a program whose launcher exits keeps running"):
          desktop.start("sh -c 'setsid std-probe & sleep 2'")
          desktop.wait_for_window("std probe")
          machine.wait_until_fails("pgrep -f '^sh -c setsid'")
          machine.sleep(timedelta(seconds=3))
          desktop.wait_for_window("std probe", timeout=1)
    '';
  };
}
