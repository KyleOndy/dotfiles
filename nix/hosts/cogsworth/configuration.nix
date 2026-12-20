{
  config,
  inputs,
  pkgs,
  lib,
  modulesPath,
  ...
}:
let
  # The overlays option compiles dtsText against kernel.dev, which
  # nixos-raspberrypi's cache doesn't hold, so using it compiles the whole
  # kernel. These overlays include no kernel headers.
  compileOverlay =
    {
      name,
      filter,
      dtsText,
    }:
    {
      inherit name filter;
      dtboFile = pkgs.deviceTree.compileDTS {
        name = "${name}-dtbo";
        dtsFile = pkgs.writeText "dts" dtsText;
      };
    };

  # Build a proper derivation for the wake word models so the store path is
  # content-addressed and stable across repo commits. Using ./models directly
  # in a flake resolves to the entire flake source (-source suffix), whose hash
  # rotates on every commit and gets GC'd from the device.
  #
  # Three training runs at different sensitivities. All three ship, so
  # picking one is a COGSWORTH_VOICE_WAKEWORD_NAME edit below rather than a
  # change here. wyoming-openwakeword names a model by its file stem.
  wakewordModels = pkgs.runCommand "cogsworth-wakeword-models" { } ''
    mkdir -p $out
    cp ${./models/100/hey_cogs.tflite}   $out/hey_cogs_100.tflite
    cp ${./models/500/hey_cogs.tflite}   $out/hey_cogs_500.tflite
    cp ${./models/10000/hey_cogs.tflite} $out/hey_cogs_10000.tflite
  '';

  # What the kiosk's Admin > Logs page shows. With the Wi-Fi down the journal
  # cannot reach Loki and the reboot that fixes it erases the journal, so a
  # photo of that screen is the only record left. Every probe is bounded,
  # since an iw call waits on the Wi-Fi firmware.
  cogsworthDiagnostics = pkgs.writeShellApplication {
    name = "cogsworth-diagnostics";
    runtimeInputs = with pkgs; [
      coreutils
      gnugrep
      iproute2
      iw
      systemd
    ];
    text = ''
      run() {
        printf '\n== %s\n' "$*"
        timeout 3 "$@" 2>&1 || printf '(exit %s)\n' "$?"
      }

      printf '%s UTC, %s local\n' "$(date -u +%FT%TZ)" "$(date +%T%Z)"
      run uptime
      run grep -E '^(MemTotal|MemAvailable|SwapTotal|SwapFree):' /proc/meminfo
      run systemctl --failed --no-legend --plain
      run grep -r . /var/lib/cogsworth-watchdog
      run ip -brief address show dev wlan0
      run ip route show default
      run ip neigh show dev wlan0
      run ip -statistics -statistics link show dev wlan0
      run iw dev wlan0 link
      run iw dev wlan0 station dump
      run journalctl --boot --utc --output=short-iso --no-pager --lines=300 \
        _TRANSPORT=kernel + \
        _SYSTEMD_UNIT=wpa_supplicant.service + UNIT=wpa_supplicant.service + \
        _SYSTEMD_UNIT=dhcpcd.service + \
        _SYSTEMD_UNIT=cogsworth-watchdog.service
      run journalctl --boot --utc --output=short-iso --no-pager --lines=100 --priority=warning
    '';
  };
