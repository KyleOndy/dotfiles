# Isolates a torrent client's traffic behind a Private Internet Access
# WireGuard tunnel, so it can never fall back to the host's normal route.
#
# The isolation is a dedicated network namespace holding only a WireGuard
# interface to PIA plus a veth link back to the host (for Caddy/Sonarr/Radarr
# to reach the client's WebUI/RPC port). The namespace gets no default route
# other than the wg interface, so a dropped tunnel means no connectivity
# rather than a silent fall-through to the host's WAN -- the kill switch is
# an absence of routes, not an iptables rule to keep in sync.
#
# PIA's WireGuard connection isn't a static downloadable config: establishing
# one means authenticating for a token, generating an ephemeral keypair, and
# registering it against a chosen server's API. Port forwarding is a separate
# per-connection grant that expires if not refreshed. Both flows, including
# the exact endpoints and field names below, come from PIA's own reference
# implementation:
# https://github.com/pia-foss/manual-connections/tree/a1412dbe2ca41edbb79c766bc475335cb6cb13ad
{
  lib,
  pkgs,
  config,
  ...
}:
with lib;
let
  cfg = config.systemFoundry.piaWireguardNetns;

  # Pinned to the commit above so the cert can't silently change out from
  # under a deploy. It authenticates PIA's per-server API endpoints (addKey,
  # getSignature, bindPort), which are reached by IP via --connect-to rather
  # than DNS.
  piaCaCert = pkgs.fetchurl {
    url = "https://raw.githubusercontent.com/pia-foss/manual-connections/a1412dbe2ca41edbb79c766bc475335cb6cb13ad/ca.rsa.4096.crt";
    sha256 = "sha256-Mumx0UM+qXYU8qFMbjWOP1fAVwzJ9rLugSaZumlsZqs=";
  };

  runtimeDir = "pia-wg";
  runtimePath = "/run/${runtimeDir}";

  textfileDir = config.systemFoundry.monitoringStack.nodeExporter.textfileDirectory;

  netnsSetup = pkgs.writeShellApplication {
    name = "netns-pia-setup";
    runtimeInputs = [
      pkgs.iproute2
      pkgs.procps
    ];
    text = ''
      ip netns list | grep -qx "${cfg.namespace}" || ip netns add "${cfg.namespace}"

      ip link add vethpia0 type veth peer name vethpia1
      ip link set vethpia1 netns "${cfg.namespace}"

      ip addr add ${cfg.vethHostAddress}/${toString cfg.vethPrefixLength} dev vethpia0
      ip link set vethpia0 up

      ip netns exec "${cfg.namespace}" ip addr add ${cfg.vethNamespaceAddress}/${toString cfg.vethPrefixLength} dev vethpia1
      ip netns exec "${cfg.namespace}" ip link set vethpia1 up
      ip netns exec "${cfg.namespace}" ip link set lo up

      # qbittorrent.service bind-mounts this file in at spawn time (see
      # qbittorrent.nix) and only depends on this unit, not pia-wg-connect,
      # to avoid a startup cycle -- so the source has to exist the moment
      # this unit is done, before pia-wg-connect has necessarily run.
      # pia-wg-connect overwrites it in place once connected; a bind mount
      # follows the same inode, so that update is visible immediately.
      mkdir -p "/etc/netns/${cfg.namespace}"
      touch "/etc/netns/${cfg.namespace}/resolv.conf"

      # PIA has no IPv6 support (https://github.com/pia-foss/manual-connections,
      # connect_to_wireguard_with_token.sh). Nothing routes it, but disable it
      # outright so a v6-capable client can't find a way around the kill switch.
      ip netns exec "${cfg.namespace}" sysctl -qw net.ipv6.conf.all.disable_ipv6=1
    '';
  };

  netnsTeardown = pkgs.writeShellApplication {
    name = "netns-pia-teardown";
    runtimeInputs = [ pkgs.iproute2 ];
    text = ''
      ip netns del "${cfg.namespace}" 2>/dev/null || true
    '';
  };

  wgConnect = pkgs.writeShellApplication {
    name = "pia-wg-connect";
    runtimeInputs = [
      pkgs.curl
      pkgs.jq
      pkgs.wireguard-tools
      pkgs.iproute2
      pkgs.coreutils
    ];
    text = ''
      : "''${PIA_USER:?PIA_USER not set}"
      : "''${PIA_PASS:?PIA_PASS not set}"

      mkdir -p "${runtimePath}" /etc/netns/${cfg.namespace}
      chmod 700 "${runtimePath}"

      region_data=$(curl -fsS https://serverlist.piaservers.net/vpninfo/servers/v6)
      region_data=''${region_data%%$'\n'*}
      region=$(echo "$region_data" | jq -r --arg id "${cfg.region}" '.regions[] | select(.id == $id)')
      if [ -z "$region" ]; then
        echo "pia-wg-connect: region '${cfg.region}' not found in PIA's server list" >&2
        exit 1
      fi
      if [ "$(echo "$region" | jq -r '.port_forward')" != "true" ]; then
        echo "pia-wg-connect: region '${cfg.region}' does not support port forwarding" >&2
        exit 1
      fi

      # --fail-with-body rather than -f: PIA explains a rejection in the
      # response body, and -f discards it, leaving an unattended unit unable
      # to tell a wrong password from a server that stopped answering.
      # The password here and the token below go in on stdin, because any
      # process on the host can read curl's argv.
      token_json=$(printf %s "$PIA_PASS" | curl -sS --fail-with-body --location --request POST \
        'https://www.privateinternetaccess.com/api/client/v2/token' \
        --form "username=$PIA_USER" \
        --form 'password=<-') || {
        echo "pia-wg-connect: token request rejected: $token_json" >&2
        exit 1
      }

      token=$(echo "$token_json" | jq -r '.token')
      if [ -z "$token" ] || [ "$token" = "null" ]; then
        echo "pia-wg-connect: token response carried no token field" >&2
        exit 1
      fi

      priv_key=$(wg genkey)
      pub_key=$(echo "$priv_key" | wg pubkey)

      # The healthcheck heals a stale tunnel by restarting this unit, so a run
      # has to tolerate wg0 already existing. It can be stranded in either
      # namespace: a run that dies between the add and the move leaves it
      # behind in this one. Nothing else on the host owns the name.
      remove_wg0() {
        ip netns exec "${cfg.namespace}" ip link del wg0 2>/dev/null || true
        ip link del wg0 2>/dev/null || true
      }

      # A region lists several servers, and one can accept addKey while
      # refusing getSignature, so each is tried in turn.
      mapfile -t servers < <(echo "$region" | jq -r '.servers.wg[] | "\(.ip) \(.cn)"')
      pf=""
      for server in "''${servers[@]}"; do
        read -r wg_ip wg_hostname <<< "$server"
        remove_wg0

        wg_json=$(printf %s "$token" | curl -sS --fail-with-body -m 10 -G \
          --connect-to "$wg_hostname::$wg_ip:" \
          --cacert "${piaCaCert}" \
          --data-urlencode 'pt@-' \
          --data-urlencode "pubkey=$pub_key" \
          "https://$wg_hostname:1337/addKey") || {
          echo "pia-wg-connect: addKey rejected by $wg_hostname ($wg_ip): $wg_json" >&2
          continue
        }

        if [ "$(echo "$wg_json" | jq -r '.status')" != "OK" ]; then
          echo "pia-wg-connect: addKey did not return OK from $wg_hostname ($wg_ip): $wg_json" >&2
          continue
        fi

        peer_ip=$(echo "$wg_json" | jq -r '.peer_ip')
        server_key=$(echo "$wg_json" | jq -r '.server_key')
        server_port=$(echo "$wg_json" | jq -r '.server_port')
        dns_server=$(echo "$wg_json" | jq -r '.dns_servers[0]')

        # Bring wg0 up inside the pia namespace directly, rather than writing a
        # wg-quick conf and running wg-quick -- wg-quick manages the DEFAULT
        # namespace's DNS/routes, and everything here needs to land in
        # "${cfg.namespace}" instead.
        ip link add wg0 type wireguard
        ip link set wg0 netns "${cfg.namespace}"

        ip netns exec "${cfg.namespace}" wg set wg0 \
          private-key <(echo "$priv_key") \
          peer "$server_key" \
          allowed-ips 0.0.0.0/0 \
          endpoint "$wg_ip:$server_port" \
          persistent-keepalive 25

        ip netns exec "${cfg.namespace}" ip addr add "$peer_ip" dev wg0
        ip netns exec "${cfg.namespace}" ip link set wg0 up
        ip netns exec "${cfg.namespace}" ip route replace default dev wg0

        # Port forwarding: one getSignature call yields a payload+signature good
        # for the port's ~2 month life; only bindPort needs repeating (every
        # <15min, see the refresh timer), and only a fresh getSignature call
        # produces a new port to hand to qBittorrent.
        # Unlike token and addKey, the port-forwarding endpoints authorize only
        # callers arriving through the tunnel, answering "Unauthorized client"
        # from the host namespace. wg handshakes lazily on first traffic, so
        # early attempts time out while the tunnel is still coming up.
        for _ in $(seq 6); do
          pf=$(printf %s "$token" | ip netns exec "${cfg.namespace}" curl -sS --fail-with-body -m 5 -G \
            --connect-to "$wg_hostname::$wg_ip:" \
            --cacert "${piaCaCert}" \
            --data-urlencode 'token@-' \
            "https://$wg_hostname:19999/getSignature") && break
          sleep 5
        done

        if [ "$(echo "$pf" | jq -r '.status')" = "OK" ]; then
          break
        fi
        echo "pia-wg-connect: getSignature never returned OK via $wg_hostname ($wg_ip): $pf" >&2
        pf=""
      done

      # A wg0 left up keeps handshaking, so the healthcheck would never see
      # the tunnel as stale and retry.
      if [ -z "$pf" ]; then
        remove_wg0
        echo "pia-wg-connect: no server in region '${cfg.region}' granted a forwarded port" >&2
        exit 1
      fi

      # `ip netns exec` bind-mounts /etc/netns/<name>/resolv.conf over
      # /etc/resolv.conf for anything it launches (ip-netns(8)). qBittorrent
      # itself joins the namespace via systemd's NetworkNamespacePath instead,
      # which does not get that treatment, so its unit bind-mounts this same
      # file in directly (see qbittorrent.nix).
      echo "nameserver $dns_server" > "/etc/netns/${cfg.namespace}/resolv.conf"

      echo "$pf" | jq -c --arg hostname "$wg_hostname" --arg gateway "$wg_ip" \
        '{payload: .payload, signature: .signature, hostname: $hostname, gateway: $gateway}' \
        > "${runtimePath}/port_forward.json"

      port=$(echo "$pf" | jq -r '.payload' | base64 -d | jq -r '.port')
      echo "$port" > "${runtimePath}/forwarded_port"
      echo "pia-wg-connect: connected via $wg_hostname ($wg_ip), forwarded port $port"
    '';
  };

  portForwardRefresh = pkgs.writeShellApplication {
    name = "pia-port-forward-refresh";
    runtimeInputs = [
      pkgs.curl
      pkgs.jq
      pkgs.coreutils
      pkgs.iproute2
      pkgs.systemd
    ];
    text = ''
      readonly OUTFILE=${escapeShellArg "${textfileDir}/pia_port_forward.prom"}

      state="${runtimePath}/port_forward.json"
      if [ ! -f "$state" ]; then
        echo "pia-port-forward-refresh: no $state yet, skipping until pia-wg-connect has run" >&2
        exit 0
      fi

      payload=$(jq -r '.payload' "$state")
      signature=$(jq -r '.signature' "$state")
      hostname=$(jq -r '.hostname' "$state")
      gateway=$(jq -r '.gateway' "$state")

      decoded=$(echo "$payload" | base64 -d)
      port=$(echo "$decoded" | jq -r '.port')
      expires=$(date -d "$(echo "$decoded" | jq -r '.expires_at')" +%s)

      # bindPort never extends expires_at (about two months after
      # getSignature), and only pia-wg-connect calls getSignature, so a
      # tunnel that stays up that long loses its port. Reconnect while three
      # days remain; the next run binds the new payload.
      if [ $(( expires - $(date +%s) )) -lt $(( 3 * 86400 )) ]; then
        echo "pia-port-forward-refresh: payload expires $(date -d "@$expires"), reconnecting for a new one"
        systemctl restart pia-wg-connect.service
        exit 0
      fi

      # In the namespace for the same reason getSignature is: bindPort only
      # authorizes callers arriving through the tunnel. The retries absorb a
      # single slow answer, which otherwise fails the unit until the next
      # timer run. The payload carries the PIA token, so it goes in on stdin
      # rather than argv.
      resp=$(printf %s "$payload" | ip netns exec "${cfg.namespace}" curl -Gs -m 5 --retry 2 \
        --connect-to "$hostname::$gateway:" \
        --cacert "${piaCaCert}" \
        --data-urlencode 'payload@-' \
        --data-urlencode "signature=$signature" \
        "https://$hostname:19999/bindPort")

      if [ "$(echo "$resp" | jq -r '.status')" != "OK" ]; then
        echo "pia-port-forward-refresh: bindPort did not return OK: $resp" >&2
        exit 1
      fi

      tmp=$(mktemp "$OUTFILE.XXXXXX")
      {
        printf '# HELP pia_port_forward_port Port PIA forwards through the tunnel\n'
        printf '# TYPE pia_port_forward_port gauge\n'
        printf 'pia_port_forward_port %s\n' "$port"
        printf '# HELP pia_port_forward_expiry_timestamp_seconds Unix time the getSignature payload expires and bindPort stops accepting it\n'
        printf '# TYPE pia_port_forward_expiry_timestamp_seconds gauge\n'
        printf 'pia_port_forward_expiry_timestamp_seconds %s\n' "$expires"
        printf '# HELP pia_port_forward_last_success_timestamp_seconds Unix time bindPort last returned OK\n'
        printf '# TYPE pia_port_forward_last_success_timestamp_seconds gauge\n'
        printf 'pia_port_forward_last_success_timestamp_seconds %s\n' "$(date +%s)"
      } > "$tmp"
      chmod 0644 "$tmp"
      mv -fT "$tmp" "$OUTFILE"
    '';
  };

  healthcheck = pkgs.writeShellApplication {
    name = "pia-wg-healthcheck";
    runtimeInputs = [
      pkgs.wireguard-tools
      pkgs.iproute2
      pkgs.systemd
      pkgs.gawk
      pkgs.coreutils
    ];
    text = ''
      readonly OUTFILE=${escapeShellArg "${textfileDir}/pia_wg_healthcheck.prom"}

      # Seconds since wg0's last handshake, or since the epoch when it has
      # never had one.
      handshake_age() {
        local handshake
        # wg0 may not exist yet (pia-wg-connect hasn't run or is mid-retry);
        # pipefail would otherwise turn that into a hard failure of this
        # script instead of the "no handshake yet, restart" case below.
        handshake=$(ip netns exec "${cfg.namespace}" wg show wg0 latest-handshakes 2>/dev/null | awk '{print $2}') || true
        echo $(( $(date +%s) - ''${handshake:-0} ))
      }

      # NRestarts counts only Restart= restarts, never a `systemctl restart`,
      # so this count is carried across runs here instead.
      restarts=$(awk -v pat="pia_wg_healthcheck_restarts_total " 'index($0, pat) == 1 { print $2 }' "$OUTFILE" 2>/dev/null || true)
      restarts=''${restarts:-0}

      age=$(handshake_age)
      if [ "$age" -gt 300 ]; then
        echo "pia-wg-healthcheck: no recent wg0 handshake, restarting pia-wg-connect.service"
        restarts=$(( restarts + 1 ))
        # A failed restart means pia-wg-connect.service is itself broken
        # (bad credentials, PIA outage), which it already reports as its
        # own failed unit -- this check shouldn't also fail just because
        # the thing it's trying to heal didn't heal, or deploy-rs's
        # any-failed-unit rollback check gets tripped twice over.
        systemctl restart pia-wg-connect.service || true
        age=$(handshake_age)
      fi

      tmp=$(mktemp "$OUTFILE.XXXXXX")
      {
        printf '# HELP pia_wg_latest_handshake_age_seconds Seconds since wg0 last handshook, measured after any restart this run triggered\n'
        printf '# TYPE pia_wg_latest_handshake_age_seconds gauge\n'
        printf 'pia_wg_latest_handshake_age_seconds %s\n' "$age"
        printf '# HELP pia_wg_healthcheck_restarts_total Restarts of pia-wg-connect.service the health check has triggered\n'
        printf '# TYPE pia_wg_healthcheck_restarts_total counter\n'
        printf 'pia_wg_healthcheck_restarts_total %s\n' "$restarts"
        printf '# HELP pia_wg_healthcheck_last_success_timestamp_seconds Unix time the health check last completed\n'
        printf '# TYPE pia_wg_healthcheck_last_success_timestamp_seconds gauge\n'
        printf 'pia_wg_healthcheck_last_success_timestamp_seconds %s\n' "$(date +%s)"
      } > "$tmp"
      chmod 0644 "$tmp"
      mv -fT "$tmp" "$OUTFILE"
    '';
  };
in
{
  options.systemFoundry.piaWireguardNetns = {
    enable = mkEnableOption "Network namespace with a PIA WireGuard tunnel and kill switch";

    namespace = mkOption {
      type = types.str;
      default = "pia";
      description = "Name of the network namespace to create.";
    };

    region = mkOption {
      type = types.str;
      default = "ca_toronto";
      description = ''
        PIA region id (from https://serverlist.piaservers.net/vpninfo/servers/v6)
        to connect to. Must be a region with port_forward = true -- PIA disables
        port forwarding on all US regions server-side.
      '';
    };

    credentialsFile = mkOption {
      type = types.path;
      description = "EnvironmentFile with PIA_USER and PIA_PASS (e.g. a sops secret path).";
    };

    vethHostAddress = mkOption {
      type = types.str;
      default = "10.250.250.1";
      description = "Host-side address of the veth link into the namespace.";
    };

    vethNamespaceAddress = mkOption {
      type = types.str;
      default = "10.250.250.2";
      description = "Namespace-side address of the veth link, e.g. for Caddy to proxy to.";
    };

    vethPrefixLength = mkOption {
      type = types.int;
      default = 30;
      description = "Prefix length for the veth link.";
    };

    forwardedPortFile = mkOption {
      type = types.path;
      default = "${runtimePath}/forwarded_port";
      description = ''
        Path holding the currently PIA-forwarded port as plain text, rewritten
        each time pia-wg-connect.service (re)connects. Consumers (e.g.
        qbittorrent.nix) read this to point their own listen port at it --
        this module has no opinion on what app is using the tunnel.
      '';
    };
  };

  config = mkIf cfg.enable {
    systemd.services.netns-pia = {
      description = "PIA network namespace and veth link";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      # Its restart drags pia-wg-connect along through BindsTo; see there.
      restartIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = getExe netnsSetup;
        ExecStop = getExe netnsTeardown;
      };
    };

    systemd.services.pia-wg-connect = {
      description = "PIA WireGuard tunnel inside the pia namespace";
      # wantedBy, not just after/bindsTo: qbittorrent.service deliberately
      # does not pull this in (see qbittorrent.nix), so nothing else at boot
      # would start it otherwise.
      wantedBy = [ "multi-user.target" ];
      after = [ "netns-pia.service" ];
      bindsTo = [ "netns-pia.service" ];
      # A restart costs the forwarded port, and a PIA outage during a switch
      # makes deploy-rs roll back the whole host. A changed script waits for
      # the next reconnect or a manual `systemctl restart`.
      restartIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        RuntimeDirectory = runtimeDir;
        EnvironmentFile = cfg.credentialsFile;
        ExecStart = getExe wgConnect;
      };
    };

    systemd.services.pia-port-forward-refresh = {
      description = "Refresh the PIA forwarded port before it expires";
      after = [ "pia-wg-connect.service" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = getExe portForwardRefresh;
        # A failure is usually a dead tunnel that pia-wg-healthcheck rebuilds
        # within 5 minutes, and the retry binds the port that reconnect got.
        # A unit waiting to restart reads as activating, never failed, so a
        # refresh that keeps failing shows up as PiaPortForwardStale.
        Restart = "on-failure";
        RestartSec = "5min";
      };
    };

    systemd.timers.pia-port-forward-refresh = {
      description = "Timer for PIA port-forward keepalive";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = "10min";
        AccuracySec = "30s";
      };
    };

    systemd.services.pia-wg-healthcheck = {
      description = "Restart the PIA tunnel if it has gone stale";
      after = [ "pia-wg-connect.service" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = getExe healthcheck;
      };
    };

    systemd.timers.pia-wg-healthcheck = {
      description = "Timer for PIA tunnel health check";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "15min";
        # The handshake gauge is only as fresh as the last run, and
        # PiaHandshakeStale and PiaTunnelFlapping in vmalert.nix are sized
        # for this interval.
        OnUnitActiveSec = "5min";
      };
    };
  };
}
