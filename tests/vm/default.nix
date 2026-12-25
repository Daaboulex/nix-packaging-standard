{ pkgs }:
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
in
{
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
    '';
  };

  session = {
    desktops = [
      "gnome"
      "plasma"
      "sway"
      "xfce"
    ];
    nodes.machine.environment.systemPackages = [ probe ];
    testScript = ''
      with subtest("a program that was not started has no window"):
          assert not desktop.matching("std probe"), desktop.windows()
          try:
              desktop.wait_for_window("std probe", timeout=2)
          except AssertionError as error:
              assert "no window of std probe" in str(error), error
          else:
              raise AssertionError("a window was found though none is open")

      with subtest("a started program shows its window"):
          desktop.start("std-probe")
          window = desktop.wait_for_window("std probe")
          assert window.title == "Std probe", window

      with subtest("the window takes the focus when it is asked to"):
          desktop.activate("std probe")
          desktop.wait_until_active("std probe")

      if not isinstance(desktop, std_desktop.Gnome):
          with subtest("its item is in the tray"):
              desktop.wait_for_tray_item("std-probe-item")

      with subtest("the window is gone once it is closed"):
          desktop.close("std probe")
          desktop.wait_until_closed("std probe")

      with subtest("a program whose launcher exits keeps running"):
          desktop.start("sh -c 'setsid std-probe & sleep 2'")
          desktop.wait_for_window("std probe")
          machine.wait_until_fails("pgrep -f '^sh -c setsid'")
          machine.sleep(3)
          desktop.wait_for_window("std probe", timeout=1)
    '';
  };
}
