{
  config,
  pkgs,
  lib,
  ...
}:
let
  mediaGroup = "media";

  # Sources for the from= options on the keys below. pika's address is a DHCP
  # reservation on the UDM; if that goes, both of its keys stop working. trex
  # arrives from more than one LAN address and from the WireGuard pool in
  # nix/hosts/trex/wireguard.nix.
  pikaAddress = "10.24.89.102";
  trexSources = "10.24.89.0/24,192.168.5.0/24";
  service_root = "/var/lib";
  # Hardcoded under the data directory:
  # https://github.com/jellyfin/jellyfin/blob/v10.11.11/Emby.Server.Implementations/Library/PathManager.cs#L39
  jellyfinSubtitles = "${config.services.jellyfin.dataDir}/data/subtitles";

  # Directory under /mnt/backups -> the Windows machine that mirrors into it
  # with Syncthing, so a machine cannot end up with a directory nothing
  # watches. Client side is docs/windows-backup.md.
  #
  # device null means enrolled but not yet paired: the folders exist, are
  # shared with nobody, and the exporter reports the never-ran sentinel.
  windowsBackupDirs = {
    kristen-data = {
      device = "C2O4NX4-FQJE36F-WTSKM6P-UM52YYS-3DUXEN5-KJHKOKG-GNOZ3SB-NLRZYQ4";
      # Her whole profile, C:\Users\krist, less windowsBackupIgnores.
      folders = [ "Home" ];
    };
  };
  # id is the Syncthing folder ID, which the laptop accepts tiger's offer under.
  windowsBackupFolders = lib.concatLists (
    lib.mapAttrsToList (
      dir: m:
      map (folder: {
        inherit dir folder;
        inherit (m) device;
        id = "${dir}-${lib.toLower folder}";
      }) m.folders
    ) windowsBackupDirs
  );
  # Browser state kept out of AppData, as paths below it: bookmarks, history,
  # saved logins, settings. Caches and the browsers' downloaded models stay
  # on the laptop. Chrome and Edge hold some of these open while running, so
  # a scan can fail on one until the browser closes.
  chromiumProfileFiles = [
    "Bookmarks"
    "Favicons"
    "History"
    "Login Data"
    "Preferences"
    "Secure Preferences"
    "Shortcuts"
    "Top Sites"
    "Web Data"
  ];
  chromiumKeep =
    base:
    [ "${base}/Local State" ]
    ++ lib.concatMap (profile: map (file: "${base}/${profile}/${file}") chromiumProfileFiles) [
      "Default"
      "Profile *"
    ];
  appDataKeepFiles =
    chromiumKeep "Local/Google/Chrome/User Data"
    ++ chromiumKeep "Local/Microsoft/Edge/User Data"
    ++ [ "Roaming/Mozilla/Firefox/profiles.ini" ];
  appDataKeepDirs = [ "Roaming/Mozilla/Firefox/Profiles" ];
  # A negated line un-ignores its path and everything below it, and the first
  # matching line wins. So the rules run deepest directory first: at each
  # level, un-ignore the kept children, then ignore the rest of that level.
  # Every ancestor of a kept path is a child of the level above and stays
  # un-ignored there. Verified against Syncthing's matcher at v2.1.6.
  appDataKeepAll = appDataKeepFiles ++ appDataKeepDirs;
  ancestors =
    path:
    let
      parts = lib.splitString "/" path;
    in
    map (n: lib.concatStringsSep "/" (lib.take n parts)) (lib.range 1 (lib.length parts - 1));
  parentOf = path: lib.concatStringsSep "/" (lib.init (lib.splitString "/" path));
  depthOf = path: lib.length (lib.splitString "/" path);
  appDataLevels =
    lib.sort (a: b: depthOf a > depthOf b) (lib.unique (lib.concatMap ancestors appDataKeepAll))
    ++ [ "" ];
  appDataRules =
    level:
    let
      at = if level == "" then "/AppData" else "/AppData/${level}";
    in
    map (child: "(?i)!/AppData/${child}") (
      lib.unique (
        lib.filter (child: parentOf child == level) (
          appDataKeepAll ++ lib.concatMap ancestors appDataKeepAll
        )
      )
    )
    ++ [ "(?i)${at}/*" ];
  appDataIgnores = lib.concatMap appDataRules appDataLevels;

  # The laptop's .stignore must hold the same lines, since .stignore never
  # syncs and a send-only folder sends whatever its own ignores allow. (?i)
  # because tiger matches case-sensitively and Windows does not.
  windowsBackupIgnores = [
    # The registry hive, locked while she is logged in.
    "(?i)/NTUSER.DAT*"
    "(?i)/ntuser.ini"
    # Cloud placeholders: reading one downloads it, or fails while OneDrive
    # is not running.
    "(?i)/OneDrive"
    "(?i)/Dropbox/.dropbox.cache"
    # Cricut's Electron cache, rewritten constantly, and its downloaded installer.
    "(?i)/.cricut-design-space/UserData/Cache"
    "(?i)/.cricut-design-space/Update"
    # Office lock files
    "~$*"
    "(?i)*.tmp"
    "(?i)*.crdownload"
    "(?i)*.partial"
    "(?i)Thumbs.db"
  ]
  # Caches and app state, less the browser state above.
  ++ appDataIgnores;

  # Local Alertmanager endpoint; NUT pushes UPS events here so they email out
  # the same way as every other monitoring alert.
  amUrl = "http://${config.systemFoundry.monitoringStack.alertmanager.listenAddress}:${toString config.systemFoundry.monitoringStack.alertmanager.port}/api/v2/alerts";

  upsShutdownSeconds = 90;

  # Dispatcher for upssched: fires alerts on line-state changes and forces the
  # shutdown when the shutdown timer expires. Runs as root (upsmon runs as root).
  upsSchedCmd = pkgs.writeShellScript "upssched-cmd" ''
    set -euo pipefail

    stamp() {
      ${pkgs.coreutils}/bin/date -u -d "$1" +%Y-%m-%dT%H:%M:%SZ
    }
    now=$(stamp now)

    post() {
      ${pkgs.curl}/bin/curl -sS -m 10 -X POST \
        -H 'Content-Type: application/json' \
        -d "$1" "${amUrl}" || true
    }

    case "$1" in
      onbatt-notify)
        post '[{"labels":{"alertname":"UPSOnBattery","severity":"warning","host":"tiger","ups":"tiger"},"annotations":{"summary":"tiger UPS on battery (mains power lost)","description":"Running on battery. tiger shuts down in ${toString upsShutdownSeconds}s to extend runtime for the attached network gear; the UPS itself stays on."},"startsAt":"'"$now"'"}]'
        ;;
      online-notify)
        post '[{"labels":{"alertname":"UPSOnBattery","severity":"warning","host":"tiger","ups":"tiger"},"annotations":{"summary":"tiger UPS on battery (mains power lost)"},"endsAt":"'"$now"'"}]'
        ;;
      lowbatt-notify)
        post '[{"labels":{"alertname":"UPSLowBattery","severity":"critical","host":"tiger","ups":"tiger"},"annotations":{"summary":"tiger UPS battery low","description":"UPS battery is nearly depleted; attached gear will lose power soon."},"startsAt":"'"$now"'"}]'
        ;;
      # NOCOMM arrives after 300s without comm and every 300s after that
      # (NOCOMMWARNTIME). Without an endsAt, Alertmanager's 5m resolve_timeout
      # would expire the alert between repeats.
      nocomm-notify)
        post '[{"labels":{"alertname":"UPSCommLost","severity":"critical","host":"tiger","ups":"tiger"},"annotations":{"summary":"upsmon has lost the tiger UPS for 5 minutes","description":"upsd has had no data from the UPS for 5 minutes, so a power failure now goes unseen: tiger never shuts down and crashes when the battery runs out. The usual cause is the usbhid-ups reconnect loop, see journalctl -u upsdrv and upsc tiger@localhost."},"startsAt":"'"$now"'","endsAt":"'"$(stamp '+10 min')"'"}]'
        ;;
      commok-notify)
        post '[{"labels":{"alertname":"UPSCommLost","severity":"critical","host":"tiger","ups":"tiger"},"annotations":{"summary":"upsmon has lost the tiger UPS for 5 minutes"},"endsAt":"'"$now"'"}]'
        ;;
      # REPLBATT repeats every 12h (RBWARNTIME) while RB is set; nothing marks it clearing.
      replbatt-notify)
        post '[{"labels":{"alertname":"UPSReplaceBattery","severity":"warning","host":"tiger","ups":"tiger"},"annotations":{"summary":"tiger UPS reports its battery needs replacing","description":"The UPS has set RB, usually after failing a self-test. Runtime on battery is no longer what battery.runtime claims."},"startsAt":"'"$now"'","endsAt":"'"$(stamp '+13 hours')"'"}]'
        ;;
      shutdown)
        post '[{"labels":{"alertname":"UPSShutdownInitiated","severity":"critical","host":"tiger","ups":"tiger"},"annotations":{"summary":"tiger shutting down on UPS battery","description":"Mains power has been out for ${toString upsShutdownSeconds}s. tiger is powering off so the network gear keeps the battery, and stays off until it is powered on by hand or the battery drains and mains returns."},"startsAt":"'"$now"'"}]'
        ${pkgs.util-linux}/bin/logger -t upssched \
          "UPS on battery for ${toString upsShutdownSeconds}s, forcing shutdown"
        # Alertmanager holds a new alert for group_wait (10s) before sending it.
        ${pkgs.coreutils}/bin/sleep 15
        ${pkgs.nut}/sbin/upsmon -c fsd
        ;;
    esac
  '';
