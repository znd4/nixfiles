# Install NixOS on the desktop

NixOS goes on the desktop's **second** disk. Nobara stays on the first disk
until NixOS works; pick it from the firmware boot menu.

The root is LUKS2 + btrfs (`nixos/disko/luks-btrfs.nix`). The passphrase is
typed at boot, over SSH into the initrd. The machine wakes from a magic packet.
Both modules come from znd4/homelab (`nixosModules.remoteUnlock`,
`nixosModules.wakeOnLan`); their VM tests run in that repo's CI.

The commands run on the Mac, from the root of this repository, unless a step
says otherwise.

## Set the firmware

In the firmware setup of the desktop:

1. Enable Wake-on-LAN. The name differs per board: "Wake on LAN",
   "Power On By PCI-E", or "Resume by PCI-E device".
2. Disable "ErP" / "EuP" / "Deep Sleep". These cut power to the NIC when the
   machine is off, so it cannot wake.
3. Set "Restore on AC power loss" to "Power On". A smart plug can then
   power-cycle the machine if WoL stops working.
4. Make sure that USB boot is enabled.

## Boot the installer

Use the homelab installer ISO. It accepts the homelab admin key for `root`, and
the 1Password SSH agent offers that key.

1. Download the `homelab-installer-iso` artifact from the latest znd4/homelab
   CI run:

   ```sh
   gh run download -R znd4/homelab -n homelab-installer-iso -D /tmp/iso
   ```

2. Write it to a USB stick. With the Openterface Mini-KVM, use a stick in its
   switchable USB port: switch the port to the Mac, write, then switch it to
   the desktop.

   WARNING: `dd` overwrites the device that you give it. Find the stick with
   `diskutil list` first.

   ```sh
   sudo dd if=/tmp/iso/homelab-installer.iso of=/dev/rdiskN bs=4m
   ```

3. Boot the desktop from the stick (firmware boot menu).
4. Log in: `ssh root@nixos-installer.local`

## Get the hardware facts

On the installer:

1. Find the NixOS disk. Record its `/dev/disk/by-id/...` path.

   WARNING: the install erases this disk. It must be the empty second disk,
   not the Nobara disk. Check the size and model, and that `lsblk -f` shows no
   Nobara partitions on it.

   ```sh
   lsblk -o NAME,SIZE,MODEL,FSTYPE,LABEL
   ls -l /dev/disk/by-id/
   ```

2. Find the MAC address of the onboard ethernet port:

   ```sh
   ip -br link
   ```

Put both values in `nixos/machines/desktop.nix` (`disk` and `mac`, marked
`TODO(hardware)`).

The install writes the hardware report itself (see [Install](#install)).

## Make the keys

1. Make a temporary directory. `nixos-anywhere` copies everything below
   `$tmp/files` to the root of the new system.

   ```sh
   tmp=$(mktemp -d)
   install -d -m700 "$tmp/files/etc/secrets/initrd"
   ```

2. Make the initrd SSH host key in 1Password. The initrd, with this key, is
   on the unencrypted boot partition. Never use the real host key for it.

   ```sh
   op item create --category "SSH Key" --ssh-generate-key ed25519 \
     --vault Private --title "desktop initrd key" >/dev/null
   k="$tmp/files/etc/secrets/initrd/ssh_host_ed25519_key"
   op read "op://Private/desktop initrd key/private key?ssh-format=openssh" > "$k"
   op read "op://Private/desktop initrd key/public key" > "$k.pub"
   chmod 600 "$k"
   ```

3. Write the LUKS passphrase to a file. Make a 1Password item for it first,
   for example "desktop LUKS". The file must not end with a newline: a
   newline becomes part of the passphrase.

   ```sh
   op read "op://Private/desktop LUKS/password" | tr -d '\n' > "$tmp/luks.key"
   ```

## Install

WARNING: this erases the disk in `nixos/machines/desktop.nix`.

```sh
nix run nixpkgs#nixos-anywhere -- \
  --flake .#desktop \
  --generate-hardware-config nixos-facter nixos/machines/desktop-facter.json \
  --disk-encryption-keys /tmp/disk.key "$tmp/luks.key" \
  --extra-files "$tmp/files" \
  --build-on remote \
  root@nixos-installer.local
rm -rf "$tmp"
git add nixos/machines/desktop-facter.json
```

With `--build-on remote` the desktop builds the system, so the Mac needs no
Linux builder. The facter report adds the NIC driver to the initrd, which the
unlock prompt needs.

## Unlock the disk

The initrd has no mDNS. Use the IP address of the desktop (DHCP; reserve it in
the router).

1. Add this to `~/.ssh/config`. The alias keeps the initrd key apart from the
   host key in `known_hosts`.

   ```
   Host desktop-unlock
     HostName <desktop IP>
     Port 2222
     User root
     HostKeyAlias desktop-initrd
     RequestTTY yes
   ```

2. Connect and type the passphrase: `ssh desktop-unlock`

The connection closes when the passphrase is correct, and the boot continues.
If SSH does not come up, the same prompt is on the local console (or the KVM).

## Check Wake-on-LAN

1. On the desktop, check that the NIC is armed. Both must show `g`:

   ```sh
   systemctl status wol-check
   ethtool <iface> | grep Wake-on
   ```

2. Power it off: `sudo systemctl poweroff`
3. Wait until it is fully off, then from the Mac:

   ```sh
   nix run nixpkgs#wakeonlan -- <mac>
   ```

4. Unlock it as in [Unlock the disk](#unlock-the-disk).

If it does not wake, check the firmware settings first. Some Realtek NICs
(`r8169`) lose the setting at shutdown; the fix for those is driver-specific.
