{ config, lib, ... }:
{
  imports = [ (lib.mkRemovedOptionModule [ "demo" "gone" ] "It is gone.") ];

  options.demo = {
    enable = lib.mkEnableOption "the demo";
    level = lib.mkOption {
      type = lib.types.int;
      default = 3;
      description = "How loud the demo is.";
    };
    greeting = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "What the demo says.";
    };
    settings = lib.mkOption {
      type = lib.types.submodule {
        options.extra = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          description = "Lines the demo adds.";
        };
      };
      default = { };
      description = "The demo's own settings.";
    };
    people = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options.nickname = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "Another name.";
          };
        }
      );
      default.someone = { };
      description = "Who the demo greets.";
    };
  };

  config = lib.mkIf config.demo.enable {
    environment.etc.greeting = lib.mkIf (config.demo.greeting != null) { text = config.demo.greeting; };
  };
}
