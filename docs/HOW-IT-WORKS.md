# How it works

This document explains the whole chain from the boot firmware to a tap
on the desktop, and why every line in the overlay is there.

```
config.txt                     kernel                           desktop
─────────────                  ───────────────────────────      ─────────────────────────
dtparam=spi=on        ──►  spi0 controller enabled
dtoverlay=            ──►  spi0.0  "waveshare,rpi-lcd-35"  ──►  ili9486 (DRM)  ──►  output SPI-1 ──► labwc draws desktop
  lcd35-touchfix           spi0.1  "ti,ads7846"            ──►  ads7846 (input) ──► /dev/input/eventN
                                                                                       │ raw x/y 0..4095
                                                                   libinput ◄──────────┘
                                                                   + calibrationMatrix (rc.xml)
                                                                   + mapToOutput SPI-1
                                                                       │
                                                                   labwc: touch → pointer/click (mouseEmulation)
```

## 1. Why the screen was white

These panels have a backlight wired straight to power. With no driver, the
ILI9486 controller is never initialised, so it shows the backlight through an
empty panel: solid white. White is **not** a hardware fault. It means "no driver".

## 2. Display: DRM `ili9486`, not `fbtft`

Two kernel drivers can talk to an ILI9486:

| | `fbtft` (`fb_ili9486`) | DRM `ili9486` (tiny DRM / MIPI-DBI) |
|---|---|---|
| Interface | old `/dev/fbN` framebuffer | KMS/DRM, appears as a real display output |
| Wayland (labwc) | **cannot use it** | works like any monitor (`SPI-1`) |
| Status | staging, deprecated | maintained, upstream |
| Used by | vendor LCD-show scripts | this repo; stock `piscreen,drm` |

The DRM driver binds to `compatible = "waveshare,rpi-lcd-35"` (its init
sequence for Waveshare-type boards with a 16-bit shift register in front of the
controller). It needs:

- `dc-gpios` (GPIO24): data/command select
- `reset-gpios` (GPIO25): panel reset. Flag `0` matches the stock `piscreen,drm`
  overlay, which is known to work. Don't change it to active-low (`1`)
  without testing.
- `spi-max-frequency = 16 MHz`. The panels usually handle more, but 16 MHz is
  reliable and fast enough for a 480×320 desktop.

Because it's a DRM device, everything that captures the desktop (wayvnc,
Raspberry Pi Connect screen sharing, screenshots) sees the LCD picture. When no
HDMI monitor is attached, the LCD is the only output.

### The 0.007 Hz trap

Like other tiny DRM panels, the driver describes its one mode with a
placeholder pixel clock of 1 kHz (`DRM_SIMPLE_MODE`):

```
mode: "480x320": 0 1 480 480 480 480 320 320 320 320 0x48 0x0
                    ^ clock = 1 kHz  ->  1000 / (480*320) = 0.0065 Hz
```

The kernel doesn't care: the driver uses no vblank timer and flushes each
frame over SPI as soon as it's committed. But labwc/wlroots read the mode's
refresh rate (0.007 Hz, about one frame every 143 s) and pace client frame
callbacks by it. The visible result on the test system: the taskbar clock was
3 minutes behind, the menu opened about a minute after the tap, and a "File
Manager" tooltip stayed on screen. That's why it seemed taps needed several tries.

`drm_crtc_helper_mode_valid_fixed()` only checks the resolution of a mode, so
`wlr-randr --output SPI-1 --custom-mode 480x320@60Hz` is accepted. Measured
with the SPI byte counters (`/sys/bus/spi/devices/spi0.0/statistics/bytes`),
the panel now redraws while you touch it. `scripts/fix-refresh.sh` saves this
as a kanshi profile so it survives reboots.

The panel's real update rate is limited by the SPI bus: 480×320×16 bit =
300 KiB per full frame, so about 6–7 full frames per second at 16 MHz (partial
updates are faster).

## 3. Touch: ADS7846 / XPT2046

The XPT2046 is a clone of TI's ADS7846. The kernel `ads7846` driver:

1. waits for **PENIRQ** (GPIO17, falling edge) when you press,
2. then polls over SPI (CE1), reading **Y, X, Z1, Z2** for each sample,
3. computes the touch resistance **Rt** from X, Z1, Z2 and `x-plate-ohms`
   (higher Rt means a lighter press),
4. reports `ABS_X`, `ABS_Y`, `ABS_PRESSURE`, `BTN_TOUCH` on `/dev/input/eventN`.

### Why touch was jumpy

A resistive panel is a voltage divider read through long, unshielded header
traces. Readings are noisy, and worst at the edges of a touch: while the finger
lands or lifts, the contact resistance is high and the voltages haven't settled.
Without filtering, those bad samples go straight to the desktop and the pointer
jumps.

### The filtering pipeline (in order)

| Stage | Property | Value | Effect |
|---|---|---|---|
| Bus speed | `spi-max-frequency` | 200 kHz | Fast enough for ~25–40 accepted samples/s while pressed |
| Settle | `ti,settle-delay-usec` | 150 µs | Waits for the analog input to settle before each conversion |
| Debounce | `ti,debounce-tol` | 40 | Two readings "agree" if they differ by ≤ 40 of 4096 (≈ 5 px) |
| | `ti,debounce-rep` | 2 | A coordinate is accepted after 2 more agreeing readings (3 in total) |
| | `ti,debounce-max` | 10 | Give up after 10 reads; the **whole sample is dropped** rather than reported wrong |
| Pressure gate | `ti,x-plate-ohms` / `ti,pressure-max` | 60 / 400 | Samples with Rt > 400 (too light a press) are dropped |
| Lift-off check | `ti,penirq-recheck-delay-usecs` | 100 µs | After sampling, re-checks that the pen is still down; if not, the sample is discarded, which removes the "jump on release" |