in
{
  imports = [
    ./airplay.nix
    ./birdnet-go.nix
  ];

  # Sops configuration - use pre-baked SSH host key for decryption
  sops.age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];

  # WiFi credentials from sops
  sops.secrets.home_wifi_ssid = { };
  sops.secrets.home_wifi_password = { };
  # vmagent and alloy each hold a LoadCredential copy taken at start.
  sops.secrets.monitoring_password = {
    sopsFile = ../../secrets/shared-cogsworth-pika-trex.yaml;
    restartUnits = [
      "alloy.service"
      "vmagent.service"
    ];
  };

  # Deepgram API key for speech-to-text
  sops.secrets.cogsworth_deepgram_api_key = {
    owner = "cogsworth";
  };

  # OpenRouter API key for LLM NLU (shopping item cleanup, intent classification)
  sops.secrets.cogsworth_openrouter_api_key = {
    owner = "cogsworth";
  };

  # Immich API key for photo screensaver
  sops.secrets.immich_api_key = {
    owner = "cogsworth";
  };

  # UniFi Protect local account, shared with unpoller on tiger. Cogsworth
  # uses it to ring the Smart Chimes alongside the local alarm speaker, so
  # a departure alarm reaches rooms the Pi's own speaker does not.
  sops.secrets.unpoller_password = {
    owner = "cogsworth";
    sopsFile = ../../secrets/shared-cogsworth-tiger.yaml;
  };

  # UniFi API key for the internet block, which cuts the Rokus off the network.
  sops.secrets.cogsworth_unifi_api_key = {
    owner = "cogsworth";
  };

  # Location for weather widget (Open-Meteo API, no API key required)
  sops.secrets.weather_lat = {
    owner = "cogsworth";
  };
  sops.secrets.weather_lon = {
    owner = "cogsworth";
  };

  sops.templates."cogsworth-deepgram-env" = {
    owner = "cogsworth";
    content = ''
      COGSWORTH_DEEPGRAM_API_KEY=${config.sops.placeholder.cogsworth_deepgram_api_key}
    '';
  };

  sops.templates."cogsworth-immich-env" = {
    owner = "cogsworth";
    content = ''
      COGSWORTH_IMMICH_API_URL=https://immich.apps.ondy.org
      COGSWORTH_IMMICH_API_KEY=${config.sops.placeholder.immich_api_key}
    '';
  };

  sops.templates."cogsworth-weather-env" = {
    owner = "cogsworth";
    content = ''
      COGSWORTH_WEATHER_LAT=${config.sops.placeholder.weather_lat}
      COGSWORTH_WEATHER_LON=${config.sops.placeholder.weather_lon}
    '';
  };

  sops.templates."cogsworth-openrouter-env" = {
    owner = "cogsworth";
    content = ''
      cogsworth_openrouter_api_key=${config.sops.placeholder.cogsworth_openrouter_api_key}
    '';
  };

  # Twilio SMS reminders (two-way): inbound poller + confirmation replies.
  # Consumed by cogsworth.sms.config; the poller registers only when
  # account-sid + auth-token + number are all present in the environment.
  # Auth is a revocable API key (SID + secret); the account SID only scopes
  # the REST URL. The account auth token is not used by the poller.
  sops.secrets.cogsworth_sms_twilio_account_sid = {
    owner = "cogsworth";
  };
  sops.secrets.cogsworth_sms_twilio_api_key_sid = {
    owner = "cogsworth";
  };
  sops.secrets.cogsworth_sms_twilio_api_key_secret = {
    owner = "cogsworth";
  };
  sops.secrets.cogsworth_sms_twilio_number = {
    owner = "cogsworth";
  };
  sops.secrets.cogsworth_sms_allowed_numbers = {
    owner = "cogsworth";
  };

  sops.templates."cogsworth-sms-env" = {
    owner = "cogsworth";
    content = ''
      COGSWORTH_SMS_TWILIO_ACCOUNT_SID=${config.sops.placeholder.cogsworth_sms_twilio_account_sid}
      COGSWORTH_SMS_TWILIO_API_KEY_SID=${config.sops.placeholder.cogsworth_sms_twilio_api_key_sid}
      COGSWORTH_SMS_TWILIO_API_KEY_SECRET=${config.sops.placeholder.cogsworth_sms_twilio_api_key_secret}
      COGSWORTH_SMS_TWILIO_NUMBER=${config.sops.placeholder.cogsworth_sms_twilio_number}
      COGSWORTH_SMS_ALLOWED_NUMBERS=${config.sops.placeholder.cogsworth_sms_allowed_numbers}
    '';
  };

  # Email channel (cogs@ondy.org on MXRoute). Consumed by
  # cogsworth.mail.config; the poller registers only when host, user and
  # password are all set. An empty allowlist accepts nobody.
  sops.secrets.cogsworth_mail_password = {
    owner = "cogsworth";
  };
  sops.secrets.cogsworth_mail_allowed_senders = {
    owner = "cogsworth";
  };

  sops.templates."cogsworth-mail-env" = {
    owner = "cogsworth";
    content = ''
      COGSWORTH_MAIL_HOST=london.mxroute.com
      COGSWORTH_MAIL_RECEIVED_HOSTS=london.mxroute.com,london.mxrouting.net
      COGSWORTH_MAIL_USER=cogs@ondy.org
      COGSWORTH_MAIL_PASSWORD=${config.sops.placeholder.cogsworth_mail_password}
      COGSWORTH_MAIL_ALLOWED_SENDERS=${config.sops.placeholder.cogsworth_mail_allowed_senders}
    '';
  };

  # iCloud calendars over CalDAV, signed in as the cogs@ondy.org Apple Account
  # with an app-specific password (pass:
  # apple.com/cogs@ondy.org/app-passwords/cogsworth-pi). Consumed by
  # cogsworth.cal.caldav; without both values the family calendars fail to
  # sync. Changing the account's main password revokes the app password.
  sops.secrets.cogsworth_caldav_password = {
    owner = "cogsworth";
  };

  sops.templates."cogsworth-caldav-env" = {
    owner = "cogsworth";
    content = ''
      COGSWORTH_CALDAV_USER=cogs@ondy.org
      COGSWORTH_CALDAV_PASSWORD=${config.sops.placeholder.cogsworth_caldav_password}
    '';
  };

  # wpa_supplicant secrets file template
  sops.templates."wpa-secrets" = {
    content = ''
      home_psk=${config.sops.placeholder.home_wifi_password}
    '';
    # networking.wireless.enableHardening runs wpa_supplicant as this user.
    owner = "wpa_supplicant";
  };

  networking = {
    hostName = "cogsworth";
    # wpa_supplicant for WiFi with sops-encrypted credentials
    wireless = {
      enable = true;
      secretsFile = config.sops.templates."wpa-secrets".path;
      networks = {
        "The Ondy's" = {
          pskRaw = "ext:home_psk";
          # Kristen's Office, 2.4 GHz (ch1). Left to choose, cogsworth
          # joined Basement rack after a disconnect and held a link there
          # with about 29% of frames retried. This radio is the network's
          # busiest and drops cogsworth for missed ACKs (reason 34) about
          # every two days, for 7 s each. The same AP's 5 GHz radio
          # (...:7e) dropped it five times in 10 hours on 2026-10-24, and
          # twice it stayed off until the watchdog restarted wpa_supplicant:
          # the AP hears the kiosk 13 dB weaker there (-68 dBm), and the
          # network's 5 GHz Roaming Assistant steers clients below -75. With
          # this, it has no AP to fall back to if this one is down.
          extraConfig = "bssid=8c:30:66:54:78:7d";
        };
      };
    };
    interfaces.wlan0.useDHCP = true;
  };

  # With firmware roaming on, wpa_supplicant leaves network selection to the
  # firmware, so the bssid pin above holds only at the first connect: at 14:00Z
  # on 2026-10-24 the firmware followed a steering request to Basement rack and
  # off the pin. Read when the module loads.
  # https://github.com/raspberrypi/linux/blob/aeadd6ed6be07f1350627dcd0fb14393f5abde56/drivers/net/wireless/broadcom/brcm80211/brcmfmac/common.c#L64-L66
  boot.extraModprobeConfig = "options brcmfmac roamoff=1";

  time.timeZone = "America/New_York";

  # SD card has no SMART support; smartd exits 17 with no devices found.
  services.smartd.enable = false;

  # SD image optimizations
  sdImage.compressImage = false; # Faster builds
  boot.supportedFilesystems.zfs = lib.mkForce false; # Not needed, speeds up build

  # From their flake outputs and not pkgs, so it matches their cache. That
  # builds on nixos-26.05, whose kernels lack two attributes our NixOS reads.
  # passthru leaves the store path alone.
  boot.kernelPackages = inputs.nixos-raspberrypi.packages.aarch64-linux.linuxPackages_rpi5.extend (
    _: prev: {
      kernel = prev.kernel.overrideAttrs (old: {
        passthru = old.passthru // {
          target = "Image";
          buildDTBs = true;
        };
      });
    }
  );

  # Pi 5 kernel uses 16K pages (PAGE_SHIFT=14) with 47-bit VA space.
  # NixOS defaults to 33 (assumes 4K pages, 48-bit VA) because the
  # nixos-raspberrypi kernel doesn't expose config introspection.
  # Max = VA_BITS - PAGE_SHIFT - 3 = 47 - 14 - 3 = 30.
  boot.kernel.sysctl."vm.mmap_rnd_bits" = lib.mkForce 30;

  # Reduce SD card wear by disabling access time updates
  fileSystems."/" = lib.mkForce {
    device = "/dev/disk/by-label/NIXOS_SD";
    fsType = "ext4";
    options = [
      "noatime"
      "nodiratime"
    ];
  };

  # sd-image-raspberrypi.nix defaults to noauto+x-systemd.automount, which
  # generates boot-firmware.mount via systemd-fstab-generator into
  # /run/systemd/generator/ instead of the toplevel's /etc/systemd/system/.
  # switch-to-configuration-ng (systemd 258) fails because it tries to open
  # the unit file from the toplevel path when restarting sysinit-reactivation.target.
  fileSystems."/boot/firmware".options = lib.mkOverride 0 [
    "noatime"
    "nofail"
  ];

  # sd-card-optimization.nix's fileSystems."/tmp" says the same, but this
  # unit outranks its fstab entry. Dropping either from a running system needs
  # a boot activation and a reboot: a live switch stops tmp.mount, which
  # dbus-broker requires, and switch-to-configuration aborts without its bus.
  boot.tmp = {
    useTmpfs = true;
    tmpfsSize = "512M";
  };

  # sops-nix decrypts every other secret with the ssh host key, so the card
  # needs it before the first boot. Only the public half goes in here: the
  # build's inputs and output are world-readable in the store, so
  # `make sdcard-cogsworth` writes the private key into a copy of the image.
  sdImage.populateRootCommands = lib.mkAfter ''
    mkdir -p ./files/etc/ssh
    cp ${./keys/ssh_host_ed25519_key.pub} ./files/etc/ssh/ssh_host_ed25519_key.pub
    chmod 644 ./files/etc/ssh/ssh_host_ed25519_key.pub
  '';

  # config.txt settings (managed by nixos-raspberrypi; boot fundamentals are set by the module)
  hardware.raspberry-pi.config.all = {
    options.disable_splash = {
      enable = true;
      value = 1;
    };
    base-dt-params.i2c_arm = {
      enable = true;
      value = "on";
    };
  };

  # GPU drivers (creates /run/opengl-driver for mesa/GBM)
  hardware.graphics.enable = true;

  # I2C bus on GPIO pins 3 (SDA) and 5 (SCL), available at /dev/i2c-1
  hardware.i2c.enable = true;

  # Do NOT set hardware.deviceTree.filter on Pi 5: it breaks boot.
  # Bisected 2026-04-23. Setting any filter (even one matching bcm2712*)
  # causes brcmuart_init → bcm2712_pull_config_set SError during kernel
  # init. The nixos-raspberrypi + raspberrypi-firmware DTB install path
  # doesn't interact cleanly with this option under kernelboot.

  # Enable UART3 on GPIO8/9 (pins 24/21) for SEN0557 sensor.
  # On BCM2712 (Pi 5), &uart3 is the RP1 UART muxed to GPIO 8/9; &uart4 is GPIO 12/13.
  # The base DTB already defines uart3_pins via rp1_uart3_8_9, so just enable the UART.
  # Do NOT target &gpio here: that is the BCM2712 SoC GPIO controller, not the RP1
  # GPIO controller that drives the 40-pin header; applying pinctrl there causes a
  # bcm2712_pull_config_set SError on boot.
  # NOTE: every overlay entry sets `filter = "broadcom/"` so apply_overlays.py
  # only tries to apply it to DTBs under `dtbs/broadcom/`, skipping
  # `dtbs/overlays/overlay_map.dtb`, which has no compatible string and isn't
  # a real device tree (the script would otherwise FDT_ERR_BADOFFSET on it).
  # GPIO17 (pin 11) is the SEN0557 presence OUT. No DT overlay needed, a bare
  # pinctrl state has no effect without a consumer to request it. The cogsworth
  # app configures the pull-up via libgpiod (GPIO_V2_LINE_FLAG_BIAS_PULL_UP)
  # when it opens the line at startup.
  hardware.deviceTree.overlays = [
    (compileOverlay {
      name = "uart3-enable";
      filter = "broadcom/";
      dtsText = ''
        /dts-v1/;
        /plugin/;

        / {
          compatible = "brcm,bcm2712";

          fragment@0 {
            target = <&uart3>;
            __overlay__ {
              status = "okay";
              pinctrl-0 = <&uart3_pins>;
            };
          };
        };
      '';
    })
    (compileOverlay {
      name = "i2s-audio-combined";
      filter = "broadcom/";
      dtsText = ''
        /dts-v1/;
        /plugin/;

        / {
          compatible = "brcm,bcm2712";

          fragment@0 {
            target = <&i2s>;
            __overlay__ {
              #sound-dai-cells = <0>;
              status = "okay";
            };
          };

          fragment@1 {
            target-path = "/";
            __overlay__ {
              max98357a_codec: max98357a {
                #sound-dai-cells = <0>;
                compatible = "maxim,max98357a";
                sdmode-gpios = <&gpio 4 0>;
                status = "okay";
              };
            };
          };

          fragment@2 {
            target-path = "/";
            __overlay__ {
              ics43432_codec: ics43432 {
                #sound-dai-cells = <0>;
                compatible = "invensense,ics43432";
                status = "okay";
              };
            };
          };

          fragment@3 {
            target-path = "/";
            __overlay__ {
              cogsworth_soundcard: cogsworth-sound {
                compatible = "simple-audio-card";
                simple-audio-card,name = "cogsworth-audio";
                status = "okay";

                simple-audio-card,dai-link@0 {
                  reg = <0>;
                  format = "i2s";
                  bitclock-master = <&p_cpu_dai>;
                  frame-master = <&p_cpu_dai>;

                  p_cpu_dai: cpu {
                    sound-dai = <&i2s>;
                  };

                  p_codec_dai: codec {
                    sound-dai = <&max98357a_codec>;
                  };
                };

                simple-audio-card,dai-link@1 {
                  reg = <1>;
                  format = "i2s";
                  bitclock-master = <&c_cpu_dai>;
                  frame-master = <&c_cpu_dai>;

                  c_cpu_dai: cpu {
                    sound-dai = <&i2s>;
                  };

                  c_codec_dai: codec {
                    sound-dai = <&ics43432_codec>;
                  };
                };
              };
            };
          };
        };
      '';
    })
  ];

  boot.kernelModules = [
    "v3d"
    "vc4"
    # I2S audio modules for MAX98357A speaker and ICS-43434 microphone
    # Pi 5 RP1 I2S uses Synopsys DesignWare IP (compatible = "snps,designware-i2s"),
    # not the Pi 4 bcm2835 I2S (compatible = "brcm,bcm2835-i2s").
    "designware_i2s"
    "snd_soc_max98357a"
    "snd_soc_ics43432"
    "snd_soc_simple_card"
    "snd_soc_simple_card_utils"
  ];

  # bcm2835_wdt is built into the rpi5 kernel rather than loadable, so
  # /dev/watchdog0 comes up on its own. Reboots the Pi if systemd stops feeding
  # it, the last failsafe under the two software watchdogs.
  systemd.settings.Manager = {
    RuntimeWatchdogSec = "30s"; # Reboot if systemd doesn't ping within 30s
    RebootWatchdogSec = "2min"; # Reboot timeout if normal reboot fails
  };

  # ALSA audio chain for the MAX98357A amplifier and the ICS-43434 mic.
  # speaker_dmix (dmix) -> hw:cogsworthaudio,1 allows multiple processes to
  # share the hardware PCM simultaneously (the amp-keepalive silence stream and
  # any on-demand playback from the backend coexist without "device busy"
  # errors). softvol wraps the dmix and exposes a "SpeakerVol" mixer control
  # (0-100%).
  #
  # The PCMs name the card because its index is not stable: the I2S card and
  # the two vc4 HDMI cards probe in either order, and when HDMI comes first,
  # card 0 has no device 1. A softvol control can live on any card, so those
  # stay on card 0, where the backend's `amixer -c 0` looks for them.
  #
  # Both directions are pinned to 48 kHz because the device tree hangs the
  # amp and the mic off one &i2s controller, which has a single clock. When
  # the rates disagree the second stream to open drags the first: a capture
  # at 16 kHz against playback at 44100 stretched playback to 2.76x its
  # length. 48 kHz also keeps the ICS-43434 in its high performance band
  # (23-51.6 kHz); at 16 kHz it runs in the low power band (6.25-18.75 kHz).
  # https://www.adafruit.com/product/6049
  environment.etc."asound.conf".text = ''
    pcm.speaker_dmix {
        type dmix
        ipc_key 1024
        slave {
            pcm "hw:cogsworthaudio,1"
            rate 48000
            format S16_LE
            channels 2
        }
    }

    pcm.softvol {
        type softvol
        slave.pcm "speaker_dmix"
        control {
            name "SpeakerVol"
            card 0
        }
        min_dB -51.0
        max_dB  0.0
        resolution 101
    }

    pcm.alarmvol {
        type softvol
        slave.pcm "speaker_dmix"
        control {
            name "AlarmVol"
            card 0
        }
        min_dB -51.0
        max_dB  0.0
        resolution 101
    }

    pcm.alarm {
        type plug
        slave.pcm "alarmvol"
    }

    pcm.!default {
        type plug
        slave.pcm "softvol"
    }

    # Capture. The rate lives here rather than in each caller so that no
    # application can open the hardware at another rate and drag the
    # shared clock. plug handles the S24_LE stereo the card presents down
    # to whatever mono format the caller asks for.
    pcm.mic {
        type plug
        slave {
            pcm "hw:cogsworthaudio,0"
            rate 48000
        }
    }
  '';

  # performance pins all four cores at 2.4 GHz, and with birdnet-go's constant
  # inference that reaches the Pi 5's 80 °C throttle point on warm evenings.
  # schedutil's floor is 1.5 GHz.
  powerManagement.cpuFreqGovernor = "schedutil";

  # Rotate framebuffer console to match physical display orientation (90° clockwise)
  boot.kernelParams = [
    "fbcon=rotate:1" # 1 = 90° clockwise
    "iomem=relaxed" # Permissive MMIO access for GPIO and peripheral access
  ];

  # gpio group for /dev/gpiochip* (replaces nixos-hardware raspberry-pi-4 gpio module)
  users.groups.gpio = { };

  # Touchscreen calibration: identity matrix (no axis swap).
  # Sway handles display rotation; the matrix corrects raw digitizer→screen alignment.
  services.udev.extraRules = ''
    SUBSYSTEM=="input", ENV{ID_INPUT_TOUCHSCREEN}=="1", ENV{LIBINPUT_CALIBRATION_MATRIX}="1 0 0 0 1 0"

    # Allow video group access to vchiq (for vcgencmd)
    SUBSYSTEM=="misc", KERNEL=="vchiq", MODE="0660", GROUP="video"

    # Allow gpio group access to gpiochip devices (Pi 5 GPIO via RP1)
    KERNEL=="gpiochip*", GROUP="gpio", MODE="0660"
    SUBSYSTEM=="gpio", GROUP="gpio", MODE="0660"

    # Disable WiFi power management - brcmfmac defaults to power_save on,
    # which sleeps the radio during idle and drops inbound SSH until the
    # client re-associates (e.g. a UniFi kick). Runs on every wlan0 add
    # (boot, driver reload); brcmfmac keeps the setting across reassociation.
    ACTION=="add", SUBSYSTEM=="net", KERNEL=="wlan0", RUN+="${pkgs.iw}/bin/iw dev wlan0 set power_save off"
  '';

  # Seat management - sway uses libseat to access DRM devices
  services.seatd.enable = true;

  # Disable getty on tty1 - the kiosk runs sway on tty1; getty would conflict.
  # Masking both getty@tty1 and autovt@tty1 prevents systemd-getty-generator
  # from starting either during daemon-reload.
  systemd.services."getty@tty1".enable = false;
  systemd.services."autovt@tty1".enable = false;

  # Also prevent logind from auto-spawning gettys on other VTs.
  services.logind.settings.Login.NAutoVTs = 0;

  # Cogsworth service (user/group/systemd service defined by the cogsworth
  # flake input's nixosModules.default)
  services.cogsworth = {
    enable = true;
    port = 8080;
    dataDir = "/var/lib/cogsworth";
    databasePath = "/var/lib/cogsworth/db/cogsworth.db";
    backup.enable = true;
    environmentFiles = [
      config.sops.templates."cogsworth-deepgram-env".path
      config.sops.templates."cogsworth-immich-env".path
      config.sops.templates."cogsworth-weather-env".path
      config.sops.templates."cogsworth-openrouter-env".path
      config.sops.templates."cogsworth-sms-env".path
      config.sops.templates."cogsworth-mail-env".path
      config.sops.templates."cogsworth-caldav-env".path
    ];
  };

  # Voice: wyoming-openwakeword for wake word detection (loopback only).
  #
  # Off since nixpkgs 26.05: wyoming-openwakeword 2.x needs pyopen-wakeword,
  # which nixpkgs marks broken on aarch64-linux because it segfaults calling
  # into libtensorflowlite. Nothing below has changed, so this is one line to
  # flip back once upstream unbreaks it.
  services.wyoming.openwakeword = {
    enable = false;
    uri = "tcp://127.0.0.1:10400";
    threshold = 0.5;
    triggerLevel = 1;
    customModelsDirectories = [ wakewordModels ];
    # Detections are logged at DEBUG only; without this the unit's journal
    # stays empty and a missed wake word is indistinguishable from a
    # detection the backend dropped.
    extraArgs = [ "--debug" ];
  };

  # An empty Wyoming address turns off only the backend's wake-word loop;
  # push-to-talk (the shopping mic) needs no wake word server. With the
  # address set and nothing listening on 10400, the backend would redial
  # every 3s and log a stack trace each time.
  systemd.services.cogsworth.environment = {
    COGSWORTH_VOICE_WYOMING_ADDR = lib.optionalString config.services.wyoming.openwakeword.enable "127.0.0.1:10400";
    COGSWORTH_VOICE_WAKEWORD_NAME = "hey_cogs_500";
    COGSWORTH_VOICE_CAPTURE_DEVICE = "mic";
    # A path, not the password. The backend reads the file at call time, so
    # the credential never lands in the process environment.
    COGSWORTH_UNIFI_PASSWORD_FILE = config.sops.secrets.unpoller_password.path;
    COGSWORTH_UNIFI_API_KEY_FILE = config.sops.secrets.cogsworth_unifi_api_key.path;
    COGSWORTH_UNIFI_HOST = "10.24.89.1";
    # The UDM's self-signed certificate, expiring 2028-11-04. Regenerating it
    # breaks the pin and the admin page then shows the error.
    COGSWORTH_UNIFI_CERT_SHA256 = "C7:BE:39:E5:FF:B1:3D:75:B2:5F:F0:F9:A0:BA:E0:81:19:3E:5D:6B:50:66:FC:D7:F4:64:2C:9A:A5:85:DA:A1";
    COGSWORTH_DIAGNOSTICS_CMD = lib.getExe cogsworthDiagnostics;
    LOG_LEVEL = "DEBUG";
  };
  # For cogsworthDiagnostics' journalctl.
  systemd.services.cogsworth.serviceConfig.SupplementaryGroups = [ "systemd-journal" ];

  # The JVM exits 143 (128 + SIGTERM) when systemd stops it.
  systemd.services.cogsworth.serviceConfig.SuccessExitStatus = "143";

  # Caddy reverse proxy: LAN HTTP access to cogsworth on port 80.
  # Using ":80" (not a hostname) disables Caddy's auto-HTTPS so no ACME/cert logic runs.
  # The backend binds :8080 on every interface; the firewall keeps it off the LAN.
  services.caddy = {
    enable = true;
    virtualHosts.":80".extraConfig = ''
      reverse_proxy 127.0.0.1:8080
    '';
  };

  # For the backend and birdnet-go's :8090, which bind every interface. sshd
  # opens its own port (services.openssh.openFirewall).
  networking.firewall = {
    enable = lib.mkForce true;
    allowedTCPPorts = [ 80 ];
  };

  # Add I2C access for kyle user (for development/debugging)
  users.users.kyle.extraGroups = [
    "gpio"
    "i2c"
    "dialout"
  ];

  # Enable lingering so systemd spawns user instance at boot
  # Required for home-manager user services on systems where kyle doesn't log in
  users.users.kyle.linger = true;

  # The cogsworth repo's dev targets run sudo over a non-interactive ssh,
  # for more commands than the rules below name.
  security.sudo.wheelNeedsPassword = false;

  # kyle: restart cogsworth services without password (for make deploy)
  security.sudo.extraRules = [
    {
      users = [ "kyle" ];
      commands = [
        {
          command = "/run/current-system/sw/bin/systemctl restart cogsworth.service";
          options = [ "NOPASSWD" ];
        }
        {
          command = "/run/current-system/sw/bin/systemctl daemon-reload";
          options = [ "NOPASSWD" ];
        }
        {
          command = "/run/current-system/sw/bin/systemctl revert cogsworth.service";
          options = [ "NOPASSWD" ];
        }
        {
          command = "/run/current-system/sw/bin/install -d /run/systemd/system/cogsworth.service.d";
          options = [ "NOPASSWD" ];
        }
        {
          command = "/run/current-system/sw/bin/tee /run/systemd/system/cogsworth.service.d/dev-override.conf";
          options = [ "NOPASSWD" ];
        }
      ];
    }
  ];

  # tmpfs mount for SQLite database (eliminates SD card I/O latency).
  # size is a cap, not a reservation: tmpfs holds RAM only for the pages in
  # use. bird_detections, the table that grows, keeps 366 days, about 75 MiB
  # at October 2026's 2,000 rows a day.
  fileSystems."/var/lib/cogsworth/db" = {
    device = "tmpfs";
    fsType = "tmpfs";
    options = [
      "size=128M"
      "mode=0755"
      "uid=cogsworth"
      "gid=cogsworth"
      "noatime"
    ];
  };

  # Copy DB from persistent storage to tmpfs on boot
  systemd.services.cogsworth-db-restore = {
    description = "Restore Cogsworth DB from SD card to tmpfs";
    wantedBy = [ "multi-user.target" ];
    before = [ "cogsworth.service" ];
    after = [ "var-lib-cogsworth-db.mount" ];
    requires = [ "var-lib-cogsworth-db.mount" ];
    # A rerun copies the snapshot over the live database, which is what a
    # switch would do to this unit whenever it changes.
    restartIfChanged = false;

    serviceConfig = {
      Type = "oneshot";
      User = "cogsworth";
      Group = "cogsworth";
      RemainAfterExit = true;
    };

    script = ''
      PERSISTENT="/var/lib/cogsworth/persistent"
      TMPFS="/var/lib/cogsworth/db"
      mkdir -p "$PERSISTENT"
      if [ -f "$PERSISTENT/cogsworth.db" ]; then
        cp "$PERSISTENT/cogsworth.db" "$TMPFS/cogsworth.db"
      fi
    '';
  };

  # Periodic snapshot: tmpfs DB -> SD card (every 5 minutes)
  systemd.services.cogsworth-db-snapshot = {
    description = "Snapshot Cogsworth DB from tmpfs to SD card";
    path = [ pkgs.sqlite ];

    serviceConfig = {
      Type = "oneshot";
      User = "cogsworth";
      Group = "cogsworth";
      SupplementaryGroups = [ "textfile" ];
    };

    script = ''
      set -euo pipefail

      readonly PERSISTENT="/var/lib/cogsworth/persistent"
      readonly TMPFS="/var/lib/cogsworth/db"
      readonly OUTFILE="/var/lib/prometheus-node-exporter-text-files/cogsworth_db_snapshot.prom"
      mkdir -p "$PERSISTENT"
      if [ -f "$TMPFS/cogsworth.db" ]; then
        # VACUUM INTO reads through the backend's WAL in one read transaction,
        # so the copy holds every committed write; it refuses an existing
        # target. .timeout rides out the exclusive lock a connection holds
        # while it recovers or closes the WAL.
        # https://www.sqlite.org/lang_vacuum.html#vacuuminto
        # https://www.sqlite.org/wal.html#sometimes_queries_return_sqlite_busy_in_wal_mode
        rm -f "$PERSISTENT/cogsworth.db.tmp"
        sqlite3 -cmd ".timeout 5000" "$TMPFS/cogsworth.db" "VACUUM INTO '$PERSISTENT/cogsworth.db.tmp'"
        mv "$PERSISTENT/cogsworth.db.tmp" "$PERSISTENT/cogsworth.db"

        tmp=$(mktemp "$OUTFILE.XXXXXX")
        {
          printf '# HELP cogsworth_db_snapshot_last_success_timestamp_seconds Unix time the DB was last copied to the SD card\n'
          printf '# TYPE cogsworth_db_snapshot_last_success_timestamp_seconds gauge\n'
          printf 'cogsworth_db_snapshot_last_success_timestamp_seconds %s\n' "$(date +%s)"
          printf '# HELP cogsworth_db_snapshot_size_bytes Size of that copy\n'
          printf '# TYPE cogsworth_db_snapshot_size_bytes gauge\n'
          printf 'cogsworth_db_snapshot_size_bytes %s\n' "$(stat -c %s "$PERSISTENT/cogsworth.db")"
        } > "$tmp"
        chmod 0644 "$tmp"
        mv -fT "$tmp" "$OUTFILE"
      fi
    '';
  };

  # The directory is sticky, so a file any other user owns blocks the rename
  # that replaces it.
  systemd.tmpfiles.settings.cogsworth-db-snapshot."/var/lib/prometheus-node-exporter-text-files/cogsworth_db_snapshot.prom".z =
    {
      mode = "0644";
      user = "cogsworth";
      group = "textfile";
    };

  systemd.timers.cogsworth-db-snapshot = {
    description = "Periodic Cogsworth DB snapshot timer";
    wantedBy = [ "timers.target" ];

    timerConfig = {
      OnBootSec = "5min";
      OnUnitActiveSec = "5min";
    };
  };

  # Final DB snapshot on clean shutdown. Units stop in the reverse of their
  # start order (systemd.unit(5), Before=), so starting before the backend is
  # what makes this ExecStop run after the backend has stopped and closed the
  # DB, and after the tmpfs mount is what keeps the mount there until it has.
  systemd.services.cogsworth-db-shutdown-snapshot = {
    description = "Final Cogsworth DB snapshot before shutdown";
    wantedBy = [ "multi-user.target" ];
    after = [ "var-lib-cogsworth-db.mount" ];
    requires = [ "var-lib-cogsworth-db.mount" ];
    before = [
      "cogsworth.service"
      "shutdown.target"
    ];
    path = [ pkgs.sqlite ];

    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = "cogsworth";
      Group = "cogsworth";
    };

    # Same copy as the periodic snapshot, into its own temp file so the two
    # never write into each other's. sqlite3 replays any WAL a killed backend
    # left, and a switch that changes this unit runs it with the backend still
    # up. The -f test keeps sqlite3 from creating an empty database to copy.
    preStop = ''
      readonly SRC="/var/lib/cogsworth/db/cogsworth.db"
      readonly TMP="/var/lib/cogsworth/persistent/cogsworth.db.shutdown.tmp"
      if [ -f "$SRC" ]; then
        rm -f "$TMP"
        sqlite3 -cmd ".timeout 5000" "$SRC" "VACUUM INTO '$TMP'"
        mv "$TMP" /var/lib/cogsworth/persistent/cogsworth.db
      fi
    '';
  };

  # Keep the MAX98357A amplifier out of shutdown by holding the I2S PCM open
  # with a continuous silent stream. Without this, ALSA closes the interface
  # between sounds, the amp enters shutdown, and powers back on with an audible pop.
  systemd.services.cogsworth-amp-keepalive = {
    description = "MAX98357A amp keepalive (prevents power-on pop)";
    wantedBy = [ "multi-user.target" ];
    after = [ "sound.target" ];
    serviceConfig = {
      User = "cogsworth";
      Group = "cogsworth";
      ExecStart = "${pkgs.alsa-utils}/bin/aplay -D speaker_dmix -q -t raw -r 48000 -f S16_LE -c 2 /dev/zero";
      Restart = "always";
      RestartSec = "2s";
    };
  };

  # Set digipot (AD5241BRZ1M, 0x2C) to max resistance (minimum brightness) before
  # the app starts. The app takes over brightness control once running.
  systemd.services.cogsworth-brightness-init = {
    description = "Set display brightness digipot to safe minimum at boot";
    wantedBy = [ "multi-user.target" ];
    before = [ "cogsworth.service" ];
    after = [ "sysinit.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "cogsworth-brightness-init" ''
        ${pkgs.perl}/bin/perl -e '
          use POSIX qw(O_RDWR);
          use Fcntl;
          sysopen(my $fh, "/dev/i2c-1", O_RDWR) or die "open: $!";
          ioctl($fh, 0x0703, 0x2C) or die "ioctl: $!";
          syswrite($fh, chr(0x00).chr(0xFF)) or die "write: $!";
        '
      '';
    };
  };

  # Text renders in the DejaVu Sans that fontconfig carries by default.
  fonts.packages = [ pkgs.noto-fonts-color-emoji ];

  # Cogsworth kiosk: Wayland (sway-unwrapped) + Chromium.
  environment.etc."cogsworth/sway.config".text = ''
    # Panel is physically landscape but mounted portrait; rotate 90° CW.
    # max_render_time off gives sway the whole refresh interval to composite;
    # a small budget delays the frame whenever compositing runs long.
    output HDMI-A-1 mode 1920x1080@60Hz transform 90 max_render_time off

    # Rotate touch overlay to match display orientation (90° CW).
    # Matrix for 90° CW: [ 0 1 0 / -1 0 1 ]
    input type:touch calibration_matrix 0 1 0 -1 0 1

    # No visible window chrome.
    default_border none
    default_floating_border none
    hide_edge_borders none

    # Disable VT switching shortcuts so a stray Ctrl+Alt+Fx can't escape kiosk.
    bindsym --release Ctrl+Alt+F1 nop
    bindsym --release Ctrl+Alt+F2 nop
    bindsym --release Ctrl+Alt+F3 nop
    bindsym --release Ctrl+Alt+F4 nop
    bindsym --release Ctrl+Alt+F5 nop
    bindsym --release Ctrl+Alt+F6 nop
    bindsym --release Ctrl+Alt+F7 nop

    # --touch-slop-distance is how far (px) a finger can drift before a tap
    # becomes a scroll; Chromium's Linux default is 15. FilteringScrollPrediction
    # smooths noisy touch scroll input; Chromium only enables it on Android.
    # PreferCompositingToLCDText composites scrollers whose background isn't
    # opaque; at DPR 1 Linux Chromium otherwise repaints them on every scroll
    # frame to keep LCD text, which this fontconfig (rgba none) never draws.
    exec ${pkgs.chromium}/bin/chromium \
      --kiosk \
      --no-first-run \
      --no-default-browser-check \
      --noerrdialogs \
      --disable-infobars \
      --disable-session-crashed-bubble \
      --disable-pinch \
      --touch-slop-distance=24 \
      --check-for-update-interval=31536000 \
      --ozone-platform=wayland \
      --ignore-gpu-blocklist \
      --enable-gpu-rasterization \
      --enable-zero-copy \
      "--enable-features=VaapiVideoDecoder,AcceleratedVideoDecoder,FilteringScrollPrediction,PreferCompositingToLCDText" \
      "--disable-features=SkiaGraphite,UseChromeOSDirectVideoDecoder,OverscrollHistoryNavigation,TouchpadOverscrollHistoryNavigation,OptimizationGuideModelDownloading,OptimizationHints,OnDeviceModel" \
      "--js-flags=--max-old-space-size=256" \
      --process-per-site \
      --enable-logging=stderr \
      --user-data-dir=/run/cogsworth-kiosk/chromium \
      --remote-debugging-port=9222 \
      --remote-debugging-address=127.0.0.1 \
      --remote-allow-origins=* \
      http://localhost:8080
  '';

  # Chromium managed policy: suppresses sign-in, autofill and the other
  # browser-level prompts. DevTools stay reachable on purpose, since
  # --remote-debugging-port (make devtools) depends on them.
  environment.etc."chromium/policies/managed/cogsworth.json".text = builtins.toJSON {
    DeveloperToolsAvailability = 0; # 0 = Allowed (needed for --remote-debugging-port to function)
    BrowserSignin = 0; # disable sign-in UI
    BrowserAddPersonEnabled = false;
    BrowserGuestModeEnabled = false;
    IncognitoModeAvailability = 1; # disabled
    PasswordManagerEnabled = false;
    AutofillAddressEnabled = false;
    AutofillCreditCardEnabled = false;
    TranslateEnabled = false;
    PrintingEnabled = false;
    BookmarkBarEnabled = false;
    SearchSuggestEnabled = false;
    # Bytes. The profile is on /run (tmpfs), so the cache is RAM: uncapped it
    # reached 190 MiB over five days of kiosk uptime.
    DiskCacheSize = 33554432;
  };

  systemd.services.cogsworth-kiosk = {
    description = "Cogsworth Kiosk (Sway + Chromium)";
    wantedBy = [ "multi-user.target" ];
    after = [
      "cogsworth.service"
      "seatd.service"
      "network.target"
    ];
    # `requires` would restart Chromium on every backend deploy. The page
    # reconnects by itself when the backend comes back.
    wants = [ "cogsworth.service" ];
    requires = [ "seatd.service" ];

    # sway-unwrapped uses execlp("sh", ...) for exec config directives; sh
    # must be on PATH.
    path = [ pkgs.bash ];

    environment = {
      LIBSEAT_BACKEND = "seatd";
      # Allow Sway to start without physical keyboard/mouse attached.
      WLR_LIBINPUT_NO_DEVICES = "1";
      # System users have no PAM session, so no XDG_RUNTIME_DIR is set
      # automatically. wlroots requires it for the Wayland socket path.
      XDG_RUNTIME_DIR = "/run/cogsworth-kiosk";
      # The cogsworth system user's home is /var/empty (read-only). Chromium
      # and Mesa need a writable HOME for their caches/profile; point it at
      # the per-service runtime directory.
      HOME = "/run/cogsworth-kiosk";
    };

    serviceConfig = {
      Type = "simple";
      User = "cogsworth";
      Group = "cogsworth";
      TTYPath = "/dev/tty1";
      StandardInput = "tty";
      StandardOutput = "journal";
      StandardError = "journal";
      ExecStart = "${pkgs.sway-unwrapped}/bin/sway --config /etc/cogsworth/sway.config";
      Restart = "on-failure";
      RestartSec = "5s";
      RuntimeDirectory = "cogsworth-kiosk";
      RuntimeDirectoryMode = "0700";
    };
  };

  # Tier 2 Watchdog: Health check monitor
  # Detects when cogsworth is running but hung/unresponsive
  systemd.services.cogsworth-watchdog = {
    description = "Cogsworth health check watchdog";
    after = [ "cogsworth.service" ];

    serviceConfig = {
      Type = "oneshot";
      User = "root"; # Needs root to restart services
    };

    script = ''
      set -e

      STATE_DIR="/var/lib/cogsworth-watchdog"
      COGSWORTH_STATE_FILE="$STATE_DIR/failure_count"
      KIOSK_STATE_FILE="$STATE_DIR/kiosk_failure_count"
      KIOSK_ORIGIN_STATE_FILE="$STATE_DIR/kiosk_offorigin_count"
      NET_STATE_FILE="$STATE_DIR/gateway_failure_count"
      FAILURE_THRESHOLD=3              # Backend: restart after 3 consecutive failures (90 seconds)
      NET_FAILURE_THRESHOLD=4          # Gateway: restart wpa_supplicant after 4 consecutive failures (2 minutes)
      KIOSK_FAILURE_THRESHOLD=5        # Kiosk: restart after 5 consecutive failures (150 seconds)
      KIOSK_ORIGIN_FAILURE_THRESHOLD=3 # Off-origin: restart after 3 consecutive failed snap-backs (90 seconds)
      KIOSK_GRACE_PERIOD_S=60          # Skip kiosk checks for 60s after a fresh start

      # Ensure state directory exists
      mkdir -p "$STATE_DIR"

      # --- Check cogsworth HTTP health ---
      if [ -f "$COGSWORTH_STATE_FILE" ]; then
        FAILURES=$(cat "$COGSWORTH_STATE_FILE")
      else
        FAILURES=0
      fi

      if ${pkgs.curl}/bin/curl -sf --max-time 5 http://127.0.0.1:8080/api/health >/dev/null 2>&1; then
        # Health check passed - reset failure counter
        if [ "$FAILURES" -gt 0 ]; then
          echo "$(date): Cogsworth health check recovered (was $FAILURES failures)"
        fi
        echo "0" > "$COGSWORTH_STATE_FILE"
      else
        # Health check failed - increment counter
        FAILURES=$((FAILURES + 1))
        echo "$FAILURES" > "$COGSWORTH_STATE_FILE"
        echo "$(date): Cogsworth health check failed (attempt $FAILURES/$FAILURE_THRESHOLD)"

        # Restart cogsworth if threshold reached
        if [ "$FAILURES" -ge "$FAILURE_THRESHOLD" ]; then
          echo "$(date): WATCHDOG TRIGGERED - Restarting cogsworth.service"
          # Reset failed state first (handles restart limit scenario)
          systemctl reset-failed cogsworth.service || true
          systemctl restart cogsworth.service
          # Reset counter after restart
          echo "0" > "$COGSWORTH_STATE_FILE"
        fi
      fi

      # --- Check the WiFi data path ---
      # The link can stop passing data while the carrier stays up, so
      # wpa_supplicant never reassociates on its own: on 2026-10-14 that
      # cut cogsworth off for over two hours, until it rebooted.
      NET_FAILURES=$(cat "$NET_STATE_FILE" 2>/dev/null || echo 0)
      GATEWAY=$(${pkgs.iproute2}/bin/ip route show default | ${pkgs.gawk}/bin/awk '{print $3; exit}')
      if [ -n "$GATEWAY" ] && ${pkgs.iputils}/bin/ping -c 1 -W 2 "$GATEWAY" >/dev/null 2>&1; then
        if [ "$NET_FAILURES" -gt 0 ]; then
          echo "$(date): Gateway reachable again (was $NET_FAILURES failures)"
        fi
        echo "0" > "$NET_STATE_FILE"
      else
        NET_FAILURES=$((NET_FAILURES + 1))
        echo "$NET_FAILURES" > "$NET_STATE_FILE"
        echo "$(date): Gateway '$GATEWAY' unreachable (attempt $NET_FAILURES/$NET_FAILURE_THRESHOLD)"
        if [ "$NET_FAILURES" -ge "$NET_FAILURE_THRESHOLD" ]; then
          echo "$(date): WATCHDOG TRIGGERED - Restarting wpa_supplicant.service"
          systemctl restart wpa_supplicant.service
          echo "0" > "$NET_STATE_FILE"
        fi
      fi

      # --- Check kiosk renderer health ---
      if [ -f "$KIOSK_STATE_FILE" ]; then
        KIOSK_FAILURES=$(cat "$KIOSK_STATE_FILE")
      else
        KIOSK_FAILURES=0
      fi

      # Reset failure counter when the kiosk service has restarted since last check,
      # to avoid counting failures from a previous run against the new one.
      KIOSK_TIMESTAMP_FILE="$STATE_DIR/kiosk_start_timestamp"
      KIOSK_ACTIVE_MONOTONIC=$(systemctl show cogsworth-kiosk.service \
        -p ActiveEnterTimestampMonotonic --value 2>/dev/null || echo 0)
      LAST_KIOSK_TIMESTAMP=$(cat "$KIOSK_TIMESTAMP_FILE" 2>/dev/null || echo 0)
      if [ "$KIOSK_ACTIVE_MONOTONIC" != "$LAST_KIOSK_TIMESTAMP" ]; then
        echo "0" > "$KIOSK_STATE_FILE"
        echo "0" > "$KIOSK_ORIGIN_STATE_FILE"
        echo "$KIOSK_ACTIVE_MONOTONIC" > "$KIOSK_TIMESTAMP_FILE"
        KIOSK_FAILURES=0
      fi

      # Skip the CDP check during the grace period after a fresh kiosk start.
      # Pi 5 cold-starting Sway + Chromium can take >60s before CDP is ready.
      if [ "$KIOSK_ACTIVE_MONOTONIC" -gt 0 ]; then
        SYSTEM_UPTIME_US=$(${pkgs.gawk}/bin/awk '{printf "%d", $1 * 1000000}' /proc/uptime)
        KIOSK_AGE_S=$(( (SYSTEM_UPTIME_US - KIOSK_ACTIVE_MONOTONIC) / 1000000 ))
        if [ "$KIOSK_AGE_S" -lt "$KIOSK_GRACE_PERIOD_S" ]; then
          echo "$(date): Kiosk within grace period ($KIOSK_AGE_S s old), skipping CDP check"
          exit 0
        fi
      fi

      # Probe Chromium's CDP target list once; extract both the page's
      # WebSocket debugger URL and its current top-level URL out of it. The
      # list also holds extension background pages and browser UI, in no
      # fixed order, so take the first "page" target, not the first entry.
      CDP_TARGETS=$(${pkgs.curl}/bin/curl -sf --max-time 10 http://127.0.0.1:9222/json/list 2>/dev/null || true)
      KIOSK_WS=$(echo "$CDP_TARGETS" | ${pkgs.jq}/bin/jq -r 'map(select(.type == "page"))[0].webSocketDebuggerUrl // empty' 2>/dev/null || true)
      KIOSK_URL=$(echo "$CDP_TARGETS" | ${pkgs.jq}/bin/jq -r 'map(select(.type == "page"))[0].url // empty' 2>/dev/null || true)

      if [ -n "$KIOSK_WS" ]; then
        # Send a trivial Runtime.evaluate and check for a numeric response.
        RESULT=$(echo '{"id":1,"method":"Runtime.evaluate","params":{"expression":"1","returnByValue":true}}' \
          | timeout 5 ${pkgs.websocat}/bin/websocat --one-message -n "$KIOSK_WS" 2>/dev/null || true)
        if echo "$RESULT" | grep -q '"value":1'; then
          if [ "$KIOSK_FAILURES" -gt 0 ]; then
            echo "$(date): Kiosk renderer recovered (was $KIOSK_FAILURES failures)"
          fi
          echo "0" > "$KIOSK_STATE_FILE"
        else
          KIOSK_FAILURES=$((KIOSK_FAILURES + 1))
          echo "$KIOSK_FAILURES" > "$KIOSK_STATE_FILE"
          echo "$(date): Kiosk renderer unresponsive (attempt $KIOSK_FAILURES/$KIOSK_FAILURE_THRESHOLD)"
          if [ "$KIOSK_FAILURES" -ge "$KIOSK_FAILURE_THRESHOLD" ]; then
            echo "$(date): WATCHDOG TRIGGERED - Restarting cogsworth-kiosk.service"
            systemctl reset-failed cogsworth-kiosk.service || true
            systemctl restart cogsworth-kiosk.service
            echo "0" > "$KIOSK_STATE_FILE"
          fi
        fi

        # --- Origin check: the kiosk should always be on localhost ---
        # Defense in depth. The SPA never sets location.href off-origin
        # and the two external iframes use sandbox="allow-scripts
        # allow-same-origin" (no allow-top-navigation), but if the top
        # frame ever wanders, snap it back via CDP and only escalate to
        # a service restart if snap-back keeps failing.
        if [ -f "$KIOSK_ORIGIN_STATE_FILE" ]; then
          ORIGIN_FAILURES=$(cat "$KIOSK_ORIGIN_STATE_FILE")
        else
          ORIGIN_FAILURES=0
        fi

        case "$KIOSK_URL" in
          http://localhost*|http://127.0.0.1*)
            if [ "$ORIGIN_FAILURES" -gt 0 ]; then
              echo "$(date): Kiosk back on-origin (was $ORIGIN_FAILURES off-origin ticks)"
            fi
            echo "0" > "$KIOSK_ORIGIN_STATE_FILE"
            ;;
          *)
            ORIGIN_FAILURES=$((ORIGIN_FAILURES + 1))
            echo "$ORIGIN_FAILURES" > "$KIOSK_ORIGIN_STATE_FILE"
            echo "$(date): Kiosk off-origin: '$KIOSK_URL' (attempt $ORIGIN_FAILURES/$KIOSK_ORIGIN_FAILURE_THRESHOLD)"
            echo '{"id":2,"method":"Page.navigate","params":{"url":"http://localhost:8080"}}' \
              | timeout 5 ${pkgs.websocat}/bin/websocat --one-message -n "$KIOSK_WS" >/dev/null 2>&1 || true
            if [ "$ORIGIN_FAILURES" -ge "$KIOSK_ORIGIN_FAILURE_THRESHOLD" ]; then
              echo "$(date): WATCHDOG TRIGGERED - snap-back failed $ORIGIN_FAILURES times, restarting cogsworth-kiosk.service"
              systemctl reset-failed cogsworth-kiosk.service || true
              systemctl restart cogsworth-kiosk.service
              echo "0" > "$KIOSK_ORIGIN_STATE_FILE"
            fi
            ;;
        esac
      else
        # Browser process not answering CDP, count as a kiosk failure.
        KIOSK_FAILURES=$((KIOSK_FAILURES + 1))
        echo "$KIOSK_FAILURES" > "$KIOSK_STATE_FILE"
        echo "$(date): Kiosk CDP endpoint unavailable (attempt $KIOSK_FAILURES/$KIOSK_FAILURE_THRESHOLD)"
        if [ "$KIOSK_FAILURES" -ge "$KIOSK_FAILURE_THRESHOLD" ]; then
          echo "$(date): WATCHDOG TRIGGERED - Restarting cogsworth-kiosk.service"
          systemctl reset-failed cogsworth-kiosk.service || true
          systemctl restart cogsworth-kiosk.service
          echo "0" > "$KIOSK_STATE_FILE"
        fi
      fi
    '';
  };

  # Timer to run watchdog every 30 seconds
  systemd.timers.cogsworth-watchdog = {
    description = "Cogsworth health check watchdog timer";
    wantedBy = [ "timers.target" ];

    timerConfig = {
      OnBootSec = "2min"; # Start 2 minutes after boot (let cogsworth stabilize)
      OnUnitActiveSec = "30s"; # Run every 30 seconds
      AccuracySec = "5s"; # Allow 5 second timing flexibility
    };
  };

  # Photo screensaver and voice state directories. The backend pulls images from
  # Immich (cogsworth-immich-env above); nothing processes them locally.
  systemd.tmpfiles.rules = [
    "d /var/lib/cogsworth/photos 0755 cogsworth cogsworth - -"
    "d /var/lib/cogsworth/photos/display 0755 cogsworth cogsworth - -"
    "d /var/lib/cogsworth/voice 0755 cogsworth cogsworth - -"
  ];

  services.openssh = {
    # Pin the host key (prevent NixOS from regenerating)
    hostKeys = [
      {
        path = "/etc/ssh/ssh_host_ed25519_key";
        type = "ed25519";
      }
    ];
  };

  # Minimal system packages
  environment.systemPackages = with pkgs; [
    neovim
    htop
    sqlite # CLI database debugging
    presence-debug # SEN0557 sensor debug tool
    libraspberrypi # Raspberry Pi userland tools (vcgencmd, etc.)
    alsa-utils # ALSA utilities (aplay, arecord, amixer, etc.)
    i2c-tools
    python3
    (writeShellScriptBin "edit-pi-config" ''
      set -euo pipefail

      FIRMWARE_DEV="/dev/disk/by-label/FIRMWARE"
      MOUNT_POINT="/mnt"
      CONFIG_FILE="$MOUNT_POINT/config.txt"

      if [[ ! -e "$FIRMWARE_DEV" ]]; then
        echo "Error: FIRMWARE partition not found at $FIRMWARE_DEV"
        exit 1
      fi

      if mountpoint -q "$MOUNT_POINT"; then
        echo "Error: $MOUNT_POINT is already mounted"
        exit 1
      fi

      cleanup() {
        if mountpoint -q "$MOUNT_POINT"; then
          echo "Unmounting $MOUNT_POINT..."
          sudo umount "$MOUNT_POINT"
        fi
      }
      trap cleanup EXIT

      echo "Mounting FIRMWARE partition..."
      sudo mount "$FIRMWARE_DEV" "$MOUNT_POINT"

      echo "Opening $CONFIG_FILE for editing..."
      sudo nvim "$CONFIG_FILE"

      echo "Done."
    '')
  ];

  # Monitoring stack - send metrics and logs to tiger
  systemFoundry.monitoringStack = {
    enable = true;

    nodeExporter = {
      enable = true;
      # The AP's side (unpoller) shows only that it dropped the client. wifi
      # adds cogsworth's own retry, tx-failed and beacon-loss counters.
      enabledCollectors = [
        "systemd"
        "wifi"
      ];
    };

    vmagent = {
      enable = true;
      remoteWriteUrl = "https://metrics.tiger.infra.ondy.org/api/v1/write";
      basicAuth = {
        username = "monitoring";
        passwordFile = config.sops.secrets.monitoring_password.path;
      };
      scrapeConfigs = [
        {
          job_name = "node";
          static_configs = [
            {
              targets = [ "127.0.0.1:9100" ];
              labels = {
                host = "cogsworth";
              };
            }
          ];
        }
        # Under /api/ because the app serves index.html for every other
        # path, so a bare /metrics returns the SPA with a 200. 60s rather
        # than the 15s default: every value moves on a sync interval, and
        # a scrape costs two SQLite reads on an SD card.
        {
          job_name = "cogsworth";
          metrics_path = "/api/metrics";
          scrape_interval = "60s";
          scrape_timeout = "10s";
          static_configs = [
            {
              targets = [ "127.0.0.1:8080" ];
              labels = {
                host = "cogsworth";
              };
            }
          ];
          # The app names each scheduler task in a `job` label, which collides
          # with the scrape's own and arrives as `exported_job`. Move it to
          # `task` so rules can select on it by name.
          metric_relabel_configs = [
            {
              source_labels = [ "exported_job" ];
              regex = "(.+)";
              target_label = "task";
              replacement = "$1";
            }
            {
              regex = "exported_job";
              action = "labeldrop";
            }
          ];
        }
      ];
    };

    alloy = {
      enable = true;
      lokiUrl = "https://loki.tiger.infra.ondy.org/loki/api/v1/push";
      basicAuth = {
        username = "monitoring";
        passwordFile = config.sops.secrets.monitoring_password.path;
      };
      extraLabels = {
        host = "cogsworth";
      };
    };
  };

  # SD card wear reduction - minimize writes to extend card lifespan
  # Logs stored in RAM (acceptable since alloy forwards to Loki)
  # /tmp and /var/log in RAM, journal capped, zram swap. Sizes live in the
  # module; cogsworth is its only consumer.
  systemFoundry.sdCardOptimization.enable = true;

  system.stateVersion = "25.05";
}
