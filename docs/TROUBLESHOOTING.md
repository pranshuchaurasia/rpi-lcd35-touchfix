# Troubleshooting

Start with the report, which changes nothing:

```bash
bash scripts/diagnose.sh
```

Then find your symptom below.

---

## Screen is still white after install + reboot

| Check | How | Fix |
|---|---|---|
| Overlay actually enabled | `diagnose.sh` → `lcd35-touchfix overlay enabled` | Re-run `sudo bash scripts/install.sh`; make sure the block is at the **end** of `config.txt`, after any `[pi4]`/`[cm4]` sections. That's what the `[all]` line is for. |
| Another LCD overlay still active | `diagnose.sh` → `conflicting LCD overlays` | Comment it out (`piscreen`, `waveshare35a`, `tft35a`, `mhs35`, `ads7846` …) |
| KMS enabled | `diagnose.sh` → `KMS (vc4-kms-v3d) enabled` | Restore `dtoverlay=vc4-kms-v3d` |
| Driver bound | `diagnose.sh` → `ili9486 DRM driver bound`, `card*-SPI-1: connected, enabled` | If `spi0.0` has no driver, check the board is fully seated on the header, aligned from pin 1 |
| Panel type | Board says (B), (C), IPS, "4inch", or uses an ILI9488 / ST7796 chip | Different controller: this overlay won't work. Check the vendor wiki for the chip. |
| Wrong reset polarity (rare) | Driver bound but panel stays white | Try `reset-gpios = <&gpio 25 1>;` in the `.dts`, rebuild, reinstall |
| Glitchy / partial picture | — | Lower the clock: `--params "speed=8000000"` |

A white screen that turns black (or shows the desktop) for a moment at boot,
then goes white again, usually means another overlay or a vendor script is
reinitialising the panel. Look for leftovers in `config.txt`, `cmdline.txt`
(`fbcon=map:10` from LCD-show) and `/etc/rc.local`.

## Desktop is on the LCD, but touch does nothing

1. Is the controller working at all?
   ```bash
   bash scripts/diagnose.sh --watch-touch 10    # press the screen while it runs
   ```
   - **Lines appear** → the hardware is fine, so the problem is the desktop mapping. Go to step 2.
   - **Nothing appears**, and `touch interrupts since boot` doesn't increase when
     you press → PENIRQ isn't arriving. Check the board is seated properly
     (GPIO17 = pin 11), and that no other overlay or program uses GPIO17 or SPI0 CE1.
   - Interrupts increase but no lines appear → presses are being dropped as too light
     or noisy. Press **firmly** (resistive panel), or relax the filter:
     `--params "xohms=60,debounce_tol=50"`.
2. Check `~/.config/labwc/rc.xml` has the `<touch deviceName="ADS7846 Touchscreen" …/>`
   line, and that `mapToOutput` matches the output name shown by `wlr-randr`
   (usually `SPI-1`). Run `python3 scripts/calibrate.py` to fix both.
3. Your user must be in the `input` group for `calibrate.py`
   (`sudo usermod -aG input $USER`, then log in again). The desktop doesn't need this.

## Taps need several tries / menu or apps appear much later / clock lags

This is almost always the **0.007 Hz refresh rate**, not touch. Check:

```bash
bash scripts/diagnose.sh | grep -E "refresh|kanshi"
```

If it shows `0.007000 Hz`, run `bash scripts/fix-refresh.sh` as the desktop user.
If it was fixed before but is back after a reboot, make sure `kanshi` is
running and that `~/.config/kanshi/config` still contains the
`lcd35-touchfix refresh` block. The desktop's *Screen Configuration* tool can
overwrite it; just run `fix-refresh.sh` again.

## Taps on the top bar or a window's X button often do nothing

The calibration probably maps that edge slightly *off* the screen. Run
`python3 scripts/calibrate.py` again (default `--margin 0.03`). To confirm,
use `diagnose.sh --watch-touch 10` and the matrix in `rc.xml`: a top-bar tap
should map to y ≥ 0.

