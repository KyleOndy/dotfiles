{
  lib,
  config,
  ...
}:
with lib;
let
  cfg = config.systemFoundry.navidrome;
  metricsPath = "/metrics";
in
{
  options.systemFoundry.navidrome = {
    enable = mkEnableOption ''
      Batteries included wrapper for Navidrome
    '';

    domainName = mkOption {
      type = types.str;
      description = "Domain to serve navidrome under";
    };

    musicFolder = mkOption {
      type = types.str;
      default = "/mnt/storage/media/music";
      description = "Path to the music library";
    };
  };

  config = mkIf cfg.enable {
    services.navidrome = {
      enable = true;
      settings = {
        MusicFolder = cfg.musicFolder;
        Prometheus = {
          Enabled = true;
          MetricsPath = metricsPath;
        };
      };
    };

    systemFoundry.caddyReverseProxy.sites."${cfg.domainName}" =
      mkIf config.systemFoundry.caddyReverseProxy.enable
        {
          enable = true;
          proxyPass = "http://127.0.0.1:${toString config.services.navidrome.settings.Port}";
          # Navidrome serves metrics on its app port, so every vhost proxying
          # it, the public alias included, would publish them.
          extraCaddyConfig = "respond ${metricsPath}* 404";
        };
  };
}
