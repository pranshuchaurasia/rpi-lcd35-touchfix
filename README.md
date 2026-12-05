# rpi-lcd35-touchfix

A working driver setup for the cheap **3.5" 480×320 GPIO touch screens**
(ILI9486 display + ADS7846/XPT2046 resistive touch, Waveshare *3.5inch RPi LCD (A)*
pinout and its many GoodTFT / "MHS-3.5" / "tft35a" clones) on **current
Raspberry Pi OS (Bookworm / Trixie) with the Wayland desktop**.

It fixes:

| Symptom | Cause | Fix in this repo |
|---|---|---|
| Screen stays **solid white** | Backlight is on, but no driver is sending pixels | Device-tree overlay that loads the kernel's `ili9486` DRM driver |
| Vendor `LCD-show` script breaks the desktop / boot | The script targets X11 + legacy `fbtft` and overwrites `config.txt` | Uses only in-kernel drivers; no X11 changes, nothing overwritten |
| Touch goes to the **wrong place** (inverted / offset) | Touch axes don't match the picture | `calibrate.py` measures 4 corners and writes a libinput calibration matrix for labwc |
| Touch is **jumpy / random** | Noisy readings from the resistive panel, especially on press and release | Touch de-noising in the overlay: debounce, settle delay, lift-off re-check |
| Taps **need several tries**, menus/apps appear **minutes later**, clock lags | The driver advertises a **0.007 Hz** refresh rate and the desktop only redraws at that pace | `fix-refresh.sh` gives the LCD output a normal 60 Hz mode (saved via kanshi) |
| Tapping the **top bar / window X** often does nothing | Calibration mapped those taps a pixel *above* the screen | `calibrate.py` uses a 3 % edge margin by default |
| **Dragging** a window drops halfway | Lighter pressure while sliding was rejected as "too light" | Tuned pressure limits (`xohms=60`, `pmax=400`) |

The desktop, **wayvnc** (VNC) and **Raspberry Pi Connect** keep working, and they
show the LCD's picture.

---

## Contents

