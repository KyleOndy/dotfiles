{
  lib,
  pkgs,
  config,
  ...
}:
with lib;
let
  parentCfg = config.systemFoundry.monitoringStack;
  cfg = config.systemFoundry.monitoringStack.arrQueueJanitor;

  textfile = "${parentCfg.nodeExporter.textfileDirectory}/arr_queue_janitor.prom";

  # jq predicate for a queue record stuck importing.
  stuck = ''
    # importFailed is where Lidarr parks an incomplete release;
    # Sonarr and Radarr call the same condition importBlocked.
    # A finished download with nothing left it can import, such as
    # a season pack missing one episode, stays importPending with a
    # warning instead. A healthy pending item reads ok.
    .trackedDownloadState == "importBlocked"
    or .trackedDownloadState == "importFailed"
    or .trackedDownloadState == "failedPending"
    or (.trackedDownloadState == "importPending"
        and .trackedDownloadStatus == "warning")
  '';

  mkAppOptions = servicePort: defaultApiVersion: {
    enable = mkEnableOption "queue janitor for this service";

    url = mkOption {
      type = types.str;
      default = "http://127.0.0.1:${toString servicePort}";
      description = "URL to the service";
    };

    apiVersion = mkOption {
      type = types.str;
      default = defaultApiVersion;
      description = ''
        Path segment of the queue API. Sonarr and Radarr are on v3, Lidarr is
        still on v1 and answers 404 to a v3 request.
      '';
    };

    apiKeyFile = mkOption {
      type = types.path;
      description = "Path to file containing API key for the service";
    };
  };

  enabledApps = filterAttrs (_: appCfg: appCfg.enable) {
    inherit (cfg) sonarr radarr lidarr;
  };
