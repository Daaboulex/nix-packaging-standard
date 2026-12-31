{
  description = "Nix Packaging Standard — shared flake-parts modules + canonical CI/update tooling for the *-nix packaging repos";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-parts.url = "github:hercules-ci/flake-parts";
    git-hooks = {
      url = "github:cachix/git-hooks.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    jail-nix.url = "git+https://git.sr.ht/~alexdavid/jail.nix";
  };

  outputs =
    inputs@{ flake-parts, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = import ./systems.nix;

      # The shared contract consumed by every packaging repo via
      #   imports = [ inputs.std.flakeModules.base ];
      # `base` is the proven, fleet-wide surface.
      flake.flakeModules.base = ./flake-modules/base.nix;

      # Helper functions consumed as inputs.std.lib.*. Module repos add a
      # module-instantiation check with nixosModuleCheck / homeModuleCheck.
      # Added as repos need them, never speculatively.
      flake.lib = import ./lib.nix // import ./sandbox.nix inputs.jail-nix.lib;

      imports = [
        inputs.git-hooks.flakeModule
        ./flake-modules/detect.nix
        ./flake-modules/vm.nix
      ];

      perSystem =
        {
          config,
          lib,
          pkgs,
          system,
          ...
        }:
        let
          actionlintIgnore = ''property "workflow_(repository|sha)" is not defined in object type'';
          baseOn = fixture: systems: baseOnWith fixture systems { };
          baseOnWith =
            fixture: systems: extra:
            (flakeOn fixture systems extra).checks;
          flakeOn =
            fixture: systems: extra:
            inputs.flake-parts.lib.mkFlake
              {
                inputs = inputs // {
                  self = {
                    outPath = fixture;
                    inherit inputs;
                  };
                };
              }
              {
                inherit systems;
                imports = [
                  ./flake-modules/base.nix
                  extra
                ];
              };
        in
        {
          std.detect.shell = {
            mode = "gate";
            paths = [ "." ];
          };
          std.detect.workflows = {
            mode = "gate";
            paths = [
              ".github/workflows"
              "callers"
            ];
          };

          std.vm = import ./tests/vm {
            inherit pkgs;
            inherit (inputs.self.lib) sandboxed;
          };

          pre-commit.settings.hooks = lib.mkMerge [
            (
              (import ./flake-modules/hooks.nix {
                inherit pkgs lib;
                ruffConfigArg = " --config ${./ruff.toml}";
                hookTool = lib.getExe config.pre-commit.settings.package;
              })
              // {
                check-readme-sections.enable = false;
                shellcheck = {
                  enable = true;
                  files = "\\.sh$";
                };
                actionlint = {
                  enable = true;
                  files = "^(\\.github/workflows|callers)/";
                  entry = lib.mkForce "${pkgs.actionlint}/bin/actionlint -ignore ${lib.escapeShellArg actionlintIgnore}";
                };
              }
            )
            {
              std-hooks-current.before = lib.attrNames (
                lib.filterAttrs (
                  name: hook: hook.enable && name != "std-hooks-current"
                ) config.pre-commit.settings.hooks
              );
            }
          ];

          checks.std-vm-tests-run-where-they-can =
            let
              needsKvm = lib.mapAttrs (_: test: test.config.requiredFeatures.kvm);
              found = {
                inCi = lib.genAttrs (import ./systems.nix) (
                  machine:
                  needsKvm (lib.filterAttrs (name: _: lib.hasPrefix "vm-" name) inputs.self.checks.${machine})
                );
                byName = needsKvm inputs.self.legacyPackages.${system}.vm;
                forAnotherSystem = lib.genAttrs (import ./systems.nix) (
                  guest: needsKvm inputs.self.legacyPackages.${system}.vmFor.${guest}
                );
              };
              tests = {
                sandbox = false;
                sandboxed-window-sway = true;
                service = false;
                session-cinnamon = true;
                session-cosmic = true;
                session-gnome = true;
                session-plasma = true;
                session-sway = true;
                session-xfce = true;
                usb = false;
              };
              expected = {
                inCi = {
                  x86_64-linux = lib.mapAttrs' (name: lib.nameValuePair "vm-${name}") tests;
                  aarch64-linux = {
                    vm-sandbox = false;
                    vm-service = false;
                    vm-usb = false;
                  };
                };
                byName = tests;
                forAnotherSystem = lib.genAttrs (import ./systems.nix) (_: lib.mapAttrs (_: _: false) tests);
              };
            in
            pkgs.runCommand "std-vm-tests-run-where-they-can"
              {
                found = builtins.toJSON found;
                expected = builtins.toJSON expected;
              }
              ''
                if [ "$found" != "$expected" ]; then
                  echo "each test in a virtual machine, and whether it needs KVM:"
                  echo "  found    $found"
                  echo "  expected $expected"
                  exit 1
                fi
                touch "$out"
              '';

          checks.std-vm-guests-are-of-the-system-asked-for =
            let
              guestOf = test: test.config.nodes.machine.nixpkgs.hostPlatform.system;
              found = lib.genAttrs (import ./systems.nix) (
                guest:
                lib.filterAttrs (_: is: is != guest) (
                  lib.mapAttrs (_: guestOf) inputs.self.legacyPackages.${system}.vmFor.${guest}
                )
              );
            in
            pkgs.runCommand "std-vm-guests-are-of-the-system-asked-for"
              {
                found = builtins.toJSON found;
                expected = builtins.toJSON (lib.genAttrs (import ./systems.nix) (_: { }));
              }
              ''
                if [ "$found" != "$expected" ]; then
                  echo "machines asked for under vmFor.<system> that are of another system: $found"
                  exit 1
                fi
                touch "$out"
              '';

          checks.std-vm-guests-are-the-same-from-any-machine =
            let
              guestFrom =
                host: name:
                builtins.unsafeDiscardStringContext
                  inputs.self.legacyPackages.${host}.vmFor.${system}.${name}.config.nodes.machine.system.build.toplevel.drvPath;
              found = lib.genAttrs (lib.remove system (import ./systems.nix)) (
                host:
                lib.filter (name: guestFrom host name != guestFrom system name) (
                  lib.attrNames inputs.self.legacyPackages.${system}.vmFor.${system}
                )
              );
            in
            pkgs.runCommand "std-vm-guests-are-the-same-from-any-machine"
              {
                found = builtins.toJSON found;
                expected = builtins.toJSON (lib.mapAttrs (_: _: [ ]) found);
              }
              ''
                if [ "$found" != "$expected" ]; then
                  echo "${system} guests that change with the machine that runs the test, so they hold programs of that machine: $found"
                  exit 1
                fi
                touch "$out"
              '';

          checks.std-vm-desktops-have-one-screen =
            let
              screens =
                test:
                lib.length (
                  lib.filter (lib.hasInfix "virtio-gpu-pci") test.config.nodes.machine.virtualisation.qemu.options
                );
              found = lib.genAttrs (import ./systems.nix) (
                guest:
                lib.filterAttrs (_: count: count > 1) (
                  lib.mapAttrs (_: screens) inputs.self.legacyPackages.${system}.vmFor.${guest}
                )
              );
            in
            pkgs.runCommand "std-vm-desktops-have-one-screen"
              {
                found = builtins.toJSON found;
                expected = builtins.toJSON (lib.genAttrs (import ./systems.nix) (_: { }));
              }
              ''
                if [ "$found" != "$expected" ]; then
                  echo "machines with more than one screen, where a screenshot can show the empty one: $found"
                  exit 1
                fi
                touch "$out"
              '';

          checks.std-actionlint-ignore-still-needed =
            pkgs.runCommand "std-actionlint-ignore-still-needed"
              {
                nativeBuildInputs = [ pkgs.actionlint ];
                probe = ./.github/workflows/package-ci.yml;
              }
              ''
                if actionlint "$probe" >lint.txt 2>&1; then
                  echo "actionlint ${pkgs.actionlint.version} accepts job.workflow_repository and job.workflow_sha; delete actionlintIgnore and its -ignore from flake.nix"
                  exit 1
                fi
                if ! grep -q 'property "workflow_sha" is not defined' lint.txt; then
                  cat lint.txt
                  echo "actionlint rejects the probe for a reason other than the one the ignore covers"
                  exit 1
                fi
                if ! actionlint -ignore ${lib.escapeShellArg actionlintIgnore} "$probe"; then
                  echo "the ignore no longer silences the job.workflow_* finding; its message changed"
                  exit 1
                fi
                touch "$out"
              '';

          checks.std-every-job-has-a-timeout =
            pkgs.runCommand "std-every-job-has-a-timeout"
              {
                nativeBuildInputs = [ pkgs.yq-go ];
                workflows = lib.filesystem.listFilesRecursive ./.github/workflows;
              }
              ''
                unbounded() { yq -r '.jobs | to_entries | map(select(.value["timeout-minutes"] == null and .value.uses == null)) | .[].key' "$1"; }
                bad=0
                for w in $workflows; do
                  missing=$(unbounded "$w")
                  if [ -n "$missing" ]; then
                    echo "  FAIL ''${w#*-}: job(s) with no timeout-minutes, so a hung step runs for six hours: $missing"
                    bad=1
                  fi
                done
                printf 'jobs:\n  bounded:\n    timeout-minutes: 5\n  open:\n    runs-on: x\n  called:\n    uses: ./x.yml\n' > twin.yml
                if [ "$(unbounded twin.yml)" != open ]; then
                  echo "  FAIL the check does not name the unbounded job of its twin, so it proves nothing"
                  bad=1
                fi
                [ "$bad" = 0 ] || exit 1
                touch "$out"
              '';

          checks.std-closing-job-survives-a-skip =
            pkgs.runCommand "std-closing-job-survives-a-skip"
              {
                nativeBuildInputs = [ pkgs.yq-go ];
                workflows = [
                  ./.github/workflows/package-update.yml
                  ./.github/workflows/package-maintenance.yml
                ];
              }
              ''
                skippable() {
                  yq -r '.jobs | to_entries
                    | map(select((.value.steps // []) | map(.name // "") | any_c(test("^Close the .* issues"))))
                    | map(select((.value.needs // []) | length > 0))
                    | map(select((.value.if // "") | (contains("always()") or contains("!cancelled()")) | not))
                    | .[].key' "$1"
                }
                bad=0
                for w in $workflows; do
                  open=$(skippable "$w")
                  if [ -n "$open" ]; then
                    echo "  FAIL ''${w#*-}: job(s) that close a failure issue but are skipped with a job they need, so a run with nothing to build leaves the issue open: $open"
                    bad=1
                  fi
                done
                printf 'jobs:\n  kept:\n    needs: [build]\n    if: always() && needs.build.result != %s\n    steps:\n      - name: Close the failure issues this run resolves\n  held:\n    needs: [build]\n    if: "!cancelled() && needs.build.result != %s"\n    steps:\n      - name: Close the failure issues this run resolves\n  dropped:\n    needs: [build]\n    steps:\n      - name: Close the failure issues this run resolves\n' "'failure'" "'failure'" > twin.yml
                if [ "$(skippable twin.yml)" != dropped ]; then
                  echo "  FAIL the check does not name the skippable job of its twin, so it proves nothing"
                  bad=1
                fi
                [ "$bad" = 0 ] || exit 1
                touch "$out"
              '';

          checks.std-base-fixtures =
            let
              current = (baseOn ./tests/fixtures/consumer-current [ system ]).${system};
              stale = (baseOn ./tests/fixtures/consumer-stale [ system ]).${system};
              custom = (baseOn ./tests/fixtures/consumer-custom [ system ]).${system};
              firstParty = (baseOn ./tests/fixtures/consumer-firstparty [ system ]).${system};
              updateCaller = ".github/workflows/update.yml";
              everySwitch = baseOnWith ./tests/fixtures/option-reference/control (import ./systems.nix) {
                perSystem.std = {
                  option-reference."Demo module" = ./tests/fixtures/option-reference/control/module.nix;
                  secretspec.enable = true;
                  detect.shell = {
                    mode = "gate";
                    paths = [ "." ];
                  };
                };
              };
              packagesOn =
                fixture:
                (baseOnWith fixture [ system ] {
                  perSystem.packages = {
                    default = pkgs.hello;
                    greeter = pkgs.hello;
                    made-here = pkgs.writeText "made-here" "";
                  };
                }).${system}.std-nixpkgs-overlap;
              moduleOptions = ./tests/fixtures/module-options;
              optionsOffIn =
                source: extra:
                (baseOnWith source [ system ] { perSystem = extra; }).${system}.std-module-options.off;
              optionsOff = optionsOffIn moduleOptions;
              demoCheck =
                demo:
                (import ./lib.nix).nixosModuleCheck {
                  inherit (inputs) nixpkgs;
                  inherit system;
                  module = moduleOptions + "/module.nix";
                  config = { inherit demo; };
                };
              commitMessageApp =
                extra:
                (flakeOn ./tests/fixtures/consumer-current [ system ] extra)
                .apps.${system}.std-check-commit-messages.program;
              standardHooks = import ./flake-modules/hooks.nix {
                inherit pkgs lib;
                ruffConfigArg = "";
                hookTool = lib.getExe config.pre-commit.settings.package;
              };
              commitMessageAppWithout =
                hooks:
                commitMessageApp {
                  perSystem.pre-commit.settings.hooks = lib.mapAttrs (_: _: { enable = lib.mkForce false; }) hooks;
                };
              shellOrder =
                compose:
                (flakeOn ./tests/fixtures/consumer-current [ system ] {
                  perSystem =
                    { config, pkgs, ... }:
                    {
                      devShells.composed = pkgs.mkShell {
                        shellHook = compose (import ./lib.nix).devStateHook config.pre-commit.installationScript;
                      };
                    };
                }).checks.${system}.std-devshell-order.offending;
              expect =
                what: got: want:
                if got == want then null else "${what}: got ${builtins.toJSON got}, want ${builtins.toJSON want}";
              failures = lib.filter (x: x != null) [
                (expect "a consumer on the release branch is declared as one" current.std-follows-release.declared
                  (import ./lib.nix).releaseUrl
                )
                (expect "a consumer pinned to a tag is declared as that tag" stale.std-follows-release.declared
                  "github:Daaboulex/nix-packaging-standard?ref=v2.42.0"
                )
                (expect "a consumer carrying no retired copy has none" current.std-no-retired-copies.present [ ])
                (expect "a consumer carrying retired copies has each one named" stale.std-no-retired-copies.present
                  [
                    "scripts/heal-overlays.sh"
                    "scripts/update.sh"
                  ]
                )
                (expect "a custom updater's own scripts/update.sh is not a retired copy"
                  custom.std-no-retired-copies.present
                  [ ]
                )
                (expect "a consumer with an upstream must carry the Update caller"
                  (lib.elem updateCaller current.std-conformance.required)
                  true
                )
                (expect "a first-party consumer is not asked for the Update caller"
                  (lib.elem updateCaller firstParty.std-conformance.required)
                  false
                )
                (expect "a first-party consumer carrying the Update caller has it named"
                  firstParty.std-no-retired-copies.present
                  [ updateCaller ]
                )
                (expect "a consumer must carry the task form"
                  (lib.elem ".github/ISSUE_TEMPLATE/task.yml" current.std-conformance.required)
                  true
                )
                (expect "a consumer carrying both rule files with the standard's head has nothing named"
                  current.std-rule-files.found
                  {
                    missing = [ ];
                    stale = [ ];
                    assistantOwn = [ ];
                  }
                )
                (expect "a missing rule file, one with another head and a tracked CLAUDE.md are each named"
                  stale.std-rule-files.found
                  {
                    missing = [ "CONTRIBUTING.md" ];
                    stale = [ "AGENTS.md" ];
                    assistantOwn = [ "CLAUDE.md" ];
                  }
                )
                (expect "a consumer has the same checks of the standard on every system it lists" (lib.unique (
                  lib.mapAttrsToList (_: lib.attrNames) everySwitch
                )) [ (lib.attrNames everySwitch.${system}) ])
                (expect "among them the ones that read only its tree" (lib.filter
                  (name: !everySwitch.${system} ? ${name})
                  [
                    "pre-commit"
                    "std-detect-shell"
                    "std-option-reference"
                    "std-secretspec"
                  ]
                ) [ ])
                (expect "a package nixpkgs has too is named by its own name, once"
                  (packagesOn ./tests/fixtures/consumer-current).unstated
                  [ "hello" ]
                )
                (expect "and no more once the repo says what it adds"
                  (packagesOn ./tests/fixtures/update-json/overlap).unstated
                  [ ]
                )
                (expect "a reason for a package the repo does not have is named"
                  (packagesOn ./tests/fixtures/update-json/overlap).unknown
                  [ "figlet" ]
                )
                (expect
                  "an option that stays off in every module check is named, whichever check turns the others on"
                  (optionsOff {
                    checks.first = demoCheck { enable = true; };
                    checks.second = demoCheck { greeting = "hello"; };
                  })
                  [ "demo.settings.extra" ]
                )
                (expect "an option another flake's module declares is not asked for" (optionsOffIn
                  ./tests/fixtures/consumer-current
                  { checks.first = demoCheck { enable = true; }; }
                ) [ ])
                (expect "a module checked on one system counts on the others" (lib.mapAttrs
                  (_: checks: checks.std-module-options.off)
                  (
                    baseOnWith moduleOptions (import ./systems.nix) {
                      perSystem =
                        { system, ... }:
                        {
                          std.option-reference.Demo = moduleOptions + "/module.nix";
                          checks = lib.optionalAttrs (system == "x86_64-linux") {
                            first = demoCheck {
                              enable = true;
                              greeting = "hello";
                              settings.extra = [ "one" ];
                            };
                          };
                        };
                    }
                  )
                ) (lib.genAttrs (import ./systems.nix) (_: [ ])))
                (expect "a module that is documented and never checked has every option off by default named"
                  (optionsOff { std.option-reference.Demo = moduleOptions + "/module.nix"; })
                  [
                    "demo.enable"
                    "demo.greeting"
                    "demo.level"
                    "demo.people"
                    "demo.settings"
                    "demo.settings.extra"
                  ]
                )
                (expect "a consumer that switches no detection on gets none" (current ? std-detect-shell) false)
                (expect "a consumer that names no module gets no option reference check" (
                  current ? std-option-reference
                ) false)
                (expect "the commit-message app is the same with every hook of another stage off" (
                  commitMessageApp { } == commitMessageAppWithout (
                    lib.filterAttrs (_: hook: !(lib.elem "commit-msg" (hook.stages or [ ]))) standardHooks
                  )
                ) true)
                (expect "and changes with its own stage's hooks off too, so it still runs them" (
                  commitMessageApp { } == commitMessageAppWithout standardHooks
                ) false)
                (expect "a dev shell that pins before the hook tool runs is not named" (shellOrder (
                  pins: install: pins + install
                )) [ ])
                (expect "a dev shell that runs the hook tool before the pins is named" (shellOrder (
                  pins: install: install + pins
                )) [ "composed" ])
              ];
            in
            pkgs.runCommand "std-base-fixtures" { } (
              if failures == [ ] then
                ''touch "$out"''
              else
                lib.concatMapStringsSep "\n" (f: "echo ${lib.escapeShellArg f}") failures + "\nexit 1\n"
            );

          checks.std-temporary-fixes-fixtures =
            let
              on = fixture: (baseOn fixture [ system ]).${system}.std-temporary-fixes;
            in
            pkgs.runCommand "std-temporary-fixes-fixtures"
              {
                owned = on ./tests/fixtures/consumer-fix-owns;
                named = pkgs.testers.testBuildFailure (on ./tests/fixtures/consumer-fix-named);
              }
              ''
                if ! grep -qF 'docs/notes.md:3: names overlays/linked.nix' "$named/testBuildFailure.log"; then
                  echo "  FAIL a doc naming a fix failed std-temporary-fixes for another reason:"
                  cat "$named/testBuildFailure.log"
                  exit 1
                fi
                touch "$out"
              '';

          checks.std-detect-fixtures =
            let
              shellPlanted = pkgs.writeTextDir "planted.bash" ''
                #!/usr/bin/env bash
                target=$1
                rm -rf $target/cache
              '';
              shellControl = pkgs.writeTextDir "control.bash" ''
                #!/usr/bin/env bash
                target=$1
                rm -rf -- "''${target:?}/cache"
              '';
              shellBoth = pkgs.runCommand "planted-and-control" { } ''
                mkdir "$out"
                cp ${shellPlanted}/planted.bash ${shellControl}/control.bash "$out/"
              '';
              fixture = name: case: ./tests/fixtures/detect + "/${name}/${case}";
              on =
                source: name: settings:
                (baseOnWith "${source}" [ system ] {
                  perSystem.std.detect.${name} = settings;
                }).${system}."std-detect-${name}";
              fails = pkgs.testers.testBuildFailure;
              here = mode: {
                inherit mode;
                paths = [ "." ];
              };
              copies = mode: here mode // { minimumTokens = 50; };
              cppcheck = mode: here mode // { checks = [ "warning" ]; };
              baselined = here "gate" // {
                baseline = ".std/baseline/basedpyright.json";
              };
              covered =
                mode: floor:
                here mode
                // {
                  inherit floor;
                  python = pkgs.python3.withPackages (ps: [
                    ps.pytest
                    ps.coverage
                  ]);
                };
              refused = say: drv: has: {
                inherit say has;
                file = "${fails drv}/testBuildFailure.log";
              };
              reported = say: drv: has: {
                inherit say has;
                file = "${drv}/report";
              };
              clean = say: drv: {
                inherit say;
                file = "${drv}/report";
              };
              cases = [
                (refused "shell: a planted unquoted expansion fails the gate" (on shellPlanted "shell" (
                  here "gate"
                )) "SC2086")
                (reported "shell: the same defect passes in report mode and is kept" (on shellPlanted "shell" (
                  here "report"
                )) "SC2086")
                (clean "shell: a clean script passes the gate" (on shellControl "shell" (here "gate")))
                (refused "a detection switched on over no file of its language fails" (on pkgs.emptyDirectory
                  "shell"
                  (here "gate")
                ) "hold no .sh, .bash file")
                (refused "a path the repository lacks fails even in report mode" (on shellControl "shell" {
                  mode = "report";
                  paths = [ "absent" ];
                }) "does not exist")
                (clean "an excluded file is not read" (
                  on shellBoth "shell" (here "gate" // { exclude = [ "planted.bash" ]; })
                ))
                (refused "workflows: a checkout that leaves its token on the disk fails the gate" (on
                  (fixture "workflows" "planted")
                  "workflows"
                  (here "gate")
                ) "artipacked")
                (reported "workflows: the same checkout is kept in report mode" (on (fixture "workflows" "planted")
                  "workflows"
                  (here "report")
                ) "artipacked")
                (refused "workflows: a file that is no workflow fails even in report mode" (on
                  (fixture "workflows" "broken")
                  "workflows"
                  (here "report")
                ) "failed to load")
                (clean
                  "workflows: a pinned action, a job with its own rights and a call to the standard's release branch pass the gate"
                  (on (fixture "workflows" "control") "workflows" (here "gate"))
                )
                (refused "duplicates-cpp: a copy with renamed names and values fails the gate" (on
                  (fixture "duplicates-cpp" "planted")
                  "duplicates-cpp"
                  (copies "gate")
                ) "Found a")
                (reported "duplicates-cpp: the same copy is kept in report mode" (on
                  (fixture "duplicates-cpp" "planted")
                  "duplicates-cpp"
                  (copies "report")
                ) "Found a")
                (clean "duplicates-cpp: unrelated files pass the gate" (
                  on (fixture "duplicates-cpp" "control") "duplicates-cpp" (copies "gate")
                ))
                (refused "duplicates-python: an exact copy fails the gate" (on
                  (fixture "duplicates-python" "planted")
                  "duplicates-python"
                  (copies "gate")
                ) "Found a")
                (clean "duplicates-python: unrelated files pass the gate" (
                  on (fixture "duplicates-python" "control") "duplicates-python" (copies "gate")
                ))
                (refused "dead-python: a function nothing calls fails the gate" (on
                  (fixture "dead-python" "planted")
                  "dead-python"
                  (here "gate")
                ) "unused function 'never_called'")
                (clean "dead-python: code that is all used passes the gate" (
                  on (fixture "dead-python" "control") "dead-python" (here "gate")
                ))
                (refused "analysis-cpp: a null dereference fails the gate" (on (fixture "analysis-cpp" "planted")
                  "analysis-cpp"
                  (cppcheck "gate")
                ) "Null pointer dereference")
                (clean "analysis-cpp: the same finding in the suppressions list passes the gate" (
                  on (fixture "analysis-cpp" "suppressed") "analysis-cpp" (
                    cppcheck "gate" // { suppressions = ".std/baseline/cppcheck.txt"; }
                  )
                ))
                (refused "analysis-cpp: a suppressions list the repository lacks fails" (on
                  (fixture "analysis-cpp" "planted")
                  "analysis-cpp"
                  (cppcheck "report" // { suppressions = ".std/baseline/cppcheck.txt"; })
                ) "does not exist")
                (clean "analysis-cpp: clean code passes the gate" (
                  on (fixture "analysis-cpp" "control") "analysis-cpp" (cppcheck "gate")
                ))
                (refused "types-python: a wrong return type fails the gate" (on (fixture "types-python" "planted")
                  "types-python"
                  (here "gate")
                ) "reportReturnType")
                (clean "types-python: correct types pass the gate" (
                  on (fixture "types-python" "control") "types-python" (here "gate")
                ))
                (clean "types-python: an error in the baseline passes the gate" (
                  on (fixture "types-python" "baselined") "types-python" baselined
                ))
                (refused "types-python: a new error beside the baseline fails the gate" (on
                  (fixture "types-python" "grown")
                  "types-python"
                  baselined
                ) "reportReturnType")
                (refused "coverage-python: coverage under the floor fails the gate" (on
                  (fixture "coverage-python" "planted")
                  "coverage-python"
                  (covered "gate" "floor")
                ) "Coverage failure")
                (reported "coverage-python: the shortfall is kept in report mode" (on
                  (fixture "coverage-python" "planted")
                  "coverage-python"
                  (covered "report" "floor")
                ) "Coverage failure")
                (clean "coverage-python: coverage at the floor passes the gate" (
                  on (fixture "coverage-python" "control") "coverage-python" (covered "gate" "floor")
                ))
                (refused "coverage-python: a floor that is not a whole number fails even in report mode" (on
                  (fixture "coverage-python" "planted")
                  "coverage-python"
                  (covered "report" "not-a-number")
                ) "must hold one whole number")
                (reported "mutation-python: a test that asserts nothing leaves survivors in the report" (on
                  (fixture "mutation-python" "planted")
                  "mutation-python"
                  (here "report")
                ) "survived")
                (reported "mutation-python: a test that checks its results leaves none" (on
                  (fixture "mutation-python" "control")
                  "mutation-python"
                  (here "report")
                ) ''"survived": 0'')
              ];
            in
            pkgs.runCommand "std-detect-fixtures" { } ''
              bad=0
              expect() {
                if "''${@:2}"; then
                  echo "  ok   $1"
                else
                  echo "  FAIL $1"
                  bad=1
                fi
              }
              ${lib.concatMapStringsSep "\n" (
                case:
                if case ? has then
                  "expect ${lib.escapeShellArg case.say} grep -qF -- ${lib.escapeShellArg case.has} ${case.file}"
                else
                  "expect ${lib.escapeShellArg case.say} test -e ${case.file}"
              ) cases}
              [ "$bad" = 0 ] || exit 1
              touch "$out"
            '';

          checks.std-option-reference-fixtures =
            let
              fixture = name: ./tests/fixtures/option-reference + "/${name}";
              control = fixture "control";
              on =
                source: module:
                (baseOnWith source (import ./systems.nix) {
                  perSystem.std.option-reference."Demo module" = module;
                }).${system}.std-option-reference;
              described =
                { lib, ... }:
                {
                  options.demo.enable = lib.mkEnableOption "the demo";
                };
              refused = say: drv: has: {
                inherit say;
                test = "grep -qF -- ${lib.escapeShellArg has} ${pkgs.testers.testBuildFailure drv}/testBuildFailure.log";
              };
              cases = [
                {
                  say = "a reference that matches the module passes";
                  test = "test -e ${on control (control + "/module.nix")}";
                }
                {
                  say = "a description ending in a list and a type holding a line break render as the committed page, the type on one line";
                  test = "test -e ${
                    on (fixture "awkward") (fixture "awkward" + "/module.nix")
                  } && grep -qF 'pattern [^\\n\\r]+`. Default' ${fixture "awkward"}/docs/OPTIONS.md";
                }
                (refused "a reference the module has moved on from is refused, with the difference shown"
                  (on (fixture "stale") described)
                  "-An older rendering."
                )
                (refused "a missing reference is refused" (on (fixture "bare") described) "is missing")
                (refused "a README that does not link to the reference is refused" (on (fixture "bare") described)
                  "does not link to"
                )
                (refused "an option with no description is refused" (on control (
                  { lib, ... }:
                  {
                    options.demo.silent = lib.mkOption { type = lib.types.bool; };
                  }
                )) "has no description")
                (refused "a default that shows a derivation is refused" (on control (
                  { lib, pkgs, ... }:
                  {
                    options.demo.package = lib.mkOption {
                      type = lib.types.package;
                      default = pkgs.hello;
                      description = "The program the demo runs.";
                    };
                  }
                )) "shows a store path or a derivation")
                (refused "a module with no option is refused" (on control { }) "declares no option")
              ];
            in
            pkgs.runCommand "std-option-reference-fixtures" { } ''
              bad=0
              ${lib.concatMapStringsSep "\n" (case: ''
                if ${case.test}; then
                  echo ${lib.escapeShellArg "  ok   ${case.say}"}
                else
                  echo ${lib.escapeShellArg "  FAIL ${case.say}"}
                  bad=1
                fi
              '') cases}
              [ "$bad" = 0 ] || exit 1
              touch "$out"
            '';

          checks.std-update-json-fixtures =
            let
              on =
                name: (baseOn (./tests/fixtures/update-json + "/${name}") [ system ]).${system}.std-update-json;
            in
            pkgs.runCommand "std-update-json-fixtures" { } ''
              test -e ${on "control"}
              if ! grep -qF -- "is set in more than one file" ${pkgs.testers.testBuildFailure (on "ambiguous")}/testBuildFailure.log; then
                echo "  FAIL std-update-json passes a bare hash field set in two files, which update.sh refuses before it fetches"
                exit 1
              fi
              touch "$out"
            '';

          checks.std-nix-blocks-parse-fixtures =
            let
              on =
                name: (baseOn (./tests/fixtures/nix-blocks + "/${name}") [ system ]).${system}.std-nix-blocks-parse;
            in
            pkgs.runCommand "std-nix-blocks-parse-fixtures"
              { planted = pkgs.testers.testBuildFailure (on "planted"); }
              ''
                test -e ${on "control"}
                for named in 'docs/install.md:5: this nix block parses neither' 'attribute-set-body/docs/install.md:8:29:'; do
                  if ! grep -qF -- "$named" "$planted/testBuildFailure.log"; then
                    echo "  FAIL std-nix-blocks-parse passes a nix block that does not parse, or refuses it without '$named':"
                    cat "$planted/testBuildFailure.log"
                    exit 1
                  fi
                done
                touch "$out"
              '';

          checks.std-tool-caches-fixtures =
            let
              on =
                name: (baseOn (./tests/fixtures/tool-caches + "/${name}") [ system ]).${system}.std-tool-caches;
            in
            pkgs.runCommand "std-tool-caches-fixtures"
              { planted = pkgs.testers.testBuildFailure (on "planted"); }
              ''
                test -e ${on "control"}
                for named in \
                  'pyproject.toml: [tool.ruff] does not set cache-dir' \
                  'pyproject.toml: [tool.pytest.ini_options] does not set cache_dir' \
                  'pyproject.toml: [tool.coverage.run] does not set data_file' \
                  'router/pytest.ini: [pytest] does not set cache_dir'; do
                  if ! grep -qF -- "$named" "$planted/testBuildFailure.log"; then
                    echo "  FAIL std-tool-caches passes a tool whose cache lands in the clone, or refuses it without '$named':"
                    cat "$planted/testBuildFailure.log"
                    exit 1
                  fi
                done
                touch "$out"
              '';

          checks.std-docs-tables-current =
            let
              hooks = lib.filterAttrs (_: hook: hook.enable or false) (
                import ./flake-modules/hooks.nix {
                  inherit pkgs lib;
                  ruffConfigArg = "";
                  hookTool = lib.getExe config.pre-commit.settings.package;
                }
              );
              at =
                stage:
                lib.concatMapStringsSep ", " (name: "`${name}`") (
                  lib.attrNames (lib.filterAttrs (_: hook: lib.elem stage (hook.stages or [ "pre-commit" ])) hooks)
                );
            in
            pkgs.runCommand "std-docs-tables-current"
              {
                page = ./docs/checks.md;
                detections = (import ./flake-modules/detections.nix).table + "\n";
                hooks = ''
                  | When | Hooks |
                  |---|---|
                  | at the commit | ${at "pre-commit"} |
                  | on the commit message | ${at "commit-msg"} |
                  | at the push | ${at "pre-push"} |
                '';
                passAsFile = [
                  "detections"
                  "hooks"
                ];
              }
              ''
                bad=0
                current() {
                  sed -n "/<!-- BEGIN generated:$1 -->/,/<!-- END generated:$1 -->/p" "$page" | sed '1d;$d' > "in-page-$1"
                  if [ ! -s "in-page-$1" ]; then
                    echo "::error::docs/checks.md has no generated:$1 block"
                    bad=1
                  elif ! diff -u "in-page-$1" "$2"; then
                    echo "::error::the generated:$1 block in docs/checks.md is not what the code renders; replace it with: nix eval --raw .#checks.<system>.std-docs-tables-current.$1"
                    bad=1
                  fi
                }
                current detections "$detectionsPath"
                current hooks "$hooksPath"
                [ "$bad" = 0 ] || exit 1
                touch "$out"
              '';

          checks.std-link-check-can-fail = pkgs.runCommand "std-link-check-can-fail" { } ''
            export HOME="$TMPDIR"
            mkdir planted control
            printf '[there](absent.md)\n' > planted/README.md
            printf '[there](other.md)\n' > control/README.md
            : > control/other.md
            status=0
            (cd planted && ${config.pre-commit.settings.hooks.lychee.entry} README.md) || status=$?
            if [ "$status" != 2 ]; then
              echo "a link to a file that does not exist exited $status, not 2"
              exit 1
            fi
            if ! (cd control && ${config.pre-commit.settings.hooks.lychee.entry} README.md); then
              echo "a link to a file that exists was refused"
              exit 1
            fi
            touch "$out"
          '';
          checks.std-spell-check-skips-hashes = pkgs.runCommand "std-spell-check-skips-hashes" { } ''
            export HOME="$TMPDIR"
            mkdir hashes control
            printf '%s\n' \
              '{ "hash": "sha256-+gFpYOtXK14uxZnwhu6h12xNrsDdMUdb4C+IWCc2fLY=" }' \
              '{ "hash": "sha512-teh0recieve+gFpYOtXK14uxZnwhu6h12xNrsDdMUdb4C+IWCc2fLYOtXK14uxZnwhu6h12xNrsDdMUdb4C+IWCc2fLY3Q==" }' \
              '{ "hash": "sha1-OtXK14uxZnwhu6h12xNrsDdMUdb=" }' \
              > hashes/version.json
            misspelt=rec
            misspelt+=ieve
            printf 'The updater did not %s the hash.\n' "$misspelt" > control/notes.md
            if ! (cd hashes && ${config.pre-commit.settings.hooks.typos.entry} version.json); then
              echo "a hash in a version file was read as a spelling mistake"
              exit 1
            fi
            status=0
            (cd control && ${config.pre-commit.settings.hooks.typos.entry} notes.md) || status=$?
            if [ "$status" != 2 ]; then
              echo "a misspelt word exited $status, not 2"
              exit 1
            fi
            touch "$out"
          '';

          checks.std-assertion-refusal-check =
            let
              inherit (import ./lib.nix) assertionRefusalCheck;
              named = "fixture: the named refusal";
              evaluated =
                settings:
                (lib.evalModules {
                  modules = [
                    (inputs.nixpkgs + "/nixos/modules/misc/assertions.nix")
                    (
                      { config, ... }:
                      {
                        options.fixture = {
                          mode = lib.mkOption { type = lib.types.str; };
                          build = lib.mkOption { type = lib.types.str; };
                        };
                        config.assertions = [
                          {
                            assertion = config.fixture.mode != "refused";
                            message = named;
                          }
                          {
                            assertion = config.fixture.mode != "other";
                            message = "fixture: another refusal";
                          }
                        ];
                      }
                    )
                    { fixture = settings; }
                  ];
                }).config;
              built =
                mode:
                evaluated {
                  inherit mode;
                  build = "built";
                };
              unrelated = evaluated {
                mode = "plain";
                build = lib.mkMerge [
                  "one"
                  "two"
                ];
              };
              throwsOnBuild = evaluation: !(builtins.tryEval evaluation.fixture.build).success;
              checked =
                evaluation:
                assertionRefusalCheck {
                  inherit pkgs;
                  name = "fixture-refusal";
                  inherit (evaluation) assertions;
                  message = named;
                };
              refused = say: evaluation: has: {
                inherit say;
                test = "grep -qF -- ${lib.escapeShellArg has} ${pkgs.testers.testBuildFailure (checked evaluation)}/testBuildFailure.log";
              };
              cases = [
                {
                  say = "the old shape, a refusal read as any evaluation failure, passes on an unrelated failure";
                  test = lib.boolToString (throwsOnBuild unrelated);
                }
                (refused "the helper fails on that unrelated failure and says it found no failed assertion"
                  unrelated
                  "fixture-refusal: expected a failed assertion containing '${named}', found no failed assertion"
                )
                (refused "the helper fails on another refusal and names it" (built "other")
                  ''fixture-refusal: expected a failed assertion containing '${named}', found the failed assertions ["fixture: another refusal"]''
                )
                {
                  say = "the helper passes on the refusal it names";
                  test = "test -e ${checked (built "refused")}";
                }
              ];
            in
            pkgs.runCommand "std-assertion-refusal-check" { } ''
              bad=0
              ${lib.concatMapStringsSep "\n" (case: ''
                if ${case.test}; then
                  echo ${lib.escapeShellArg "  ok   ${case.say}"}
                else
                  echo ${lib.escapeShellArg "  FAIL ${case.say}"}
                  bad=1
                fi
              '') cases}
              [ "$bad" = 0 ] || exit 1
              touch "$out"
            '';

          # patchAssertions is a shell string, so nothing type-checks it: this
          # exercises every primitive both ways. A helper that cannot fail is
          # exactly the defect it exists to prevent.
          checks.std-patch-assertions =
            pkgs.runCommand "std-patch-assertions"
              {
                prelude = (import ./lib.nix).patchAssertions;
              }
              ''
                printf 'alpha\nbeta\nalpha\n' > f
                probe() { # probe <want-exit> <label> <body>
                  local rc=0
                  set +e
                  bash -c "set -e; cd $PWD; $prelude"$'\n'"$3" > out 2>&1
                  rc=$?
                  set -e
                  if [ "$rc" = "$1" ]; then
                    echo "  ok   $2"
                  else
                    echo "  FAIL $2 (exit $rc, want $1)"
                    sed 's/^/         /' out
                    bad=1
                  fi
                }
                bad=0
                probe 0 "landed finds what an edit produced"        "landed f beta l"
                probe 1 "landed fails when the edit did not apply"  "landed f zulu l"
                probe 0 "gone passes when the text is absent"       "gone f zulu l"
                probe 1 "gone fails while the text remains"         "gone f beta l"
                probe 0 "present passes on a live precondition"     "present f beta l"
                probe 1 "present fails on an obsolete patch"        "present f zulu l"
                probe 0 "exactly_one accepts a single match"        "exactly_one f '^beta$' l"
                probe 1 "exactly_one rejects two matches"           "exactly_one f '^alpha$' l"
                probe 1 "exactly_one rejects zero matches"          "exactly_one f '^zulu$' l"
                probe 0 "landed_soft warns but never fails"         "landed_soft f zulu l"
                [ "$bad" = 0 ] || { echo "std-patch-assertions: a primitive does not behave"; exit 1; }
                echo "std-patch-assertions: 10 cases, all as specified"
                touch "$out"
              '';

          # Each pattern must match its own fail-open example and NOT the
          # correct one. Built from the same list the gate uses, so a pattern
          # that stops discriminating cannot go unnoticed.
          checks.std-steam-compat-tool =
            let
              inherit (import ./lib.nix) steamCompatTool;
              fetch =
                {
                  tag,
                  token,
                  url,
                  ...
                }:
                pkgs.runCommand "fixture-${tag}-${token}" { inherit url; } ''
                  mkdir -p "$out"
                  cp ${./tests/fixtures/proton.py} "$out/proton"
                  touch "$out/toolmanifest.vdf"
                  echo upstream > "$out/compatibilitytool.vdf"
                '';
              x86_64 = {
                system = "x86_64-linux";
                suffix = "";
                qualifier = null;
              };
              geTool = steamCompatTool (_: {
                inherit fetch;
                attribute = "proton-ge";
                brand = "GE-Proton";
                homepage = "https://example.invalid/ge";
                description = "fixture";
                license = lib.licenses.bsd3;
                sources = {
                  version = "GE-Proton11-12";
                  variants = {
                    x86_64 = {
                      url = "https://example.invalid/renamed/GE-Proton11-12-x86_64.tar.gz";
                      hash = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
                    };
                    aarch64 = "sha256-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=";
                  };
                  pins."GE-Proton10-34".variants.x86_64 = "sha256-CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC=";
                };
                majorPattern = "GE-Proton([0-9]+)-.*";
                buildOf = tag: lib.head (builtins.match "GE-Proton[0-9]+-(.*)" tag);
                assetUrl = tag: token: "https://example.invalid/${tag}-${token}.tar.gz";
                variantsOf = release: release.variants;
                tokens = {
                  inherit x86_64;
                  aarch64 = {
                    system = "aarch64-linux";
                    suffix = "";
                    qualifier = null;
                  };
                };
              });
              ge = geTool.forPkgs pkgs;
              cachyosTool = steamCompatTool (_: {
                inherit fetch;
                attribute = "proton-cachyos";
                brand = "Proton-CachyOS";
                homepage = "https://example.invalid/cachyos";
                description = "fixture";
                license = lib.licenses.bsd3;
                sources = {
                  version = "cachyos-11.0-20261015-slr";
                  variants = {
                    x86_64 = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
                    x86_64_v3 = "sha256-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=";
                    arm64 = "sha256-CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC=";
                  };
                  pins."cachyos-10.0-sunset-slr".variants = {
                    x86_64 = "sha256-DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD=";
                    x86_64_v3 = "sha256-EEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEE=";
                  };
                };
                majorPattern = "cachyos-([0-9]+\\.[0-9]+)-.*";
                buildOf =
                  tag:
                  let
                    build = lib.head (builtins.match "cachyos-[0-9.]+-(.*)-slr" tag);
                  in
                  if builtins.match "[0-9]{8}" build != null then
                    "${lib.substring 0 4 build}-${lib.substring 4 2 build}-${lib.substring 6 2 build}"
                  else
                    build;
                assetUrl = tag: token: "https://example.invalid/proton-${tag}-${token}.tar.xz";
                variantsOf = release: release.variants;
                tokens = {
                  inherit x86_64;
                  x86_64_v3 = {
                    system = "x86_64-linux";
                    suffix = "-v3";
                    qualifier = "v3";
                  };
                  arm64 = {
                    system = "aarch64-linux";
                    suffix = "";
                    qualifier = null;
                  };
                };
              });
              cachyos = cachyosTool.forPkgs pkgs;
              onArm = system == "aarch64-linux";
              want = label: cond: lib.optional (!cond) label;
              problems =
                want "the host's GE tool shows the rolling release with its channel" (
                  ge.tools.proton-ge.display == "GE-Proton 11 (12, latest)"
                )
                ++ want "the GE key is the attribute and the channel" (ge.tools.proton-ge.key == "proton-ge-latest")
                ++ want "the x86_64 GE payload carries the same key on every host" (
                  ge.tools.proton-ge-x86_64.key == "proton-ge-latest"
                )
                ++ want "a GE pin shows its major and build and no channel word" (
                  ge.tools.proton-ge-x86_64.v10.display == "GE-Proton 10 (34)"
                )
                ++ want "a GE pin's key is the attribute and v<major>" (
                  ge.tools.proton-ge-x86_64.v10.key == "proton-ge-v10"
                )
                ++ want "a variant given as url and hash is fetched from that url" (
                  ge.tools.proton-ge-x86_64.src.url == "https://example.invalid/renamed/GE-Proton11-12-x86_64.tar.gz"
                )
                ++ want "a variant given as a bare hash is fetched from assetUrl" (
                  ge.tools.proton-ge-x86_64.v10.src.url == "https://example.invalid/GE-Proton10-34-x86_64.tar.gz"
                )
                ++ want "a pin with no asset for this host is absent from the host's tool" (
                  (ge.tools.proton-ge ? v10) == !onArm
                )
                ++ want "the rolling release also carries its own line's channel, shown as a pin" (
                  ge.tools.proton-ge.v11.display == "GE-Proton 11 (12)"
                  && ge.tools.proton-ge.v11.key == "proton-ge-v11"
                )
                ++ want "the rolling line's channel is one derivation apart from latest" (
                  ge.tools.proton-ge.v11.steamcompattool != ge.tools.proton-ge.steamcompattool
                )
                ++ want "CachyOS's rolling line channel shows the date and no channel word" (
                  cachyos.tools.proton-cachyos.v11.display == "Proton-CachyOS 11.0 (2026-10-15)"
                )
                ++ want "the foreign payload says so in its pname, the native one does not" (
                  ge.tools.proton-ge-x86_64.pname == (if onArm then "proton-ge-x86_64" else "proton-ge")
                )
                ++ want "CachyOS's date build renders as a date with the variant first" (
                  cachyos.tools.proton-cachyos-x86_64-v3.display == "Proton-CachyOS 11.0 (v3, 2026-10-15, latest)"
                )
                ++ want "CachyOS's sunset pin keeps its word" (
                  cachyos.tools.proton-cachyos-x86_64-v3.v10.display == "Proton-CachyOS 10.0 (v3, sunset)"
                )
                ++ want "the v3 key carries the variant suffix before the channel" (
                  cachyos.tools.proton-cachyos-x86_64-v3.v10.key == "proton-cachyos-v3-v10"
                )
                ++ want "the host's CachyOS tool shows no arch" (
                  cachyos.tools.proton-cachyos.display == "Proton-CachyOS 11.0 (2026-10-15, latest)"
                )
                ++ want "a foreign variant's pname reads like its attribute" (
                  cachyos.tools.proton-cachyos-x86_64-v3.pname
                  == (if onArm then "proton-cachyos-x86_64-v3" else "proton-cachyos-v3")
                )
                ++ want "the plain x86_64 variant has no suffix in its attribute" (
                  cachyos.tools ? proton-cachyos-x86_64 && !(cachyos.tools ? proton-cachyos-x86_64-)
                )
                ++ want "the overlay builds its tools from prev alone and adds exactly the host's tool attributes" (
                  lib.attrNames (geTool.overlay null pkgs) == lib.attrNames ge.tools
                  && lib.attrNames (cachyosTool.overlay null pkgs) == lib.attrNames cachyos.tools
                );
            in
            pkgs.runCommand "std-steam-compat-tool"
              {
                shapes = [
                  ge.checks.compat-tool-shape
                  cachyos.checks.compat-tool-shape
                  ge.checks.overlay-applies
                  cachyos.checks.overlay-applies
                ];
                nativeBuildInputs = [ pkgs.python3 ];
                tool = ge.tools.proton-ge.steamcompattool;
                renamed = (ge.tools.proton-ge.overrideAttrs { steamDisplayName = "Another name"; }).steamcompattool;
              }
              (
                lib.concatMapStringsSep "\n" (p: "echo ${lib.escapeShellArg ("  FAIL " + p)}") problems
                + lib.optionalString (problems != [ ]) "\nexit 1\n"
                + ''
                  refuse() {
                    echo "std-steam-compat-tool: $1"
                    exit 1
                  }
                  mkdir -p older/pfx same/pfx
                  touch older/pfx/.update-timestamp same/pfx/.update-timestamp
                  python3 "$tool/proton" older 11.0-100
                  python3 "$tool/proton" same 11.0-200
                  [ ! -e older/pfx/.update-timestamp ] ||
                    refuse "a prefix of an older Proton keeps its timestamp, so Wine never applies the new wine.inf to it"
                  [ -e same/pfx/.update-timestamp ] ||
                    refuse "a prefix of the same Proton lost its timestamp, so every start applies wine.inf again"
                  grep -q '"display_name" "Another name"' "$renamed/compatibilitytool.vdf" ||
                    refuse "steamDisplayName does not reach the name Steam shows"
                  grep -q '^ *"proton-ge-latest"$' "$renamed/compatibilitytool.vdf" ||
                    refuse "steamDisplayName changed the key Steam saves"
                  for s in $shapes; do cat "$s"; done
                  echo "std-steam-compat-tool: two fixtures, keys stable per channel, displays in the fleet's format, overlays yielding the flake's own derivations"
                  touch "$out"
                ''
              );

          checks.std-fail-open-patterns =
            let
              inherit (import ./lib.nix) failOpenPatterns;
              case = p: ''
                printf '%s\n' ${pkgs.lib.escapeShellArg p.bad} > bad.txt
                printf '%s\n' ${pkgs.lib.escapeShellArg p.good} > good.txt
                if grep -qE -- ${pkgs.lib.escapeShellArg p.ere} bad.txt; then
                  echo "  ok   ${p.name}: catches the fail-open form"
                else
                  echo "  FAIL ${p.name}: does not match its own bad example"
                  bad=1
                fi
                if grep -qE -- ${pkgs.lib.escapeShellArg p.ere} good.txt; then
                  echo "  FAIL ${p.name}: also flags the correct form"
                  bad=1
                else
                  echo "  ok   ${p.name}: leaves the correct form alone"
                fi
              '';
            in
            pkgs.runCommand "std-fail-open-patterns" { } ''
              bad=0
              ${pkgs.lib.concatMapStringsSep "\n" case failOpenPatterns}
              [ "$bad" = 0 ] || { echo "a fail-open pattern no longer discriminates"; exit 1; }
              echo "std-fail-open-patterns: ${toString (builtins.length failOpenPatterns)} patterns, each matching only the bad form"
              touch "$out"
            '';

          checks.std-no-fail-open-scan =
            let
              inherit (import ./lib.nix) failOpenPatterns failOpenScan;
              swallowed = builtins.head (builtins.filter (p: p.name == "nix eval swallowed") failOpenPatterns);
              fixture = pkgs.runCommand "fail-open-fixture" { } ''
                mkdir -p "$out/.github/workflows"
                printf '%s\n' ${pkgs.lib.escapeShellArg swallowed.bad} > "$out/.github/workflows/ci.yml"
                printf '%s\n' ${pkgs.lib.escapeShellArg swallowed.bad} > "$out/notes.txt"
              '';
            in
            pkgs.runCommand "std-no-fail-open-scan" { } ''
              bad=0
              {
                ${failOpenScan {
                  inherit (pkgs) lib;
                  src = fixture;
                } swallowed}
              } > report.txt
              cat report.txt
              if [ "$bad" != 1 ]; then
                echo "the consumer scan missed a swallowed nix eval in a workflow file"
                exit 1
              fi
              if grep -q notes.txt report.txt; then
                echo "the consumer scan read a file outside its --include set"
                exit 1
              fi
              touch "$out"
            '';

          checks.std-in-place-edits-fixtures =
            let
              on = fixture: (baseOn fixture [ system ]).${system}.std-no-fail-open;
            in
            pkgs.runCommand "std-in-place-edits-fixtures"
              {
                asserted = on ./tests/fixtures/in-place-edits/asserted;
                unasserted = pkgs.testers.testBuildFailure (on ./tests/fixtures/in-place-edits/unasserted);
              }
              ''
                log="$unasserted/testBuildFailure.log"
                for line in 14 17 20 23 26 27; do
                  if ! grep -qF "package.nix:$line: " "$log"; then
                    echo "  FAIL std-no-fail-open let the unasserted edit at package.nix:$line through:"
                    cat "$log"
                    exit 1
                  fi
                done
                if grep -qF 'package.nix:11: ' "$log"; then
                  echo "  FAIL std-no-fail-open refused the edit at package.nix:11, which landed asserts"
                  exit 1
                fi
                touch "$out"
              '';

          checks.sandboxed-starts-nothing-outside =
            let
              withMenuEntryFor =
                program:
                inputs.self.lib.sandboxed {
                  inherit pkgs;
                  permissions = _: [ ];
                  package = pkgs.runCommand "two-programs" { meta.mainProgram = "confined"; } ''
                    mkdir -p "$out/bin" "$out/share/applications"
                    ln -s ${lib.getExe pkgs.hello} "$out/bin/confined"
                    ln -s ${lib.getExe pkgs.hello} "$out/bin/other"
                    echo "Exec=$out/bin/${program} %U" >"$out/share/applications/entry.desktop"
                  '';
                };
              kept = withMenuEntryFor "confined";
              refused = pkgs.testers.testBuildFailure (withMenuEntryFor "other");
              programless = pkgs.testers.testBuildFailure (
                inputs.self.lib.sandboxed {
                  inherit pkgs;
                  permissions = _: [ ];
                  package = pkgs.runCommand "programless" { } ''mkdir -p "$out/bin"'';
                }
              );
            in
            pkgs.runCommand "sandboxed-starts-nothing-outside" { } ''
              grep -xF "Exec=${kept}/bin/confined %U" ${kept}/share/applications/entry.desktop
              grep -F "starts a program of two-programs outside the sandbox" ${refused}/testBuildFailure.log
              grep -F "programless has no program bin/programless to confine" ${programless}/testBuildFailure.log
              touch "$out"
            '';

          checks.sandboxed-says-what-it-lacks =
            let
              needsTheSessionBus = inputs.self.lib.sandboxed {
                inherit pkgs;
                permissions = combinators: [ (combinators.session-bus { }) ];
                package = pkgs.hello;
              };
            in
            pkgs.runCommand "sandboxed-says-what-it-lacks" { } ''
              export HOME=$TMPDIR XDG_RUNTIME_DIR=$TMPDIR
              started=0
              ${lib.getExe needsTheSessionBus} 2>said || started=$?
              cat said
              [ "$started" -eq 1 ]
              echo "${lib.getExe needsTheSessionBus}: there is no session bus at $TMPDIR/bus" | diff - said
              touch "$out"
            '';

          checks.gui-starts-bare = (import ./lib.nix).guiStartsBare {
            inherit pkgs;
            app = pkgs.mesa-demos;
            program = "${pkgs.mesa-demos}/bin/eglgears_wayland";
            seconds = 5;
          };

          checks.runtime-lookups = (import ./lib.nix).runtimeLookups {
            inherit pkgs;
            name = "runtime-lookups";
            script = "traced ${pkgs.writeShellScript "asks-for-a-gpu" "command -v lspci || echo no GPU found"}";
            absent.lspci = "the program of this check asks for it in vain";
          };

          checks.std-fast-build-sized-once = pkgs.runCommand "std-fast-build-sized-once" { tree = ./.; } ''
            bash "$tree/scripts/check-fast-build-callers.sh" "$tree"
            touch "$out"
          '';

          checks.std-fleet-roll-build-is-bounded =
            pkgs.runCommand "std-fleet-roll-build-is-bounded" { roll = ./scripts/fleet-roll.sh; }
              ''
                if ! grep -q 'stat -c %s "\$buildlog"' "$roll"; then
                  echo "the per-repo build is not bounded on SILENCE. A wall-clock bound cannot separate a heavy build from a hang: both occupy the same duration, so raising it kills healthy work and lowering it still misses stalls. Bound on absence of output"
                  exit 1
                fi

                if grep -q 'timeout "\$BUILD_TIMEOUT"' "$roll"; then
                  echo "the build is bounded on elapsed time again. That killed three healthy builds, one of which had already succeeded and was copying its result back"
                  exit 1
                fi

                stall=$(sed -n 's/^STALL_TIMEOUT=\''${STALL_TIMEOUT:-\([0-9]*\)}.*/\1/p' "$roll")
                if [ -z "$stall" ] || [ "$stall" -le 0 ]; then
                  echo "STALL_TIMEOUT must default to a positive number of seconds; absent or 0 means the stall is never reported"
                  exit 1
                fi

                grep -q 'brc" -eq 124' "$roll" \
                  || { echo "a timeout exit is not classified, so it would be reported as an ordinary build failure"; exit 1; }

                touch "$out"
              '';

          checks.std-fleet-roll-verifies-hooks =
            pkgs.runCommand "std-fleet-roll-verifies-hooks"
              {
                roll = ./scripts/fleet-roll.sh;
                audit = ./scripts/fleet-audit.sh;
              }
              ''
                if ! grep -q 'ensure_hook "\$dir"' "$roll"; then
                  echo "fleet-roll commits without checking the repo's pre-commit hook. A MISSING hook lets the commit succeed with the repo's own gate never running -- success reported for work nothing verified. A dangling one (its store path garbage-collected) fails the commit with an unreadable error"
                  exit 1
                fi

                if ! grep -q 'scripts/hook-live.sh' "$roll"; then
                  echo "fleet-roll does not read its hook through scripts/hook-live.sh, the check tests/run.sh proves for every hook tool, so a hook garbage-collected out from under the clone, or one whose config no longer resolves, can read as present"
                  exit 1
                fi

                if ! grep -q 'REMOTELESS=1' "$roll"; then
                  echo "fleet-roll has no path for a consumer with no remote: it fails at the fetch, so an unpushed WIP can never adopt a tag and sits on an old one while the audit reds its drift"
                  exit 1
                fi

                if ! grep -q '^  if ! refresh_hook "\$dir"; then' "$roll"; then
                  echo "the roll does not regenerate the hook set after the pin bump, so the adoption commit and push run the OLD tag's gate: a proof from the old tag that needs a native dev shell refuses the push of a flake the host cannot build"
                  exit 1
                fi

                if ! grep -q 'scripts/hook-live.sh' "$audit"; then
                  echo "fleet-audit does not read the hooks through scripts/hook-live.sh, so a clone with NO pre-commit hook, the silent half of this failure, can go unreported"
                  exit 1
                fi

                touch "$out"
              '';

          checks.std-fleet-roll-restores-on-abort =
            pkgs.runCommand "std-fleet-roll-restores-on-abort" { roll = ./scripts/fleet-roll.sh; }
              ''
                if ! grep -qE '^trap on_abort .*INT.*TERM' "$roll"; then
                  echo "fleet-roll does not trap interruption. A Ctrl-C, SIGTERM, usage limit or crash then leaves the repo it was mid-edit dirty, and the NEXT roll refuses that repo with 'working tree is not clean'. That stranding has cost two runs"
                  exit 1
                fi

                if ! grep -q '^  if ! git -C "\$dir" add -A; then' "$roll"; then
                  echo "fleet-roll builds and commits without staging what sync.sh wrote, so a newly synced file is invisible to the flake build and never committed"
                  exit 1
                fi

                if ! grep -q 'reset --quiet --hard HEAD' "$roll"; then
                  echo "restore does not reset the index, so a staged adoption survives a failed roll and strands the repo"
                  exit 1
                fi

                if ! grep -q 'restore "\$IN_FLIGHT"' "$roll"; then
                  echo "the abort trap does not restore the in-flight repo, so it reports the interruption while still stranding the tree"
                  exit 1
                fi

                if ! grep -q '^  if ! begin_writing "\$dir"; then' "$roll" || ! grep -q '^  IN_FLIGHT="\$1"$' "$roll"; then
                  echo "no repo is ever marked in-flight, so the abort trap has nothing to restore and silently does nothing"
                  exit 1
                fi

                if grep -q '^  IN_FLIGHT="\$dir"' "$roll"; then
                  echo "a repo is marked in-flight before the roll recorded what it holds, so an interrupt resets a clone the roll refused and deletes its local work"
                  exit 1
                fi

                touch "$out"
              '';

          checks.std-declared-runners =
            pkgs.runCommand "std-declared-runners"
              {
                script = ./declared-runners.sh;
                nativeBuildInputs = [ pkgs.jq ];
              }
              ''
                mkdir bin
                cat > bin/nix <<'STUB'
                #!${pkgs.runtimeShell}
                if [ -n "$STUB_FAIL" ]; then
                  echo "error: stub evaluation failure" >&2
                  exit 1
                fi
                printf '%s' "$STUB_DECLARED"
                STUB
                chmod +x bin/nix
                printf 'NAME="Ubuntu"\nVERSION_ID="42.04"\nID=ubuntu\n' > ubuntu
                printf 'NAME=NixOS\nVERSION_ID="42.04"\nID=nixos\n' > other
                export PATH="$PWD/bin:$PATH" STUB_FAIL= OS_RELEASE="$PWD/ubuntu"
                bad=0
                expect() {
                  local got
                  if got=$(STUB_DECLARED="$2" bash "$script" $3); then
                    if [ "$got" = "$4" ]; then
                      echo "  ok   $1"
                    else
                      echo "  FAIL $1: printed $got, expected $4"
                      bad=1
                    fi
                  else
                    echo "  FAIL $1: exited non-zero"
                    bad=1
                  fi
                }
                refuse() {
                  if STUB_DECLARED="$2" STUB_FAIL="$3" bash "$script" >/dev/null 2>&1; then
                    echo "  FAIL $1: passed, so a flake nothing verifies would read as green"
                    bad=1
                  else
                    echo "  ok   $1"
                  fi
                }
                expect "the ARM runner has the version of the machine that names it" '["aarch64-linux","x86_64-linux"]' "" '["ubuntu-42.04-arm","ubuntu-latest"]'
                expect "the system already built is left out" '["aarch64-linux","x86_64-linux"]' x86_64-linux '["ubuntu-42.04-arm"]'
                expect "nothing left to build is an empty list" '["x86_64-linux"]' x86_64-linux '[]'
                refuse "a system no runner builds is refused" '["riscv64-linux"]' ""
                refuse "a flake with checks on no system is refused" '[]' ""
                refuse "an evaluation error is refused" '["x86_64-linux"]' 1
                OS_RELEASE="$PWD/other" refuse "a machine that is no Ubuntu is refused" '["aarch64-linux"]' ""
                [ "$bad" = 0 ] || exit 1
                touch "$out"
              '';

          checks.std-update-retire-guard =
            pkgs.runCommand "std-update-retire-guard" { canonical = ./.github/workflows/package-update.yml; }
              ''
                guarded() {
                  local step
                  step=$(awk '
                    /^      - name: Retire attempt branches/ { inStep = 1 }
                    inStep && /^        uses:/ { exit }
                    inStep { print }
                  ' "$1")
                  grep -q 'github\.event\.repository\.default_branch' <<< "$step"
                }

                if guarded "$canonical"; then
                  echo "  ok   the retire step only runs on the default branch"
                else
                  echo "  FAIL update.yml retires attempt branches from any ref."
                  echo "       Dispatched on an update/* branch, the job deletes the ref that same"
                  echo "       run just pushed its successful update to."
                  exit 1
                fi

                sed '/github\.event\.repository\.default_branch/d' "$canonical" > ungated.yml
                if guarded ungated.yml; then
                  echo "  FAIL this check passes a file with the gate removed, so it proves nothing"
                  exit 1
                fi
                echo "  ok   the check rejects the ungated form"
                touch "$out"
              '';

          # The one composition rule custom shells got wrong: the pins must run
          # BEFORE the hook install, or the hook tool writes its cache into the
          # home before its pin exists and std-home-proof refuses the push.
          checks.std-devshell-pins-before-hooks =
            let
              inherit (import ./lib.nix) devStateHook mkDevShell;
              tool = config.pre-commit.settings.package;
              parts =
                lib.splitString (builtins.unsafeDiscardStringContext (lib.getExe tool))
                  (mkDevShell { inherit pkgs config; } { }).shellHook;
              failure =
                if lib.length parts == 1 then
                  "mkDevShell composed a hook that never runs ${tool.name}, so the repo's own gate would never be installed"
                else if !lib.hasInfix devStateHook (lib.head parts) then
                  "mkDevShell runs ${tool.name} before devStateHook has pinned its home, so it writes the real home"
                else
                  null;
            in
            pkgs.runCommand "std-devshell-pins-before-hooks" { } (
              if failure == null then
                ''touch "$out"''
              else
                ''
                  echo ${lib.escapeShellArg failure}
                  exit 1
                ''
            );

          # The roll reported every failed push as a permissions problem, so a
          # pre-push hook refusing it (std-home-proof finding real home
          # pollution) read as a GitHub problem and sent the reader to the
          # wrong place entirely.
          checks.std-fleet-roll-names-the-push-failure =
            pkgs.runCommand "std-fleet-roll-names-the-push-failure" { roll = ./scripts/fleet-roll.sh; }
              ''
                if grep -q 'archived or no write access' "$roll"; then
                  echo "the roll still guesses at a failed push instead of reading the error git gave it"
                  exit 1
                fi

                if ! grep -q 'pre-push' "$roll"; then
                  echo "the roll cannot tell a local hook refusal from a remote one, so the two read alike"
                  exit 1
                fi

                if grep -q 'Eval: local-fast-build' "$roll"; then
                  echo "the adoption commit still writes the retired Eval: trailer instead of a plain Test: line"
                  exit 1
                fi

                touch "$out"
              '';

          # A consumer with no output for the rolling host cannot be built there.
          # The roll must still verify it (every declared system evaluates) and
          # still run its gate (the dev shell base gives every host), and never
          # push it silently unverified.
          checks.std-fleet-roll-verifies-a-foreign-flake =
            pkgs.runCommand "std-fleet-roll-verifies-a-foreign-flake" { roll = ./scripts/fleet-roll.sh; }
              ''
                grep -q 'foreign_flake "\$dir" "\$sys"' "$roll" \
                  || { echo "fleet-roll never asks whether the host has an output for the flake, so a foreign flake either fails the roll or, worse, is pushed on a skipped build"; exit 1; }
                grep -q 'bash "\$STD/evaluate-every-system.sh"' "$roll" \
                  || { echo "a foreign flake is not verified by the standard's evaluation of every system it declares, the one that forbids import from derivation"; exit 1; }
                grep -q 'the build is CI' "$roll" \
                  || { echo "the adoption commit of a foreign flake does not say that the build is left to CI"; exit 1; }
                touch "$out"
              '';

          checks.std-own-copies-match-shipped =
            pkgs.runCommand "std-own-copies-match-shipped"
              {
                own = ./.github/workflows/maintenance.yml;
                shipped = ./callers/maintenance.yml;
              }
              ''
                sed 's#uses: Daaboulex/nix-packaging-standard/\(.*\)@release#uses: ./\1#' "$shipped" >local.yml
                if cmp -s "$shipped" local.yml; then
                  echo "  FAIL callers/maintenance.yml no longer calls package-maintenance.yml@release, so this check compares nothing"
                  exit 1
                fi
                if ! diff -u local.yml "$own"; then
                  echo "  FAIL .github/workflows/maintenance.yml is not the consumers' caller pointed at this commit's own package-maintenance.yml"
                  exit 1
                fi
                touch "$out"
              '';

          # A verdict this repo's own CI reads must come from this flake's lock,
          # never from whatever the runner image happens to ship. A bare
          # `shellcheck` ran the image's older build and failed on findings the
          # pinned one does not report, so the step was red on code that is
          # clean locally and nothing in the log said why.
          checks.std-own-ci-pins-its-tools =
            pkgs.runCommand "std-own-ci-pins-its-tools" { own = ./.github/workflows; }
              ''
                # Every tool whose OUTPUT is a verdict. `bash script.sh` runs
                # one of our own scripts and is not one; `bash -n` judges it,
                # so it is.
                tools="shellcheck actionlint check-jsonschema pipx nixfmt shfmt statix deadnix typos rumdl"
                bad=0
                report() {
                  echo "  FAIL a step runs '$1' from the runner image, not from this flake:"
                  echo "       $2"
                  bad=1
                }
                # Any line that names one of them must carry the pin on that
                # same line. A step name and a comment name a tool without
                # running it; nothing else does.
                judge() { # judge <label> <ere>
                  local hits hit
                  hits=$(grep -rhE -- "$2" "$own"/*.yml | grep -vE '^ *#|name:' || true)
                  while IFS= read -r hit; do
                    [ -n "$hit" ] || continue
                    case "$hit" in
                    *"nix run --inputs-from ."* | *"nix shell --inputs-from ."* | *"nix develop"*) continue ;;
                    esac
                    report "$1" "$hit"
                  done <<< "$hits"
                }
                for t in $tools; do judge "$t" "\\b$t\\b"; done
                judge "bash -n" '\bbash +-n\b'
                [ "$bad" = 0 ] || {
                  echo "put it behind 'nix run --inputs-from . nixpkgs#<tool> --' so the local run and the runner read the same version"
                  exit 1
                }
                echo "ok: every verdict-bearing tool in this repo's own CI comes from its lock"
                touch "$out"
              '';

          checks.std-docs-name-every-surface =
            pkgs.runCommand "std-docs-name-every-surface"
              {
                readme = ./README.md;
                docs = ./docs;
                base = ./flake-modules/base.nix;
                hooks = ./flake-modules/hooks.nix;
                detect = ./flake-modules/detect.nix;
                optionReference = ./flake-modules/option-reference.nix;
                libNames = builtins.attrNames (import ./lib.nix);
                syncedPaths = builtins.attrNames (
                  lib.filterAttrs (_: source: source != null) (lib.importJSON ./synced-files.json)
                );
              }
              ''
                bad=0
                want() {
                  if grep -qrE -- "\`(inputs\.)?(std\.lib\.)?$1(\`| |\{)" "$readme" "$docs"; then
                    echo "  ok   the README or a page under docs/ names $1"
                  else
                    echo "  FAIL neither the README nor a page under docs/ names $1 ($2)"
                    bad=1
                  fi
                }
                for n in $(grep -ohE '(^|[[:space:]])std-[a-z0-9-]+ =' "$base" "$hooks" "$detect" "$optionReference" | tr -d ' =' | sort -u); do
                  want "$n" "a check or hook this standard provides"
                done
                for n in $libNames; do
                  want "$n" "a std.lib helper"
                done
                for p in $syncedPaths; do
                  want "$p" "a file every repo carries"
                done
                if grep -qF '"${(import ./lib.nix).releaseUrl}"' "$readme"; then
                  echo "  ok   the consumption example follows the release branch"
                else
                  echo "  FAIL the README shows no std input set to \"${(import ./lib.nix).releaseUrl}\", the only url std-follows-release accepts"
                  bad=1
                fi
                [ "$bad" = 0 ] || exit 1
                touch "$out"
              '';

          formatter = pkgs.writeShellScriptBin "treefmt" ''
            exec ${pkgs.nixfmt-tree}/bin/treefmt --no-cache "$@"
          '';
          packages.std-home-proof = import ./flake-modules/home-proof.nix {
            inherit pkgs;
            hookTool = lib.getExe config.pre-commit.settings.package;
          };
          devShells.default = (import ./lib.nix).mkDevShell { inherit pkgs config; } {
            packages = with pkgs; [
              nil
              nixfmt
              jq
              nodejs
              shellcheck
              check-jsonschema
            ];
          };
        };
    };
}
