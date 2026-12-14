#!/usr/bin/env -S uv run --quiet --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pyserial", "hidapi"]
# ///
"""Drive an Openterface Mini-KVM from this Mac.

  openterface.py info                       CH9329 status: is the target enumerating the KVM's keyboard?
  openterface.py snap [PATH]                save one HDMI frame (default shot.png), print its md5
  openterface.py keys KEY [KEY ...]         tap keys on the target; KEY = enter, f11, down, a, 7,
                                            ctrl+alt+del, shift+tab, ... (see KEYS below)
  openterface.py tap-for SECONDS KEY        tap KEY every 0.5 s for SECONDS (e.g. del / f11 through POST)
  openterface.py type-secret                type ONE line read from stdin, then Enter; never echoes it
  openterface.py mouse X Y [--click]        absolute move (and left click); X,Y in 0..1 of the
                                            target's whole input space (see SKILL.md on multi-monitor)
  openterface.py usb {status|host|target}   where the switchable USB-A port is connected

Environment: OPENTERFACE_SERIAL (default: the only /dev/cu.usbserial-*),
OPENTERFACE_VIDEO (avfoundation device name, default "Openterface"). `snap` needs ffmpeg on PATH.
"""
import glob
import hashlib
import os
import subprocess
import sys
import time

# ---------------------------------------------------------------- CH9329 (keyboard / mouse)
# Frame: 57 AB 00 CMD LEN DATA... SUM, SUM = low byte of the sum of all previous bytes.
CMD_GET_INFO, CMD_KEYBOARD, CMD_MOUSE_ABS = 0x01, 0x02, 0x04

MODS = {"ctrl": 0x01, "shift": 0x02, "alt": 0x04, "gui": 0x08, "cmd": 0x08, "super": 0x08}
KEYS = {"enter": 0x28, "esc": 0x29, "bksp": 0x2A, "tab": 0x2B, "space": 0x2C,
        "right": 0x4F, "left": 0x50, "down": 0x51, "up": 0x52, "del": 0x4C, "ins": 0x49,
        "pgup": 0x4B, "pgdn": 0x4E, "home": 0x4A, "end": 0x4D, "none": 0x00}
KEYS.update({f"f{i}": 0x39 + i for i in range(1, 13)})
for i, c in enumerate("abcdefghijklmnopqrstuvwxyz"):
    KEYS[c] = 0x04 + i
for i, c in enumerate("1234567890"):
    KEYS[c] = 0x1E + i

# US layout, for type-secret: char -> (usage, shift?)
US = {}
for i, c in enumerate("abcdefghijklmnopqrstuvwxyz"):
    US[c], US[c.upper()] = (0x04 + i, False), (0x04 + i, True)
for i, c in enumerate("1234567890"):
    US[c] = (0x1E + i, False)
for i, c in enumerate("!@#$%^&*()"):
    US[c] = (0x1E + i, True)
for plain, shifted, code in [(" ", None, 0x2C), ("-", "_", 0x2D), ("=", "+", 0x2E), ("[", "{", 0x2F),
                             ("]", "}", 0x30), ("\\", "|", 0x31), (";", ":", 0x33), ("'", '"', 0x34),
                             ("`", "~", 0x35), (",", "<", 0x36), (".", ">", 0x37), ("/", "?", 0x38)]:
    US[plain] = (code, False)
    if shifted:
        US[shifted] = (code, True)


def frame(cmd, data=b""):
    f = bytes([0x57, 0xAB, 0x00, cmd, len(data)]) + bytes(data)
    return f + bytes([sum(f) & 0xFF])


def serial_port():
    import serial
    path = os.environ.get("OPENTERFACE_SERIAL")
    if not path:
        ports = glob.glob("/dev/cu.usbserial-*")
        if len(ports) != 1:
            sys.exit(f"set OPENTERFACE_SERIAL; found {ports or 'no'} /dev/cu.usbserial-* ports")
        path = ports[0]
    return serial.Serial(path, 115200, timeout=0.5)


def key_report(s, mods, code, hold=0.06, gap=0.06):
    s.write(frame(CMD_KEYBOARD, bytes([mods, 0, code, 0, 0, 0, 0, 0])))
    time.sleep(hold)
    s.write(frame(CMD_KEYBOARD, bytes(8)))
    time.sleep(gap)


def parse_key(spec):
    *mods, key = spec.lower().split("+")
    try:
        return sum(MODS[m] for m in mods), KEYS[key]
    except KeyError as e:
        sys.exit(f"unknown key or modifier {e} in {spec!r}")


def cmd_info():
    with serial_port() as s:
        s.reset_input_buffer()
        s.write(frame(CMD_GET_INFO))
        time.sleep(0.1)
        r = s.read(64)
    if r[:4] != b"\x57\xab\x00\x81":
        sys.exit(f"no/odd reply: {r.hex(' ') or '(none)'}")
    d = r[5:]
    print(f"CH9329 v0x{d[0]:02x}; target USB enumerated: {bool(d[1])}; "
          f"locks num={bool(d[2] & 1)} caps={bool(d[2] & 2)} scroll={bool(d[2] & 4)}")


def cmd_keys(specs):
    parsed = [parse_key(k) for k in specs]
    with serial_port() as s:
        for mods, code in parsed:
            key_report(s, mods, code, gap=0.25)