- [Tested on](#tested-on)
- [Is this my screen?](#is-this-my-screen)
- [Quick start](#quick-start)
- [Manual installation](#manual-installation-no-scripts)
- [Refresh rate (important)](#refresh-rate-important)
- [Touch calibration](#touch-calibration)
- [Overlay parameters (tuning)](#overlay-parameters-tuning)
- [Rotation](#rotation)
- [Verifying the install](#verifying-the-install)
- [Uninstall](#uninstall)
- [Why not the vendor driver?](#why-not-the-vendor-lcd-show-driver)
- [Repository layout](#repository-layout)
- [More docs](#more-docs)
- [Credits, sources and license](#credits-sources-and-license)

---

## Tested on

| | |
|---|---|
| Board | Raspberry Pi 4 Model B Rev 1.2 (4 GB) |
| OS | Raspberry Pi OS 64-bit, Debian 13 "Trixie", desktop |
| Kernel | 6.18.50+rpt-rpi-v8 and 6.18.60+rpt-rpi-v8 |
| Desktop | labwc 0.20.2 (Wayland), wayvnc, Raspberry Pi Connect 2.13 |
| Screen | Unbranded 3.5" 480×320 SPI LCD, ILI9486 + XPT2046 (ADS7846-compatible), Waveshare (A) pinout |

Probably works but **not tested**: Pi 3 / Pi 5 / Zero 2 W, Bookworm, the
`rotation` parameter. Reports welcome.

Not covered: HDMI 3.5" screens (they need no driver), DSI ribbon-cable screens,
and the "(B)", "(C)" and IPS variants, which use different chips or pins. Check the
board markings.

## Is this my screen?

It sits **directly on the 40-pin GPIO header** (26 pins used), is 3.5" with a
480×320 resolution, and has a **resistive** touch layer that needs a firm press,
not a light swipe. Common names on the board or listing: *3.5inch RPi LCD (A)*,
*Waveshare 35a*, *tft35a*, *MHS-3.5inch RPi Display*, *XPT2046*, *ILI9486*.

Pins used (BCM numbering):

| Function | GPIO | Header pin |
|---|---|---|
| LCD SPI MOSI / SCLK | 10 / 11 | 19 / 23 |
| LCD chip select (CE0) | 8 | 24 |
| LCD D/C | 24 | 18 |
| LCD RESET | 25 | 22 |
| Touch MISO | 9 | 21 |
| Touch chip select (CE1) | 7 | 26 |
| Touch PENIRQ | 17 | 11 |
| 5 V / 3.3 V / GND | – | 1, 2, 4, 6, … |

A white screen when powered with **no** driver is the expected starting point.

---

## Quick start

On the Pi (SSH is fine). The Pi needs internet once, to install
`device-tree-compiler` if it's missing.

```bash
git clone https://github.com/<you>/rpi-lcd35-touchfix.git
cd rpi-lcd35-touchfix

# 1. preview what will change (nothing is written)
bash scripts/install.sh --dry-run

# 2. install the overlay and update config.txt (makes a backup first)
sudo bash scripts/install.sh

# 3. reboot - the desktop should now appear on the LCD
sudo reboot
```

After the reboot:

```bash
cd rpi-lcd35-touchfix

# 4. REQUIRED: give the LCD a normal refresh rate (run as your normal user, NOT sudo)
bash scripts/fix-refresh.sh

# 5. calibrate touch: press the 4 corners when asked (normal user, NOT sudo)
python3 scripts/calibrate.py

# 6. check everything - every line should be [ OK ]
bash scripts/diagnose.sh
```

> **Don't skip step 4.** Without it the desktop only redraws about every
> 2.5 minutes on this display: taps seem to do nothing, the menu opens minutes
> later, the clock lags. See [Refresh rate](#refresh-rate-important).

Done. Tap a few icons to confirm. If touch feels off, run `calibrate.py` again.
It reads raw touch data, so the old calibration doesn't need to be removed first.

> **Tip:** to try the scripts without touching your system, run
> `bash scripts/selftest.sh`. It runs install, re-install, uninstall and
> calibration on a **copy** of your boot partition and checks the results
> (29 checks).

---

## Manual installation (no scripts)

These are the same steps `install.sh` performs.

1. **Install the compiler**
   ```bash
   sudo apt install -y device-tree-compiler
   ```
2. **Compile and install the overlay** (or copy the prebuilt
   `overlay/lcd35-touchfix.dtbo`):
   ```bash
   dtc -@ -I dts -O dtb -o lcd35-touchfix.dtbo overlay/lcd35-touchfix.dts
   sudo cp lcd35-touchfix.dtbo /boot/firmware/overlays/
   ```
   (On older images the folder is `/boot/overlays/`.)
3. **Edit `/boot/firmware/config.txt`**
   ```bash
   sudo cp /boot/firmware/config.txt /boot/firmware/config.txt.bak
   sudo nano /boot/firmware/config.txt
   ```
   - Keep `dtoverlay=vc4-kms-v3d` (it's there by default).
   - **Remove or comment out** any other LCD overlay: `piscreen`,
     `waveshare35a`, `tft35a`, `mhs35`, `ads7846` …
   - Add at the **end** of the file:
     ```ini
     [all]
     dtparam=spi=on
     dtoverlay=lcd35-touchfix
     ```
4. **Reboot**: `sudo reboot`
5. **Refresh rate**: `bash scripts/fix-refresh.sh`. Or by hand: put this in
   `~/.config/kanshi/config`, then run `pkill -HUP kanshi`:
   ```
   profile lcd35-only {
   	output SPI-1 mode --custom 480x320@60Hz
   }
   ```
6. **Calibrate**: `python3 scripts/calibrate.py`. Or add the touch section
   from [`config/labwc-rc.xml.example`](config/labwc-rc.xml.example) to
   `~/.config/labwc/rc.xml` by hand, then reload with
   `kill -HUP $(pgrep -u $USER -x labwc)`.

---

## Refresh rate (important)

The kernel's `ili9486` driver gives its only display mode a placeholder
1 kHz pixel clock, which wlroots/labwc reads as a refresh rate of **0.007 Hz**:

```
$ wlr-randr
SPI-1 "(null) (null) (SPI-1)"
    480x320 px, 0.007000 Hz (preferred, current)
```

The desktop paces redraws by that number, so the screen only updates about
every 2.5 minutes. Touch input still works, but you don't *see* the result,
so it feels like taps need several tries. The driver only checks the
resolution of a mode, so a custom `480x320@60Hz` mode is accepted:

```bash
bash scripts/fix-refresh.sh            # apply now + save for every login (kanshi)
bash scripts/fix-refresh.sh --rate 30  # any 1-120 Hz
bash scripts/fix-refresh.sh --remove   # undo
```

The panel itself still draws only as fast as SPI allows (about 6–7 full
frames per second at 16 MHz, more for small changes). 60 Hz just removes the
artificial throttling. The setting is saved as a kanshi profile in
`~/.config/kanshi/config`. Raspberry Pi OS starts kanshi with the desktop.

> If you later change displays with the desktop's *Screen Configuration*
> tool, it may rewrite the kanshi config. Run `fix-refresh.sh` again.

---

## Touch calibration

```bash
python3 scripts/calibrate.py            # measure + write + reload labwc
python3 scripts/calibrate.py --dry-run  # measure + print only
```

- Press each corner **firmly** with a fingernail or stylus, close to the
  real corner of the picture, and hold for about a second.
- By default it assumes your presses were about 3 % inside the corners
  (`--margin 0.03`). With a margin of 0, taps on the very top bar and on window
  close buttons can map a pixel *above* the screen, where the desktop silently
  drops them.
- The script fits a 2-D affine transform with least squares, so it handles
  swapped, inverted or rotated axes plus edge offsets in one go, and prints
  the remaining error per corner in pixels (a few pixels is normal).
- It writes `~/.config/labwc/rc.xml` (backing it up first):
  ```xml
  <touch deviceName="ADS7846 Touchscreen" mapToOutput="SPI-1" mouseEmulation="yes"/>
  <libinput>
    <device category="ADS7846 Touchscreen">
      <calibrationMatrix>a b c d e f</calibrationMatrix>
    </device>
  </libinput>
  ```
  Then it reloads labwc (SIGHUP), so there's no reboot or logout.
- Useful options: `--margin 0.05` if you pressed further inside the corners,
  `--timeout 60`, `--device "<name>"`, `--output SPI-1`.

Needs: your user in the `input` group (default on Raspberry Pi OS) and Python 3
(preinstalled). No extra packages.

---

## Overlay parameters (tuning)

Add parameters to the overlay line, comma separated with no spaces:

```ini
dtoverlay=lcd35-touchfix,debounce_tol=20,settle=200
```
or have the installer write it: `sudo bash scripts/install.sh --params "debounce_tol=20,settle=200"`.

| Parameter | Default | What it does | Turn it… |
|---|---|---|---|
| `speed` | 16000000 | LCD SPI clock (Hz) | down (e.g. 8000000) if the picture has glitches |
| `rotation` | 0 | Display rotation: 0 / 90 / 180 / 270 | see [Rotation](#rotation) |
| `ts_speed` | 200000 | Touch SPI clock (Hz). Slower means cleaner but fewer readings. | down (100000) if jumpy; 50000 (Waveshare's value) is too slow: quick taps get lost |
| `debounce_tol` | 40 | How closely consecutive raw readings (0–4095) must agree | **down** (30, 20) if jumpy, **up** (50) if taps get missed |
| `debounce_rep` | 2 | Extra agreeing readings required | up (3) for steadier, down (1) for faster |
| `settle` | 150 | µs to let the analog line settle before each reading | up (200–500) if jumpy |
| `xohms` | 60 | Panel X-plate resistance, used to compute press pressure | **up** (100) to reject light, noisy touches; down if presses get ignored |
| `pmax` | 400 | Presses whose computed resistance is above this are dropped as "too light" | down (255) to be stricter; too low breaks drags into pieces |

These defaults were tuned on the test panel by recording raw touch events
(see `diagnose.sh --watch-touch`): every tap arrives as one press with 6–20
samples, and 1.5 s window drags stay one continuous press.

Fixed in the overlay (edit the `.dts` to change): `ti,debounce-max = 10`,
`ti,penirq-recheck-delay-usecs = 100`.

See [docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md) for what each setting does
inside the driver.

---

## Rotation

1. Set the picture rotation: `dtoverlay=lcd35-touchfix,rotation=180`
   (90 / 270 give a 320×480 portrait screen).
2. Reboot.
3. Run `python3 scripts/calibrate.py` again. The fit picks up the new
   orientation automatically.

*(The `rotation` parameter is supported by the kernel `ili9486` driver but
was not tested for this release.)*

---

## Verifying the install

```bash
bash scripts/diagnose.sh                   # full report, changes nothing
bash scripts/diagnose.sh --watch-touch 10  # also print raw touches for 10 s
```

A healthy system shows, among other things:

```
[ OK ] ili9486 DRM driver bound
[ OK ] card1-SPI-1: connected, enabled
  spi0.0: driver=ili9486 of_node=lcd35@0
  spi0.1: driver=ads7846 of_node=lcd35-ts@1
         ti,settle-delay-usec            150
         ti,penirq-recheck-delay-usecs   100
         ti,debounce-tol                 30
[ OK ] input device: /dev/input/event4
[ OK ] calibration matrix configured
  SPI-1 "(null) (null) (SPI-1)"
      480x320 px, 60.000000 Hz (current)
[ OK ] LCD refresh rate 60.000000 Hz
[ OK ] refresh-rate fix saved in /home/<user>/.config/kanshi/config
[ OK ] kanshi running
```

Something wrong? See [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md).

---

## Uninstall

```bash
sudo bash scripts/uninstall.sh --dry-run   # preview
sudo bash scripts/uninstall.sh
sudo reboot
```

This removes the managed block from `config.txt`, **restores** any LCD
overlay lines that `install.sh` had commented out, and deletes the `.dtbo`.
`install.sh` also left a timestamped backup next to `config.txt`
(`config.txt.bak-lcd35-touchfix-YYYYmmdd-HHMMSS`).

---

## Why not the vendor LCD-show driver?

Waveshare's and GoodTFT's `LCD-show` scripts (and forks) were written for the
old X11 desktop. On Bookworm/Trixie they:

- **overwrite** `/boot/firmware/config.txt` and `cmdline.txt` with their own copies,
- load the legacy **`fbtft`** framebuffer driver, which the Wayland compositor
  (labwc) cannot use, so you get a console or a white screen instead of the
  desktop,
- install X11 `xorg.conf.d` touch files that Wayland ignores,
- often require switching the whole system back to X11. The community "Trixie"
  fork says outright: *"Wayland does not work! You have to select X11."*

This repo takes only the useful parts from those drivers: the pinout, the
panel type and the touch settings (as a starting point, later re-tuned). It
uses the **in-kernel DRM `ili9486` driver** that Raspberry Pi OS already ships
(the same one the stock `piscreen` overlay uses in `drm` mode), and adds the
touch filtering none of the vendor overlays have.

---

## Repository layout

```
rpi-lcd35-touchfix/
├── README.md                      this file
├── LICENSE                        MIT (scripts, docs) + note on the GPL-2.0 overlay
├── overlay/
│   ├── lcd35-touchfix.dts         overlay source (GPL-2.0)
│   └── lcd35-touchfix.dtbo        prebuilt overlay (compiled from the .dts)
├── scripts/
│   ├── install.sh                 compile, validate, install, edit config.txt
│   ├── uninstall.sh               revert install.sh
│   ├── fix-refresh.sh             60 Hz mode for the LCD output (kanshi), REQUIRED
│   ├── calibrate.py               4-corner touch calibration for labwc
│   ├── diagnose.sh                read-only health report
│   └── selftest.sh                tests the scripts on a copy of /boot
├── config/
│   ├── config.txt.example         lines for a manual install
│   └── labwc-rc.xml.example       labwc touch section, explained
└── docs/
    ├── HOW-IT-WORKS.md            driver stack and every overlay property explained
    ├── TROUBLESHOOTING.md         symptom → cause → fix
    └── HEADLESS-ACCESS.md         SSH / VNC / Wi-Fi tips for setting up without a monitor
```

## More docs

- **[docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md)**: boot flow, DRM vs fbtft,
  the ADS7846 filtering pipeline, the calibration maths.
- **[docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md)**: white screen, no
  touch, jumpy touch, wrong position, VNC issues and more.
- **[docs/HEADLESS-ACCESS.md](docs/HEADLESS-ACCESS.md)**: getting into a Pi
  with no monitor: direct Ethernet, link-local addresses, hidden or guest Wi-Fi,
  VNC client choice.

---

## Credits, sources and license

- Raspberry Pi `piscreen` overlay (DRM mode): starting point for the display node.
  [raspberrypi/linux](https://github.com/raspberrypi/linux) (`arch/arm/boot/dts/overlays/piscreen-overlay.dts`)
- Waveshare `waveshare35a` overlay, part of
  [waveshareteam/LCD-show](https://github.com/waveshareteam/LCD-show): pinout,
  touch clock starting point. [Waveshare 3.5inch RPi LCD (A) wiki](https://www.waveshare.com/wiki/3.5inch_RPi_LCD_(A))
- GoodTFT [LCD-show](https://github.com/goodtft/LCD-show) (`tft35a`, `mhs35`
  overlays): cross-check of pins and touch settings.
- [evarring/lcd32](https://github.com/evarring/lcd32): community X11/fbtft approach for Trixie (reference only).
- Linux kernel bindings: `ti,ads7843.yaml` (ADS7846 properties), `ilitek,ili9486.yaml`.
- labwc: `labwc-config(5)`, the `<touch>` and `<libinput><device category=…><calibrationMatrix>` sections.

**License.** Scripts and documentation: MIT (see [LICENSE](LICENSE)). The
overlay source `overlay/lcd35-touchfix.dts` and the compiled `.dtbo` are
derived from GPL-2.0 Raspberry Pi overlays and are therefore **GPL-2.0**.

No affiliation with Waveshare, GoodTFT or Raspberry Pi Ltd. Product names are used
only to identify compatible hardware.