### How the values were tuned (measurements on the test panel)

Raw `/dev/input/eventN` events were recorded while tapping and dragging
(`diagnose.sh --watch-touch` prints the same kind of data):

| Settings | 10 normal taps arrived as | Samples per tap | Window drag |
|---|---|---|---|
| Waveshare-like: 50 kHz, xohms 100, pmax 255, tol 30, rep 3 | **29 presses**, mostly 8–60 ms long | **1** | n/a |
| 200 kHz, xohms 60, pmax 255, tol 40, rep 2 | 12 presses | 6–21 | broke into 0.6–0.9 s pieces, sparse samples |
| **200 kHz, xohms 60, pmax 400, tol 40, rep 2** (default) | one press per tap | 4–16 | **one continuous 1.6–1.7 s press**, 129–281 px |

Two effects explain this:

- At 50 kHz the full filter (settle + debounce on four channels) produced
  only ~30 samples per second, so a quick tap yielded a single sample, or none.
- The ABS_PRESSURE the driver reports is `pressure-max − Rt`. On this panel,
  sliding a finger gave Rt ≈ 100–200 (×xohms/60), close to or above 255 with the
  old values, so drag samples were dropped until the driver saw a "pen up".
  With `pmax=400` there is a comfortable margin.

**Gotcha (found while building this):** the settle-delay property is spelled
`ti,settle-delay-usec`, **without** a trailing `s`, while the re-check one is
`ti,penirq-recheck-delay-usecs`, **with** an `s`. Device tree ignores unknown
properties silently, so a typo simply disables the feature.
`scripts/diagnose.sh` warns if it finds the misspelt version.

The other values were checked against the property names compiled into the
running `ads7846.ko` and read back from `/proc/device-tree` after boot.

### Axis swap

`touchscreen-swapped-x-y` is kept from the stock `piscreen` overlay, so the
kernel reports X/Y in roughly the screen's landscape orientation. What's left
(an inverted Y axis, and the touch layer being slightly larger than the visible
picture) is corrected in software by the calibration matrix. Changing
the swap would invalidate a saved calibration, so re-run `calibrate.py` if you
change it.

## 4. Calibration matrix

libinput applies a 3×3 matrix to **normalised** absolute coordinates
(0..1 on both axes):

```
[x']   [a b c] [x]
[y'] = [d e f] [y]
[1 ]   [0 0 1] [1]
```

`calibrate.py`:

1. reads raw `ABS_X/ABS_Y` straight from `/dev/input/eventN` (before
   libinput, so an existing matrix doesn't interfere),
2. takes the **median** of all samples during each corner press,
3. normalises by the axis range reported by `EVIOCGABS` (0..4095),
4. solves two 3-parameter least-squares problems (one for x', one for y')
   mapping the four measured points to targets 3 % inside the corners
   ((0.03,0.03) … (0.97,0.97); `--margin`). People press slightly inside
   the corners. Mapping those presses to exactly 0/1 pushes the real edge
   *outside* the screen, and a top-bar tap then lands at y = −1 px, which
   labwc ignores. This was measured: with margin 0, three of the first six
   top-bar taps landed at −1.7, −1.4 and −0.5 px.
5. writes `a b c d e f` into `<calibrationMatrix>` for the device, keeping
   all your other `rc.xml` settings, and sends `SIGHUP` to labwc to reload.

Example result on the test panel (`1.1357 0.0010 -0.0857 0.0102 -1.1951 1.0838`,
margin 0.03, worst corner error 1.8 px): X is stretched by about 14 % and shifted
(the touch layer is larger than the picture), and Y is flipped (`e < 0`) and shifted.

`<touch deviceName="ADS7846 Touchscreen" mapToOutput="SPI-1" mouseEmulation="yes"/>`
ties the touch device to the LCD output (important when an HDMI monitor is
also connected), and turns touches into pointer events so that every
application reacts to taps.

## 5. Why `spidev` is disabled

`dtparam=spi=on` creates two generic `spidev` devices on CE0 and CE1. The
overlay disables them so the LCD and touch drivers can claim those chip selects.
This means nothing else can use SPI0 CE0/CE1 while the LCD is installed.

## 6. What `install.sh` changes

- `/boot/firmware/overlays/lcd35-touchfix.dtbo`: new file
- `/boot/firmware/config.txt`:
  - backup to `config.txt.bak-lcd35-touchfix-<timestamp>`
  - other LCD overlays commented out with the prefix `#lcd35-touchfix-disabled: `
    (uninstall restores these)
  - a stray manual `dtoverlay=lcd35-touchfix` line is commented out with
    `#lcd35-touchfix-replaced: ` (never restored)
  - a managed block added at the end:
    ```
    # >>> lcd35-touchfix >>>
    [all]
    dtparam=spi=on
    dtoverlay=lcd35-touchfix
    # <<< lcd35-touchfix <<<
    ```
- Before writing anything, it compiles the overlay and **merges it onto the
  board's own base DTB** (for example `bcm2711-rpi-4-b.dtb`) with `dtmerge`,
  exactly as the firmware will, and stops if that fails.

Running it again is safe: the block is replaced, never duplicated.

## 7. What `fix-refresh.sh` changes

- `~/.config/kanshi/config` (or `$KANSHI_CONFIG`): a marked block
  `# >>> lcd35-touchfix refresh >>>` … `# <<< … <<<` with two profiles:
  LCD alone, and LCD plus any other output. Existing profiles are kept, and the
  file is backed up first if it wasn't empty.
- Applies the mode immediately with `wlr-randr` and reloads kanshi (`SIGHUP`).
- `--remove` deletes only the marked block.
