---
name: openterface
description: Drive a computer through the Openterface Mini-KVM plugged into this Mac — see its screen (HDMI capture), press keys, click, type a secret (LUKS passphrase, login) without echoing it, get into BIOS/UEFI setup or a boot menu, and move the KVM's switchable USB-A port (e.g. an installer stick) between this Mac and the target. Use it whenever a task needs hands on a physical machine that has no SSH yet or is in firmware, a bootloader, a LUKS prompt or a login screen — BIOS updates, OS installs, unlocking disks, rebooting into setup — or when the user mentions the Openterface, the mini KVM, "the KVM", or the KVM's USB switch, even if they don't name this skill.
---

# Openterface Mini-KVM

The KVM gives this Mac three things on the target: an HDMI capture (a UVC camera named
`Openterface`), a USB keyboard + absolute mouse (a CH9329 chip behind
`/dev/cu.usbserial-*`), and a USB-A port that can be switched between the Mac and the target.
Everything goes through one self-contained script:

```sh
S=~/.claude/skills/openterface/scripts/openterface.py    # uv runs it with its own deps
$S info                          # is the target enumerating the KVM keyboard? (cheap health check)
nix shell nixpkgs#ffmpeg -c $S snap shot.png   # one frame + its md5; then Read the png
$S keys down down                # tap keys; modifiers: ctrl+alt+del, shift+tab
$S tap-for 45 del                # hammer a key through POST
op read "op://Vault/Item/password" | $S type-secret   # types one line + Enter, never echoes
$S mouse 0.197 0.516 --click     # absolute, fractions of the whole input space
$S usb status | host | target    # the switchable USB-A port
```

Run one command per step and look at the screen between steps. Read the PNG (crop or resize
with `magick` to keep it small) — the md5 alone only tells you whether the picture changed.

## Seeing the screen: frames can lie

- **The capture freezes on the last good frame when the HDMI signal goes away.** A frame that
  hasn't changed is not proof the target is idle: the OS may have moved its output to another
  connector. Compare md5s across a few snaps, and treat "identical after an action that should
  change something" as *no signal*, not as *nothing happened*. A moving mouse cursor proves the
  frame is live.
- **Which connector the KVM sees matters.** With a discrete GPU, firmware usually draws only on
  the GPU, so the BIOS is invisible on the motherboard HDMI. On MSI boards, setting
  *Initiate Graphic Adapter = IGD* (plus the iGPU's HDMI cabled to the KVM) makes firmware and
  boot menus visible; once the OS loads its GPU driver, output may move back to the main monitor
  and the KVM shows a frozen or secondary screen. Some screens (e.g. MSI M-Flash) always use
  the GPU. When you go blind, ask the user what their monitor shows rather than guessing.

## Pressing keys safely in firmware

Firmware menus have destructive items one arrow-press away (Secure Erase, load defaults, flash).

- Batch arrow keys if you like, but **snap and check the highlight before every Enter**, and
  before every value change. Esc backs out of almost everything.
- Before saving, read the F10 "save changes" dialog: it lists every pending change — a free
  diff to compare with what you meant to do.
- Repeatedly interrupting POST (several Ctrl+Alt+Del in a row) can make MSI boards report
  "previous overclock settings failed" and load defaults, which silently reverts settings like
  IGD. One reboot per attempt.

**Getting into setup or a boot menu.** Best: from a running Linux,
`sudo systemctl reboot --firmware-setup`. From the KVM: `keys ctrl+alt+del` then
`tap-for 45 del` (setup) or `tap-for 40 f11` (MSI boot menu). A graphical login greeter
usually ignores Ctrl+Alt+Del — use its Restart button with the mouse instead (below). The boot
menu lists devices present at POST; a stick that arrived later needs another reboot.

## Mouse on multi-monitor targets

Coordinates are fractions of the target's *whole* input space, which spans every connected
display — so on a two-monitor target, the KVM's screen is only part of it and pixel positions
from the capture don't map 1:1. Calibrate before you click anything that matters: move to a few
x values (e.g. 0.05, 0.3, 0.6), snap after each, and see where the cursor lands on the captured
screen; derive the scale, move to the target, **snap to confirm the hover highlight**, then
click. If the cursor never shows up, that position is on a display the KVM can't see.

## Typing secrets

`type-secret` reads exactly one line from stdin, refuses multi-line input, empty input or
characters without a US-layout key, types it, presses Enter, and prints nothing about it.

- The secret must be the command's *only* stdin, piped straight from the secret store. Don't
  combine it with other input: in zsh, `cmd | x < file` (MULTIOS) concatenates both streams,
  which once printed a password into an error message. No heredocs, no files, no echo.
- Typing into the wrong field (a login form instead of a LUKS prompt, a BIOS field) leaks the
  secret onto the screen or into the wrong system, so confirm on a fresh snap that the
  intended prompt has focus — or, if the screen is invisible, have the user confirm.
- A wrong attempt may count toward a lockout (LUKS slot timeouts, faillock). Don't "test" with
  dummy values.
- If the secret store needs the user's approval (Touch ID) and they're away, the read times out
  and nothing is typed. Ask them to be ready first.

## The switchable USB-A port

The mux is register 0xDF01 of the MS2109 capture chip, written with HID feature reports
(`usb host|target`, verified by reading it back). **The physical slider only reports its
position**: the official Openterface app polls it and copies it into 0xDF01, so with the app
closed, flipping the slider does nothing. Use the script.

- Verify on the Mac side: `ioreg -p IOUSB -w0` shows the device (e.g. ` SanDisk 3.2Gen1`) under
  the KVM's `USB2.0 HUB` when it's on the host; it vanishes within ~1 s after `usb target`.
- **Switching yanks the device from whichever side has it.** Don't switch a stick away from a
  target that may be booting from it, and eject it on the Mac before `usb target`.
- The port runs at USB 2 speed through the KVM's hub (~25 MB/s writes): fine for an installer.
- Writing an image on the Mac: `diskutil list external physical` to find it — check size and
  name, it is about to be wiped — then
  `diskutil unmountDisk /dev/diskN && sudo dd if=IMG of=/dev/rdiskN bs=4m status=progress && sync && diskutil eject /dev/diskN`.
  The user runs that (sudo). Afterwards macOS says the disk "is not readable": click **Ignore**,
  never Initialize.

Hardware caveats (only the first is tested): CH9329 serial chip `1A86:7523` + MS2109 capture
`534D:2109`, firmware ≥ 24081309 → bit 0x01 (older firmware: 0x10; the script picks it).
Boards with a CH32V208 serial chip (`1A86:FE0C`) switch with a serial command
(`57 AB 00 17 05 00 00 00 00 00|01`) instead — untested, and never send it to a CH9329. The
script only ever writes 0xDF01; never write other MS2109 registers (EEPROM/firmware live there).
If the official app is running, it can overwrite 0xDF01 to match the slider.

Sources: Openterface_QT `video/ms2109.h`, `video/videohidchip.cpp`,
`video/videohid_register.cpp` (`setSpdifout`), `ui/mainwindow.cpp`; Openterface_MacOS
`HIDManager.swift`.

## Housekeeping

- Close nothing you didn't open; the script opens the serial port / HID device per command and
  releases it, so the official app can run alongside between commands (but not during one).
- Keep the Mac awake for long unattended steps (`caffeinate -dims -t 14400` in the background).
