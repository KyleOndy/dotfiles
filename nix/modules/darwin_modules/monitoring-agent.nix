# Darwin-native equivalent of systemFoundry.monitoringStack (nix/modules/nix_modules/monitoring-stack/),
# which is NixOS-only (systemd.tmpfiles/services, DynamicUser) and cannot be
# imported under nix-darwin. Runs vmagent + node_exporter as launchd daemons
# instead of systemd services, reporting to the same tiger endpoint NixOS
# hosts use. Logs are not shipped: nothing on tiger reads them, and macOS
# keeps its own unified log for `log show`.
{
  lib,
  pkgs,
  config,
  ...
}:
with lib;
let
  cfg = config.systemFoundry.monitoringAgent;
  logDir = "/var/log/monitoring-agent";

  pidFile = name: "/var/run/org.ondy.${name}.pid";
  # The pid is the daemon's own: nix-darwin's wrapper, this script and the
  # daemon each exec the next.
  writePidAndExec = name: args: ''
    echo $$ >${pidFile name}
    exec ${escapeShellArgs args}
  '';

  vmagentScrapeConfig = pkgs.writeText "vmagent-scrape-config.yaml" (
    builtins.toJSON {
      global.scrape_interval = "15s";
      # The Macs run one exporter and always will; there is nothing to
      # configure until a second one shows up.
      scrape_configs = [
        {
          job_name = "node";
          static_configs = [
            {
              targets = [ "127.0.0.1:9100" ];
              labels.host = cfg.hostLabel;
            }
          ];
        }
      ];
    }
  );

in
{
  options.systemFoundry.monitoringAgent = {
    enable = mkEnableOption "darwin-native vmagent/node_exporter reporting to tiger";

    hostLabel = mkOption {
      type = types.str;
      description = "Value for the host= label on all metrics sent to tiger";
    };

    remoteWriteUrl = mkOption {
      type = types.str;
      description = "VictoriaMetrics remote write URL";
    };

    textfileDirectory = mkOption {
      type = types.str;
      default = "/var/lib/node-exporter-textfile";
      readOnly = true;
      description = "Directory node_exporter's textfile collector reads *.prom files from";
    };

    basicAuth = mkOption {
      type = types.nullOr (
        types.submodule {
          options = {
            username = mkOption { type = types.str; };
            passwordFile = mkOption { type = types.path; };
          };
        }
      );
      default = null;
      description = "Basic auth credentials for vmagent remote-write";
    };

  };

  config = mkIf cfg.enable {
    system.activationScripts.postActivation.text = ''
      mkdir -p ${logDir} /var/lib/vmagent
      # Writable by group admin because the writers are the login user's
      # launchd agents, and the login user is an admin on both Macs.
      mkdir -p ${cfg.textfileDirectory}
      chown root:admin ${cfg.textfileDirectory}
      chmod 0775 ${cfg.textfileDirectory}

      # The same activation time the NixOS hosts record
      # (nix/modules/nix_modules/monitoring-stack/node_exporter.nix). This
      # script runs under `set -e`, hence the `if`.
      if tmp=$(mktemp ${cfg.textfileDirectory}/.activation.XXXXXX 2>/dev/null); then
        printf '%s\n' \
          '# HELP system_activation_timestamp_seconds Unix time of the last activation: a deploy, a rollback or a boot' \
          '# TYPE system_activation_timestamp_seconds gauge' \
          "system_activation_timestamp_seconds $(date +%s)" >"$tmp"
        chmod 0644 "$tmp"
        mv -f "$tmp" ${cfg.textfileDirectory}/activation.prom
      fi
    '';

    # `script`, not ProgramArguments, so nix-darwin waits for /nix/store via
    # /bin/wait4path. launchd loads these plists at boot before that volume
    # mounts, and a daemon exec'ing /nix/store directly stays in EX_CONFIG.
    launchd.daemons.node-exporter = {
      script = writePidAndExec "node-exporter" [
        "${pkgs.prometheus-node-exporter}/bin/node_exporter"
        "--web.listen-address=127.0.0.1:9100"
        # Every APFS volume in a container reports the container's free
        # space, so one full disk raises one alert per volume. Data is the
        # only one whose number is actionable. The smbfs mounts are tiger's
        # shares, already monitored on tiger. cryptexd mounts sealed,
        # read-only images (Xcode's simulator runtimes) under a random
        # suffix each time.
        "--collector.filesystem.mount-points-exclude=^/(dev|nix|System/Volumes/(Preboot|Update|VM|xarts|iSCPreboot|Hardware)|private/var/run/com[.]apple[.]security[.]cryptexd)($|/)"
        "--collector.filesystem.fs-types-exclude=^(devfs|autofs|smbfs)$"
        "--collector.textfile.directory=${cfg.textfileDirectory}"
      ];
      serviceConfig = {
        Label = "org.ondy.node-exporter";
        RunAtLoad = true;
        KeepAlive = true;
        StandardOutPath = "${logDir}/node-exporter.log";
        StandardErrorPath = "${logDir}/node-exporter.log";
      };
    };

    launchd.daemons.vmagent = {
      script = writePidAndExec "vmagent" (
        [
          "${pkgs.vmagent}/bin/vmagent"
          # The default is every interface, where /api/v1/write would relay
          # anything sent to it under this host's tiger credential.
          "-httpListenAddr=127.0.0.1:8429"
          "-remoteWrite.url=${cfg.remoteWriteUrl}"
          "-remoteWrite.tmpDataPath=/var/lib/vmagent/remote_write_tmp"
          "-promscrape.config=${vmagentScrapeConfig}"
        ]
        ++ optionals (cfg.basicAuth != null) [
          "-remoteWrite.basicAuth.username=${cfg.basicAuth.username}"
          "-remoteWrite.basicAuth.passwordFile=${toString cfg.basicAuth.passwordFile}"
        ]
      );
      serviceConfig = {
        Label = "org.ondy.vmagent";
        RunAtLoad = true;
        KeepAlive = true;
        StandardOutPath = "${logDir}/vmagent.log";
        StandardErrorPath = "${logDir}/vmagent.log";
        EnvironmentVariables = {
          SSL_CERT_FILE = "${config.environment.etc."ssl/certs/ca-certificates.crt".source}";
        };
      };
    };

    # launchd opens StandardOutPath once per spawn and newsyslog can only
    # rename, so a daemon would keep writing to the rotated file. SIGTERM
    # (15) after the rename makes KeepAlive start it again on a fresh one.
    # size is in KB; newsyslog checks it hourly at :30.
    system.newsyslog = {
      enable = true;
      files.monitoring-agent =
        map
          (name: {
            logfilename = "${logDir}/${name}.log";
            count = 5;
            size = "1024";
            flags = [ "Z" ];
            pidFile = pidFile name;
            signal = "15";
          })
          [
            "node-exporter"
            "vmagent"
          ];
    };
  };
}
