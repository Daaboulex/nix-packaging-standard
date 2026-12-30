# flakeModules.base — the shared surface every packaging repo imports.
#
# Consumed by a repo with:
#   imports = [ inputs.std.flakeModules.base ];
#
# Provides, in the consumer's own module fixpoint (so each repo stays
# self-contained and reproducible against its own lock):
#   - the git-hooks lint/format gate (nixfmt, typos, rumdl with its
#     config, and the standard's own check-readme-sections script), the
#     formatter, and a dev shell — so repos carry no .rumdl.toml or linter scripts;
#   - every declared package aliased into `checks` (so `nix flake check` /
#     nix-fast-build actually BUILD the package — nix#13470);
#   - `std-conformance`: a hermetic check that the synced callers and
#     dotfiles byte-match this standard's canonicals;
#   - `std-update-json`: validates .github/update.json against the schema and
#     runs every check update.sh makes before it fetches (--check-config).
{
  inputs,
  lib,
  config,
  withSystem,
  ...
}:
let
  devShell =
    pkgs: config:
    (import ../lib.nix).mkDevShell { inherit pkgs config; } {
      packages = [
        pkgs.nil
      ]
      ++ lib.optionals config.std.secretspec.enable [
        pkgs.secretspec
        pkgs.age
      ];
    };
  buildsNothing = lib.subtractLists config.systems (import ../systems.nix);
  standard = import ./standard-checks.nix lib;
  moduleChecks = lib.concatMap (
    system:
    withSystem system (
      { config, ... }: lib.attrValues (builtins.removeAttrs config.checks [ "std-module-options" ])
    )
  ) config.systems;
