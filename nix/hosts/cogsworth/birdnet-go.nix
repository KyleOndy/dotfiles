# BirdNET-Go listens to the outdoor Protect cameras' RTSP audio and
# classifies bird song into its own SQLite database. Cogsworth copies the
# detections out over the loopback API; the BirdNET-Go web UI is for
# review, reached with `ssh -L 8090:127.0.0.1:8090 cogsworth`. It binds
# every interface, since its config takes only a port, so the host firewall
# is what keeps the UI, and the RTSPS URLs it serves at
# /api/v2/streams/health, off the LAN. The pi's own I2S mic is not a source:
# it is indoors and the voice listener owns it.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  stateDir = "/var/lib/birdnet-go";
  configFile = "${stateDir}/config.yaml";
  port = 8090;
  # Upstream's default telemetry listen is 0.0.0.0:8090, the web UI's port.
  telemetryPort = 8091;
  # Every module's file log defaults to debug, and each keeps ten 100 MB
  # rotations, uncompressed. Sub-modules inherit, so analysis covers
  # analysis.processor's actions.log:
  # https://github.com/tphakala/birdnet-go/blob/30197a29859303db226f2d8d68146f2b3b3c0490/internal/conf/defaults.go#L474-L480
  loggedModules = [
    "access"
    "analysis"
    "api"
    "audio"
    "auth"
    "backup"
    "birdnet"
    "config"
    "datastore"
    "diskmanager"
    "events"
    "imageprovider"
    "monitor"
    "notifications"
    "securefs"
    "security"
    "spectrogram"
    "support"
    "telemetry"
  ];
in
{
  systemd.services.cogsworth.environment.COGSWORTH_BIRDS_API_URL =
    "http://127.0.0.1:${toString port}";

  systemFoundry.monitoringStack.vmagent.scrapeConfigs = [
    {
      job_name = "birdnet-go";
      static_configs = [
        {
          targets = [ "127.0.0.1:${toString telemetryPort}" ];
          labels = {
            host = "cogsworth";
          };
        }
      ];
    }
  ];

  # Full rtsps:// URL of each camera channel to listen to. The path segment
  # is the stream credential, so the whole URL is the secret.
  sops.secrets.birdnet_rtsp_url_porch = {
    owner = "birdnet";
  };
  sops.secrets.birdnet_rtsp_url_front_door = {
    owner = "birdnet";
  };

  # The whole config is a template because the stream URL and the
  # coordinates are secrets. Keys left out take upstream defaults.
  sops.templates."birdnet-go-config" = {
    owner = "birdnet";
    # The unit references the rendered file by its stable path, so a change
    # to it alone would not restart anything.
    restartUnits = [ "birdnet-go.service" ];
    content = ''
      logging:
        file_output:
          compress: true
        modules:
      ${lib.concatMapStrings (m: "    ${m}:\n      level: info\n") loggedModules}
      main:
        name: Cogsworth birds
      birdnet:
        latitude: ${config.sops.placeholder.weather_lat}
        longitude: ${config.sops.placeholder.weather_lon}
        locale: en-us
      realtime:
        audio:
          # No sound card: the only source is the stream below.
          sources: []
          export:
            enabled: true
            path: clips/
            type: wav
            # Clips are outdoor audio of whoever is in the yard, kept only
            # long enough to review what a detection actually was. Past
            # that a species' newest 30 stay, so the kiosk has a choice of
            # recording for a bird heard weeks ago; cogsworth's
            # service/birds.clj assumes both numbers.
            retention:
              policy: age
              maxage: 7d
              minclips: 30
        rtsp:
          # ffmpeg 9 verifies the RTSPS peer, and the UDM serves a
          # self-signed cert for unifi.local, so it is pinned along with the
          # name it carries in place of the IP the URLs dial. When UniFi
          # regenerates it, streams fail with "Peer certificate failed
          # verification" in logs/audio.log; re-pin with
          # `openssl s_client -connect 10.24.89.1:7441 </dev/null | openssl x509`.
          ffmpegParameters:
            - "-ca_file"
            - "${./udm-cert.pem}"
            - "-verifyhost"
            - "unifi.local"
          streams:
            - name: Porch
              url: ${config.sops.placeholder.birdnet_rtsp_url_porch}
              enabled: true
              type: rtsp
              transport: tcp
              # The default, full-stream, pulls the camera's video over
              # cogsworth's Wi-Fi and discards it (-vn). Upstream defaults
              # to it because UniFi cameras can fail the audio-only SETUP
              # (birdnet-go#3953); audio-only never falls back, so a
              # failure shows up as CogsworthBirdnetStreamSilent.
              mediaMode: audio-only
              models: [birdnet]
            - name: Front Door
              url: ${config.sops.placeholder.birdnet_rtsp_url_front_door}
              enabled: true
              type: rtsp
              transport: tcp
              mediaMode: audio-only
              models: [birdnet]
        privacyfilter:
          enabled: true
          # The "Human non-vocal" class scores 0.1 to 0.35 on doors, cars and
          # wind with the yard empty; speech at either mic scores well above.
          confidence: 0.5
        birdweather:
          enabled: false
        telemetry:
          enabled: true
          listen: "127.0.0.1:${toString telemetryPort}"
      webserver:
        enabled: true
        port: "${toString port}"
      output:
        sqlite:
          enabled: true
          path: birdnet.db
    '';
  };

  users.users.birdnet = {
    isSystemUser = true;
    group = "birdnet";
  };
  users.groups.birdnet = { };

  systemd.services.birdnet-go = {
    description = "BirdNET-Go bird song classifier";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    # ffmpeg pulls the RTSP stream; sox renders spectrograms in the UI.
    path = [
      pkgs.ffmpeg-headless
      pkgs.sox
    ];
    serviceConfig = {
      User = "birdnet";
      Group = "birdnet";
      StateDirectory = "birdnet-go";
      WorkingDirectory = stateDir;
      # The UI's settings page writes back to its config file, so the
      # rendered template is copied rather than read in place. The Nix
      # copy wins on every restart.
      ExecStartPre = "${pkgs.coreutils}/bin/install -m 0600 ${
        config.sops.templates."birdnet-go-config".path
      } ${configFile}";
      ExecStart = "${pkgs.birdnet-go}/bin/birdnet-go serve --config ${configFile}";
      Restart = "always";
      RestartSec = "10s";
      # A ceiling, not a budget: the classifier and two ffmpegs
      # sit well under it. No-op while the host's memory cgroup controller is off.
      MemoryMax = "1G";

      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
      ];
      RestrictNamespaces = true;
      LockPersonality = true;
      CapabilityBoundingSet = "";
    };
  };
}