in
{
  imports = [ ./hardware-configuration.nix ];

  boot = {
    # Use the systemd-boot EFI boot loader.
    loader = {
      systemd-boot = {
        enable = true;
        configurationLimit = 20; # Keep only 20 generations in /boot
      };
      efi.canTouchEfiVariables = true;
    };
    supportedFilesystems = [
      "zfs"
    ];
    zfs.forceImportRoot = false;
    binfmt.emulatedSystems = [
      "aarch64-linux"
      "armv7l-linux"
    ];
    # Disable legacy containers (conflicts with stateVersion < 22.05)
    enableContainers = false;
  };

  networking = {
    hostName = "tiger";
    hostId = "48661cc0";
    useDHCP = lib.mkDefault true;
    # The host end of the PIA namespace's veth link has a static address,
    # beside which dhcpcd would add an IPv4LL one and a 169.254.0.0/16 route.
    dhcpcd.denyInterfaces = [ "vethpia*" ];
  };

  time.timeZone = "America/New_York";
  i18n = {
    defaultLocale = "en_US.UTF-8";
    extraLocaleSettings = {
      LC_ALL = "en_US.UTF-8";
    };
  };

  services = {
    zfs = {
      autoScrub.enable = true;
      autoSnapshot.enable = false;
    };
    sanoid = {
      enable = true;
      extraArgs = [
        "--verbose"
        "--cron" # create snapshots, then purge expired ones
      ];
      datasets = {
        "storage/backups" = {
          autosnap = true;
          autoprune = true;

          # Long history lives on pika (monthly 36, yearly 15). pika never
          # snapshots, so these tiers exist to create what it keeps: 0 would
          # starve it, 1 still creates one per period.
          hourly = 4;
          daily = 31;
          monthly = 3;
          yearly = 1;
        };
        "storage/photos" = {
          autosnap = true;
          autoprune = true;

          # Same split as storage/backups: pika keeps monthly 24, yearly 10.
          hourly = 0;
          daily = 8;
          monthly = 3;
          yearly = 1;
        };
        "storage/projects" = {
          autosnap = true;
          autoprune = true;

          # Video projects: hundreds of GB of write-once camera footage
          # sitting next to a few hundred KB of edit decisions that change
          # every session. Hourly exists for the second of those and is
          # nearly free for the first, since unchanged footage is shared
          # between snapshots rather than copied into each one.
          #
          # No yearly tier, unlike the two above, and that asymmetry is the
          # point. A project is finite: it ships, the footage gets deleted,
          # and a yearly snapshot would pin those blocks for a year on a pool
          # already at 85%. Retention here is sized to survive an accident,
          # not to archive.
          hourly = 24;
          daily = 30;
          monthly = 2;
          yearly = 0;
        };
        "storage/media" = {
          autosnap = true;
          autoprune = true;

          # Re-acquirable, so not replicated. Three days is enough to undo a
          # mass delete or encryption by a media-group process, and is how
          # long a deleted or upgraded file keeps holding its space.
          hourly = 0;
          daily = 3;
          monthly = 0;
          yearly = 0;
        };
      };
    };
    openssh.ports = [ 2332 ];
  };

  nix.settings.trusted-users = [ "svc.nixbuild" ];
  services.openssh.settings.AllowUsers = [
    "svc.syncoid"
    "svc.nixbuild"
  ];

  users = {
    # for backup reasons
    users = {
      "svc.syncoid" = {
        isNormalUser = true;
        # Its own group, not svc.backup: that one can write
        # /mnt/backups/kristen, and a pull needs no filesystem access at all.
        group = "svc.syncoid";
        # No password, and no sudo. Its ZFS authority is the delegation
        # granted by the zfs-delegate-syncoid unit below: send, hold and
        # release. syncoid runs zfs commands over the session, so it keeps a
        # shell; restrict takes away pty, forwarding and user rc.
        #
        # The public half of the key pika's syncoid service uses. Its private
        # half is sops key pika_syncoid_ssh_key, readable only by the syncoid
        # user on pika.
        openssh.authorizedKeys.keys = [
          "from=\"${pikaAddress}\",restrict ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOyqBqFsTK779kr21wva3XrD3oq9QJoWIYml2y9J/4HF syncoid@pika"
        ];
      };
      # trex's remote builder. The forced command is what nix's legacy ssh://
      # store runs on the far end (`nix-store --serve --write`), so the key
      # can build and copy paths but never reach a shell. trusted-users is
      # what lets it submit unsigned derivations.
      "svc.nixbuild" = {
        isNormalUser = true;
        openssh.authorizedKeys.keys = [
          "command=\"${config.nix.package}/bin/nix-store --serve --write\",from=\"${trexSources}\",restrict ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINYGnEHYJv1C/hCkXZjHjKZI8t6cHHLLNhE11oTf9DOn root@trex-nix-remote-builder"
        ];
      };
    };
    # Group owner of /mnt/backups and the 2022 dump under
    # /mnt/backups/kristen, so it stays without a user of its own.
    groups."svc.backup".members = [ "kyle" ];
    groups."svc.syncoid" = { };
  };

  # ZFS delegation lives in pool metadata, not in the OS, so without this
  # unit nothing in Nix would know it exists and a pool re-import or a
  # recreated dataset would silently drop it. `zfs allow` is idempotent, so
  # re-asserting it on every activation costs nothing and self-heals.
  #
  # send,hold,release is the complete set for a pull. Not `receive`, not
  # `create`, not `destroy`: pika opens the connection and receives on its
  # own side, so tiger needs no write verb at all. Not `snapshot` either,
  # because sanoid on tiger owns snapshot creation and syncoid runs with
  # --no-sync-snap.
  systemd.services.zfs-delegate-syncoid = {
    description = "Delegate send rights on the backup datasets to svc.syncoid";
    wantedBy = [ "multi-user.target" ];
    after = [ "zfs.target" ];
    serviceConfig.Type = "oneshot";
    path = [ config.boot.zfs.package ];
    script = ''
      set -euo pipefail
      # An older grant on the pool itself carried destroy,mount,snapshot and
      # descended to every dataset under it, which would let a compromised
      # pika destroy the data it is supposed to be insuring. Delegations are
      # per-dataset, so granting the right set below does not revoke a wider
      # one above; this has to be explicit.
      zfs unallow -u svc.syncoid storage
      for ds in storage/photos storage/backups storage/projects; do
        zfs allow -u svc.syncoid send,hold,release "$ds"
      done
    '';
  };

  # sanoid's ExecStartPre and ExecStopPost run one `zfs allow` or `zfs
  # unallow` per dataset, each waiting on about two txg syncs. While an
  # import copies scratch-big to media on the same three disks a txg takes
  # 25-50 s, and the slowest command seen ran about 100 s against systemd's
  # default 90 s, which applies per command. TimeoutSec covers the stop side.
  systemd.services.sanoid.serviceConfig.TimeoutSec = "10min";

  fileSystems = {
    "/mnt/scratch-fast" = {
      device = "scratch/scratch";
      fsType = "zfs";
      neededForBoot = false;
    };
    "/mnt/backups" = {
      device = "storage/backups";
      fsType = "zfs";
      neededForBoot = false;
    };
    "/mnt/data" = {
      device = "storage/data";
      fsType = "zfs";
      neededForBoot = false;
    };
    "/mnt/media" = {
      device = "storage/media";
      fsType = "zfs";
      neededForBoot = false;
    };
    "/mnt/scratch-big" = {
      device = "storage/scratch-big";
      fsType = "zfs";
      neededForBoot = false;
    };
    "/mnt/photos" = {
      device = "storage/photos";
      fsType = "zfs";
      neededForBoot = false;
    };
    # Working video projects: the Resolve trees under ~/resolve on trex plus
    # the Resolve project library, pushed by backup-resolve-projects.
    #
    # pika replicates this; the archive bucket never sees it. Tier 3 is built
    # to hold family photos forever on a credential that cannot delete, and
    # video wants a holding pen you empty when a project ships. Those are
    # different jobs, so the offsite copy goes to its own bucket, pushed from
    # trex rather than from the replica. See tf/video-scratch.tf and the
    # backup doc's "The archive tier is not universal".
    #
    # Create the dataset once on the host:
    #   zfs create -o mountpoint=legacy storage/projects
    "/mnt/projects" = {
      device = "storage/projects";
      fsType = "zfs";
      neededForBoot = false;
    };
    # Immich library lives on its own dataset rather than sharing storage/photos
    # with the laptop dump, so it stays out of that dataset's snapshot policy.
    # Create the dataset once on the host: zfs create -o mountpoint=legacy storage/immich
    "/mnt/immich" = {
      device = "storage/immich";
      fsType = "zfs";
      neededForBoot = false;
    };
    # About 21 GB, all of it extracted from the media files and rebuilt by
    # the Subtitle Extract plugin's nightly run, so scratch, which nothing
    # snapshots or replicates. Create the dataset once on the host:
    #   zfs create -o mountpoint=legacy scratch/jellyfin-subtitles
    ${jellyfinSubtitles} = {
      device = "scratch/jellyfin-subtitles";
      fsType = "zfs";
      neededForBoot = false;
    };
  };
  # Without the mount, Jellyfin would refill the cache on the root disk.
  systemd.services.jellyfin.unitConfig.RequiresMountsFor = [ jellyfinSubtitles ];
  # A new dataset's root is root:root 0755, which Jellyfin cannot write.
  systemd.tmpfiles.settings.jellyfinSubtitles.${jellyfinSubtitles}.d = {
    inherit (config.services.jellyfin) user group;
    mode = "0700";
  };

  # pika faces the internet, so this key buys exactly one capability and no
  # shell: rrsync confines it to the one directory, -wo forbids reading the
  # other hosts' history back out, and -no-del stops it deleting them. Same
  # posture as its syncoid key, which carries only zfs send,hold,release.
  users.users.kyle.openssh.authorizedKeys.keys = [
    "command=\"${pkgs.rrsync}/bin/rrsync -wo -no-del /mnt/backups/kyle/histdb\",from=\"${pikaAddress}\",restrict ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA2MvhvbsUVV1HjzbP7tL553Ux5bJyYufICn1jMCCHu8 kyle-histdb@pika"
    # trex's unattended git bundle push, held to the same posture.
    "command=\"${pkgs.rrsync}/bin/rrsync -wo -no-del /mnt/backups/kyle/git\",from=\"${trexSources}\",restrict ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFdI5qaMnisu9vCuQgO0zfzhiAtYHrfS/5j+V4YG8y4l kyle-backup-git-repos@trex"
  ];

  # Shell history lives on the root disk, which is out of scope by design
  # (docs/backup-strategy.md). Landing a snapshot in storage/backups is what
  # puts it behind the snapshot, replication and S3 tiers, per the rule that
  # the dataset is the backup boundary. trex and pika push their copies here.
  systemd.services.histdb-backup = {
    description = "Snapshot the shell history database into storage/backups";
    environment.TEXTFILE_DIR = config.systemFoundry.monitoringStack.nodeExporter.textfileDirectory;
    serviceConfig = {
      Type = "oneshot";
      User = "kyle";
      SupplementaryGroups = [ "textfile" ];
      ExecStart = "${pkgs.histdb-backup}/bin/histdb-backup /mnt/backups/kyle/histdb";
    };
  };

  # The textfile directory is sticky, so a file any other user owns blocks
  # the rename that replaces it.
  systemd.tmpfiles.settings.histdb-backup."${config.systemFoundry.monitoringStack.nodeExporter.textfileDirectory}/histdb_backup.prom".z =
    {
      mode = "0644";
      user = "kyle";
      group = "textfile";
    };

  systemd.timers.histdb-backup = {
    description = "Daily shell history snapshot";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
    };
  };

  # trex's maildir syncs both ways, so a mistake there reaches the server.
  # This copy is pull-only: Sync Pull never writes to the server. Server-side
  # deletions are mirrored, and the undo is a storage/backups snapshot.
  # ondy.org skips Deleted Messages, Junk and Drafts. ondy.me and Gmail are
  # being retired, so they keep everything except Gmail's Spam and Trash,
  # which All Mail leaves out.
  systemd.services.mail-backup =
    let
      account =
        {
          name,
          host,
          user,
          secret,
          dir,
          patterns,
        }:
        ''
          IMAPAccount ${name}
          Host ${host}
          User ${user}
          PassCmd "${pkgs.coreutils}/bin/cat ${config.sops.secrets.${secret}.path}"
          TLSType IMAPS
          CertificateFile /etc/ssl/certs/ca-certificates.crt

          IMAPStore ${name}-remote
          Account ${name}

          MaildirStore ${name}-local
          Path /mnt/backups/kyle/mail/${dir}/
          Inbox /mnt/backups/kyle/mail/${dir}/Inbox
          SubFolders Verbatim

          Channel ${name}
          Far :${name}-remote:
          Near :${name}-local:
          Patterns ${patterns}
          Sync Pull
          Create Near
          Expunge Near
          SyncState *

        '';
    in
    {
      description = "Pull kyle@ondy.org, kyle@ondy.me and kyleondy@gmail.com into storage/backups";
      unitConfig.RequiresMountsFor = "/mnt/backups";
      environment.TEXTFILE_DIR = config.systemFoundry.monitoringStack.nodeExporter.textfileDirectory;
      serviceConfig = {
        Type = "oneshot";
        # An IMAP timeout fails one run and clears at the next. A unit
        # waiting to restart reads as activating, never failed, so a
        # failure that persists shows up as MailBackupStale. The delay
        # backs off to an hour so a rejected password is not retried every
        # 5 minutes from the WAN address Alertmanager also sends mail from.
        Restart = "on-failure";
        RestartSec = "5min";
        RestartSteps = 3;
        RestartMaxDelaySec = "1h";
        User = "kyle";
        SupplementaryGroups = [ "textfile" ];
        ExecStart = lib.getExe (
          pkgs.writeShellApplication {
            name = "mail-backup";
            runtimeInputs = [ pkgs.isync ];
            text = ''
              mbsync --config ${
                pkgs.writeText "mail-backup-isyncrc" (
                  lib.concatMapStrings account [
                    {
                      name = "kyle_at_ondy_org";
                      host = "london.mxroute.com";
                      user = "kyle@ondy.org";
                      secret = "email_kyle_ondy_org";
                      dir = "ondy.org";
                      patterns = "INBOX Archive Sent";
                    }
                    {
                      name = "kyle_at_ondy_me";
                      host = "london.mxroute.com";
                      user = "kyle@ondy.me";
                      secret = "email_kyle_ondy_me";
                      dir = "ondy.me";
                      patterns = "*";
                    }
                    {
                      name = "kyleondy_at_gmail_com";
                      host = "imap.gmail.com";
                      user = "kyleondy@gmail.com";
                      secret = "email_kyleondy_gmail_com";
                      dir = "gmail.com";
                      patterns = ''INBOX "[Gmail]/All Mail"'';
                    }
                  ]
                )
              } --all

              {
                echo '# HELP mail_backup_last_success_timestamp_seconds Unix time mbsync last pulled every account into storage/backups'
                echo '# TYPE mail_backup_last_success_timestamp_seconds gauge'
                echo "mail_backup_last_success_timestamp_seconds $(date +%s)"
              } >"$TEXTFILE_DIR/mail_backup.prom.tmp"
              mv -f "$TEXTFILE_DIR/mail_backup.prom.tmp" "$TEXTFILE_DIR/mail_backup.prom"
            '';
          }
        );
        ProtectSystem = "strict";
        ReadWritePaths = [
          "/mnt/backups/kyle/mail"
          config.systemFoundry.monitoringStack.nodeExporter.textfileDirectory
        ];
      };
    };

  systemd.timers.mail-backup = {
    description = "Hourly mail backup";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "hourly";
      Persistent = true;
    };
  };

  # The UDM Pro's newest Network autobackup and Protect config. Fixed names,
  # so each pull replaces the last and the storage/backups snapshots hold the
  # history. The key's line on the UDM forces a tar of those two files and
  # nothing else; docs/backup-strategy.md has it.
  systemd.services.udm-backup =
    let
      udm = "10.25.89.1";
      knownHosts = pkgs.writeText "udm-known-hosts" "${udm} ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOKYhS4Cva5mOBiuI3l/3bN3T2diG29KNxyEq/tt7QhC";
    in
    {
      description = "Pull the UDM Pro's newest Network and Protect backups into storage/backups";
      unitConfig.RequiresMountsFor = "/mnt/backups";
      environment.TEXTFILE_DIR = config.systemFoundry.monitoringStack.nodeExporter.textfileDirectory;
      serviceConfig = {
        Type = "oneshot";
        TimeoutStartSec = "10min";
        # ReadWritePaths fails the unit on a missing path, and tmpfiles
        # refuses anything below apps/: kyle owns /mnt/backups, so the step
        # to root-owned apps/ is an unsafe path transition. `+` runs this
        # outside the sandbox.
        ExecStartPre = "+${pkgs.coreutils}/bin/install -d -m 0700 /mnt/backups/apps/udm";
        ExecStart = lib.getExe (
          pkgs.writeShellApplication {
            name = "udm-backup";
            runtimeInputs = [
              pkgs.openssh
              pkgs.gnutar
            ];
            text = ''
              dest=/mnt/backups/apps/udm
              tmp=$(mktemp -d "$dest/.pull.XXXXXX")
              trap 'rm -rf "$tmp"' EXIT

              ssh -T -i ${config.sops.secrets.udm_backup_ssh_key.path} \
                -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=30 \
                -o StrictHostKeyChecking=yes -o UserKnownHostsFile=${knownHosts} \
                root@${udm} | tar -xf - --no-same-owner -C "$tmp"

              mv -f "$tmp"/autobackup_*.unf "$dest/network.unf"
              mv -f "$tmp"/unifi_protect_backup.*.zip "$dest/protect.zip"

              # The UDM's write time, not the pull's, so a UDM that stops
              # backing up ages this the same as a pull that fails.
              {
                echo '# HELP udm_backup_file_timestamp_seconds Unix time the UDM wrote the backup tiger last pulled'
                echo '# TYPE udm_backup_file_timestamp_seconds gauge'
                echo "udm_backup_file_timestamp_seconds{file=\"network\"} $(stat -c %Y "$dest/network.unf")"
                echo "udm_backup_file_timestamp_seconds{file=\"protect\"} $(stat -c %Y "$dest/protect.zip")"
              } >"$TEXTFILE_DIR/udm_backup.prom.tmp"
              mv -f "$TEXTFILE_DIR/udm_backup.prom.tmp" "$TEXTFILE_DIR/udm_backup.prom"
            '';
          }
        );
        ProtectSystem = "strict";
        ReadWritePaths = [
          "/mnt/backups/apps/udm"
          config.systemFoundry.monitoringStack.nodeExporter.textfileDirectory
        ];
      };
    };

  # The Network app writes at 00:00 UTC and Protect at 00:00 New York time,
  # so 03:00 local follows both year-round. 03:00 rather than 02:00 because
  # the spring DST change skips 02:00.
  systemd.timers.udm-backup = {
    description = "Daily UDM Pro backup pull";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 03:00";
      Persistent = true;
    };
  };

  # media managment
  #
  # Only kyle, the one account with no other route in. Every service that
  # touches the media tree gets it as its primary group instead, from the
  # `group = mediaGroup` lines further down.
  users.groups."${mediaGroup}".members = [ "kyle" ];

  # Media/download directory layout. The library lives on /mnt/media and
  # downloads on /mnt/scratch-big. No /mnt/storage compat symlinks needed.
  # Downloads land on a different dataset than the library, so imports copy
  # rather than hardlink.
  systemd.tmpfiles.rules = [
    # Secrets live in both. Only kyle touches kyle/, only the root *arr-backup,
    # udm-backup and jellyfin-history-backup units touch apps/, and pika reads
    # through zfs send. `d`, not `z`: `z` refuses kyle-owned /mnt/backups to
    # root-owned apps/ as an unsafe path transition and fails
    # systemd-tmpfiles-resetup.
    "d /mnt/backups/kyle 0700 kyle kyle -"
    "d /mnt/backups/apps 0700 root root -"
    # rrsync refuses to start if its restricted directory is absent, so this
    # cannot be left to whichever histdb-backup run happens to land first.
    "d /mnt/backups/kyle/histdb 0755 kyle kyle -"
    "d /mnt/backups/kyle/git 0755 kyle kyle -"
    # mbsync creates mailboxes but not the store root.
    "d /mnt/backups/kyle/mail 0700 kyle kyle -"
    "d /mnt/backups/kyle/mail/ondy.org 0700 kyle kyle -"
    "d /mnt/backups/kyle/mail/ondy.me 0700 kyle kyle -"
    "d /mnt/backups/kyle/mail/gmail.com 0700 kyle kyle -"
    # A freshly created dataset mounts as root:root, and backup-resolve-projects
    # comes in over ssh as kyle.
    #
    # This rule loses a race on the one activation that introduces the mount.
    # systemd-tmpfiles-setup runs before mnt-projects.mount there, so it
    # chowns the directory that the mount then covers, and the dataset root
    # underneath stays root:root:
    #
    #   rsync: [Receiver] mkdir "/mnt/projects/resolve" failed:
    #   Permission denied (13)
    #
    # Boot orders these correctly through local-fs.target, so this bites once
    # per new dataset and never again. Settle it in place rather than
    # rebooting for it:
    #
    #   systemd-tmpfiles --create --prefix=/mnt/projects
    "d /mnt/projects 0755 kyle kyle -"
    # svc.deploy owns so it can set timestamps via rsync; caddy group for serving.
    "d /var/www/kyleondy.com 0775 svc.deploy caddy -"
    "d /var/www/cogsworth.ondy.org 0775 svc.deploy caddy -"
    # Library subdirs missing on tiger (movies/tv already exist)
    "d /mnt/media/music 2775 root ${mediaGroup} -"
    "d /mnt/media/books 2775 root ${mediaGroup} -"
    # Real download tree on scratch-big (matches SABnzbd categories)
    "d /mnt/scratch-big/downloads 0755 root ${mediaGroup} -"
    "d /mnt/scratch-big/downloads/incomplete 0775 sabnzbd ${mediaGroup} -"
    "d /mnt/scratch-big/downloads/complete 0775 root ${mediaGroup} -"
    "d /mnt/scratch-big/downloads/complete/movies 0775 root ${mediaGroup} -"
    "d /mnt/scratch-big/downloads/complete/tv 0775 root ${mediaGroup} -"
    "d /mnt/scratch-big/downloads/complete/music 0775 root ${mediaGroup} -"
    "d /mnt/scratch-big/downloads/complete/books 0775 root ${mediaGroup} -"
    # Torrent download tree, kept separate from SABnzbd's above: torrent
    # completions need to stay in place for seeding, usenet completions don't.
    "d /mnt/scratch-big/torrents 0755 root ${mediaGroup} -"
    "d /mnt/scratch-big/torrents/incomplete 0775 qbittorrent ${mediaGroup} -"
    "d /mnt/scratch-big/torrents/complete 0775 root ${mediaGroup} -"
    "d /mnt/scratch-big/torrents/complete/movies 0775 root ${mediaGroup} -"
    "d /mnt/scratch-big/torrents/complete/tv 0775 root ${mediaGroup} -"
    "d /mnt/scratch-big/torrents/complete/music 0775 root ${mediaGroup} -"
    "d /mnt/scratch-big/torrents/complete/books 0775 root ${mediaGroup} -"

    # Guarantee immich can READ the photo archive. This ACL grants read, it
    # does not deny write, so it is not what makes the archive read-only:
    # systemFoundry.immich.externalLibraryPaths does that, by remounting the
    # path read-only in the service sandbox. The archive is currently
    # kyle:kyle 0755, so `other` already grants immich the same read this ACL
    # does. The ACL earns its place by surviving a tightening: if the archive
    # ever stops being world-readable (a chmod, or an rsync running under a
    # restrictive umask), immich keeps read access instead of silently
    # failing to index.
    #
    # "A+" sets a default ACL on the directory, so files rsynced in later
    # (via photos-promote / backup-photos) automatically pick up
    # group-immich read. This does NOT retroactively cover files that
    # existed before the ACL was set.
    #
    # PREREQUISITE (one-time, manual, not run by this config -- ZFS
    # datasets don't accept POSIX ACLs until acltype is enabled, and
    # existing files need a one-time backfill):
    #   zfs set acltype=posixacl storage/photos
    #   setfacl -R -m g:immich:rX /mnt/photos/personal/photos/archive
    "A+ /mnt/photos/personal/photos/archive - - - - g:immich:rX"
  ]
  # Syncthing creates each folder beneath this, which it cannot do in
  # /mnt/backups itself (owned by kyle).
  ++ map (
    dir:
    "d /mnt/backups/${dir} 0750 ${config.services.syncthing.user} ${config.services.syncthing.group} -"
  ) (lib.attrNames windowsBackupDirs);
  # Read alamode-advisor's reports in /var/lib/alamode-advisor/reports.
  users.users.kyle.extraGroups = [ "alamode-advisor" ];

  # media is jellyfin's primary group (set below), so only the GPU group
  # needs adding here. DeviceAllow limits it to renderD128, so `video`, which
  # owns only the card nodes, would grant nothing.
  systemd.services.jellyfin.serviceConfig.SupplementaryGroups = [ "render" ];

  # The media services run under ProtectSystem=strict, so these are the only
  # paths under /mnt each one can write: its root folder plus the category
  # directory its download clients complete into, as the apps' own APIs
  # report them. A missing path fails the unit at start, hence the mount
  # dependencies.
  systemd.services.sonarr = {
    serviceConfig.ReadWritePaths = [
      "/mnt/media/tv"
      "/mnt/scratch-big/downloads/complete/tv"
      "/mnt/scratch-big/torrents/complete/tv"
    ];
    unitConfig.RequiresMountsFor = [
      "/mnt/media"
      "/mnt/scratch-big"
    ];
  };
  systemd.services.radarr = {
    serviceConfig.ReadWritePaths = [
      "/mnt/media/movies"
      "/mnt/scratch-big/downloads/complete/movies"
      "/mnt/scratch-big/torrents/complete/movies"
    ];
    unitConfig.RequiresMountsFor = [
      "/mnt/media"
      "/mnt/scratch-big"
    ];
  };
  systemd.services.lidarr = {
    serviceConfig.ReadWritePaths = [
      "/mnt/media/music"
      "/mnt/scratch-big/downloads/complete/music"
    ];
    unitConfig.RequiresMountsFor = [
      "/mnt/media"
      "/mnt/scratch-big"
    ];
  };
  # Subtitles land beside the video.
  systemd.services.bazarr = {
    serviceConfig.ReadWritePaths = [
      "/mnt/media/tv"
      "/mnt/media/movies"
    ];
    unitConfig.RequiresMountsFor = [ "/mnt/media" ];
  };

  # The apps take their API key from sops rather than generating one, so the
  # copies the exporters, recyclarr and the janitor read are the key itself.
  # The variable overrides the generated key that config.xml keeps, without
  # rewriting it.
  sops.templates = lib.genAttrs' [ "sonarr" "radarr" "lidarr" "prowlarr" ] (
    app:
    lib.nameValuePair "${app}-env" {
      content = "${lib.toUpper app}__AUTH__APIKEY=${config.sops.placeholder."${app}_api_key"}\n";
      # The exporter holds a LoadCredential copy taken at its start.
      restartUnits = [
        "${app}.service"
        "exportarr-${app}.service"
      ];
    }
  );
  services.sonarr.environmentFiles = [ config.sops.templates.sonarr-env.path ];
  services.radarr.environmentFiles = [ config.sops.templates.radarr-env.path ];
  services.lidarr.environmentFiles = [ config.sops.templates.lidarr-env.path ];
  services.prowlarr.environmentFiles = [ config.sops.templates.prowlarr-env.path ];

  # Unset, bazarr's index page serves the API key to anyone. The module sets
  # these over config.yaml on every start.
  services.bazarr.settings = {
    auth = {
      type = "form";
      username = "kyle";
      apikey._secret = config.sops.secrets.bazarr_api_key.path;
    };
    general.ip = "127.0.0.1";
  };

  # auth.password holds the md5 hex of the password, and sops holds the
  # password itself, so the hash is written into config.yaml at each start.
  systemd.services.bazarr.preStart = ''
    conf=${config.services.bazarr.dataDir}/config/config.yaml
    if [ -f "$conf" ]; then
      PW=$(tr -d '\n' < ${config.sops.secrets.bazarr_ui_password.path} | ${pkgs.coreutils}/bin/md5sum | cut -d' ' -f1) \
        ${pkgs.yq-go}/bin/yq -i '.auth.password = strenv(PW)' "$conf"
    fi
  '';

  # ---------------------------------------------------------------------------
  # SMB file sharing for LAN clients (trex, the Mac). Two authenticated,
  # read-write shares: /mnt/data (general files) and /mnt/photos (the laptop
  # photo dump).
  #
  #   * No Time Machine: network TM over SMB is notorious for silently
  #     invalidating its whole backup history. The data worth protecting
  #     already lives on tiger (snapshotted; photos also archived to S3), so
  #     the Mac's own OS state is treated as disposable.
  #   * No media share: Jellyfin already serves /mnt/media over HTTP.
  #   * /mnt/photos caveat: trex pushes into it with `rsync -a --delete`
  #     (backup-photos-to-dr.sh), so that rsync is authoritative. Anything
  #     written there outside of it gets deleted on trex's next sync.
  #     Accepted for now; revisit once the photo pipeline is reworked.
  #   * LAN-only via defense in depth: smbd binds only to the LAN interface,
  #     Samba's own hosts allow/deny restricts to loopback + private ranges,
  #     and the host firewall (normally off, see deployment_target.nix) is
  #     force-enabled here with 445 opened only on that interface. The router
  #     forwards just 80/443 to tiger, so 445 was never WAN-reachable even
  #     before this, but the belt-and-suspenders costs nothing.
  # ---------------------------------------------------------------------------
  services.samba = {
    enable = true;
    openFirewall = false; # 445 is opened explicitly below, LAN interface only
    nmbd.enable = false; # NetBIOS not needed for macOS; avahi handles discovery
    settings = {
      global = {
        "server string" = "tiger";
        "workgroup" = "WORKGROUP";
        "security" = "user";
        "map to guest" = "never";
        "server min protocol" = "SMB3";
        "bind interfaces only" = "yes";
        "interfaces" = "lo enp10s0";
        # Coarse RFC1918 allowlist (plus loopback); tighten to the exact LAN
        # CIDR if it's ever pinned down elsewhere in this repo. The interface
        # bind above and the router's port-forward scope (80/443 only, not
        # 445) already keep this off the WAN regardless.
        "hosts allow" = "127. 192.168. 10. 172.16.";
        "hosts deny" = "0.0.0.0/0";
        # macOS (vfs_fruit) friendliness: correct AppleDouble/resource-fork
        # handling, sane renames, no stray ._ files.
        "vfs objects" = "catia fruit streams_xattr";
        "fruit:metadata" = "stream";
        "fruit:resource" = "stream";
        "fruit:posix_rename" = "yes";
        "fruit:veto_appledouble" = "no";
        "fruit:nfs_aces" = "no";
        "fruit:wipe_intentionally_left_blank_rfork" = "yes";
        "fruit:delete_empty_adfiles" = "yes";
      };
      # Share names are tiger-prefixed because the mountpoint is named after
      # the share: trex mounts these at ~/mounts/tiger-data and
      # ~/mounts/tiger-photos (smbMountRoot in trex/home.nix) rather than a
      # context-free ~/mounts/data.
      tiger-data = {
        path = "/mnt/data";
        "valid users" = "kyle";
        "read only" = "no";
        "force user" = "kyle";
        "force group" = "kyle";
        "create mask" = "0644";
        "directory mask" = "0755";
      };
      tiger-photos = {
        path = "/mnt/photos";
        "valid users" = "kyle";
        "read only" = "no";
        "force user" = "kyle";
        "force group" = "kyle";
        "create mask" = "0644";
        "directory mask" = "0755";
      };
    };
  };

  # Seed the Samba passwords (separate from the system login passwords) from
  # sops secrets before smbd starts, the same pattern as nut-genpass below but
  # sops-backed instead of self-generated since these credentials get typed
  # into a Mac and a Windows PC. Idempotent: smbpasswd -a resets the password
  # at each run, which is every boot and every change to smb_kyle_password
  # (its restartUnits).
  systemd.services.samba-smbpasswd-seed = {
    description = "Seed the Samba passwords from sops";
    wantedBy = [ "multi-user.target" ];
    before = [ "samba-smbd.service" ];
    path = [ pkgs.samba ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script =
      let
        seed = user: secret: ''
          pw=$(cat ${secret})
          printf '%s\n%s\n' "$pw" "$pw" | smbpasswd -s -a ${user}
          smbpasswd -e ${user}
        '';
      in
      ''
        set -euo pipefail
        ${seed "kyle" config.sops.secrets.smb_kyle_password.path}
      '';
  };

  # One-way: the laptop's folders are send-only and these are receive-only,
  # so nothing on tiger ever reaches the laptop, and a deletion that
  # propagates is undone from a snapshot. No Syncthing versioning, since
  # sanoid and pika already keep the history.
  #
  # LAN only. Discovery and relays would carry the laptop's traffic through
  # public servers, and NAT traversal would ask the router to forward 22000
  # from the WAN. The laptop dials tiger by name, so tiger never has to reach
  # into the LAN, which the router forbids anyway.
  #
  # The GUI listens on loopback only, but every local process can reach
  # loopback, and without a login any of them could share these folders with
  # a new device. Tools use the API key, which the password does not affect.
  # Setting settings.gui makes syncthing-init PUT the whole GUI section, which
  # issues a new API key on every run, so read the key from config.xml.
  services.syncthing = {
    enable = true;
    guiPasswordFile = config.sops.secrets.syncthing_gui_password.path;
    settings = {
      gui.user = "kyle";
      options = {
        globalAnnounceEnabled = false;
        localAnnounceEnabled = false;
        relaysEnabled = false;
        natEnabled = false;
      };
      devices = lib.mapAttrs (_: m: { id = m.device; }) (
        lib.filterAttrs (_: m: m.device != null) windowsBackupDirs
      );
      folders = lib.listToAttrs (
        map (
          f:
          lib.nameValuePair f.id {
            path = "/mnt/backups/${f.dir}/${f.folder}";
            label = f.folder;
            type = "receiveonly";
            devices = lib.optional (f.device != null) f.dir;
            ignorePatterns = windowsBackupIgnores;
          }
        ) windowsBackupFolders
      );
    };
  };

  # tiger initiates nothing, so a laptop that stops running Syncthing leaves
  # no failed unit and no exit code to watch. This asks tiger's Syncthing
  # whether the laptop is sharing every one of its folders and tiger has
  # nothing left to pull, and on a yes touches a per-machine stamp. The
  # stamp's mtime is the last success, on disk so that a restart of either
  # end does not reset it.
  systemd.services.win-backup-exporter = {
    description = "Export Windows backup freshness to node_exporter textfile";
    serviceConfig = {
      Type = "oneshot";
      User = "root";
      StateDirectory = "win-backup-exporter";
    };
    path = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
      pkgs.libxml2
    ];
    script = ''
      set -euo pipefail
      readonly OUTFILE="/var/lib/prometheus-node-exporter-text-files/windows_backup.prom"
      readonly ST_CONFIG="${config.services.syncthing.configDir}/config.xml"

      # The key goes to curl on stdin, never on its command line.
      api() {
        printf 'header = "X-API-Key: %s"\n' \
          "$(xmllint --xpath 'string(configuration/gui/apikey)' "$ST_CONFIG")" |
          curl -sf -K - "http://${config.services.syncthing.guiAddress}/rest/$1"
      }

      # in_sync <device> <folder>...
      # remoteState is "valid" only while the device is connected and sharing
      # that folder back, so a folder the laptop never accepted, or paused,
      # cannot read as in sync just because tiger has nothing to pull.
      in_sync() {
        local device=$1 folder
        shift
        for folder in "$@"; do
          api "db/completion?folder=$folder&device=$device" |
            jq -e '.remoteState == "valid"' >/dev/null || return 1
          api "db/status?folder=$folder" |
            jq -e '.state == "idle" and .needTotalItems == 0 and .pullErrors == 0' >/dev/null || return 1
        done
      }

      ${lib.concatStrings (
        lib.mapAttrsToList (
          dir: m:
          lib.optionalString (m.device != null) ''
            if in_sync ${m.device} ${
              lib.concatMapStringsSep " " (f: f.id) (lib.filter (f: f.dir == dir) windowsBackupFolders)
            }; then
              touch "$STATE_DIRECTORY/${dir}"
            fi
          ''
        ) windowsBackupDirs
      )}

      tmp=$(mktemp "$OUTFILE.XXXXXX")
      {
        printf '# HELP windows_backup_last_success_timestamp_seconds Unix time tiger last saw this machine connected and fully synced\n'
        printf '# TYPE windows_backup_last_success_timestamp_seconds gauge\n'
        # mtime and not %W: birth time reads 0 where the filesystem does not
        # carry it, and a 0 anchor makes the grace window in
        # WindowsBackupNeverSucceeded elapse instantly instead of holding.
        printf '# HELP windows_backup_target_mtime_seconds Unix time this machine directory last changed\n'
        printf '# TYPE windows_backup_target_mtime_seconds gauge\n'
        ${lib.concatMapStrings (dir: ''
          ts=$(stat -c %Y "$STATE_DIRECTORY/${dir}" 2>/dev/null || echo 0)
          created=$(stat -c %Y "/mnt/backups/${dir}" 2>/dev/null || echo 0)
          printf 'windows_backup_last_success_timestamp_seconds{machine="%s"} %s\n' "${dir}" "$ts"
          printf 'windows_backup_target_mtime_seconds{machine="%s"} %s\n' "${dir}" "$created"
        '') (lib.attrNames windowsBackupDirs)}
      } > "$tmp"
      chmod 0644 "$tmp"
      mv -fT "$tmp" "$OUTFILE"
    '';
  };

  systemd.timers.win-backup-exporter = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      # Short enough to catch a laptop opened for half an hour.
      OnUnitActiveSec = "15min";
      Persistent = true;
    };
  };

  services.sabnzbd = {
    settings.misc = {
      bandwidth_max = "30M";
      bandwidth_perc = 100;
      cache_limit = "1G";
      api_key = "@sabnzbd_api_key@";
    };
    secretValues."@sabnzbd_api_key@" = config.sops.secrets.sabnzbd_api_key.path;
  };

  # SABnzbd unpacks rar, zip and 7z and nothing else: SEVENZIP_RE in
  # sabnzbd/filesystem.py is `\.(zip|7z)$` and there is no tar unpacker behind
  # it. A release that ships as one .tar therefore lands in the completed tree
  # still archived, and lidarr parks the job on "Found archive file, might need
  # to be extracted" and retries it forever.
  #
  # A post-processing script is SABnzbd's own hook for this, but a sweep needs
  # no cooperation from SABnzbd at all, and it clears the jobs that piled up
  # before it existed.
  #
  # Runs as sabnzbd, never root: complete/ is writable by the whole media
  # group, and GNU tar follows a symlink already on disk where an archive
  # member's parent directory should be. No tar flag turns that off, so the
  # sandbox is what bounds where a planted link can lead.
  systemd.services.untar-downloads = {
    description = "Extract .tar releases SABnzbd cannot unpack";
    serviceConfig = {
      Type = "oneshot";
      User = "sabnzbd";
      Group = mediaGroup;
      SupplementaryGroups = [ "textfile" ];
      # The *arr apps move and delete what lands here as the media group.
      UMask = "0002";

      ReadWritePaths = [
        "/mnt/scratch-big/downloads/complete"
        config.systemFoundry.monitoringStack.nodeExporter.textfileDirectory
      ];
      PrivateNetwork = true;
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
      RestrictAddressFamilies = [ "AF_UNIX" ];
    };
    path = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.gawk
      pkgs.gnutar
    ];
    script = ''
      set -euo pipefail

      readonly OUTFILE="${config.systemFoundry.monitoringStack.nodeExporter.textfileDirectory}/untar_downloads.prom"
      now=$(date +%s)
      tmp=$(mktemp "$OUTFILE.XXXXXX")

      # The counters have to carry across runs or increase() reads every sweep
      # as a reset. index()==1 anchors the name; "^" would match literally.
      prior_metric() {
        awk -v pat="$1 " 'index($0, pat) == 1 { print $2 }' "$OUTFILE" 2>/dev/null || true
      }

      extracted=$(prior_metric untar_downloads_extracted_total)
      extracted=''${extracted:-0}
      # Deliberately not carried: a tar that will never extract would add one
      # every sweep and read as 96 failures a day instead of one stuck file.
      stuck=0

      # Process substitution and not a pipe: a piped `while` runs in a subshell
      # and both counters would be discarded at the end of the loop.
      #
      # -mmin +5 keeps the sweep off a tar SABnzbd is still writing out.
      while IFS= read -r -d "" archive; do
        dir=$(dirname "$archive")
        # Without --absolute-names, GNU tar strips a leading / and skips any
        # member containing "..", and a symlink member pointing out of the
        # tree is extracted as a placeholder until the archive is done, so
        # later members cannot be written through it. A symlink already on
        # disk in a member's own place is unlinked and replaced.
        if tar --no-same-owner --no-same-permissions -xf "$archive" -C "$dir"; then
          rm -f "$archive"
          extracted=$(( extracted + 1 ))
          echo "extracted $archive"
        else
          stuck=$(( stuck + 1 ))
          echo "failed to extract $archive" >&2
        fi
      done < <(find /mnt/scratch-big/downloads/complete \
                 -maxdepth 3 -type f -name '*.tar' -mmin +5 -print0)

      {
        printf '# HELP untar_downloads_extracted_total Archives extracted and removed\n'
        printf '# TYPE untar_downloads_extracted_total counter\n'
        printf 'untar_downloads_extracted_total %s\n' "$extracted"
        printf '# HELP untar_downloads_stuck_archives Archives left in place by the last sweep\n'
        printf '# TYPE untar_downloads_stuck_archives gauge\n'
        printf 'untar_downloads_stuck_archives %s\n' "$stuck"
        printf '# HELP untar_downloads_last_run_timestamp_seconds Unix time of the last sweep\n'
        printf '# TYPE untar_downloads_last_run_timestamp_seconds gauge\n'
        printf 'untar_downloads_last_run_timestamp_seconds %s\n' "$now"
      } > "$tmp"
      chmod 0644 "$tmp"
      mv -fT "$tmp" "$OUTFILE"
    '';
  };

  # The textfile directory is sticky, so a file any other user owns blocks
  # the rename that replaces it.
  systemd.tmpfiles.settings.untar-downloads."${config.systemFoundry.monitoringStack.nodeExporter.textfileDirectory}/untar_downloads.prom".z =
    {
      mode = "0644";
      user = "sabnzbd";
      group = "textfile";
    };

  systemd.timers.untar-downloads = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "10min";
      OnUnitActiveSec = "15min";
      Persistent = true;
    };
  };

  # mDNS/Bonjour advertisement so tiger shows up in Finder's Network sidebar
  # and `smb://tiger.local` resolves. LAN-scoped: 5353/udp is link-local
  # multicast, never routed to the WAN.
  #
  # That link-local scope means trex cannot use it: trex sits on 10.24.89.0/24
  # and tiger on 10.25.89.0/24, and mDNS does not cross the subnet boundary.
  # trex's mount agents therefore address tiger as tiger.dmz.1ella.com (the
  # same name its buildMachines entry uses), which resolves to 10.25.89.6 and
  # is routed. This block still serves clients on tiger's own subnet.
  services.avahi = {
    enable = true;
    nssmdns4 = true;
    settings.publish = {
      disable-publishing = false;
      disable-user-service-publishing = false;
      publish-addresses = true;
    };
    extraServiceFiles = {
      smb = ''
        <?xml version="1.0" standalone='no'?><!DOCTYPE service-group SYSTEM "avahi-service.dtd">
        <service-group>
          <name replace-wildcards="yes">%h</name>
          <service>
            <type>_smb._tcp</type>
            <port>445</port>
          </service>
        </service-group>
      '';
    };
  };

  # avahi-dbus.conf carries a <policy group="netdev"> stanza granting SetHostName.
  # NixOS only creates that group under NetworkManager, which tiger does not run,
  # so dbus-daemon logs "Unknown group" on every config parse. Empty is enough:
  # the policy just needs the name to resolve.
  users.groups.netdev = { };

  # deployment_target.nix (shared by every host) disables the firewall; tiger
  # enables it. Every port opened here is scoped to enp10s0, the only uplink,
  # because vethpia0 leads into the qBittorrent PIA namespace, whose forwarded
  # port takes connections from the internet. caddyReverseProxy, openssh and
  # avahi would otherwise open theirs on every interface, so their own
  # openFirewall is off (caddyReverseProxy's under systemFoundry below) and
  # their ports are listed here.
  #
  # The router forwards only 80 and 443 to enp10s0, but the interface alone
  # would not stop a future port-forward from exposing plaintext 8096;
  # Jellyfin's rules also require a 10.0.0.0/8 source, which a forwarded WAN
  # connection never has.
  networking.firewall.enable = lib.mkForce true;
  services.openssh.openFirewall = false;
  services.avahi.openFirewall = false;
  networking.firewall.interfaces."enp10s0" = {
    allowedTCPPorts = [
      80
      443
      445
      22000
    ];
    allowedUDPPorts = [
      5353
      22000
    ];
  };
  # sshd answers only the LAN and trex's WireGuard pool; nothing in the DMZ
  # logs in. IPv6 gets no rule, so ssh over v6 is refused.
  networking.firewall.extraCommands = ''
    iptables -A nixos-fw -i enp10s0 -s 10.24.89.0/24 -p tcp --dport 2332 -j nixos-fw-accept
    iptables -A nixos-fw -i enp10s0 -s 192.168.5.0/24 -p tcp --dport 2332 -j nixos-fw-accept
    iptables -A nixos-fw -i enp10s0 -s 10.0.0.0/8 -p tcp --dport 8096 -j nixos-fw-accept
    iptables -A nixos-fw -i enp10s0 -s 10.0.0.0/8 -p udp --dport 7359 -j nixos-fw-accept
  '';

  # ---------------------------------------------------------------------------
  # UPS monitoring, automatic shutdown, and power-loss alerts
  # (Tripp Lite, USB 09ae:2012)
  #
  # NUT runs the driver + upsd locally and upsmon watches the line status.
  #
  #   * On mains loss, upssched immediately pushes a "UPS on battery" alert to
  #     the local Alertmanager (emailed like every other alert) and starts a
  #     90s timer (upsShutdownSeconds), long enough to ride out a short outage.
  #   * If power returns first, the alert resolves and the timer is cancelled.
  #   * If power is still out at 90s, it is not coming back quickly, so tiger
  #     shuts down cleanly and its load comes off the battery, letting the
  #     network gear keep running for longer. upssched first pushes
  #     UPSShutdownInitiated and waits 15s so Alertmanager can send it.
  #   * killpower is left OFF (POWERDOWNFLAG = null): tiger powers off but the
  #     UPS keeps running, so the network gear stays online until the battery
  #     is exhausted. Trade-off: tiger will NOT auto-restart after a short
  #     outage (its PSU never loses power). It comes back only after a full
  #     battery drain (UPS cuts out) then mains return, with BIOS "restore on
  #     AC power loss" enabled.
  # ---------------------------------------------------------------------------
  # nut ships 62-nut-usbups.rules with GROUP="nutmon" on every device line, and
  # NixOS creates no such group, so a udev reload logs 129 errors. The driver
  # runs as root here, so the group owns nothing; it exists to resolve the rules.
  users.groups.nutmon = { };

  # A stop in the old configuration and a start in the new one leaves the
  # driver down for the whole switch, 17 to 27s, and with its interrupt
  # endpoint unread that long this Tripp Lite drops off USB (see pollinterval
  # below). upsdrv has no ExecStop, so a restart in the new configuration
  # loses nothing.
  systemd.services.upsdrv.stopIfChanged = false;

  power.ups = {
    enable = true;
    mode = "standalone";

    # upsmon runs as root so the upssched command script can force the shutdown
    # (upsmon -c fsd) without a privilege dance. Single-admin host, so this is
    # an acceptable simplification.
    upsmon.user = "root";

    ups.tiger = {
      driver = "usbhid-ups";
      port = "auto";
      description = "Tripp Lite (tiger)";
      # Bind to this exact device so the driver never grabs another HID gadget.
      directives = [
        "vendorid = 09ae"
        "productid = 2012"
        # Not pollonly: with its interrupt endpoint unread, this Tripp Lite
        # drops off USB every 15s. A 1s poll is Tripp Lite's own advice for
        # the I/O errors and stale data this model shows:
        # https://alioth-lists.debian.net/pipermail/nut-upsdev/2019-June/007440.html
        # https://github.com/networkupstools/nut/blob/v2.8.4/docs/man/ups.conf.txt#L132-L137
        "pollinterval = 1"
      ];
    };

    # Local monitor account. The password only guards loopback access to upsd,
    # so it is generated on the host at boot (nut-genpass below) rather than
    # stored in sops.
    users.upsmon = {
      passwordFile = "/var/lib/nut/monpass";
      upsmon = "primary";
    };
    users.upstest = {
      passwordFile = "/var/lib/nut/testpass";
      instcmds = [ "test.battery.start.quick" ];
    };

    upsmon.monitor.tiger = {
      system = "tiger@localhost";
      user = "upsmon";
      type = "primary";
    };

    upsmon.settings = {
      # Fire the NOTIFYCMD (upssched) on these events so it can alert and
      # start/cancel the timer. Without EXEC upsmon only logs them.
      NOTIFYFLAG = [
        [
          "ONBATT"
          "SYSLOG+EXEC"
        ]
        [
          "ONLINE"
          "SYSLOG+EXEC"
        ]
        [
          "LOWBATT"
          "SYSLOG+EXEC"
        ]
        [
          "COMMBAD"
          "SYSLOG+EXEC"
        ]
        [
          "COMMOK"
          "SYSLOG+EXEC"
        ]
        [
          "NOCOMM"
          "SYSLOG+EXEC"
        ]
        [
          "REPLBATT"
          "SYSLOG+EXEC"
        ]
      ];
      # Keep the UPS powered after tiger shuts down (network gear stays online).
      POWERDOWNFLAG = null;
    };

    schedulerRules = "${pkgs.writeText "upssched.conf" ''
      CMDSCRIPT ${upsSchedCmd}
      PIPEFN /run/nut/upssched.pipe
      LOCKFN /run/nut/upssched.lock
      # The monthly self-test runs about 10 s on battery, so the alert waits
      # 30 s. The shutdown countdown starts at once.
      AT ONBATT * START-TIMER onbatt-notify 30
      AT ONBATT * START-TIMER shutdown ${toString upsShutdownSeconds}
      # Power restored: clear the alert and cancel the shutdown. Alertmanager
      # sends nothing for a resolve whose firing it never notified.
      AT ONLINE * CANCEL-TIMER onbatt-notify
      AT ONLINE * EXECUTE online-notify
      AT ONLINE * CANCEL-TIMER shutdown
      # Battery nearly empty: last-warning alert.
      AT LOWBATT * EXECUTE lowbatt-notify
      # COMMBAD opens every comm loss and most last about 20s, so the alert
      # waits for NOCOMM at 5 minutes. Its resolve trails COMMOK by 2 minutes
      # so the alerts it inhibits in alertmanager.nix clear first.
      AT NOCOMM * EXECUTE nocomm-notify
      AT COMMOK * START-TIMER commok-notify 120
      AT COMMBAD * CANCEL-TIMER commok-notify
      AT REPLBATT * EXECUTE replbatt-notify
    ''}";
  };

  # Generate the loopback-only upsd passwords once, before either daemon
  # starts. Kept out of the Nix store (world-readable) and out of sops.
  systemd.services.nut-genpass = {
    description = "Generate local NUT passwords";
    wantedBy = [ "multi-user.target" ];
    before = [
      "upsd.service"
      "upsmon.service"
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      set -euo pipefail
      install -d -m0700 /var/lib/nut
      umask 077
      for f in monpass testpass; do
        if [ ! -s "/var/lib/nut/$f" ]; then
          ${pkgs.openssl}/bin/openssl rand -hex 24 > "/var/lib/nut/$f"
        fi
      done
    '';
  };
  systemd.services.upsd = {
    after = [ "nut-genpass.service" ];
    requires = [ "nut-genpass.service" ];
  };
  systemd.services.upsmon = {
    after = [ "nut-genpass.service" ];
    requires = [ "nut-genpass.service" ];
  };

  # The self-test is how the UPS finds a weak battery and raises RB; this model
  # has no ups.test.result. A failing battery can drop the load mid-test,
  # taking tiger and the network gear down with it.
  systemd.services.ups-battery-test = {
    description = "UPS quick battery self-test";
    after = [ "upsd.service" ];
    serviceConfig.Type = "oneshot";
    script = ''
      set -euo pipefail
      status=$(${pkgs.nut}/bin/upsc tiger@localhost ups.status 2>/dev/null || true)
      if [ "$status" != "OL" ]; then
        echo "ups.status is '$status', not OL; skipping the battery test"
        exit 0
      fi
      ${pkgs.nut}/bin/upscmd -w -u upstest -p "$(cat /var/lib/nut/testpass)" \
        tiger@localhost test.battery.start.quick
    '';
  };

  systemd.timers.ups-battery-test = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "Mon *-*-01..07 04:00";
      # A catch-up run would test the battery whenever a deploy activates.
      Persistent = false;
    };
  };

  systemFoundry =
    let
      backup_path = "/mnt/backups/apps";
    in
    {
      caddyReverseProxy = {
        enable = true;
        openFirewall = false;
        infraDomain = "tiger.infra.ondy.org";
        acme = {
          email = "kyle@ondy.org";
          credentialsSecret = "apps_ondy_org_route53";
        };
        # Public aliases, each with its own vhost and cert via Route53 DNS-01,
        # outside the LAN-only infra wildcard. Only apps meant for use away
        # from home belong here; cogsworth reaches immich by its alias.
        sites = {
          "jellyseerr.tiger.infra.ondy.org".publicAliases = [ "jellyseerr.apps.ondy.org" ];
          "navidrome.tiger.infra.ondy.org".publicAliases = [ "navidrome.apps.ondy.org" ];
          "jellyfin.tiger.infra.ondy.org".publicAliases = [ "jellyfin.apps.ondy.org" ];
          "immich.tiger.infra.ondy.org".publicAliases = [
            "immich.apps.ondy.org"
            "photos.ondy.org"
          ];

          # Individual certs in the kyleondy.com and ondy.org zones via Route53 DNS-01.
          "www.kyleondy.com" = {
            enable = true;
            staticRoot = "/var/www/kyleondy.com";
          };
          # Cogsworth SMS compliance/landing site (source in the cogsworth repo,
          # rsynced via `make site-deploy`). Public host on tiger, not the Pi.
          "cogsworth.ondy.org" = {
            enable = true;
            staticRoot = "/var/www/cogsworth.ondy.org";
          };
          "kyleondy.com" = {
            enable = true;
            redirectTo = "www.kyleondy.com";
          };
          "ondy.org" = {
            enable = true;
            redirectTo = "www.kyleondy.com";
          };
          "_" = {
            enable = true;
            isDefault = true;
            extraDomainNames = [ "www.kyleondy.com" ];
          };
        };
      };

      # The bare apexes can't follow the dynamic home WAN IP via DNS alone, so push
      # the live IP straight into their A records on a timer. www and *.apps stay
      # CNAMEs to tiger.infra; only the two apexes are managed here.
      ddnsRoute53 = {
        enable = true;
        credentialsSecretPath = config.sops.secrets.tiger_ddns_route53.path;
        records = [
          {
            zoneId = "Z0365859SHHFAPNR0QXN"; # ondy.org
            name = "ondy.org";
          }
          {
            zoneId = "Z0855021CRZ8TKMBC7EC"; # kyleondy.com
            name = "kyleondy.com";
          }
        ];
      };

      jellyfin = {
        enable = true;
        group = mediaGroup;
        domainName = "jellyfin.tiger.infra.ondy.org";
        transcodeDebugLogging = true;
        installPlaybackReportingPlugin = true;
        installSubtitleExtractPlugin = true;
        historyBackup.destinationPath = "${backup_path}/jellyfin";
        backup = {
          enable = true;
          apiKeyFile = config.sops.secrets.jellyfin_api_key_backup.path;
        };

        # Intel Arc A380 (QSV via VPL). renderD128 + OpenCL tone mapping verified
        # with vainfo/clinfo. AllowAv1Encoding leans on the Arc's AV1 encoder.
        # The card's settings live in the module's encoding.xml.
        hardwareAcceleration = true;

        # Upload measures 21 Mbit/s (librespeed and UniFi's daily speedtest).
        # Two remote streams at 8 leave about 5 for HLS bursts and the rest
        # of the house.
        remoteClientBitrateLimit = 8000000;
      };

      ytdlSub = {
        enable = true;
        media_dir = "/mnt/media/yt";
        temp_dir = "/mnt/media/yt-temp";

        # Counts entries, so how far back it reaches in time varies with how
        # often a channel posts. Must exceed 1 regardless: a video that cannot
        # be downloaded at all, members-only being the case seen here, would
        # otherwise consume the only slot on every run, and nothing alerts
        # because the unit still exits 0.
        max_videos = 20;

        housekeeping = {
          apiKeyFile = config.sops.secrets.jellyfin_api_key_ytdl_sub.path;
          jellyfinUser = "knk";
        };

        # Commented entries are the remainder of the original subscription
        # list, held back so per-run request volume stays under YouTube's bot
        # check. Uncommenting one adds it to the nightly run.
        channels = {
          Cycling = [
            "@BeauMiles"
            "@BermPeakExpress"
            "@bike2reality814"
            "@BIKEPACKINGcom"
            "@BikePak"
            "@chadweberg1" # Chad Weberg
            "@ChumbaUSABikes"
            "@Cycling366"
            "@Danny_MacAskill"
            "@DirtyTeethMTB"
            "@duzer"
            "@DylanJohnsonCycling"
            "@EFProCycling"
            "@FarBeyond-EFPC"
            "@FullBeansCyclingCompany"
            "@hennapalosaari_"
            "@howtheracewaswon"
            "@ISHITANIFURNITURE"
            "@JackScottkeogh"
            "@jasperverkuijl"
            "@jjjjustin"
            "@joe.nation"
            "@joffreymaluski"
            "@joshibbett"
            "@justinasleveika"
            "@katrinahase"
            "@KDubzDidWhat"
            "@KeepSmilingAdventures"
            "@lesperitdelbikepacking"
            "@MediocreAmateur"
            "@MickTurnbullFilms"
            "@msoleilblais74"
            "@omniumcargo"
            "@panoramacycles"
            "@PatrickMcGrady1"
            "@PaulComponentEngineering"
            "@pnwbikepacking"
            "@raphafilms"
            "@RideProductionsNZ"
            "@RousLigon"
            "@SethsBikeHacks"
            "@sofianeshl"
            "@sportscientist" # Stephen Seiler
            "@stephanwieser"
            "@TailfinCycling"
            "@TENTISTHENEWRENT"
            "@themountainraces"
            "@TheVCAdventures" # The Vegan Cyclist
            "@tristanbogaard"
            "@tristantakevideo"
            "@TurnCycling"
            "@ValleyPreferredCyclingCenter"
            "@wattwagon"
            "@wheelstowaves"
            "@worstretirementever" # Phil Gaimon
          ];
          Science = [
            "@AlphaPhoenixChannel"
            "@BetaPhoenixChannel"
            "@miniminuteman773"
          ];
          Maker = [
            "@aaedmusa"
            "@BennettStirton"
            "@dkbuilds"
            "@lostartpress"
            "@matthiaswandel"
            "@Paul.Sellers"
            "@propdepartment"
            "@RexKrueger"
            "@StandardStoryCo"
            "@StuffMadeHere"
            "@StuffMadeHere2"
            "@tested"
            "@theslowmoguys"
            "@TomStantonEngineering"
            "@WoodByWrightHowTo"
          ];
          Entertainment = [
            "@2MuchColinFurze"
            "@Ben_Brainard"
            "@CaptainDisillusion"
            "@CharlieBerens"
            "@colinfurze"
            "@DudeDad"
            "@Gossip.Goblin"
            "@grahamdotzip"
            "@GxAce"
            "@kaptainkristian"
            "@kurzgesagt"
            "@PracticalEngineeringChannel"
            "@RudyAyoub"
            "@SampsonBoatCo"
            "@theslappablejerk"
            "@treykennedy"
            "@whistlindiesel"
          ];
          Tech = [
            "@KRAZAM"
            "@programmersarealsohuman5909" # Kai Lentit
          ];
          Outdoor = [
            "@bronandjacob"
            "@ChrisburkardStudio"
            "@courtneyevewhite"
            "@RabEquipment"
            "@theaudaciousreport"
          ];
        };
      };

      sonarr = {
        enable = true;
        group = mediaGroup;
        domainName = "sonarr.tiger.infra.ondy.org";
        backup = {
          enable = true;
          destinationPath = "${backup_path}/sonarr/";
        };
      };
      radarr = {
        enable = true;
        group = mediaGroup;
        domainName = "radarr.tiger.infra.ondy.org";
        backup = {
          enable = true;
          destinationPath = "${backup_path}/radarr/";
        };
      };
      lidarr = {
        enable = true;
        group = mediaGroup;
        domainName = "lidarr.tiger.infra.ondy.org";
        backup = {
          enable = true;
          destinationPath = "${backup_path}/lidarr/";
        };
      };
      lidarrSettings = {
        enable = true;
        apiKeyFile = config.sops.secrets.lidarr_api_key.path;
        excludedArtists = {
          "Chris Brown" = "c234fa42-e6a6-443e-937e-2f4b073538a3";
          "Ye" = "164f0d73-1234-4e2c-8743-d77bf2191051";
        };
        # Vinyl rips: 24-bit images, WavPack and single-file FLAC with a cue
        # sheet, none of which Lidarr imports. Blocklisting one release at a
        # time never stopped the group.
        rejectTerms = [ "REETKEVER" ];
      };
      recyclarr = {
        enable = true;
        sonarr.apiKeyFile = config.sops.secrets.sonarr_api_key.path;
        radarr.apiKeyFile = config.sops.secrets.radarr_api_key.path;
      };
      bazarr = {
        enable = true;
        group = mediaGroup;
        domainName = "bazarr.tiger.infra.ondy.org";
        backup = {
          enable = true;
          destinationPath = "${backup_path}/bazarr/";
        };
      };
      # prowlarr runs under DynamicUser, so it has no group to set.
      prowlarr = {
        enable = true;
        domainName = "prowlarr.tiger.infra.ondy.org";
      };
      sabnzbd = {
        enable = true;
        group = mediaGroup;
        domainName = "sabnzbd.tiger.infra.ondy.org";
      };

      # Torrent fallback for sonarr/radarr, for what usenet doesn't have.
      # Isolated behind a PIA WireGuard tunnel with no other route out --
      # see pia-wireguard-netns.nix for why. No US PIA region supports port
      # forwarding, so this connects to Canada instead.
      piaWireguardNetns = {
        enable = true;
        region = "ca_toronto";
        credentialsFile = config.sops.secrets.pia_credentials.path;
      };
      qbittorrent = {
        enable = true;
        group = mediaGroup;
        domainName = "qbittorrent.tiger.infra.ondy.org";
      };

      jellyseerr = {
        enable = true;
        domainName = "jellyseerr.tiger.infra.ondy.org";
      };
      navidrome = {
        enable = true;
        domainName = "navidrome.tiger.infra.ondy.org";
        musicFolder = "/mnt/media/music";
      };
      immich = {
        enable = true;
        domainName = "immich.tiger.infra.ondy.org";
        # Dedicated dataset (storage/immich) mounted at /mnt/immich, kept out of
        # the storage/photos snapshot policy. Overrides the module default of
        # /mnt/storage/photos. After a DB restore, run
        # `immich-admin change-media-location` to rewrite absolute paths from
        # /mnt/storage/photos to /mnt/immich.
        mediaLocation = "/mnt/immich";
        # The curated archive, served as a read-only External Library. The
        # matching Import Path still has to be set on a library in the Immich
        # admin UI; this only constrains Immich's access to the path.
        externalLibraryPaths = [ "/mnt/photos/personal/photos/archive" ];
      };

      # Monitoring stack configuration. tiger is the central server running
      # VictoriaMetrics/Loki/Grafana/Alertmanager/vmalert; also scrapes itself.
      monitoringStack = {
        enable = true;
        domain = "tiger.infra.ondy.org";
        monitoringBasicAuth = config.sops.secrets.monitoring_basicauth.path;

        retention = {
          metrics = 400; # days
          logs = 400; # days
        };

        # Server-side components (central monitoring server)
        victoriametrics.enable = true;
        loki.enable = true;
        # Loki refuses loopback for the ring instance address, so "lo" alone
        # isn't usable -- it needs tiger's real NIC or it dies with
        # "no useable address found for interfaces".
        loki.instanceInterfaceNames = [
          "enp10s0"
          "lo"
        ];
        grafana.enable = true;
        alertmanager.enable = true;
        vmalert.enable = true;

        zfsExporter.enable = true;
        nodeExporter.enable = true;
        nutExporter.enable = true;

        jellyfinExporter = {
          enable = true;
          jellyfinUrl = "http://127.0.0.1:8096";
          apiKeyFile = config.sops.secrets.jellyfin_api_key_exporter.path;
          # It puts last_seen and total_play_time in labels, so every scrape
          # makes new series, and it reads Playback Reporting's database every
          # 15s, which answers "database is locked" while the plugin writes.
          # Nothing reads it: what got watched comes from
          # jellyfin_now_playing_state.
          enableActivityCollector = false;
        };

        # Exportarr for *arr + sabnzbd metrics. API keys come from sops.
        exportarr = {
          enable = true;
          sonarr = {
            enable = true;
            apiKeyFile = config.sops.secrets.sonarr_api_key.path;
          };
          radarr = {
            enable = true;
            apiKeyFile = config.sops.secrets.radarr_api_key.path;
          };
          lidarr = {
            enable = true;
            apiKeyFile = config.sops.secrets.lidarr_api_key.path;
            enableAdditionalMetrics = false;
          };
          prowlarr = {
            enable = true;
            apiKeyFile = config.sops.secrets.prowlarr_api_key.path;
          };
          bazarr = {
            enable = true;
            apiKeyFile = config.sops.secrets.bazarr_api_key.path;
            # The per-series episodes call is most of each scrape, and only
            # feeds bazarr_episode_subtitles_*, which nothing reads.
            enableAdditionalMetrics = false;
          };
          sabnzbd = {
            enable = true;
            apiKeyFile = config.sops.secrets.sabnzbd_api_key.path;
          };
        };

        # A release can parse clean on its name and still carry audio in
        # another language; only the container says which. The import hook
        # catches new grabs, the sweep catches the backlog that predates it.
        #
        # Enforcing matters because blocklisting one release does not stop the
        # group: replacing 53 Chinese-audio files pulled 7 more from the same
        # group at a different resolution, plus 34 MULTi releases, none of
        # which the name gave away. Rejecting on the container is the only
        # check that reads what actually arrived.
        audioLanguage = {
          enable = true;
          enforceImports = true;
          promoteEnglishTrack = true;
          compatAudio = true;
        };

        # Radarr and Sonarr retry a blocked import every 60s forever, so an
        # item they refuse to match sits in the queue until someone decides
        # between a manual import and a blocklist. This is the backstop for
        # when nobody does.
        arrQueueJanitor = {
          enable = true;
          sonarr = {
            enable = true;
            apiKeyFile = config.sops.secrets.sonarr_api_key.path;
          };
          radarr = {
            enable = true;
            apiKeyFile = config.sops.secrets.radarr_api_key.path;
          };
          lidarr = {
            enable = true;
            apiKeyFile = config.sops.secrets.lidarr_api_key.path;
          };
        };

        # UniFi metrics, polled from the UDM Pro's controller API. Runs here
        # rather than on the gateway: the UDM Pro is a 4 GB box already running
        # Protect, Mongo, Postgres and suricata, so nothing extra goes on it.
        unpoller = {
          enable = true;
          # The UDM Pro's interface on tiger's own DMZ VLAN, not its LAN
          # address (10.24.89.1). Same box -- both addresses present the same
          # TLS cert, serial 114C24A833FEA31727 -- but this keeps the traffic
          # on tiger's local segment, so the firewall policy that allows it is
          # a single DMZ-to-gateway rule with no cross-VLAN routing.
          controllerUrl = "https://10.25.89.1";
          user = "unpoller";
          passwordFile = config.sops.secrets.unpoller_password.path;
        };

        alamodeAdvisor = {
          enable = true;
          apiKeyFile = config.sops.secrets.mcloud_api_key.path;
          modelsJsonFile = config.sops.secrets.alamode_models_json.path;
          seatsFile = config.sops.secrets.alamode_seats.path;
          kagiApiKeyFile = config.sops.secrets.alamode_advisor_kagi_api_key.path;
        };

        # Scrape local exporters into the now-local VictoriaMetrics instance.
        vmagent = {
          enable = true;
          remoteWriteUrl = "http://127.0.0.1:8428/api/v1/write";
          scrapeConfigs = [
            {
              job_name = "node";
              static_configs = [
                {
                  targets = [ "127.0.0.1:9100" ];
                  labels = {
                    host = "tiger";
                  };
                }
              ];
            }
            {
              job_name = "zfs";
              static_configs = [
                {
                  targets = [ "127.0.0.1:9134" ];
                  labels = {
                    host = "tiger";
                  };
                }
              ];
            }
            {
              # /metrics is only the exporter's own process metrics.
              # /ups_metrics fails while upsd has no data from the UPS, so `up`
              # here reads 0 during a comm loss.
              job_name = "nut";
              metrics_path = "/ups_metrics";
              static_configs = [
                {
                  targets = [ "127.0.0.1:9199" ];
                  labels = {
                    host = "tiger";
                  };
                }
              ];
            }
            {
              job_name = "exportarr-sonarr";
              static_configs = [
                {
                  targets = [ "127.0.0.1:9707" ];
                  labels = {
                    host = "tiger";
                  };
                }
              ];
            }
            {
              job_name = "exportarr-radarr";
              static_configs = [
                {
                  targets = [ "127.0.0.1:9708" ];
                  labels = {
                    host = "tiger";
                  };
                }
              ];
            }
            {
              job_name = "exportarr-lidarr";
              scrape_interval = "60s";
              scrape_timeout = "30s";
              static_configs = [
                {
                  targets = [ "127.0.0.1:9709" ];
                  labels = {
                    host = "tiger";
                  };
                }
              ];
            }
            {
              job_name = "exportarr-prowlarr";
              static_configs = [
                {
                  targets = [ "127.0.0.1:9711" ];
                  labels = {
                    host = "tiger";
                  };
                }
              ];
            }
            {
              job_name = "exportarr-bazarr";
              scrape_interval = "60s";
              scrape_timeout = "30s";
              static_configs = [
                {
                  targets = [ "127.0.0.1:9712" ];
                  labels = {
                    host = "tiger";
                  };
                }
              ];
            }
            {
              job_name = "exportarr-sabnzbd";
              static_configs = [
                {
                  targets = [ "127.0.0.1:9713" ];
                  labels = {
                    host = "tiger";
                  };
                }
              ];
            }
            {
              # Caddy's own loopback metrics site, from caddyReverseProxy.nix.
              # Not a separate exporter, so there is no unit to check when
              # this job goes down: it means Caddy is.
              job_name = "caddy";
              static_configs = [
                {
                  targets = [ "127.0.0.1:${toString config.systemFoundry.caddyReverseProxy.metricsPort}" ];
                  labels = {
                    host = "tiger";
                  };
                }
              ];
            }
            {
              job_name = "jellyfin-exporter";
              static_configs = [
                {
                  targets = [ "127.0.0.1:9594" ];
                  labels = {
                    host = "tiger";
                  };
                }
              ];
            }
            # Both immich endpoints belong to immich-server, one per worker:
            # api carries request and user metrics, microservices the jobs.
            {
              job_name = "immich-api";
              static_configs = [
                {
                  targets = [ "127.0.0.1:8081" ];
                  labels = {
                    host = "tiger";
                  };
                }
              ];
            }
            {
              job_name = "immich-microservices";
              static_configs = [
                {
                  targets = [ "127.0.0.1:8082" ];
                  labels = {
                    host = "tiger";
                  };
                }
              ];
            }
            {
              job_name = "navidrome";
              static_configs = [
                {
                  targets = [ "127.0.0.1:${toString config.services.navidrome.settings.Port}" ];
                  labels = {
                    host = "tiger";
                  };
                }
              ];
            }
            {
              job_name = "unpoller";
              # unpoller polls the controller on scrape, so the scrape interval
              # is the load the UDM Pro actually sees. 60s instead of the 15s
              # global default keeps that off a memory-constrained gateway.
              scrape_interval = "60s";
              scrape_timeout = "30s";
              static_configs = [
                {
                  targets = [ "127.0.0.1:9130" ];
                  # Device names stay in unpoller's own `name` label. `host` is
                  # the machine scraped, which is what label_values(up, host)
                  # selects on across every dashboard.
                  labels = {
                    host = "tiger";
                  };
                }
              ];
              # `status` is the site's health, so every health flip starts new
              # series, and increase() counts a new counter's small first value
              # as growth from 0: one WAN drop read as the lifetime total.
              metric_relabel_configs = [
                {
                  regex = "status";
                  action = "labeldrop";
                }
              ];
            }
            # Power monitoring plugs, flashed by esphome/flash-plug. Each IP is
            # a UniFi fixed IP and must also be in policy "tiger to iot power
            # plugs", since the iot network's isolation blocks tiger otherwise.
            {
              job_name = "esphome";
              static_configs = [
                {
                  targets = [ "192.168.3.29:80" ];
                  labels = {
                    host = "washer";
                  };
                }
                {
                  targets = [ "192.168.3.173:80" ];
                  labels = {
                    host = "dryer";
                  };
                }
                {
                  targets = [ "192.168.3.183:80" ];
                  labels = {
                    host = "sump-pump";
                  };
                }
                {
                  # Feeds the HVAC humidifier and the condensate pump that
                  # drains it. Its firmware and web UI name it dehumidifier.
                  targets = [ "192.168.3.68:80" ];
                  labels = {
                    host = "condensate-pump";
                  };
                }
              ];
            }
            # The monitoring stack scraping itself. Without these, a stalled
            # ingest or a Loki rejecting pushes is invisible: `up` only proves
            # the process answers, not that data is landing.
            {
              job_name = "victoriametrics";
              static_configs = [
                {
                  targets = [ "127.0.0.1:8428" ];
                  labels = {
                    host = "tiger";
                  };
                }
              ];
            }
            {
              job_name = "vmagent";
              static_configs = [
                {
                  targets = [ "127.0.0.1:8429" ];
                  labels = {
                    host = "tiger";
                  };
                }
              ];
            }
            {
              job_name = "vmalert";
              static_configs = [
                {
                  targets = [ "127.0.0.1:8880" ];
                  labels = {
                    host = "tiger";
                  };
                }
              ];
            }
            {
              job_name = "alertmanager";
              static_configs = [
                {
                  targets = [ "127.0.0.1:9093" ];
                  labels = {
                    host = "tiger";
                  };
                }
              ];
            }
            {
              job_name = "loki";
              static_configs = [
                {
                  targets = [ "127.0.0.1:3100" ];
                  labels = {
                    host = "tiger";
                  };
                }
              ];
              # One histogram per daily index table, so it grows by a table a
              # day for the whole retention, and nothing reads it.
              metric_relabel_configs = [
                {
                  source_labels = [ "__name__" ];
                  regex = "loki_tsdb_shipper_table_sync_latency_seconds.*";
                  action = "drop";
                }
              ];
            }
            {
              job_name = "alloy";
              static_configs = [
                {
                  targets = [ "127.0.0.1:12345" ];
                  labels = {
                    host = "tiger";
                  };
                }
              ];
            }
            {
              job_name = "grafana";
              static_configs = [
                {
                  targets = [ "127.0.0.1:3000" ];
                  labels = {
                    host = "tiger";
                  };
                }
              ];
              metric_relabel_configs = [
                {
                  source_labels = [ "__name__" ];
                  regex = "grafana_feature_toggles_info";
                  action = "drop";
                }
              ];
            }
          ];
        };

        # Ship logs to the now-local Loki instance.
        alloy = {
          enable = true;
          lokiUrl = "http://127.0.0.1:3100/loki/api/v1/push";
          extraLabels = {
            host = "tiger";
          };
          # Caddy writes one access log per site. Shipping them is the only
          # per-site view of the reverse proxy: caddy_http_requests_total
          # carries no vhost label unless `per_host` is set, and that mints a
          # permanent series for every Host header a public :443 is sent.
          #
          # A Loki stream is one combination of label values, so only the site
          # becomes a label. status, method, uri and client_ip stay in the line
          # and come back out with `| json` at query time.
          extraConfig = ''
            loki.source.file "caddy_access" {
              targets = [{
                __path__ = "/var/log/caddy/access-*.log",
                job      = "caddy-access",
              }]
              forward_to = [loki.process.caddy_access.receiver]

              file_match {
                enabled = true
              }

              // Caddy rolls these at 100MiB and keeps ten, so a first start
              // with no stored position would replay the whole backlog.
              tail_from_end = true
            }

            loki.process "caddy_access" {
              forward_to = [loki.write.default.receiver]

              stage.json {
                expressions = { vhost = "request.host" }
              }

              // request.host is the raw Host header, so a client that sends
              // the default port explicitly splits the site in two. Ports
              // other than 80 and 443 are a different listener and stay.
              stage.regex {
                source     = "vhost"
                expression = "^(?P<vhost>[^:]+)(?::(?:80|443))?$"
              }

              stage.labels {
                values = { vhost = "vhost" }
              }

              // Caddy stamps `ts` as fractional unix seconds. Without this the
              // backlog already on disk would land in one spike at ingest time.
              stage.timestamp {
                source = "ts"
                format = "Unix"
              }
            }

            // Jellyfin's own log already reaches the journal. ffmpeg's output
            // goes only to one file per transcode or remux, which Jellyfin
            // deletes after LogFileRetentionDays (3).
            loki.source.file "jellyfin_ffmpeg" {
              targets = [{
                __path__ = "${config.services.jellyfin.logDir}/FFmpeg.*.log",
                job      = "jellyfin-ffmpeg",
              }]
              forward_to = [loki.process.jellyfin_ffmpeg.receiver]

              file_match {
                enabled = true
              }
            }

            loki.process "jellyfin_ffmpeg" {
              forward_to = [loki.write.default.receiver]

              // Each file opens with the media source as one ~50 KB JSON line.
              // ffmpeg's input dump below it lists the same streams.
              stage.drop {
                expression = "^[{]"
              }
            }
          '';
        };
      };
    };

  hardware = {
    graphics = {
      enable = true;
      extraPackages = with pkgs; [
        # https://nixos.wiki/wiki/Accelerated_Video_Playback
        vpl-gpu-rt
        intel-media-driver
        libvdpau-va-gl
        # OpenCL filters (tonemapping, subtitle burn-in). nixpkgs' ocl-icd
        # reads ICDs from /run/opengl-driver/etc/OpenCL/vendors only.
        intel-compute-runtime
      ];
    };
    intel-gpu-tools.enable = true;
  };

  # Radarr and Sonarr run this from a Custom Script connection on import, so
  # it has to resolve on their PATH rather than only in a nix expression.
  environment.systemPackages = [ pkgs.audio-language-check ];

  sops.secrets = {
    apps_ondy_org_route53 = {
      # read by systemd as root (EnvironmentFile) for the acme-order-renew units
      mode = "0400";
    };
    # AWS creds (svc.ddns) for the Route53 DDNS updater. EnvironmentFile format:
    # AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY. Read by systemd as root.
    tiger_ddns_route53.mode = "0400";
    # Basic auth credentials for the monitoring write endpoints (read by Caddy).
    # Format: "username $2a$..." (bcrypt hash), one entry per line.
    monitoring_basicauth = {
      mode = "0440";
      group = "caddy";
      # The Caddyfile imports it, so Caddy reads it only when it adapts.
      reloadUnits = [ "caddy.service" ];
    };
    # *arr API keys. systemd reads each as root: the .NET apps through their
    # rendered EnvironmentFile, bazarr and every consumer through
    # LoadCredential.
    sonarr_api_key.mode = "0400";
    radarr_api_key.mode = "0400";
    lidarr_api_key.mode = "0400";
    prowlarr_api_key.mode = "0400";
    bazarr_api_key = {
      mode = "0400";
      # Each unit holds a LoadCredential copy taken at its start.
      restartUnits = [
        "bazarr.service"
        "exportarr-bazarr.service"
      ];
    };
    sabnzbd_api_key = {
      mode = "0400";
      # The module's preStart substitutes it into sabnzbd.ini as sabnzbd.
      owner = config.services.sabnzbd.user;
      restartUnits = [
        "sabnzbd.service"
        "exportarr-sabnzbd.service"
      ];
    };
    udm_backup_ssh_key.mode = "0400";
    # alamode's catalog and seats, and alamode-advisor's Kagi key, read
    # through LoadCredential, as is mcloud_api_key below. The catalog and
    # seat are secrets because the model ids in them are private.
    alamode_models_json.mode = "0400";
    alamode_seats.mode = "0400";
    alamode_advisor_kagi_api_key.mode = "0400";
    # Read by syncthing-init, which bcrypts it into Syncthing's config.
    syncthing_gui_password = {
      owner = config.services.syncthing.user;
      restartUnits = [ "syncthing-init.service" ];
    };
    # Hashed into config.yaml by bazarr's preStart.
    bazarr_ui_password = {
      owner = "bazarr";
      restartUnits = [ "bazarr.service" ];
    };
    # PIA account credentials (EnvironmentFile: PIA_USER / PIA_PASS), read by
    # pia-wg-connect.service as root to authenticate the WireGuard + port
    # forwarding API calls.
    pia_credentials.mode = "0400";
    # One Jellyfin key per consumer, each named after it in Jellyfin's API
    # key list, so one can be revoked without the others. jellyfin-backup
    # runs as root and reads its file directly; the other two take theirs
    # through LoadCredential.
    jellyfin_api_key_backup.mode = "0400";
    jellyfin_api_key_exporter = {
      mode = "0400";
      restartUnits = [ "jellyfin-exporter.service" ];
    };
    jellyfin_api_key_ytdl_sub.mode = "0400";
    # UniFi read-only account password for unpoller. The "unifi-poller" user
    # and group come from the upstream nixpkgs module, which runs the unit
    # under a static User= (not DynamicUser), so sharing the group name here
    # is safe -- unlike the jellyfin case above.
    unpoller_password = {
      mode = "0440";
      group = "unifi-poller";
      sopsFile = ../../secrets/shared-cogsworth-tiger.yaml;
      # unpoller resolves its file:// password once, at start.
      restartUnits = [ "unifi-poller.service" ];
    };
    # Samba passwords (SMB has its own credential store, separate from the
    # system login password). Read by samba-smbpasswd-seed as root.
    smb_kyle_password = {
      mode = "0400";
      sopsFile = ../../secrets/shared-tiger-trex.yaml;
      restartUnits = [ "samba-smbpasswd-seed.service" ];
    };
    # Full MXRoute account password: it can also delete mail and send as
    # kyle@ondy.org. Read by mail-backup, which runs as kyle.
    email_kyle_ondy_org = {
      owner = "kyle";
      mode = "0400";
      sopsFile = ../../secrets/shared-tiger-trex.yaml;
    };
    email_kyle_ondy_me = {
      owner = "kyle";
      mode = "0400";
      sopsFile = ../../secrets/shared-tiger-trex.yaml;
    };
    email_kyleondy_gmail_com = {
      owner = "kyle";
      mode = "0400";
      sopsFile = ../../secrets/shared-tiger-trex.yaml;
    };
    # The mcloud token trex's alamode also uses.
    mcloud_api_key = {
      mode = "0400";
      sopsFile = ../../secrets/shared-tiger-trex.yaml;
    };
  };

  system.stateVersion = "21.11"; # Did you read the comment?
}
