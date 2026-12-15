# Sunshine, the game-stream host for Moonlight. Sets nothing unless a machine
# turns it on with `znd4.sunshine.enable = true;`.
#
# Sunshine runs as a systemd user service in the desktop session (never as
# root). Its pairing state and web UI login live in ~/.config/sunshine.
{
  config,
  lib,
  pkgs,
  username,
  ...
}:
let
  inherit (lib)
    mkEnableOption
    mkIf
    mkMerge
    mkOption
    optionalString
    types
    ;
  cfg = config.znd4.sunshine;

  kscreen-doctor = "${pkgs.kdePackages.libkscreen}/bin/kscreen-doctor";
  # KDE powers the screen off when idle, and a powered-off output has no
  # image for KMS capture ("Is a display connected and turned on?").
  screenOn = pkgs.writeShellScript "sunshine-screen-on" ''
    ${kscreen-doctor} --dpms on >/dev/null 2>&1 || true
    sleep 2
  '';
  # Run before each stream. JSON with no single quotes, so it can sit in a
  # single-quoted shell string below.
  prepCmd = builtins.toJSON [
    {
      do = "${screenOn}";
      undo = "";
    }
  ];

  # Sunshine's KMS capture takes only an index into the connected outputs
  # (cards in order, then connector id), and that index moves when another
  # output comes or goes. Work it out from sysfs at each start.
  start = pkgs.writeShellScript "sunshine-start" ''
    args=()
    ${optionalString cfg.wakeScreen ''
      ${screenOn}
      args+=('global_prep_cmd=${prepCmd}')
    ''}
    want=${lib.escapeShellArg (if cfg.monitor == null then "" else cfg.monitor)}
    if [ -n "$want" ]; then
      idx=0
      found=
      for card in $(ls -d /sys/class/drm/card[0-9]* | grep -E '/card[0-9]+$' | sort -V); do
        for c in $(for d in "$card"-*; do
                     [ "$(cat "$d/status" 2>/dev/null)" = connected ] || continue
                     echo "$(cat "$d/connector_id") $d"
                   done | sort -n | cut -d' ' -f2); do
          case "''${c##*/}" in
            card*-"$want") found=1; break 2 ;;
          esac
          idx=$((idx + 1))
        done
      done
      if [ -n "$found" ]; then
        echo "sunshine: $want is KMS monitor $idx"
        args+=("output_name=$idx")
      else
        echo "sunshine: $want not connected; using Sunshine's default monitor"
      fi
    fi
    exec ${config.security.wrapperDir}/sunshine "''${args[@]}"
  '';
in
{
  options.znd4.sunshine = {
    enable = mkEnableOption "Sunshine, streaming this machine's desktop to Moonlight";

    monitor = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "DP-5";
      description = ''
        DRM connector name of the monitor to stream (as in
        /sys/class/drm/card*-<name>). Sunshine restarts when monitors come or
        go, so it keeps following this one. Null: Sunshine's default, the
        first connected output.
      '';
    };

    cuda = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Build Sunshine with CUDA, for NVIDIA GPUs. Without it NVENC can't load
        libcuda (the capability wrapper makes the loader ignore
        LD_LIBRARY_PATH) and Sunshine falls back to software x264. Not in the
        binary cache: it compiles locally.
      '';
    };

    wakeScreen = mkOption {
      type = types.bool;
      default = config.services.desktopManager.plasma6.enable;
      defaultText = lib.literalExpression "config.services.desktopManager.plasma6.enable";
      description = ''
        Turn the screen on (kscreen-doctor --dpms on) when Sunshine starts and
        before each stream, so KMS capture has an image after KDE's idle
        screen-off.
      '';
    };
  };

  config = mkIf cfg.enable (mkMerge [
    {
      services.sunshine = {
        enable = true;
        autoStart = true;
        # KMS capture, the only capture this Sunshine has on Plasma Wayland,
        # needs CAP_SYS_ADMIN on the binary's wrapper. Apps it launches
        # don't inherit it.
        capSysAdmin = true;
        openFirewall = true;
      };

      networking.firewall = {
        allowedTCPPorts = [
          47984
          47989
          47990
          48010
        ];
        allowedUDPPortRanges = [
          {
            from = 47998;
            to = 48000;
          }
          {
            from = 8000;
            to = 8010;
          }
        ];
      };

      systemd.user.services.sunshine.serviceConfig.ExecStart = lib.mkForce start;

      # Sunshine emulates DualSense pads through uhid. uaccess (the seat
      # user's access) is applied in 73-seat-late.rules, so the tag must be
      # set in a file sorted before it; extraRules lands in 99-local.rules,
      # too late. Load uhid at boot so the node is a real device.
      boot.kernelModules = [ "uhid" ];
      services.udev.packages = [
        (pkgs.writeTextDir "lib/udev/rules.d/70-sunshine-uhid.rules" ''
          KERNEL=="uhid", SUBSYSTEM=="misc", OPTIONS+="static_node=uhid", TAG+="uaccess"
        '')
      ];
    }

    (mkIf cfg.cuda {
      services.sunshine.package = pkgs.sunshine.override {
        cudaSupport = true;
        inherit (pkgs) cudaPackages;
      };
    })

    (mkIf (cfg.monitor != null) {
      # A monitor came or went: restart Sunshine so it finds `monitor` again.
      services.udev.extraRules = ''
        ACTION=="change", SUBSYSTEM=="drm", ENV{HOTPLUG}=="1", RUN+="${pkgs.systemd}/bin/systemctl --no-block --machine=${username}@.host --user try-restart sunshine.service"
      '';
    })
  ]);
}
