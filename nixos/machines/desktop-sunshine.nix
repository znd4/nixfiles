# Sunshine on the desktop: what this machine needs on top of the shared
# modules/sunshine.nix (enable, KMS capability, firewall).
#
# Sunshine runs as a systemd user service in ${username}'s Plasma session.
# Pairing state and the web UI login live in ~/.config/sunshine (the login is
# the 1Password item "desktop sunshine web UI").
{
  config,
  lib,
  pkgs,
  username,
  ...
}:
let
  # The monitor to stream: the LG UltraFine on the RTX 4080. The other NVIDIA
  # output (HDMI-A-5) is the KVM's 1080p capture input.
  monitor = "DP-5";
  kscreen-doctor = "${pkgs.kdePackages.libkscreen}/bin/kscreen-doctor";
  # KDE powers the screen off when idle, and a powered-off output has no
  # image for KMS capture ("Is a display connected and turned on?"). Turn it
  # on before probing at start and before each stream.
  screenOn = pkgs.writeShellScript "sunshine-screen-on" ''
    ${kscreen-doctor} --dpms on >/dev/null 2>&1 || true
    sleep 2
  '';
  prepCmd = builtins.toJSON [
    {
      do = "${screenOn}";
      undo = "";
    }
  ];
in
{
  # Built with CUDA, so NVENC takes frames straight from the 4080. Without it
  # Sunshine can't load libcuda (its capability wrapper makes the loader
  # ignore LD_LIBRARY_PATH) and falls back to software x264. The CUDA build
  # bakes in /run/opengl-driver/lib.
  services.sunshine.package = pkgs.sunshine.override {
    cudaSupport = true;
    inherit (pkgs) cudaPackages;
  };

  # Sunshine's KMS capture takes only an index into the connected outputs
  # (cards in order, then connector id), and the index moves when the KVM
  # comes or goes. Work it out from sysfs at each start; the udev rule below
  # restarts Sunshine on any monitor hotplug so it is worked out again.
  systemd.user.services.sunshine.serviceConfig.ExecStart = lib.mkForce (
    pkgs.writeShellScript "sunshine-start" ''
      ${screenOn}
      want=${monitor}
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
      prep='${prepCmd}'
      if [ -n "$found" ]; then
        echo "sunshine: $want is KMS monitor $idx"
        exec ${config.security.wrapperDir}/sunshine output_name=$idx "global_prep_cmd=$prep"
      fi
      echo "sunshine: $want not connected; using Sunshine's default monitor"
      exec ${config.security.wrapperDir}/sunshine "global_prep_cmd=$prep"
    ''
  );

  services.udev.extraRules = ''
    # A monitor came or went: Sunshine recomputes which index the LG has.
    ACTION=="change", SUBSYSTEM=="drm", ENV{HOTPLUG}=="1", RUN+="${pkgs.systemd}/bin/systemctl --no-block --machine=${username}@.host --user try-restart sunshine.service"
  '';

  # Sunshine emulates DualSense pads through uhid; give it to the seat user.
  # uaccess is applied in 73-seat-late.rules, so the tag must be set in a
  # file sorted before it (extraRules lands in 99-local.rules, too late).
  # uhid is loaded at boot (boot.kernelModules in desktop.nix) so the node
  # is a real device.
  services.udev.packages = [
    (pkgs.writeTextDir "lib/udev/rules.d/70-sunshine-uhid.rules" ''
      KERNEL=="uhid", SUBSYSTEM=="misc", OPTIONS+="static_node=uhid", TAG+="uaccess"
    '')
  ];
}
