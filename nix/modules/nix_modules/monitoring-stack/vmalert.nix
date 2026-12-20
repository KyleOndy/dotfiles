{
  lib,
  pkgs,
  config,
  ...
}:
with lib;
let
  parentCfg = config.systemFoundry.monitoringStack;
  cfg = config.systemFoundry.monitoringStack.vmalert;
in
{
  options.systemFoundry.monitoringStack.vmalert = {
    enable = mkEnableOption "vmalert for alerting rules evaluation";

    port = mkOption {
      type = types.port;
      default = 8880;
      description = "Port for vmalert web interface";
    };

    listenAddress = mkOption {
      type = types.str;
      default = "127.0.0.1";
      description = "Address to listen on";
    };

    domain = mkOption {
      type = types.str;
      default = "vmalert.${parentCfg.domain}";
      description = "Domain name for vmalert UI (defaults to vmalert.{parent domain})";
    };

    datasourceUrl = mkOption {
      type = types.str;
      default = "http://127.0.0.1:8428";
      description = "VictoriaMetrics datasource URL";
    };

    notifierUrl = mkOption {
      type = types.str;
      default = "http://127.0.0.1:9093";
      description = "Alertmanager notifier URL";
    };
  };

  config = mkIf (parentCfg.enable && cfg.enable) {
    # Replaces the file services.vmalert writes from its `rules` option
    # (Nix attributes, not YAML). It still reads and reloads on this path.
    environment.etc."vmalert/rules.yml".text = mkForce ''
      groups:
        # Host availability monitoring
        - name: host_availability
          interval: 30s
          rules:
            - alert: InstanceDown
              expr: up == 0
              for: 5m
              labels:
                severity: critical
              annotations:
                summary: "{{ $labels.job }} on {{ $labels.host }} is down"
                description: "{{ $labels.instance }} of job {{ $labels.job }} on {{ $labels.host }} has been down for more than 5 minutes."

            # up{host="X"} is pushed by X's own vmagent, so an off or
            # unreachable host drops the series rather than setting it to 0,
            # leaving InstanceDown matching nothing. One rule per host with an
            # equality matcher, because a regex matcher fires only once every
            # host it matches is gone and carries no labels.
            - alert: HostAbsent
              expr: absent(up{host="cogsworth"})
              for: 10m
              labels:
                severity: critical
              annotations:
                summary: "{{ $labels.host }} has stopped reporting"
                description: "No up series exists for {{ $labels.host }} at all, so the host is powered off, off the network, or its vmagent is dead. Check power and link first, then `systemctl status vmagent` on the host. A deploy reboot longer than 10 minutes also lands here."

            - alert: HostAbsent
              expr: absent(up{host="pika"})
              for: 10m
              labels:
                severity: critical
              annotations:
                summary: "{{ $labels.host }} has stopped reporting"
                description: "No up series exists for {{ $labels.host }} at all, so the host is powered off, off the network, or its vmagent is dead. Check power and link first, then `systemctl status vmagent` on the host. A deploy reboot longer than 10 minutes also lands here."

            # trex asleep stays on wifi and pushes a minute or two of samples
            # on each dark wake, roughly every 15 minutes, so absent() alone
            # fires all night. 45 minutes with no sample while UniFi still
            # lists it happened only while its vmagent was dead. The 10m
            # present_over_time bridges unpoller scrape gaps, which would
            # otherwise reset `for:`.
            - alert: HostAbsent
              expr: |-
                absent_over_time(up{host="trex"}[45m])
                and on ()
                count(present_over_time(unpoller_client_uptime_seconds{name="trex"}[10m])) > 0
              for: 15m
              labels:
                severity: warning
              annotations:
                summary: "{{ $labels.host }} is on the network but has stopped reporting"
                description: "UniFi lists trex as a client, yet it has pushed no up series for over an hour, so its vmagent is not running or cannot write. Run `launchctl print system/org.ondy.vmagent | grep -E 'state|exit'` on trex. EX_CONFIG there clears with `sudo launchctl bootout system/org.ondy.vmagent; sudo launchctl bootstrap system /Library/LaunchDaemons/org.ondy.vmagent.plist`."

        # Systemd service health
        - name: systemd_health
          interval: 30s
          rules:
            - alert: SystemdServiceFailed
              expr: node_systemd_unit_state{state="failed"} == 1
              for: 5m
              labels:
                severity: critical
              annotations:
                summary: "Systemd service {{ $labels.name }} failed on {{ $labels.host }}"
                description: "Service {{ $labels.name }} is in failed state on {{ $labels.host }}"

            - alert: SystemdServiceCrashlooping
              expr: increase(node_systemd_service_restart_total[15m]) > 5
              for: 5m
              labels:
                severity: warning
              annotations:
                summary: "Systemd service {{ $labels.name }} is crashlooping on {{ $labels.host }}"
                description: "Service {{ $labels.name }} has restarted more than 5 times in the last 15 minutes on {{ $labels.host }}"

        # The UPS behind tiger and the network gear, read from nut_exporter.
        # upssched also pushes UPSCommLost and UPSReplaceBattery straight to
        # Alertmanager, where the push inhibits the rule of the same name, so
        # those two rules speak only when upsmon cannot.
        - name: ups
          interval: 30s
          rules:
            # upsd fails the scrape while it has no data from the UPS, so `up`
            # is 0 with the exporter itself still running.
            - alert: UPSCommLost
              expr: up{host="tiger",job="nut"} == 0 and on(host) node_systemd_unit_state{host="tiger",name="prometheus-nut-exporter.service",state="active"} == 1
              for: 5m
              labels:
                severity: critical
              annotations:
                summary: "No data from the tiger UPS for 5 minutes"
                description: "nut_exporter is running but upsd has no data from the UPS, so upsmon cannot see a power failure either: tiger would never shut down and would crash when the battery ran out. The usual cause is the usbhid-ups reconnect loop; check journalctl -u upsdrv and upsc tiger@localhost."

            # InstanceDown covers the exporter being down. This covers the
            # scrape job going missing, or ups.status dropping out of a scrape
            # that still succeeds, either of which leaves this group blind.
            - alert: UPSStatusMissing
              expr: absent(network_ups_tools_ups_status{host="tiger",flag="OL"}) unless on() (up{host="tiger",job="nut"} == 0)
              for: 15m
              labels:
                severity: warning
              annotations:
                summary: "No UPS status series from tiger"
                description: "network_ups_tools_ups_status is missing while the nut scrape is not failing, so either the scrape job is gone from vmagent or ups.status is missing from nutVariables in nut-exporter.nix. Every other rule in the ups group is blind until it is back."

            # tiger runs vmalert, so once upssched has shut it down nothing is
            # left to evaluate this. It can only fire if that shutdown failed.
            - alert: UPSShutdownOverdue
              expr: network_ups_tools_ups_status{host="tiger",flag="OB"} == 1
              for: 3m
              labels:
                severity: critical
              annotations:
                summary: "tiger is still running on UPS battery"
                description: "The UPS has been on battery for 3 minutes and tiger has not shut down, so the upssched shutdown timer never fired or upsmon -c fsd failed. tiger is draining the battery the network gear needs. Check journalctl -t upssched -u upsmon, and shut tiger down by hand if mains is still out."

            - alert: UPSBatteryNotCharging
              expr: network_ups_tools_battery_charge{host="tiger"} < 80 and on(host) network_ups_tools_ups_status{host="tiger",flag="OL"} == 1
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "UPS battery at {{ $value }}% after an hour on mains"
                description: "The UPS is on line power but its battery has stayed under 80% for an hour, so it is not recharging. A battery near the end of its life does this before it sets RB."

            - alert: UPSRuntimeLow
              expr: network_ups_tools_battery_runtime{host="tiger"} < 600
              for: 10m
              labels:
                severity: warning
              annotations:
                summary: "UPS runtime estimate is {{ $value | humanizeDuration }}"
                description: "The UPS expects under 10 minutes on battery at the current load. Either the load has grown (ups.load) or the battery has lost capacity."

            - alert: UPSLoadHigh
              expr: network_ups_tools_ups_load{host="tiger"} > 80
              for: 15m
              labels:
                severity: warning
              annotations:
                summary: "UPS load is {{ $value }}%"
                description: "The UPS is above 80% of its rated load, which cuts runtime and leaves no headroom for a startup surge."

            - alert: UPSReplaceBattery
              expr: network_ups_tools_ups_status{host="tiger",flag="RB"} == 1
              for: 5m
              labels:
                severity: warning
              annotations:
                summary: "tiger UPS reports its battery needs replacing"
                description: "The UPS has set RB, usually after failing a self-test (ups-battery-test runs one on the first Monday of each month). Runtime on battery is no longer what battery.runtime claims."

            # 120V nominal, plus or minus 10%.
            - alert: UPSInputVoltageOutOfRange
              expr: network_ups_tools_input_voltage{host="tiger"} < 108 or network_ups_tools_input_voltage{host="tiger"} > 132
              for: 5m
              labels:
                severity: warning
              annotations:
                summary: "UPS input voltage is {{ $value }}V"
                description: "Mains at the UPS has been outside 108-132V for 5 minutes. The UPS is trimming or boosting to hold its output; a sustained sag or swell is a wiring or utility problem."

        # Media Services (tiger)
        - name: media_services_tiger
          interval: 30s
          rules:
            # SystemdServiceFailed already mails a failed unit, so this is
            # for one that stopped without failing.
            - alert: MediaServiceDown
              expr: node_systemd_unit_state{host="tiger",name=~"(jellyfin|sonarr|radarr|lidarr|prowlarr|sabnzbd|seerr).service",state="active"} != 1 unless on(host, name) node_systemd_unit_state{state="failed"} == 1
              for: 5m
              labels:
                severity: critical
              annotations:
                summary: "{{ $labels.name }} is down on tiger"
                description: "{{ $labels.name }} has not been active for 5 minutes and is not in a failed state, so it was stopped or never started. systemctl status {{ $labels.name }} on tiger."

            # Two 5-minute tiles, so a burst that straddles a tile boundary
            # still counts in full.
            - alert: JellyfinPlaybackFailed
              expr: sum by (host) (sum_over_time(jellyfin:playback_failure_lines:count5m[10m])) > 3
              labels:
                severity: warning
                service: jellyfin
              annotations:
                summary: "A Jellyfin play failed on {{ $labels.host }}"
                description: "{{ $value }} failed starts, missing HLS segments or half-written segments in 10 minutes, usually one play retrying: a DTS track on a Roku, a stalled Wi-Fi link (RokuWifiRateStuck), a stream above what the client decodes, or a segment served mid-write (Content-Length mismatch, which jellyfin-hls-stale-segments.patch prevents). On {{ $labels.host }}, `journalctl -u jellyfin --since -15min | grep -E 'Stopped at 0 ms|cannot serve|Content-Length mismatch|RemoteIP'` names the title and the client."

            - alert: JellyfinFfmpegFailed
              expr: sum by (host) (sum_over_time(jellyfin:ffmpeg_failed_exits:count5m[10m])) > 0
              labels:
                severity: warning
                service: jellyfin
              annotations:
                summary: "Jellyfin's ffmpeg exited with an error on {{ $labels.host }}"
                description: "A transcode or remux ffmpeg exited non-zero in the last 10 minutes; 137 is SIGKILL, after a q command went unanswered for 5 s. `journalctl -u jellyfin --since -15min | grep 'FFmpeg exited with code'` on {{ $labels.host }}, then the run's FFmpeg.*.log under /var/log/jellyfin."

            # Navidrome writes navidrome_info once at startup, so it is
            # present whenever the endpoint is.
            - alert: NavidromeMetricsAbsent
              expr: absent(navidrome_info{host="tiger"})
              for: 15m
              labels:
                severity: warning
                service: navidrome
              annotations:
                summary: "Navidrome metrics are missing on {{ $labels.host }}"
                description: "No navidrome_info series for 15 minutes: navidrome.service is down, Prometheus.Enabled is off, or the navidrome scrape job is gone. Check systemctl status navidrome and curl -s 127.0.0.1:4533/metrics on {{ $labels.host }}."

        # Immich (native metrics from immich-server's api and microservices workers)
        - name: immich
          interval: 60s
          rules:
            # Immich exports no waiting count, only how many jobs each queue
            # is running. A queue busy for 2 hours with nothing finishing
            # anywhere is a hung job, not a long backlog. Each process creates
            # a queue's gauge at that queue's first job, so the series must
            # also have existed 2 hours ago, or the first long job after a
            # restart reads as 2 hours busy.
            - alert: ImmichJobsStuck
              expr: |
                min_over_time(label_replace({__name__=~"immich_queues_.+_active",host="tiger"}, "queue", "$1", "__name__", "immich_queues_(.+)_active")[2h:1m]) > 0
                and on(host, queue) label_replace({__name__=~"immich_queues_.+_active",host="tiger"} offset 2h, "queue", "$1", "__name__", "immich_queues_(.+)_active")
                unless on() sum(increase({__name__=~"immich_jobs_.+_total",host="tiger"}[2h])) > 0
              for: 5m
              labels:
                severity: warning
                service: immich
              annotations:
                summary: "Immich {{ $labels.queue }} queue has run for 2 hours without finishing a job on {{ $labels.host }}"
                description: "{{ $labels.queue }} has had a job active for 2 hours and no Immich job of any kind has finished in that time. Check Administration > Jobs in the Immich UI and journalctl -u immich-server on {{ $labels.host }}; restarting immich-server.service clears a hung worker."

            # One corrupt HEIC failed AssetGenerateThumbnails once a night
            # through September 2026; the threshold sits above that kind of
            # per-file noise.
            - alert: ImmichJobsFailing
              expr: |
                sum by (host, job_name) (label_replace(increase({__name__=~"immich_jobs_.+_failed_total",host="tiger"}[1h]) keep_metric_names, "job_name", "$1", "__name__", "immich_jobs_(.+)_failed_total")) > 10
              for: 5m
              labels:
                severity: warning
                service: immich
              annotations:
                summary: "Immich {{ $labels.job_name }} failed {{ $value | printf \"%.0f\" }} times in the last hour on {{ $labels.host }}"
                description: "More than 10 failures of one job type in an hour is systemic, such as machine learning unreachable or the media dataset unwritable, not one bad file. Thrown errors log as 'Unable to run job handler (<JobName>)' in journalctl -u immich-server; job_name is the same name in snake_case."

            # immich_users_total is set when the api worker boots, so it is
            # present whenever the endpoint is.
            - alert: ImmichMetricsAbsent
              expr: absent(immich_users_total{host="tiger"})
              for: 15m
              labels:
                severity: warning
                service: immich
              annotations:
                summary: "Immich API metrics are missing on {{ $labels.host }}"
                description: "No immich_users_total series for 15 minutes: immich-server is down, IMMICH_TELEMETRY_INCLUDE no longer covers api, or the immich-api scrape job is gone. Check systemctl status immich-server and curl -s 127.0.0.1:8081/metrics on {{ $labels.host }}."

        # Arr Queue Health (exportarr metrics)
        - name: arr_queue_health
          interval: 60s
          rules:
            # exportarr 2.3.0 sends one *_queue_total series per app: the
            # whole queue's length, labelled with the state of its last
            # record, so the labels flip as the queue moves and restart any
            # `for:` keyed on them. Depth is summed across them, and what is
            # stuck comes from arr-queue-janitor, which counts it each sweep.
            # https://github.com/onedr0p/exportarr/blob/v2.3.0/internal/arr/collector/queue.go#L88-L96
            - alert: SonarrQueueHigh
              expr: sum by (host) (sonarr_queue_total) > 50
              for: 4h
              labels:
                severity: warning
                service: sonarr
              annotations:
                summary: "Sonarr queue depth is high: {{ $value }} items"
                description: "Sonarr has more than 50 items in queue for 4+ hours"

            - alert: SonarrImportBlocked
              expr: max by (host) (arr_queue_janitor_blocked{app="sonarr"}) > 0
              for: 24h
              labels:
                severity: warning
                service: sonarr
              annotations:
                summary: "Sonarr has {{ $value }} queue item(s) stuck importing"
                description: "Sonarr retries these every 60s and is still blocked, so they need a decision, not time. Open https://sonarr.tiger.infra.ondy.org/activity/queue and either manual-import or remove them. Otherwise arr-queue-janitor removes and blocklists them 48h after the grab and searches again."

            - alert: RadarrQueueHigh
              expr: sum by (host) (radarr_queue_total) > 50
              for: 4h
              labels:
                severity: warning
                service: radarr
              annotations:
                summary: "Radarr queue depth is high: {{ $value }} items"
                description: "Radarr has more than 50 items in queue for 4+ hours"

            - alert: RadarrImportBlocked
              expr: max by (host) (arr_queue_janitor_blocked{app="radarr"}) > 0
              for: 24h
              labels:
                severity: warning
                service: radarr
              annotations:
                summary: "Radarr has {{ $value }} queue item(s) stuck importing"
                description: "Radarr retries these every 60s and is still blocked, so they need a decision, not time. Open https://radarr.tiger.infra.ondy.org/activity/queue and either manual-import or remove them. Otherwise arr-queue-janitor removes and blocklists them 48h after the grab and searches again."

            - alert: LidarrQueueHigh
              expr: sum by (host) (lidarr_queue_total) > 50
              for: 4h
              labels:
                severity: warning
                service: lidarr
              annotations:
                summary: "Lidarr queue depth is high: {{ $value }} items"
                description: "Lidarr has more than 50 items in queue for 4+ hours"

            - alert: LidarrImportBlocked
              expr: max by (host) (arr_queue_janitor_blocked{app="lidarr"}) > 0
              for: 24h
              labels:
                severity: warning
                service: lidarr
              annotations:
                summary: "Lidarr has {{ $value }} queue item(s) stuck importing"
                description: "Lidarr retries these every 60s and is still blocked, so they need a decision, not time. Open https://lidarr.tiger.infra.ondy.org/activity/queue and either manual-import or remove them. Otherwise arr-queue-janitor removes and blocklists them 48h after the grab and searches again."

            # The ImportBlocked rules read the janitor's last sweep, so a
            # janitor that stopped sweeping leaves them frozen. It runs every
            # 6h; 13h is two missed sweeps. absent() also matches through
            # a tiger boot, until node-exporter's first scrape.
            - alert: ArrQueueJanitorStale
              expr: absent(arr_queue_janitor_last_run_timestamp_seconds) or (time() - arr_queue_janitor_last_run_timestamp_seconds > 13 * 3600)
              for: 30m
              labels:
                severity: warning
              annotations:
                summary: "arr-queue-janitor has not swept {{ $labels.app }} in 13h"
                description: "SonarrImportBlocked, RadarrImportBlocked and LidarrImportBlocked read its last sweep, so they are blind until it runs. journalctl -u arr-queue-janitor on tiger says why: usually the app's API was unreachable."

            # Each app's System > Status page: download client unreachable,
            # root folder missing, import lists failing. UpdateCheck, and
            # ServerSideNotificationService relaying the notices the vendor
            # pushes for this version and update branch, are noise where
            # nixpkgs picks the version; the two indexer status checks flap
            # with Prowlarr's own backoff, and ProwlarrIndexerDown covers
            # indexers instead.
            - alert: ArrHealthIssue
              expr: max by (host, job, source, type, message, wikiurl) (max_over_time({__name__=~"(sonarr|radarr|lidarr|prowlarr|bazarr)_system_health_issues",source!~"UpdateCheck|ServerSideNotificationService|IndexerStatusCheck|IndexerLongTermStatusCheck"}[1h])) == 1
              for: 2h
              labels:
                severity: warning
              annotations:
                summary: "{{ $labels.job }}: {{ $labels.message }}"
                description: "{{ $labels.job }} has reported this {{ $labels.type }} from {{ $labels.source }} for 2 hours. {{ $labels.wikiurl }}"

            # From bazarr_logs in loki.nix. bazarr retries a throttled
            # provider every 12 hours, so 13h spans one retry.
            - alert: BazarrProviderLoginFailed
              expr: sum by (host, provider) (sum_over_time(bazarr:provider_auth_failures:count5m[13h])) > 0
              labels:
                severity: warning
                service: bazarr
              annotations:
                summary: "Bazarr cannot log in to {{ $labels.provider }}"
                description: "The provider rejected bazarr's login, so bazarr skips it for 12 hours at a time and gets no subtitles from it. Fix the credentials at https://bazarr.tiger.infra.ondy.org/settings/providers (UI user kyle, password in sops key bazarr_ui_password)."

            - alert: ProwlarrIndexersUnavailable
              expr: sum by (host) (prowlarr_indexer_unavailable) * 2 > max by (host) (prowlarr_indexer_total)
              for: 2h
              labels:
                severity: warning
                service: prowlarr
              annotations:
                summary: "Prowlarr has more than half its indexers unavailable"
                description: "Searches and RSS reach too few indexers for grabs to work. Usually an expired API key or an indexer outage; see https://prowlarr.tiger.infra.ondy.org/settings/indexers"

            # ProwlarrIndexersUnavailable needs more than half out, which with
            # two indexers means both. exportarr writes a series only for an
            # indexer that is out, and Prowlarr's backoffs after a transient
            # failure last minutes.
            - alert: ProwlarrIndexerDown
              expr: max by (host, indexer) (prowlarr_indexer_unavailable) == 1
              for: 2h
              labels:
                severity: warning
                service: prowlarr
              annotations:
                summary: "Prowlarr indexer {{ $labels.indexer }} has been unavailable for 2 hours"
                description: "Prowlarr keeps backing {{ $labels.indexer }} off, so searches and RSS reach only the other indexers, and the *arrs log its refusals as 429 API Request Limit reached. An IndexerAuthException in journalctl -u prowlarr on tiger means the account or API key; see https://prowlarr.tiger.infra.ondy.org/settings/indexers"

            - alert: SABnzbdQueueHigh
              expr: sabnzbd_queue_length > 20
              for: 4h
              labels:
                severity: warning
                service: sabnzbd
              annotations:
                summary: "SABnzbd queue depth is high: {{ $value }} items"
                description: "SABnzbd has more than 20 items in queue for 4+ hours"

            - alert: SABnzbdDiskSpaceLow
              expr: (sabnzbd_disk_total_bytes{folder="download"} - sabnzbd_disk_used_bytes{folder="download"}) < 50 * 1024 * 1024 * 1024
              for: 1h
              labels:
                severity: warning
                service: sabnzbd
              annotations:
                summary: "SABnzbd download free space low on {{ $labels.host }}: {{ $value | humanize1024 }}B free"
                description: "SABnzbd reports less than 50GB free on its download directory for 1+ hour"

            # A gauge and not increase() on a counter: a tar that will never
            # extract is retried every sweep, and the counter would report the
            # retries rather than the one file that needs a human.
            - alert: UntarDownloadsStuck
              expr: untar_downloads_stuck_archives > 0
              for: 30m
              labels:
                severity: warning
                service: sabnzbd
              annotations:
                summary: "untar-downloads left {{ $value }} archive(s) in place"
                description: "A .tar in /mnt/scratch-big/downloads/complete would not extract, so the job stays archived and the *arr keeps failing its import. Run `journalctl -u untar-downloads` for the tar error; a truncated or password-protected archive needs the release grabbing again."

            # absent() folded in: the timer writes this every 15 minutes, so a
            # missing series means the sweep is gone rather than merely late,
            # and a bare time() comparison would match nothing and stay quiet.
            - alert: UntarDownloadsStale
              expr: absent(untar_downloads_last_run_timestamp_seconds) or (time() - untar_downloads_last_run_timestamp_seconds > 6 * 3600)
              for: 30m
              labels:
                severity: warning
                service: sabnzbd
              annotations:
                summary: "untar-downloads has not swept in over 6 hours"
                description: "Releases that ship as a single .tar will sit unextracted and the *arr import queue will fill. Check `systemctl status untar-downloads.timer` on tiger."

        # Disk space monitoring
        - name: disk_space
          interval: 60s
          rules:
            # Special rule for tiger /mnt/media - allow lower free space (media library fills up)
            - alert: DiskSpaceLow
              expr: (node_filesystem_avail_bytes{host="tiger",mountpoint="/mnt/media"} / node_filesystem_size_bytes{host="tiger",mountpoint="/mnt/media"} < 0.05) and on(host, device, mountpoint) node_filesystem_readonly == 0
              for: 5m
              labels:
                severity: warning
              annotations:
                summary: "Low disk space on {{ $labels.host }}:{{ $labels.mountpoint }}"
                description: "Disk space is below 5% on {{ $labels.host }} at {{ $labels.mountpoint }} ({{ $labels.device }}). Current: {{ $value | humanizePercentage }}"

            - alert: DiskSpaceCritical
              expr: (node_filesystem_avail_bytes{host="tiger",mountpoint="/mnt/media"} / node_filesystem_size_bytes{host="tiger",mountpoint="/mnt/media"} < 0.03) and on(host, device, mountpoint) node_filesystem_readonly == 0
              for: 5m
              labels:
                severity: critical
              annotations:
                summary: "Critical disk space on {{ $labels.host }}:{{ $labels.mountpoint }}"
                description: "Disk space is below 3% on {{ $labels.host }} at {{ $labels.mountpoint }} ({{ $labels.device }}). Current: {{ $value | humanizePercentage }}"

            # Default disk space alerts for all other filesystems. trex is a
            # laptop whose usage swings daily and is managed by hand, so no
            # disk space rule watches it.
            # macOS mounts removable media, .dmg installers and network shares
            # under /Volumes; none of them are this host's storage to manage, and
            # a writable USB stick evades the readonly guard below.
            - alert: DiskSpaceLow
              expr: (node_filesystem_avail_bytes{fstype!~"tmpfs|fuse.*",host!="trex",mountpoint!="/mnt/media",mountpoint!~"/Volumes/.*"} / node_filesystem_size_bytes{fstype!~"tmpfs|fuse.*",host!="trex",mountpoint!="/mnt/media",mountpoint!~"/Volumes/.*"} < 0.15) and on(host, device, mountpoint) node_filesystem_readonly == 0
              for: 5m
              labels:
                severity: warning
              annotations:
                summary: "Low disk space on {{ $labels.host }}:{{ $labels.mountpoint }}"
                description: "Disk space is below 15% on {{ $labels.host }} at {{ $labels.mountpoint }} ({{ $labels.device }}). Current: {{ $value | humanizePercentage }}"

            - alert: DiskSpaceCritical
              expr: (node_filesystem_avail_bytes{fstype!~"tmpfs|fuse.*",host!="trex",mountpoint!="/mnt/media",mountpoint!~"/Volumes/.*"} / node_filesystem_size_bytes{fstype!~"tmpfs|fuse.*",host!="trex",mountpoint!="/mnt/media",mountpoint!~"/Volumes/.*"} < 0.10) and on(host, device, mountpoint) node_filesystem_readonly == 0
              for: 5m
              labels:
                severity: critical
              annotations:
                summary: "Critical disk space on {{ $labels.host }}:{{ $labels.mountpoint }}"
                description: "Disk space is below 10% on {{ $labels.host }} at {{ $labels.mountpoint }} ({{ $labels.device }}). Current: {{ $value | humanizePercentage }}"

            # predict_linear reads any step change as a trend, so a one-off
            # write (a batch of model downloads) forecasts a full disk. The
            # floor keeps that arithmetic from mattering while headroom is
            # ample, and the 24h window dilutes single bursts.
            - alert: DiskWillFillSoon
              expr: |
                (
                  predict_linear(node_filesystem_avail_bytes{fstype!~"tmpfs|fuse.*",host!="trex",mountpoint!="/mnt/media",mountpoint!~"/Volumes/.*"}[24h], 24*3600) < 0
                  and
                  node_filesystem_avail_bytes{fstype!~"tmpfs|fuse.*",host!="trex",mountpoint!="/mnt/media",mountpoint!~"/Volumes/.*"}
                    / node_filesystem_size_bytes{fstype!~"tmpfs|fuse.*",host!="trex",mountpoint!="/mnt/media",mountpoint!~"/Volumes/.*"} < 0.20
                )
                and on(host, device, mountpoint) node_filesystem_readonly == 0
              for: 30m
              labels:
                severity: warning
              annotations:
                summary: "Disk will fill within 24 hours on {{ $labels.host }}:{{ $labels.mountpoint }}"
                description: "Based on the last 24 hours, filesystem {{ $labels.mountpoint }} on {{ $labels.host }} will fill up within 24 hours"

            # The space rules above skip read-only filesystems, so a disk the
            # kernel remounts read-only after an error would drop out of them
            # silently. Only filesystems that remount read-only on an error
            # are watched: ZFS suspends the pool instead, and its snapshot
            # mounts and pika's replica datasets are read-only on purpose. So
            # are NixOS's /nix/store bind mount and trex's sealed volumes: the
            # system at / and the one macOS mounts at /System/Developer on
            # demand.
            - alert: FilesystemReadOnly
              expr: node_filesystem_readonly{fstype=~"ext[234]|xfs|vfat|apfs",mountpoint!="/nix/store"} == 1 unless node_filesystem_readonly{fstype="apfs",mountpoint=~"/|/System/Developer"}
              for: 5m
              labels:
                severity: critical
              annotations:
                summary: "{{ $labels.mountpoint }} on {{ $labels.host }} is read-only"
                description: "{{ $labels.device }} at {{ $labels.mountpoint }} is mounted read-only, usually because the kernel remounted it after an I/O error. Writes there are failing. Check: journalctl -k | grep -iE 'remount|I/O error'"

            - alert: FilesystemDeviceError
              expr: node_filesystem_device_error{fstype!~"tmpfs|fuse.*|nsfs|ramfs"} == 1
              for: 5m
              labels:
                severity: warning
              annotations:
                summary: "node_exporter cannot stat {{ $labels.mountpoint }} on {{ $labels.host }}"
                description: "statfs on {{ $labels.mountpoint }} fails, so its free space is unknown and the disk space rules cannot fire for it. A hung NFS or SMB mount and a dying disk both look like this."

        # Drive health monitoring: SMART and mdraid
        - name: drive_health
          interval: 60s
          rules:
            - alert: SmartDriveHealthFailed
              expr: |
                smartctl_device_smart_healthy == 0
                unless on(host, device, serial) (
                  smartctl_nvme_critical_warning == 4
                  and smartctl_nvme_available_spare > smartctl_nvme_available_spare_threshold
                )
              for: 5m
              labels:
                severity: critical
              annotations:
                summary: "SMART health failure on {{ $labels.host }}:{{ $labels.device }}"
                description: "Drive {{ $labels.device }} ({{ $labels.serial }}) on {{ $labels.host }} is reporting a SMART health failure. Run: smartctl -a /dev/{{ $labels.device }}"

            - alert: SmartDriveAvailableSpareLow
              expr: smartctl_nvme_available_spare <= smartctl_nvme_available_spare_threshold
              for: 5m
              labels:
                severity: critical
              annotations:
                summary: "NVMe spare exhausted on {{ $labels.host }}:{{ $labels.device }}"
                description: "Drive {{ $labels.device }} ({{ $labels.serial }}) on {{ $labels.host }} has Available Spare at or below the threshold. Replace ASAP."

            - alert: SmartDriveEnduranceExceeded
              expr: smartctl_nvme_percentage_used >= 100
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "NVMe endurance exceeded on {{ $labels.host }}:{{ $labels.device }}"
                description: "Drive {{ $labels.device }} ({{ $labels.serial }}) on {{ $labels.host }} has Percentage Used >= 100% (warranty endurance exhausted). Drive is still healthy while Available Spare > threshold."

            # Any non-zero count fires: the overall SMART verdict above flips
            # only once a drive is already failing, and these are the leading
            # indicators. Same-batch drives in a single-parity pool are why
            # the bar is zero rather than a tolerance.
            - alert: SmartDriveSectorsFailing
              expr: smartctl_ata_attribute_raw{attribute_id=~"5|187|197|198"} > 0
              for: 5m
              labels:
                severity: critical
              annotations:
                summary: "REPLACE NOW: {{ $labels.host }}:{{ $labels.device }} {{ $labels.attribute_name }} = {{ $value }}"
                description: "Drive {{ $labels.device }} ({{ $labels.serial }}) on {{ $labels.host }} reports {{ $labels.attribute_name }} = {{ $value }}. This drive is failing and must be replaced now, not watched: drives with any non-zero reallocated, pending or uncorrectable count fail at many times the normal rate. Order a replacement today. Fit it in a free port and run `zpool replace <pool> <this-disk> <new-disk>` while this drive is still attached, so the pool keeps its redundancy during the resilver. Run: smartctl -a /dev/{{ $labels.device }}"

            - alert: SmartSelfTestFailed
              expr: smartctl_selftest_log_has_errors == 1
              for: 5m
              labels:
                severity: critical
              annotations:
                summary: "REPLACE NOW: SMART self-test failed on {{ $labels.host }}:{{ $labels.device }}"
                description: "Drive {{ $labels.device }} ({{ $labels.serial }}) on {{ $labels.host }} failed a SMART self-test: it could not read part of its own surface. This drive must be replaced now. Order a replacement today and `zpool replace` it while this drive is still attached. Run: smartctl -l selftest /dev/{{ $labels.device }}"

            - alert: SmartLinkCrcErrorsIncreasing
              expr: increase(smartctl_ata_attribute_raw{attribute_id="199"}[1d]) > 0
              labels:
                severity: warning
              annotations:
                summary: "SATA link errors on {{ $labels.host }}:{{ $labels.device }}"
                description: "Drive {{ $labels.device }} ({{ $labels.serial }}) on {{ $labels.host }} logged {{ $value }} new UDMA CRC errors in 24h. This is the cable, port or backplane, not the platters: reseat or swap the SATA cable before replacing the drive."

            # tiger's WD Ultrastar HC550s are rated to 60 C, and peaked at
            # 44-49 C from 2026-10-14 to 10-28.
            - alert: SmartDriveTemperatureHigh
              expr: smartctl_ata_attribute_raw{attribute_id="194"} > 55
              for: 15m
              labels:
                severity: warning
              annotations:
                summary: "{{ $labels.host }}:{{ $labels.device }} is at {{ $value }} C"
                description: "Drive {{ $labels.device }} ({{ $labels.serial }}) on {{ $labels.host }} has read above 55 C for 15 minutes, within 5 C of its rated maximum. Look for a stopped case fan or a blocked intake. Run: smartctl -l scttemp /dev/{{ $labels.device }}"

            - alert: ZfsVdevErrors
              expr: zfs_vdev_errors > 0
              for: 5m
              labels:
                severity: critical
              annotations:
                summary: "ZFS {{ $labels.type }} errors on {{ $labels.host }}:{{ $labels.pool }}/{{ $labels.vdev }}"
                description: "ZFS counted {{ $value }} {{ $labels.type }} errors on {{ $labels.vdev }} in pool {{ $labels.pool }} on {{ $labels.host }}. ZFS repaired what it could from parity, but the drive returned bad or no data. Treat this drive as failing: check its SMART attributes, and if they are also non-zero, replace it now. Run: zpool status -v {{ $labels.pool }}"

            # Neither the ATA nor the NVMe branch of smartctl-exporter
            # produced data for a drive it scanned, so every alert above is
            # silently blind to it.
            - alert: SmartAttributesMissing
              expr: |
                smartctl_device_smart_healthy
                unless on(host, device) smartctl_ata_attribute_raw
                unless on(host, device) smartctl_nvme_critical_warning
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "No SMART attributes for {{ $labels.host }}:{{ $labels.device }}"
                description: "smartctl-exporter reports a health verdict for {{ $labels.device }} ({{ $labels.serial }}) on {{ $labels.host }} but no attributes, so the failure-predicting alerts cannot fire for it. Run: smartctl -a /dev/{{ $labels.device }}"

        # Resource usage monitoring
        - name: resource_usage
          interval: 30s
          rules:
            - alert: HighCPULoad
              expr: node_load1 / count without(cpu, mode) (node_cpu_seconds_total{mode="idle"}) > 2
              for: 15m
              labels:
                severity: warning
              annotations:
                summary: "High CPU load on {{ $labels.host }}"
                description: "CPU load per core has been above 2 for 15 minutes on {{ $labels.host }}. Current load per core: {{ $value | printf \"%.2f\" }}"

            - alert: HighCPULoadCritical
              expr: node_load1 / count without(cpu, mode) (node_cpu_seconds_total{mode="idle"}) > 4
              for: 15m
              labels:
                severity: critical
              annotations:
                summary: "Critical CPU load on {{ $labels.host }}"
                description: "CPU load per core has been above 4 for 15 minutes on {{ $labels.host }}. Current load per core: {{ $value | printf \"%.2f\" }}"

            # A host that idles near a threshold crosses it both ways for
            # hours, and each dip would resolve the alert and mail it again
            # as a new one 5 minutes later.
            - alert: HighMemoryUsage
              expr: (1 - ((node_memory_MemAvailable_bytes + (node_zfs_arc_size or node_memory_MemTotal_bytes * 0)) / node_memory_MemTotal_bytes)) > 0.85
              for: 5m
              keep_firing_for: 15m
              labels:
                severity: warning
              annotations:
                summary: "High memory usage on {{ $labels.host }}"
                description: "Memory usage is above 85% on {{ $labels.host }} (excluding reclaimable ZFS ARC). Current: {{ $value | humanizePercentage }}"

            - alert: HighMemoryUsageCritical
              expr: (1 - ((node_memory_MemAvailable_bytes + (node_zfs_arc_size or node_memory_MemTotal_bytes * 0)) / node_memory_MemTotal_bytes)) > 0.95
              for: 5m
              keep_firing_for: 15m
              labels:
                severity: critical
              annotations:
                summary: "Critical memory usage on {{ $labels.host }}"
                description: "Memory usage is above 95% on {{ $labels.host }} (excluding reclaimable ZFS ARC). Current: {{ $value | humanizePercentage }}"

            - alert: HostMemoryPressure
              expr: rate(node_vmstat_pgmajfault[5m]) > 1000
              for: 5m
              labels:
                severity: warning
              annotations:
                summary: "Host under memory pressure on {{ $labels.host }}"
                description: "The host is experiencing high page fault rate ({{ $value | printf \"%.2f\" }} faults/sec), indicating memory pressure on {{ $labels.host }}"

            # Linux only: node_exporter on darwin exports neither metric.
            - alert: HostOomKill
              expr: increase(node_vmstat_oom_kill[5m]) > 0
              labels:
                severity: warning
              annotations:
                summary: "The kernel OOM-killed a process on {{ $labels.host }}"
                description: "Something on {{ $labels.host }} was killed for memory. A service that restarts cleanly afterwards trips no other alert. Find the victim with: journalctl -k | grep -i 'killed process'"

            # cogsworth has no RTC and boots with the wrong time until NTP
            # syncs, so `for:` has to outlast that.
            - alert: HostClockNotSynchronising
              expr: node_timex_sync_status == 0
              for: 30m
              labels:
                severity: warning
              annotations:
                summary: "Clock on {{ $labels.host }} is not synchronised"
                description: "The kernel reports the clock unsynchronised for 30 minutes. TLS, sops and sanoid snapshot names all trust it. Check: timedatectl timesync-status"


        # ZFS pool health and scrub freshness.
        #
        # Neither existed on any host before this group. SystemdServiceFailed
        # looks like it covers the scrub and does not: a oneshot that never
        # runs never enters `failed`, so a disabled timer, a misfire, or a
        # host that was down at the trigger are all invisible. The only
        # reliable signal is the absence of a recent success.
        #
        # Metric names matter here. zfs_zpool_* was renamed zfs_pool_* and
        # the poolname label became pool (DASHBOARD_CONVENTIONS.md, "Exporter
        # Metric Naming Mismatches"), so a rule written from memory matches
        # nothing, forever, silently.
        - name: zfs_storage
          interval: 60s
          rules:
            - alert: ZpoolNotOnline
              expr: zfs_pool_health != 0
              for: 5m
              labels:
                severity: critical
              annotations:
                summary: "Pool {{ $labels.pool }} on {{ $labels.host }} is not ONLINE"
                description: "zfs_pool_health is {{ $value }} for {{ $labels.pool }} on {{ $labels.host }} (0 ONLINE, 1 DEGRADED, 2 FAULTED, 3 OFFLINE, 4 UNAVAIL, 5 REMOVED, 6 SUSPENDED). Run `zpool status -v` there."

            # The `> 0` is load-bearing: a never-scrubbed pool reports the
            # sentinel 0, and `time() - 0` reads as 1970. ZpoolNeverScrubbed
            # is what covers that case.
            - alert: ZpoolScrubStale
              expr: (time() - (zfs_pool_scrub_end_timestamp_seconds > 0) > 45 * 86400) and on(pool, host) zfs_pool_scrub_in_progress == 0
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "Pool {{ $labels.pool }} on {{ $labels.host }} has not completed a scrub in over 45 days"
                description: "No scrub of {{ $labels.pool }} on {{ $labels.host }} has finished in 45 days and none is running. Silent corruption is only found by scrubbing, and a resilver is the worst time to discover it. Check services.zfs.autoScrub on that host."

            # Age lives in the expression, not in `for:`. The pool's creation
            # time is a fixed anchor, so the alert is due on day 7 however
            # long vmalert has been evaluating it, where a `for:` would count
            # only from the first evaluation that saw an unscrubbed pool.
            - alert: ZpoolNeverScrubbed
              expr: (zfs_pool_scrub_end_timestamp_seconds == 0) and on(pool, host) (time() - zfs_pool_creation_timestamp_seconds > 7 * 86400) and on(pool, host) zfs_pool_scrub_in_progress == 0
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "Pool {{ $labels.pool }} on {{ $labels.host }} has never been scrubbed"
                description: "{{ $labels.pool }} on {{ $labels.host }} was created over 7 days ago and has never completed a scrub. A pool that has never been read end to end has never proven it can be. Check services.zfs.autoScrub, or run `zpool scrub {{ $labels.pool }}` there once."

            # The two rules above both depend on metrics that come from a
            # textfile collector, and a collector that stops writing takes
            # its own alerts with it. This is the absence check on the
            # absence check: any host reporting pool health but no scrub
            # timestamp has lost ZpoolScrubStale without anyone noticing.
            - alert: ZpoolScrubMetricMissing
              expr: count by (host) (zfs_pool_health) unless count by (host) (zfs_pool_scrub_end_timestamp_seconds)
              for: 2h
              labels:
                severity: warning
              annotations:
                summary: "Scrub age metric missing on {{ $labels.host }}"
                description: "{{ $labels.host }} reports zfs_pool_health but no zfs_pool_scrub_end_timestamp_seconds, so ZpoolScrubStale cannot fire there. Check the zfs-scrub-exporter unit and its timer."

            # DiskSpaceLow cannot stand in for this. A dataset's filesystem
            # size is its own usage plus the whole pool's free space, so the
            # ratio it checks stays high until the pool is nearly out: on
            # tiger, /mnt/media reaches its 5% line at about 97% allocated.
            # This is the same ratio as `zpool list` CAP.
            - alert: ZpoolCapacityHigh
              expr: zfs_pool_allocated_bytes / zfs_pool_size_bytes > 0.85
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "Pool {{ $labels.pool }} on {{ $labels.host }} is {{ $value | humanizePercentage }} allocated"
                description: "{{ $labels.pool }} on {{ $labels.host }} is past 85% allocated, and the per-dataset DiskSpaceLow rules fire only near full. Prune, or plan capacity. Check: zpool list {{ $labels.pool }}; zfs list -o name,used,usedbysnapshots -r {{ $labels.pool }}"

            # ZpoolCapacityHigh mails once a day, and one night of downloads
            # took storage from 83% to 95.8% allocated on 2026-10-13, with
            # about 200G of usable space left.
            - alert: ZpoolCapacityCritical
              expr: zfs_pool_allocated_bytes / zfs_pool_size_bytes > 0.95
              for: 15m
              labels:
                severity: critical
              annotations:
                summary: "Pool {{ $labels.pool }} on {{ $labels.host }} is {{ $value | humanizePercentage }} allocated"
                description: "{{ $labels.pool }} on {{ $labels.host }} is past 95% allocated, a few hundred GB from writes failing. Stop whatever is writing (a download burst into scratch-big, a replica) before pruning. Check: zfs list -o name,used,usedbysnapshots,avail -r {{ $labels.pool }}"

        # Tier 2 of docs/backup-strategy.md: tiger snapshots, pika pulls.
        #
        # Freshness is measured the same way on both ends, so the pair says
        # which end broke. Stale on pika alone is replication; stale on both
        # is sanoid on tiger. Nothing here watches a syncoid exit code, for
        # the reason the doc gives under "Why none of it watches an exit
        # code", which the ordering below encodes: a leg that never runs
        # never fails.
        - name: backup_replication
          interval: 60s
          rules:
            # Ordered by what fails first. Empty and missing come before
            # stale because both delete the timestamp series outright, and
            # a staleness rule with nothing to subtract from matches
            # nothing at all rather than firing.
            - alert: BackupReplicaDatasetMissing
              expr: absent(zfs_dataset_snapshot_count{host="pika",dataset="tank/photos"}) or absent(zfs_dataset_snapshot_count{host="pika",dataset="tank/backups"}) or absent(zfs_dataset_snapshot_count{host="pika",dataset="tank/projects"})
              for: 1h
              labels:
                severity: critical
              annotations:
                summary: "Backup dataset {{ $labels.dataset }} is gone from pika"
                description: "{{ $labels.dataset }} reports no snapshot metrics at all on pika. Either the dataset was destroyed, or zfs-snapshot-exporter is not writing. Both leave every other rule in this group matching nothing. Check `zfs list -r tank` and `systemctl status zfs-snapshot-exporter` on pika."

            - alert: BackupReplicaEmpty
              expr: zfs_dataset_snapshot_count{host="pika",dataset=~"tank/(photos|backups|projects)"} == 0
              for: 2h
              labels:
                severity: critical
              annotations:
                summary: "Backup dataset {{ $labels.dataset }} on pika holds no snapshots"
                description: "{{ $labels.dataset }} exists on pika but holds zero snapshots, so the second copy of this data does not exist. sanoid on pika prunes and never creates, so it cannot refill this on its own. Check syncoid and pika's retention against tiger's."

            - alert: BackupReplicaStale
              expr: time() - zfs_dataset_latest_snapshot_timestamp_seconds{host="pika",dataset=~"tank/(photos|backups|projects)"} > 36 * 3600
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "Backup of {{ $labels.dataset }} on pika is over 36 hours old"
                description: "The newest snapshot in {{ $labels.dataset }} on pika is more than 36 hours old, against a daily syncoid timer. If the matching storage dataset on tiger is fresh, replication is the broken end: check `systemctl status syncoid-storage-*` on pika."

            - alert: BackupReplicaCriticallyStale
              expr: time() - zfs_dataset_latest_snapshot_timestamp_seconds{host="pika",dataset=~"tank/(photos|backups|projects)"} > 72 * 3600
              for: 1h
              labels:
                severity: critical
              annotations:
                summary: "Backup of {{ $labels.dataset }} on pika is over 72 hours old"
                description: "The newest snapshot in {{ $labels.dataset }} on pika is more than 72 hours old. Three daily runs have now failed to land anything. Treat the second copy as not current."

            # tiger's own snapshots, because pika can only be as fresh as
            # what it is pulling from.
            - alert: BackupSourceSnapshotsStale
              expr: time() - zfs_dataset_latest_snapshot_timestamp_seconds{host="tiger",dataset=~"storage/(photos|backups|projects)"} > 36 * 3600
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "Snapshots of {{ $labels.dataset }} on tiger are over 36 hours old"
                description: "sanoid on tiger has not made a snapshot of {{ $labels.dataset }} in over 36 hours, against an hourly-and-daily policy. pika replicates snapshots and creates none of its own, so this staleness reaches the backup too. Check `systemctl status sanoid` on tiger."

            # The rules above see a chain that stopped. These three see
            # history being taken away while new snapshots keep arriving.
            - alert: BackupSnapshotsMassLoss
              expr: zfs_dataset_snapshot_count{host=~"tiger|pika",dataset=~"(storage|tank)/(photos|backups|projects)"} < 0.5 * max_over_time(zfs_dataset_snapshot_count{host=~"tiger|pika",dataset=~"(storage|tank)/(photos|backups|projects)"}[3d])
              for: 10m
              labels:
                severity: critical
              annotations:
                summary: "{{ $labels.dataset }} on {{ $labels.host }} lost over half its snapshots"
                description: "{{ $labels.dataset }} on {{ $labels.host }} holds {{ $value }} snapshots, under half its 3-day high. sanoid prunes a few per period, never half, so something destroyed them. Read `zpool history -il` on {{ $labels.host }} for the destroys. If it is tiger, stop the next syncoid run on pika until you know why: pika still holds what tiger lost."

            # used, not referenced: it counts snapshot space, so it drops when
            # history is destroyed rather than when files are deleted, which
            # snapshots absorb. projects is left out because emptying it is
            # its lifecycle: a shipped project's last snapshot ageing out is
            # meant to free most of the dataset.
            - alert: BackupDatasetShrank
              expr: zfs_dataset_used_bytes{host=~"tiger|pika",name=~"(storage|tank)/(photos|backups)"} < 0.8 * max_over_time(zfs_dataset_used_bytes{host=~"tiger|pika",name=~"(storage|tank)/(photos|backups)"}[3d])
              for: 30m
              labels:
                severity: warning
              annotations:
                summary: "{{ $labels.name }} on {{ $labels.host }} shrank by over 20% in 3 days"
                description: "{{ $labels.name }} on {{ $labels.host }} uses under 80% of its 3-day high. These datasets only grow, and space comes back only as snapshots go. A monthly or yearly prune on tiger releasing a long-deleted tree can do this once; anything else means snapshots were destroyed. Compare `zfs list -t snapshot` against BackupSnapshotsMassLoss and read `zpool history -il` on {{ $labels.host }}."

            # A snapshot dated ahead pins latest_snapshot_timestamp in the
            # future, so BackupReplicaStale and BackupSourceSnapshotsStale go
            # quiet until the wall clock catches up with it.
            - alert: BackupSnapshotInFuture
              expr: zfs_dataset_latest_snapshot_timestamp_seconds{host=~"tiger|pika",dataset=~"(storage|tank)/(photos|backups|projects)"} - time() > 3600
              for: 10m
              labels:
                severity: critical
              annotations:
                summary: "Newest snapshot of {{ $labels.dataset }} on {{ $labels.host }} is dated in the future"
                description: "The newest snapshot of {{ $labels.dataset }} on {{ $labels.host }} is {{ $value | humanizeDuration }} ahead of now, so the staleness rules for it cannot fire. pika takes creation times from tiger's stream, so check tiger's clock first (`timedatectl`), then find the snapshot with `zfs list -t snapshot -o name,creation -s creation {{ $labels.dataset }}`."

        # The offsite tier, tier 3 of docs/backup-strategy.md. Same ordering
        # as backup_replication above: absence first, because a push that
        # never runs publishes nothing to be stale about.
        #
        # Two prefixes, not three. tank/projects is replicated but never
        # pushed to the archive bucket, so it has no s3-archive-push unit and
        # therefore no prefix label to match on. Every rule here is keyed on
        # a series the push units emit, so its absence is silent rather than
        # a permanently firing alert. Adding a projects prefix here without
        # first adding the push unit on pika would invert that.
        #
        # The project offsite copy goes to a different bucket, pushed by hand
        # from trex, and is not watched here at all. Nothing off-fleet is.
        # See the backup doc's What is left.
        #
        # These rules go quiet during an initial seed, which legitimately runs
        # for days before recording a first success. S3ArchivePushStale also
        # stays quiet for as long as a push is genuinely running. For anything
        # else that outlives a threshold here, reach for a silence rather than
        # a lower number.
        - name: offsite_archive
          interval: 60s
          rules:
            - alert: S3ArchivePushNeverSucceeded
              expr: absent(s3_archive_push_last_success_timestamp_seconds{host="pika",prefix="photos"}) or absent(s3_archive_push_last_success_timestamp_seconds{host="pika",prefix="backups"})
              for: 24h
              labels:
                severity: warning
              annotations:
                summary: "Offsite push for one prefix has never recorded a success"
                description: "No s3_archive_push_last_success_timestamp_seconds series exists for one of the two prefixes, so that half of the offsite copy may not exist at all. Expected while a prefix is still seeding. Otherwise check `systemctl status s3-archive-push-*` on pika: the unit refuses to run against an unmounted dataset, which is the usual cause."

            # The unless guard separates "the push is dead" from "the push is
            # still running". s3-archive-push writes its metrics only after
            # the sync returns, so last_success on its own reads a 30-hour
            # bulk import as a 30-hour outage; against the 1MB/s cap a push
            # carrying one legitimately outlives the 36h threshold.
            - alert: S3ArchivePushStale
              expr: |-
                (time() - s3_archive_push_last_success_timestamp_seconds{host="pika"} > 36 * 3600)
                unless on (prefix)
                label_replace(
                  node_systemd_unit_state{host="pika",state="active",name=~"s3-archive-push-.*\\.service"} == 1,
                  "prefix", "$1", "name", "s3-archive-push-(.*)\\.service")
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "Offsite push of {{ $labels.prefix }}/ is over 36 hours old"
                description: "The last clean sync of {{ $labels.prefix }}/ to the archive bucket is more than 36 hours old and no push is running now, against a daily timer. pika still holds the second copy, so this is not yet data loss, only loss of the offsite one. Check `journalctl -u s3-archive-push-{{ $labels.prefix }}` on pika."

            - alert: S3ArchivePushCriticallyStale
              expr: time() - s3_archive_push_last_success_timestamp_seconds{host="pika"} > 96 * 3600
              for: 1h
              labels:
                severity: critical
              annotations:
                summary: "Offsite push of {{ $labels.prefix }}/ is over 96 hours old"
                description: "Four daily runs have failed to complete a sync of {{ $labels.prefix }}/. Treat the offsite copy as not current: anything imported since then exists only in the house."

            # Fires on an initial seed too, which is 100% by definition.
            - alert: S3ArchivePushMassUpload
              expr: s3_archive_push_uploaded_objects{host="pika"} > 0.05 * s3_archive_push_source_objects{host="pika"}
              for: 5m
              labels:
                severity: warning
              annotations:
                summary: "Offsite push rewrote {{ $value }} objects under {{ $labels.prefix }}/"
                description: "The last push of {{ $labels.prefix }}/ uploaded more than 5% of the prefix's objects. A bulk import explains it. Otherwise the source was rewritten under the push (encryption, a mass touch, a wrong mount), and every overwrite starts the good version's noncurrent clock. Read `journalctl -u s3-archive-push-{{ $labels.prefix }}` on pika and compare the tree against a snapshot on tiger before the next run."

            - alert: S3ArchiveObjectsMissing
              expr: s3_reconcile_missing_objects{host="pika"} > 0
              for: 6h
              labels:
                severity: critical
              annotations:
                summary: "{{ $value }} files under {{ $labels.prefix }}/ are absent from the archive bucket"
                description: "Reconciliation found source files with no object in the bucket, which means the sync believes it is current while the offsite copy is not. This is the failure the whole tier exists to prevent. Run `systemctl start s3-archive-reconcile-{{ $labels.prefix }}` on pika and read its journal to list them; that unit reports without deleting."

            - alert: S3ArchivePruneBlocked
              expr: s3_reconcile_prune_blocked{host="pika"} > 0
              for: 5m
              labels:
                severity: warning
              annotations:
                summary: "Offsite prune of {{ $labels.prefix }}/ refused to run"
                description: "The orphan count exceeded the safety threshold, so nothing was deleted. Either a genuinely large cull happened, or the source listing is wrong. Confirm the dataset is mounted and holds what you expect before overriding by hand."

            - alert: S3ReconcileStale
              expr: time() - s3_reconcile_last_run_timestamp_seconds{host="pika"} > 14 * 24 * 3600
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "Offsite reconciliation of {{ $labels.prefix }}/ has not run in 14 days"
                description: "Nothing has compared the bucket against the source in two weeks, against a weekly timer. Both S3ArchiveObjectsMissing and the orphan count are computed here, so this rule going quiet takes those with it."

            # S3ReconcileStale subtracts from a series that only exists after a
            # first successful run, so it cannot fire before one.
            - alert: S3ReconcileNeverRan
              expr: absent(s3_reconcile_last_run_timestamp_seconds{host="pika",prefix="photos"}) or absent(s3_reconcile_last_run_timestamp_seconds{host="pika",prefix="backups"})
              for: 8d
              labels:
                severity: warning
              annotations:
                summary: "Offsite reconciliation for one prefix has never recorded a run"
                description: "No s3_reconcile_last_run_timestamp_seconds series exists for one of the two prefixes. The timers are weekly, photos on Sunday and backups on Monday, so 8 days is one full cycle plus slack. Check `systemctl status s3-archive-prune-photos s3-archive-prune-backups` on pika."

        # Windows machines mirroring into storage/backups with Syncthing
        # (docs/windows-backup.md). Once the files land, tiger's snapshots,
        # pika and the S3 tier already cover them and the groups above already
        # watch that. The only leg with no coverage is the laptop, and it is
        # the one leg nothing in this fleet controls, so there is no unit to
        # fail here when it stops.
        - name: windows_backup
          interval: 60s
          rules:
            # 14 days rather than the 36h of every other backup here: the
            # machine is a laptop that travels, and tiger is reachable only
            # from home, so a two-week trip is a healthy gap.
            #
            # `> 0` is load-bearing for the same reason it is in ZpoolScrubStale
            # above: a machine never synced reports the sentinel 0 and
            # `time() - 0` reads as 1970. WindowsBackupNeverSucceeded covers
            # that case.
            - alert: WindowsBackupStale
              expr: time() - (windows_backup_last_success_timestamp_seconds{host="tiger"} > 0) > 14 * 86400
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "Windows backup of {{ $labels.machine }} is over 14 days old"
                description: "tiger has not seen {{ $labels.machine }} connected and fully synced in over 14 days. A long trip explains it. So does Syncthing no longer starting at logon on the laptop, its folders paused or no longer send-only, or a full pool on tiger. Check `systemctl status syncthing` on tiger and the Syncthing web UI on the laptop. Whatever that laptop has created since then exists only on it."

            # Age in the expression rather than in `for:`, for the reason
            # ZpoolNeverScrubbed gives above. The directory mtime is the grace
            # anchor, so provisioning a machine on tiger does not alert before
            # anyone could have set the PC up.
            - alert: WindowsBackupNeverSucceeded
              expr: (windows_backup_last_success_timestamp_seconds{host="tiger"} == 0) and on(machine) (time() - windows_backup_target_mtime_seconds{host="tiger"} > 7 * 86400)
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "Windows backup of {{ $labels.machine }} has never synced"
                description: "/mnt/backups/{{ $labels.machine }} was created over 7 days ago and tiger has never seen that machine connected and fully synced. Either its device ID is still null in windowsBackupDirs in tiger/configuration.nix, or the laptop never accepted the folders. docs/windows-backup.md has the client setup."

            - alert: WindowsBackupExporterMissing
              expr: absent(windows_backup_last_success_timestamp_seconds{host="tiger"})
              for: 2h
              labels:
                severity: warning
              annotations:
                summary: "Windows backup freshness metric missing on tiger"
                description: "No windows_backup_last_success_timestamp_seconds series exists at all, so every rule in this group matches nothing. This is the absence check on the absence check. Run `systemctl status win-backup-exporter` and check its timer on tiger."

        # trex pushes ~/src as git bundles into storage/backups. A fail-safe,
        # so one permissive warning and no never-succeeded rule.
        - name: git_backup
          interval: 60s
          rules:
            # Wall time alone would fire on a laptop shut for a fortnight, so
            # the guard counts awake time: one `up` sample per 15s scrape
            # (darwin_modules/monitoring-agent.nix), none while asleep.
            # last_over_time keeps a firing alert from resolving on each sleep.
            - alert: GitReposBackupStale
              expr: |-
                (time() - last_over_time(backup_git_repos_last_success_timestamp_seconds{host="trex"}[1d]) > 3 * 86400)
                and on (host)
                (count_over_time(up{host="trex",job="node"}[3d]) * 15 > 8 * 3600)
              for: 30m
              labels:
                severity: warning
              annotations:
                summary: "trex has not backed up ~/src in over 3 days"
                description: "backup-git-repos has not pushed to tiger in over 3 days, while trex was awake for more than 8 of them, against four runs a day. Check ~/Library/Logs/backup-git-repos.log on trex, then run `launchctl kickstart gui/$(id -u)/org.ondy.backup-git-repos`."

        # tiger, pika and trex each land a daily snapshot of their shell
        # history in /mnt/backups/kyle/histdb on tiger. histdb-backup exits 0
        # when it finds no database, so success is the timestamp it writes
        # after a snapshot lands, never an exit code.
        - name: histdb_backup
          interval: 60s
          rules:
            - alert: HistdbBackupStale
              expr: time() - histdb_backup_last_success_timestamp_seconds{host=~"tiger|pika"} > 2 * 86400
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "Shell history backup from {{ $labels.host }} is over 2 days old"
                description: "histdb-backup on {{ $labels.host }} has not landed a snapshot in /mnt/backups/kyle/histdb on tiger in over 2 days, against a daily timer. A missing ~/.histdb/zsh-history.db exits 0 and leaves the unit green, so read the output rather than the status: `journalctl -u histdb-backup` on {{ $labels.host }}."

            # Same awake-time guard as GitReposBackupStale, scaled to one run a
            # day. launchd runs a calendar interval missed in sleep on wake.
            - alert: HistdbBackupStale
              expr: |-
                (time() - last_over_time(histdb_backup_last_success_timestamp_seconds{host="trex"}[1d]) > 2 * 86400)
                and on (host)
                (count_over_time(up{host="trex",job="node"}[2d]) * 15 > 6 * 3600)
              for: 30m
              labels:
                severity: warning
              annotations:
                summary: "Shell history backup from {{ $labels.host }} is over 2 days old"
                description: "histdb-backup on trex has not pushed to tiger in over 2 days, while trex was awake for more than 6 hours of them. The push rides the session ssh-agent, so a run before the first interactive ssh of a boot fails. Check ~/Library/Logs/histdb-backup.log on trex, then run `launchctl kickstart gui/$(id -u)/org.ondy.histdb-backup`."

            # Each run overwrites the copy on tiger, so a wiped or truncated
            # database replaces the good one the next day and only the
            # dataset's ZFS snapshots still hold it. last_over_time keeps
            # trex's series through sleep. Clears once the 7d window holds
            # only the smaller count.
            - alert: HistdbHistoryShrank
              expr: last_over_time(histdb_backup_rows[1d]) < 0.9 * max_over_time(histdb_backup_rows[7d])
              labels:
                severity: warning
              annotations:
                summary: "Shell history on {{ $labels.host }} lost over a tenth of its rows"
                description: "The last histdb snapshot from {{ $labels.host }} holds {{ $value }} commands, under 90% of its peak this week, and that snapshot has replaced the larger one in /mnt/backups/kyle/histdb on tiger. Restore {{ $labels.host }}.db from a ZFS snapshot of that dataset before the snapshots holding the larger copy are pruned."

            # The rules above subtract from a series that exists only after a
            # first success, so a host that has never succeeded, or whose unit
            # lacks TEXTFILE_DIR, matches none of them. One rule per host for
            # the reason HostAbsent gives. A day plus slack covers the wait
            # for the first run after a deploy.
            - alert: HistdbBackupMetricMissing
              expr: absent(histdb_backup_last_success_timestamp_seconds{host="tiger"})
              for: 26h
              labels:
                severity: warning
              annotations:
                summary: "No shell history backup metric from {{ $labels.host }}"
                description: "No histdb_backup_last_success_timestamp_seconds series exists for {{ $labels.host }}, so HistdbBackupStale cannot fire there. Either histdb-backup has never landed a snapshot since it began exporting, or the unit does not set TEXTFILE_DIR. Check `journalctl -u histdb-backup` on {{ $labels.host }}."

            - alert: HistdbBackupMetricMissing
              expr: absent(histdb_backup_last_success_timestamp_seconds{host="pika"})
              for: 26h
              labels:
                severity: warning
              annotations:
                summary: "No shell history backup metric from {{ $labels.host }}"
                description: "No histdb_backup_last_success_timestamp_seconds series exists for {{ $labels.host }}, so HistdbBackupStale cannot fire there. Either histdb-backup has never landed a snapshot since it began exporting, or the unit does not set TEXTFILE_DIR. Check `journalctl -u histdb-backup` on {{ $labels.host }}."

            # absent_over_time rather than absent, so trex sleeping does not
            # reset the `for:`.
            - alert: HistdbBackupMetricMissing
              expr: |-
                absent_over_time(histdb_backup_last_success_timestamp_seconds{host="trex"}[2d])
                and on (host)
                (count_over_time(up{host="trex",job="node"}[2d]) * 15 > 6 * 3600)
              for: 1d
              labels:
                severity: warning
              annotations:
                summary: "No shell history backup metric from {{ $labels.host }}"
                description: "trex has reported no histdb_backup_last_success_timestamp_seconds in 2 days while awake for more than 6 hours of them, so HistdbBackupStale cannot fire there. Either the push has never succeeded since it began exporting, or the agent does not set TEXTFILE_DIR. Check ~/Library/Logs/histdb-backup.log on trex."

        # tiger pulls kyle@ondy.org, kyle@ondy.me and kyleondy@gmail.com into
        # /mnt/backups/kyle/mail every hour.
        - name: mail_backup
          interval: 60s
          rules:
            - alert: MailBackupStale
              expr: time() - mail_backup_last_success_timestamp_seconds{host="tiger"} > 6 * 3600
              for: 30m
              labels:
                severity: warning
              annotations:
                summary: "Mail backup on tiger is over 6 hours old"
                description: "mail-backup has not pulled every account into /mnt/backups/kyle/mail in over 6 hours, against an hourly timer; one failing account holds back the whole run. Check `journalctl -u mail-backup` on tiger; a rotated password lands in shared-tiger-trex.yaml for both hosts."

            # Same reason as HistdbBackupMetricMissing.
            - alert: MailBackupMetricMissing
              expr: absent(mail_backup_last_success_timestamp_seconds{host="tiger"})
              for: 2h
              labels:
                severity: warning
              annotations:
                summary: "No mail backup metric from {{ $labels.host }}"
                description: "No mail_backup_last_success_timestamp_seconds series exists for tiger, so MailBackupStale cannot fire. Either mail-backup has never succeeded, or the unit does not set TEXTFILE_DIR. Check `journalctl -u mail-backup` on tiger."

        # tiger pulls the UDM Pro's newest Network and Protect backups into
        # /mnt/backups/apps/udm daily. The timestamp is when the UDM wrote the
        # file, so a UDM that stops writing backups ages it the same as a
        # failed pull.
        - name: udm_backup
          interval: 60s
          rules:
            - alert: UdmBackupStale
              expr: time() - udm_backup_file_timestamp_seconds{host="tiger"} > 2 * 86400
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "UDM {{ $labels.file }} backup on tiger is over 2 days old"
                description: "The newest UDM {{ $labels.file }} backup in /mnt/backups/apps/udm on tiger was written over 2 days ago, against a daily backup and a daily pull. Run `journalctl -u udm-backup` on tiger. If the pull succeeds, the UDM stopped writing: check the dates in /data/unifi/data/backup/autobackup or /etc/unifi-protect/backups on it. A reset UDM loses the forced-command key; docs/backup-strategy.md has the line to restore."

            # Same reason as HistdbBackupMetricMissing.
            - alert: UdmBackupMetricMissing
              expr: absent(udm_backup_file_timestamp_seconds{host="tiger",file="network"})
              for: 26h
              labels:
                severity: warning
              annotations:
                summary: "No UDM backup metric from tiger"
                description: "No udm_backup_file_timestamp_seconds series exists for tiger, so UdmBackupStale cannot fire. Either udm-backup has never succeeded, or the unit does not set TEXTFILE_DIR. Check `journalctl -u udm-backup` on tiger."

        # tiger copies Jellyfin's watch history into /mnt/backups/apps/jellyfin
        # nightly; the root disk it comes from has no other backup.
        - name: jellyfin_history_backup
          interval: 60s
          rules:
            - alert: JellyfinHistoryBackupStale
              expr: time() - jellyfin_history_backup_last_success_timestamp_seconds{host="tiger"} > 2 * 86400
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "Jellyfin watch history backup on tiger is over 2 days old"
                description: "jellyfin-history-backup has not copied the watch history into /mnt/backups/apps/jellyfin in over 2 days, against a nightly timer. Check `journalctl -u jellyfin-history-backup` on tiger. A schema change in a Jellyfin upgrade fails the sqlite3 export; the queries are in nix/modules/nix_modules/jellyfin.nix."

            # Same reason as HistdbBackupMetricMissing.
            - alert: JellyfinHistoryBackupMetricMissing
              expr: absent(jellyfin_history_backup_last_success_timestamp_seconds{host="tiger"})
              for: 26h
              labels:
                severity: warning
              annotations:
                summary: "No Jellyfin watch history backup metric from tiger"
                description: "No jellyfin_history_backup_last_success_timestamp_seconds series exists for tiger, so JellyfinHistoryBackupStale cannot fire. Either jellyfin-history-backup has never succeeded, or the unit does not set TEXTFILE_DIR. Check `journalctl -u jellyfin-history-backup` on tiger."

        # launchd agents on trex. While it sleeps its vmagent stops pushing
        # and these series go stale. Through a DarkWake vmagent keeps pushing
        # while the agents may not run, so a staleness rule here also requires
        # a full wake in the last 3 minutes (full-wake in trex's
        # configuration.nix), or no full-wake metric at all.
        - name: launchd_agents
          interval: 60s
          rules:
            # mlx-openai-server is on demand and mlx-auto-stop stops it on
            # purpose, so a stopped server is normal. A job missing from
            # launchd entirely is not, and nothing registers it until the next
            # activation.
            - alert: MlxAgentNotLoaded
              expr: mlx_agent_loaded{host="trex"} == 0
              for: 30m
              labels:
                severity: warning
              annotations:
                summary: "mlx-openai-server is not registered with launchd on {{ $labels.host }}"
                description: "launchd on trex has no org.ondy.mlx-openai-server job, so neither `mlx start` nor search-mail can start the server. A deploy that ran while the server was up leaves it this way. On trex run `launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/org.ondy.mlx-openai-server.plist`, then `mlx status`."

            # The gauge outlives its writer, holding its last value, so a dead
            # mlx-auto-stop shows only as the file's age. It rewrites the file
            # every 30 seconds.
            - alert: MlxAgentMetricMissing
              expr: |-
                (absent(mlx_agent_loaded{host="trex"}) and on (host) (up{host="trex",job="node"} == 1))
                or
                (
                  (time() - node_textfile_mtime_seconds{host="trex",file=~".*/mlx_agent.prom"} > 600)
                  and on (host)
                  ((time() - darwin_full_wake_timestamp_seconds{host="trex"} < 180) or absent(darwin_full_wake_timestamp_seconds{host="trex"}))
                )
              for: 30m
              labels:
                severity: warning
              annotations:
                summary: "mlx_agent_loaded is missing or stale on {{ $labels.host }}"
                description: "mlx-auto-stop has not written mlx_agent.prom in over 10 minutes, so MlxAgentNotLoaded cannot fire. The watcher agent is the likely casualty of the same failed bootstrap. Check `launchctl print gui/$(id -u)/org.ondy.mlx-auto-stop` and ~/Library/Logs/mlx-auto-stop.log on trex."

            # A wake waits out the rest of the 15 minute StartInterval, and the
            # first run after it can beat the network up, so `for:` is an hour.
            - alert: MbsyncStale
              expr: |-
                (time() - mbsync_last_success_timestamp_seconds{host="trex"} > 2 * 3600)
                and on (host)
                ((time() - darwin_full_wake_timestamp_seconds{host="trex"} < 180) or absent(darwin_full_wake_timestamp_seconds{host="trex"}))
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "{{ $labels.host }} has not synced mail in over 2 hours"
                description: "mbsync and notmuch new have not both completed on trex in over 2 hours of it being awake, against a 15 minute interval. Check ~/Library/Logs/mbsync.log on trex, then run `launchctl kickstart gui/$(id -u)/org.ondy.mbsync`."

            # RunAtLoad writes the first timestamp at login, so absence while
            # trex is reporting means no run has succeeded since.
            - alert: MbsyncMetricMissing
              expr: absent(mbsync_last_success_timestamp_seconds{host="trex"}) and on (host) (up{host="trex",job="node"} == 1)
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "No mail sync metric from {{ $labels.host }}"
                description: "trex is reporting but has no mbsync_last_success_timestamp_seconds, so MbsyncStale cannot fire. Either no sync has succeeded since the agent was loaded, or org.ondy.mbsync is not loaded. Check ~/Library/Logs/mbsync.log and `launchctl print gui/$(id -u)/org.ondy.mbsync` on trex."

        # SMART health, scrub age and backup freshness all arrive this way.
        # node_exporter drops a file it cannot parse and keeps serving the
        # rest, so a broken producer costs its alerts in silence:
        # test-youtube-metrics.prom did that on tiger for nine months.
        - name: textfile_collector
          interval: 60s
          rules:
            - alert: NodeTextfileCollectorFailing
              expr: node_textfile_scrape_error != 0
              for: 30m
              labels:
                severity: warning
              annotations:
                summary: "node_exporter textfile collector failing on {{ $labels.host }}"
                description: "At least one .prom file in /var/lib/prometheus-node-exporter-text-files on {{ $labels.host }} is unreadable or malformed, and every metric in it is absent. The file name is in the error: journalctl -u prometheus-node-exporter | grep textfile"

        # Read from caddy-cert-probe, which asks Caddy for every cert it is
        # configured to serve. security.acme renews with a third of the
        # lifetime left (lego --dynamic), so a quarter left means renewal has
        # been failing for a twelfth of the lifetime: about a week on a 90
        # day cert. Caddy keeps serving a cert after it expires, so the probe
        # still sees it.
        - name: tls_certificates
          interval: 60s
          rules:
            - alert: TLSCertExpired
              expr: tls_cert_not_after_timestamp_seconds < time()
              labels:
                severity: critical
              annotations:
                summary: "TLS cert for {{ $labels.name }} on {{ $labels.host }} has expired"
                description: "Caddy is serving an expired cert for {{ $labels.name }}, so every client rejects it. The renewal error is in journalctl -u 'acme-order-renew-*'."

            - alert: TLSCertRenewalOverdue
              expr: (tls_cert_not_after_timestamp_seconds - time()) / (tls_cert_not_after_timestamp_seconds - tls_cert_not_before_timestamp_seconds) < 0.25 and tls_cert_not_after_timestamp_seconds >= time()
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "TLS cert for {{ $labels.name }} on {{ $labels.host }} is overdue for renewal"
                description: "{{ $labels.name }} has under a quarter of its lifetime left, and security.acme should have renewed it at a third. The ACME error is in journalctl -u 'acme-order-renew-*'."

            - alert: TLSCertProbeFailing
              expr: tls_cert_probe_success == 0
              for: 30m
              labels:
                severity: warning
              annotations:
                summary: "No cert served for {{ $labels.name }} on {{ $labels.host }}"
                description: "A TLS handshake to 127.0.0.1:443 with SNI {{ $labels.name }} returned no cert, so its expiry is unknown. Its vhost may lack useACMEHost, or no order has succeeded yet; check systemctl --failed 'acme-*' and journalctl -u caddy | grep {{ $labels.name }}."

            # The three rules above go quiet if the probe stops writing.
            - alert: TLSCertProbeStale
              expr: (time() - tls_cert_probe_timestamp_seconds > 3600) or (count by (host) (caddy_config_last_reload_successful) unless count by (host) (tls_cert_probe_timestamp_seconds))
              for: 30m
              labels:
                severity: warning
              annotations:
                summary: "TLS cert probe has not run on {{ $labels.host }}"
                description: "{{ $labels.host }} runs Caddy but has no cert expiry metrics from the last hour, so TLSCertExpired cannot fire there. Check systemctl status caddy-cert-probe.timer caddy-cert-probe.service."

        # ddns-route53 holds only the ondy.org and kyleondy.com apex A records.
        # Every other public name, *.apps included, is a CNAME chain ending at
        # home.1ella.com, which the UniFi console keeps current (tf/dns.tf).
        # The match is the updater's own current_ip against the WAN IP, since
        # svc.ddns cannot read the records back (tf/iam.tf).
        - name: ddns
          interval: 60s
          rules:
            - alert: DdnsRecordsMismatch
              expr: ddns_route53_records_match_wan_ip == 0
              for: 15m
              labels:
                severity: warning
              annotations:
                summary: "Route53 apex records do not match the WAN IP of {{ $labels.host }}"
                description: "The WAN IP changed and at least one UPSERT failed, so ondy.org or kyleondy.com still resolves to the old address and the bare domain cannot reach Caddy. The aws error is in journalctl -u ddns-route53 on {{ $labels.host }}; AccessDenied points at the svc.ddns policy in tf/iam.tf."

            - alert: UnifiDdnsMismatch
              expr: ddns_unifi_record_matches_wan_ip == 0
              for: 30m
              labels:
                severity: warning
              annotations:
                summary: "{{ $labels.record }} does not resolve to the WAN IP of {{ $labels.host }}"
                description: "Every *.apps.ondy.org name, photos.ondy.org, www.kyleondy.com and the rest of the CNAMEs through tiger.infra.ondy.org end at {{ $labels.record }}, so they reach the old address instead of Caddy. The UniFi console's own Dynamic DNS owns this record, not ddns-route53, so the fix is in UniFi Network. journalctl -u ddns-route53 on {{ $labels.host }} logs what 1.1.1.1 returned; a timeout there means the lookup failed, not the record."

            # A 0 is DdnsRecordsMismatch's to report, so this one fires only
            # while the gauge still claims a match: every WAN IP echo service
            # failing, or the timer stopping.
            - alert: DdnsStale
              expr: (time() - ddns_route53_last_success_timestamp_seconds > 1800 unless ddns_route53_records_match_wan_ip == 0) or absent(ddns_route53_records_match_wan_ip{host="tiger"})
              for: 15m
              labels:
                severity: warning
              annotations:
                summary: "ddns-route53 has not checked the WAN IP on {{ $labels.host }} in 30 minutes"
                description: "A WAN IP change would go unpublished, and neither DdnsRecordsMismatch nor UnifiDdnsMismatch can fire. If journalctl -u ddns-route53 on {{ $labels.host }} says it could not determine the WAN IP, the internet link or all three echo services are down; if it is empty, check systemctl status ddns-route53.timer."

        # SystemdServiceFailed already catches a run that exits non-zero. These
        # two cover what it cannot see: a run that succeeds while fetching
        # nothing, and a sweeper that dies and freezes the gauge the first rule
        # reads. Ordering matters, so the sweeper rule fires first at 48h and
        # answers "is the metric even live" before the stall rule speaks.
        - name: audio_language
          interval: 60s
          rules:
            - alert: AudioLanguageSweepStale
              expr: time() - media_audio_sweep_timestamp_seconds > 172800
              for: 30m
              labels:
                severity: warning
              annotations:
                summary: "Audio language sweep has not run in 48h on {{ $labels.host }}"
                description: "The sweep writes every media_audio_* metric, so while it is down MediaAudioNotEnglish below is reading a stale count rather than the library as it stands. Fix this one first: systemctl status audio-language-sweep on {{ $labels.host }}."

            - alert: MediaAudioNotEnglish
              expr: media_audio_no_english_file > 0
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "No English audio: {{ $labels.path }}"
                description: >-
                  A release can parse clean on its name and still carry audio
                  in another language, which is only visible in the container.
                  One alert per file, grouped by alertname into a single mail.
                  A title whose own originalLanguage is not English is skipped,
                  so this is a file that should have English and does not.
                  Import-time verdicts:
                  `journalctl -t audio-language-check | grep FAIL` on
                  {{ $labels.host }}, and the sweep logs every path it flags
                  under the audio-language-sweep unit. The sweep names at most
                  50 files as series and says so in its log when it truncates;
                  media_audio_no_english_files carries the full count.

            - alert: MediaAudioDtsDefault
              expr: media_audio_dts_default_file > 0
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "DTS default audio: {{ $labels.path }}"
                description: >-
                  The track Jellyfin plays by default is DTS, which the Rokus
                  fail before the first frame with no transcode fallback. The
                  import hook and the sweep both try to add an AC3 default, so
                  this is a file they could not fix: not matroska, or a
                  failed encode, mux or check.
                  `journalctl -t audio-language-check | grep COMPAT` on
                  {{ $labels.host }} gives the reason, and
                  `audio-language-check --compat <path>` retries it.
                  media_audio_dts_default_files carries the count beyond the
                  first 50.

            # The sweep reads tags, so it passes a file tagged English that
            # whisper heard otherwise at import. This is the only signal for
            # one.
            - alert: MediaAudioNeedsReview
              expr: sum by (host, unit) (sum_over_time(audio_language:review_lines:count5m[1d])) > 0
              labels:
                severity: warning
              annotations:
                summary: "An import kept a file whose English track whisper could not confirm"
                description: >-
                  {{ $labels.unit }} imported a file tagged English that
                  whisper heard as another language, or could not place. It
                  was kept rather than rejected, because a reject blocklists
                  the release. Listen to it, then replace it or leave it. The
                  verdict, tags and file name:
                  `journalctl -t audio-language-check --since -1d | grep REVIEW`
                  on {{ $labels.host }}. Clears a day after the import.

            - alert: MediaImportDamaged
              expr: sum by (host, unit) (sum_over_time(audio_language:damaged_lines:count5m[1d])) > 0
              labels:
                severity: warning
              annotations:
                summary: "{{ $labels.unit }} imported a zero-filled file"
                description: >-
                  The import hook found a run of zeros in a video file just
                  imported. SABnzbd passes such a release, because its par2
                  and CRCs were made from the damaged file. The hook deletes
                  the file and blocklists the grab, and the failed-download
                  search replaces it. DAMAGED-KEPT means it could not, and
                  the file needs replacing by hand:
                  `journalctl -t audio-language-check --since -1d | grep DAMAGED`
                  on {{ $labels.host }}. Clears a day after the import.

            - alert: MediaFileZeroFilled
              expr: media_zero_filled_file > 0
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "Zero-filled video: {{ $labels.path }}"
                description: >-
                  The nightly sweep found a run of zeros of 1 MiB or more in
                  this file, which plays as a frozen picture. The import hook
                  replaces such a file as it lands, so this one bypassed the
                  hook or the hook could not delete it. Delete it in Sonarr or
                  Radarr and search again. media_zero_filled_files carries the
                  count beyond the first 50.

            - alert: MediaAudioUnverified
              expr: media_audio_unverified_files > 10
              for: 6h
              labels:
                severity: warning
              annotations:
                summary: "{{ $value }} files carry no language tag whisper could settle"
                description: >-
                  These are neither confirmed English nor confirmed wrong: the
                  sample vote came back split or silent, which is what a file
                  with no dialogue in the sampled windows looks like. Harmless
                  in small numbers; a jump means either a new source is
                  stripping language tags or the whisper model is missing and
                  every detection is failing open.

        - name: ytdl_sub
          interval: 60s
          rules:
            - alert: YtdlSubHousekeepingStale
              expr: time() - ytdl_sub_housekeeping_last_run_timestamp_seconds > 172800
              for: 30m
              labels:
                severity: warning
              annotations:
                summary: "ytdl-sub housekeeping has not run in 48h on {{ $labels.host }}"
                description: "The daily sweep writes every ytdl_sub_* metric, so while it is down the freshness gauge is frozen and YtdlSubStalled below is reading a stale number rather than a real stall. Fix this one first: systemctl status ytdl-sub-housekeeping on {{ $labels.host }}."

            - alert: YtdlSubStalled
              expr: time() - ytdl_sub_last_download_timestamp_seconds > 604800
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "No new YouTube video downloaded in 7 days on {{ $labels.host }}"
                description: >-
                  Run `yt-dlp -F <any channel url>` on {{ $labels.host }}
                  first; what it prints splits the two failure modes. A full
                  ladder up to 2160p means extraction is healthy and the media
                  fetch is what broke: every download returns HTTP 403 while
                  the run still exits 0. That is YouTube blocking whichever
                  player client yt-dlp defaults to, and the fix is a newer
                  yt-dlp rather than any config change. On 2026-08-17 it was
                  android_vr, dropped from the defaults upstream in 2026.08.19.
                  If instead the only media format offered is 18 (640x360), a
                  client is being served SABR-only and itag 18 is the one
                  format exempt from the PO token check. That was spring 2026,
                  and it was self-inflicted: player_client was pinned to "web",
                  and unpinning it is what restored 2160p. So do not reach for
                  a player_client pin here; the default set is what upstream
                  maintains. A PO token provider (bgutil, recoverable from git
                  0dc712f8) is the fallback if the defaults ever need one.
                  Genuine rate limiting looks different and shows HTTP 429. A
                  quiet week across all channels is also possible, so confirm
                  against ytdl_sub_videos_total before digging.

            # Not > 0: a members-only video and the odd transient refusal are
            # normal. 25 is roughly "a whole channel was wiped", against the 63
            # seen on 2026-08-11 when three channels fetched nothing at all.
            - alert: YtdlSubBotBlocked
              expr: sum by (host) (sum_over_time(ytdl_sub:bot_blocked_lines:count5m[26h])) > 25
              for: 15m
              labels:
                severity: warning
              annotations:
                summary: "YouTube bot check refused {{ $value }} downloads on {{ $labels.host }}"
                description: >-
                  The wall comes down partway into a run and then blocks every
                  channel after it, so the run still fetches plenty and exits
                  as it always does. Neither SystemdServiceFailed nor
                  YtdlSubStalled can see this. The count follows refusal log
                  lines, and yt-dlp retries each video several times, so it
                  overstates the videos actually lost. For which channels lost
                  out, read the Download Summary table at the end of the run:
                  `journalctl -u ytdl-sub-youtube -o cat | grep -A40 "Download
                  Summary"`. Channels showing 0 in the final column fetched
                  nothing. Subscription order is shuffled per run, so a channel
                  blocked one night is usually collected the next; the same
                  channel starving several nights running is the real signal.

        # pia-wg-healthcheck restarts the tunnel itself whenever the handshake
        # is over 5 minutes old, every 5 minutes, and measures again after, so
        # the handshake rule fires only once healing has failed.
        - name: vpn_torrent
          interval: 60s
          rules:
            - alert: PiaHandshakeStale
              expr: pia_wg_latest_handshake_age_seconds > 300
              for: 10m
              labels:
                severity: warning
              annotations:
                summary: "PIA tunnel on {{ $labels.host }} has not handshaken in {{ $value | humanizeDuration }}"
                description: "Restarting pia-wg-connect has not brought the tunnel back, so qBittorrent has no route out. The kill switch still holds. The reason is in journalctl -u pia-wg-connect on {{ $labels.host }}: a rejected token is the PIA credentials, a getSignature that never answers is the PIA server."

            - alert: PiaTunnelFlapping
              expr: increase(pia_wg_healthcheck_restarts_total[1h]) > 3
              for: 5m
              labels:
                severity: warning
              annotations:
                summary: "PIA tunnel on {{ $labels.host }} restarted {{ $value }} times in an hour"
                description: "pia-wg-healthcheck keeps finding the handshake stale and restarting pia-wg-connect, and SystemdServiceCrashlooping cannot see it because a systemctl restart does not count toward NRestarts. Every reconnect takes a new forwarded port. journalctl -u pia-wg-healthcheck -u pia-wg-connect on {{ $labels.host }}."

            - alert: PiaHealthcheckStale
              expr: time() - pia_wg_healthcheck_last_success_timestamp_seconds > 900 or absent(pia_wg_healthcheck_last_success_timestamp_seconds{host="tiger"})
              for: 15m
              labels:
                severity: warning
              annotations:
                summary: "PIA health check has not run on {{ $labels.host }} in 15 minutes"
                description: "Nothing heals a dead tunnel while this lasts, and PiaHandshakeStale and PiaTunnelFlapping are reading a frozen file. systemctl status pia-wg-healthcheck.timer pia-wg-healthcheck.service on {{ $labels.host }}."

            # PIA's reference client calls bindPort every 15 minutes; the timer
            # here runs every 10. `for` outlasts one timer period so the
            # absent() branch stays quiet until the first run writes the file.
            - alert: PiaPortForwardStale
              expr: time() - pia_port_forward_last_success_timestamp_seconds > 1800 or absent(pia_port_forward_last_success_timestamp_seconds{host="tiger"})
              for: 15m
              labels:
                severity: warning
              annotations:
                summary: "PIA port forward on {{ $labels.host }} has not been refreshed in 30 minutes"
                description: "bindPort has not returned OK across three refreshes, so the forwarded port has likely lapsed and peers cannot reach qBittorrent. If pia_port_forward_expiry_timestamp_seconds has passed, the signature is spent and only a reconnect gets a new one: systemctl restart pia-wg-connect. Otherwise journalctl -u pia-port-forward-refresh on {{ $labels.host }}."

            - alert: QbittorrentPortMismatch
              expr: qbittorrent_listen_port_matches_forwarded == 0
              for: 30m
              labels:
                severity: warning
              annotations:
                summary: "qBittorrent on {{ $labels.host }} is not listening on the PIA forwarded port"
                description: "qBittorrent still downloads but accepts no incoming peers. A failed run also reads 0: a 403 in journalctl -u qbittorrent-set-port on {{ $labels.host }} means qBittorrent rejected the API key, usually because it was rotated or deleted in the WebUI, and systemctl restart qbittorrent puts the generated one back."

            # A 0 is QbittorrentPortMismatch's to report, so this one fires
            # only while the gauge still claims a match.
            - alert: QbittorrentSetPortStale
              expr: (time() - qbittorrent_set_port_last_success_timestamp_seconds > 1800 unless qbittorrent_listen_port_matches_forwarded == 0) or absent(qbittorrent_listen_port_matches_forwarded{host="tiger"})
              for: 15m
              labels:
                severity: warning
              annotations:
                summary: "qbittorrent-set-port has stopped reporting on {{ $labels.host }}"
                description: "No run has confirmed the listen port in 30 minutes, or none has ever written its file, so QbittorrentPortMismatch is reading a frozen gauge. systemctl status qbittorrent-set-port.timer qbittorrent-set-port.service on {{ $labels.host }}."

        # Cogsworth kiosk monitoring
        - name: cogsworth_monitoring
          interval: 30s
          rules:
            # SystemdServiceFailed already mails a failed unit.
            - alert: CogsworthServiceDown
              expr: node_systemd_unit_state{host="cogsworth",name="cogsworth.service",state="active"} != 1 unless on(host, name) node_systemd_unit_state{state="failed"} == 1
              for: 5m
              labels:
                severity: critical
                service: cogsworth
              annotations:
                summary: "Cogsworth application is down"
                description: "Cogsworth service has been unavailable for 5 minutes on the kiosk"

            # From cogsworth_watchdog_logs in loki.nix.
            - alert: CogsworthWatchdogTriggered
              expr: sum by (host, target) (sum_over_time(cogsworth_watchdog:triggers:count5m{host="cogsworth"}[15m])) > 0
              labels:
                severity: warning
                service: cogsworth
              annotations:
                summary: "Cogsworth watchdog restarted {{ $labels.target }} {{ $value }} times"
                description: "The watchdog found {{ $labels.target }} hung or unhealthy and restarted it. journalctl -u cogsworth-watchdog on cogsworth gives the check that failed; a repeat means the restart is not fixing it."

            - alert: CogsworthHighCPUTemp
              expr: node_hwmon_temp_celsius{host="cogsworth"} > 70
              for: 10m
              labels:
                severity: warning
                service: cogsworth
              annotations:
                summary: "Cogsworth CPU temperature is {{ $value }}°C"
                description: "Raspberry Pi CPU temperature exceeds 70°C. Check cooling/ventilation."

            # sync_state.last_sync_at is stamped on every outcome including
            # the error branch, so staleness of that timestamp proves
            # nothing and the status is the only usable signal. max_over_time
            # is 0 only when every scrape in the window saw the error, so one
            # failed pass between good ones stays quiet. Calendars whose URL
            # was blanked are filtered out by the app, not here.
            - alert: CogsworthCalendarSyncFailing
              expr: max_over_time(cogsworth_calendar_sync_ok[30m]) == 0
              labels:
                severity: warning
                service: cogsworth
              annotations:
                summary: "Calendar {{ $labels.calendar_id }} has not synced for 30 minutes"
                description: "Every sync of {{ $labels.calendar_id }} in the last 30 minutes failed, so the kiosk is serving cached events that go on quietly aging while the display looks normal. Run `curl -s localhost:8080/api/admin/sync-states` on cogsworth for the error text. For an iCloud calendar (url under caldav.icloud.com), a 403 or 404 means its owner stopped sharing it with cogs@ondy.org, and a 401 on every calendar at once is CogsworthCalDAVAuthFailed. For a public feed, a 404 means the feed URL is dead."

            # A revoked app-specific password fails every iCloud calendar at
            # once; this names the cause instead of five CalendarSyncFailing.
            - alert: CogsworthCalDAVAuthFailed
              expr: cogsworth_caldav_auth_ok == 0
              for: 5m
              labels:
                severity: warning
                service: cogsworth
              annotations:
                summary: "iCloud rejects Cogsworth's CalDAV password"
                description: "iCloud answers 401 to the cogs@ondy.org app-specific password, so the family calendars stop syncing and every write to them fails. Apple revokes all app-specific passwords when the account's main password changes. 401s mixed with 503s, or between rounds that still sync, are an iCloud outage and not the password (`curl -s localhost:8080/api/admin/sync-states` on cogsworth shows each calendar's last status), so rotate it only after an hour of 401s with no round syncing. Create a new one at account.apple.com > Sign-In and Security > App-Specific Passwords, store it in pass at apple.com/cogs@ondy.org/app-passwords/cogsworth-pi, then run `pass show apple.com/cogs@ondy.org/app-passwords/cogsworth-pi | head -n1 | jq -R . | sops set --value-stdin nix/secrets/cogsworth.yaml '[\"cogsworth_caldav_password\"]'` in dotfiles and deploy cogsworth."

            # A conflict (a phone saved the event first) or a rejection (bad
            # input, a read-only event) is answered to whoever made the
            # change. unavailable and error are writes that did not land.
            - alert: CogsworthCalendarWriteFailing
              expr: sum by (host, op) (increase(cogsworth_calendar_writes_total{host="cogsworth",outcome=~"unavailable|error"}[1h])) > 0
              labels:
                severity: warning
                service: cogsworth
              annotations:
                summary: "Cogsworth failed to {{ $labels.op }} an iCloud event in the last hour"
                description: "An event change from the admin UI or the email agent did not reach iCloud. The admin UI shows the error and the agent gets it back to report to the sender, so nobody was told it landed, but the change is not on anyone's iPhone. unavailable is iCloud failing or refusing the request; if CogsworthCalDAVAuthFailed is also firing, that is the cause. Run `journalctl -u cogsworth -g 'iCloud CalDAV'` on cogsworth for the failed request, and `curl -s localhost:8080/api/admin/audit` for the agent's tool calls."

            # Every periodic task records success at one choke point in
            # cogsworth.scheduler/safe-run, which already swallows throws to
            # keep the ticker alive. A task that hangs stops the next tick
            # with no exception and no log, and this is the only thing that
            # sees it. The 24h cleanups are deliberately unalerted: their
            # failure surfaces as growth, which DiskWillFillSoon covers on the
            # SD card and CogsworthDbTmpfsFilling in the DB.
            # bird-art-sync is daily too, and gets two days because one
            # missed run only leaves yesterday's art up. circular-sync runs
            # every 6h and fails while no ad covers today, which a late
            # Friday ad causes for a few hours, so it gets a day.
            - alert: CogsworthJobStalled
              expr: |
                time() - cogsworth_job_last_success_timestamp_seconds{task=~"birds-poll|caldav-sync|display-loop|light-loop|mail-poll|presence-broadcast|scheduled-reboot|sms-poll|weather-poll|webcal-sync"} > 3600
                or
                time() - cogsworth_job_last_success_timestamp_seconds{task=~"immich-sync|gphotos-sync|circular-sync"} > 86400
                or
                time() - cogsworth_job_last_success_timestamp_seconds{task="bird-art-sync"} > 2 * 86400
              for: 15m
              labels:
                severity: warning
                service: cogsworth
              annotations:
                summary: "Cogsworth job {{ $labels.task }} has not succeeded in {{ $value | humanizeDuration }}"
                description: "Background task {{ $labels.task }} last completed {{ $value | humanizeDuration }} ago, well past its interval. The scheduler catches throws to keep the ticker alive, so this means the task is hanging, failing on every tick, or has never succeeded since boot. Check `journalctl -u cogsworth -g task-failed` on cogsworth, then restart the unit if the task is wedged."

            # From cogsworth_mail_logs in loki.nix. mail-poll catches every
            # per-message throw, so CogsworthJobStalled sees only IMAP
            # failures and this is the only thing that sees the rest.
            - alert: CogsworthMailFailed
              expr: sum by (host, event) (sum_over_time(cogsworth_mail:events:count5m{host="cogsworth",event=~".*/(agent|ingest|reply)-failed"}[1h])) > 0
              labels:
                severity: warning
                service: cogsworth
              annotations:
                summary: "Cogsworth mail {{ $labels.event }} in the last hour"
                description: "agent-failed has already mailed the sender an apology and is never retried. reply-failed means the sender got nothing back. An ingest-failed message stays unclaimed and fails again on every poll until it ages out of the 2-day lookback, so this keeps firing until it is fixed. Run `journalctl -u cogsworth -g '{{ $labels.event }}'` on cogsworth for the exception."

            # A failed receipt stays failed until someone re-parses it after a
            # parser fix or dismisses it, so this fires until then. Its lines
            # are missing from the price history the sale verdicts use.
            - alert: CogsworthReceiptFailed
              expr: cogsworth_receipts_failed{host="cogsworth"} > 0
              labels:
                severity: warning
                service: cogsworth
              annotations:
                summary: "Cogsworth has {{ $value }} receipt(s) it could not parse"
                description: "The receipt parser is strict: any line it doesn't recognize, or totals that don't add up, fails the whole receipt. /manage/receipts on cogsworth shows each failure's reason. A store format change needs a parser fix and then Re-parse all; a receipt that will never parse can be dismissed. `journalctl -u cogsworth -g receipts` has the log."

            - alert: CogsworthInternetBlockOverdue
              expr: cogsworth_internet_block_overdue_seconds > 900
              for: 5m
              labels:
                severity: warning
                service: cogsworth
              annotations:
                summary: "A Cogsworth internet block outlived its deadline"
                description: "A block ended {{ $value | humanizeDuration }} ago and is still in place, so the Rokus are still cut off. The service lifts it at the deadline and retries each tick, so a failure is usually the UDM refusing the API key or its certificate pin no longer matching (a UDM certificate regeneration breaks COGSWORTH_UNIFI_CERT_SHA256). The admin page shows the error, and `journalctl -u cogsworth -g unifi` on cogsworth has the log."

            # display-loop retries every 250 ms and still records success, so
            # CogsworthJobStalled misses a stuck panel. sway 1.12 on vc4 fails
            # one power-on per wake, so the worst 5m rate in 14 days was
            # 0.0033/s; a stuck panel runs about 4/s.
            - alert: CogsworthDisplayPowerStuck
              expr: rate(cogsworth_dpms_apply_failures_total{host="cogsworth"}[5m]) > 0.1
              for: 5m
              labels:
                severity: warning
                service: cogsworth
              annotations:
                summary: "Cogsworth's display is not responding to power commands"
                description: "cogsworth has failed to switch the panel on or off {{ $value | humanize }} times a second for 5 minutes, so the screen is stuck lit when it should sleep or dark when it should wake. `journalctl -u cogsworth -g dpms` on cogsworth says which: dpms-failed carries swaymsg's error, dpms-not-applied means sway accepted the command but the output did not change, and dpms-no-socket means sway is not running."

            # The timer runs every 5 minutes, so 900s is three missed runs.
            # The file survives a reboot, and the first run is 5 minutes after
            # boot, which `for:` rides out.
            - alert: CogsworthDbSnapshotStale
              expr: time() - cogsworth_db_snapshot_last_success_timestamp_seconds{host="cogsworth"} > 900
              for: 10m
              labels:
                severity: warning
                service: cogsworth
              annotations:
                summary: "Cogsworth DB last reached the SD card {{ $value | humanizeDuration }} ago"
                description: "The kiosk DB lives on a tmpfs, and cogsworth-db-snapshot copies it to /var/lib/cogsworth/persistent every 5 minutes. A power cut now loses every write since the last copy. The snapshot fails on a full SD card and skips without error when the tmpfs DB does not exist; check `systemctl status cogsworth-db-snapshot.service cogsworth-db-snapshot.timer` on cogsworth."

            - alert: CogsworthDbSnapshotMetricsAbsent
              expr: absent(cogsworth_db_snapshot_last_success_timestamp_seconds{host="cogsworth"}) and on(host) up{host="cogsworth",job="node"} == 1
              for: 30m
              labels:
                severity: warning
                service: cogsworth
              annotations:
                summary: "Cogsworth exports no DB snapshot timestamp"
                description: "node_exporter on cogsworth is up but has no cogsworth_db_snapshot_last_success_timestamp_seconds, so CogsworthDbSnapshotStale cannot fire. Either no snapshot has succeeded since the .prom file went missing, or the file is unreadable, which NodeTextfileCollectorFailing reports. Check `ls -l /var/lib/prometheus-node-exporter-text-files/` and `systemctl status cogsworth-db-snapshot` on cogsworth."

            # DiskSpaceLow and its siblings exclude tmpfs.
            - alert: CogsworthDbTmpfsFilling
              expr: node_filesystem_avail_bytes{host="cogsworth",mountpoint="/var/lib/cogsworth/db"} / node_filesystem_size_bytes{host="cogsworth",mountpoint="/var/lib/cogsworth/db"} < 0.2
              for: 30m
              labels:
                severity: warning
                service: cogsworth
              annotations:
                summary: "Cogsworth's DB tmpfs is {{ $value | humanizePercentage }} free"
                description: "The kiosk DB lives on a tmpfs at /var/lib/cogsworth/db, and once it fills, every insert fails with SQLITE_FULL while reads keep working. bird_detections is what grows, and the bird-detections-prune task keeps 366 days of it, so check that task's cogsworth_job_last_success_timestamp_seconds first. Otherwise raise size= on the mount in nix/hosts/cogsworth/configuration.nix, which a deploy applies as a remount."

            # At 20260823 birdnet-go's only per-stream series are dropped
            # audio chunks and queue depth, which read the same for a healthy
            # stream as for a dead one: no drops, an empty queue. The stream
            # health in its UI lives outside its Prometheus registry. The
            # prediction counter counts every analysed window from every
            # stream, so one dead camera of two only halves its rate.
            - alert: CogsworthBirdnetMetricsAbsent
              expr: absent(birdnet_predictions_total{host="cogsworth"}) and on(host) up{host="cogsworth",job="node"} == 1
              for: 30m
              labels:
                severity: warning
                service: birdnet-go
              annotations:
                summary: "BirdNET-Go on cogsworth exports no prediction counter"
                description: "cogsworth is reporting but birdnet_predictions_total is missing, so CogsworthBirdnetNoAudio and CogsworthBirdnetNoDetections cannot fire. The counter appears on the first analysed window, so either birdnet-go is down (InstanceDown on job birdnet-go), telemetry is off in its config, an upgrade renamed the metric, or no stream has delivered audio since it started. On cogsworth: `curl -s localhost:8090/api/v2/streams/health | jq '.[] | {name, is_receiving_data, process_state}'`."

            # birdnet-go's audio module logs only to logs/audio.log, and each
            # line's url field holds the stream credential, so the runbooks
            # below print named fields.
            - alert: CogsworthBirdnetNoAudio
              expr: sum by (host) (increase(birdnet_predictions_total{host="cogsworth"}[30m])) == 0
              for: 5m
              labels:
                severity: warning
                service: birdnet-go
              annotations:
                summary: "BirdNET-Go on cogsworth has analysed no audio for 30 minutes"
                description: "No camera stream has delivered audio for 30 minutes, so the kiosk's bird feed has stopped moving. On cogsworth, `curl -s localhost:8090/api/v2/streams/health | jq '.[] | {name, is_receiving_data, process_state, restart_count}'` shows which stream is down, and `sudo jq -r '[.time, .level, .msg] | @tsv' /var/lib/birdnet-go/logs/audio.log | grep -v INFO | tail -n 30` shows why. The streams come off the UniFi Protect NVR, so a camera or NVR outage lands here too."

            # Per stream, from birdnet_logs in loki.nix, since one dead camera
            # of two only halves the counter above. A source counts once it has
            # reported in 24h, so one renamed or removed in birdnet-go.nix
            # fires until a day after its last report. A stats tick that lands
            # while birdnet-go re-registers a restarted stream logs the raw
            # rtsp_<hash> id instead of the name, which is not a stream.
            # https://github.com/tphakala/birdnet-go/blob/30197a29859303db226f2d8d68146f2b3b3c0490/internal/analysis/processor/pipeline_stats.go#L114-L120
            - alert: CogsworthBirdnetStreamSilent
              expr: |-
                max by (host, source) (max_over_time(birdnet:pipeline_stats_reports:count5m{host="cogsworth",source!~"rtsp_[0-9a-f]{8}"}[24h]))
                unless
                max by (host, source) (max_over_time(birdnet:pipeline_stats_reports:count5m{host="cogsworth"}[30m]))
                and on (host) up{host="cogsworth",job="node"} == 1
                and on (host) count by (host) (max_over_time(birdnet:pipeline_stats_reports:count5m{host="cogsworth"}[30m]))
              for: 5m
              labels:
                severity: warning
                service: birdnet-go
              annotations:
                summary: "BirdNET-Go stream {{ $labels.source }} on cogsworth has reported nothing for 30 minutes"
                description: "birdnet-go logs a pipeline stats line for each stream every 5 minutes it analyses any audio from it, and {{ $labels.source }} has logged none in 30 minutes, so that camera's birds are missing from the kiosk feed. On cogsworth, `curl -s localhost:8090/api/v2/streams/health | jq '.[] | {name, is_receiving_data, process_state, restart_count}'` shows the stream's state, and `sudo jq -r '[.time, .level, .msg] | @tsv' /var/lib/birdnet-go/logs/audio.log | grep -v INFO | tail -n 30` shows why. It fires only while another stream still reports, so every stream going quiet at once, whether birdnet-go itself or its logs not reaching Loki, is left to CogsworthBirdnetNoAudio and LokiRulerDown. A source named unnamed has no name in the birdnet-go config, and its real label would have been its stream URL."

            # A stream losing part of its audio still reports, and the health
            # API reads it as receiving once its ffmpeg restarts, so neither
            # rule above sees it. A healthy stream analyses about 200 windows
            # in 5 minutes.
            - alert: CogsworthBirdnetStreamDegraded
              expr: |-
                max by (host, source) (max_over_time(birdnet:pipeline_inferences:avg5m{host="cogsworth",source!~"rtsp_[0-9a-f]{8}"}[30m])) < 150
                and on (host) up{host="cogsworth",job="node"} == 1
              for: 5m
              labels:
                severity: warning
                service: birdnet-go
              annotations:
                summary: "BirdNET-Go stream {{ $labels.source }} on cogsworth has analysed under 75% of its audio for 30 minutes"
                description: "birdnet-go analyses about 200 windows per stream in 5 minutes, and {{ $labels.source }} has stayed under 150 for 30 minutes, so that camera's birds are being missed. Check cogsworth's Wi-Fi first: unpoller_client_radio_transmit_rate_bps for cogsworth fell to 1 Mb/s the first time this happened. On cogsworth, `sudo jq -r '[.time, .level, .msg] | @tsv' /var/lib/birdnet-go/logs/audio.log | grep -v INFO | tail -n 30` shows ffmpeg's exits."

            # Detections have not dropped below ~250 a day since the feed
            # started in 2026-09, so a whole day of none is never just a
            # quiet night. The `or` keeps the rule alive when birdnet-go has
            # restarted and the per-species counters have not reappeared.
            - alert: CogsworthBirdnetNoDetections
              expr: |-
                (
                  sum by (host) (increase(birdnet_detections{host="cogsworth"}[24h]))
                  or
                  sum by (host) (up{host="cogsworth",job="birdnet-go"}) * 0
                ) == 0
                and on (host)
                sum by (host) (increase(birdnet_predictions_total{host="cogsworth"}[30m])) > 0
              for: 30m
              labels:
                severity: warning
                service: birdnet-go
              annotations:
                summary: "BirdNET-Go on cogsworth has detected no birds in 24 hours"
                description: "Audio is reaching the classifier but nothing has passed its threshold and filters in a day. If the Audio Analysed panel on the Cogsworth dashboard shows only errors, the model is failing; otherwise the streams are carrying silence, so check that the camera microphones are still on in UniFi Protect. The birdnet-go UI is reached with `ssh -L 8090:127.0.0.1:8090 cogsworth`."

        # unpoller reports the controller's view, so a device that drops off
        # stops being reported rather than reporting down. The site-level
        # counters are the only place an absence becomes a number.
        - name: unifi
          interval: 60s
          rules:
            - alert: UnifiDeviceDisconnected
              expr: unpoller_site_disconnected > 0
              for: 30m
              labels:
                severity: warning
              annotations:
                summary: "{{ $value }} adopted UniFi {{ $labels.subsystem }} device(s) disconnected"
                description: "The controller has adopted devices it cannot reach on the {{ $labels.subsystem }} subsystem. A switch or AP that is deliberately unplugged holds this alert open, so silence it rather than lowering the threshold. `ssh tiger 'curl -s localhost:9130/metrics | grep unpoller_device_uptime'` lists what is still reporting."

            - alert: UnifiWanLatencyHigh
              expr: unpoller_site_latency_seconds{subsystem="www"} > 0.15
              for: 10m
              # unpoller misses a sample when the gateway reconnects, which
              # would resolve the alert mid-episode and fire it again as a new
              # one 10 minutes later.
              keep_firing_for: 15m
              labels:
                severity: warning
              annotations:
                summary: "WAN latency is {{ $value | humanizeDuration }}"
                description: "The gateway's own latency probe is above 150ms against a ~17ms baseline. Everything served off tiger stays fast on the LAN; this is what the public aliases and any offsite push see."

            # `intenet` is upstream's spelling in unpoller, not a typo here.
            - alert: UnifiInternetDropping
              expr: increase(unpoller_site_intenet_drops_total[1h]) > 3
              for: 5m
              labels:
                severity: warning
              annotations:
                summary: "WAN dropped {{ $value }} times in the last hour"
                description: "The gateway recorded repeated internet drops. The S3 archive push and both public cert renewals depend on this link."

            # The AP's rate control can pin an associated client at MCS0 (7.2
            # Mbps) for days. Phones and laptops idle this low, Rokus never do.
            # A series without ap_name is a departed client, not a link.
            - alert: RokuWifiRateStuck
              expr: max_over_time(unpoller_client_radio_transmit_rate_bps{name=~"(?i).*roku.*", ap_name!=""}[6h]) < 20e6
              labels:
                severity: warning
              annotations:
                summary: "{{ $labels.name }} Wi-Fi link stuck below 20 Mbps for 6h"
                description: "The {{ $labels.ap_name }} AP has not sent to {{ $labels.name }} ({{ $labels.ip }}) faster than {{ $value | humanize }}bps in 6 hours, while a healthy link here idles at 260-430 Mbps. Jellyfin on it will stall and restart every few minutes. Restart the Roku (Settings > System > Power > System restart); a reconnect resets the rate. If it comes back low, check unpoller_client_radio_signal_db for a weak link."

        # The sump pump's ESPHome plug (esphome/ in this repo). Above 50 W is
        # running: the plug reports 0 below 3 W and a pump draws hundreds.
        - name: sump_pump
          interval: 30s
          rules:
            # The plug sits between the outlet and the pump, so an unreachable
            # plug is most often an outlet without power, which stops the pump
            # too. alertmanager mutes the InstanceDown for the same host.
            - alert: SumpPumpOffline
              expr: up{job="esphome",host="sump-pump"} == 0
              for: 2m
              labels:
                severity: critical
              annotations:
                summary: "The sump pump plug is unreachable"
                description: "Either its outlet has lost power, and the pump with it (check the GFCI and the breaker first), or the plug has dropped off the Ondy's - IOT Wi-Fi. With the outlet live, `ssh tiger curl -m 5 http://{{ $labels.instance }}/metrics` and the plug's Wi-Fi signal on the Appliances dashboard show which."

            - alert: SumpPumpRunningLong
              expr: esphome_sensor_value{job="esphome",host="sump-pump",id="power"} > 50
              for: 10m
              labels:
                severity: critical
              annotations:
                summary: "The sump pump has run for 10 minutes without stopping"
                description: "Drawing {{ $value | humanize }} W. Check the pit: a stuck float runs the pump dry until it burns out, a failed check valve sends the water straight back down, and heavy inflow can outpace the pump."

            - alert: SumpPumpBusy
              expr: avg_over_time((esphome_sensor_value{job="esphome",host="sump-pump",id="power"} > bool 50)[1h:15s]) > 0.3
              for: 5m
              labels:
                severity: warning
              annotations:
                summary: "The sump pump ran {{ $value | humanizePercentage }} of the last hour"
                description: "Heavy inflow, or short cycling from a float set too tight or a failed check valve. Runs per hour on the Appliances dashboard tell them apart: a few long runs is inflow, dozens of short ones is cycling."

        # The plug feeding the Aprilaire 700 humidifier and the condensate
        # pump that drains it, both single speed and the plug's only loads.
        # Measured over a 63-minute run on 2026-11-21: fan alone 37.5-39.2 W,
        # pump alone 57 W, both 89-95.5 W. Above 20 W the fan is running,
        # above 50 W the pump is.
        - name: condensate_pump
          interval: 1m
          rules:
            # The 700 feeds 6 gph and evaporates 0.75 (Aprilaire form 222), so
            # the pump takes over 5 gph. It cycled every 4-5 minutes, 14 times
            # in the measured run.
            - alert: CondensatePumpIdle
              expr: |
                avg_over_time((esphome_sensor_value{job="esphome",host="condensate-pump",id="power"} > bool 20)[30m:15s]) > 0.33
                and max_over_time(esphome_sensor_value{job="esphome",host="condensate-pump",id="power"}[30m]) < 50
              labels:
                severity: critical
              annotations:
                summary: "The humidifier is running and the condensate pump has not started in 30 minutes"
                description: "The humidifier ran {{ $value | humanizePercentage }} of the last 30 minutes, draining over 5 gph into the pump, and the plug never read above 50 W, where a pump cycle reads about 95 W. Look for water around the pump: a stuck float or a dead motor overflows the reservoir. A dry reservoir means the humidifier's water valve is shut or its supply is off."

            # A dead pump whose overflow switch cuts the humidifier stops the
            # water before CondensatePumpIdle can count 10 minutes of it.
            # There is no indoor humidity sensor, so this reads outdoor dew
            # point from birdnet-go's yr.no weather (Magnus formula, Sonntag
            # constants): air at a 0 C dew point is 25% RH heated to 21 C, so
            # a working humidifier calls within 12 hours of it.
            - alert: HumidifierIdle
              expr: |
                WITH (
                  t = weather_temperature_celsius{job="birdnet-go"},
                  g = ln(weather_humidity_percentage{job="birdnet-go"} / 100) + 17.62 * t / (243.12 + t),
                )
                max_over_time(esphome_sensor_value{job="esphome",host="condensate-pump",id="power"}[12h]) < 20
                and on() avg_over_time((243.12 * g / (17.62 - g))[12h:15m]) < 0
              labels:
                severity: warning
              annotations:
                summary: "The humidifier has not run in 12 hours of dry weather"
                description: "Outdoor dew point averaged below 0 C for 12 hours and nothing on the plug started (peak draw {{ $value | humanize }} W). Check the condensate pump's reservoir first: a full one means the pump died and its overflow switch, if wired to the humidifier, shut it off. Otherwise the humidistat is off or set low, or the current sensing relay is not seeing the furnace blower."

            # HumidifierIdle cannot fire without the weather series.
            - alert: HumidifierWeatherMissing
              expr: absent(weather_humidity_percentage{host="cogsworth"}) and on(host) up{host="cogsworth",job="birdnet-go"} == 1
              for: 2h
              labels:
                severity: warning
                service: birdnet-go
              annotations:
                summary: "birdnet-go is up but exports no weather"
                description: "HumidifierIdle reads outdoor dew point from birdnet-go's weather_temperature_celsius and weather_humidity_percentage, so it cannot fire. Either weather polling is off in birdnet-go's config or an upgrade renamed the metrics. On cogsworth: `curl -s localhost:8091/metrics | grep ^weather_`."

        # The stack watching itself. `up` covers a process that stops
        # answering; these cover the ones that answer and still move no data.
        - name: monitoring_stack
          interval: 60s
          rules:
            # A 200 that parses to nothing still sets up=1. This is the failure
            # that hid the cogsworth app scrape for a month.
            - alert: ScrapeReturnedNoSamples
              expr: scrape_samples_scraped == 0 and on(job, instance, host) up == 1
              for: 30m
              labels:
                severity: warning
              annotations:
                summary: "Scrape job {{ $labels.job }} on {{ $labels.host }} returns no samples"
                description: "The target answers and `up` is 1, but every scrape parses to zero series, so every alert and panel built on this job is silently empty rather than broken. The usual cause is the wrong path: an SPA catch-all or an HTML error page returns 200 with no metrics. Check the endpoint by hand with curl."

            - alert: VictoriaMetricsIngestStalled
              expr: sum(rate(vm_rows_inserted_total[10m])) == 0
              for: 15m
              labels:
                severity: critical
              annotations:
                summary: "VictoriaMetrics has ingested no rows for 15 minutes"
                description: "Nothing is landing in the TSDB, so every metrics alert in this file is evaluating against a frozen series set and will not fire. Check `systemctl status victoriametrics vmagent` on tiger."

            - alert: VmagentRemoteWriteFailing
              expr: sum(rate(vmagent_remotewrite_errors_total[10m])) > 0
              for: 15m
              labels:
                severity: warning
              annotations:
                summary: "vmagent is failing to remote-write"
                description: "tiger's vmagent cannot deliver to VictoriaMetrics. It buffers on disk first, so a short outage is invisible; sustained failure ends in dropped samples."

            - alert: LokiRulerDown
              expr: absent_over_time(loki:ruler_heartbeat[15m])
              for: 5m
              labels:
                severity: warning
              annotations:
                summary: "Loki ruler has stopped feeding VictoriaMetrics"
                description: >-
                  Every log-derived alert reads a series the ruler mints from
                  LogQL and remote-writes here, so while this fires none of
                  them can fire either, and the logs they watch look quiet
                  rather than unwatched. The heartbeat is a constant evaluated
                  every minute, so its absence means the ruler, its
                  remote_write, or Loki itself has stopped. Check `systemctl
                  status loki` on tiger, then `curl -s
                  localhost:3100/metrics | grep loki_prometheus_rule` for
                  evaluation failures.

            # Per target from `up`. vmagent's vm_promscrape_scrapes_failed_total
            # carries no target label, so it stays above zero for as long as
            # any one target is fully down, which is InstanceDown's case.
            # A UDM firmware reboot holds a target here for up to 15 minutes:
            # unpoller times out about 4 minutes before the LAN stop, and the
            # 10 minute window outlasts the last failure.
            - alert: VmagentScrapesFailing
              expr: avg_over_time(up[10m]) > 0 < 1
              for: 20m
              labels:
                severity: warning
              annotations:
                summary: "{{ $labels.job }} on {{ $labels.host }} is failing some scrapes"
                description: "{{ $value | humanizePercentage }} of {{ $labels.instance }}'s scrapes in the last 10 minutes succeeded, and it has been flapping for 20 minutes: a timeout or malformed exposition. A target failing every scrape fires InstanceDown instead. The scraping host's vmagent shows lastError at `curl -s localhost:8429/api/v1/targets`."

            - alert: LokiPushFailing
              expr: sum(rate(loki_request_duration_seconds_count{route="loki_api_v1_push",status_code=~"5.."}[10m])) > 0
              for: 10m
              labels:
                severity: warning
              annotations:
                summary: "Loki is rejecting log pushes with 5xx"
                description: "Alloy cannot deliver logs. Every Loki-backed panel and every alert over a Loki recording rule goes blind while this lasts."

            - alert: AlloyDroppingEntries
              expr: sum by (reason) (rate(loki_write_dropped_entries_total[15m])) > 0
              for: 15m
              labels:
                severity: warning
              annotations:
                summary: "alloy is dropping log entries ({{ $labels.reason }})"
                description: "Log lines are being discarded before they reach Loki. `rate_limited` means Loki's ingestion limit; `line_too_long` means a single entry exceeded the max; `ingester_error` means Loki refused them. Entries dropped here are gone."

            # A rule whose query errors can never fire, and vmalert only logs
            # it. `for:` rides out a VictoriaMetrics restart on deploy.
            - alert: VmalertRuleErroring
              expr: sum by (group, alertname) (increase(vmalert_alerting_rules_errors_total[5m])) > 0
              for: 15m
              labels:
                severity: warning
              annotations:
                summary: "vmalert cannot evaluate {{ $labels.alertname }}"
                description: "Every evaluation of {{ $labels.alertname }} in group {{ $labels.group }} has errored for 15 minutes, so it cannot fire. Either VictoriaMetrics is not answering or the expression is broken: journalctl -u vmalert | grep {{ $labels.alertname }}"

            # Only tiger's own vmagent is scraped, so this cannot see the
            # agents on pika and cogsworth.
            - alert: VmagentDroppingData
              expr: sum by (host) (increase(vm_persistentqueue_bytes_dropped_total[5m])) > 0
              for: 10m
              labels:
                severity: warning
              annotations:
                summary: "vmagent on {{ $labels.host }} is dropping buffered samples"
                description: "The persistent queue is full and vmagent is discarding the oldest data, so those samples are lost for good. VictoriaMetrics has been unreachable for longer than the queue can hold; check VmagentRemoteWriteFailing and systemctl status victoriametrics."

            - alert: AlloyComponentUnhealthy
              expr: sum by (host, health_type) (alloy_component_controller_running_components{health_type!="healthy"}) > 0
              for: 15m
              labels:
                severity: warning
              annotations:
                summary: "alloy on {{ $labels.host }} has {{ $value }} {{ $labels.health_type }} component(s)"
                description: "A component that is not healthy has usually stopped shipping its logs. The component and its error are on alloy's UI page, or in journalctl -u alloy."
    '';

    # vmalert exits at start on a rule it cannot parse, and the InstanceDown
    # that would report it is one of its own rules.
    system.checks = [
      (pkgs.runCommand "vmalert-rules-check" { nativeBuildInputs = [ config.services.vmalert.package ]; }
        ''
          vmalert -dryRun -rule=${config.environment.etc."vmalert/rules.yml".source}
          touch $out
        ''
      )
    ];

    services.vmalert.instances."" = {
      enable = true;
      # remoteWrite stores alert state as the ALERTS series and remoteRead
      # restores it on start, so a restart does not reset every `for:`
      # timer. Same VictoriaMetrics as the datasource, over loopback.
      settings = {
        "datasource.url" = cfg.datasourceUrl;
        "notifier.url" = [ cfg.notifierUrl ];
        "remoteWrite.url" = cfg.datasourceUrl;
        "remoteRead.url" = cfg.datasourceUrl;
        httpListenAddr = "${cfg.listenAddress}:${toString cfg.port}";
        "external.url" = "https://${cfg.domain}";
        evaluationInterval = "15s";
      };
    };

    # Nothing but vmalert alerts on vmalert. 5s apart, restarts never reach
    # the start limit (5 in 10s), so it keeps retrying instead of staying
    # failed.
    systemd.services.vmalert.serviceConfig.RestartSec = "5s";

    # Caddy reverse proxy (basic auth on all paths, protects the UI)
    systemFoundry.caddyReverseProxy.sites."${cfg.domain}" =
      mkIf config.systemFoundry.caddyReverseProxy.enable
        {
          enable = true;
          proxyPass = "http://127.0.0.1:${toString cfg.port}";
          basicAuth = parentCfg.monitoringBasicAuth;
          basicAuthPaths = [ ]; # empty = protect all paths
        };
  };
}
