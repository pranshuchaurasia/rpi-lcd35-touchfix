# Headless access tips

Getting into the Pi when the LCD doesn't work yet (no driver, white screen)
and there's no HDMI monitor. These are the problems hit while building this
repo, and their fixes.

## Before first boot: Raspberry Pi Imager

In Imager, open *Edit settings* before writing the card:

- set a **username and password** (there's no default `pi` user any more),
- set the **hostname**,
- **enable SSH** (password authentication),
- enter your **Wi-Fi** details and the Wi-Fi country.

Make a note of the username. If you forget it, Imager on Windows keeps the
last settings in the registry under `HKCU\Software\Raspberry Pi\Imager` →
`imagecustomization` → `sshUserName`.

## Direct Ethernet cable between PC and Pi (no router)

There's no DHCP server on a direct cable, so the PC gives itself a
`169.254.x.x` address and the Pi waits for an address that never comes.

### Finding the Pi

The Pi always has an **IPv6 link-local** address. From Windows PowerShell:

```powershell
$idx = (Get-NetAdapter -Name Ethernet).ifIndex
ping "ff02::1%$idx"                                  # wake up neighbours
Get-NetNeighbor -InterfaceIndex $idx |
  Where-Object LinkLayerAddress -match '^(DC-A6-32|E4-5F-01|28-CD-C1|D8-3A-DD|2C-CF-67|B8-27-EB)'
```

Those MAC prefixes belong to Raspberry Pi boards. Then connect:

```
ssh <user>@fe80::xxxx:xxxx:xxxx:xxxx%<idx>
```

The `%<idx>` part tells Windows which network adapter to use (for example `%16`).

### Fixing the Pi dropping off every minute

NetworkManager keeps waiting for DHCP, gives up, takes the Ethernet link down
and starts again, so SSH times out roughly every minute. Once you're in, tell
it to use link-local addressing on Ethernet:

```bash
C=$(nmcli -t -f NAME,TYPE con show | grep ethernet | head -1 | cut -d: -f1)
sudo nmcli con mod "$C" ipv4.method link-local ipv6.addr-gen-mode eui64
sudo nmcli con up "$C"
```

The Pi then keeps a steady `169.254.x.x` IPv4 address
(`ip -4 addr show eth0`), and its IPv6 address stops changing. Clients like
MobaXterm that don't accept `%<idx>` addresses can use the `169.254.x.x` address.

**Alternatives:** plug the Pi into the router instead, or enable Windows
*Internet Connection Sharing* on the PC's Wi-Fi adapter (`ncpa.cpl` → Wi-Fi →
Properties → Sharing → share with Ethernet). The Pi then gets a
`192.168.137.x` address and internet access through the PC.

## Wi-Fi

- **Imager's Wi-Fi setting didn't apply** (`nmcli con show` lists no Wi-Fi
  connection). Add it by hand:
  ```bash
  sudo nmcli dev wifi connect "SSID" password "PASSWORD"
  ```
- **"No network with SSID found" but the network exists.** It may be hidden
  from the Pi's scan, which is common with guest networks and 5 GHz DFS
  channels. Create the connection as hidden:
  ```bash
  sudo nmcli con add type wifi ifname wlan0 con-name "SSID" ssid "SSID" \
       802-11-wireless.hidden yes wifi-sec.key-mgmt wpa-psk wifi-sec.psk "PASSWORD"
  sudo nmcli con up "SSID"
  ```
- Check the Wi-Fi country is set: `sudo raspi-config nonint do_wifi_country <CC>`.
- **Guest networks isolate clients.** The PC and the Pi can both be online,
  but unable to reach each other over Wi-Fi. Use the main network, or allow
  "guests to see each other" in the router settings.
- On the first boot after a large update or a new kernel, Wi-Fi association can
  hang ("association took too long"). `sudo nmcli con up "SSID"` or a router
  restart fixes it.

## Remote desktop

- **wayvnc** (VNC server for the Wayland desktop): `sudo raspi-config nonint do_vnc 0`
  turns it on. It listens on port 5900 and only offers encrypted logins
  (VeNCrypt / RSA-AES) with the Pi username and password.
  - Works: **RealVNC Viewer**, **TigerVNC Viewer**.
  - Doesn't work: MobaXterm's built-in VNC (error 96258) and other old viewers.
- **Raspberry Pi Connect** gives browser-based screen sharing and a remote shell
  from anywhere (needs internet):
  ```bash
  sudo apt install rpi-connect      # rpi-connect-lite on OS Lite
  rpi-connect on
  rpi-connect signin                # open the printed link, sign in with a Raspberry Pi ID
  loginctl enable-linger            # keep it running without a logged-in session
  ```

## Sanity checks

```bash
cat /proc/device-tree/model                        # board
awk '/^Revision/{print $3}' /proc/cpuinfo          # revision code
free -h                                            # memory
```

The memory size is encoded in the first hex digit of new-style 6-digit
revision codes: `9…` = 512 MB, `a…` = 1 GB, `b…` = 2 GB, `c…` = 4 GB,
`d…` = 8 GB (for example `c03112` = Pi 4B rev 1.2, 4 GB). `free -h` shows a little
less than that because some memory is reserved for the GPU and firmware.
