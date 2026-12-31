{
  config,
  inputs,
  lib,
  flake-parts-lib,
  withSystem,
  ...
}:
let
  inherit (lib) mkOption types;

  x11Tools = pkgs: [
    pkgs.wmctrl
    pkgs.xdotool
  ];

  dconfDefaults = settings: { programs.dconf.profiles.user.databases = [ { inherit settings; } ]; };

  xfconfDefault = channel: group: name: value: {
    environment.etc."xdg/xfce4/xfconf/xfce-perchannel-xml/${channel}.xml".text = ''
      <?xml version="1.0" encoding="UTF-8"?>
      <channel name="${channel}" version="1.0">
        <property name="${group}" type="empty">
          <property name="${name}" type="bool" value="${lib.boolToString value}"/>
        </property>
      </channel>
    '';
  };

  # why: nobody touches a test machine, and a desktop left alone turns its screen off, locks it or suspends the machine
  desktops = {
    cinnamon = {
      nixpkgsTest = "cinnamon";
      tools = x11Tools;
      machine = {
        imports = [
          (dconfDefaults {
            "org/cinnamon/desktop/session".idle-delay = lib.gvariant.mkUint32 0;
            "org/cinnamon/settings-daemon/plugins/power".sleep-display-ac = lib.gvariant.mkInt32 0;
          })
        ];
        services.displayManager.autoLogin = {
          enable = true;
          user = "alice";
        };
      };
    };
    cosmic = {
      nixpkgsTest = "cosmic-autologin";
      tools = pkgs: [ pkgs.lswt ];
      machine =
        { pkgs, ... }:
        {
          environment.cosmic.excludePackages = [ pkgs.cosmic-initial-setup ];
          environment.systemPackages =
            map (limit: pkgs.writeTextDir "share/cosmic/com.system76.CosmicIdle/v1/${limit}" "None")
              [
                "screen_off_time"
                "suspend_on_ac_time"
              ];
          # why: nixpkgs' test starts its own round of programs at the login
          systemd.user.units."app-cosmicTest@autostart.service".enable = false;
        };
    };
    gnome = {
      nixpkgsTest = "gnome";
      tools = _: [ ];
      machine = dconfDefaults {
        "org/gnome/desktop/session".idle-delay = lib.gvariant.mkUint32 0;
      };
    };
    plasma = {
      nixpkgsTest = "plasma6";
      tools = pkgs: [ pkgs.kdotool ];
      machine.environment.etc = {
        "xdg/kscreenlockerrc".text = ''
          [Daemon]
          Autolock=false
        '';
        "xdg/powerdevilrc".text = ''
          [AC][Display]
          DimDisplayWhenIdle=false
          TurnOffDisplayWhenIdle=false
        '';
      };
    };
    sway = {
      nixpkgsTest = "sway";
      tools = _: [ ];
      machine =
        { lib, ... }:
        {
          # why: nixpkgs' test driver and its sway test each give an aarch64 machine a screen, and a screenshot shows the one sway leaves empty
          options.virtualisation.qemu.options = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            apply =
              options:
              if lib.count (lib.hasInfix "virtio-gpu-pci") options > 1 then
                lib.remove "-device virtio-gpu-pci" options
              else
                options;
          };
        };
    };
    xfce = {
      nixpkgsTest = "xfce";
      tools = x11Tools;
      machine.imports = [
        (xfconfDefault "xfce4-power-manager" "xfce4-power-manager" "presentation-mode" true)
        (xfconfDefault "xfce4-screensaver" "saver" "enabled" false)
      ];
    };
  };

  machines = import ../systems.nix;
  guests = lib.intersectLists machines config.systems;

  # why: of GitHub's hosted runners only the x86_64 ones have /dev/kvm
  kvmInCi = [ "x86_64-linux" ];

  scriptHelper =
    file: python:
    python.buildPythonPackage {
      name = lib.removeSuffix ".py" (baseNameOf file);
      pyproject = false;
      dontUnpack = true;
      installPhase = ''
        install -Dm444 ${file} "$out/${python.python.sitePackages}/${baseNameOf file}"
      '';
    };

  usbPorts = cfg: {
    defaults.boot = lib.mkIf cfg.usb {
      kernelModules = [
        "dummy_hcd"
        "libcomposite"
      ];
      extraModprobeConfig = "options dummy_hcd num=8";
      # why: the kernel's drivers for some controllers ask them questions, and give up a device that does not answer
      kernelParams = [ "hid.ignore_special_drivers=1" ];
    };
    extraPythonPackages = python: lib.optional cfg.usb (scriptHelper ../vm/std_usb.py python);
    testScript = lib.mkIf cfg.usb (
      lib.mkForce (
        lib.mkOrder 600 ''
          import std_usb

          usb = std_usb.Ports(machine)
        ''
      )
    );
  };

  exactDurations.testScript = lib.mkForce (
    lib.mkOrder 100 ''
      import warnings

      # why: nixpkgs' test driver calls a bare number of seconds deprecated, and once it refuses one every test that has it fails at the same update
      warnings.filterwarnings("error", message=".*(a bare int/float as a duration|The 'secs' argument) is deprecated")
    ''
  );

  # why: nixpkgs' tests name programs of the guest through this argument, which is the package set of the host unless it is set
  guestPackages = cfg: { _module.args.pkgs = lib.mkForce cfg.pkgs; };

  runBy = host: emulated: {
    hostPkgs = lib.mkForce inputs.nixpkgs.legacyPackages.${host};
    requiredFeatures = lib.mkIf emulated { kvm = lib.mkForce false; };
  };

  plain =
    by: name: cfg:
    inputs.nixpkgs.lib.nixos.runTest {
      imports = [
        by
        cfg.test
        (guestPackages cfg)
        (usbPorts cfg)
        exactDurations
      ];
      inherit name;
      inherit (cfg) nodes;
      testScript = lib.mkForce cfg.testScript;
      node.pkgs = cfg.pkgs;
    };

  onDesktop =
    by: name: cfg: desktop:
    let
      inherit (desktops.${desktop}) nixpkgsTest tools;
      machine = desktops.${desktop}.machine or { };
    in
    cfg.pkgs.nixosTests.${nixpkgsTest}.extend {
      modules = [
        by
        cfg.test
        (guestPackages cfg)
        (usbPorts cfg)
        exactDurations
        {
          inherit (cfg) nodes;
          node.pkgs = lib.mkForce cfg.pkgs;
        }
        {
          name = lib.mkForce "${name}-${desktop}";
          nodes.machine = {
            imports = [ machine ];
            environment.systemPackages = tools cfg.pkgs;
            # why: the 1 GB a NixOS test machine has by default is all that Plasma alone takes, and a full one ends the test in a kernel panic
            virtualisation.memorySize = lib.mkDefault 2048;
          };
          extraPythonPackages = python: [ (scriptHelper ../vm/std_desktop.py python) ];
          skipTypeCheck = lib.mkOverride 90 false;
          testScript = lib.mkMerge [
            (lib.mkForce (
              lib.mkBefore (
                { nodes, ... }:
                let
                  user = nodes.machine.users.users.alice;
                in
                ''
                  import std_desktop

                  desktop = std_desktop.session(machine, "${desktop}", "${user.name}", ${toString user.uid})
                ''
              )
            ))
            (lib.mkForce cfg.testScript)
          ];
        }
      ];
    };

  render =
    host: everyOneEmulated:
    lib.concatMapAttrs (
      name: cfg:
      let
        by = runBy host (everyOneEmulated || cfg.emulate);
      in
      if cfg.desktops == [ ] then
        { ${name} = plain by name cfg; }
      else
        lib.listToAttrs (
          map (desktop: lib.nameValuePair "${name}-${desktop}" (onDesktop by name cfg desktop)) cfg.desktops
        )
    );

  forEveryGuest =
    host:
    lib.genAttrs guests (guest: withSystem guest ({ config, ... }: render host true config.std.vm));

  declared = lib.any (guest: withSystem guest ({ config, ... }: config.std.vm != { })) guests;
