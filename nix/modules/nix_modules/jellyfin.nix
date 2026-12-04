{
  lib,
  pkgs,
  config,
  ...
}:
with lib;
let
  cfg = config.systemFoundry.jellyfin;
  stateDir = "/var/lib/jellyfin";
  jfCfg = config.services.jellyfin;

  # 17.0.0.0 targets ABI 10.11.0.0; 19.0.0.0 already targets 12.0.0.0.
  # The hash is the one published beside the release asset.
  playbackReporting = pkgs.fetchurl {
    url = "https://github.com/jellyfin/jellyfin-plugin-playbackreporting/releases/download/v17/playback-reporting_17.0.0.0.zip";
    sha256 = "e1a36ca85a66f0497e0c85647ba11235ef2c0506bdebcef659eb6353e7204573";
  };

  # Complete encoding.xml for Jellyfin 10.11.x. Schema captured from a
  # freshly-generated 10.11.10 encoding.xml. The hardware values describe the
  # Intel Arc A380 in tiger, the only GPU in the fleet; there is nothing to
  # parameterize until there is a second one.
  encodingXml = pkgs.writeText "jellyfin-encoding.xml" ''
    <?xml version="1.0" encoding="utf-8"?>
    <EncodingOptions xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema">
      <EncodingThreadCount>-1</EncodingThreadCount>
      <EnableFallbackFont>false</EnableFallbackFont>
      <EnableAudioVbr>false</EnableAudioVbr>
      <DownMixAudioBoost>2</DownMixAudioBoost>
      <DownMixStereoAlgorithm>None</DownMixStereoAlgorithm>
      <MaxMuxingQueueSize>2048</MaxMuxingQueueSize>
      <EnableThrottling>true</EnableThrottling>
      <ThrottleDelaySeconds>180</ThrottleDelaySeconds>
      <EnableSegmentDeletion>true</EnableSegmentDeletion>
      <SegmentKeepSeconds>720</SegmentKeepSeconds>
      <HardwareAccelerationType>qsv</HardwareAccelerationType>
      <VaapiDevice>/dev/dri/renderD128</VaapiDevice>
      <QsvDevice>/dev/dri/renderD128</QsvDevice>
      <EnableTonemapping>true</EnableTonemapping>
      <EnableVppTonemapping>false</EnableVppTonemapping>
      <EnableVideoToolboxTonemapping>false</EnableVideoToolboxTonemapping>
      <TonemappingAlgorithm>bt2390</TonemappingAlgorithm>
      <TonemappingMode>auto</TonemappingMode>
      <TonemappingRange>auto</TonemappingRange>
      <TonemappingDesat>0</TonemappingDesat>
      <TonemappingPeak>100</TonemappingPeak>
      <TonemappingParam>0</TonemappingParam>
      <VppTonemappingBrightness>16</VppTonemappingBrightness>
      <VppTonemappingContrast>1</VppTonemappingContrast>
      <H264Crf>23</H264Crf>
      <H265Crf>28</H265Crf>
      <EncoderPreset xsi:nil="true" />
      <DeinterlaceDoubleRate>false</DeinterlaceDoubleRate>
      <DeinterlaceMethod>yadif</DeinterlaceMethod>
      <EnableDecodingColorDepth10Hevc>true</EnableDecodingColorDepth10Hevc>
      <EnableDecodingColorDepth10Vp9>true</EnableDecodingColorDepth10Vp9>
      <EnableDecodingColorDepth10HevcRext>true</EnableDecodingColorDepth10HevcRext>
      <EnableDecodingColorDepth12HevcRext>true</EnableDecodingColorDepth12HevcRext>
      <EnableEnhancedNvdecDecoder>true</EnableEnhancedNvdecDecoder>
      <PreferSystemNativeHwDecoder>true</PreferSystemNativeHwDecoder>
      <EnableIntelLowPowerH264HwEncoder>false</EnableIntelLowPowerH264HwEncoder>
      <EnableIntelLowPowerHevcHwEncoder>false</EnableIntelLowPowerHevcHwEncoder>
      <EnableHardwareEncoding>true</EnableHardwareEncoding>
      <AllowHevcEncoding>true</AllowHevcEncoding>
      <AllowAv1Encoding>true</AllowAv1Encoding>
      <EnableSubtitleExtraction>true</EnableSubtitleExtraction>
      <HardwareDecodingCodecs>
        <string>h264</string>
        <string>hevc</string>
        <string>mpeg2video</string>
        <string>av1</string>
        <string>vp9</string>
      </HardwareDecodingCodecs>
      <AllowOnDemandMetadataBasedKeyframeExtractionForExtensions>
        <string>mkv</string>
      </AllowOnDemandMetadataBasedKeyframeExtractionForExtensions>
    </EncodingOptions>
  '';

  # Complete network.xml for Jellyfin 10.11.x, captured from tiger's.
  # KnownProxies is the Caddy site below: without it Jellyfin ignores
  # X-Forwarded-For and sees every proxied client as 127.0.0.1, so remote
  # viewers count as local and skip remote bitrate and access limits.
  networkXml = pkgs.writeText "jellyfin-network.xml" ''
    <?xml version="1.0" encoding="utf-8"?>
    <NetworkConfiguration xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema">
      <BaseUrl />
      <EnableHttps>false</EnableHttps>
      <RequireHttps>false</RequireHttps>
      <CertificatePath />
      <CertificatePassword />
      <InternalHttpPort>8096</InternalHttpPort>
      <InternalHttpsPort>8920</InternalHttpsPort>
      <PublicHttpPort>8096</PublicHttpPort>
      <PublicHttpsPort>8920</PublicHttpsPort>
      <AutoDiscovery>true</AutoDiscovery>
      <EnableUPnP>false</EnableUPnP>
      <EnableIPv4>true</EnableIPv4>
      <EnableIPv6>false</EnableIPv6>
      <EnableRemoteAccess>true</EnableRemoteAccess>
      <LocalNetworkSubnets />
      <LocalNetworkAddresses />
      <KnownProxies>
        <string>127.0.0.1</string>
      </KnownProxies>
      <IgnoreVirtualInterfaces>true</IgnoreVirtualInterfaces>
      <VirtualInterfaceNames>
        <string>veth</string>
      </VirtualInterfaceNames>
      <EnablePublishedServerUriByRequest>false</EnablePublishedServerUriByRequest>
      <PublishedServerUriBySubnet />
      <RemoteIPFilter />
      <IsRemoteIPFilterBlacklist>false</IsRemoteIPFilterBlacklist>
    </NetworkConfiguration>
  '';

  # MaxDataAge is the months of history the plugin's nightly Trim Db task
  # keeps. Its default is 3; -1 keeps everything.
  playbackReportingXml = pkgs.writeText "jellyfin-playback-reporting.xml" ''
    <?xml version="1.0" encoding="utf-8"?>
    <ReportPlaybackOptions xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema">
      <MaxDataAge>-1</MaxDataAge>
    </ReportPlaybackOptions>
  '';

  # 7.0.0.0 targets ABI 10.11.2.0; 8 already targets 12.0.0.0. The hash is
  # the one published beside the release asset.
  subtitleExtract = pkgs.fetchurl {
    url = "https://github.com/jellyfin/jellyfin-plugin-subtitleextract/releases/download/v7/subtitle-extract_7.0.0.0.zip";
    sha256 = "1e7c5f0d97b22cbf6a9a71274321202abc28a1f901a9e1bfad11388b3f1373d2";
  };

  # Every other option keeps its default: all libraries, text and graphical
  # subtitles.
  subtitleExtractXml = pkgs.writeText "jellyfin-subtitle-extract.xml" ''
    <?xml version="1.0" encoding="utf-8"?>
    <PluginConfiguration xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema">
      <ExtractionDuringLibraryScan>true</ExtractionDuringLibraryScan>
    </PluginConfiguration>
  '';

  # The plugin's Extract Subtitles task ships with no trigger. Jellyfin names
  # a task's trigger file after the MD5 of its type name, as a Guid built from
  # the UTF-16LE bytes (ScheduledTaskWorker.Id). 01:00 local, in ticks of
  # 100 ns.
  subtitleExtractTask = "57c13bea-bcf2-2297-adf3-d1bcacabf4d7";
  subtitleExtractTrigger = pkgs.writeText "jellyfin-subtitle-extract-trigger.js" (
    builtins.toJSON [
      {
        Type = "DailyTrigger";
        TimeOfDayTicks = 36000000000;
      }
    ]
  );
