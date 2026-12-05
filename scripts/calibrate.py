#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""
calibrate.py - touch calibration for ADS7846/XPT2046 screens under labwc.

Run as the desktop user (NOT with sudo), from a terminal (SSH is fine):

    python3 scripts/calibrate.py

You will be asked to press the four corners of the screen one at a time.
The script reads the raw touch coordinates straight from the kernel
(/dev/input/eventX), fits a 2D affine transform with least squares, and
writes it as a libinput calibration matrix into ~/.config/labwc/rc.xml:

    <libinput>
      <device category="ADS7846 Touchscreen">
        <calibrationMatrix>a b c d e f</calibrationMatrix>
      </device>
    </libinput>

It also makes sure a <touch deviceName=... mapToOutput=... /> entry exists
so touches go to the LCD output, then tells labwc to reload (SIGHUP).

Because the fit is a full affine transform, it handles any combination of
swapped axes, inverted axes, rotation and edge offsets in one step.
Raw evdev coordinates are read before libinput applies any matrix, so you
can re-run calibration at any time without resetting the old one first.

Options:
    --device NAME     input device name   (default: "ADS7846 Touchscreen")
    --output NAME     labwc output name   (default: auto, first SPI-* output)
    --width/--height  screen size in px, only used to report the error
                      (default: auto from wlr-randr, else 480x320)
    --margin F        how far inside the corners you press, as a fraction
                      of the screen (default 0.03). People naturally press
                      a little inside the corners; with 0.0 taps on the top
                      bar / window close buttons can map slightly OFF the
                      screen and are silently dropped.
    --dry-run         measure and print the matrix, do not write rc.xml
    --selftest        run the maths on built-in sample data and exit
    --timeout S       seconds to wait for each press (default 30)
    --rc PATH         labwc config file (default ~/.config/labwc/rc.xml)
