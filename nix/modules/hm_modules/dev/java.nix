{
  lib,
  pkgs,
  config,
  ...
}:
with lib;
let
  cfg = config.hmFoundry.dev.java;
in
{
  options.hmFoundry.dev.java.enable = mkEnableOption "java development with Maven";

  config = mkIf cfg.enable {
    programs.java.enable = true;

    home.packages = with pkgs; [
      maven
      # Common Java development tools
      jdt-language-server # Java LSP for editors
      google-java-format # Code formatter
    ];
  };
}