def cmd_tap_for(seconds, spec):
    mods, code = parse_key(spec)
    end = time.time() + float(seconds)
    with serial_port() as s:
        while time.time() < end:
            key_report(s, mods, code, gap=0.4)


def cmd_type_secret():
    secret = sys.stdin.readline().rstrip("\n")
    if sys.stdin.read(1):
        sys.exit("refusing: more than one line on stdin")
    if not secret or any(ch not in US for ch in secret):
        sys.exit("refusing: empty input, or a character with no US key mapping")
    with serial_port() as s:
        for ch in secret:
            code, shift = US[ch]
            key_report(s, MODS["shift"] if shift else 0, code, hold=0.03, gap=0.03)
        key_report(s, 0, KEYS["enter"], hold=0.03, gap=0.03)
    del secret
    print("typed one line and pressed Enter")


def cmd_mouse(x, y, click):
    x, y = float(x), float(y)
    if not (0 <= x <= 1 and 0 <= y <= 1):
        sys.exit("X and Y are fractions 0..1 of the target's whole input space")
    X, Y = round(x * 4095), round(y * 4095)

    def report(buttons):
        s.write(frame(CMD_MOUSE_ABS, bytes([0x02, buttons, X & 0xFF, X >> 8, Y & 0xFF, Y >> 8, 0])))
        time.sleep(0.1)

    with serial_port() as s:
        report(0)
        if click:
            report(1)
            report(0)


# ---------------------------------------------------------------- HDMI capture
def cmd_snap(path="shot.png"):
    dev = os.environ.get("OPENTERFACE_VIDEO", "Openterface")
    # Skip the first frames: the device hands out a stale buffer right after opening.
    subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "avfoundation",
                    "-framerate", "30", "-video_size", "1920x1080", "-pixel_format", "uyvy422", "-i", f"{dev}:none",
                    "-vf", r"select=gte(n\,20)", "-frames:v", "1", "-y", path], check=True)
    with open(path, "rb") as f:
        print(f"{path} {hashlib.md5(f.read()).hexdigest()}")


# ---------------------------------------------------------------- switchable USB port (MS2109)
# The mux is MS2109 XDATA register 0xDF01 ("SPDIFOUT"), reached with HID feature reports on
# 534D:2109. Mirrors Openterface_QT video/videohid_register.cpp setSpdifout() and
# video/videohidchip.cpp Ms2109Chip::read4Byte()/write4Byte(). 0xDF00 bit0 only *reports*
# the physical slider; the official app copies it into 0xDF01, so without the app the
# slider does nothing.
MS2109 = (0x534D, 0x2109)
REG_GPIO0, REG_SPDIFOUT, REG_FW = 0xDF00, 0xDF01, (0xCBDC, 0xCBDD, 0xCBDE, 0xCBDF)


def _rd(dev, addr):
    dev.send_feature_report([0x00, 0xB5, addr >> 8, addr & 0xFF, 0, 0, 0, 0, 0])
    time.sleep(0.005)
    r = dev.get_feature_report(0x00, 9)
    if len(r) < 5 or r[1] != 0xB5 or r[2] != addr >> 8 or r[3] != addr & 0xFF:
        raise IOError(f"bad read reply for 0x{addr:04X}: {bytes(r).hex(' ')}")
    return r[4]


def _wr_switch(dev, val):
    # The only register this tool ever writes.
    dev.send_feature_report([0x00, 0xB6, REG_SPDIFOUT >> 8, REG_SPDIFOUT & 0xFF, val & 0xFF, 0, 0, 0, 0])


def cmd_usb(action):
    if action not in ("status", "host", "target"):
        sys.exit("usb {status|host|target}")
    import hid
    dev = hid.device()
    dev.open(*MS2109)
    try:
        fw = "".join(f"{_rd(dev, a):02d}" for a in REG_FW)
        bit = 0x10 if fw == "00000000" or fw < "24081309" else 0x01
        slider, spdif = _rd(dev, REG_GPIO0), _rd(dev, REG_SPDIFOUT)
        if action != "status":
            new = (spdif & 0xEE) | (bit if action == "target" else 0)
            _wr_switch(dev, new)
            time.sleep(0.02)
            spdif = _rd(dev, REG_SPDIFOUT)
            if spdif != new:
                sys.exit(f"verify failed: wrote 0x{new:02X}, read back 0x{spdif:02X}")
    finally:
        dev.close()
    print(f"usb={'target' if spdif & bit else 'host'} (0xDF01=0x{spdif:02X}, bit 0x{bit:02X}; "
          f"slider says {'target' if slider & 1 else 'host'}; fw {fw})")


def main(argv):
    if not argv or argv[0] in ("-h", "--help"):
        sys.exit(__doc__)
    cmd, args = argv[0], argv[1:]
    if cmd == "info":
        cmd_info()
    elif cmd == "snap":
        cmd_snap(*args[:1])
    elif cmd == "keys" and args:
        cmd_keys(args)
    elif cmd == "tap-for" and len(args) == 2:
        cmd_tap_for(*args)
    elif cmd == "type-secret":
        cmd_type_secret()
    elif cmd == "mouse" and len(args) >= 2:
        cmd_mouse(args[0], args[1], "--click" in args[2:])
    elif cmd == "usb" and len(args) == 1:
        cmd_usb(args[0])
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