in
{
  imports = [
    inputs.git-hooks.flakeModule
    ./detect.nix
    ./option-reference.nix
    ./secretspec.nix
    ./vm.nix
  ];

  flake.formatter = lib.genAttrs buildsNothing (
    system: withSystem system ({ config, ... }: config.formatter)
  );
  flake.devShells = lib.genAttrs buildsNothing (
    system: withSystem system ({ config, pkgs, ... }: { default = devShell pkgs config; })
  );

  perSystem =
    {
      config,
      pkgs,
      system,
      ...
    }:
    let
      src = inputs.self;

      updateJson =
        if builtins.pathExists (src + "/.github/update.json") then
          builtins.fromJSON (builtins.readFile (src + "/.github/update.json"))
        else
          { };
      isCustom = (updateJson.upstream.type or "") == "custom";
      isFirstParty = (updateJson.upstream.type or "") == "none";
      updateCaller = ".github/workflows/update.yml";

      hasOwnRuffConfig =
        builtins.pathExists (src + "/pyproject.toml")
        && lib.hasInfix "[tool.ruff" (builtins.readFile (src + "/pyproject.toml"));
      ruffConfigArg = lib.optionalString (!hasOwnRuffConfig) " --config ${../ruff.toml}";

      syncMap = lib.importJSON ../synced-files.json;
      synced = lib.mapAttrs (_: canon: ../. + "/${canon}") (
        builtins.removeAttrs (lib.filterAttrs (_: canon: canon != null) syncMap) (
          lib.optional isFirstParty updateCaller
        )
      );
      retired =
        builtins.attrNames (
          builtins.removeAttrs (lib.filterAttrs (_: canon: canon == null) syncMap) (
            lib.optional isCustom "scripts/update.sh"
          )
        )
        ++ lib.optional isFirstParty updateCaller;
      retiredReason =
        dst:
        if dst == updateCaller then
          "${dst} is an Update caller in a first-party repo: upstream type none gives Update nothing to follow, so every scheduled run only spends runner minutes; delete it"
        else if dst == "scripts/update-readme-options.sh" then
          "${dst} is a retired copy: docs/OPTIONS.md is written from the modules named under std.option-reference, by nix run .#std-write-option-reference; delete it"
        else
          "${dst} is a retired copy: the workflows run the standard's own script at the commit that defines them, so this file is never read; delete it";
      retiredPresent = builtins.filter (dst: builtins.pathExists (src + "/${dst}")) retired;

      refusing =
        name: passthru: errors:
        pkgs.runCommand name { inherit passthru; } (
          if errors == [ ] then
            ''touch "$out"''
          else
            lib.concatMapStringsSep "\n" (e: "echo ${lib.escapeShellArg "::error::${e}"}") errors + "\nexit 1\n"
        );

      ruleHeads = {
        "AGENTS.md" = ../heads/AGENTS.md;
        "CONTRIBUTING.md" = ../heads/CONTRIBUTING.md;
      };
      ruleFiles = {
        missing = builtins.filter (name: !builtins.pathExists (src + "/${name}")) (
          builtins.attrNames ruleHeads
        );
        stale = builtins.filter (
          name:
          builtins.pathExists (src + "/${name}")
          && !lib.hasPrefix (builtins.readFile ruleHeads.${name}) (builtins.readFile (src + "/${name}"))
        ) (builtins.attrNames ruleHeads);
        assistantOwn = builtins.filter (name: builtins.pathExists (src + "/${name}")) [ "CLAUDE.md" ];
      };
      ruleFileErrors =
        map (
          name:
          "${name} is missing: sync.sh writes the standard's heads/${name}; this repo's own rules go under its This project heading"
        ) ruleFiles.missing
        ++ map (
          name:
          "${name} does not begin with the standard's heads/${name}: sync.sh rewrites everything above the This project heading and keeps what is below it"
        ) ruleFiles.stale
        ++ map (
          name:
          "${name} is tracked at the top of the repo: the rules for people and assistants live in AGENTS.md and CONTRIBUTING.md, so move what it holds there and delete it"
        ) ruleFiles.assistantOwn;

      inherit (import ../lib.nix) releaseUrl;
      declaredStdUrl = ((import (src + "/flake.nix")).inputs.std or { }).url or "(no std input)";

      # Only alias a package into `checks` on systems it actually supports (its
      # own meta.platforms / badPlatforms). Without this, an x86_64-only package
      # in a repo that ALSO declares aarch64-linux aborts the aarch64 build with
      # "Refusing to evaluate ... not available on the requested hostPlatform".
      # True package-level `declared == built`: each package builds only where
      # its meta allows, so a repo may mix arch-portable and x86-only packages.
      buildable = lib.filterAttrs (_: p: lib.meta.availableOn pkgs.stdenv.hostPlatform p) config.packages;

      commitMessageHookConfig = pkgs.writeText "pre-commit-commit-msg.json" (
        builtins.toJSON (
          config.pre-commit.settings.rawConfig
          // {
            repos = map (
              repo: repo // { hooks = builtins.filter (hook: builtins.elem "commit-msg" hook.stages) repo.hooks; }
            ) config.pre-commit.settings.rawConfig.repos;
          }
        )
      );
    in
    {
      pre-commit.settings.hooks = lib.mkMerge [
        (import ./hooks.nix {
          inherit pkgs lib ruffConfigArg;
          hookTool = lib.getExe config.pre-commit.settings.package;
        })
        {
          std-hooks-current.before = lib.attrNames (
            lib.filterAttrs (
              name: hook: hook.enable && name != "std-hooks-current"
            ) config.pre-commit.settings.hooks
          );
        }
      ];
      apps = {
        std-check-commit-messages = {
          type = "app";
          program = lib.getExe (
            pkgs.writeShellApplication {
              name = "std-check-commit-messages";
              runtimeInputs = [
                pkgs.git
                config.pre-commit.settings.package
              ];
              text = ''
                PRE_COMMIT_HOME="$(git rev-parse --show-toplevel)/.devshell/pre-commit"
                PREK_HOME="$(git rev-parse --show-toplevel)/.devshell/prek"
                export PRE_COMMIT_HOME PREK_HOME
                set -- "$@" ${lib.getExe config.pre-commit.settings.package} run -c ${commitMessageHookConfig} --hook-stage commit-msg --commit-msg-filename
              ''
              + builtins.readFile ../scripts/check-commit-range.sh;
            }
          );
          meta.description = "Run the commit-message hook over every commit after the first argument up to the second, as CI does on a push";
        };
      };

      formatter = pkgs.writeShellScriptBin "treefmt" ''
        exec ${pkgs.nixfmt-tree}/bin/treefmt --no-cache "$@"
      '';

      # Self-contained dev state: shell-provided tools keep caches/homes in
      # the project's gitignored .devshell/, never $HOME. The pins run
      # BEFORE the hook install: inputsFrom would run git-hooks first and
      # the hook tool would write its cache into the home. Custom shells
      # are composed by the same mkDevShell.
      devShells.default = devShell pkgs config;

      checks =
        (lib.mapAttrs' (n: v: lib.nameValuePair "package-${n}" v) buildable)
        // standard {
          std-conformance =
            pkgs.runCommand "std-conformance" { passthru.required = builtins.attrNames synced; }
              (
                (lib.concatStringsSep "\n" (
                  lib.mapAttrsToList (dst: canon: ''
                    if ! diff -u ${canon} ${src + "/${dst}"}; then
                      echo "::error::${dst} drifted from the canonical nix-packaging-standard"
                      exit 1
                    fi
                    echo "ok  ${dst}"
                  '') synced
                ))
                + "\ntouch \"$out\"\n"
              );

          std-no-retired-copies = refusing "std-no-retired-copies" { present = retiredPresent; } (
            map retiredReason retiredPresent
          );

          std-rule-files = refusing "std-rule-files" { found = ruleFiles; } ruleFileErrors;

          std-follows-release =
            pkgs.runCommand "std-follows-release" { passthru.declared = declaredStdUrl; }
              (
                if declaredStdUrl == releaseUrl then
                  ''touch "$out"''
                else
                  ''
                    echo ${lib.escapeShellArg "::error::inputs.std.url is '${declaredStdUrl}'; it must be '${releaseUrl}', so the scheduled lock refresh moves this repository to each verified release instead of leaving it on the one it was pinned to"}
                    exit 1
                  ''
              );

          # Self-contained dev state: the baseline .gitignore must keep build
          # outputs and shell state out of the tree -- the dev shell writes tool
          # caches into .devshell/ by contract (lib.devStateHook), and a missing
          # ignore entry would let that state (or result symlinks) get committed.
          # Every dev shell this repo defines must run devStateHook before the
          # hook tool git-hooks is configured with, or the tool writes its cache
          # into the real home first. std-home-proof catches that only when the
          # write actually happens; this reads the composed hook, so a wrong
          # order is caught before it bites and without entering the shell at
          # all. The strings are compared in Nix and never written to the store,
          # so a hook that interpolates a large package does not drag it into
          # the check.
          std-devshell-order =
            let
              tool = config.pre-commit.settings.package;
              offending = lib.attrNames (
                lib.filterAttrs (
                  _: shell:
                  let
                    parts = lib.splitString (builtins.unsafeDiscardStringContext (lib.getExe tool)) (
                      shell.shellHook or ""
                    );
                  in
                  lib.length parts > 1 && !lib.hasInfix (import ../lib.nix).devStateHook (lib.head parts)
                ) config.devShells
              );
            in
            pkgs.runCommand "std-devshell-order" { passthru = { inherit offending; }; } (
              if offending == [ ] then
                ''touch "$out"''
              else
                lib.concatMapStringsSep "\n" (
                  name:
                  "echo ${lib.escapeShellArg "::error::devShell ${name} runs ${tool.name} before inputs.std.lib.devStateHook has pinned its home, so it writes the real home; compose it with inputs.std.lib.mkDevShell"}"
                ) offending
                + "\nexit 1\n"
            );

          std-devstate = pkgs.runCommand "std-devstate" { } ''
            gi=${src + "/.gitignore"}
            canon=${../.gitignore}
            [ -f "$gi" ] || { echo "::error::no .gitignore (fleet baseline required)"; exit 1; }
            miss=0
            while IFS= read -r entry; do
              case "$entry" in "# advisory"*) break ;; "" | "#"*) continue ;; esac
              grep -qxF "$entry" "$gi" || { echo "::error::.gitignore misses fleet-baseline entry: $entry"; miss=1; }
            done < "$canon"
            [ "$miss" = 0 ] || exit 1
            touch "$out"
          '';

          std-homestate = pkgs.runCommand "std-homestate" { nativeBuildInputs = [ pkgs.gnugrep ]; } ''
            hits=$(grep -rn 'home\.file\."\.' ${src} --include='*.nix' || true)
            if [ -n "$hits" ]; then
              echo "::error::a module declares a file in the home root; an app's state belongs in its XDG place"
              echo "$hits"
              echo "use xdg.configFile/xdg.dataFile, or the variable the app documents."
              echo "an upstream that hardcodes a home-root path is named in the README with the file and line that proves it."
              exit 1
            fi
            touch "$out"
          '';
          std-update-json =
            pkgs.runCommand "std-update-json"
              {
                nativeBuildInputs = [
                  pkgs.check-jsonschema
                  pkgs.jq
                ];
              }
              ''
                check-jsonschema --schemafile ${../update.schema.json} ${src}/.github/update.json
                cd ${src}
                GITHUB_OUTPUT=$(mktemp) bash ${../update.sh} --check-config
                touch "$out"
              '';

          std-nix-blocks-parse =
            pkgs.runCommand "std-nix-blocks-parse" { nativeBuildInputs = [ pkgs.nix ]; }
              ''
                cd ${src}
                bash ${../scripts/check-nix-blocks.sh}
                touch "$out"
              '';

          std-tool-caches = pkgs.runCommand "std-tool-caches" { nativeBuildInputs = [ pkgs.python3 ]; } ''
            cd ${src}
            python3 -I ${../scripts/check-tool-caches.py}
            touch "$out"
          '';

          std-meta-maintainers =
            let
              malformed = lib.concatLists (
                lib.mapAttrsToList (
                  pname: p:
                  lib.imap0 (
                    i: m:
                    if builtins.isAttrs m && m ? name then
                      null
                    else
                      "${pname}: meta.maintainers[${toString i}] must be an attrset carrying a 'name' attribute (nixpkgs maintainer shape), got ${builtins.typeOf m}"
                  ) (p.meta.maintainers or [ ])
                ) config.packages
              );
            in
            refusing "std-meta-maintainers" { } (lib.filter (e: e != null) malformed);

          std-nixpkgs-overlap =
            let
              stock = inputs.nixpkgs.legacyPackages.${system};
              names = lib.unique (
                lib.concatLists (
                  lib.mapAttrsToList (
                    attribute: p: lib.optional (attribute != "default") attribute ++ [ (lib.getName p) ]
                  ) config.packages
                )
              );
              inNixpkgs = name: stock ? ${name} && (builtins.tryEval (lib.isDerivation stock.${name})).value;
              stated = lib.attrNames (updateJson.alsoInNixpkgs or { });
              unstated = lib.filter inNixpkgs (lib.subtractLists stated names);
              unknown = lib.subtractLists names stated;
            in
            # why: a repo can state the field only once its pin knows it, so one release warns before the next refuses
            lib.foldr
              (
                name:
                lib.warn "nixpkgs packages ${name} too: say under alsoInNixpkgs in .github/update.json what this repo adds to it, or put the repo to rest"
              )
              (refusing "std-nixpkgs-overlap" { inherit unstated unknown; } (
                map (
                  name:
                  "alsoInNixpkgs in .github/update.json names ${name}, which is no package of this repo: delete the line"
                ) unknown
              ))
              unstated;

          std-module-options =
            let
              inherit (import ./module-options.nix) settable;
              own = lib.filter (
                option: lib.all (lib.hasPrefix (toString src + "/")) (map toString option.declarations)
              );
              checked = own (lib.concatMap (check: check.moduleOptions or [ ]) moduleChecks);
              documented = lib.concatMap (
                module:
                own (settable {
                  inherit lib pkgs module;
                  config = { };
                })
              ) (lib.attrValues config.std.option-reference);
              names = options: lib.unique (map (option: option.name) options);
              off = lib.subtractLists (names (lib.filter (option: !option.off) checked)) (
                names (checked ++ documented)
              );
            in
            refusing "std-module-options" { inherit off; } (
              map (
                name:
                "${name} is off in every module check, so nothing evaluates what it does: set it in the config of a nixosModuleCheck or homeModuleCheck"
              ) off
            );

          std-no-fail-open =
            let
              inherit (import ../lib.nix) failOpenPatterns failOpenScan;
              scan = failOpenScan { inherit lib src; };
            in
            pkgs.runCommand "std-no-fail-open" { } ''
              bad=0
              ${lib.concatMapStringsSep "\n" scan failOpenPatterns}
              bash ${../scripts/check-in-place-edits.sh} ${src} || bad=1
              [ "$bad" = 0 ] || exit 1
              echo "ok: no fail-open shell shapes"
              touch "$out"
            '';

          std-no-deprecated-system = pkgs.runCommand "std-no-deprecated-system" { } ''
            if grep -rnE '\b(final|prev|pkgs|stdenv)\.system\b|inherit[[:space:]]*\((final|prev|pkgs|stdenv)\)[[:space:]]*system\b' ${src} --include='*.nix'; then
              echo "::error::deprecated 'system' read above -- use stdenv.hostPlatform.system (nixpkgs aliases.nix warnAlias, 25.11+)"
              exit 1
            fi
            touch "$out"
          '';

          std-no-host-profile =
            pkgs.runCommand "std-no-host-profile" { nativeBuildInputs = [ pkgs.gnugrep ]; }
              ''
                hits=$(grep -rnE '/run/current-system|/etc/profiles/per-user|/nix/var/nix/profiles|\.nix-profile' ${src} --include='*.nix' --include='*.sh' || true)
                if [ -n "$hits" ]; then
                  echo "::error::a package reads the host's profile instead of pinning what it needs"
                  echo "$hits"
                  echo "name the dependency in the derivation and refer to it by store path."
                  echo "a profile holds whatever that machine has installed: the program can be a different version, or absent, and nothing reports it at runtime."
                  exit 1
                fi
                touch "$out"
              '';

          std-temporary-fixes =
            let
              fixes = lib.optionals (builtins.pathExists (src + "/overlays")) (
                lib.filter (lib.hasSuffix ".nix") (builtins.attrNames (builtins.readDir (src + "/overlays")))
              );
              unit = name: [ "overlays/${name}" ] ++ (import (src + "/overlays/${name}")).meta.owns or [ ];
              dated = name: (import (src + "/overlays/${name}")).meta ? added;
            in
            pkgs.runCommand "std-temporary-fixes" { } ''
              cd ${src}
              bad=0
              ${lib.concatMapStrings (name: ''
                find . -type f -printf '%P\0' | bash ${../scripts/check-fix-unit.sh} ${lib.escapeShellArgs (unit name)} || bad=1
                ${lib.optionalString (dated name) ''
                  echo "overlays/${name}: meta.added is not read any more: a fix's age is the date git first records the file; delete the field"
                  bad=1
                ''}
              '') fixes}
              [ "$bad" = 0 ] || exit 1
              touch "$out"
            '';
        };
    };
}