## Dragging a window stops halfway / one tap acts like two

The touch is reading "pen up" in the middle of a press, usually because
lighter pressure while sliding is being rejected. Check that the defaults are
live (`diagnose.sh`: `ti,pressure-max 400`, `ti,x-plate-ohms 60`). If it still
happens, relax further: `--params "pmax=500"` or `--params "xohms=50"`.

## Touch works but lands in the wrong place

- Run `python3 scripts/calibrate.py` again. Press **right at** the corners,
  firmly, and in the order asked.
- If the reported corner error is large (> 25 px), the corners were probably
  pressed in the wrong order.
- After changing `rotation`, or anything about the touch axes, you **must**
  recalibrate.
- If you can only press about 3% in from the edges (thick bezel), use `--margin 0.03`.

## Touch is jumpy, jittery, or clicks on its own

Tune in small steps, one at a time, then reboot:

| Try | Parameter (default) |
|---|---|
| stricter agreement | `debounce_tol=30` (40) |
| more agreeing readings | `debounce_rep=3` (2) |
| longer settle | `settle=300` (150) |
| ignore light touches | `xohms=100` (60) or `pmax=300` (400). Too strict breaks drags. |
| slower touch bus | `ts_speed=100000` (200000). 50000 is too slow: taps get lost. |

```bash
sudo bash scripts/install.sh --params "debounce_tol=30,settle=300"
sudo reboot
```

Change one thing at a time, and check that taps and drags still register as
single presses (`diagnose.sh --watch-touch 15`).

Confirm the live values after reboot: `diagnose.sh` lists them under
*Touch controller (live device tree)*. If `ti,settle-delay-usec` shows
`(not set)`, the overlay in use is not this one.

Hardware causes to rule out: a weak power supply (use 5 V/3 A for a Pi 4),
the screen not fully seated on the header, a bent or loose touch ribbon on the
panel, and a cracked touch film.

## Touch is laggy or misses taps

First rule out the refresh rate (see the top of this page). If touch itself
is the problem, you've filtered too hard. Go the other way: `debounce_tol=50`,
`debounce_rep=1`, `settle=100`, `ts_speed=500000`, `pmax=500`.

## Picture is upside down / rotated

`sudo bash scripts/install.sh --params "rotation=180"` (or 90 / 270), reboot,
then run `calibrate.py` again.

## VNC / remote desktop

- **wayvnc shows a tiny 480×320 desktop.** It mirrors the LCD, which is
  expected. Zoom in your VNC viewer.
- **MobaXterm's VNC says "Connection lost due to error 96258"** (or another
  security error). wayvnc on Raspberry Pi OS only offers encrypted logins
  (VeNCrypt / RSA-AES), which MobaXterm's built-in viewer doesn't support. Use
  **RealVNC Viewer** or **TigerVNC Viewer** and log in with the Pi user's username
  and password.
- More in [HEADLESS-ACCESS.md](HEADLESS-ACCESS.md).

## I ran the vendor LCD-show script before

It usually leaves behind:

- `config.txt` replaced by its own copy: restore from its backup or a fresh
  image's `config.txt`, then run `install.sh`
- `cmdline.txt` with `fbcon=map:10` …: remove those additions
- `/etc/X11/xorg.conf.d/99-calibration.conf`, `99-fbturbo.conf`,
  `/usr/share/X11/xorg.conf.d/99-fbdev.conf`, `45-evdev.conf`: delete these if
  you use the Wayland desktop
- `/etc/rc.local` changes: review them

When in doubt, re-flash the SD card and install this repo on a clean system.

## Collecting info for a bug report

```bash
bash scripts/diagnose.sh > diag.txt 2>&1
journalctl -k -b > kernel.txt
```

Attach both, plus a photo of the back of the display board.
