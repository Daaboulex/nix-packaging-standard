lintSystem:
{
  lib,
  flake-parts-lib,
  inputs,
  ...
}:
let
  standard = import ./standard-checks.nix lib;
  encrypted = [ "\\.age$" ];
in
{
  _file = ./secretspec.nix;

  options.perSystem = flake-parts-lib.mkPerSystemOption {
    options.std.secretspec = {
      enable = lib.mkEnableOption "SecretSpec for the keys and tokens this repo reads at run time: secretspec and age in the dev shell, the std-secretspec check on secretspec.toml, and hooks that leave an age-encrypted file as it is";
      references = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Every secret name the repo's code and config read. std-secretspec fails on one that secretspec.toml does not declare.";
      };
    };
  };

  config.perSystem =
    {
      config,
      pkgs,
      system,
      ...
    }:
    let
      cfg = config.std.secretspec;
    in
    lib.mkIf cfg.enable {
      pre-commit.settings.hooks = {
        end-of-file-fixer.excludes = encrypted;
        mixed-line-endings.excludes = encrypted;
        trim-trailing-whitespace.excludes = encrypted;
        typos.excludes = encrypted;
      };

      checks = lib.optionalAttrs (system == lintSystem) (standard {
        std-secretspec =
          pkgs.runCommand "std-secretspec"
            {
              nativeBuildInputs = [
                pkgs.secretspec
                pkgs.jq
              ];
            }
            ''
              bash ${../scripts/check-secretspec.sh} ${
                inputs.self + "/secretspec.toml"
              } ${lib.escapeShellArgs cfg.references}
              touch "$out"
            '';
      });
    };
}