in
{
  options.systemFoundry.monitoringStack.arrQueueJanitor = {
    enable = mkEnableOption "periodic removal of stuck *arr queue items";

    graceHours = mkOption {
      type = types.ints.positive;
      default = 48;
      description = ''
        Hours an item may sit in a blocked state before it is removed and
        blocklisted. Measured from the queue record's `added` timestamp, so it
        counts from the grab and not from when the item became blocked. Keep it
        above the `for:` on the *ImportBlocked alerts, or the sweep beats the
        mail that asks for a decision.
      '';
    };

    sonarr = mkAppOptions config.services.sonarr.settings.server.port "v3";
    radarr = mkAppOptions config.services.radarr.settings.server.port "v3";
    lidarr = mkAppOptions config.services.lidarr.settings.server.port "v1";
  };

  config = mkIf (parentCfg.enable && cfg.enable) {
    systemd.services.arr-queue-janitor = {
      description = "Remove *arr queue items stuck past the manual-import window";
      after = [ "network.target" ];

      path = [
        pkgs.curl
        pkgs.jq
        pkgs.coreutils
        pkgs.gawk
      ];

      serviceConfig = {
        Type = "oneshot";
        User = "arr-queue-janitor";
        Group = "arr-queue-janitor";
        SupplementaryGroups = [ "textfile" ];
        LoadCredential = mapAttrsToList (app: appCfg: "${app}:${appCfg.apiKeyFile}") enabledApps;

        ReadWritePaths = [ (dirOf textfile) ];
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        PrivateIPC = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [
          "@system-service"
          "~@privileged"
        ];
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        IPAddressAllow = "localhost";
        IPAddressDeny = "any";
      };

      script = ''
        set -euo pipefail

        readonly OUTFILE="${textfile}"
        readonly CUTOFF=$(( ${toString cfg.graceHours} * 3600 ))
        now=$(date +%s)
        tmp=$(mktemp "$OUTFILE.XXXXXX")

        {
          printf '# HELP arr_queue_janitor_removed_total Queue items removed and blocklisted\n'
          printf '# TYPE arr_queue_janitor_removed_total counter\n'
          printf '# HELP arr_queue_janitor_last_run_timestamp_seconds Unix time this app was last swept successfully\n'
          printf '# TYPE arr_queue_janitor_last_run_timestamp_seconds gauge\n'
          printf '# HELP arr_queue_janitor_blocked Downloads stuck importing after the last sweep\n'
          printf '# TYPE arr_queue_janitor_blocked gauge\n'
        } > "$tmp"

        # index()==1 is the anchor; a "^" here would be matched literally and
        # every lookup would miss, resetting the counter on each run.
        prior_metric() {
          awk -v pat="$1{app=\"$2\"} " '
            index($0, pat) == 1 { print $2 }
          ' "$OUTFILE" 2>/dev/null || true
        }

        sweep_app() {
          local app="$1" url="$2" keyfile="$3" api="$4"
          local key queue targets id title
          local removed=0 last_run blocked

          local prior_removed
          prior_removed=$(prior_metric arr_queue_janitor_removed_total "$app")
          prior_removed=''${prior_removed:-0}
          last_run=$(prior_metric arr_queue_janitor_last_run_timestamp_seconds "$app")
          last_run=''${last_run:-0}
          blocked=$(prior_metric arr_queue_janitor_blocked "$app")
          blocked=''${blocked:-0}

          # The key goes in on stdin, so it never shows in curl's argv.
          if key=$(cat "$keyfile") && queue=$(printf 'X-Api-Key: %s\n' "$key" | curl -sf --max-time 30 -H @- \
                       "$url/api/$api/queue?pageSize=1000"); then
            blocked=$(printf '%s' "$queue" | jq '
              [.records[] | select(${stuck})] | unique_by(.downloadId) | length')
            # The *arrs retry a blocked import silently, so this is the only
            # log of what is stuck and why.
            printf '%s' "$queue" | jq -r --arg app "$app" '
              [.records[] | select(${stuck})] | unique_by(.downloadId)[]
              | "\($app) stuck: \(.title): \([.statusMessages[]?.messages[]?] | join("; "))"'
            # Fractional seconds appear on some records and fromdateiso8601
            # rejects them.
            targets=$(printf '%s' "$queue" | jq -r --argjson now "$now" --argjson cutoff "$CUTOFF" '
              [.records[]
              | select(.added != null)
              | select(${stuck})
              | select(((.added | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) + $cutoff) <= $now)]
              # One record per episode or album, and removing any of them
              # removes the whole download.
              | unique_by(.downloadId)[]
              | "\(.id)\t\(.title)"')

            while IFS=$'\t' read -r id title; do
              [ -n "$id" ] || continue
              # skipRedownload=false is what makes the *arr search for a
              # replacement after blocklisting; without it the item is simply
              # dropped and the movie or episode stays missing.
              if printf 'X-Api-Key: %s\n' "$key" | curl -sf --max-time 30 -X DELETE -o /dev/null -H @- \
                   "$url/api/$api/queue/$id?removeFromClient=true&blocklist=true&skipRedownload=false"; then
                echo "removed $app queue item $id: $title"
                removed=$(( removed + 1 ))
              else
                echo "failed to remove $app queue item $id: $title" >&2
              fi
            done <<< "$targets"

            blocked=$(( blocked - removed ))
            last_run="$now"
          else
            echo "could not read the $app queue at $url, leaving it alone" >&2
          fi

          printf 'arr_queue_janitor_removed_total{app="%s"} %s\n' \
            "$app" "$(( prior_removed + removed ))" >> "$tmp"
          printf 'arr_queue_janitor_last_run_timestamp_seconds{app="%s"} %s\n' \
            "$app" "$last_run" >> "$tmp"
          printf 'arr_queue_janitor_blocked{app="%s"} %s\n' \
            "$app" "$blocked" >> "$tmp"
        }

        ${concatStringsSep "\n" (
          mapAttrsToList (
            app: appCfg:
            ''sweep_app ${app} "${appCfg.url}" "$CREDENTIALS_DIRECTORY/${app}" "${appCfg.apiVersion}"''
          ) enabledApps
        )}

        chmod 0644 "$tmp"
        mv -fT "$tmp" "$OUTFILE"
      '';
    };

    users.users.arr-queue-janitor = {
      isSystemUser = true;
      group = "arr-queue-janitor";
    };
    users.groups.arr-queue-janitor = { };

    # The directory is sticky, so a file any other user owns blocks the
    # rename that replaces it.
    systemd.tmpfiles.rules = [ "z ${textfile} 0644 arr-queue-janitor textfile -" ];

    systemd.timers.arr-queue-janitor = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "15min";
        OnUnitActiveSec = "6h";
        Persistent = true;
      };
    };
  };
}