in
{
  options.systemFoundry.jellyfin = {
    enable = mkEnableOption ''
      Batteries included wrapper for jellyfin
    '';

    group = mkOption {
      type = types.str;
      default = "jellyfin";
      description = "Group to run jellyfin under";
    };

    domainName = mkOption {
      type = types.str;
      description = "Domain to server jellyfin under";
    };

    backup = mkOption {
      default = { };
      description = "Automated backup via Jellyfin native backup API";
      type = types.submodule {
        options.enable = mkOption {
          type = types.bool;
          default = false;
          description = "Enable automated backup";
        };
        options.apiKeyFile = mkOption {
          type = types.path;
          description = "Path to file containing the Jellyfin API key";
        };
      };
    };

    transcodeDebugLogging = mkOption {
      type = types.bool;
      default = false;
      description = "Enable debug-level logging for transcoding operations";
    };

    installPlaybackReportingPlugin = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Install the Playback Reporting plugin for play history tracking. Writes
        its options on every Jellyfin start, so the history is kept forever and
        a retention set in the plugin's settings page reverts on the next
        restart.
      '';
    };

    installSubtitleExtractPlugin = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Install the Subtitle Extract plugin, which extracts every embedded
        subtitle track into Jellyfin's cache as a video is scanned, and again
        nightly at 01:00 for anything still missing. A Roku drops a subtitle
        request after 30 s, and Jellyfin extracts the tracks of a 15 GB remux
        in about 3 minutes, so a first play without this loses its subtitles.
        The cache is data/subtitles in the data directory, a path Jellyfin
        fixes, about 21 GB for tiger's movies and shows in 2026-11, nearly all
        of it Blu-ray PGS. Mount a dataset there to keep it off the root disk.
        The plugin's options and the task's trigger are written on every
        start.
      '';
    };

    historyBackup.destinationPath = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "/mnt/backups/apps/jellyfin";
      description = ''
        Directory that receives a nightly watch-history.db: each user's played
        state and resume points, the activity log, and Playback Reporting's
        history when the plugin is installed. Password hashes, API keys and
        device tokens are left out. null disables it.
      '';
    };

    remoteClientBitrateLimit = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      example = 8000000;
      description = ''
        Per-stream cap for remote clients, in bits per second. Jellyfin has no
        total across streams, so size it as upload / expected concurrent
        streams. null leaves the dashboard's value alone.
      '';
    };

    hardwareAcceleration = mkEnableOption ''
      declarative hardware-accelerated transcoding. Writes encoding.xml on every
      Jellyfin start, so Nix is the source of truth: changes made in the Playback
      dashboard revert on the next restart
    '';
  };

  config = mkIf cfg.enable {
    services.jellyfin = {
      enable = true;
      # Remuxed HLS drifts from its playlist after a resume and stalls the
      # Roku: https://github.com/jellyfin/jellyfin/issues/17966. The first
      # patch is https://github.com/jellyfin/jellyfin/pull/18383 backported
      # to 10.11.11; no release carries it. The second keeps a restarted run
      # from serving a segment ffmpeg is still writing, which the first's
      # in-place segment muxer makes frequent; 12.4 has the same race. The
      # third ends each ffmpeg job log line with a newline, so Alloy ships a
      # run's last line when it is written.
      package = pkgs.jellyfin.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [
          ./jellyfin-remux-segment-cuts.patch
          ./jellyfin-hls-stale-segments.patch
          ./jellyfin-ffmpeg-log-newline.patch
        ];
      });
      group = cfg.group;
      # Out of dataDir, which is 0700 and holds the database and API keys, so
      # group cfg.group can read the logs and nothing else.
      logDir = "/var/log/jellyfin";
    };
    systemd.tmpfiles.settings.jellyfinDirs.${jfCfg.logDir}.d.mode = mkForce "0750";

    # Caddy: reverse proxy with automatic WebSocket support, 300s timeouts, and unbuffered streaming
    systemFoundry.caddyReverseProxy.sites."${cfg.domainName}" =
      mkIf config.systemFoundry.caddyReverseProxy.enable
        {
          enable = true;
          proxyPass = "http://127.0.0.1:8096";
          proxyTimeout = "300s";
          flushInterval = "-1";
          # TODO: add rate limiting on /Users/AuthenticateByName once caddy-ratelimit plugin is added
          extraCaddyConfig = ''
            encode zstd gzip

            @images path /Items/*/Images/*
            header @images Cache-Control "public, max-age=604800, immutable"
          '';
        };

    # Configure debug logging when enabled
    systemd.tmpfiles.rules = mkIf cfg.transcodeDebugLogging [
      "L+ ${stateDir}/config/logging.json - jellyfin ${cfg.group} - ${
        pkgs.writeText "jellyfin-logging.json" (
          builtins.toJSON {
            Serilog = {
              MinimumLevel = {
                Default = "Information";
                Override = {
                  Microsoft = "Warning";
                  System = "Warning";
                }
                // optionalAttrs cfg.transcodeDebugLogging {
                  "MediaBrowser.MediaEncoding.Transcoding" = "Debug";
                  "MediaBrowser.Controller.MediaEncoding" = "Debug";
                };
              };
              WriteTo = [
                {
                  Name = "Console";
                  Args = {
                    outputTemplate = "[{Timestamp:HH:mm:ss}] [{Level:u3}] [{ThreadId}] {SourceContext}: {Message:lj}{NewLine}{Exception}";
                  };
                }
                {
                  Name = "Async";
                  Args = {
                    configure = [
                      {
                        Name = "File";
                        Args = {
                          path = "%JELLYFIN_LOG_DIR%//log_.log";
                          rollingInterval = "Day";
                          retainedFileCountLimit = 3;
                          rollOnFileSizeLimit = true;
                          fileSizeLimitBytes = 100000000;
                          outputTemplate = "[{Timestamp:yyyy-MM-dd HH:mm:ss.fff zzz}] [{Level:u3}] [{ThreadId}] {SourceContext}: {Message}{NewLine}{Exception}";
                        };
                      }
                    ];
                  };
                }
              ];
              Enrich = [
                "FromLogContext"
                "WithThreadId"
              ];
            };
          }
        )
      }"
    ];

    systemd.services.jellyfin = {
      serviceConfig = {
        # nixpkgs' 0077 would leave the logs in logDir unreadable to the group.
        UMask = mkForce "0027";

        # The library is read-only: no library sets SaveLocalMetadata,
        # SaveTrickplayWithMedia or SaveLyricsWithMedia, and no subtitle
        # fetcher is installed, so SaveSubtitlesWithMedia only matters for a
        # subtitle uploaded through the web UI, which this refuses. So does
        # deleting media from the UI.
        ProtectSystem = mkForce "strict";
        ProtectHome = true;
        ReadWritePaths = [
          jfCfg.dataDir
          jfCfg.configDir
          jfCfg.logDir
          jfCfg.cacheDir
        ];

        # QSV and the OpenCL tone mapper both open only the render node.
        DevicePolicy = "closed";
        DeviceAllow = [ "/dev/dri/renderD128 rw" ];

        # 10.11 aborts on some stops (an ObjectDisposedException from
        # LimitedConcurrencyLibraryScheduler.DisposeAsync, fixed in 12.0 by
        # jellyfin#17763), and streaming its ~10 GiB core to systemd-coredump
        # outlasts the 15 s stop timeout. systemd-coredump drops a dump whose
        # core limit is under a page without reading it.
        LimitCORE = 0;
      };

      # Runs as jellyfin inside its sandbox, so the declared XML lands owned by
      # jellyfin without root following anything in the state directory.
      preStart = mkMerge [
        ''
          install -m 0644 ${networkXml} ${jfCfg.configDir}/network.xml
          ${optionalString cfg.hardwareAcceleration "install -m 0644 ${encodingXml} ${jfCfg.configDir}/encoding.xml"}
          ${optionalString (cfg.remoteClientBitrateLimit != null) ''
            # system.xml holds every other dashboard setting, so only this one
            # element is pinned. Jellyfin creates the file on first start, which
            # leaves a fresh install at 0 (no limit) until the next restart.
            if [ -f ${jfCfg.configDir}/system.xml ]; then
              sed -i 's|<RemoteClientBitrateLimit>[0-9]*</RemoteClientBitrateLimit>|<RemoteClientBitrateLimit>${toString cfg.remoteClientBitrateLimit}</RemoteClientBitrateLimit>|' ${jfCfg.configDir}/system.xml
            fi
          ''}
        ''
        (mkIf cfg.installPlaybackReportingPlugin ''
          plugin=${jfCfg.dataDir}/plugins/PlaybackReporting_17.0.0.0
          if [ ! -f "$plugin/meta.json" ]; then
            mkdir -p "$plugin"
            ${getExe pkgs.unzip} -o ${playbackReporting} -d "$plugin"
          fi
          install -m 0644 ${playbackReportingXml} ${jfCfg.configDir}/playback_reporting.xml
        '')
        (mkIf cfg.installSubtitleExtractPlugin ''
          plugin=${jfCfg.dataDir}/plugins/SubtitleExtract_7.0.0.0
          if [ ! -f "$plugin/meta.json" ]; then
            mkdir -p "$plugin"
            ${getExe pkgs.unzip} -o ${subtitleExtract} -d "$plugin"
          fi
          install -D -m 0644 ${subtitleExtractXml} ${jfCfg.dataDir}/plugins/configurations/Jellyfin.Plugin.SubtitleExtract.xml
          install -D -m 0644 ${subtitleExtractTrigger} ${jfCfg.configDir}/ScheduledTasks/${subtitleExtractTask}.js
        '')
      ];
    };

    systemd.services = {
      jellyfin-backup = mkIf cfg.backup.enable {
        startAt = "*-*-* 3:00:00";
        path = with pkgs; [
          curl
          findutils
        ];
        environment = {
          API_KEY_FILE = cfg.backup.apiKeyFile;
          BACKUP_DIR = "${stateDir}/data/backups";
          RETENTION_DAYS = "7";
        };
        script = ''
          API_KEY=$(cat "$API_KEY_FILE")
          # Subtitles is the cache of tracks extracted from the media files,
          # which Jellyfin rebuilds from them. Each zip would carry all of
          # it, about 21 GB with the Subtitle Extract plugin.
          curl -sf "http://127.0.0.1:8096/Backup/Create" \
            -H "Content-Type: application/json" \
            -H "Authorization: MediaBrowser Token=$API_KEY" \
            -d '{"Database": true, "Metadata": true, "Subtitles": false, "Trickplay": false}'
          find "$BACKUP_DIR" -name "*.zip" -mtime +"$RETENTION_DAYS" -delete
        '';
        serviceConfig = {
          Type = "oneshot";
          Nice = 19;
          IOSchedulingClass = "idle";
        };
      };
      jellyfin-transcode-cleanup = {
        startAt = "*-*-* 04:00:00";
        path = with pkgs; [
          fd
        ];
        script = ''
          if [ -d "${config.services.jellyfin.cacheDir}/transcodes" ]; then
            fd --type=file --changed-before="${"6 hours"}" . ${config.services.jellyfin.cacheDir}/transcodes/ -X rm -v --
          fi
        '';
        serviceConfig = {
          User = jfCfg.user;
          Group = jfCfg.group;
          Nice = 19;
          IOSchedulingClass = "idle";
          CapabilityBoundingSet = "";
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          PrivateNetwork = true;
          ReadWritePaths = [ "-${jfCfg.cacheDir}/transcodes" ];
        };
      };
      jellyfin-history-backup = mkIf (cfg.historyBackup.destinationPath != null) (
        let
          dest = cfg.historyBackup.destinationPath;
          db = "${jfCfg.dataDir}/data";
          publish = pkgs.writeShellApplication {
            name = "jellyfin-history-publish";
            text = ''
              install -d -m 0700 ${dest}
              install -m 0600 "$RUNTIME_DIRECTORY/watch-history.db" ${dest}/.watch-history.db.tmp
              mv -f ${dest}/.watch-history.db.tmp ${dest}/watch-history.db
              {
                echo '# HELP jellyfin_history_backup_last_success_timestamp_seconds Unix time jellyfin-history-backup last copied the watch history'
                echo '# TYPE jellyfin_history_backup_last_success_timestamp_seconds gauge'
                echo "jellyfin_history_backup_last_success_timestamp_seconds $(date +%s)"
              } >"$TEXTFILE_DIR/jellyfin_history_backup.prom.tmp"
              mv -f "$TEXTFILE_DIR/jellyfin_history_backup.prom.tmp" "$TEXTFILE_DIR/jellyfin_history_backup.prom"
            '';
          };
        in
        {
          description = "Copy Jellyfin's watch history into ${dest}";
          startAt = "*-*-* 03:30:00";
          unitConfig.RequiresMountsFor = dest;
          path = [ pkgs.sqlite ];
          environment.TEXTFILE_DIR = config.systemFoundry.monitoringStack.nodeExporter.textfileDirectory;
          # One transaction, so each source database is read at a single
          # point in time while Jellyfin keeps writing. Items is there so the
          # history reads without Jellyfin. UserData for an item that left
          # the library sits on placeholder ItemId
          # 00000000-0000-0000-0000-000000000001, keyed by CustomDataKey.
          script = ''
            sqlite3 -bail "$RUNTIME_DIRECTORY/watch-history.db" <<'SQL'
            ATTACH 'file:${db}/jellyfin.db?mode=ro' AS jf;
            ${optionalString cfg.installPlaybackReportingPlugin "ATTACH 'file:${db}/playback_reporting.db?mode=ro' AS pr;"}
            BEGIN;
            CREATE TABLE Users AS SELECT Id, Username FROM jf.Users;
            CREATE TABLE Items AS
              SELECT Id, Type, Name, SeriesName, ParentIndexNumber, IndexNumber, ProductionYear, RunTimeTicks, Path
              FROM jf.BaseItems WHERE Id IN (SELECT ItemId FROM jf.UserData);
            CREATE TABLE UserData AS SELECT * FROM jf.UserData;
            CREATE TABLE ActivityLogs AS SELECT * FROM jf.ActivityLogs;
            ${optionalString cfg.installPlaybackReportingPlugin "CREATE TABLE PlaybackActivity AS SELECT * FROM pr.PlaybackActivity;"}
            COMMIT;
            SQL
          '';
          serviceConfig = {
            Type = "oneshot";
            User = jfCfg.user;
            Group = jfCfg.group;
            RuntimeDirectory = "jellyfin-history-backup";
            RuntimeDirectoryMode = "0700";
            # dest is root's 0700 tree and the textfile directory root's, so
            # the copy and the metric go out from outside the sandbox.
            ExecStartPost = "+${getExe publish}";
            Nice = 19;
            IOSchedulingClass = "idle";
            CapabilityBoundingSet = "";
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ProtectHome = true;
            PrivateTmp = true;
            PrivateNetwork = true;
            # A read-only connection still opens a WAL database's -shm for
            # writing, and creates -shm and -wal when Jellyfin is stopped.
            ReadWritePaths = [ db ];
          };
        }
      );
    };
  };
}