in
{
  _file = ./vm.nix;

  options.perSystem = flake-parts-lib.mkPerSystemOption (
    { pkgs, ... }:
    {
      options.std.vm = mkOption {
        default = { };
        description = ''
          NixOS tests: virtual machines the NixOS test driver boots and a script that uses them.
          `vm.<name>` is the test as CI runs it, and the check `vm-<name>` where CI runs it.
          `vmFor.<system>.<name>` is the same test with a guest of that system, on any machine and without KVM where there is none.
        '';
        type = types.lazyAttrsOf (
          types.submodule {
            options = {
              nodes = mkOption {
                type = types.lazyAttrsOf types.deferredModule;
                default = { };
                description = "The machines of the test, as in any NixOS test. On a desktop there is one, `machine`.";
              };
              testScript = mkOption {
                type = types.either types.str (types.functionTo types.str);
                description = "The test script, as in any NixOS test.";
              };
              desktops = mkOption {
                type = types.listOf (types.enum (lib.attrNames desktops));
                default = [ ];
                description = ''
                  The desktops to run the test on: one test for each, with the desktop's name at the end of its own.
                  Each is nixpkgs' own test of that desktop with the user it logs in, and `desktop` in the script is that user's session.
                '';
              };
              usb = mkOption {
                type = types.bool;
                default = false;
                description = ''
                  Whether `machine` has virtual USB ports, and `usb` in the script plugs a device of any vendor and product into one.
                  It proves the device rules of a package without the device.
                '';
              };
              emulate = mkOption {
                type = types.bool;
                default = false;
                description = ''
                  Whether CI also runs it where it has no KVM, on a processor QEMU emulates.
                  That is many times slower, so it is for a test that boots one machine and looks at a service, not for a desktop.
                '';
              };
              check = mkOption {
                type = types.bool;
                default = true;
                description = "Whether CI runs it. Off is for a test that needs the network, a device or hours, which a person starts by name.";
              };
              test = mkOption {
                type = types.deferredModule;
                default = { };
                description = "Every other option of a NixOS test, such as `enableOCR` or `globalTimeout`.";
              };
              pkgs = mkOption {
                type = types.raw;
                default = pkgs;
                defaultText = lib.literalExpression "pkgs";
                description = "The package set of the machines, and what `pkgs` means in `test`.";
              };
            };
          }
        );
      };
    }
  );

  config.perSystem =
    { config, system, ... }:
    let
      inCi = lib.filterAttrs (
        _: cfg: cfg.check && (cfg.emulate || lib.elem system kvmInCi)
      ) config.std.vm;
    in
    lib.mkIf (lib.elem system guests) {
      legacyPackages = lib.mkIf declared {
        vm = render system false config.std.vm;
        vmFor = forEveryGuest system;
      };
      checks = lib.mapAttrs' (name: lib.nameValuePair "vm-${name}") (render system false inCi);
    };

  config.flake.legacyPackages = lib.mkIf declared (
    lib.genAttrs (lib.subtractLists config.systems machines) (host: {
      vmFor = forEveryGuest host;
    })
  );
}