"""

import argparse
import fcntl
import glob
import os
import re
import select
import shutil
import signal
import struct
import subprocess
import sys
import time
import xml.etree.ElementTree as ET

EV_FMT = "llHHi"
EV_SIZE = struct.calcsize(EV_FMT)
EV_SYN, EV_KEY, EV_ABS = 0, 1, 3
ABS_X, ABS_Y = 0, 1
BTN_TOUCH = 330
LABWC_NS = "http://openbox.org/3.4/rc"

CORNERS = [
    ("TOP-LEFT", 0.0, 0.0),
    ("TOP-RIGHT", 1.0, 0.0),
    ("BOTTOM-RIGHT", 1.0, 1.0),
    ("BOTTOM-LEFT", 0.0, 1.0),
]

# Raw taps measured on a Waveshare-style 3.5" (A) panel with this overlay
# (x, y in 0..4095), corners in CORNERS order. Used by --selftest.
SELFTEST_RAW = [(390, 3600), (3866, 3630), (3760, 420), (370, 365)]


# ------------------------------------------------------------------ input
def find_event_device(name):
    """Return /dev/input/eventN for the input device called `name`."""
    try:
        with open("/proc/bus/input/devices") as f:
            blocks = f.read().split("\n\n")
    except OSError as e:
        sys.exit(f"Cannot read /proc/bus/input/devices: {e}")
    for block in blocks:
        m = re.search(r'^N: Name="(.*)"$', block, re.M)
        if m and m.group(1) == name:
            h = re.search(r"^H: Handlers=.*\b(event\d+)\b", block, re.M)
            if h:
                return "/dev/input/" + h.group(1)
    return None


def abs_range(fd, code):
    """EVIOCGABS: return (min, max) for an absolute axis."""
    buf = bytearray(24)
    fcntl.ioctl(fd, 0x80184540 + code, buf)
    _value, mn, mx, _fuzz, _flat, _res = struct.unpack("6i", buf)
    return mn, mx


def drain(fd):
    """Discard any queued events."""
    while select.select([fd], [], [], 0)[0]:
        os.read(fd, EV_SIZE * 64)


def read_press(fd, timeout):
    """
    Wait for one press-and-release and return the median (x, y) of the
    samples while pressed, or None on timeout.
    """
    deadline = time.time() + timeout
    x = y = None
    down = False
    xs, ys = [], []
    while True:
        remaining = deadline - time.time()
        if remaining <= 0:
            return None
        r, _, _ = select.select([fd], [], [], remaining)
        if not r:
            return None
        data = os.read(fd, EV_SIZE * 64)
        for off in range(0, len(data) - EV_SIZE + 1, EV_SIZE):
            _s, _us, typ, code, val = struct.unpack_from(EV_FMT, data, off)
            if typ == EV_ABS and code == ABS_X:
                x = val
            elif typ == EV_ABS and code == ABS_Y:
                y = val
            elif typ == EV_KEY and code == BTN_TOUCH:
                if val == 1:
                    down, xs, ys = True, [], []
                elif down:
                    down = False
                    if len(xs) >= 3:
                        xs.sort()
                        ys.sort()
                        return xs[len(xs) // 2], ys[len(ys) // 2], len(xs)
                    print("   (too short - press a bit longer)")
            elif typ == EV_SYN and down and x is not None and y is not None:
                xs.append(x)
                ys.append(y)


# ------------------------------------------------------------------ maths
def solve3(m, v):
    """Solve a 3x3 linear system m * p = v (Gaussian elimination)."""
    a = [row[:] + [v[i]] for i, row in enumerate(m)]
    for col in range(3):
        piv = max(range(col, 3), key=lambda r: abs(a[r][col]))
        if abs(a[piv][col]) < 1e-12:
            raise ValueError("singular system - presses not spread out")
        a[col], a[piv] = a[piv], a[col]
        for r in range(3):
            if r != col:
                f = a[r][col] / a[col][col]
                for c in range(col, 4):
                    a[r][c] -= f * a[col][c]
    return [a[i][3] / a[i][i] for i in range(3)]


def fit_affine(raw_norm, targets):
    """
    Least-squares fit of  u = a*x + b*y + c,  v = d*x + e*y + f
    raw_norm: [(x, y)] in 0..1, targets: [(u, v)] in 0..1
    Returns [a, b, c, d, e, f].
    """
    m = [[0.0] * 3 for _ in range(3)]
    bu = [0.0] * 3
    bv = [0.0] * 3
    for (x, y), (u, v) in zip(raw_norm, targets):
        row = (x, y, 1.0)
        for i in range(3):
            for j in range(3):
                m[i][j] += row[i] * row[j]
            bu[i] += row[i] * u
            bv[i] += row[i] * v
    return solve3(m, bu) + solve3(m, bv)


def apply(mat, x, y):
    a, b, c, d, e, f = mat
    return a * x + b * y + c, d * x + e * y + f


def targets_for(margin):
    return [(margin + (1 - 2 * margin) * u, margin + (1 - 2 * margin) * v)
            for _n, u, v in CORNERS]


def report(mat, raw_norm, targets, width, height):
    print("\nCalibration matrix (labwc / libinput):")
    print("   " + " ".join(f"{v:.4f}" for v in mat))
    worst = 0.0
    for (name, _u, _v), (x, y), (tu, tv) in zip(CORNERS, raw_norm, targets):
        px, py = apply(mat, x, y)
        err = ((px - tu) * width) ** 2 + ((py - tv) * height) ** 2
        err = err ** 0.5
        worst = max(worst, err)
        print(f"   {name:<12} -> ({px * width:6.1f}, {py * height:6.1f}) px,"
              f" error {err:4.1f} px")
    print(f"   worst-case corner error: {worst:.1f} px")
    if worst > 25:
        print("   WARNING: large error - corners may have been pressed in the"
              " wrong order or too far from the edges. Consider re-running.")
    return worst


# --------------------------------------------------------------- labwc xml
def detect_output():
    """(name, width, height) of the first SPI-* output from wlr-randr,
    or (None, None, None)."""
    none = (None, None, None)
    if not shutil.which("wlr-randr"):
        return none
    env = dict(os.environ)
    rt = env.setdefault("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")
    if "WAYLAND_DISPLAY" not in env:
        socks = sorted(glob.glob(os.path.join(rt, "wayland-[0-9]")))
        if socks:
            env["WAYLAND_DISPLAY"] = os.path.basename(socks[0])
    try:
        out = subprocess.run(["wlr-randr"], env=env, capture_output=True,
                             text=True, timeout=5).stdout
    except (OSError, subprocess.SubprocessError):
        return none
    name = None
    for line in out.splitlines():
        if line and not line[0].isspace():
            if name:            # next output started without a current mode
                break
            cand = line.split()[0]
            name = cand if cand.startswith("SPI") else None
        elif name and "current" in line:
            m = re.search(r"(\d+)x(\d+) px", line)
            if m:
                return name, int(m.group(1)), int(m.group(2))
    return (name, None, None) if name else none


def write_rc_xml(path, device, output, mat):
    ET.register_namespace("", LABWC_NS)
    if os.path.exists(path):
        tree = ET.parse(path)
        root = tree.getroot()
    else:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        root = ET.Element(f"{{{LABWC_NS}}}openbox_config")
        tree = ET.ElementTree(root)

    ns = root.tag[1:root.tag.index("}")] if root.tag.startswith("{") else ""
    q = (lambda t: f"{{{ns}}}{t}") if ns else (lambda t: t)

    # <touch deviceName=... mapToOutput=... mouseEmulation="yes"/>
    touch = None
    for t in root.findall(q("touch")):
        if t.get("deviceName") == device:
            touch = t
            break
    if touch is None:
        touch = ET.SubElement(root, q("touch"))
        touch.set("deviceName", device)
        touch.set("mouseEmulation", "yes")
    if output:
        touch.set("mapToOutput", output)

    # <libinput><device category=device><calibrationMatrix>
    libinput = root.find(q("libinput"))
    if libinput is None:
        libinput = ET.SubElement(root, q("libinput"))
    dev = None
    for d in libinput.findall(q("device")):
        if d.get("category") == device:
            dev = d
            break
    if dev is None:
        dev = ET.SubElement(libinput, q("device"))
        dev.set("category", device)
    cm = dev.find(q("calibrationMatrix"))
    if cm is None:
        cm = ET.SubElement(dev, q("calibrationMatrix"))
    cm.text = " ".join(f"{v:.4f}" for v in mat)

    if hasattr(ET, "indent"):
        ET.indent(tree, space="\t")
    if os.path.exists(path):
        backup = f"{path}.bak-{time.strftime('%Y%m%d-%H%M%S')}"
        shutil.copy2(path, backup)
        print(f"Backup of previous config: {backup}")
    tree.write(path, encoding="utf-8", xml_declaration=True)
    with open(path, "a") as f:
        f.write("\n")
    print(f"Wrote {path}")


def reload_labwc():
    try:
        pids = subprocess.run(["pgrep", "-u", str(os.getuid()), "-x", "labwc"],
                              capture_output=True, text=True).stdout.split()
    except OSError:
        pids = []
    if not pids:
        print("labwc is not running for this user - the new calibration will"
              " apply the next time the desktop starts.")
        return False
    for pid in pids:
        os.kill(int(pid), signal.SIGHUP)
    print(f"labwc reloaded (pid {', '.join(pids)})")
    return True


# ------------------------------------------------------------------- main
def selftest():
    raw_norm = [(x / 4095, y / 4095) for x, y in SELFTEST_RAW]
    targets = targets_for(0.0)
    mat = fit_affine(raw_norm, targets)
    worst = report(mat, raw_norm, targets, 480, 320)
    a, b, c, d, e, f = mat
    ok = (a > 1.0 and abs(b) < 0.05 and abs(d) < 0.05 and e < -1.0
          and worst < 10)
    # also check a synthetic swapped+inverted case is recovered exactly
    swapped = [(1 - v, u) for u, v in targets]            # rotate 90 deg
    mat2 = fit_affine(swapped, targets)
    for (x, y), (tu, tv) in zip(swapped, targets):
        px, py = apply(mat2, x, y)
        ok = ok and abs(px - tu) < 1e-9 and abs(py - tv) < 1e-9
    print("\nSELFTEST", "PASSED" if ok else "FAILED")
    return 0 if ok else 1


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--device", default="ADS7846 Touchscreen")
    ap.add_argument("--output", default=None)
    ap.add_argument("--width", type=int, default=None)
    ap.add_argument("--height", type=int, default=None)
    ap.add_argument("--margin", type=float, default=0.03)
    ap.add_argument("--timeout", type=float, default=30.0)
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--selftest", action="store_true")
    ap.add_argument("--rc", default=os.path.expanduser("~/.config/labwc/rc.xml"))
    args = ap.parse_args()

    if args.selftest:
        return selftest()

    if os.geteuid() == 0:
        sys.exit("Do not run this with sudo: it must write the desktop user's"
                 " ~/.config/labwc/rc.xml. Run it as that user.")
    if not 0.0 <= args.margin < 0.4:
        sys.exit("--margin must be between 0.0 and 0.4")

    dev_path = find_event_device(args.device)
    if not dev_path:
        sys.exit(f'Input device "{args.device}" not found. Is the overlay'
                 " installed and the Pi rebooted? (see scripts/diagnose.sh)")
    try:
        fd = os.open(dev_path, os.O_RDONLY | os.O_NONBLOCK)
    except PermissionError:
        sys.exit(f"No permission to read {dev_path}. Add your user to the"
                 " 'input' group:  sudo usermod -aG input $USER  (then log in again)")

    (xmin, xmax), (ymin, ymax) = abs_range(fd, ABS_X), abs_range(fd, ABS_Y)
    print(f"Touch device: {args.device} ({dev_path}),"
          f" X {xmin}..{xmax}, Y {ymin}..{ymax}")

    det_name, det_w, det_h = detect_output()
    output = args.output or det_name
    width = args.width or det_w or 480
    height = args.height or det_h or 320
    if output:
        print(f"Display output: {output} ({width}x{height})")
    else:
        print("Display output: not detected (touch-to-output mapping left as is)")

    print("\nPress each corner FIRMLY (fingernail or stylus) and hold ~1 s,"
          "\nas close to the very corner of the visible picture as you can.")
    raw = []
    for name, _u, _v in CORNERS:
        drain(fd)
        while True:
            print(f"\n-> Press the {name} corner now ...", flush=True)
            res = read_press(fd, args.timeout)
            if res is None:
                sys.exit("Timed out waiting for a press. Nothing was changed.")
            x, y, n = res
            print(f"   got raw x={x} y={y} ({n} samples)")
            if raw and min(abs(x - px) + abs(y - py) for px, py in raw) < 400:
                print("   That is very close to a previous corner - try again.")
                continue
            raw.append((x, y))
            break
        time.sleep(0.3)

    raw_norm = [((x - xmin) / (xmax - xmin), (y - ymin) / (ymax - ymin))
                for x, y in raw]
    targets = targets_for(args.margin)
    try:
        mat = fit_affine(raw_norm, targets)
    except ValueError as e:
        sys.exit(f"Calibration failed: {e}")
    report(mat, raw_norm, targets, width, height)
    os.close(fd)

    if args.dry_run:
        print("\n--dry-run: rc.xml not modified.")
        return 0

    print()
    write_rc_xml(args.rc, args.device, output, mat)
    reload_labwc()
    print("\nNow tap a few desktop icons / drag across the screen to check."
          "\nIf it is off, simply run this script again.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
