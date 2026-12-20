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
  pkgs,
  inputs,
  username,
  modulesPath,
  outputs,
  ...
}:
let
  # Read from the machine (under Nobara) on 2026-12-13.
  # Samsung 980 PRO 1TB (nvme1n1). It held an abandoned Nobara 43 install
  # (8 GB used, last used 2025-12-01). Nobara and the games stay on the
  # 990 EVO Plus 2TB (nvme0n1).
  disk = "/dev/disk/by-path/pci-0000:02:00.0-nvme-1";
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

  # Accounts. The daily account (${username}: desktop, browser, games, Sunshine)
  # has no admin rights, so an unlocked session can't become root. Admin work
  # goes through `admin` (sudo with its password) or root over SSH with the
  # deploy key. Every SSH key lives in 1Password on the Mac, never here.
  users.mutableUsers = false;
  users.users.${username} = {
    extraGroups = lib.mkForce [
      "networkmanager"
      "input"
      "uinput"
      "video"
      "audio"
    ];
    # 1Password: "desktop login password" (the lock screen). Off the repo,
    # like the admin hash below.
    hashedPasswordFile = "/etc/secrets/${username}-password.hash";
    openssh.authorizedKeys.keys = [ outputs.defaultKeys."desktop.local" ];
    # Start this account's systemd user services at boot and keep them running
    # when no session is open: the Rex server (home-manager/programs/rex.nix)
    # must stay reachable from the Macs over ssh.
    linger = true;
  };
  # The LUKS passphrase is the gate at boot; after the unlock the daily
  # session starts by itself, so a remote wake can go straight to Sunshine.
  services.displayManager.autoLogin = {
    enable = true;
    user = username;
  };
  # KDE Plasma, as on the Nobara install this replaces.
  services.desktopManager.plasma6.enable = true;
  services.displayManager.defaultSession = "plasma";
  # Two GPUs: the RTX 4080 drives the monitors, the Intel iGPU's HDMI goes to
  # the KVM. Left to choose, KWin renders on the iGPU and its copy to the
  # NVIDIA outputs fails (GL_FRAMEBUFFER_INCOMPLETE_*), freezing the main
  # screen. Name the cards by PCI address (cardN can swap between boots; the
  # by-path names hold ':' which KWIN_DRM_DEVICES uses as its separator) and
  # put NVIDIA first so it is KWin's primary GPU.
  services.udev.extraRules = ''
    KERNEL=="card[0-9]*", SUBSYSTEM=="drm", KERNELS=="0000:01:00.0", SYMLINK+="dri/gpu-nvidia"
    KERNEL=="card[0-9]*", SUBSYSTEM=="drm", KERNELS=="0000:00:02.0", SYMLINK+="dri/gpu-intel"
  '';
  environment.sessionVariables.KWIN_DRM_DEVICES = "/dev/dri/gpu-nvidia:/dev/dri/gpu-intel";

  # Sunshine (modules/sunshine.nix) streams the LG on the RTX 4080 to
  # Moonlight; the other NVIDIA output (HDMI-A-5) is the KVM's capture input.
  # Web UI login: 1Password item "desktop sunshine web UI".
  znd4.sunshine = {
    enable = true;
    monitor = "DP-5";
    cuda = true;
  };

  users.users.admin = {
    isNormalUser = true;
    description = "Administration (sudo)";
    extraGroups = [ "wheel" ];
    # 1Password: "desktop admin password". The hash is kept off the public
    # repo; it is installed with the system (nixos-anywhere --extra-files).
    hashedPasswordFile = "/etc/secrets/admin-password.hash";
    openssh.authorizedKeys.keys = [ outputs.defaultKeys."desktop.local" ];
  };
  # 1Password: "desktop root deploy key" (for nixos-rebuild --target-host).
  # Ed25519 until 1Password supports ssh-mldsa44-ed25519 (planned 2027).
  users.users.root.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEKC+9EJS68mk/jPb5WfZt7i1Mo0TNDFyy0cbfe5ApZ2 desktop root deploy key"
  ];
  security.sudo.wheelNeedsPassword = true;

  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "prohibit-password";
      AllowUsers = [
        username
        "admin"
        "root"
      ];
      # Post-quantum hybrid key exchange only (OpenSSH 10 default; pinned so
      # that a client can't fall back to classical-only).
      KexAlgorithms = [
        "mlkem768x25519-sha256"
        "sntrup761x25519-sha512"
        "sntrup761x25519-sha512@openssh.com"
      ];
    };
  };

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
