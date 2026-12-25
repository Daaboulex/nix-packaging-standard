rec {
  described =
    {
      lib,
      pkgs,
      module,
    }:
    lib.filter (option: option.visible != false && !option.internal) (
      lib.optionAttrSetToDocList (
        builtins.removeAttrs
          (lib.evalModules {
            modules = [
              module
              {
                _module.check = false;
                _module.args.pkgs = pkgs;
              }
            ];
          }).options
          [ "_module" ]
      )
    );

  settable =
    {
      lib,
      pkgs,
      module,
      config,
    }:
    let
      hasOnePlace =
        option:
        lib.intersectLists option.loc [
          "<name>"
          "*"
        ] == [ ];
      off =
        option:
        let
          value = builtins.tryEval (
            builtins.elem (lib.attrByPath option.loc null config) [
              null
              false
              ""
              [ ]
              { }
            ]
          );
        in
        !value.success || value.value;
    in
    map
      (option: {
        inherit (option) name declarations;
        off = off option;
      })
      (
        lib.filter (option: !option.readOnly && hasOnePlace option) (described {
          inherit lib pkgs module;
        })
      );
}
