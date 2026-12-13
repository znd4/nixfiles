# The desktop: MSI PRO Z790-A WIFI (MS-7E07), i5-13600K, onboard Intel I225-V
# ethernet (igc). NixOS is on its own disk, the second one; Nobara stays on the
# first until this one is proven (pick it from the firmware's boot menu).
#
# Root is LUKS2 + btrfs (disko). At boot the initrd waits for the passphrase,
# at the console or over SSH:
#   ssh -t -p 2222 root@desktop.local
# It also wakes from a magic packet when off:
#   wakeonlan <homelab.wakeOnLan.macAddress>
#
# Install and the hardware facts below: docs/desktop-install.md.
{
  config,
  lib,
  inputs,
  username,
  modulesPath,
  outputs,
  ...
}:
let
  # TODO(hardware): read these from the machine booted into the installer.
  #   disk:  ls -l /dev/disk/by-id/   (the empty disk, NOT the Nobara one)
  #   mac:   ip -br link              (the onboard ethernet port)
  disk = "/dev/disk/by-id/TODO-second-disk";
  # Onboard Intel I225-V (igc), read from the machine on 2026-12-13.
  mac = "04:7c:16:78:f9:0a";
  facterReport = ./desktop-facter.json;
in
{
  imports = [
    (modulesPath + "/installer/scan/not-detected.nix")
    inputs.disko.nixosModules.disko
    (import ../disko/luks-btrfs.nix { device = disk; })
    inputs.homelab.nixosModules.remoteUnlock
    inputs.homelab.nixosModules.wakeOnLan
  ];

  programs.mosh.enable = true;
  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      AllowUsers = [ username ];
    };
  };
  users.users.${username}.openssh.authorizedKeys.keys = [ outputs.defaultKeys."desktop.local" ];

  # Hardware detection: nixos-anywhere writes the report at install time
  # (--generate-hardware-config nixos-facter). It also adds the NIC driver to
  # the initrd for the unlock prompt.
  hardware.facter.reportPath = lib.mkIf (builtins.pathExists facterReport) facterReport;

  homelab.remoteUnlock = {
    enable = true;
    # The same keys as the normal sshd.
    authorizedKeys = config.users.users.${username}.openssh.authorizedKeys.keys;
    # Only until the facter report exists: common onboard NICs. A module is
    # loaded only if its hardware is present.
    kernelModules = lib.mkIf (!builtins.pathExists facterReport) [
      "r8169"
      "igc"
      "igb"
      "e1000e"
    ];
  };

  homelab.wakeOnLan = {
    enable = true;
    macAddress = mac;
  };

  boot.initrd.availableKernelModules = [
    "xhci_pci"
    "ahci"
    "nvme"
    "usb_storage"
    "usbhid"
    "sd_mod"
  ];
  boot.kernelModules = [ "kvm-intel" ];

  networking.useDHCP = lib.mkDefault true;

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  hardware.cpu.intel.updateMicrocode = lib.mkDefault config.hardware.enableRedistributableFirmware;
}
