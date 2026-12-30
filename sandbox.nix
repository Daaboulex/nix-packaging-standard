jailNix:
let
  passedWhenSet = [
    "GTK_THEME"
    "LANG"
    "LANGUAGE"
    "LC_ALL"
    "TZ"
    "XCURSOR_SIZE"
    "XCURSOR_THEME"
    "XDG_CURRENT_DESKTOP"
  ];

  # why: jail.nix's own base stops the wrapper when LANG or TERM is not set, as in a program started from a menu
  emptyHome =
    pkgs: combinators:
    with combinators;
    [
      (unsafe-add-raw-args ''--proc /proc --dev /dev --tmpfs /tmp --tmpfs "$HOME" --clearenv'')
      (fwd-env "HOME")
      (add-pkg-deps [ pkgs.coreutils ])
      bind-nix-store-runtime-closure
      # why: jail.nix's gui reads these two without asking whether they are set
      (add-runtime ''
        export XDG_SESSION_TYPE="''${XDG_SESSION_TYPE:-wayland}" XDG_DATA_DIRS="''${XDG_DATA_DIRS:-}"
        if [ -e "''${LOCALE_ARCHIVE:-}" ]; then
          locale_archive=$(readlink -f "$LOCALE_ARCHIVE")
          RUNTIME_ARGS+=(--ro-bind "$locale_archive" "$locale_archive" --setenv LOCALE_ARCHIVE "$locale_archive")
        fi
      '')
    ]
    ++ map try-fwd-env passedWhenSet;

  jail =
    {
      pkgs,
      basePermissions ? emptyHome pkgs,
    }:
    jailNix.extend {
      inherit pkgs basePermissions;
      additionalCombinators =
        combinators: with combinators; {
          # why: jail.nix's gpu finds PCI graphics only, and an ARM board has none
          graphics = compose [
            (add-runtime ''
              for node in /dev/dri /dev/nvidiactl /dev/nvidia-modeset /dev/nvidia-uvm /dev/nvidia-uvm-tools /dev/nvidia[0-9]*; do
                RUNTIME_ARGS+=(--dev-bind-try "$node" "$node")
              done
            '')
            (try-readonly "/sys/dev/char")
            (try-readonly "/sys/devices")
            (runtime-deep-ro-bind "/run/opengl-driver")
            (runtime-deep-ro-bind "/run/opengl-driver-32")
          ];

          session-bus =
            rules:
            compose [
              (add-runtime ''
                if [ ! -S "''${XDG_RUNTIME_DIR:?XDG_RUNTIME_DIR is not set, so there is no session to attach to}/bus" ]; then
                  echo "$0: there is no session bus at $XDG_RUNTIME_DIR/bus" >&2
                  exit 1
                fi
                export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
              '')
              # why: the cleanup jail.nix adds with dbus fails when the filter never started, and leaves its folder when the filter is already gone
              (add-cleanup ''
                if [ -n "''${PROXIED_DBUS_SOCKET_DIR-}" ]; then
                  rm -rf "$PROXIED_DBUS_SOCKET_DIR"
                fi
                if [ -z "''${PROXY_PID-}" ]; then
                  return
                fi
              '')
              (dbus rules)
            ];
        };
    };
in
{
  inherit jail;

  sandboxed =
    {
      pkgs,
      package,
      permissions,
      program ? package.meta.mainProgram or (pkgs.lib.getName package),
    }:
    let
      outside = "${package}/bin/${program}";
    in
    pkgs.runCommand package.name
      {
        pname = pkgs.lib.getName package;
        version = pkgs.lib.getVersion package;
        passthru = package.passthru or { } // {
          unconfined = package;
        };
        meta = package.meta or { } // {
          mainProgram = program;
        };
      }
      ''
        if [ ! -x ${outside} ]; then
          echo "::error::${package.name} has no program bin/${program} to confine; name it with meta.mainProgram or program"
          exit 1
        fi
        mkdir -p "$out/bin"
        ln -s ${pkgs.lib.getExe (jail { inherit pkgs; } program outside permissions)} "$out/bin/${program}"
        if [ -d ${package}/share ]; then
          cp -rs --no-preserve=mode ${package}/share "$out/share"
        fi
        for entries in share/applications share/dbus-1/services share/systemd/user; do
          if [ -d "$out/$entries" ]; then
            while IFS= read -r -d "" entry; do
              sed -i "s|${outside}|$out/bin/${program}|g" "$entry"
              if grep -F ${package}/bin/ "$entry"; then
                echo "::error::$entry starts a program of ${package.name} outside the sandbox"
                exit 1
              fi
            done < <(find "$out/$entries" -type l -print0)
          fi
        done
      '';
}
